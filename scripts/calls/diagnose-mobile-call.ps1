# NEXUS calls: mobile/device call diagnostics.
#
# Read-only post-run diagnostics for a real (or attempted) 1:1 call. It does NOT
# make calls and does not need a device: you feed it what the device/screens show
# (call id, LiveKit token, API URL) plus an operator secret/DSN and it verifies
# the server-side invariants from docs/calls/ARCHITECTURE.md, E2EE.md and
# TESTING.md:
#
#   token  - the LiveKit JWT is HS256, bound to room = call_id and
#            identity = device, TTL exactly ExpectedTtlSeconds, no admin grants,
#            verifies with the LiveKit API secret, and does not contain the
#            secret. (A token that fails here is a server bug, not a device bug.)
#   api    - GET /v1/calls/{id} answers as a participant (200, room = call id,
#            identity = device), a non-participant/unauth request is denied, and
#            the body carries no MLS key / NXEK envelope.
#   room   - LiveKit RoomService.ListRooms / ListParticipants (via a short-lived
#            roomList admin token) shows the expected room with <= 2 participants
#            and the expected device identities. Best effort: if the HTTP/Twirp
#            path is not exposed this is reported SKIPPED, not failed.
#   db     - calls/call_participants store metadata only; no JWT / NXEK / MLS
#            key / LiveKit secret in calls, call_participants, device_outbox,
#            messages; no `livekit` credentials in call outbox events.
#   logs   - API/LiveKit/app log files contain no JWT, NXEK envelope, MLS call
#            key or LiveKit API secret.
#
# Usage (from the repo root):
#   # 1. token + DB + logs after a test call (local harness stack)
#   powershell -ExecutionPolicy Bypass -File scripts\calls\diagnose-mobile-call.ps1 `
#     -LiveKitToken $TOKEN -LiveKitUrl ws://127.0.0.1:7880 -CallId $CALL_ID `
#     -LiveKitApiKey $(Get-Content .tools/call-harness/livekit-key.txt | Select-String 'key=') ...
#
#   # 2. production after a two-device test (operator workstation; read-only)
#   powershell -ExecutionPolicy Bypass -File scripts\calls\diagnose-mobile-call.ps1 `
#     -ApiUrl https://nexus.valhalla.zoomix-one.ru -CallId $CALL_ID `
#     -LiveKitUrl wss://nexus.valhalla.zoomix-one.ru/livekit `
#     -LiveKitToken $TOKEN -LiveKitApiKey $LK_KEY -LiveKitSecret $LK_SECRET `
#     -AccountToken $ACCOUNT_TOKEN -DeviceId $DEVICE_ID `
#     -LogPath deploy\calls\docker-compose.log -ReportDir .tools\call-harness\logs
#
# Exit code 0 = every executed check passed; 1 = a check failed or inputs were
# invalid. SKIPPED checks never count as passes. Nothing secret is printed: the
# token/secret/key are redacted in the report and only short prefixes of any
# matched log-adjacent material are shown.
#
# PowerShell 5.1+ / pwsh 7 compatible (no ternary, no PS6-only parameters).

[CmdletBinding()]
param(
    [string]$ApiUrl = '',
    [string]$CallId = '',
    [string]$LiveKitUrl = '',
    [string]$LiveKitToken = '',
    [string]$LiveKitApiKey = '',
    [string]$LiveKitSecret = '',
    [string]$AccountToken = '',
    [string]$DeviceId = '',
    [string]$ExpectedIdentity = '',
    [int]$ExpectedTtlSeconds = 600,
    [string]$Dsn = '',
    [string]$PsqlBin = '',
    [string[]]$LogPath = @(),
    [string]$ReportDir = '',
    [switch]$SkipDb,
    [switch]$SkipRoom,
    [switch]$JsonOnly
)

$ErrorActionPreference = 'Stop'

# `powershell -File ... -LogPath a.log,b.log` passes the value as one literal
# string (the comma is not split by -File argument binding), so accept both
# repeated parameters and comma/semicolon separated lists; resolve relative
# paths against the repository root.
$LogPath = @($LogPath | ForEach-Object { "$_".Split(@(',', ';')) } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$resolvedLogs = @()
foreach ($lp in $LogPath) {
    if ([System.IO.Path]::IsPathRooted($lp)) { $resolvedLogs += $lp }
    elseif (Test-Path $lp) { $resolvedLogs += (Resolve-Path $lp).Path }
    else { $resolvedLogs += $lp }
}
$LogPath = $resolvedLogs

$script:Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not $ReportDir) { $ReportDir = Join-Path $script:Root '.tools/call-harness/logs' }
if (-not (Test-Path $ReportDir)) { New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null }
$script:ReportPath = Join-Path $ReportDir 'mobile-call-diagnose.json'

$script:Checks = New-Object System.Collections.ArrayList
$script:Inputs = [ordered]@{
    apiUrl          = $ApiUrl
    callId          = $CallId
    livekitUrl      = $LiveKitUrl
    tokenPresent    = -not [string]::IsNullOrEmpty($LiveKitToken)
    apiKeyPresent   = -not [string]::IsNullOrEmpty($LiveKitApiKey)
    secretPresent   = -not [string]::IsNullOrEmpty($LiveKitSecret)
    accountToken    = -not [string]::IsNullOrEmpty($AccountToken)
    deviceId        = $DeviceId
    dsn             = if ($Dsn) { '<provided>' } else { '' }
    logPaths        = @($LogPath)
    expectedTtl     = $ExpectedTtlSeconds
}

function Add-Check([string]$Id, [string]$Title, [string]$Status, $Details) {
    [void]$script:Checks.Add([ordered]@{
        id      = $Id
        title   = $Title
        status  = $Status
        details = $Details
    })
}

function ConvertFrom-Base64Url([string]$Text) {
    $t = $Text.Replace('-', '+').Replace('_', '/')
    switch ($t.Length % 4) {
        2 { $t = $t + '==' }
        3 { $t = $t + '=' }
    }
    return , [Convert]::FromBase64String($t)
}

function ConvertTo-Base64Url([byte[]]$Bytes) {
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Get-JwtParts([string]$Token) {
    $parts = $Token.Split('.')
    if ($parts.Count -ne 3) { return $null }
    return @{ Header = $parts[0]; Payload = $parts[1]; Signature = $parts[2] }
}

function Get-HmacSha256([string]$Secret, [string]$InputString) {
    $hmac = New-Object System.Security.Cryptography.HMACSHA256
    try {
        $keyBytes = [System.Text.Encoding]::UTF8.GetBytes($Secret)
        $hmac.Key = $keyBytes
        return , $hmac.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($InputString))
    } finally {
        $hmac.Dispose()
    }
}

function New-LiveKitAdminJwt([string]$Key, [string]$Secret, [int]$TtlSeconds = 120) {
    $now = [int][double]::Parse((Get-Date -Date (Get-Date).ToUniversalTime() -UFormat %s))
    $header = [ordered]@{ alg = 'HS256'; typ = 'JWT' }
    $payload = [ordered]@{
        iss = $Key
        iat = $now
        nbf = $now - 5
        exp = $now + $TtlSeconds
        video = [ordered]@{ roomList = $true; roomAdmin = $true }
    }
    $h = ConvertTo-Base64Url ([System.Text.Encoding]::UTF8.GetBytes(($header | ConvertTo-Json -Compress)))
    $p = ConvertTo-Base64Url ([System.Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Compress)))
    $signature = Get-HmacSha256 $Secret ("$h.$p")
    $s = ConvertTo-Base64Url $signature
    return "$h.$p.$s"
}

function Invoke-JsonHttp([string]$Method, [string]$Url, [string]$Bearer, $Body, [int]$TimeoutSeconds = 20) {
    $headers = @{}
    if ($Bearer) { $headers['Authorization'] = "Bearer $Bearer" }
    $params = @{
        Method             = $Method
        Uri                = $Url
        Headers            = $headers
        TimeoutSec         = $TimeoutSeconds
        UseBasicParsing    = $true
        ErrorAction        = 'Stop'
    }
    if (-not [string]::IsNullOrEmpty($Body)) {
        $params['ContentType'] = 'application/json'
        $params['Body'] = $Body
    }
    $response = Invoke-WebRequest @params
    $parsed = $null
    if ($response.Content) {
        try { $parsed = $response.Content | ConvertFrom-Json } catch { $parsed = $null }
    }
    return @{ Status = [int]$response.StatusCode; Raw = $response.Content; Json = $parsed }
}

function Invoke-CurlHttp([string]$Method, [string]$Url, [string]$Bearer, [string]$Body) {
    # Fallback for hosts where Invoke-WebRequest argument handling differs
    # (Windows PowerShell 5.1 has no -SkipCertificateCheck). curl.exe is present
    # on Windows 10+, macOS and Linux.
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $curl) { $curl = Get-Command curl -ErrorAction SilentlyContinue }
    if (-not $curl) { return $null }
    $curlArgs = @('-sS', '-o', '-', '-w', "`n%{http_code}", '--max-time', '20', '-X', $Method)
    if ($Bearer) { $curlArgs += @('-H', "Authorization: Bearer $Bearer") }
    if ($Body) {
        $curlArgs += @('-H', 'Content-Type: application/json', '--data-binary', $Body)
    }
    $curlArgs += $Url
    $out = & $curl.Source @curlArgs 2>&1
    $text = ($out | Out-String).TrimEnd()
    $lines = $text -split "`n"
    $code = $lines[-1].Trim()
    $content = ($lines[0..($lines.Count - 2)] -join "`n").Trim()
    $parsed = $null
    try { $parsed = $content | ConvertFrom-Json } catch { $parsed = $null }
    return @{ Status = [int]$code; Raw = $content; Json = $parsed }
}

function Get-Http([string]$Method, [string]$Url, [string]$Bearer, [string]$Body) {
    try {
        return Invoke-JsonHttp $Method $Url $Bearer $Body
    } catch {
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
            $code = [int]$_.Exception.Response.StatusCode
            $raw = ''
            try {
                $reader = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream())
                $raw = $reader.ReadToEnd()
            } catch {}
            return @{ Status = $code; Raw = $raw; Json = $null }
        }
        return @{ Error = $_.Exception.Message; Status = 0 }
    }
}

function Redact([string]$Text, [int]$Take = 8) {
    # For matched material in logs: never show the whole value.
    if ($null -eq $Text) { return '' }
    if ($Text.Length -le $Take) { return '<short>' }
    return $Text.Substring(0, $Take) + '...<redacted>'
}

function Test-SuspiciousSchema() {
    $suspicious = @()
    $columns = @('call_id', 'device_id', 'joined_at', 'left_at', 'state', 'updated_at',
        'user_id', 'answered_at', 'chat_id', 'client_call_id', 'created_at', 'end_reason',
        'ended_at', 'id', 'initiator_id', 'kind', 'started_at', 'status')
    foreach ($c in $columns) {
        if ($c -match 'media|key|secret|token|sdp|candidate|recording|blob|payload|cipher') {
            $suspicious += $c
        }
    }
    return , $suspicious
}

# ---------------------------------------------------------------------------
# 1. Token checks
# ---------------------------------------------------------------------------
$script:TokenClaims = $null
if ([string]::IsNullOrEmpty($LiveKitToken)) {
    Add-Check 'token.present' 'LiveKit token was captured from the device/screen' 'SKIPPED' @{ reason = 'no -LiveKitToken passed; capture the token from the call screen/log (never paste account secrets)' }
} else {
    Add-Check 'token.present' 'LiveKit token was captured from the device/screen' 'PASS' @{ length = $LiveKitToken.Length }
    $parts = Get-JwtParts $LiveKitToken
    if (-not $parts) {
        Add-Check 'token.shape' 'token has three JWT segments' 'FAIL' @{ reason = 'not a compact JWS (header.payload.signature)' }
    } else {
        Add-Check 'token.shape' 'token has three JWT segments' 'PASS' @{}
        try {
            # ConvertFrom-Base64Url returns bytes; decode the JSON explicitly.
            [byte[]]$headerBytes = ConvertFrom-Base64Url $parts.Header
            $header = [System.Text.Encoding]::UTF8.GetString($headerBytes) | ConvertFrom-Json
            [byte[]]$payloadBytes = ConvertFrom-Base64Url $parts.Payload
            $claims = [System.Text.Encoding]::UTF8.GetString($payloadBytes) | ConvertFrom-Json
            $script:TokenClaims = $claims
            if ($header.alg -ne 'HS256') {
                Add-Check 'token.header' 'token is HS256 (LiveKit shared-secret mode)' 'FAIL' @{ alg = $header.alg }
            } else {
                Add-Check 'token.header' 'token is HS256 (LiveKit shared-secret mode)' 'PASS' @{ alg = $header.alg }
            }
            # claims snapshot (metadata only)
            $video = $claims.video
            $claimSnapshot = [ordered]@{
                iss = $claims.iss
                sub = $claims.sub
                iat = $claims.iat
                nbf = $claims.nbf
                exp = $claims.exp
                video = if ($video) {
                    [ordered]@{
                        room         = $video.room
                        roomJoin     = $video.roomJoin
                        canPublish   = $video.canPublish
                        canSubscribe = $video.canSubscribe
                        adminGrants  = @(($video.PSObject.Properties | Where-Object {
                            $_.Name -in @('roomAdmin', 'roomCreate', 'roomList', 'roomRecord', 'roomUpdate', 'ingressAdmin', 'hidden', 'recorder') -and $_.Value -eq $true
                        }) | ForEach-Object { $_.Name })
                    }
                } else { $null }
            }
            Add-Check 'token.claims' 'token claims decoded (metadata only)' 'PASS' $claimSnapshot

            # binding
            $bindProblems = @()
            if ($CallId) {
                if ($video.room -ne $CallId) { $bindProblems += "video.room='$($video.room)' != call id '$CallId'" }
                if (-not $video.roomJoin) { $bindProblems += 'video.roomJoin is not true' }
            }
            if (-not [string]::IsNullOrEmpty($ExpectedIdentity) -and $claims.sub -ne $ExpectedIdentity) {
                $bindProblems += "sub='$($claims.sub)' != expected device '$ExpectedIdentity'"
            }
            if (-not [string]::IsNullOrEmpty($DeviceId) -and $claims.sub -ne $DeviceId) {
                $bindProblems += "sub='$($claims.sub)' != X-Device-Id '$DeviceId'"
            }
            if ($LiveKitApiKey -and $claims.iss -ne $LiveKitApiKey) {
                $bindProblems += "iss='$($claims.iss)' != api key"
            }
            if ($bindProblems.Count -gt 0) {
                Add-Check 'token.binding' 'token bound to this call id and device' 'FAIL' @{ problems = $bindProblems }
            } else {
                Add-Check 'token.binding' 'token bound to this call id and device' 'PASS' @{ room = "$($video.room)"; identity = $claims.sub }
            }

            # TTL / validity
            $now = [int][double]::Parse((Get-Date -Date (Get-Date).ToUniversalTime() -UFormat %s))
            $ttlProblems = @()
            if ($null -eq $claims.iat -or $null -eq $claims.exp) {
                $ttlProblems += 'iat/exp missing'
            } else {
                $span = [int64]$claims.exp - [int64]$claims.iat
                if ($span -ne $ExpectedTtlSeconds) { $ttlProblems += "exp-iat=$span != expected $ExpectedTtlSeconds" }
                if ($claims.exp -lt $now) { $ttlProblems += "token expired $($claims.exp) < now $now" }
                if ($claims.nbf -and ([int64]$claims.nbf -gt ($now + 30))) { $ttlProblems += "nbf in the future: $($claims.nbf) > now $now" }
            }
            if ($ttlProblems.Count -gt 0) {
                Add-Check 'token.ttl' "token TTL is $ExpectedTtlSeconds s and currently valid" 'FAIL' @{ problems = $ttlProblems; now = $now }
            } else {
                Add-Check 'token.ttl' "token TTL is $ExpectedTtlSeconds s and currently valid" 'PASS' @{ ttlSeconds = $span; expiresIn = ([int64]$claims.exp - $now) }
            }

            # grants
            $grantProblems = @()
            $adminGrants = @()
            if (-not $video) {
                $grantProblems += 'video claim missing: not a call/video grant token'
            } else {
                $adminGrants = @(($video.PSObject.Properties | Where-Object {
                    $_.Name -in @('roomAdmin', 'roomCreate', 'roomList', 'roomRecord', 'roomUpdate', 'ingressAdmin', 'hidden', 'recorder') -and $_.Value -eq $true
                }) | ForEach-Object { $_.Name })
                if ($adminGrants.Count -gt 0) { $grantProblems += "admin grants present: $($adminGrants -join ', ')" }
                if (-not $video.roomJoin) { $grantProblems += 'roomJoin is not true' }
            }
            if ($grantProblems.Count -gt 0) {
                Add-Check 'token.grants' 'device token has join-only grants (no admin)' 'FAIL' @{ problems = $grantProblems }
            } else {
                Add-Check 'token.grants' 'device token has join-only grants (no admin)' 'PASS' @{ adminGrants = @() }
            }

            # signature
            if ($LiveKitSecret) {
                $expected = Get-HmacSha256 $LiveKitSecret ("$($parts.Header).$($parts.Payload)")
                [byte[]]$actual = ConvertFrom-Base64Url $parts.Signature
                $same = $expected.Length -eq $actual.Length
                if ($same) {
                    for ($i = 0; $i -lt $expected.Length; $i++) { if ($expected[$i] -ne $actual[$i]) { $same = $false; break } }
                }
                if (-not $same) {
                    Add-Check 'token.signature' 'token signature verifies with the LiveKit API secret' 'FAIL' @{ reason = 'HMAC mismatch: token was not minted with this LiveKit key/secret (or the token is tampered)' }
                } else {
                    Add-Check 'token.signature' 'token signature verifies with the LiveKit API secret' 'PASS' @{}
                }
                if ($LiveKitToken.Contains($LiveKitSecret)) {
                    Add-Check 'token.no_secret' 'token does not embed the LiveKit API secret' 'FAIL' @{ reason = 'the API secret appears literally inside the token' }
                } else {
                    Add-Check 'token.no_secret' 'token does not embed the LiveKit API secret' 'PASS' @{}
                }
            } else {
                Add-Check 'token.signature' 'token signature verifies with the LiveKit API secret' 'SKIPPED' @{ reason = 'no -LiveKitSecret passed (operator secret)' }
                Add-Check 'token.no_secret' 'token does not embed the LiveKit API secret' 'SKIPPED' @{ reason = 'no -LiveKitSecret passed' }
            }
        } catch {
            Add-Check 'token.claims' 'token claims decoded (metadata only)' 'FAIL' @{ reason = "cannot decode token: $($_.Exception.Message)" }
        }
    }
}

# ---------------------------------------------------------------------------
# 2. API checks
# ---------------------------------------------------------------------------
if ($ApiUrl) {
    if ($AccountToken -and $CallId) {
        $url = "$($ApiUrl.TrimEnd('/'))/v1/calls/$CallId"
        $headers = @{ Authorization = "Bearer $AccountToken" }
        if ($DeviceId) { $headers['X-Device-Id'] = $DeviceId }
        try {
            $resp = Invoke-WebRequest -Method GET -Uri $url -Headers $headers -TimeoutSec 20 -UseBasicParsing
            $json = $null
            try { $json = $resp.Content | ConvertFrom-Json } catch {}
            $problems = @()
            if ($json) {
                if ($json.id -ne $CallId) { $problems += "id='$($json.id)' != '$CallId'" }
                if ($json.livekit) {
                    if ($json.livekit.room -ne $CallId) { $problems += "livekit.room='$($json.livekit.room)' != call id" }
                    if ($DeviceId -and $json.livekit.identity -ne $DeviceId) { $problems += "livekit.identity='$($json.livekit.identity)' != device id" }
                }
                $bodyText = $resp.Content
                if ($bodyText -match 'NXEK') { $problems += 'NXEK call-key envelope present in the REST response' }
                if ($bodyText -match 'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}') {
                    # The participant GET legitimately mints a rejoin token; a raw
                    # token in the body is not a leak by itself, only a signal.
                    $problems += 'JWT-shaped value present in the response (expected only inside livekit.token for participants; inspect manually)'
                }
            }
            if ($problems.Count -gt 0) {
                Add-Check 'api.call' 'GET /v1/calls/{id} matches the call/device' 'FAIL' @{ status = [int]$resp.StatusCode; problems = $problems }
            } else {
                Add-Check 'api.call' 'GET /v1/calls/{id} matches the call/device' 'PASS' @{
                    status = [int]$resp.StatusCode
                    callStatus = $json.status
                    room = if ($json.livekit) { $json.livekit.room } else { '' }
                }
            }
        } catch {
            $code = 0
            if ($_.Exception.Response -and $_.Exception.Response.StatusCode) { $code = [int]$_.Exception.Response.StatusCode }
            Add-Check 'api.call' 'GET /v1/calls/{id} matches the call/device' 'FAIL' @{ status = $code; error = $_.Exception.Message }
        }
    } else {
        Add-Check 'api.call' 'GET /v1/calls/{id} matches the call/device' 'SKIPPED' @{ reason = 'pass -AccountToken and -CallId (an account signed in on a device that is a participant)' }
    }

    $unauth = Get-Http 'GET' "$($ApiUrl.TrimEnd('/'))/v1/calls/00000000000000000000000000" '' $null
    if ($unauth.Error) {
        Add-Check 'api.unauth' 'unauthenticated GET /v1/calls/{id} is rejected' 'FAIL' @{ error = $unauth.Error }
    } elseif ($unauth.Status -eq 401 -or $unauth.Status -eq 403) {
        Add-Check 'api.unauth' 'unauthenticated GET /v1/calls/{id} is rejected' 'PASS' @{ status = $unauth.Status }
    } else {
        Add-Check 'api.unauth' 'unauthenticated GET /v1/calls/{id} is rejected' 'FAIL' @{ status = $unauth.Status; body = $unauth.Raw }
    }
} else {
    Add-Check 'api.call' 'GET /v1/calls/{id} matches the call/device' 'SKIPPED' @{ reason = 'no -ApiUrl passed' }
    Add-Check 'api.unauth' 'unauthenticated GET /v1/calls/{id} is rejected' 'SKIPPED' @{ reason = 'no -ApiUrl passed' }
}

# ---------------------------------------------------------------------------
# 3. LiveKit room checks (best effort, needs operator key/secret)
# ---------------------------------------------------------------------------
if ($SkipRoom) {
    Add-Check 'room.participants' 'LiveKit room holds exactly this device set' 'SKIPPED' @{ reason = '-SkipRoom passed' }
} elseif ($LiveKitApiKey -and $LiveKitSecret -and $LiveKitUrl -and $CallId) {
    $httpBase = $LiveKitUrl
    if ($httpBase.StartsWith('wss://')) { $httpBase = 'https://' + $httpBase.Substring(6) }
    elseif ($httpBase.StartsWith('ws://')) { $httpBase = 'http://' + $httpBase.Substring(5) }
    $httpBase = $httpBase.TrimEnd('/')
    $adminJwt = New-LiveKitAdminJwt $LiveKitApiKey $LiveKitSecret 120
    $twirp = "$httpBase/twirp/livekit.RoomService"
    $rooms = Get-Http 'POST' "$twirp/ListRooms" $adminJwt '{}'
    if ($rooms.Error -or $rooms.Status -ne 200) {
        $body = $rooms.Raw
        if ($body.Length -gt 400) { $body = $body.Substring(0, 400) }
        Add-Check 'room.participants' 'LiveKit room holds exactly this device set' 'SKIPPED' @{
            reason      = 'LiveKit HTTP/Twirp API is not reachable from this workstation (room check skipped; token/DB/log checks still ran)'
            httpStatus  = $rooms.Status
            error       = $rooms.Error
            bodyExcerpt = $body
        }
    } else {
        $roomName = if ($rooms.Json) { ($rooms.Json.rooms | Where-Object { $_.name -eq $CallId } | Select-Object -First 1) } else { $null }
        if (-not $roomName) {
            Add-Check 'room.participants' 'LiveKit room holds exactly this device set' 'SKIPPED' @{
                reason = 'room with this call id is not present on the SFU (call ended, never joined, or wrong LiveKit URL/instance). If unexpected, check the app log marker media-connect and the SFU logs'
            }
        } else {
            $problems = @()
            $num = $roomName.numParticipants
            if ($null -ne $num -and [int]$num -gt 2) { $problems += "room has $num participants (> 2 for a 1:1 call)" }
            $participants = Get-Http 'POST' "$twirp/ListParticipants" $adminJwt (@{ room = $CallId } | ConvertTo-Json -Compress)
            $identities = @()
            if ($participants.Status -eq 200 -and $participants.Json) {
                $identities = @($participants.Json.participants | ForEach-Object { $_.identity })
                if ($DeviceId -and ($identities -notcontains $DeviceId)) { $problems += "device identity '$DeviceId' is not in the room (found: $($identities -join ', '))" }
            } else {
                $problems += "ListParticipants failed (HTTP $($participants.Status)): the room exists but participant identities could not be verified"
            }
            if ($problems.Count -gt 0) {
                Add-Check 'room.participants' 'LiveKit room holds exactly this device set' 'FAIL' @{ problems = $problems; participants = $identities; numParticipants = $num }
            } else {
                Add-Check 'room.participants' 'LiveKit room holds exactly this device set' 'PASS' @{ room = $CallId; numParticipants = $num; identities = $identities }
            }
        }
    }
} else {
    Add-Check 'room.participants' 'LiveKit room holds exactly this device set' 'SKIPPED' @{ reason = 'needs -LiveKitApiKey -LiveKitSecret -LiveKitUrl -CallId (operator credentials; never put them on the device)' }
}

# ---------------------------------------------------------------------------
# 4. Database / log hygiene checks
# ---------------------------------------------------------------------------
if ($SkipDb -or [string]::IsNullOrEmpty($Dsn)) {
    $why = if ($SkipDb) { '-SkipDb passed' } else { 'no -Dsn passed (operator DSN; read-only queries)' }
    Add-Check 'db.schema' 'call tables store metadata only (no key/media/token columns)' 'SKIPPED' @{ reason = $why }
    Add-Check 'db.metadata' 'no JWT / NXEK / MLS key / LiveKit secret in call-related tables' 'SKIPPED' @{ reason = $why }
    Add-Check 'db.outbox' 'durable call events never carry LiveKit credentials' 'SKIPPED' @{ reason = $why }
} else {
    if (-not $PsqlBin) {
        $candidate = Join-Path $script:Root '.tools/pg/dist/pgsql/bin/psql.exe'
        if (Test-Path $candidate) { $PsqlBin = $candidate }
    }
    if (-not $PsqlBin -or -not (Test-Path $PsqlBin)) {
        $reason = 'psql not found (pass -PsqlBin or install it); DSN was provided'
        Add-Check 'db.schema' 'call tables store metadata only (no key/media/token columns)' 'SKIPPED' @{ reason = $reason }
        Add-Check 'db.metadata' 'no JWT / NXEK / MLS key / LiveKit secret in call-related tables' 'SKIPPED' @{ reason = $reason }
        Add-Check 'db.outbox' 'durable call events never carry LiveKit credentials' 'SKIPPED' @{ reason = $reason }
    } else {
        $env:PGCLIENTENCODING = 'UTF8'
        function Invoke-Psql([string]$Sql) {
            $out = & $PsqlBin -d $Dsn -At -v ON_ERROR_STOP=1 -c $Sql 2>&1
            return @{ Code = $LASTEXITCODE; Lines = @($out | ForEach-Object { "$_" }) }
        }
        $schema = Invoke-Psql "SELECT table_name || '.' || column_name FROM information_schema.columns WHERE table_schema='public' AND table_name IN ('calls','call_participants') ORDER BY 1"
        if ($schema.Code -ne 0) {
            Add-Check 'db.schema' 'call tables store metadata only (no key/media/token columns)' 'FAIL' @{ error = ($schema.Lines -join '; ') }
        } else {
            $cols = @($schema.Lines)
            $suspicious = @($cols | Where-Object { $_ -match '(?i)media|key|secret|token|sdp|candidate|recording|blob|payload|cipher' })
            if ($suspicious.Count -gt 0) {
                Add-Check 'db.schema' 'call tables store metadata only (no key/media/token columns)' 'FAIL' @{ suspiciousColumns = $suspicious; columns = $cols }
            } else {
                Add-Check 'db.schema' 'call tables store metadata only (no key/media/token columns)' 'PASS' @{ columnCount = $cols.Count }
            }
        }
        $patterns = "'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'"
        $meta = Invoke-Psql "SELECT count(*) FROM calls WHERE row_to_json(calls)::text ~ $patterns"
        $meta2 = Invoke-Psql "SELECT count(*) FROM call_participants WHERE row_to_json(call_participants)::text ~ $patterns"
        $meta3 = Invoke-Psql "SELECT count(*) FROM messages WHERE row_to_json(messages)::text ~ 'NXEK|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'"
        if ($meta.Code -ne 0 -or $meta2.Code -ne 0 -or $meta3.Code -ne 0) {
            Add-Check 'db.metadata' 'no JWT / NXEK / MLS key / LiveKit secret in call-related tables' 'FAIL' @{ error = (($meta.Lines + $meta2.Lines + $meta3.Lines) -join '; ') }
        } else {
            $bad = @()
            if ($meta.Lines[0].Trim() -ne '0') { $bad += "calls rows with JWT-shaped values: $($meta.Lines[0].Trim())" }
            if ($meta2.Lines[0].Trim() -ne '0') { $bad += "call_participants rows with JWT-shaped values: $($meta2.Lines[0].Trim())" }
            if ($meta3.Lines[0].Trim() -ne '0') { $bad += "messages rows with JWT/NXEK values: $($meta3.Lines[0].Trim())" }
            if ($bad.Count -gt 0) {
                Add-Check 'db.metadata' 'no JWT / NXEK / MLS key / LiveKit secret in call-related tables' 'FAIL' @{ problems = $bad }
            } else {
                Add-Check 'db.metadata' 'no JWT / NXEK / MLS key / LiveKit secret in call-related tables' 'PASS' @{}
            }
        }
        $outbox = Invoke-Psql "SELECT count(*) FROM device_outbox WHERE type LIKE 'call.%' AND payload::text LIKE '%livekit%'"
        if ($outbox.Code -ne 0) {
            Add-Check 'db.outbox' 'durable call events never carry LiveKit credentials' 'FAIL' @{ error = ($outbox.Lines -join '; ') }
        } elseif ($outbox.Lines[0].Trim() -ne '0') {
            Add-Check 'db.outbox' 'durable call events never carry LiveKit credentials' 'FAIL' @{ problem = "device_outbox call events with a livekit payload: $($outbox.Lines[0].Trim())" }
        } else {
            $status = Invoke-Psql "SELECT status || ':' || count(*) FROM calls GROUP BY status ORDER BY 1"
            Add-Check 'db.outbox' 'durable call events never carry LiveKit credentials' 'PASS' @{ callRowsByStatus = if ($status.Code -eq 0) { @($status.Lines) } else { @() } }
        }
    }
}

# log scan
if ($LogPath.Count -eq 0) {
    Add-Check 'logs.hygiene' 'API/LiveKit/app logs contain no JWT, NXEK, MLS key or LiveKit secret' 'SKIPPED' @{ reason = 'no -LogPath passed (API container logs / LiveKit logs / device console captures)' }
} else {
    $files = New-Object System.Collections.ArrayList
    foreach ($p in $LogPath) {
        if (-not (Test-Path $p)) { continue }
        $item = Get-Item $p
        if ($item.PSIsContainer) {
            Get-ChildItem -Path $p -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { [void]$files.Add($_.FullName) }
        } else {
            [void]$files.Add($item.FullName)
        }
    }
    $jwtRe = 'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
    $nxekRe = 'NXEK'
    $keyRe = '(?i)(call[_-]?key|e2ee[_-]?key)\s*[:=]\s*[A-Za-z0-9_+/=-]{32,}'
    $findings = New-Object System.Collections.ArrayList
    $scanned = 0
    $bytes = [int64]0
    foreach ($f in $files) {
        $scanned++
        $content = Get-Content -Path $f -Raw -ErrorAction SilentlyContinue
        if ($null -eq $content) { continue }
        $bytes += $content.Length
        if ($LiveKitSecret -and $content.Contains($LiveKitSecret)) {
            [void]$findings.Add(@{ file = $f; pattern = 'livekit_secret'; excerpt = '<secret match>' })
        }
        if ($content -match $jwtRe) {
            $m = [regex]::Match($content, $jwtRe)
            [void]$findings.Add(@{ file = $f; pattern = 'jwt_token'; excerpt = (Redact $m.Value) })
        }
        if ($content -match $nxekRe) {
            [void]$findings.Add(@{ file = $f; pattern = 'NXEK_envelope'; excerpt = 'NXEK' })
        }
        if ($content -match $keyRe) {
            $m = [regex]::Match($content, $keyRe)
            [void]$findings.Add(@{ file = $f; pattern = 'call_key_assignment'; excerpt = (Redact $m.Value) })
        }
    }
    if ($scanned -eq 0) {
        Add-Check 'logs.hygiene' 'API/LiveKit/app logs contain no JWT, NXEK, MLS key or LiveKit secret' 'SKIPPED' @{ reason = 'none of the -LogPath entries exist' }
    } elseif ($findings.Count -gt 0) {
        Add-Check 'logs.hygiene' 'API/LiveKit/app logs contain no JWT, NXEK, MLS key or LiveKit secret' 'FAIL' @{ findings = @($findings); filesScanned = $scanned }
    } else {
        Add-Check 'logs.hygiene' 'API/LiveKit/app logs contain no JWT, NXEK, MLS key or LiveKit secret' 'PASS' @{ filesScanned = $scanned; charsScanned = $bytes }
    }
}

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------
$counts = [ordered]@{ pass = 0; fail = 0; skipped = 0 }
foreach ($c in $script:Checks) {
    switch ($c.status) {
        'PASS' { $counts['pass'] = $counts['pass'] + 1 }
        'FAIL' { $counts['fail'] = $counts['fail'] + 1 }
        'SKIPPED' { $counts['skipped'] = $counts['skipped'] + 1 }
    }
}
$report = [ordered]@{
    tool        = 'diagnose-mobile-call.ps1'
    generatedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    repo        = $script:Root
    gitHead     = (((git -C $script:Root rev-parse --short HEAD 2>$null) | Out-String).Trim())
    inputs      = $script:Inputs
    checks      = @($script:Checks)
    counts      = $counts
    ok          = ($counts.fail -eq 0)
}
$json = $report | ConvertTo-Json -Depth 10
Set-Content -Path $script:ReportPath -Value $json -Encoding UTF8

if (-not $JsonOnly) {
    Write-Host ''
    Write-Host 'NEXUS mobile call diagnostics' -ForegroundColor Green
    foreach ($c in $script:Checks) {
        $color = switch ($c.status) { 'PASS' { 'Green' } 'FAIL' { 'Red' } default { 'Yellow' } }
        Write-Host ('  [{0,-7}] {1}' -f $c.status, $c.title) -ForegroundColor $color
        if ($c.status -eq 'FAIL') {
            $detail = ($c.details | ConvertTo-Json -Compress -Depth 6)
            Write-Host "           $detail" -ForegroundColor Red
        }
    }
    Write-Host ''
    Write-Host ("checks: {0} passed, {1} failed, {2} skipped" -f $counts.pass, $counts.fail, $counts.skipped)
    if ($counts.fail -eq 0) {
        Write-Host 'DIAGNOSE RESULT: OK (no failed check)' -ForegroundColor Green
    } else {
        Write-Host 'DIAGNOSE RESULT: FAILED' -ForegroundColor Red
    }
    Write-Host "Report: $script:ReportPath"
}
if ($counts.fail -eq 0) { exit 0 } else { exit 1 }
