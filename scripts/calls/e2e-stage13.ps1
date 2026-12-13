# NEXUS stage-13 independent regression QA orchestrator (Windows host).
#
# Executes the independent stage-13 verification pass and writes one
# machine-readable summary. The fixes this pass verifies:
#   1. MLS roster FFI + strict Swift bridge (nexus_members_json raw bytes;
#      rosterStrict/memberIdentities throw on FFI/JSON/UTF-8 failure; no silent
#      [] for a real group) — Rust roster_ffi tests + Swift XCTest via CI;
#   2. message/group setup from the ACTUAL roster before add_member (lost
#      UserDefaults marker must not re-add the peer; no DuplicateSignatureKey
#      false failure; first/repeat send; recovery after failure);
#   3. call attach lifecycle: precise startCall-before-attach error, attach on
#      cold start/refresh/foreground/offline restore, detach/attach race
#      generation guard, transport/provider/sender cleared on logout,
#      reattach after refresh, iOS + Android parity;
#   4. stage-12 E2EE/NXEK invariants unchanged (stage-12 static verifier).
#
# Phases: static13, static12, mobileStatic, ffiProbe, rust feature/plain/delta,
# rust lint (CI parity), go internal/mvp, MLS E2E, browser calls E2E, diagnose,
# CI evidence for the final SHA. Every phase is EXECUTED_PASS / EXECUTED_FAIL /
# SKIPPED / BLOCKED with the exact blocker. A skipped or blocked row is NEVER
# counted as a pass; the final line then says EXECUTED_PASS_WITH_SKIPS and lists
# the blockers. Physical devices remain BLOCKED (browser E2E is not device
# proof). The iOS XCTest bundle is CI-GATED (no Swift toolchain here); the CI
# phase records whether it actually executed for the final SHA.
#
# Usage (repo root):
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-stage13.ps1
#   ... -SkipBrowser -SkipCi          (fast local regression pass)
#   ... -CiSha <final-sha> -CiWaitMinutes 120
#
# Requirements: .tools/go + .tools/pg (or -Dsn), cargo, node 20+, Chromium/Edge
# and the LiveKit binary under .tools/call-harness/livekit for the browser
# phase. Everything is written under the report dir (git-ignored).

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$ReportDir = '',
    [int]$Port = 55432,
    [string]$PgUser = 'postgres',
    [string]$Dsn = '',
    [string]$GoTestDatabase = 'nexus_stage13_go',
    [string]$GoTestTemplateDb = 'nexus_poc',
    [string]$MlsDatabase = 'nexus_e2e',
    [string]$BrowserDatabase = 'nexus_calls_e2e',
    [string]$CargoTargetDir = '.tools/stage12-qa/cargo-target',
    [int]$RustMinWithFeature = 85,
    [int]$RustMinWithoutFeature = 83,
    [int]$RustFeatureDelta = 2,
    [int[]] $RustJobs = @(2),
    [int]$GoRetries = 1,
    [string]$CiSha = '',
    [int]$CiWaitMinutes = 0,
    [string]$CiRequired = 'ios-unsigned-ipa,android-apk',
    [switch]$SkipStatic,
    [switch]$SkipRust,
    [switch]$SkipRustWithoutFeature,
    [switch]$SkipLint,
    [switch]$SkipFfiProbe,
    [switch]$SkipGo,
    [switch]$SkipMls,
    [switch]$SkipBrowser,
    [switch]$SkipDiagnose,
    [switch]$SkipCi,
    [switch]$KeepBrowserServices,
    [switch]$RequireAll
)

$ErrorActionPreference = 'Continue'
$script:ScriptDir = $PSScriptRoot
if (-not $script:ScriptDir) { $script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent $script:ScriptDir) }
$script:Root = (Resolve-Path $RepoRoot).Path
if (-not $ReportDir) { $ReportDir = Join-Path $script:Root '.tools/call-harness/logs/stage13' }
New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null
$script:ReportDir = (Resolve-Path $ReportDir).Path

$script:Go = Join-Path $script:Root '.tools/go/bin/go.exe'
$script:Goose = Join-Path $script:Root '.tools/gopath/bin/goose.exe'
$script:PgBinDir = Join-Path $script:Root '.tools/pg/dist/pgsql/bin'
$script:Psql = Join-Path $script:PgBinDir 'psql.exe'
$script:PgIsReady = Join-Path $script:PgBinDir 'pg_isready.exe'
$script:PgCtl = Join-Path $script:PgBinDir 'pg_ctl.exe'
$script:Phases = New-Object System.Collections.ArrayList
$script:Failures = New-Object System.Collections.ArrayList
$script:RustResults = [ordered]@{}
$script:CiResult = $null
$script:SummaryJsonPath = Join-Path $script:ReportDir 'stage13-summary.json'

function New-Dir([string]$Path) {
    if (-not (Test-Path $Path)) { New-Item -ItemType Directory -Force -Path $Path | Out-Null }
}

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "=== $Text ===" -ForegroundColor Cyan
}

function Record-Phase([string]$Id, [string]$Title, [string]$Status, [int]$ExitCode, [string]$Evidence, $Details, [string]$Blocker = '') {
    [void]$script:Phases.Add([ordered]@{
        id       = $Id
        title    = $Title
        status   = $Status
        exitCode = $ExitCode
        evidence = $Evidence
        blocker  = $Blocker
        details  = $Details
    })
    $color = if ($Status -eq 'EXECUTED_PASS') { 'Green' } elseif ($Status -eq 'SKIPPED' -or $Status -eq 'BLOCKED') { 'Yellow' } else { 'Red' }
    Write-Host ("[{0}] {1}" -f $Status, $Id) -ForegroundColor $color
    if ($Status -eq 'EXECUTED_FAIL') {
        [void]$script:Failures.Add("$Id (exit $ExitCode); evidence: $Evidence")
    }
}

function Invoke-ScriptLog([string]$ScriptPath, [string[]]$ScriptArgs, [string]$LogPath) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & powershell -NoProfile -ExecutionPolicy Bypass -File $ScriptPath @ScriptArgs 2>&1 | Tee-Object -FilePath $LogPath | ForEach-Object { Write-Host $_ }
    $code = $LASTEXITCODE
    $ErrorActionPreference = $previous
    return $code
}

function Read-JsonFile([string]$Path) {
    if (-not (Test-Path $Path)) { return $null }
    try { return Get-Content $Path -Raw | ConvertFrom-Json } catch { return $null }
}

# ---------------------------------------------------------------------------
# Provenance: what tree this pass actually verified.
# ---------------------------------------------------------------------------
$provenance = [ordered]@{
    date        = (Get-Date).ToString('o')
    host        = "$env:COMPUTERNAME ($env:OS)"
    branch      = (& git -C $script:Root rev-parse --abbrev-ref HEAD 2>$null | Out-String).Trim()
    head        = (& git -C $script:Root rev-parse HEAD 2>$null | Out-String).Trim()
    headShort   = (& git -C $script:Root rev-parse --short HEAD 2>$null | Out-String).Trim()
    uncommitted = @(& git -C $script:Root status --porcelain 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    diffStat    = @(& git -C $script:Root diff --stat 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    node        = (& node --version 2>$null | Out-String).Trim()
    cargo       = (& cargo --version 2>$null | Out-String).Trim()
    reportDir   = $script:ReportDir
    cargoTargetDir = $CargoTargetDir
}
Write-Host 'NEXUS stage-13 regression QA'
Write-Host ("repo={0} branch={1} head={2}" -f $script:Root, $provenance.branch, $provenance.head)
Write-Host ("uncommitted paths: {0}" -f $provenance.uncommitted.Count)
Write-Host "report dir: $script:ReportDir"

# ---------------------------------------------------------------------------
# Phase 1: stage-13 static/behaviour verifier (roster, messages, calls, Android).
# ---------------------------------------------------------------------------
if (-not $SkipStatic) {
    Write-Step 'Static: stage-13 roster/messages/calls/Android verifier'
    $log = Join-Path $script:ReportDir 'phase-static13.log'
    $report = Join-Path $script:ReportDir 'stage13-static-report.json'
    $nodeScript = Join-Path $script:Root 'scripts/calls/verify-stage13.mjs'
    if (-not (Test-Path $nodeScript)) {
        Record-Phase 'static13' 'Stage-13 static verifier' 'SKIPPED' 0 $log @{} 'scripts/calls/verify-stage13.mjs is missing'
    } else {
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & node $nodeScript --report-dir $script:ReportDir --label $provenance.headShort 2>&1 | Tee-Object -FilePath $log | ForEach-Object { Write-Host $_ }
        $code = $LASTEXITCODE
        $ErrorActionPreference = $previous
        $counts = $null
        $rep = Read-JsonFile $report
        if ($rep) { $counts = $rep.counts }
        if ($code -eq 0 -and $counts) {
            Record-Phase 'static13' 'Stage-13 static verifier (roster/messages/calls/Android)' 'EXECUTED_PASS' $code $report ([ordered]@{
                checks = $counts.total; passed = $counts.passed; failed = $counts.failed; info = $counts.info
            })
        } else {
            Record-Phase 'static13' 'Stage-13 static verifier (roster/messages/calls/Android)' 'EXECUTED_FAIL' $code $log ([ordered]@{
                report = $report; reportPresent = ($null -ne $rep); counts = $counts
            })
        }
    }

    # -----------------------------------------------------------------------
    # Phase 2: stage-12 static verifier — the E2EE/NXEK regression gate must
    # still pass unchanged on the stage-13 tree.
    # -----------------------------------------------------------------------
    Write-Step 'Static: stage-12 NXEK/E2EE verifier (regression, must stay green)'
    $log12 = Join-Path $script:ReportDir 'phase-static12.log'
    $report12 = Join-Path $script:ReportDir 'stage12-e2ee-report.json'
    $nodeScript12 = Join-Path $script:Root 'scripts/calls/verify-stage12-e2ee.mjs'
    if (-not (Test-Path $nodeScript12)) {
        Record-Phase 'static12' 'Stage-12 NXEK/E2EE verifier (regression)' 'SKIPPED' 0 $log12 @{} 'scripts/calls/verify-stage12-e2ee.mjs is missing'
    } else {
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & node $nodeScript12 --report-dir $script:ReportDir 2>&1 | Tee-Object -FilePath $log12 | ForEach-Object { Write-Host $_ }
        $code = $LASTEXITCODE
        $ErrorActionPreference = $previous
        $counts = $null
        $rep = Read-JsonFile $report12
        if ($rep) { $counts = $rep.counts }
        if ($code -eq 0 -and $counts) {
            Record-Phase 'static12' 'Stage-12 NXEK/E2EE verifier (regression, unchanged gate)' 'EXECUTED_PASS' $code $report12 ([ordered]@{
                checks = $counts.total; passed = $counts.passed; failed = $counts.failed; info = $counts.info
            })
        } else {
            Record-Phase 'static12' 'Stage-12 NXEK/E2EE verifier (regression, unchanged gate)' 'EXECUTED_FAIL' $code $log12 ([ordered]@{
                report = $report12; counts = $counts
            })
        }
    }

    # -----------------------------------------------------------------------
    # Phase 3: existing mobile call-core static verifier (stage-11 contract).
    # -----------------------------------------------------------------------
    Write-Step 'Static: mobile call-core verifier (existing contract)'
    $logMobile = Join-Path $script:ReportDir 'phase-mobile-static.log'
    $mobileScript = Join-Path $script:Root 'scripts/calls/verify-mobile-call-core.mjs'
    if (-not (Test-Path $mobileScript)) {
        Record-Phase 'mobile.static' 'Mobile call-core static verifier' 'SKIPPED' 0 $logMobile @{} 'scripts/calls/verify-mobile-call-core.mjs is missing'
    } else {
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & node $mobileScript --report-dir '.tools/call-harness/logs/stage13' 2>&1 | Tee-Object -FilePath $logMobile | ForEach-Object { Write-Host $_ }
        $code = $LASTEXITCODE
        $ErrorActionPreference = $previous
        $rep = Read-JsonFile (Join-Path $script:Root '.tools/call-harness/logs/stage13/mobile-call-core-report.json')
        $counts = if ($rep) { $rep.counts } else { $null }
        if ($code -eq 0 -and $counts) {
            Record-Phase 'mobile.static' 'Mobile call-core static verifier (existing contract)' 'EXECUTED_PASS' $code (Join-Path $script:ReportDir 'mobile-call-core.log') ([ordered]@{
                checks = $counts.total; passed = $counts.pass; failed = $counts.fail; info = $counts.info
            })
        } else {
            Record-Phase 'mobile.static' 'Mobile call-core static verifier (existing contract)' 'EXECUTED_FAIL' $code $logMobile ([ordered]@{ counts = $counts })
        }
    }
} else {
    Record-Phase 'static13' 'Stage-13 static verifier' 'SKIPPED' 0 '' @{} '-SkipStatic'
    Record-Phase 'static12' 'Stage-12 NXEK/E2EE verifier (regression)' 'SKIPPED' 0 '' @{} '-SkipStatic'
    Record-Phase 'mobile.static' 'Mobile call-core static verifier' 'SKIPPED' 0 '' @{} '-SkipStatic'
}

# ---------------------------------------------------------------------------
# Phase 4: independent C-ABI roster probe.
# The probe crate lives in scripts/calls/ffi-probe (tracked QA fixture) and
# links the real nexus-crypto crate, calling nexus_members_json /
# nexus_member_leaves_json exactly like the mobile hosts do.
# ---------------------------------------------------------------------------
if (-not $SkipFfiProbe) {
    Write-Step 'C ABI: roster probe (nexus_members_json vs nexus_member_leaves_json)'
    $probeManifest = Join-Path $script:Root 'scripts/calls/ffi-probe/Cargo.toml'
    $probeLog = Join-Path $script:ReportDir 'phase-ffi-probe.log'
    $probeJson = Join-Path $script:ReportDir 'ffi-roster-probe.json'
    if (-not (Test-Path $probeManifest)) {
        Record-Phase 'ffi.probe' 'Roster C ABI probe' 'SKIPPED' 0 $probeLog @{} 'scripts/calls/ffi-probe is missing'
    } else {
        $probeTarget = if ($CargoTargetDir) { (Resolve-Path (Join-Path $script:Root $CargoTargetDir) -ErrorAction SilentlyContinue) } else { $null }
        if (-not $probeTarget) { $probeTarget = Join-Path $script:Root '.tools/stage13qa/cargo-target' }
        New-Dir $probeTarget
        $previousTarget = $env:CARGO_TARGET_DIR
        $env:CARGO_TARGET_DIR = $probeTarget.Path
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & cargo build --manifest-path $probeManifest 2>&1 | Tee-Object -FilePath $probeLog | ForEach-Object { Write-Host $_ }
        $buildCode = $LASTEXITCODE
        $exe = Join-Path $probeTarget.Path 'debug/stage13-ffi-probe.exe'
        if (-not (Test-Path $exe)) { $exe = Join-Path $probeTarget.Path 'debug/stage13-ffi-probe' }
        $runCode = 1
        if ($buildCode -eq 0 -and (Test-Path $exe)) {
            $env:STAGE13_PROBE_OUT = $probeJson
            & $exe 2>&1 | Tee-Object -FilePath $probeLog -Append | Out-Null
            $runCode = $LASTEXITCODE
            Remove-Item Env:STAGE13_PROBE_OUT -ErrorAction SilentlyContinue
        }
        $env:CARGO_TARGET_DIR = $previousTarget
        $ErrorActionPreference = $previous
        if ($buildCode -ne 0 -or $runCode -ne 0 -or -not (Test-Path $probeJson)) {
            Record-Phase 'ffi.probe' 'Roster C ABI probe (build+run)' 'EXECUTED_FAIL' $runCode $probeLog ([ordered]@{
                buildExitCode = $buildCode; runExitCode = $runCode; probeJsonPresent = (Test-Path $probeJson)
            })
        } else {
            # Contract evaluation (independent node verifier).
            $verifyLog = Join-Path $script:ReportDir 'phase-ffi-verify.log'
            $verifyReport = Join-Path $script:ReportDir 'stage13-ffi-report.json'
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            & node (Join-Path $script:Root 'scripts/calls/verify-stage13-ffi.mjs') --probe $probeJson --report-dir $script:ReportDir 2>&1 | Tee-Object -FilePath $verifyLog | ForEach-Object { Write-Host $_ }
            $verifyCode = $LASTEXITCODE
            $ErrorActionPreference = $previous
            $vrep = Read-JsonFile $verifyReport
            $vcounts = if ($vrep) { $vrep.counts } else { $null }
            if ($verifyCode -eq 0 -and $vcounts) {
                Record-Phase 'ffi.probe' 'Roster C ABI contract (nexus_members_json/member_leaves parity, strict errors)' 'EXECUTED_PASS' $verifyCode $verifyReport ([ordered]@{
                    checks = $vcounts.total; passed = $vcounts.passed; failed = $vcounts.failed
                    probe = $probeJson; log = $verifyLog
                })
            } else {
                Record-Phase 'ffi.probe' 'Roster C ABI contract (nexus_members_json/member_leaves parity, strict errors)' 'EXECUTED_FAIL' $verifyCode $verifyLog ([ordered]@{
                    report = $verifyReport; counts = $vcounts
                })
            }
        }
    }
} else {
    Record-Phase 'ffi.probe' 'Roster C ABI probe' 'SKIPPED' 0 '' @{} '-SkipFfiProbe'
}

# ---------------------------------------------------------------------------
# Phase 5/6/7: Rust crypto suite. Two variants are executed on purpose:
#   - CI variant: `--features test-faults --all-targets`  (>= RustMinWithFeature)
#   - plain variant: `--all-targets` (>= RustMinWithoutFeature; the 2
#     feature-gated persistence tests are not compiled)
# Plus the new stage-13 roster_ffi tests, which run in both variants. The delta
# must still be exactly RustFeatureDelta (2): a different delta means test
# wiring changed and must be explained, not silently accepted.
# ---------------------------------------------------------------------------
function Invoke-CargoVariant([string]$Id, [string[]]$ExtraArgs, [int]$ExpectedMin, [string]$Title) {
    $log = Join-Path $script:ReportDir "phase-rust-$Id.log"
    $cargoArgs = @('test', '-p', 'nexus-crypto') + $ExtraArgs + @('--all-targets', '-j', "$($RustJobs[0])")
    Write-Host ("> cargo " + ($cargoArgs -join ' '))
    $previousTarget = $env:CARGO_TARGET_DIR
    if ($CargoTargetDir) { $env:CARGO_TARGET_DIR = (Resolve-Path (Join-Path $script:Root $CargoTargetDir)).Path }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & cargo @cargoArgs 2>&1 | Tee-Object -FilePath $log | ForEach-Object { Write-Host $_ }
    $code = $LASTEXITCODE
    $ErrorActionPreference = $previous
    $sw.Stop()
    if ($CargoTargetDir) { $env:CARGO_TARGET_DIR = $previousTarget }

    $passed = 0; $failed = 0; $ignored = 0; $resultLines = 0
    $failedNames = New-Object System.Collections.ArrayList
    $inFailures = $false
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
            'cargo exited non-zero with no failing test names; inspect the log for an environment/toolchain error (disk space, OOM, linker)'
        } elseif ($passed -lt $ExpectedMin) {
            "test count regression: got $passed passed, expected at least $ExpectedMin"
        } elseif ($ignored -gt 0) { "skipped/ignored tests present: $ignored (a skipped test is never counted as a pass)" }
        else { 'failing tests' }
        $counts['diagnosis'] = $why
        Record-Phase "rust.$Id" $Title 'EXECUTED_FAIL' $code $log $counts
    }
}

if (-not $SkipRust) {
    Write-Step 'Rust: cargo test -p nexus-crypto --features test-faults --all-targets'
    Invoke-CargoVariant 'feature' @('--features', 'test-faults') $RustMinWithFeature 'Rust crypto suite (CI variant, test-faults; includes stage-13 roster_ffi tests)'
    if (-not $SkipRustWithoutFeature) {
        Write-Step 'Rust: cargo test -p nexus-crypto --all-targets (plain variant)'
        Invoke-CargoVariant 'plain' @() $RustMinWithoutFeature 'Rust crypto suite (plain variant)'
    }
    if ($script:RustResults.Contains('feature') -and $script:RustResults.Contains('plain')) {
        $delta = $script:RustResults['feature'].passed - $script:RustResults['plain'].passed
        if ($delta -ne $RustFeatureDelta) {
            Record-Phase 'rust.delta' 'Feature-gated test delta explained' 'EXECUTED_FAIL' 0 $script:ReportDir ([ordered]@{
                withFeature = $script:RustResults['feature'].passed
                without = $script:RustResults['plain'].passed
                delta = $delta; expectedDelta = $RustFeatureDelta
            })
        } else {
            Record-Phase 'rust.delta' 'Feature-gated test delta explained' 'EXECUTED_PASS' 0 $script:ReportDir ([ordered]@{
                withFeature = $script:RustResults['feature'].passed
                without = $script:RustResults['plain'].passed
                featureGatedTests = $delta
            })
        }
    }

    # CI-parity lint gate (ci.yml runs cargo fmt --check and clippy -D warnings).
    if (-not $SkipLint) {
        Write-Step 'Rust: fmt --check + clippy -D warnings (CI parity)'
        $log = Join-Path $script:ReportDir 'phase-rust-lint.log'
        $previousTarget = $env:CARGO_TARGET_DIR
        if ($CargoTargetDir) { $env:CARGO_TARGET_DIR = (Resolve-Path (Join-Path $script:Root $CargoTargetDir)).Path }
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & cargo fmt --all -- --check 2>&1 | Tee-Object -FilePath $log | ForEach-Object { Write-Host $_ }
        $fmtCode = $LASTEXITCODE
        & cargo clippy -p nexus-crypto --all-targets -- -D warnings 2>&1 | Tee-Object -FilePath $log -Append | ForEach-Object { Write-Host $_ }
        $clippyCode = $LASTEXITCODE
        $ErrorActionPreference = $previous
        if ($CargoTargetDir) { $env:CARGO_TARGET_DIR = $previousTarget }
        # Classify fmt failures: a file that does not exist at the pre-stage-13
        # baseline (6fe6a1f) is a stage-13 regression; a file that already
        # existed there may be a pre-existing formatting drift on release-alpha
        # (ci.yml only runs on stage4-5/main/PR, so it can go unnoticed).
        $fmtFiles = @()
        foreach ($line in [System.IO.File]::ReadAllLines($log)) {
            # rustfmt prints: Diff in \\?\C:\...\file.rs:100:
            $m = [regex]::Match($line, 'Diff in (.+?):(\d+):?\s*$')
            if ($m.Success) {
                $p = $m.Groups[1].Value.Trim()
                $p = $p -replace '^\\\\\?\\', ''
                $rel = $p.Replace($script:Root + '\', '').Replace('\', '/')
                if ($rel -notmatch '^[A-Za-z]:/') { $fmtFiles += $rel }
            }
        }
        $fmtFiles = @($fmtFiles | Sort-Object -Unique)
        $baselineHead = '6fe6a1f'
        $newInStage13 = @(); $preExisting = @()
        foreach ($f in $fmtFiles) {
            $existsInBaseline = $false
            if ($f) {
                & git -C $script:Root cat-file -e "${baselineHead}:$f" 2>$null
                $existsInBaseline = ($LASTEXITCODE -eq 0)
            }
            if ($existsInBaseline) { $preExisting += $f } else { $newInStage13 += $f }
        }
        $details = [ordered]@{
            fmtExitCode = $fmtCode
            clippyExitCode = $clippyCode
            fmtFiles = @($fmtFiles)
            fmtFilesNewInStage13 = @($newInStage13)
            fmtFilesPreExistingAtBaseline = @($preExisting)
        }
        $details['diagnosis'] = if ($fmtCode -eq 0) { 'fmt clean' } elseif ($newInStage13.Count -gt 0) {
            "rustfmt fails; stage-13-introduced files: $($newInStage13 -join ', ')"
        } else { 'rustfmt fails only on files already unformatted at the pre-stage-13 baseline (pre-existing drift)' }
        if ($fmtCode -eq 0 -and $clippyCode -eq 0) {
            Record-Phase 'rust.lint' 'Rust fmt + clippy (CI parity)' 'EXECUTED_PASS' 0 $log $details
        } else {
            Record-Phase 'rust.lint' 'Rust fmt + clippy (CI parity)' 'EXECUTED_FAIL' $fmtCode $log $details
        }
    } else {
        Record-Phase 'rust.lint' 'Rust fmt + clippy (CI parity)' 'SKIPPED' 0 '' @{} '-SkipLint'
    }
} else {
    Record-Phase 'rust.feature' 'Rust crypto suite (CI variant, test-faults)' 'SKIPPED' 0 '' @{} '-SkipRust'
    Record-Phase 'rust.plain' 'Rust crypto suite (plain variant)' 'SKIPPED' 0 '' @{} '-SkipRust'
    Record-Phase 'rust.lint' 'Rust fmt + clippy (CI parity)' 'SKIPPED' 0 '' @{} '-SkipRust'
}

# ---------------------------------------------------------------------------
# Phase 7b: ensure the local PostgreSQL cluster (127.0.0.1:Port) is up for the
# Go and MLS phases. Uses the same .tools/pg cluster as scripts/e2e-mls.ps1;
# -Dsn means an external server and is reported as an explicit skip.
# ---------------------------------------------------------------------------
if ((-not $SkipGo) -or (-not $SkipMls)) {
    if ($Dsn) {
        Record-Phase 'pg.ensure' 'Local PostgreSQL cluster for Go/MLS phases' 'SKIPPED' 0 '' @{} "-Dsn provided (external database)"
    } elseif (-not (Test-Path $script:Psql)) {
        Record-Phase 'pg.ensure' 'Local PostgreSQL cluster for Go/MLS phases' 'SKIPPED' 0 '' @{} 'PostgreSQL binaries not present under .tools/pg'
    } else {
        $ready = $false
        & $script:PgIsReady -h 127.0.0.1 -p $Port -q 2>$null; $ready = ($LASTEXITCODE -eq 0)
        $startedHere = $false
        if (-not $ready) {
            $pgData = Join-Path $script:Root '.tools/pg/data'
            $pgLog = Join-Path $script:Root '.tools/pg/pg.log'
            if ((Test-Path $script:PgCtl) -and (Test-Path $pgData)) {
                New-Dir (Join-Path $script:Root '.tools/pg')
                # The arguments are pre-quoted: Start-Process -ArgumentList does
                # not quote array items, and a native call piped into
                # ForEach-Object would block forever because the started
                # postmaster inherits the pipe and never closes it.
                $pgArgString = '-D "{0}" -l "{1}" -o "-p {2}" -w -t 60 start' -f $pgData, $pgLog, $Port
                $ctlOut = Join-Path $script:ReportDir 'pg-ctl.out.log'
                $ctlErr = Join-Path $script:ReportDir 'pg-ctl.err.log'
                Write-Host "> $script:PgCtl $pgArgString"
                Start-Process -FilePath $script:PgCtl -ArgumentList $pgArgString -NoNewWindow -Wait `
                    -RedirectStandardOutput $ctlOut -RedirectStandardError $ctlErr | Out-Null
                $pgStartCode = $LASTEXITCODE
                $startedHere = $true
                for ($i = 0; $i -lt 30; $i++) {
                    & $script:PgIsReady -h 127.0.0.1 -p $Port -q 2>$null
                    if ($LASTEXITCODE -eq 0) { $ready = $true; break }
                    Start-Sleep -Seconds 2
                }
                if (-not $ready) { Write-Host "pg_ctl start exit=$pgStartCode; still not ready" -ForegroundColor Yellow }
            }
        }
        if ($ready) {
            Record-Phase 'pg.ensure' 'Local PostgreSQL cluster for Go/MLS phases' 'EXECUTED_PASS' 0 (Join-Path $script:Root '.tools/pg/pg.log') ([ordered]@{ port = $Port; startedHere = $startedHere })
        } else {
            Record-Phase 'pg.ensure' 'Local PostgreSQL cluster for Go/MLS phases' 'SKIPPED' 0 '' @{} "PostgreSQL not reachable on 127.0.0.1:$Port and could not be started (see .tools/pg/pg.log)"
        }
    }
} else {
    Record-Phase 'pg.ensure' 'Local PostgreSQL cluster for Go/MLS phases' 'SKIPPED' 0 '' @{} '-SkipGo -SkipMls'
}

# ---------------------------------------------------------------------------
# Phase 8: Go internal/mvp suite (calls, LiveKit tokens, signalling, WS, MLS
# commit serialization + the rest of the server surface). Needs a migrated
# PostgreSQL database cloned from a template; tests TRUNCATE it.
# ---------------------------------------------------------------------------
$goDsn = $Dsn
if (-not $SkipGo) {
    Write-Step "Go: go test ./internal/mvp (database $GoTestDatabase)"
    $log = Join-Path $script:ReportDir 'phase-go-mvp.log'
    $prepOk = $true; $prepBlocker = ''
    if (-not $goDsn) {
        if (-not (Test-Path $script:Psql)) {
            $prepOk = $false; $prepBlocker = 'psql not found under .tools/pg; pass -Dsn'
        } else {
            $ready = $false
            if (Test-Path $script:PgIsReady) {
                & $script:PgIsReady -h 127.0.0.1 -p $Port -q 2>$null; $ready = ($LASTEXITCODE -eq 0)
            }
            if (-not $ready) {
                $prepOk = $false; $prepBlocker = "PostgreSQL is not reachable on 127.0.0.1:$Port"
            } else {
                $templateVersion = (& $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d $GoTestTemplateDb -Atc "select max(version_id) from goose_db_version" 2>&1 | Out-String).Trim()
                if ($LASTEXITCODE -ne 0 -or -not ($templateVersion -match '^\d+$')) {
                    # Create + migrate the template database in-place (same
                    # migrations directory the server uses) instead of skipping.
                    Write-Host "template database '$GoTestTemplateDb' is missing/not migrated; creating it"
                    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -c "CREATE DATABASE `"$GoTestTemplateDb`"" 2>&1 | Out-Null
                    if (Test-Path $script:Goose) {
                        $gooseDsn = "postgres://$PgUser@127.0.0.1:$Port/${GoTestTemplateDb}?sslmode=disable"
                        & $script:Goose -dir (Join-Path $script:Root 'migrations') postgres $gooseDsn up 2>&1 | ForEach-Object { Write-Host $_ }
                        $templateVersion = (& $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d $GoTestTemplateDb -Atc "select max(version_id) from goose_db_version" 2>&1 | Out-String).Trim()
                    }
                }
                if (-not ($templateVersion -match '^\d+$')) {
                    $prepOk = $false
                    $prepBlocker = "template database '$GoTestTemplateDb' could not be created/migrated (goose: $script:Goose)"
                } else {
                    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -Atc "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='$GoTestTemplateDb' AND pid <> pg_backend_pid()" 2>&1 | Out-Null
                    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -c "DROP DATABASE IF EXISTS `"$GoTestDatabase`" WITH (FORCE)" 2>&1 | Out-Null
                    & $script:Psql -h 127.0.0.1 -p $Port -U $PgUser -d postgres -c "CREATE DATABASE `"$GoTestDatabase`" TEMPLATE `"$GoTestTemplateDb`"" 2>&1 | Out-Null
                    if ($LASTEXITCODE -ne 0) {
                        $prepOk = $false; $prepBlocker = 'could not clone the migrated template database'
                    } else {
                        $goDsn = "postgres://$PgUser@127.0.0.1:$Port/${GoTestDatabase}?sslmode=disable"
                        Write-Host "database cloned: $goDsn (goose $templateVersion)"
                    }
                }
            }
        }
    }
    if (-not $prepOk) {
        Record-Phase 'go.mvp' 'Go internal/mvp suite' 'SKIPPED' 0 '' @{} $prepBlocker
    } else {
        New-Dir (Join-Path $script:Root '.tools/gocache'); New-Dir (Join-Path $script:Root '.tools/gopath')
        New-Dir (Join-Path $script:Root '.tools/tmp')
        $env:NEXUS_TEST_DATABASE_URL = $goDsn
        $env:GOCACHE = Join-Path $script:Root '.tools/gocache'
        $env:GOPATH = Join-Path $script:Root '.tools/gopath'
        $env:GOTMPDIR = Join-Path $script:Root '.tools/tmp'
        $env:TMP = Join-Path $script:Root '.tools/tmp'
        $env:TEMP = Join-Path $script:Root '.tools/tmp'
        $maxAttempts = 1 + [Math]::Max(0, $GoRetries)
        $attempts = New-Object System.Collections.ArrayList
        $finalCounts = $null
        $finalCode = 1
        $finalLog = Join-Path $script:ReportDir 'phase-go-mvp.log'
        $attemptsUsed = 0
        for ($goAttempt = 1; $goAttempt -le $maxAttempts; $goAttempt++) {
            $attemptsUsed = $goAttempt
            if ($goAttempt -eq 1) { $tryLog = Join-Path $script:ReportDir 'phase-go-mvp.log' }
            else { $tryLog = Join-Path $script:ReportDir ("phase-go-mvp-attempt{0}.log" -f $goAttempt) }
            if ($goAttempt -gt 1) { Write-Step "Go: retry $goAttempt/$maxAttempts (previous attempt had a failure)" }
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            & $script:Go test ./internal/mvp -count=1 -v 2>&1 | Tee-Object -FilePath $tryLog | ForEach-Object { Write-Host $_ }
            $code = $LASTEXITCODE
            $ErrorActionPreference = $previous
            $pass = 0; $fail = 0; $skip = 0
            $failedNames = New-Object System.Collections.ArrayList
            foreach ($line in [System.IO.File]::ReadAllLines($tryLog)) {
                if ($line -match '^--- PASS: (\S+)') { $pass++ }
                elseif ($line -match '^--- FAIL: (\S+)') { $fail++; [void]$failedNames.Add($Matches[1]) }
                elseif ($line -match '^--- SKIP: (\S+)') { $skip++ }
            }
            $counts = [ordered]@{
                attempt = $goAttempt; pass = $pass; fail = $fail; skip = $skip
                failedNames = @($failedNames); log = $tryLog; dsn = '<temporary test db>'
            }
            [void]$attempts.Add($counts)
            $finalCounts = $counts
            $finalCode = $code
            $finalLog = $tryLog
            if ($pass -gt 0 -and $fail -eq 0 -and $skip -eq 0 -and $code -eq 0) { break }
            if ($goAttempt -lt $maxAttempts) {
                Write-Host ("Go suite attempt {0} failed; retrying..." -f $goAttempt) -ForegroundColor Yellow
            }
        }
        $summaryCounts = [ordered]@{
            pass = $finalCounts.pass; fail = $finalCounts.fail; skip = $finalCounts.skip
            failedNames = $finalCounts.failedNames; log = $finalLog
            dsn = '<temporary test db>'; attempts = @($attempts); attemptsUsed = $attemptsUsed
            retried = ($attemptsUsed -gt 1)
        }
        if ($finalCounts.pass -gt 0 -and $finalCounts.fail -eq 0 -and $finalCounts.skip -eq 0 -and $finalCode -eq 0) {
            Record-Phase 'go.mvp' 'Go internal/mvp suite' 'EXECUTED_PASS' $finalCode $finalLog $summaryCounts
        } else {
            Record-Phase 'go.mvp' 'Go internal/mvp suite' 'EXECUTED_FAIL' $finalCode $finalLog $summaryCounts
        }
    }
} else {
    Record-Phase 'go.mvp' 'Go internal/mvp suite' 'SKIPPED' 0 '' @{} '-SkipGo'
}

# ---------------------------------------------------------------------------
# Phase 9: existing MLS two-client E2E harness (real HTTP + WS + PostgreSQL).
# ---------------------------------------------------------------------------
if (-not $SkipMls) {
    Write-Step 'MLS two-client E2E harness (scripts/e2e-mls.ps1)'
    $log = Join-Path $script:ReportDir 'phase-mls-e2e.log'
    $mlsScript = Join-Path $script:Root 'scripts/e2e-mls.ps1'
    $mlsArgs = @('-Dsn', "postgres://$PgUser@127.0.0.1:$Port/${MlsDatabase}?sslmode=disable")
    $cli = Join-Path $script:Root 'target/debug/nexus-crypto-cli.exe'
    if (-not (Test-Path $cli)) { $cli = Join-Path $script:Root 'target/debug/nexus-crypto-cli' }
    if (Test-Path $cli) { $mlsArgs += '-SkipCargoBuild' }
    $code = Invoke-ScriptLog $mlsScript $mlsArgs $log
    $pass = 0; $fail = 0
    foreach ($line in [System.IO.File]::ReadAllLines($log)) {
        if ($line -match '^--- PASS: (TestE2E\S*)') { $pass++ }
        elseif ($line -match '^--- FAIL: (\S*)') { $fail++ }
    }
    $counts = [ordered]@{ pass = $pass; fail = $fail; log = $log }
    if ($code -eq 0 -and $pass -ge 5 -and $fail -eq 0) {
        Record-Phase 'mls.e2e' 'MLS two-client E2E harness' 'EXECUTED_PASS' $code $log $counts
    } else {
        Record-Phase 'mls.e2e' 'MLS two-client E2E harness' 'EXECUTED_FAIL' $code $log $counts
    }
} else {
    Record-Phase 'mls.e2e' 'MLS two-client E2E harness' 'SKIPPED' 0 '' @{} '-SkipMls'
}

# ---------------------------------------------------------------------------
# Phase 10: browser two-client calls E2E (real LiveKit + real browsers + real
# MLS-derived E2EE media + no-leak phase). NOT device proof.
# ---------------------------------------------------------------------------
$browserDir = Join-Path $script:ReportDir 'browser'
$summaryPath = Join-Path $browserDir 'two-client-calls-report.json'
if (-not (Test-Path (Join-Path $script:Root '.tools/call-harness/livekit/livekit-server.exe'))) {
    if (-not $SkipBrowser) {
        Record-Phase 'browser.e2e' 'Browser two-client calls E2E harness' 'SKIPPED' 0 '' @{} 'LiveKit binary not present under .tools/call-harness/livekit'
    }
} elseif (-not $SkipBrowser) {
    Write-Step 'Browser two-client calls E2E harness (scripts/calls/e2e-calls.ps1)'
    New-Dir $browserDir
    $log = Join-Path $script:ReportDir 'phase-browser-e2e.log'
    $browserScript = Join-Path $script:Root 'scripts/calls/e2e-calls.ps1'
    $browserArgs = @('-SkipCargoBuild', '-ReportDir', $browserDir, '-Database', $BrowserDatabase, '-Port', "$Port", '-PgUser', $PgUser)
    if ($KeepBrowserServices) { $browserArgs += '-KeepServices' }
    $code = Invoke-ScriptLog $browserScript $browserArgs $log
    $counts = [ordered]@{ log = $log; report = $summaryPath }
    $ok = $false
    if (Test-Path $summaryPath) {
        $summary = Read-JsonFile $summaryPath
        if ($summary) {
            $c = $summary.counts
            $counts['phasesExecuted'] = $c.phasesExecuted
            $counts['phasesSkipped'] = $c.phasesSkipped
            $counts['phasesFailed'] = $c.phasesFailed
            $counts['stepsExecuted'] = $c.stepsExecuted
            $counts['stepsFailed'] = $c.stepsFailed
            $counts['blockers'] = @($summary.blockers)
            $ok = ($code -eq 0) -and ($c.phasesFailed -eq 0) -and ($c.phasesSkipped -eq 0) -and ($c.stepsExecuted -gt 0)
        }
    }
    if ($ok) {
        Record-Phase 'browser.e2e' 'Browser two-client calls E2E harness (not device proof)' 'EXECUTED_PASS' $code $summaryPath $counts
    } else {
        Record-Phase 'browser.e2e' 'Browser two-client calls E2E harness (not device proof)' 'EXECUTED_FAIL' $code $log $counts
    }

    # Phase 11: read-only DB/REST/log hygiene diagnostic of the browser run.
    if (-not $SkipDiagnose) {
        $diagScript = Join-Path $script:Root 'scripts/calls/diagnose-mobile-call.ps1'
        if (-not (Test-Path $diagScript)) {
            Record-Phase 'diagnose.hygiene' 'DB/REST/WS/log hygiene diagnostic' 'SKIPPED' 0 '' @{} 'scripts/calls/diagnose-mobile-call.ps1 is missing'
        } elseif (-not (Test-Path $summaryPath)) {
            Record-Phase 'diagnose.hygiene' 'DB/REST/WS/log hygiene diagnostic' 'SKIPPED' 0 '' @{} 'browser E2E produced no report to diagnose'
        } else {
            Write-Step 'Read-only DB/REST/log hygiene diagnostic'
            $diagLog = Join-Path $script:ReportDir 'phase-diagnose.log'
            $diagReport = Join-Path $script:ReportDir 'mobile-call-diagnose.json'
            $diagDsn = "postgres://$PgUser@127.0.0.1:$Port/${BrowserDatabase}?sslmode=disable"
            $logPaths = @(
                (Join-Path $browserDir 'api.out.log'),
                (Join-Path $browserDir 'livekit.err.log'),
                (Join-Path $browserDir 'driver.console.log')
            ) | Where-Object { Test-Path $_ }
            $diagArgs = @('-Dsn', $diagDsn, '-SkipRoom', '-ReportDir', $script:ReportDir)
            if ($logPaths.Count -gt 0) { $diagArgs += '-LogPath'; $diagArgs += ($logPaths -join ',') }
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            & powershell -NoProfile -ExecutionPolicy Bypass -File $diagScript @diagArgs 2>&1 | Tee-Object -FilePath $diagLog | ForEach-Object { Write-Host $_ }
            $code = $LASTEXITCODE
            $ErrorActionPreference = $previous
            $dchecks = @()
            $drep = Read-JsonFile $diagReport
            if ($drep) { $dchecks = @($drep.checks) }
            $dpass = @($dchecks | Where-Object { $_.status -eq 'PASS' }).Count
            $dfail = @($dchecks | Where-Object { $_.status -eq 'FAIL' }).Count
            $dskip = @($dchecks | Where-Object { $_.status -eq 'SKIPPED' }).Count
            $dcounts = [ordered]@{ pass = $dpass; fail = $dfail; skipped = $dskip; report = $diagReport; log = $diagLog }
            if ($code -eq 0 -and $dfail -eq 0 -and $dpass -gt 0) {
                Record-Phase 'diagnose.hygiene' 'DB/REST/WS/log hygiene diagnostic' 'EXECUTED_PASS' $code $diagReport $dcounts
            } else {
                Record-Phase 'diagnose.hygiene' 'DB/REST/WS/log hygiene diagnostic' 'EXECUTED_FAIL' $code $diagLog $dcounts
            }
        }
    } else {
        Record-Phase 'diagnose.hygiene' 'DB/REST/WS/log hygiene diagnostic' 'SKIPPED' 0 '' @{} '-SkipDiagnose'
    }
} else {
    Record-Phase 'browser.e2e' 'Browser two-client calls E2E harness (not device proof)' 'SKIPPED' 0 '' @{} $(if ($SkipBrowser) { '-SkipBrowser' } else { 'LiveKit binary missing' })
    Record-Phase 'diagnose.hygiene' 'DB/REST/WS/log hygiene diagnostic' 'SKIPPED' 0 '' @{} 'browser phase was skipped'
}

# ---------------------------------------------------------------------------
# Phase 12: CI evidence for the final SHA (read-only; the lead dispatches the
# iOS/Android workflows). A queued/skipped run or a skipped simulator-test step
# is never a pass.
# ---------------------------------------------------------------------------
if (-not $SkipCi) {
    Write-Step 'CI evidence for the final SHA (GitHub Actions, read-only)'
    $ciScript = Join-Path $script:Root 'scripts/calls/check-stage13-ci.ps1'
    if (-not (Test-Path $ciScript)) {
        Record-Phase 'ci.evidence' 'CI evidence (iOS simulator XCTest + Android APK) for final SHA' 'SKIPPED' 0 '' @{} 'scripts/calls/check-stage13-ci.ps1 is missing'
    } else {
        $ciLog = Join-Path $script:ReportDir 'phase-ci.log'
        $ciReport = Join-Path $script:ReportDir 'stage13-ci.json'
        $ciTarget = if ($CiSha) { $CiSha } else { $provenance.head }
        # NOTE: a [string[]] parameter must be passed as an array; passing the
        # raw "ios-unsigned-ipa,android-apk" string would query a workflow with
        # that literal comma name and report a false SKIPPED.
        $ciRequiredList = $CiRequired -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
        $ciArgs = @('-Sha', $ciTarget, '-ReportDir', $script:ReportDir, '-WaitMinutes', "$CiWaitMinutes",
            '-RequiredWorkflows') + $ciRequiredList + @('-SummaryPath', $script:SummaryJsonPath)
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & powershell -NoProfile -ExecutionPolicy Bypass -File $ciScript @ciArgs 2>&1 | Tee-Object -FilePath $ciLog | ForEach-Object { Write-Host $_ }
        $ciCode = $LASTEXITCODE
        $ErrorActionPreference = $previous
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
            $blocker = if ($crep) { $crep.status + ': ' + (@($crep.runs | Where-Object { $_.blocker } | ForEach-Object { "$($_.workflow): $($_.blocker)" }) -join '; ') } else { 'no CI report produced (exit ' + $ciCode + ')' }
            Record-Phase 'ci.evidence' 'CI evidence (iOS simulator XCTest + Android APK) for final SHA' 'SKIPPED' $ciCode $ciReport @{} $blocker
        }
    }
} else {
    Record-Phase 'ci.evidence' 'CI evidence for final SHA' 'SKIPPED' 0 '' @{} '-SkipCi'
}

# ---------------------------------------------------------------------------
# Device reality / toolchain: explicitly BLOCKED, never counted as pass.
# ---------------------------------------------------------------------------
[void]$script:Phases.Add([ordered]@{
    id       = 'device.execution'
    title    = 'Physical iOS/Android call, CallKit audio, cross-device E2EE'
    status   = 'BLOCKED'
    exitCode = $null
    evidence = 'docs/calls/TESTING.md §9 two-device matrix'
    blocker  = 'no physical devices, no Xcode/Android SDK, no Apple/Google credentials on this host; browser E2E is not device proof'
    details  = @{}
})
[void]$script:Phases.Add([ordered]@{
    id       = 'tests.swift_local'
    title    = 'Swift unit tests (ios/Tests) executed locally on this host'
    status   = 'BLOCKED'
    exitCode = $null
    evidence = 'ios/Tests/{MLSRosterBridgeTests,MLSGroupSetupTests,CallLifecycleTests,CallTests}.swift'
    blocker  = 'no Swift compiler/xcodebuild on this Windows host; XCTest is executed by ios-unsigned-ipa CI (row ci.evidence) and is never claimed locally'
    details  = @{}
})

# ---------------------------------------------------------------------------
# Summary.
# ---------------------------------------------------------------------------
$pass = @($script:Phases | Where-Object { $_.status -eq 'EXECUTED_PASS' }).Count
$fail = @($script:Phases | Where-Object { $_.status -eq 'EXECUTED_FAIL' }).Count
$skipped = @($script:Phases | Where-Object { $_.status -eq 'SKIPPED' }).Count
$blocked = @($script:Phases | Where-Object { $_.status -eq 'BLOCKED' }).Count

$verdict = 'EXECUTED_PASS'
if ($fail -gt 0) { $verdict = 'EXECUTED_FAIL' }
elseif (($skipped -gt 0) -or ($blocked -gt 0)) { $verdict = 'EXECUTED_PASS_WITH_SKIPS' }
if ($RequireAll -and ($skipped -gt 0)) { $verdict = 'EXECUTED_FAIL' }

$summaryPath = $script:SummaryJsonPath
$summary = [ordered]@{
    kind          = 'stage13-regression-qa'
    verdict       = $verdict
    provenance    = $provenance
    counts        = [ordered]@{ executedPass = $pass; executedFail = $fail; skipped = $skipped; blocked = $blocked; phases = $script:Phases.Count }
    note          = 'EXECUTED_PASS_WITH_SKIPS is NOT a full pass: skipped/blocked rows list the exact blocker and are never counted as passes. Physical device rows are BLOCKED. Swift XCTest is CI-GATED (ci.evidence row).'
    phases        = @($script:Phases)
    rust          = $script:RustResults
    ci            = $script:CiResult
    failures      = @($script:Failures)
    reportDir     = $script:ReportDir
    summaryPath   = $summaryPath
}
$summary | ConvertTo-Json -Depth 14 | Set-Content -Path $summaryPath -Encoding UTF8

Write-Host ''
Write-Host '=== Stage-13 QA summary ==='
foreach ($p in $script:Phases) {
    $line = "  {0,-14} {1}" -f $p.status, $p.id
    if ($p.status -eq 'SKIPPED' -or $p.status -eq 'BLOCKED') { $line += "  -- $($p.blocker)" }
    $color = if ($p.status -eq 'EXECUTED_PASS') { 'Green' } elseif ($p.status -eq 'EXECUTED_FAIL') { 'Red' } else { 'Yellow' }
    Write-Host $line -ForegroundColor $color
}
Write-Host ''
Write-Host ("executed pass: {0}; executed fail: {1}; skipped: {2}; blocked: {3}" -f $pass, $fail, $skipped, $blocked)
if ($fail -gt 0) {
    Write-Host 'STAGE-13 QA RESULT: EXECUTED_FAIL' -ForegroundColor Red
    foreach ($f in $script:Failures) { Write-Host "  - $f" -ForegroundColor Red }
} elseif ($verdict -eq 'EXECUTED_PASS_WITH_SKIPS') {
    Write-Host 'STAGE-13 QA RESULT: EXECUTED_PASS_WITH_SKIPS (not a full pass; see blockers)' -ForegroundColor Yellow
} else {
    Write-Host 'STAGE-13 QA RESULT: EXECUTED_PASS (all requested phases executed)' -ForegroundColor Green
}
Write-Host "Summary: $summaryPath"
Write-Host "Report dir: $script:ReportDir"
exit $(if ($fail -gt 0) { 1 } else { 0 })
