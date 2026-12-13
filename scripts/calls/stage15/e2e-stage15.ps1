# NEXUS stage-15 independent end-to-end QA orchestrator (Windows host).
#
# This is the executable stage-15 verification pass. It runs the real local
# stack (PostgreSQL 17 from .tools/pg, the real cmd/nexus-mvp API, real
# WebSockets, real nexus-crypto MLS clients and, for the media plane, the pinned
# LiveKit v1.13.9 server + two real headless browsers) and writes one
# machine-readable summary.
#
# Stage-15 matrix covered here:
#   1. Call identity: two accounts x two devices; every call event
#      (invite/accept/reject/cancel/end) must carry a recipient-relative Peer on
#      every device (A devices -> B, B devices -> A, never self for the callee),
#      in REST, over the real WS and in the PostgreSQL outbox rows.
#      -> scripts/calls/stage15/verify-call-identity.mjs
#   2. E2EE handshake matrix: two independent MLS clients, call-key export,
#      NXEK envelope delivered as an opaque MLS application and verified by the
#      peer, wrong-call rejection, real-media SDK E2EE (browser), the
#      peer-confirmed gate (static stage-12 verifier + CI-gated Swift tests).
#      -> scripts/calls/stage15/verify-message-delivery.mjs (protocol)
#      -> scripts/calls/e2e-calls.ps1 (real LiveKit media)
#      -> scripts/calls/stage15/build-e2ee-matrix.mjs (matrix + cause classes)
#   3. Message delivery: new MLS group vs existing group, commit+application,
#      offline/reconnect (WS since_seq=0), REST history recovery (DESC ordering),
#      duplicate idempotency, original-text decryption, unread semantics
#      (commit excluded, NXEK counted server-side because it is opaque), read
#      cursor monotonicity, unread/read persistence across an API process
#      restart, and no plaintext/key/envelope leakage.
#   4. Toolchain regression: Rust crypto suite (both feature variants), Go
#      internal/mvp, Go internal/poc/delivery, MLS two-client E2E, browser E2E,
#      iOS/Android CI evidence for the final SHA.
#
# Every phase is EXECUTED_PASS / EXECUTED_FAIL / SKIPPED / BLOCKED with the exact
# blocker. A skipped/blocked row is NEVER counted as a pass; the final line then
# says EXECUTED_PASS_WITH_SKIPS and lists the blockers. Physical two-device
# execution and the local Swift/Kotlin XCTest run remain BLOCKED on this host
# (no devices, no Xcode/Android SDK); the CI phase records whether the real
# workflows actually executed the tests for the final SHA.
#
# Usage (repo root):
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\stage15\e2e-stage15.ps1
#   ... -SkipBrowser -SkipCi             (fast local regression pass)
#   ... -CiSha <final-40-hex-sha> -CiWaitMinutes 120
#
# Requirements: .tools/go + .tools/pg (or -Dsn), cargo, node 20+, the LiveKit
# binary under .tools/call-harness/livekit, Playwright Chromium and
# .tools/call-harness/npm node_modules (installed by scripts/calls/e2e-calls.ps1).
# Everything is written under the report dir (git-ignored). Scripts and docs are
# left uncommitted by this QA pass.

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$ReportDir = '',
    [int]$Port = 55432,
    [string]$PgUser = 'postgres',
    [string]$CargoTargetDir = '.tools/stage15/cargo-target',
    [int]$ApiPort = 18093,
    [string]$TemplateDatabase = 'nexus_stage15_template',
    [string]$IdentityDatabase = 'nexus_stage15_identity',
    [string]$MessageDatabase = 'nexus_stage15_msg',
    [string]$BrowserDatabase = 'nexus_stage15_calls',
    [string]$GoMvpDatabase = 'nexus_stage15_go_mvp',
    [string]$GoPocDatabase = 'nexus_stage15_go_poc',
    [string]$MlsDatabase = 'nexus_stage15_mls',
    [int]$RustMinWithFeature = 85,
    [int]$RustMinWithoutFeature = 83,
    [int]$RustFeatureDelta = 2,
    [int]$RustJobs = 2,
    [int]$GoRetries = 1,
    [string]$CiSha = '',
    [int]$CiWaitMinutes = 0,
    [string]$CiRequired = 'ios-unsigned-ipa,android-apk',
    [switch]$SkipStatic,
    [switch]$SkipRust,
    [switch]$SkipLint,
    [switch]$SkipGo,
    [switch]$SkipPoc,
    [switch]$SkipMls,
    [switch]$SkipIdentity,
    [switch]$SkipMessage,
    [switch]$SkipBrowser,
    [switch]$SkipMatrix,
    [switch]$SkipCi,
    [switch]$KeepServices,
    [switch]$RequireAll
)

$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------------------
# Paths and shared state
# ---------------------------------------------------------------------------
$script:ScriptDir = $PSScriptRoot
if (-not $script:ScriptDir) { $script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $script:ScriptDir)) }
$script:Root = (Resolve-Path $RepoRoot).Path
if (-not $ReportDir) { $ReportDir = Join-Path $script:Root '.tools/call-harness/logs/stage15' }
New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null
$script:ReportDir = (Resolve-Path $ReportDir).Path
$script:SummaryJsonPath = Join-Path $script:ReportDir 'stage15-summary.json'
$script:SummaryMdPath = Join-Path $script:ReportDir 'stage15-executed-vs-skipped.md'

$script:Phases = New-Object System.Collections.ArrayList
$script:RustResults = @{}
$script:CiResult = $null
$script:Failures = New-Object System.Collections.ArrayList
$script:CleanupApis = New-Object System.Collections.ArrayList

$script:Go = Join-Path $script:Root '.tools/go/bin/go.exe'
$script:Goose = Join-Path $script:Root '.tools/gopath/bin/goose.exe'
$script:PgBinDir = Join-Path $script:Root '.tools/pg/dist/pgsql/bin'
$script:Psql = Join-Path $script:PgBinDir 'psql.exe'
$script:PgIsReady = Join-Path $script:PgBinDir 'pg_isready.exe'
$script:PgCtl = Join-Path $script:PgBinDir 'pg_ctl.exe'
$script:Node = (Get-Command node -ErrorAction SilentlyContinue).Source
$script:Cargo = (Get-Command cargo -ErrorAction SilentlyContinue).Source
$script:HarnessRoot = Join-Path $script:Root '.tools/call-harness'
$script:ToolRoot = Join-Path $script:Root '.tools/stage15'
$script:BinDir = Join-Path $script:ToolRoot 'bin'
$script:ApiExe = Join-Path $script:BinDir 'nexus-mvp.exe'
$script:CliExe = Join-Path $script:Root $CargoTargetDir 'debug/nexus-crypto-cli.exe'
$script:ProbeExe = Join-Path $script:Root $CargoTargetDir 'debug/stage15-probe.exe'
$script:PocServerExe = Join-Path $script:BinDir 'poc-delivery.exe'
$script:CargoTargetAbs = Join-Path $script:Root $CargoTargetDir
$script:ApiListeners = New-Object System.Collections.ArrayList

function New-Dir([string]$Path) {
    if ($Path -and -not (Test-Path $Path)) { New-Item -ItemType Directory -Force -Path $Path | Out-Null }
}

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "=== $Text ===" -ForegroundColor Cyan
}

function Record-Phase([string]$Id, [string]$Title, [string]$Status, $ExitCode, [string]$Evidence, $Details, [string]$Blocker = '') {
    $phase = [ordered]@{
        id       = $Id
        title    = $Title
        status   = $Status
        exitCode = $ExitCode
        evidence = $Evidence
        blocker  = $Blocker
        details  = $(if ($Details) { $Details } else { @{} })
    }
    [void]$script:Phases.Add($phase)
    if ($Status -eq 'EXECUTED_FAIL') { [void]$script:Failures.Add("$Id`: $Title$(if ($Blocker) { " -- $Blocker" })") }
    $color = switch ($Status) {
        'EXECUTED_PASS' { 'Green' }
        'EXECUTED_FAIL' { 'Red' }
        default { 'Yellow' }
    }
    $line = "  {0,-14} {1}" -f $Status, $Id
    if ($Blocker) { $line += "  -- $Blocker" }
    Write-Host $line -ForegroundColor $color
    return $phase
}

function Read-JsonFile([string]$Path) {
    if (-not (Test-Path $Path)) { return $null }
    try { return (Get-Content $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

# Runs a native process, teeing stdout/stderr into a log file; returns the exit
# code. Native stderr must not become a terminating NativeCommandError.
function Invoke-Native([string]$File, [string[]]$Arguments, [string]$LogPath) {
    Write-Host ("> {0} {1}" -f $File, ($Arguments -join ' ')) -ForegroundColor DarkGray
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $File @Arguments 2>&1 | Tee-Object -FilePath $LogPath | ForEach-Object { Write-Host $_ }
    $code = $LASTEXITCODE
    $ErrorActionPreference = $previous
    return $code
}

function Invoke-PsScript([string]$ScriptPath, [string[]]$ScriptArgs, [string]$LogPath) {
    Write-Host ("> powershell -File {0} {1}" -f $ScriptPath, ($ScriptArgs -join ' ')) -ForegroundColor DarkGray
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & powershell -NoProfile -ExecutionPolicy Bypass -File $ScriptPath @ScriptArgs 2>&1 |
        Tee-Object -FilePath $LogPath | ForEach-Object { Write-Host $_ }
    $code = $LASTEXITCODE
    $ErrorActionPreference = $previous
    return $code
}

function Count-GoLog([string]$LogPath) {
    $pass = 0; $fail = 0; $skip = 0
    $failedNames = New-Object System.Collections.ArrayList
    if (Test-Path $LogPath) {
        foreach ($line in [System.IO.File]::ReadAllLines($LogPath)) {
            if ($line -match '^--- PASS: (\S+)') { $pass++ }
            elseif ($line -match '^--- FAIL: (\S+)') { $fail++; [void]$failedNames.Add($Matches[1]) }
            elseif ($line -match '^--- SKIP: (\S+)') { $skip++ }
        }
    }
    return [ordered]@{ pass = $pass; fail = $fail; skip = $skip; failedNames = @($failedNames) }
}

function Get-PortFree([int]$TcpPort) {
    $listening = Get-NetTCPConnection -LocalPort $TcpPort -State Listen -ErrorAction SilentlyContinue
    return ($null -eq $listening)
}

function Wait-Port([int]$TcpPort, [int]$TimeoutSeconds = 60) {
    for ($i = 0; $i -lt ($TimeoutSeconds * 4); $i++) {
        if (-not (Get-PortFree $TcpPort)) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

function Wait-PortFree([int]$TcpPort, [int]$TimeoutSeconds = 30) {
    for ($i = 0; $i -lt ($TimeoutSeconds * 4); $i++) {
        if (Get-PortFree $TcpPort) { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

# ---------------------------------------------------------------------------
# Provenance: exactly what tree this pass verified.
# ---------------------------------------------------------------------------
$provenance = [ordered]@{
    date        = (Get-Date).ToString('o')
    host        = "$env:COMPUTERNAME ($env:OS)"
    branch      = (& git -C $script:Root rev-parse --abbrev-ref HEAD 2>$null | Out-String).Trim()
    head        = (& git -C $script:Root rev-parse HEAD 2>$null | Out-String).Trim()
    headShort   = (& git -C $script:Root rev-parse --short HEAD 2>$null | Out-String).Trim()
    uncommitted = @(& git -C $script:Root status --porcelain 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    node        = (& node --version 2>$null | Out-String).Trim()
    cargo       = (& cargo --version 2>$null | Out-String).Trim()
    reportDir   = $script:ReportDir
    cargoTargetDir = $script:CargoTargetDir
}
Write-Host 'NEXUS stage-15 independent E2E QA'
Write-Host ("repo={0} branch={1} head={2}" -f $script:Root, $provenance.branch, $provenance.head)
Write-Host ("uncommitted paths: {0}" -f $provenance.uncommitted.Count)
Write-Host "report dir: $($script:ReportDir)"

# ---------------------------------------------------------------------------
# Phase: static verifiers (stage-12 NXEK/E2EE, stage-13 regression, mobile core,
# roster C ABI probe).
# ---------------------------------------------------------------------------
if (-not $SkipStatic) {
    Write-Step 'Static: stage-12 NXEK/E2EE verifier (E2EE matrix regression gate)'
    $log = Join-Path $script:ReportDir 'phase-static12.log'
    $reportFile = Join-Path $script:ReportDir 'stage12-e2ee-report.json'
    $script12 = Join-Path $script:Root 'scripts/calls/verify-stage12-e2ee.mjs'
    if (-not (Test-Path $script12) -or -not $script:Node) {
        Record-Phase 'static12' 'Stage-12 NXEK/E2EE verifier' 'SKIPPED' 0 '' @{} 'scripts/calls/verify-stage12-e2ee.mjs or node missing'
    } else {
        $code = Invoke-Native $script:Node @($script12, '--report-dir', $script:ReportDir) $log
        $rep = Read-JsonFile $reportFile
        $counts = if ($rep) { $rep.counts } else { $null }
        if ($code -eq 0 -and $counts -and $counts.failed -eq 0 -and $counts.passed -gt 0) {
            Record-Phase 'static12' 'Stage-12 NXEK/E2EE static verifier (gate/rotation/NXEK/leaks)' 'EXECUTED_PASS' $code $reportFile ([ordered]@{
                checks = $counts.total; passed = $counts.passed; failed = $counts.failed; info = $counts.info
                infoRowsAreNotPasses = $true
            })
        } else {
            Record-Phase 'static12' 'Stage-12 NXEK/E2EE static verifier (gate/rotation/NXEK/leaks)' 'EXECUTED_FAIL' $code $log ([ordered]@{
                report = $reportFile; counts = $counts
            })
        }
    }

    Write-Step 'Static: stage-13 regression verifier (roster/call/delivery contracts)'
    $log13 = Join-Path $script:ReportDir 'phase-static13.log'
    $report13 = Join-Path $script:ReportDir 'stage13-static-report.json'
    $script13 = Join-Path $script:Root 'scripts/calls/verify-stage13.mjs'
    if (-not (Test-Path $script13) -or -not $script:Node) {
        Record-Phase 'static13' 'Stage-13 static verifier' 'SKIPPED' 0 '' @{} 'scripts/calls/verify-stage13.mjs or node missing'
    } else {
        $code = Invoke-Native $script:Node @($script13, '--report-dir', $script:ReportDir) $log13
        $rep = Read-JsonFile $report13
        $counts = if ($rep) { $rep.counts } else { $null }
        if ($code -eq 0 -and $counts -and $counts.failed -eq 0 -and $counts.passed -gt 0) {
            Record-Phase 'static13' 'Stage-13 static verifier (roster/call attach/Android/delivery regression)' 'EXECUTED_PASS' $code $report13 ([ordered]@{
                checks = $counts.total; passed = $counts.passed; failed = $counts.failed; info = $counts.info
            })
        } else {
            Record-Phase 'static13' 'Stage-13 static verifier (roster/call attach/Android/delivery regression)' 'EXECUTED_FAIL' $code $log13 ([ordered]@{
                report = $report13; counts = $counts
            })
        }
    }

    Write-Step 'Static: mobile shared call-core verifier'
    $logMobile = Join-Path $script:ReportDir 'phase-mobile-static.log'
    $mobileScript = Join-Path $script:Root 'scripts/calls/verify-mobile-call-core.mjs'
    $mobileReport = Join-Path $script:ReportDir 'mobile-call-core-report.json'
    if (-not (Test-Path $mobileScript) -or -not $script:Node) {
        Record-Phase 'mobile.static' 'Mobile shared call-core static verifier' 'SKIPPED' 0 '' @{} 'verify-mobile-call-core.mjs or node missing'
    } else {
        $code = Invoke-Native $script:Node @($mobileScript, '--report-dir', $script:ReportDir) $logMobile
        $rep = Read-JsonFile $mobileReport
        $counts = if ($rep) { $rep.counts } else { $null }
        if ($code -eq 0 -and $counts -and $counts.fail -eq 0 -and $counts.pass -gt 0) {
            Record-Phase 'mobile.static' 'Mobile shared call-core static verifier' 'EXECUTED_PASS' $code $mobileReport ([ordered]@{
                checks = $counts.total; passed = $counts.pass; failed = $counts.fail; info = $counts.info
            })
        } else {
            Record-Phase 'mobile.static' 'Mobile shared call-core static verifier' 'EXECUTED_FAIL' $code $logMobile ([ordered]@{ counts = $counts })
        }
    }

    Write-Step 'C ABI: roster probe (nexus_members_json vs nexus_member_leaves_json)'
    $probeLog = Join-Path $script:ReportDir 'phase-ffi-probe.log'
    $probeJson = Join-Path $script:ReportDir 'ffi-roster-probe.json'
    $probeManifest = Join-Path $script:Root 'scripts/calls/ffi-probe/Cargo.toml'
    if (-not (Test-Path $probeManifest) -or -not $script:Cargo) {
        Record-Phase 'ffi.probe' 'Roster C ABI probe' 'SKIPPED' 0 '' @{} 'scripts/calls/ffi-probe or cargo missing'
    } else {
        New-Dir $script:CargoTargetAbs
        $previousTarget = $env:CARGO_TARGET_DIR
        $env:CARGO_TARGET_DIR = $script:CargoTargetAbs
        $buildCode = Invoke-Native $script:Cargo @('build', '--manifest-path', $probeManifest) $probeLog
        $exe = Join-Path $script:CargoTargetAbs 'debug/stage13-ffi-probe.exe'
        if (-not (Test-Path $exe)) { $exe = Join-Path $script:CargoTargetAbs 'debug/stage13-ffi-probe' }
        $runCode = 1
        if ($buildCode -eq 0 -and (Test-Path $exe)) {
            $env:STAGE13_PROBE_OUT = $probeJson
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            & $exe 2>&1 | Tee-Object -FilePath $probeLog -Append | Out-Null
            $runCode = $LASTEXITCODE
            $ErrorActionPreference = $previous
            Remove-Item Env:STAGE13_PROBE_OUT -ErrorAction SilentlyContinue
        }
        $env:CARGO_TARGET_DIR = $previousTarget
        $verifyReport = Join-Path $script:ReportDir 'stage13-ffi-report.json'
        $verifyLog = Join-Path $script:ReportDir 'phase-ffi-verify.log'
        $verifyCode = 1
        if ($runCode -eq 0 -and (Test-Path $probeJson)) {
            $verifyCode = Invoke-Native $script:Node @((Join-Path $script:Root 'scripts/calls/verify-stage13-ffi.mjs'), '--probe', $probeJson, '--report-dir', $script:ReportDir) $verifyLog
        }
        $vrep = Read-JsonFile $verifyReport
        $vcounts = if ($vrep) { $vrep.counts } else { $null }
        if ($buildCode -eq 0 -and $runCode -eq 0 -and $verifyCode -eq 0 -and $vcounts -and $vcounts.failed -eq 0) {
            Record-Phase 'ffi.probe' 'Roster C ABI probe + strict error contract' 'EXECUTED_PASS' $verifyCode $verifyReport ([ordered]@{
                probe = $probeJson; checks = $vcounts.total; passed = $vcounts.passed; failed = $vcounts.failed
            })
        } else {
            Record-Phase 'ffi.probe' 'Roster C ABI probe + strict error contract' 'EXECUTED_FAIL' $runCode $probeLog ([ordered]@{
                buildExitCode = $buildCode; runExitCode = $runCode; verifyExitCode = $verifyCode; counts = $vcounts
            })
        }
    }
} else {
    Record-Phase 'static12' 'Stage-12 NXEK/E2EE static verifier' 'SKIPPED' 0 '' @{} '-SkipStatic'
    Record-Phase 'static13' 'Stage-13 static verifier' 'SKIPPED' 0 '' @{} '-SkipStatic'
    Record-Phase 'mobile.static' 'Mobile shared call-core static verifier' 'SKIPPED' 0 '' @{} '-SkipStatic'
    Record-Phase 'ffi.probe' 'Roster C ABI probe' 'SKIPPED' 0 '' @{} '-SkipStatic'
}

# ---------------------------------------------------------------------------
# Phase: Rust build (CLI + stage-15 probe) then Rust crypto suite (both
# variants). The CLI/probe are needed by the stage-15 identity/message phases,
# so build them even when -SkipRust is used but the stage-15 phases are on.
# ---------------------------------------------------------------------------
$needStage15Tools = (-not $SkipMessage) -or (-not $SkipMls)
if (-not $SkipRust -or $needStage15Tools) {
    Write-Step 'Rust: build nexus-crypto-cli + stage15-probe (real MLS clients)'
    $buildLog = Join-Path $script:ReportDir 'phase-rust-build.log'
    if (-not $script:Cargo) {
        Record-Phase 'rust.build' 'Rust MLS client binaries (nexus-crypto-cli, stage15-probe)' 'SKIPPED' 0 '' @{} 'cargo not found on PATH'
    } else {
        New-Dir $script:CargoTargetAbs
        $previousTarget = $env:CARGO_TARGET_DIR
        $env:CARGO_TARGET_DIR = $script:CargoTargetAbs
        $cliCode = Invoke-Native $script:Cargo @('build', '-p', 'nexus-crypto', '--bin', 'nexus-crypto-cli', '-j', "$RustJobs") $buildLog
        $probeManifest = Join-Path $script:Root 'scripts/calls/stage15/probe/Cargo.toml'
        $probeCode = Invoke-Native $script:Cargo @('build', '--manifest-path', $probeManifest, '-j', "$RustJobs") $buildLog
        $env:CARGO_TARGET_DIR = $previousTarget
        $ok = ($cliCode -eq 0) -and ($probeCode -eq 0) -and (Test-Path $script:CliExe) -and (Test-Path $script:ProbeExe)
        if ($ok) {
            Record-Phase 'rust.build' 'Rust MLS client binaries (nexus-crypto-cli, stage15-probe)' 'EXECUTED_PASS' 0 $buildLog ([ordered]@{
                cli = $script:CliExe; probe = $script:ProbeExe
            })
        } else {
            Record-Phase 'rust.build' 'Rust MLS client binaries (nexus-crypto-cli, stage15-probe)' 'EXECUTED_FAIL' $cliCode $buildLog ([ordered]@{
                cliExitCode = $cliCode; probeExitCode = $probeCode; cliPresent = (Test-Path $script:CliExe); probePresent = (Test-Path $script:ProbeExe)
            })
        }
    }
} else {
    Record-Phase 'rust.build' 'Rust MLS client binaries' 'SKIPPED' 0 '' @{} '-SkipRust and stage-15 phases disabled'
}

if (-not $SkipRust) {
    function Invoke-CargoVariant([string]$Id, [string[]]$ExtraArgs, [int]$ExpectedMin, [string]$Title) {
        $log = Join-Path $script:ReportDir "phase-rust-$Id.log"
        $cargoArgs = @('test', '-p', 'nexus-crypto') + $ExtraArgs + @('--all-targets', '-j', "$RustJobs")
        Write-Host ("> cargo " + ($cargoArgs -join ' '))
        New-Dir $script:CargoTargetAbs
        $previousTarget = $env:CARGO_TARGET_DIR
        $env:CARGO_TARGET_DIR = $script:CargoTargetAbs
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $sw = [Diagnostics.Stopwatch]::StartNew()
        & $script:Cargo @cargoArgs 2>&1 | Tee-Object -FilePath $log | ForEach-Object { Write-Host $_ }
        $code = $LASTEXITCODE
        $ErrorActionPreference = $previous
        $sw.Stop()
        $env:CARGO_TARGET_DIR = $previousTarget

        $passed = 0; $failed = 0; $ignored = 0; $resultLines = 0
        $failedNames = New-Object System.Collections.ArrayList
        $inFailures = $false
        if (Test-Path $log) {
            foreach ($line in [System.IO.File]::ReadAllLines($log)) {
                $m = [regex]::Match($line, 'test result: (?:ok|FAILED)\. (\d+) passed; (\d+) failed; (\d+) ignored')
                if ($m.Success) {
                    $resultLines++
                    $passed += [int]$m.Groups[1].Value
                    $failed += [int]$m.Groups[2].Value
                    $ignored += [int]$m.Groups[3].Value
                }
                if ($line -match '^failures:$') { $inFailures = $true; continue }
                if ($inFailures -and $line -match '^\s{4}([A-Za-z0-9_:]+)$') { [void]$failedNames.Add($Matches[1]) }
                if ($inFailures -and $line -match '^test result:') { $inFailures = $false }
            }
        }
        $counts = [ordered]@{
            passed = $passed; failed = $failed; ignored = $ignored
            targetsReporting = $resultLines; expectedMin = $ExpectedMin
            failedNames = @($failedNames); log = $log
            elapsedSeconds = [int]$sw.Elapsed.TotalSeconds; exitCode = $code
        }
        $script:RustResults[$Id] = $counts
        $ok = ($code -eq 0) -and ($failed -eq 0) -and ($ignored -eq 0) -and ($passed -ge $ExpectedMin) -and ($resultLines -ge 7)
        if ($ok) {
            Record-Phase "rust.$Id" $Title 'EXECUTED_PASS' $code $log $counts
        } else {
            $why = if ($code -ne 0 -and $failed -eq 0) {
                'cargo exited non-zero with no failing test names; inspect the log for an environment/toolchain error'
            } elseif ($passed -lt $ExpectedMin) {
                "test count regression: got $passed passed, expected at least $ExpectedMin"
            } elseif ($ignored -gt 0) { "ignored/skipped tests present: $ignored (a skipped test never counts as a pass)" }
            else { 'failing tests' }
            $counts['diagnosis'] = $why
            Record-Phase "rust.$Id" $Title 'EXECUTED_FAIL' $code $log $counts
        }
    }

    Write-Step 'Rust: cargo test -p nexus-crypto --features test-faults --all-targets'
    Invoke-CargoVariant 'feature' @('--features', 'test-faults') $RustMinWithFeature 'Rust crypto suite (CI variant, test-faults)'
    Write-Step 'Rust: cargo test -p nexus-crypto --all-targets (plain variant)'
    Invoke-CargoVariant 'plain' @() $RustMinWithoutFeature 'Rust crypto suite (plain variant)'
    if ($script:RustResults.ContainsKey('feature') -and $script:RustResults.ContainsKey('plain')) {
        $delta = $script:RustResults['feature'].passed - $script:RustResults['plain'].passed
        if ($delta -ne $RustFeatureDelta) {
            Record-Phase 'rust.delta' 'Feature-gated test delta explained' 'EXECUTED_FAIL' 0 $script:ReportDir ([ordered]@{
                withFeature = $script:RustResults['feature'].passed; without = $script:RustResults['plain'].passed
                delta = $delta; expectedDelta = $RustFeatureDelta
            })
        } else {
            Record-Phase 'rust.delta' 'Feature-gated test delta explained' 'EXECUTED_PASS' 0 $script:ReportDir ([ordered]@{
                withFeature = $script:RustResults['feature'].passed; without = $script:RustResults['plain'].passed
                featureGatedTests = $delta
            })
        }
    }
} else {
    Record-Phase 'rust.feature' 'Rust crypto suite (CI variant, test-faults)' 'SKIPPED' 0 '' @{} '-SkipRust'
    Record-Phase 'rust.plain' 'Rust crypto suite (plain variant)' 'SKIPPED' 0 '' @{} '-SkipRust'
    Record-Phase 'rust.delta' 'Feature-gated test delta explained' 'SKIPPED' 0 '' @{} '-SkipRust'
}

if (-not $SkipRust) {
    if ($SkipLint) {
        Record-Phase 'rust.lint' 'Rust fmt + clippy (advisory, not in the stage-15 required matrix)' 'SKIPPED' 0 '' @{} '-SkipLint'
    } else {
        Write-Step 'Rust: fmt --check + clippy -D warnings (advisory)'
        $log = Join-Path $script:ReportDir 'phase-rust-lint.log'
        New-Dir $script:CargoTargetAbs
        $previousTarget = $env:CARGO_TARGET_DIR
        $env:CARGO_TARGET_DIR = $script:CargoTargetAbs
        $fmtCode = Invoke-Native $script:Cargo @('fmt', '--all', '--', '--check') $log
        $clippyCode = Invoke-Native $script:Cargo @('clippy', '-p', 'nexus-crypto', '--all-targets', '--', '-D', 'warnings') $log
        $env:CARGO_TARGET_DIR = $previousTarget
        if ($fmtCode -eq 0 -and $clippyCode -eq 0) {
            Record-Phase 'rust.lint' 'Rust fmt + clippy (advisory)' 'EXECUTED_PASS' 0 $log ([ordered]@{ note = 'advisory: not part of the stage-15 required matrix' })
        } else {
            Record-Phase 'rust.lint' 'Rust fmt + clippy (advisory)' 'EXECUTED_FAIL' $fmtCode $log ([ordered]@{
                fmtExitCode = $fmtCode; clippyExitCode = $clippyCode
                note = 'advisory: formatting/lint drift is reported but is not a stage-15 functional requirement'
            })
        }
    }
} else {
    Record-Phase 'rust.lint' 'Rust fmt + clippy (advisory)' 'SKIPPED' 0 '' @{} '-SkipRust'
}

# ---------------------------------------------------------------------------
# Phase: PostgreSQL cluster + migrated template database.
# ---------------------------------------------------------------------------
$script:TemplateReady = $false
if ((-not $SkipGo) -or (-not $SkipPoc) -or (-not $SkipMls) -or (-not $SkipIdentity) -or (-not $SkipMessage)) {
    if (-not (Test-Path $script:Psql) -or -not (Test-Path $script:PgIsReady)) {
        Record-Phase 'pg.ensure' 'Local PostgreSQL cluster' 'SKIPPED' 0 '' @{} 'PostgreSQL binaries not present under .tools/pg'
        Record-Phase 'db.template' 'Migrated template database' 'SKIPPED' 0 '' @{} 'PostgreSQL binaries not present under .tools/pg'
    } else {
        $ready = $false
        & $script:PgIsReady -h 127.0.0.1 -p $Port -q 2>$null
        $startedHere = $false
        if ($LASTEXITCODE -ne 0) {
            $pgData = Join-Path $script:Root '.tools/pg/data'
            $pgLog = Join-Path $script:Root '.tools/pg/pg.log'
            if ((Test-Path $script:PgCtl) -and (Test-Path $pgData)) {
                New-Dir (Join-Path $script:Root '.tools/pg')
                $pgArgString = '-D "{0}" -l "{1}" -o "-p {2}" -w -t 60 start' -f $pgData, $pgLog, $Port
                $ctlOut = Join-Path $script:ReportDir 'pg-ctl.out.log'
                $ctlErr = Join-Path $script:ReportDir 'pg-ctl.err.log'
                Start-Process -FilePath $script:PgCtl -ArgumentList $pgArgString -NoNewWindow -Wait `
                    -RedirectStandardOutput $ctlOut -RedirectStandardError $ctlErr | Out-Null
                $startedHere = $true
                for ($i = 0; $i -lt 30; $i++) {
                    & $script:PgIsReady -h 127.0.0.1 -p $Port -q 2>$null
                    if ($LASTEXITCODE -eq 0) { $ready = $true; break }
                    Start-Sleep -Seconds 2
                }
            }
        } else { $ready = $true }
        if ($ready) {
            $script:TemplateReady = $true
            Record-Phase 'pg.ensure' 'Local PostgreSQL cluster' 'EXECUTED_PASS' 0 (Join-Path $script:Root '.tools/pg/pg.log') ([ordered]@{
                port = $Port; startedHere = $startedHere
            })
        } else {
            Record-Phase 'pg.ensure' 'Local PostgreSQL cluster' 'SKIPPED' 0 '' @{} "PostgreSQL not reachable on 127.0.0.1:$Port (see .tools/pg/pg.log)"
        }
    }
} else {
    Record-Phase 'pg.ensure' 'Local PostgreSQL cluster' 'SKIPPED' 0 '' @{} 'all database phases disabled'
    Record-Phase 'db.template' 'Migrated template database' 'SKIPPED' 0 '' @{} 'all database phases disabled'
}

function New-PsqlDatabase([string]$Name) {
    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS `"$Name`" WITH (FORCE)" 2>&1 | Out-Null
    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE `"$Name`"" 2>&1 | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Invoke-Migrations([string]$DatabaseName) {
    $tmpDir = Join-Path $script:ToolRoot 'tmp'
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
            $linesErr = & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d $DatabaseName -v ON_ERROR_STOP=1 -q -f $tmpSql 2>&1
            if ($LASTEXITCODE -ne 0) {
                return @{ ok = $false; error = "migration $($file.Name) failed: $($linesErr -join ' | ')" }
            }
        } finally {
            Remove-Item $tmpSql -Force -ErrorAction SilentlyContinue
        }
    }
    return @{ ok = $true; error = '' }
}

function Clone-TemplateDatabase([string]$Name) {
    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -At -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='$TemplateDatabase' AND pid <> pg_backend_pid()" 2>&1 | Out-Null
    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS `"$Name`" WITH (FORCE)" 2>&1 | Out-Null
    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE `"$Name`" TEMPLATE `"$TemplateDatabase`"" 2>&1 | Out-Null
    $ok = ($LASTEXITCODE -eq 0)
    return [ordered]@{ ok = $ok; dsn = "postgres://$PgUser@127.0.0.1:${Port}/${Name}?sslmode=disable" }
}

if ($script:TemplateReady) {
    Write-Step "Database template: $TemplateDatabase (fresh migrations, goose Up sections)"
    $templateLog = Join-Path $script:ReportDir 'phase-db-template.log'
    if (New-PsqlDatabase $TemplateDatabase) {
        $mig = Invoke-Migrations $TemplateDatabase
        if ($mig.ok) {
            $users = (& $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d $TemplateDatabase -At -c "SELECT count(*) FROM users" 2>$null | Out-String).Trim()
            $tables = (& $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d $TemplateDatabase -At -c "SELECT count(*) FROM pg_tables WHERE schemaname='public'" 2>$null | Out-String).Trim()
            if ($users -eq '1' -and [int]$tables -ge 60) {
                Record-Phase 'db.template' 'Migrated template database (migrations 0001..0021)' 'EXECUTED_PASS' 0 $templateLog ([ordered]@{
                    database = $TemplateDatabase; tables = $tables; seedUsers = $users
                })
            } else {
                Record-Phase 'db.template' 'Migrated template database (migrations 0001..0021)' 'EXECUTED_FAIL' 1 $templateLog ([ordered]@{
                    database = $TemplateDatabase; tables = $tables; seedUsers = $users
                })
            }
        } else {
            Set-Content -Path $templateLog -Value $mig.error -Encoding UTF8
            Record-Phase 'db.template' 'Migrated template database (migrations 0001..0021)' 'EXECUTED_FAIL' 1 $templateLog ([ordered]@{ error = $mig.error })
        }
    } else {
        Record-Phase 'db.template' 'Migrated template database (migrations 0001..0021)' 'EXECUTED_FAIL' 1 $templateLog ([ordered]@{ error = 'could not create the template database' })
    }
}

# ---------------------------------------------------------------------------
# API binary (used by the stage-15 identity/message phases).
# ---------------------------------------------------------------------------
$needApi = (-not $SkipIdentity) -or (-not $SkipMessage)
if ($needApi) {
    Write-Step 'Build NEXUS API binary (cmd/nexus-mvp)'
    $log = Join-Path $script:ReportDir 'phase-api-build.log'
    if (-not (Test-Path $script:Go)) {
        Record-Phase 'api.build' 'NEXUS API binary (cmd/nexus-mvp)' 'SKIPPED' 0 '' @{} '.tools/go/bin/go.exe not found'
    } else {
        New-Dir $script:BinDir
        $env:GOCACHE = Join-Path $script:Root '.tools/gocache'
        $env:GOPATH = Join-Path $script:Root '.tools/gopath'
        $env:GOTMPDIR = Join-Path $script:Root '.tools/tmp'
        $env:TMP = Join-Path $script:Root '.tools/tmp'
        $env:TEMP = Join-Path $script:Root '.tools/tmp'
        New-Dir $env:GOCACHE; New-Dir $env:GOPATH; New-Dir $env:TMP
        $code = Invoke-Native $script:Go @('build', '-o', $script:ApiExe, './cmd/nexus-mvp') $log
        if ($code -eq 0 -and (Test-Path $script:ApiExe)) {
            Record-Phase 'api.build' 'NEXUS API binary (cmd/nexus-mvp)' 'EXECUTED_PASS' $code $log ([ordered]@{ binary = $script:ApiExe })
        } else {
            Record-Phase 'api.build' 'NEXUS API binary (cmd/nexus-mvp)' 'EXECUTED_FAIL' $code $log @{}
        }
    }
} else {
    Record-Phase 'api.build' 'NEXUS API binary (cmd/nexus-mvp)' 'SKIPPED' 0 '' @{} 'stage-15 identity/message phases disabled'
}

# ---------------------------------------------------------------------------
# API process helpers.
# ---------------------------------------------------------------------------
function Start-Api([string]$Database, [int]$ListenPort, [string]$LogPrefix) {
    New-Dir $script:BinDir
    $blobDir = Join-Path $script:HarnessRoot "stage15/blobs-$LogPrefix"
    $mailDir = Join-Path $script:HarnessRoot "stage15/mail-$LogPrefix"
    New-Dir $blobDir; New-Dir $mailDir
    $env:NEXUS_DATABASE_URL = "postgres://$PgUser@127.0.0.1:${Port}/${Database}?sslmode=disable"
    $env:NEXUS_ADDR = "127.0.0.1:$ListenPort"
    $env:NEXUS_BLOB_DIR = (Resolve-Path $blobDir).Path
    $env:NEXUS_EMAIL_PROVIDER = 'file'
    $env:NEXUS_EMAIL_FILE_DIR = (Resolve-Path $mailDir).Path
    $env:NEXUS_EMAIL_FROM = 'noreply@nexus.local'
    $env:NEXUS_OTP_PEPPER = '0123456789abcdef0123456789abcdef'
    $env:NEXUS_LIVEKIT_API_KEY = 'devkey_stage15'
    $env:NEXUS_LIVEKIT_API_SECRET = 'devsecret_stage15_0123456789abcdef'
    $env:NEXUS_LIVEKIT_URL = 'ws://127.0.0.1:7880'
    $out = Join-Path $script:ReportDir ("api-$LogPrefix.out.log")
    $err = Join-Path $script:ReportDir ("api-$LogPrefix.err.log")
    if (-not (Get-PortFree $ListenPort)) { Wait-PortFree $ListenPort 20 | Out-Null }
    $proc = Start-Process -FilePath $script:ApiExe -RedirectStandardOutput $out -RedirectStandardError $err -PassThru -WindowStyle Hidden
    $api = [ordered]@{
        Process = $proc; Pid = $proc.Id; Port = $ListenPort; Database = $Database
        Out = $out; Err = $err; MailDir = $mailDir; startedAt = (Get-Date).ToString('o')
    }
    [void]$script:CleanupApis.Add($api)
    $ready = $false
    for ($i = 0; $i -lt 120; $i++) {
        try {
            $h = Invoke-WebRequest -Uri "http://127.0.0.1:$ListenPort/healthz" -UseBasicParsing -TimeoutSec 1
            if ($h.StatusCode -eq 200) { $ready = $true; break }
        } catch { }
        Start-Sleep -Milliseconds 250
    }
    if (-not $ready) { throw "API on :$ListenPort did not become ready (see $err)" }
    $api['ready'] = $true
    return $api
}

function Stop-Api($Api) {
    if (-not $Api) { return }
    try { Stop-Process -Id $Api.Pid -Force -ErrorAction SilentlyContinue } catch { }
    try { $Api.Process.WaitForExit(10000) | Out-Null } catch { }
    Wait-PortFree $Api.Port 30 | Out-Null
}

function Stop-AllApis {
    foreach ($api in @($script:CleanupApis)) {
        try { Stop-Api $api } catch { }
    }
    $script:CleanupApis.Clear()
}

# ---------------------------------------------------------------------------
# Phase: Go internal/mvp (real DB, full package).
# ---------------------------------------------------------------------------
if (-not $SkipGo) {
    Write-Step "Go: go test ./internal/mvp (database $GoMvpDatabase)"
    $log = Join-Path $script:ReportDir 'phase-go-mvp.log'
    if (-not $script:TemplateReady -or -not (Test-Path $script:Go)) {
        Record-Phase 'go.mvp' 'Go internal/mvp suite' 'SKIPPED' 0 '' @{} 'PostgreSQL template or Go toolchain unavailable'
    } else {
        $clone = Clone-TemplateDatabase $GoMvpDatabase
        if (-not $clone.ok) {
            Record-Phase 'go.mvp' 'Go internal/mvp suite' 'SKIPPED' 0 '' @{} "could not clone the migrated template database into $GoMvpDatabase"
        } else {
            $env:NEXUS_TEST_DATABASE_URL = $clone.dsn
            $env:GOCACHE = Join-Path $script:Root '.tools/gocache'
            $env:GOPATH = Join-Path $script:Root '.tools/gopath'
            $env:GOTMPDIR = Join-Path $script:Root '.tools/tmp'
            $env:TMP = Join-Path $script:Root '.tools/tmp'
            $env:TEMP = Join-Path $script:Root '.tools/tmp'
            $maxAttempts = 1 + [Math]::Max(0, $GoRetries)
            $attempts = New-Object System.Collections.ArrayList
            $finalCounts = $null; $finalCode = 1; $finalLog = $log; $attemptsUsed = 0
            for ($goAttempt = 1; $goAttempt -le $maxAttempts; $goAttempt++) {
                $attemptsUsed = $goAttempt
                $tryLog = if ($goAttempt -eq 1) { $log } else { Join-Path $script:ReportDir ("phase-go-mvp-attempt{0}.log" -f $goAttempt) }
                if ($goAttempt -gt 1) { Write-Step "Go: retry $goAttempt/$maxAttempts" }
                $code = Invoke-Native $script:Go @('test', './internal/mvp', '-count=1', '-v') $tryLog
                $counts = Count-GoLog $tryLog
                $counts['attempt'] = $goAttempt
                $counts['exitCode'] = $code
                $counts['log'] = $tryLog
                [void]$attempts.Add($counts)
                $finalCounts = $counts; $finalCode = $code; $finalLog = $tryLog
                if ($counts.pass -gt 0 -and $counts.fail -eq 0 -and $counts.skip -eq 0 -and $code -eq 0) { break }
            }
            $details = [ordered]@{
                pass = $finalCounts.pass; fail = $finalCounts.fail; skip = $finalCounts.skip
                failedNames = $finalCounts.failedNames; attemptsUsed = $attemptsUsed; retried = ($attemptsUsed -gt 1)
                attempts = @($attempts); dsn = '<cloned template db>'
            }
            if ($finalCounts.pass -gt 0 -and $finalCounts.fail -eq 0 -and $finalCounts.skip -eq 0 -and $finalCode -eq 0) {
                Record-Phase 'go.mvp' 'Go internal/mvp suite (calls/WS/MLS/delivery/read receipts)' 'EXECUTED_PASS' $finalCode $finalLog $details
            } else {
                Record-Phase 'go.mvp' 'Go internal/mvp suite (calls/WS/MLS/delivery/read receipts)' 'EXECUTED_FAIL' $finalCode $finalLog $details
            }
        }
    }
} else {
    Record-Phase 'go.mvp' 'Go internal/mvp suite' 'SKIPPED' 0 '' @{} '-SkipGo'
}

# ---------------------------------------------------------------------------
# Phase: Go internal/poc/delivery (full delivery engine incl. MLS E2E tests
# against the real POC server process).
# ---------------------------------------------------------------------------
if (-not $SkipPoc) {
    Write-Step "Go: go test ./internal/poc/delivery (database $GoPocDatabase)"
    $log = Join-Path $script:ReportDir 'phase-go-poc.log'
    if (-not $script:TemplateReady -or -not (Test-Path $script:Go)) {
        Record-Phase 'go.poc' 'Go internal/poc/delivery suite' 'SKIPPED' 0 '' @{} 'PostgreSQL template or Go toolchain unavailable'
    } elseif (-not (Test-Path $script:CliExe)) {
        Record-Phase 'go.poc' 'Go internal/poc/delivery suite' 'SKIPPED' 0 '' @{} "nexus-crypto-cli missing at $script:CliExe (-SkipRust?)"
    } else {
        $buildLog = Join-Path $script:ReportDir 'phase-poc-build.log'
        $pocBuild = Invoke-Native $script:Go @('build', '-o', $script:PocServerExe, './cmd/poc-delivery') $buildLog
        $clone = Clone-TemplateDatabase $GoPocDatabase
        if ($pocBuild -ne 0 -or -not (Test-Path $script:PocServerExe) -or -not $clone.ok) {
            Record-Phase 'go.poc' 'Go internal/poc/delivery suite' 'SKIPPED' 0 $buildLog ([ordered]@{
                pocBuildExitCode = $pocBuild; cloneOk = $clone.ok
            }) 'could not build cmd/poc-delivery or clone the test database'
        } else {
            $env:NEXUS_TEST_DATABASE_URL = $clone.dsn
            $env:NEXUS_CRYPTO_CLI = $script:CliExe
            $env:NEXUS_E2E_SERVER_BIN = $script:PocServerExe
            $env:GOCACHE = Join-Path $script:Root '.tools/gocache'
            $env:GOPATH = Join-Path $script:Root '.tools/gopath'
            $env:GOTMPDIR = Join-Path $script:Root '.tools/tmp'
            $env:TMP = Join-Path $script:Root '.tools/tmp'
            $env:TEMP = Join-Path $script:Root '.tools/tmp'
            $code = Invoke-Native $script:Go @('test', './internal/poc/delivery', '-count=1', '-v') $log
            $counts = Count-GoLog $log
            $details = [ordered]@{
                pass = $counts.pass; fail = $counts.fail; skip = $counts.skip; failedNames = $counts.failedNames
                dsn = '<cloned template db>'; cli = $script:CliExe; pocServer = $script:PocServerExe
            }
            if ($code -eq 0 -and $counts.pass -gt 0 -and $counts.fail -eq 0 -and $counts.skip -eq 0) {
                Record-Phase 'go.poc' 'Go internal/poc/delivery suite (idempotency/offline/ordering/MLS E2E)' 'EXECUTED_PASS' $code $log $details
            } else {
                Record-Phase 'go.poc' 'Go internal/poc/delivery suite (idempotency/offline/ordering/MLS E2E)' 'EXECUTED_FAIL' $code $log $details
            }
        }
    }
} else {
    Record-Phase 'go.poc' 'Go internal/poc/delivery suite' 'SKIPPED' 0 '' @{} '-SkipPoc'
}

# ---------------------------------------------------------------------------
# Phase: MLS two-client E2E harness (scripts/e2e-mls.ps1; real HTTP+WS+DB).
# ---------------------------------------------------------------------------
if (-not $SkipMls) {
    Write-Step 'MLS two-client E2E harness (scripts/e2e-mls.ps1)'
    $log = Join-Path $script:ReportDir 'phase-mls-e2e.log'
    if (-not $script:TemplateReady) {
        Record-Phase 'mls.e2e' 'MLS two-client E2E harness' 'SKIPPED' 0 '' @{} 'PostgreSQL template unavailable'
    } elseif (-not (Test-Path $script:CliExe)) {
        Record-Phase 'mls.e2e' 'MLS two-client E2E harness' 'SKIPPED' 0 '' @{} "nexus-crypto-cli missing at $script:CliExe (-SkipRust?)"
    } else {
        $clone = Clone-TemplateDatabase $MlsDatabase
        if (-not $clone.ok) {
            Record-Phase 'mls.e2e' 'MLS two-client E2E harness' 'SKIPPED' 0 '' @{} "could not clone the migrated template database into $MlsDatabase"
        } else {
            $mlsScript = Join-Path $script:Root 'scripts/e2e-mls.ps1'
            $mlsArgs = @('-Dsn', $clone.dsn, '-CliPath', $script:CliExe, '-SkipCargoBuild')
            $code = Invoke-PsScript $mlsScript $mlsArgs $log
            $pass = 0; $fail = 0; $skip = 0
            if (Test-Path $log) {
                foreach ($line in [System.IO.File]::ReadAllLines($log)) {
                    if ($line -match '^--- PASS: (TestE2E\S*)') { $pass++ }
                    elseif ($line -match '^--- FAIL: (\S*)') { $fail++ }
                    elseif ($line -match '^--- SKIP: (\S*)') { $skip++ }
                }
            }
            $details = [ordered]@{ pass = $pass; fail = $fail; skip = $skip; dsn = '<cloned template db>'; cli = $script:CliExe }
            if ($code -eq 0 -and $pass -ge 5 -and $fail -eq 0 -and $skip -eq 0) {
                Record-Phase 'mls.e2e' 'MLS two-client E2E harness (create/add/commit/decrypt/reconnect/multi-device)' 'EXECUTED_PASS' $code $log $details
            } else {
                Record-Phase 'mls.e2e' 'MLS two-client E2E harness (create/add/commit/decrypt/reconnect/multi-device)' 'EXECUTED_FAIL' $code $log $details
            }
        }
    }
} else {
    Record-Phase 'mls.e2e' 'MLS two-client E2E harness' 'SKIPPED' 0 '' @{} '-SkipMls'
}

# ---------------------------------------------------------------------------
# Phase: stage-15 call identity (two accounts x two devices, real API+WS+DB).
# ---------------------------------------------------------------------------
$script:IdentityReport = $null
if (-not $SkipIdentity) {
    Write-Step 'Stage-15: call identity on every call event (two accounts x two devices)'
    $identityLog = Join-Path $script:ReportDir 'phase-stage15-identity.log'
    $identityReportDir = Join-Path $script:ReportDir 'identity'
    New-Dir $identityReportDir
    $identityReportPath = Join-Path $identityReportDir 'stage15-call-identity-report.json'
    $identityScript = Join-Path $script:Root 'scripts/calls/stage15/verify-call-identity.mjs'
    if (-not $script:TemplateReady -or -not (Test-Path $script:ApiExe) -or -not (Test-Path $identityScript)) {
        Record-Phase 'identity.run' 'Call identity: recipient-relative Peer on every call event' 'SKIPPED' 0 '' @{} 'APIs/DB/template or identity harness unavailable'
    } else {
        $clone = Clone-TemplateDatabase $IdentityDatabase
        if (-not $clone.ok) {
            Record-Phase 'identity.run' 'Call identity: recipient-relative Peer on every call event' 'SKIPPED' 0 '' @{} 'could not clone the identity database'
        } else {
            $api = $null
            try {
                $api = Start-Api $IdentityDatabase $ApiPort 'id'
                $code = Invoke-Native $script:Node @(
                    $identityScript,
                    '--api', "http://127.0.0.1:$ApiPort",
                    '--mail-dir', $api.MailDir,
                    '--psql', $script:Psql,
                    '--dsn', $clone.dsn,
                    '--report-dir', $identityReportDir,
                    '--label', $provenance.headShort
                ) $identityLog
                $rep = Read-JsonFile $identityReportPath
                $script:IdentityReport = $rep
                $counts = if ($rep) { $rep.counts } else { $null }
                $ok = ($code -eq 0) -and $counts -and $counts.stepsFailed -eq 0 -and $counts.phasesFailed -eq 0 -and $counts.stepsExecuted -gt 0
                if ($ok) {
                    Record-Phase 'identity.run' 'Call identity: recipient-relative Peer on every call event (REST+WS+DB)' 'EXECUTED_PASS' $code $identityReportPath ([ordered]@{
                        phasesExecuted = $counts.phasesExecuted; stepsExecuted = $counts.stepsExecuted
                        stepsFailed = $counts.stepsFailed; apiLog = $api.Out; events = 'invite/accept/end/reject/cancel + history/replay + device_outbox'
                    })
                } else {
                    Record-Phase 'identity.run' 'Call identity: recipient-relative Peer on every call event (REST+WS+DB)' 'EXECUTED_FAIL' $code $identityLog ([ordered]@{
                        counts = $counts; report = $identityReportPath
                    })
                }
            } catch {
                Record-Phase 'identity.run' 'Call identity: recipient-relative Peer on every call event (REST+WS+DB)' 'EXECUTED_FAIL' 1 $identityLog ([ordered]@{ error = "$_" })
            } finally {
                if ($api) { Stop-Api $api }
            }
        }
    }
} else {
    Record-Phase 'identity.run' 'Call identity: recipient-relative Peer on every call event' 'SKIPPED' 0 '' @{} '-SkipIdentity'
}

# ---------------------------------------------------------------------------
# Phase: stage-15 message delivery + unread/read + API restart persistence.
# ---------------------------------------------------------------------------
$script:MessageReportDir = Join-Path $script:ReportDir 'message'
$script:MessageRestartReportDir = Join-Path $script:ReportDir 'message-restart'
$script:MessageReportPath = Join-Path $script:MessageReportDir 'stage15-message-delivery-report.json'
$script:RestartReportPath = Join-Path $script:MessageRestartReportDir 'stage15-message-restart-report.json'
if (-not $SkipMessage) {
    Write-Step 'Stage-15: message delivery / MLS ordering / unread / NXEK transport (two independent MLS clients)'
    $messageLog = Join-Path $script:ReportDir 'phase-stage15-message.log'
    $restartLog = Join-Path $script:ReportDir 'phase-stage15-message-restart.log'
    $messageScript = Join-Path $script:Root 'scripts/calls/stage15/verify-message-delivery.mjs'
    New-Dir $script:MessageReportDir
    New-Dir $script:MessageRestartReportDir
    if (-not $script:TemplateReady -or -not (Test-Path $script:ApiExe) -or -not (Test-Path $messageScript) -or -not (Test-Path $script:CliExe) -or -not (Test-Path $script:ProbeExe)) {
        Record-Phase 'message.run' 'Message delivery / ordering / unread / NXEK' 'SKIPPED' 0 '' @{} 'API/DB/template/MLS binaries or message harness unavailable'
    } else {
        $clone = Clone-TemplateDatabase $MessageDatabase
        if (-not $clone.ok) {
            Record-Phase 'message.run' 'Message delivery / ordering / unread / NXEK' 'SKIPPED' 0 '' @{} 'could not clone the message database'
        } else {
            $api1 = $null; $api2 = $null
            try {
                $api1 = Start-Api $MessageDatabase $ApiPort 'msg1'
                $firstCode = Invoke-Native $script:Node @(
                    $messageScript,
                    '--api', "http://127.0.0.1:$ApiPort",
                    '--mail-dir', $api1.MailDir,
                    '--psql', $script:Psql,
                    '--dsn', $clone.dsn,
                    '--cli', $script:CliExe,
                    '--probe', $script:ProbeExe,
                    '--report-dir', $script:MessageReportDir,
                    '--report-name', 'stage15-message-delivery',
                    '--api-log', $api1.Out,
                    '--label', $provenance.headShort
                ) $messageLog
                $rep1 = Read-JsonFile $script:MessageReportPath
                $resumeFile = Join-Path $script:MessageReportDir 'stage15-message-resume.json'
                if ($firstCode -ne 0 -or -not $rep1 -or -not (Test-Path $resumeFile)) {
                    $counts1 = if ($rep1) { $rep1.counts } else { $null }
                    Record-Phase 'message.run' 'Message delivery / ordering / unread / NXEK' 'EXECUTED_FAIL' $firstCode $messageLog ([ordered]@{
                        stage = 'first pass'; counts = $counts1; resumeStatePresent = (Test-Path $resumeFile)
                    })
                } else {
                    # Restart the API process on the same database/port: this is
                    # the restart evidence; the second pass then proves the
                    # session/unread/read cursor/MLS state survived it.
                    $oldPid = $api1.Pid
                    Stop-Api $api1
                    Start-Sleep -Milliseconds 500
                    $api2 = Start-Api $MessageDatabase $ApiPort 'msg2'
                    $secondCode = Invoke-Native $script:Node @(
                        $messageScript,
                        '--api', "http://127.0.0.1:$ApiPort",
                        '--psql', $script:Psql,
                        '--dsn', $clone.dsn,
                        '--cli', $script:CliExe,
                        '--probe', $script:ProbeExe,
                        '--report-dir', $script:MessageRestartReportDir,
                        '--report-name', 'stage15-message-restart',
                        '--resume', $resumeFile,
                        '--label', $provenance.headShort
                    ) $restartLog
                    $rep2 = Read-JsonFile $script:RestartReportPath
                    $counts1 = $rep1.counts
                    $counts2 = if ($rep2) { $rep2.counts } else { $null }
                    $ok = ($firstCode -eq 0) -and ($secondCode -eq 0) -and
                        ($counts1.stepsFailed -eq 0) -and ($counts1.phasesFailed -eq 0) -and ($counts1.stepsExecuted -gt 0) -and
                        $counts2 -and ($counts2.stepsFailed -eq 0) -and ($counts2.phasesFailed -eq 0) -and ($counts2.stepsExecuted -gt 0) -and
                        ($oldPid -ne $api2.Pid)
                    if ($ok) {
                        Record-Phase 'message.run' 'Message delivery: new/existing group, commit+application, offline/reconnect, duplicate, DESC recovery, unread/read, restart, NXEK transport' 'EXECUTED_PASS' $firstCode (Join-Path $script:MessageReportDir 'stage15-message-delivery-report.json') ([ordered]@{
                            firstPass = $counts1; restartPass = $counts2
                            apiRestart = [ordered]@{ oldPid = $oldPid; newPid = $api2.Pid; firstStartedAt = $api1.startedAt; restartedAt = $api2.startedAt }
                            firstLog = $messageLog; restartLog = $restartLog; apiLog = $api1.Out
                        })
                    } else {
                        Record-Phase 'message.run' 'Message delivery: new/existing group, commit+application, offline/reconnect, duplicate, DESC recovery, unread/read, restart, NXEK transport' 'EXECUTED_FAIL' $secondCode $restartLog ([ordered]@{
                            firstPass = $counts1; restartPass = $counts2; firstExitCode = $firstCode; restartExitCode = $secondCode
                            apiRestart = [ordered]@{ oldPid = $oldPid; newPid = $api2.Pid }
                        })
                    }
                }
            } catch {
                Record-Phase 'message.run' 'Message delivery / ordering / unread / NXEK' 'EXECUTED_FAIL' 1 $messageLog ([ordered]@{ error = "$_" })
            } finally {
                if ($api1) { Stop-Api $api1 }
                if ($api2) { Stop-Api $api2 }
            }
        }
    }
} else {
    Record-Phase 'message.run' 'Message delivery / ordering / unread / NXEK' 'SKIPPED' 0 '' @{} '-SkipMessage'
}

# ---------------------------------------------------------------------------
# Phase: browser two-client calls E2E (real LiveKit, real browsers, real
# MLS-derived E2EE media). This is media-plane evidence, NOT device proof.
# ---------------------------------------------------------------------------
$script:BrowserReportPath = Join-Path $script:ReportDir 'browser/two-client-calls-report.json'
if (-not $SkipBrowser) {
    Write-Step 'Browser two-client calls E2E (real LiveKit v1.13.9 + real Chromium + real E2EE media)'
    $livekitExe = Join-Path $script:HarnessRoot 'livekit/livekit-server.exe'
    $browserScript = Join-Path $script:Root 'scripts/calls/e2e-calls.ps1'
    if (-not (Test-Path $livekitExe)) {
        Record-Phase 'browser.e2e' 'Browser two-client calls E2E (not device proof)' 'SKIPPED' 0 '' @{} "LiveKit binary not present under $livekitExe"
    } elseif (-not (Test-Path $browserScript)) {
        Record-Phase 'browser.e2e' 'Browser two-client calls E2E (not device proof)' 'SKIPPED' 0 '' @{} 'scripts/calls/e2e-calls.ps1 is missing'
    } else {
        $browserDir = Join-Path $script:ReportDir 'browser'
        New-Dir $browserDir
        $log = Join-Path $script:ReportDir 'phase-browser-e2e.log'
        # Ports used by e2e-calls.ps1: API 18080/18081, LiveKit 7880. Make sure
        # this orchestrator's own API instances are down first.
        Stop-AllApis
        $code = Invoke-PsScript $browserScript @(
            '-ReportDir', $browserDir,
            '-Database', $BrowserDatabase,
            '-Port', "$Port",
            '-PgUser', $PgUser,
            '-SkipDownload'
        ) $log
        $rep = Read-JsonFile $script:BrowserReportPath
        if ($rep) {
            $c = $rep.counts
            $e2ee = @($rep.phases | Where-Object { $_.id -eq 'e2ee' }) | Select-Object -First 1
            $e2eeSteps = if ($e2ee) { @($e2ee.steps) } else { @() }
            $e2eeExecuted = @($e2eeSteps | Where-Object { $_.status -eq 'EXECUTED' }).Count
            $e2eeFailed = @($e2eeSteps | Where-Object { $_.status -eq 'FAILED' }).Count
            $wrongKey = @($rep.phases | Where-Object { $_.id -eq 'wrong-key' }) | Select-Object -First 1
            $noLeak = @($rep.phases | Where-Object { $_.id -eq 'no-leak' }) | Select-Object -First 1
            $ok = ($code -eq 0) -and ($c.phasesFailed -eq 0) -and ($c.phasesSkipped -eq 0) -and
                ($c.stepsExecuted -gt 0) -and ($c.stepsFailed -eq 0) -and
                ($e2eeExecuted -gt 0) -and ($e2eeFailed -eq 0) -and ($null -ne $wrongKey) -and ($null -ne $noLeak) -and
                ((@($wrongKey.steps | Where-Object { $_.status -eq 'FAILED' }).Count) -eq 0)
            $details = [ordered]@{
                phasesExecuted = $c.phasesExecuted; phasesSkipped = $c.phasesSkipped; phasesFailed = $c.phasesFailed
                stepsExecuted = $c.stepsExecuted; stepsSkipped = $c.stepsSkipped; stepsFailed = $c.stepsFailed
                e2eeSteps = $e2eeExecuted; wrongKeyPhase = ($null -ne $wrongKey); noLeakPhase = ($null -ne $noLeak)
                blockers = @($rep.blockers); report = $script:BrowserReportPath; log = $log
            }
            if ($ok) {
                Record-Phase 'browser.e2e' 'Browser two-client calls E2E: signalling, two-client room, E2EE media, wrong-key fail-closed, reconnect, no-leak (not device proof)' 'EXECUTED_PASS' $code $script:BrowserReportPath $details
            } else {
                Record-Phase 'browser.e2e' 'Browser two-client calls E2E (not device proof)' 'EXECUTED_FAIL' $code $log $details
            }
        } else {
            Record-Phase 'browser.e2e' 'Browser two-client calls E2E (not device proof)' 'EXECUTED_FAIL' $code $log ([ordered]@{ report = $script:BrowserReportPath; reportPresent = $false })
        }
    }
} else {
    Record-Phase 'browser.e2e' 'Browser two-client calls E2E (not device proof)' 'SKIPPED' 0 '' @{} '-SkipBrowser'
}

# ---------------------------------------------------------------------------
# Phase: aggregated E2EE handshake matrix + cause classes.
# ---------------------------------------------------------------------------
if (-not $SkipMatrix) {
    Write-Step 'E2EE handshake matrix (stages + evidence + cause classes)'
    $log = Join-Path $script:ReportDir 'phase-e2ee-matrix.log'
    $matrixScript = Join-Path $script:Root 'scripts/calls/stage15/build-e2ee-matrix.mjs'
    $matrixPath = Join-Path $script:ReportDir 'stage15-e2ee-matrix.json'
    if (-not (Test-Path $matrixScript)) {
        Record-Phase 'e2ee.matrix' 'E2EE handshake matrix' 'SKIPPED' 0 '' @{} 'scripts/calls/stage15/build-e2ee-matrix.mjs is missing'
    } else {
        $matrixArgs = @(
            $matrixScript,
            '--report-dir', $script:ReportDir,
            '--stage12', (Join-Path $script:ReportDir 'stage12-e2ee-report.json'),
            '--stage13', (Join-Path $script:ReportDir 'stage13-static-report.json'),
            '--identity', (Join-Path $script:ReportDir 'identity/stage15-call-identity-report.json'),
            '--message', $script:MessageReportPath,
            '--restart', $script:RestartReportPath,
            '--browser', $script:BrowserReportPath,
            '--ci', (Join-Path $script:ReportDir 'stage15-ci.json'),
            '--label', $provenance.headShort
        )
        $code = Invoke-Native $script:Node $matrixArgs $log
        $matrix = Read-JsonFile $matrixPath
        $counts = if ($matrix) { $matrix.counts } else { $null }
        if ($code -eq 0 -and $counts -and $counts.fail -eq 0 -and $counts.pass -gt 0 -and $counts.skipped -eq 0) {
            Record-Phase 'e2ee.matrix' 'E2EE handshake matrix: all executable stages PASS, device row BLOCKED' 'EXECUTED_PASS' $code $matrixPath ([ordered]@{
                rows = $counts.rows; pass = $counts.pass; fail = $counts.fail; skipped = $counts.skipped; blocked = $counts.blocked
                verdict = $matrix.verdict; matrixMd = (Join-Path $script:ReportDir 'stage15-e2ee-matrix.md')
            })
        } elseif ($code -eq 1 -or ($counts -and $counts.fail -gt 0)) {
            Record-Phase 'e2ee.matrix' 'E2EE handshake matrix' 'EXECUTED_FAIL' $code $log ([ordered]@{ counts = $counts; report = $matrixPath })
        } else {
            $skippedIds = @($matrix.rows | Where-Object { $_.status -eq 'SKIPPED' } | ForEach-Object { "$($_.id): $($_.why)" })
            Record-Phase 'e2ee.matrix' 'E2EE handshake matrix' 'SKIPPED' $code $matrixPath ([ordered]@{ counts = $counts }) ("evidence missing for: " + ($skippedIds -join '; '))
        }
    }
} else {
    Record-Phase 'e2ee.matrix' 'E2EE handshake matrix' 'SKIPPED' 0 '' @{} '-SkipMatrix'
}

# ---------------------------------------------------------------------------
# Phase: CI evidence for the final SHA (read-only; the lead dispatches).
# ---------------------------------------------------------------------------
if (-not $SkipCi) {
    Write-Step 'CI evidence for the final SHA (GitHub Actions, read-only)'
    $ciScript = Join-Path $script:Root 'scripts/calls/stage15/check-stage15-ci.ps1'
    if (-not (Test-Path $ciScript)) {
        Record-Phase 'ci.evidence' 'CI evidence (iOS simulator XCTest + Android APK) for final SHA' 'SKIPPED' 0 '' @{} 'scripts/calls/stage15/check-stage15-ci.ps1 is missing'
    } else {
        $ciLog = Join-Path $script:ReportDir 'phase-ci.log'
        $ciReport = Join-Path $script:ReportDir 'stage15-ci.json'
        $ciTarget = if ($CiSha) { $CiSha } else { $provenance.head }
        $ciRequiredList = $CiRequired -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
        $ciArgs = @('-Sha', $ciTarget, '-ReportDir', $script:ReportDir, '-WaitMinutes', "$CiWaitMinutes",
            '-RequiredWorkflows') + $ciRequiredList + @('-SummaryPath', $script:SummaryJsonPath)
        $ciCode = Invoke-PsScript $ciScript $ciArgs $ciLog
        $crep = Read-JsonFile $ciReport
        $script:CiResult = $crep
        if ($ciCode -eq 0) {
            Record-Phase 'ci.evidence' 'CI evidence (iOS simulator XCTest + Android APK) for final SHA' 'EXECUTED_PASS' $ciCode $ciReport ([ordered]@{
                sha = $ciTarget; counts = $crep.counts; runs = @($crep.runs)
            })
        } elseif ($ciCode -eq 1) {
            Record-Phase 'ci.evidence' 'CI evidence (iOS simulator XCTest + Android APK) for final SHA' 'EXECUTED_FAIL' $ciCode $ciLog ([ordered]@{
                sha = $ciTarget; counts = if ($crep) { $crep.counts } else { $null }
            })
        } else {
            $blocker = if ($crep) { $crep.status + ': ' + (@($crep.runs | Where-Object { $_.blocker } | ForEach-Object { "$($_.workflow): $($_.blocker)" }) -join '; ') } else { "no CI report produced (exit $ciCode)" }
            Record-Phase 'ci.evidence' 'CI evidence (iOS simulator XCTest + Android APK) for final SHA' 'SKIPPED' $ciCode $ciReport @{} $blocker
        }
    }
} else {
    Record-Phase 'ci.evidence' 'CI evidence for final SHA' 'SKIPPED' 0 '' @{} '-SkipCi'
}

# ---------------------------------------------------------------------------
# Explicit BLOCKED rows: physical devices and locally executed Swift/Kotlin.
# ---------------------------------------------------------------------------
[void]$script:Phases.Add([ordered]@{
    id       = 'device.execution'
    title    = 'Physical iPhone + Android call (Cross-device audio/video, CallKit/AVAudioSession, cross-device E2EE)'
    status   = 'BLOCKED'
    exitCode = $null
    evidence = 'docs/calls/TESTING.md § Stage 15 two-device matrix'
    blocker  = 'no physical devices, no Xcode/Android SDK, no Apple/Google credentials on this host; browser + protocol evidence is not device proof'
    details  = @{}
})
[void]$script:Phases.Add([ordered]@{
    id       = 'tests.swift_local'
    title    = 'Swift unit tests (ios/Tests) / Kotlin tests executed locally on this host'
    status   = 'BLOCKED'
    exitCode = $null
    evidence = 'ios/Tests/**, Sources/NexusAndroid; CI row ci.evidence'
    blocker  = 'no Swift compiler/xcodebuild/Android SDK on this Windows host; the XCTest bundle is compiled and executed by ios-unsigned-ipa CI (row ci.evidence) and android-apk builds the Skip app; neither is claimed locally'
    details  = @{}
})

# ---------------------------------------------------------------------------
# Emit an executed-vs-skipped markdown table (used by docs/calls/TESTING.md).
# ---------------------------------------------------------------------------
$md = New-Object System.Collections.ArrayList
[void]$md.Add('# NEXUS stage-15 executed vs skipped')
[void]$md.Add('')
[void]$md.Add(('Generated: {0}  ' -f $provenance.date))
[void]$md.Add(('Tree: branch `{0}` @ `{1}` (uncommitted paths at run start: {2})  ' -f $provenance.branch, $provenance.head, $provenance.uncommitted.Count))
[void]$md.Add('')
[void]$md.Add('| Phase | Status | Evidence | Blocker |')
[void]$md.Add('|---|---|---|---|')
foreach ($p in $script:Phases) {
    $ev = if ($p.evidence) { $p.evidence.Replace('|', '\|') } else { '' }
    $blk = if ($p.blocker) { $p.blocker.Replace('|', '\|') } else { '' }
    [void]$md.Add(('| {0} | {1} | {2} | {3} |' -f $p.id, $p.status, $ev, $blk))
}
Set-Content -Path $script:SummaryMdPath -Value ($md -join "`n") -Encoding UTF8

# ---------------------------------------------------------------------------
# Summary + verdict.
# ---------------------------------------------------------------------------
Stop-AllApis
$pass = @($script:Phases | Where-Object { $_.status -eq 'EXECUTED_PASS' }).Count
$fail = @($script:Phases | Where-Object { $_.status -eq 'EXECUTED_FAIL' }).Count
$skipped = @($script:Phases | Where-Object { $_.status -eq 'SKIPPED' }).Count
$blocked = @($script:Phases | Where-Object { $_.status -eq 'BLOCKED' }).Count

$verdict = 'EXECUTED_PASS'
if ($fail -gt 0) { $verdict = 'EXECUTED_FAIL' }
elseif (($skipped -gt 0) -or ($blocked -gt 0)) { $verdict = 'EXECUTED_PASS_WITH_SKIPS' }
if ($RequireAll -and (($skipped -gt 0) -or ($blocked -gt 0))) { $verdict = 'EXECUTED_FAIL' }

$summary = [ordered]@{
    kind       = 'stage15-independent-e2e-qa'
    verdict    = $verdict
    provenance = $provenance
    counts     = [ordered]@{
        executedPass = $pass; executedFail = $fail; skipped = $skipped; blocked = $blocked; phases = $script:Phases.Count
    }
    note       = 'EXECUTED_PASS_WITH_SKIPS is NOT a full pass: skipped/blocked rows list the exact blocker and are never counted as passes. Physical device rows are BLOCKED; Swift/Kotlin tests are CI-GATED (ci.evidence row).'
    phases     = @($script:Phases)
    rust       = $script:RustResults
    ci         = $script:CiResult
    failures   = @($script:Failures)
    reportDir  = $script:ReportDir
    summaryPath = $script:SummaryJsonPath
    executedVsSkipped = $script:SummaryMdPath
    matrices   = [ordered]@{
        e2ee = (Join-Path $script:ReportDir 'stage15-e2ee-matrix.json')
        executedVsSkipped = $script:SummaryMdPath
    }
}
$summary | ConvertTo-Json -Depth 14 | Set-Content -Path $script:SummaryJsonPath -Encoding UTF8

Write-Host ''
Write-Host '=== Stage-15 QA summary ==='
foreach ($p in $script:Phases) {
    $line = "  {0,-14} {1}" -f $p.status, $p.id
    if ($p.status -eq 'SKIPPED' -or $p.status -eq 'BLOCKED') { $line += "  -- $($p.blocker)" }
    $color = if ($p.status -eq 'EXECUTED_PASS') { 'Green' } elseif ($p.status -eq 'EXECUTED_FAIL') { 'Red' } else { 'Yellow' }
    Write-Host $line -ForegroundColor $color
}
Write-Host ''
Write-Host ("executed pass: {0}; executed fail: {1}; skipped: {2}; blocked: {3}" -f $pass, $fail, $skipped, $blocked)
if ($fail -gt 0) {
    Write-Host 'STAGE-15 QA RESULT: EXECUTED_FAIL' -ForegroundColor Red
    foreach ($f in $script:Failures) { Write-Host "  - $f" -ForegroundColor Red }
} elseif ($verdict -eq 'EXECUTED_PASS_WITH_SKIPS') {
    Write-Host 'STAGE-15 QA RESULT: EXECUTED_PASS_WITH_SKIPS (not a full pass; see blockers)' -ForegroundColor Yellow
} else {
    Write-Host 'STAGE-15 QA RESULT: EXECUTED_PASS (all requested phases executed)' -ForegroundColor Green
}
Write-Host "Summary: $($script:SummaryJsonPath)"
Write-Host "Executed vs skipped: $($script:SummaryMdPath)"
Write-Host "Report dir: $($script:ReportDir)"
exit $(if ($fail -gt 0) { 1 } else { 0 })
