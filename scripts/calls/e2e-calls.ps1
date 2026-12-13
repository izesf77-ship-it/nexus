# NEXUS calls end-to-end harness (Windows host / Windows PowerShell 5.1+ / pwsh 7+).
#
# Brings up the real stack for this repository and proves a 1:1 call between two
# independent accounts/devices end to end:
#
#   PostgreSQL (127.0.0.1:55432, bundled .tools/pg)  -> dedicated database
#   NEXUS API binary (cmd/nexus-mvp)                 -> dual instances:
#                                                       - main: with LiveKit env
#                                                       - control: WITHOUT LiveKit env
#   LiveKit server (pinned v1.13.9, downloaded)      -> real SFU + real WebRTC
#   two headless Chromium/Edge clients (livekit-client) + Node driver
#
# What the Node driver exercises (see scripts/calls/run-two-client-calls.mjs):
#   accounts/device sessions over the real API, call create/accept/reject paths,
#   LiveKit JWT claims + HMAC, WS call signalling, busy/idempotency/authz,
#   real audio+video publish/subscribe measured from decoded output,
#   E2EE with real MLS-derived keys (same key decrypts, wrong key fails closed),
#   reconnect with a fresh token + re-derived key, SFU token enforcement,
#   WS reconnect backlog, and a no-leak scan of PostgreSQL + API/SFU logs.
#
# Usage (from the repo root):
#   powershell -ExecutionPolicy Bypass -File scripts\calls\e2e-calls.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\calls\e2e-calls.ps1 -SkipLiveKit
#   powershell -ExecutionPolicy Bypass -File scripts\calls\e2e-calls.ps1 -Dsn 'postgres://...'
#   powershell -ExecutionPolicy Bypass -File scripts\calls\e2e-calls.ps1 -KeepServices
#
# -SkipLiveKit runs everything up to and including token issuance + signalling
# validation and reports the media phases SKIPPED with the exact blocker; it does
# not fake a media server.
#
# Requirements:
#   .tools/go/bin/go.exe          Go toolchain used to build cmd/nexus-mvp
#   .tools/pg/dist/pgsql          PostgreSQL binaries (unless -Dsn is passed)
#   node 20+ on PATH             driver + official livekit-client 2.26.3
#   Chromium/Edge or -BrowserPath for the two real client pages
#   Rust cargo (optional)         builds scripts/calls/keygen for MLS E2EE keys
#   Network (optional)            first run downloads the pinned LiveKit release
#
# Exit code 0 = every executed phase passed. Any failed assertion -> 1. Skipped
# phases are printed with their blocker and never counted as passes.

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [int]$Port = 55432,
    [string]$PgUser = 'postgres',
    [string]$Database = 'nexus_calls_e2e',
    [string]$Dsn = '',
    [int]$ApiPort = 18080,
    [int]$LiveKitPort = 7880,
    [string]$LiveKitVersion = 'v1.13.9',
    [string]$LiveKitBin = '',
    [string]$BrowserPath = '',
    [string]$NpmDir = '',
    [string]$ReportDir = '',
    [string]$NodeExe = 'node',
    [switch]$SkipLiveKit,
    [switch]$SkipBrowser,
    [switch]$SkipCargoBuild,
    [switch]$SkipDownload,
    [switch]$SkipApiBuild,
    [switch]$ReuseDb,
    [switch]$KeepServices
)

$ErrorActionPreference = 'Continue'
# Windows PowerShell 5.1 does not always populate $PSScriptRoot while binding
# param defaults (e.g. `powershell -File` from another directory); resolve the
# repository root here instead.
$script:ScriptDir = $PSScriptRoot
if (-not $script:ScriptDir) { $script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent $script:ScriptDir) }
$script:Root = (Resolve-Path $RepoRoot).Path
$script:HarnessRoot = Join-Path $script:Root '.tools/call-harness'
$script:BinDir = Join-Path $script:HarnessRoot 'bin'
$script:LogDir = if ($ReportDir) { $ReportDir } else { Join-Path $script:HarnessRoot 'logs' }
$script:PgBinDir = Join-Path $script:Root '.tools/pg/dist/pgsql/bin'
$script:Psql = Join-Path $script:PgBinDir 'psql.exe'
$script:PgDump = Join-Path $script:PgBinDir 'pg_dump.exe'
$script:PgCtl = Join-Path $script:PgBinDir 'pg_ctl.exe'
$script:PgIsReady = Join-Path $script:PgBinDir 'pg_isready.exe'
$script:PgData = Join-Path $script:Root '.tools/pg/data'
$script:PgLog = Join-Path $script:Root '.tools/pg/pg.log'
$script:Go = Join-Path $script:Root '.tools/go/bin/go.exe'
$script:ApiExe = if ($IsWindows -or $env:OS -eq 'Windows_NT') { Join-Path $script:BinDir 'nexus-mvp.exe' } else { Join-Path $script:BinDir 'nexus-mvp' }
$script:ApiNoLkPort = $ApiPort + 1
$script:KeygenExe = if ($IsWindows -or $env:OS -eq 'Windows_NT') {
    Join-Path $script:HarnessRoot 'rust-target/debug/nexus-call-keygen.exe'
} else {
    Join-Path $script:HarnessRoot 'rust-target/debug/nexus-call-keygen'
}
$script:Processes = New-Object System.Collections.ArrayList
$script:RunId = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmss') + '-' + -join ((1..6) | ForEach-Object { '0123456789abcdef'[(Get-Random -Maximum 16)] })
$script:Failures = New-Object System.Collections.ArrayList
$script:Evidence = New-Object System.Collections.ArrayList

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "=== $Text ===" -ForegroundColor Cyan
}

function Fail([string]$Text) {
    Write-Host "FAIL: $Text" -ForegroundColor Red
    [void]$script:Failures.Add($Text)
}

function New-Dir([string]$Path) {
    if (-not (Test-Path $Path)) { New-Item -ItemType Directory -Force -Path $Path | Out-Null }
}

function Wait-Tcp([string]$HostName, [int]$TcpPort, [int]$TimeoutSeconds = 60) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $async = $client.BeginConnect($HostName, $TcpPort, $null, $null)
            if ($async.AsyncWaitHandle.WaitOne(500) -and $client.Connected) { $client.Close(); return $true }
        } catch {
        } finally {
            try { $client.Close() } catch {}
        }
        Start-Sleep -Milliseconds 200
    }
    return $false
}

function Start-TrackedProcess([string]$File, [string[]]$Arguments, [string]$StdOut, [string]$StdErr) {
    if (-not $Arguments -or $Arguments.Count -eq 0) { $Arguments = @() }
    $proc = Start-Process -FilePath $File -ArgumentList $Arguments -RedirectStandardOutput $StdOut -RedirectStandardError $StdErr -PassThru -NoNewWindow
    [void]$script:Processes.Add($proc)
    return $proc
}

function Stop-TrackedProcesses {
    foreach ($proc in $script:Processes) {
        try {
            if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
        } catch {}
    }
    $script:Processes = New-Object System.Collections.ArrayList
}

function Invoke-Native([string]$File, [string[]]$Arguments) {
    Write-Host "> $File $($Arguments -join ' ')" -ForegroundColor DarkGray
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $File @Arguments 2>&1 | ForEach-Object { Write-Host $_ }
    $code = $LASTEXITCODE
    $ErrorActionPreference = $previous
    return $code
}

function Read-KeySecret {
    $file = Join-Path $script:HarnessRoot 'livekit-key.txt'
    if (Test-Path $file) {
        $lines = Get-Content $file
        $key = (($lines | Where-Object { $_ -like 'KEY=*' }) -replace '^KEY=', '')
        $secret = (($lines | Where-Object { $_ -like 'SECRET=*' }) -replace '^SECRET=', '')
        if ($key -and $secret -and $secret.Length -ge 32) { return @{ Key = $key; Secret = $secret } }
    }
    $alphabet = '0123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz'
    $key = 'LK' + -join ((1..18) | ForEach-Object { $alphabet[(Get-Random -Maximum $alphabet.Length)] })
    $secret = -join ((1..48) | ForEach-Object { '0123456789abcdef'[(Get-Random -Maximum 16)] })
    Set-Content -Path $file -Value ("KEY=$key`nSECRET=$secret") -Encoding ascii
    return @{ Key = $key; Secret = $secret }
}

function Write-LiveKitConfig([hashtable]$Keys) {
    $path = Join-Path $script:HarnessRoot 'livekit.yaml'
    $lines = @(
        "port: $LiveKitPort",
        'bind_addresses:',
        '  - "127.0.0.1"',
        'rtc:',
        "  tcp_port: $($LiveKitPort + 1)",
        "  udp_port: $($LiveKitPort + 2)",
        '  use_external_ip: false',
        '  node_ip: 127.0.0.1',
        'turn:',
        '  enabled: false',
        'keys:',
        "  $($Keys.Key): $($Keys.Secret)",
        'room:',
        '  auto_create: true',
        '  max_participants: 2',
        'logging:',
        '  level: info'
    )
    Set-Content -Path $path -Value ($lines -join "`n") -Encoding ascii
    return $path
}

function Get-LiveKitRelease {
    if ($SkipDownload) {
        if ($LiveKitBin -and (Test-Path $LiveKitBin)) { return (Resolve-Path $LiveKitBin).Path }
        throw '-SkipDownload was passed but no LiveKit binary is available (-LiveKitBin or .tools/call-harness/livekit)'
    }
    $isWin = ($env:OS -eq 'Windows_NT')
    $arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
    $archName = 'amd64'
    if ("$arch" -match 'Arm64') { $archName = 'arm64' }
    if ("$arch" -match 'Arm') { $archName = 'armv7' }
    if ($isWin) {
        $asset = "livekit_$($LiveKitVersion.TrimStart('v'))_windows_$archName.zip"
    } elseif ($env:OS -ne 'Windows_NT' -and $env:OSTYPE -match 'darwin') {
        $asset = "livekit_$($LiveKitVersion.TrimStart('v'))_darwin_$archName.tar.gz"
    } else {
        $asset = "livekit_$($LiveKitVersion.TrimStart('v'))_linux_$archName.tar.gz"
    }
    New-Dir $script:HarnessRoot
    $destDir = Join-Path $script:HarnessRoot 'livekit'
    $extracted = Join-Path $destDir 'livekit-server.exe'
    if (-not $isWin) { $extracted = Join-Path $destDir 'livekit-server' }
    if (Test-Path $extracted) {
        Write-Host "LiveKit server already present: $extracted"
        return $extracted
    }
    $base = "https://github.com/livekit/livekit/releases/download/$LiveKitVersion"
    $archive = Join-Path $script:HarnessRoot $asset
    $checksums = Join-Path $script:HarnessRoot 'livekit-checksums.txt'
    Write-Host "Downloading $base/$asset ..."
    Invoke-WebRequest -Uri "$base/checksums.txt" -OutFile $checksums -UseBasicParsing -TimeoutSec 60
    Invoke-WebRequest -Uri "$base/$asset" -OutFile $archive -UseBasicParsing -TimeoutSec 600
    $expectedLine = (Get-Content $checksums | Where-Object { $_ -match [regex]::Escape($asset) })
    if ($expectedLine) {
        $expected = ($expectedLine -split '\s+')[0].ToLower()
        $actual = (Get-FileHash $archive -Algorithm SHA256).Hash.ToLower()
        if ($actual -ne $expected) { throw "LiveKit asset checksum mismatch: got $actual want $expected" }
        Write-Host "LiveKit asset SHA256 verified: $actual"
    } else {
        Write-Host 'WARNING: no checksum line for this asset; recording digest only' -ForegroundColor Yellow
    }
    New-Dir $destDir
    if ($asset.EndsWith('.zip')) {
        Expand-Archive -Path $archive -DestinationPath $destDir -Force
    } else {
        & tar -xzf $archive -C $destDir
        if ($LASTEXITCODE -ne 0) { throw "tar failed to extract $archive" }
        & chmod +x $extracted 2>$null
    }
    if (-not (Test-Path $extracted)) { throw "LiveKit server binary not found after extraction: $extracted" }
    return $extracted
}

function Wait-PostgresReady([int]$TcpPort, [int]$TimeoutSeconds = 90) {
    # TCP accept != "ready for connections": a freshly started postmaster
    # listens before recovery finishes and rejects logins with
    # `the database system is starting up`. pg_isready is the only correct
    # readiness signal (the previous Wait-Tcp made the first psql commands
    # race recovery and their errors were swallowed by 2>$null).
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        & $script:PgIsReady -h 127.0.0.1 -p $TcpPort -q 2>$null
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Milliseconds 300
    }
    return $false
}

function Invoke-Migrations([string]$DatabaseName) {
    # Migrations are UTF-8 and later ones contain non-ASCII comments. Windows
    # PowerShell 5.1 pipes strings into a native process using $OutputEncoding,
    # which is us-ascii in a plain `powershell -File` host, so `$lines | psql -f -`
    # corrupts them. Write the goose Up section to a UTF-8 file and let psql read
    # the file itself (encoding is then handled by psql, not PowerShell).
    $tmpDir = Join-Path $script:HarnessRoot 'tmp'
    New-Dir $tmpDir
    foreach ($file in (Get-ChildItem (Join-Path $script:Root 'migrations') -Filter '*.sql' | Sort-Object Name)) {
        $lines = [System.IO.File]::ReadAllLines($file.FullName, [System.Text.Encoding]::UTF8)
        $downAt = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^-- \+goose Down') { $downAt = $i; break }
        }
        if ($downAt -ge 0) { $up = $lines[0..($downAt - 1)] } else { $up = $lines }
        $tmpSql = Join-Path $tmpDir ("migrate-{0}-{1}.sql" -f $file.Name, [guid]::NewGuid().ToString('N'))
        [System.IO.File]::WriteAllLines($tmpSql, $up, (New-Object System.Text.UTF8Encoding($false)))
        try {
            & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d $DatabaseName -v ON_ERROR_STOP=1 -q -f $tmpSql 2>&1 |
                ForEach-Object { Write-Host "    $_" }
            if ($LASTEXITCODE -ne 0) {
                throw "migration $($file.Name) failed on database $DatabaseName (psql exit $LASTEXITCODE); re-run without -ReuseDb"
            }
        } finally {
            Remove-Item $tmpSql -Force -ErrorAction SilentlyContinue
        }
        Write-Host "  applied $($file.Name)"
    }
}

function Initialize-Postgres {
    if ($Dsn) {
        Write-Host "Using caller-provided DSN: $Dsn (database must already be migrated; the harness truncates nothing but creates its own accounts/calls)"
        return @{ Dsn = $Dsn; External = $true }
    }
    if (-not (Test-Path $script:Psql)) {
        throw "PostgreSQL binaries not found at $script:PgBinDir; pass -Dsn 'postgres://user@host:port/db?sslmode=disable' on CI"
    }
    Write-Step "PostgreSQL on 127.0.0.1:$Port"
    $ready = $false
    & $script:PgIsReady -h 127.0.0.1 -p $Port -q 2>$null
    if ($LASTEXITCODE -eq 0) {
        $ready = $true
        Write-Host 'PostgreSQL already running.'
    }
    if (-not $ready) {
        Write-Host 'Starting bundled PostgreSQL cluster...'
        New-Dir (Split-Path -Parent $script:PgLog)
        $ctlOut = Join-Path $script:LogDir 'pg-ctl.out.log'
        $ctlErr = Join-Path $script:LogDir 'pg-ctl.err.log'
        # Start-Process -ArgumentList joins an array with single spaces without
        # quoting the elements; on Windows PowerShell 5.1 that turns
        # `-o "-p 55432"` into `-o -p 55432` and pg_ctl fails with
        # `unrecognized mode of operation "55432"`. Pass one correctly quoted
        # argument line instead (works on PS 5.1 and pwsh 7).
        $pgArgLine = '-D "{0}" -l "{1}" -o "-p {2}" -w -t 60 start' -f $script:PgData, $script:PgLog, $Port
        # Do NOT use -Wait here: Start-Process -Wait waits for the whole process
        # tree, and pg_ctl leaves the postgres server running as a descendant, so
        # the script would hang forever. Start it asynchronously and poll TCP.
        Start-Process -FilePath $script:PgCtl -ArgumentList $pgArgLine -NoNewWindow -RedirectStandardOutput $ctlOut -RedirectStandardError $ctlErr | Out-Null
        if (-not (Wait-PostgresReady $Port 90)) {
            $detail = ''
            if (Test-Path $ctlErr) { $detail = (Get-Content $ctlErr -Raw).Trim() }
            throw "PostgreSQL did not become ready for connections on port $Port; see $script:PgLog / $ctlErr. $detail"
        }
        Write-Host 'PostgreSQL started.'
    }
    $env:PGCLIENTENCODING = 'UTF8'
    $exists = (& $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -Atc "SELECT count(*) FROM pg_database WHERE datname='$Database'" 2>$null)
    if ($ReuseDb -and $exists -and $exists.Trim() -eq '1') {
        Write-Host "Reusing existing database $Database (-ReuseDb)."
    } else {
        Write-Host "Re-creating database $Database..."
        & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS `"$Database`" WITH (FORCE)" 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "DROP DATABASE $Database failed (psql exit $LASTEXITCODE)" }
        & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE `"$Database`"" 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "CREATE DATABASE $Database failed (psql exit $LASTEXITCODE)" }
    }
    $migrated = (& $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d $Database -Atc "SELECT count(*) FROM pg_tables WHERE schemaname='public' AND tablename='users'" 2>$null)
    if (-not $migrated -or $migrated.Trim() -ne '1') {
        Write-Host 'Applying migrations (goose Up sections)...'
        Invoke-Migrations $Database
    } else {
        Write-Host "Database $Database already migrated."
    }
    # The no-LiveKit control API gets its own database so its dispatcher cannot
    # race the main instance's live deliveries.
    $controlDb = "${Database}_nolk"
    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS `"$controlDb`" WITH (FORCE)" 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "DROP DATABASE $controlDb failed (psql exit $LASTEXITCODE)" }
    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE `"$controlDb`"" 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "CREATE DATABASE $controlDb failed (psql exit $LASTEXITCODE)" }
    Invoke-Migrations $controlDb
    return @{
        Dsn       = "postgres://$PgUser@127.0.0.1:$Port/${Database}?sslmode=disable"
        ControlDsn = "postgres://$PgUser@127.0.0.1:$Port/${controlDb}?sslmode=disable"
        External  = $false
    }
}

function Initialize-NodeDeps {
    Write-Step 'Node harness dependencies'
    $nmDir = if ($NpmDir) { $NpmDir } else { Join-Path $script:HarnessRoot 'npm' }
    New-Dir $nmDir
    $packageJson = Join-Path $nmDir 'package.json'
    Copy-Item -Path (Join-Path $script:Root 'scripts/calls/package.json') -Destination $packageJson -Force
    $haveSdk = Test-Path (Join-Path $nmDir 'node_modules/livekit-client/dist/livekit-client.esm.mjs')
    $havePw = Test-Path (Join-Path $nmDir 'node_modules/playwright-core/package.json')
    if ($haveSdk -and $havePw) {
        Write-Host "Harness npm modules already installed in $nmDir"
    } else {
        Write-Host 'Installing pinned livekit-client + playwright-core into the harness directory...'
        $npmCmd = (Get-Command npm.cmd -ErrorAction SilentlyContinue)
        if (-not $npmCmd) {
            $npmCmd = (Get-Command npm -ErrorAction SilentlyContinue)
        }
        if (-not $npmCmd) { throw 'npm is required (node/npm on PATH)' }
        Push-Location $nmDir
        try {
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            & $npmCmd.Source install --no-audit --no-fund 2>&1 | ForEach-Object { Write-Host $_ }
            $ErrorActionPreference = $previous
            if ($LASTEXITCODE -ne 0) { throw "npm install failed in $nmDir" }
        } finally {
            Pop-Location
        }
    }
    return $nmDir
}

function Initialize-ApiBinary {
    Write-Step 'Build NEXUS API binary (cmd/nexus-mvp)'
    New-Dir $script:BinDir
    if ($SkipApiBuild -and (Test-Path $script:ApiExe)) {
        Write-Host "Using existing API binary: $script:ApiExe"
        return
    }
    if (-not (Test-Path $script:Go)) { throw "Go toolchain not found at $script:Go" }
    $env:GOPATH = Join-Path $script:Root '.tools/gopath'
    $env:GOCACHE = Join-Path $script:Root '.tools/gocache'
    $env:GOTMPDIR = Join-Path $script:Root '.tools/tmp'
    Push-Location $script:Root
    try {
        $code = Invoke-Native $script:Go @('build', '-o', $script:ApiExe, './cmd/nexus-mvp')
        if ($code -ne 0) { throw "go build ./cmd/nexus-mvp failed (exit $code)" }
    } finally {
        Pop-Location
    }
    Write-Host "API binary: $script:ApiExe"
}

function Initialize-Keygen {
    if ($SkipCargoBuild) {
        if (Test-Path $script:KeygenExe) { return $true }
        return $false
    }
    $cargo = (Get-Command cargo -ErrorAction SilentlyContinue)
    if (-not $cargo) {
        Write-Host 'WARNING: cargo not found; MLS-derived E2EE phases will be reported as SKIPPED' -ForegroundColor Yellow
        return $false
    }
    Write-Step 'Build MLS call-keygen helper (scripts/calls/keygen)'
    $env:CARGO_TARGET_DIR = Join-Path $script:HarnessRoot 'rust-target'
    Push-Location (Join-Path $script:Root 'scripts/calls/keygen')
    try {
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & $cargo.Source build 2>&1 | ForEach-Object { Write-Host $_ }
        $code = $LASTEXITCODE
        $ErrorActionPreference = $previous
        if ($code -ne 0) {
            Write-Host 'WARNING: cargo build of the keygen helper failed; E2EE phases will be SKIPPED' -ForegroundColor Yellow
            return $false
        }
    } finally {
        Pop-Location
    }
    return (Test-Path $script:KeygenExe)
}

function Detect-Browser {
    if ($BrowserPath) { return $BrowserPath }
    $candidates = @(
        'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
        'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
        'C:\Program Files\Google\Chrome\Application\chrome.exe',
        'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe',
        '/usr/bin/google-chrome',
        '/usr/bin/chromium',
        '/usr/bin/chromium-browser',
        '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
        '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge'
    )
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    return ''
}

function Set-ApiEnvironment([hashtable]$Keys, [hashtable]$Pg, [bool]$WithLiveKit, [int]$ListenPort) {
    $env:NEXUS_DATABASE_URL = if ($WithLiveKit) { $Pg.Dsn } else { $Pg.ControlDsn }
    $env:NEXUS_ADDR = "127.0.0.1:$ListenPort"
    $env:NEXUS_BLOB_DIR = Join-Path $script:HarnessRoot ('blobs-' + $ListenPort)
    $env:NEXUS_EMAIL_PROVIDER = 'file'
    $env:NEXUS_EMAIL_FILE_DIR = Join-Path $script:HarnessRoot 'mail'
    $env:NEXUS_EMAIL_FROM = 'noreply@nexus.local'
    $env:NEXUS_OTP_PEPPER = '0123456789abcdef0123456789abcdef'
    if ($WithLiveKit) {
        $env:NEXUS_LIVEKIT_API_KEY = $Keys.Key
        $env:NEXUS_LIVEKIT_API_SECRET = $Keys.Secret
        $env:NEXUS_LIVEKIT_URL = "ws://127.0.0.1:$LiveKitPort"
    } else {
        $env:NEXUS_LIVEKIT_API_KEY = ''
        $env:NEXUS_LIVEKIT_API_SECRET = ''
        $env:NEXUS_LIVEKIT_URL = ''
    }
}

function Show-CapturedLogs {
    foreach ($name in @('api.out.log', 'api.err.log', 'livekit.err.log', 'livekit.out.log', 'api-nolk.err.log')) {
        $path = Join-Path $script:LogDir $name
        if (Test-Path $path) {
            [void]$script:Evidence.Add($path)
        }
    }
}

function Invoke-PostRunLogScan([hashtable]$Keys) {
    Write-Step 'Post-run log scan (defense in depth)'
    $patterns = @{}
    if ($Keys.Secret) { $patterns['livekit_api_secret'] = [regex]::Escape($Keys.Secret) }
    $patterns['jwt_token'] = 'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
    $clean = $true
    $logsToScan = @('api.out.log', 'api.err.log', 'api-nolk.err.log')
    if (-not $SkipLiveKit) { $logsToScan += @('livekit.err.log', 'livekit.out.log') }
    foreach ($name in $logsToScan) {
        $path = Join-Path $script:LogDir $name
        if (-not (Test-Path $path)) { continue }
        $text = Get-Content $path -Raw -ErrorAction SilentlyContinue
        if (-not $text) { continue }
        foreach ($label in $patterns.Keys) {
            if ($text -match $patterns[$label]) {
                Fail "log scan: '$label' pattern found in $name"
                $clean = $false
            }
        }
        Write-Host ("  scanned {0} ({1} bytes): OK" -f $name, $text.Length)
    }
    if ($clean) { Write-Host '  no secret/JWT material found in service logs.' -ForegroundColor Green }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
try {
    New-Dir $script:LogDir
    New-Dir $script:HarnessRoot
    $gitSha = 'unknown'
    Push-Location $script:Root
    try {
        $gitSha = (& git rev-parse --short HEAD 2>$null)
        if ($LASTEXITCODE -ne 0) { $gitSha = 'unknown' }
    } catch { $gitSha = 'unknown' }
    Pop-Location

    Write-Host 'NEXUS calls end-to-end harness' -ForegroundColor Green
    Write-Host "repo=$($script:Root) sha=$gitSha run=$($script:RunId) logdir=$($script:LogDir)"
    [void]$script:Evidence.Add((Join-Path $script:LogDir 'two-client-calls-report.json'))

    # 1. PostgreSQL + migrations.
    $pg = Initialize-Postgres

    # 2. Node deps, API binary, keygen helper, browser, LiveKit.
    $nmDir = Initialize-NodeDeps
    Initialize-ApiBinary
    $keygenBuilt = Initialize-Keygen
    if ($SkipBrowser) {
        Write-Host 'Browser phases skipped (-SkipBrowser); real media will be reported SKIPPED.' -ForegroundColor Yellow
        $browser = ''
    } else {
        $browser = Detect-Browser
        if (-not $browser) {
            Write-Host 'WARNING: no Chromium/Edge found; real media phases will be SKIPPED (pass -BrowserPath)' -ForegroundColor Yellow
            $SkipBrowser = $true
        } else {
            Write-Host "Browser for the two real clients: $browser"
        }
    }

    $keys = Read-KeySecret
    $livekitExe = ''
    if (-not $SkipLiveKit) {
        Write-Step "LiveKit server $LiveKitVersion"
        $livekitExe = Get-LiveKitRelease
        $livekitConfig = Write-LiveKitConfig $keys
        $lkOut = Join-Path $script:LogDir 'livekit.out.log'
        $lkErr = Join-Path $script:LogDir 'livekit.err.log'
        $lkProc = Start-TrackedProcess $livekitExe @('--config', $livekitConfig) $lkOut $lkErr
        if (-not (Wait-Tcp '127.0.0.1' $LiveKitPort 60)) {
            throw "LiveKit did not listen on 127.0.0.1:$LiveKitPort; see $lkErr"
        }
        Write-Host "LiveKit up (pid $($lkProc.Id), ws://127.0.0.1:$LiveKitPort)."
        Write-Host "  server version: $(& $livekitExe --version 2>$null)"
    } else {
        Write-Host 'LiveKit skipped (-SkipLiveKit): media/E2EE/token-enforcement phases will be SKIPPED with a blocker.' -ForegroundColor Yellow
    }

    # 3. Control API instance WITHOUT LiveKit env (own database) for the 503 check.
    Write-Step 'No-LiveKit control API (fail-closed check)'
    $apiNoLkExe = $script:ApiExe
    Set-ApiEnvironment $keys $pg $false $script:ApiNoLkPort
    $nolkOut = Join-Path $script:LogDir 'api-nolk.out.log'
    $nolkErr = Join-Path $script:LogDir 'api-nolk.err.log'
    $nolkProc = Start-TrackedProcess $apiNoLkExe @('--addr', "127.0.0.1:$script:ApiNoLkPort") $nolkOut $nolkErr
    if (-not (Wait-Tcp '127.0.0.1' $script:ApiNoLkPort 60)) { throw "no-LiveKit API did not start; see $nolkErr" }
    $nolkResult = Join-Path $script:LogDir 'no-livekit-check.json'
    $env:API_URL_NO_LIVEKIT = "http://127.0.0.1:$script:ApiNoLkPort"
    $env:MAIL_DIR = Join-Path $script:HarnessRoot 'mail'
    $env:REPORT_DIR = $script:LogDir
    $env:NOLK_RESULT = $nolkResult
    $nolkScript = Join-Path $script:Root 'scripts/calls/no-livekit-check.mjs'
    Push-Location $script:Root
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $NodeExe $nolkScript 2>&1 | ForEach-Object { Write-Host $_ }
    $nolkCode = $LASTEXITCODE
    $ErrorActionPreference = $previous
    Pop-Location
    if (-not (Test-Path $nolkResult)) { Fail 'no-livekit check produced no result JSON' }
    if ($nolkCode -ne 0) { Fail "no-livekit check failed (exit $nolkCode)" }
    Stop-Process -Id $nolkProc.Id -Force -ErrorAction SilentlyContinue
    Write-Host "No-LiveKit control API result: $nolkResult"

    # 4. Main API with the real LiveKit configuration.
    Write-Step 'NEXUS API (real PostgreSQL + LiveKit configuration)'
    Set-ApiEnvironment $keys $pg $true $ApiPort
    $apiOut = Join-Path $script:LogDir 'api.out.log'
    $apiErr = Join-Path $script:LogDir 'api.err.log'
    $apiProc = Start-TrackedProcess $script:ApiExe @('--addr', "127.0.0.1:$ApiPort") $apiOut $apiErr
    if (-not (Wait-Tcp '127.0.0.1' $ApiPort 60)) { throw "NEXUS API did not start; see $apiErr" }
    Write-Host "NEXUS API up (pid $($apiProc.Id), http://127.0.0.1:$ApiPort)."

    # 5. Two-real-client driver.
    Write-Step 'Run Node two-client call driver'
    $env:REPO_ROOT = $script:Root
    $env:GIT_SHA = $gitSha
    $env:RUN_ID = $script:RunId
    $env:NPM_DIR = $nmDir
    $env:WEB_DIR = Join-Path $script:Root 'scripts/calls/web'
    $env:API_URL = "http://127.0.0.1:$ApiPort"
    $env:LIVEKIT_URL = "ws://127.0.0.1:$LiveKitPort"
    $env:LIVEKIT_KEY = $keys.Key
    $env:LIVEKIT_SECRET = $keys.Secret
    $env:MAIL_DIR = Join-Path $script:HarnessRoot 'mail'
    $env:REPORT_DIR = $script:LogDir
    $env:API_LOG = $apiOut
    $env:API_LOG_NO_LIVEKIT = $nolkErr
    $env:LIVEKIT_LOG = Join-Path $script:LogDir 'livekit.err.log'
    $env:KEYGEN_BIN = if ($keygenBuilt) { $script:KeygenExe } else { '' }
    $env:PSQL_BIN = if (Test-Path $script:Psql) { $script:Psql } else { '' }
    $env:PG_DUMP_BIN = if (Test-Path $script:PgDump) { $script:PgDump } else { '' }
    $env:PG_DSN = if ($pg.Dsn) { $pg.Dsn } else { '' }
    $env:BROWSER_PATH = $browser
    $env:SKIP_BROWSER = if ($SkipBrowser) { '1' } else { '0' }
    $env:SKIP_LIVEKIT = if ($SkipLiveKit) { '1' } else { '0' }
    $env:SKIP_KEYGEN = if ($keygenBuilt) { '0' } else { '1' }
    $driverLog = Join-Path $script:LogDir 'driver.console.log'
    $driverScript = Join-Path $script:Root 'scripts/calls/run-two-client-calls.mjs'
    # Never let the wrappers read a stale report from a previous run if the
    # driver crashes before writing a new one.
    Remove-Item (Join-Path $script:LogDir 'two-client-calls-report.json') -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $script:LogDir 'two-client-calls-summary.txt') -ErrorAction SilentlyContinue
    Push-Location $script:Root
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    if ($NodeExe -eq 'node') {
        & node $driverScript 2>&1 | Tee-Object -FilePath $driverLog
    } else {
        & $NodeExe $driverScript 2>&1 | Tee-Object -FilePath $driverLog
    }
    $driverCode = $LASTEXITCODE
    $ErrorActionPreference = $previous
    Pop-Location

    # 6. Post-run scans (services still up: logs are complete for the run).
    Invoke-PostRunLogScan $keys

    Write-Step 'Result'
    $reportJson = Join-Path $script:LogDir 'two-client-calls-report.json'
    $summaryTxt = Join-Path $script:LogDir 'two-client-calls-summary.txt'
    if (Test-Path $summaryTxt) { Get-Content $summaryTxt }
    if (Test-Path $reportJson) {
        $summary = Get-Content $reportJson -Raw | ConvertFrom-Json
        Write-Host ''
        Write-Host ("phases: {0} executed, {1} skipped, {2} failed" -f $summary.counts.phasesExecuted, $summary.counts.phasesSkipped, $summary.counts.phasesFailed)
        if ($summary.blockers -and $summary.blockers.Count -gt 0) {
            Write-Host 'blockers / skips:' -ForegroundColor Yellow
            $summary.blockers | ForEach-Object { Write-Host "  - $_" }
        }
    } else {
        Fail "driver produced no report at $reportJson"
    }
    if ($driverCode -ne 0) { Fail "call driver failed (exit $driverCode); see $driverLog" }
    if ($script:Failures.Count -gt 0) {
        Write-Host ''
        Write-Host "HARNESS RESULT: FAILED ($($script:Failures.Count) problem(s))" -ForegroundColor Red
        foreach ($f in $script:Failures) { Write-Host "  - $f" -ForegroundColor Red }
        $exitCode = 1
    } else {
        Write-Host ''
        Write-Host 'HARNESS RESULT: ALL EXECUTED PHASES PASSED' -ForegroundColor Green
        $exitCode = 0
    }
    Write-Host "Report: $reportJson"
    Write-Host "Logs:   $($script:LogDir)"
    Write-Host "Driver console log: $driverLog"
} catch {
    Fail "harness error: $($_.Exception.Message)"
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    $exitCode = 1
} finally {
    if (-not $KeepServices) {
        Stop-TrackedProcesses
    } else {
        Write-Host 'Services left running (-KeepServices).'
        foreach ($p in $script:Processes) { Write-Host "  pid $($p.Id): $($p.ProcessName)" }
    }
}
exit $exitCode







