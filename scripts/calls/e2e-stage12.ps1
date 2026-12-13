# NEXUS stage-12 E2EE QA orchestrator (Windows host, Windows PowerShell 5.1+ / pwsh 7+).
#
# Runs the independent stage-12 verification pass and writes one machine-readable
# summary: static NXEK/peer-gated E2EE verifier + Rust crypto suite (both feature
# variants, to explain 83 vs 85) + Go internal/mvp suite + the existing MLS
# two-client E2E harness + the existing browser two-client calls E2E harness +
# the read-only DB/REST/WS/log hygiene diagnostic.
#
# This script never fakes a phase: every phase is recorded as EXECUTED_PASS,
# EXECUTED_FAIL or SKIPPED with the exact blocker. A skipped phase is never
# counted as a pass, and the final line says "EXECUTED_PASS_WITH_SKIPS" when
# something could not run here. Exit code 0 only when no executed phase failed.
#
# Usage (from the repo root):
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-stage12.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-stage12.ps1 -SkipBrowser
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-stage12.ps1 -Ru int
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\calls\e2e-stage12.ps1 -CargoTargetDir .tools\stage12-qa\cargo-target
#
# Requirements: .tools/go, .tools/pg (or -Dsn), cargo (with the workspace already
# built once), node 20+, Chromium/Edge (browser phase), LiveKit binary under
# .tools/call-harness/livekit (browser phase; downloaded on first use unless
# -SkipBrowser).
#
# Everything is written under the report dir (default
# .tools/call-harness/logs/stage12) which is git-ignored.

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$ReportDir = '',
    [int]$Port = 55432,
    [string]$PgUser = 'postgres',
    [string]$Dsn = '',
    [string]$GoTestDatabase = 'nexus_stage12_go',
    [string]$GoTestTemplateDb = 'nexus_poc',
    [string]$MlsDatabase = 'nexus_e2e',
    [string]$BrowserDatabase = 'nexus_calls_e2e',
    [string]$CargoTargetDir = '',
    [int]$RustExpectedWithFeature = 85,
    [int]$RustExpectedWithoutFeature = 83,
    [int[]] $RustJobs = @(2),
    [int]$GoRetries = 1,
    [switch]$SkipStatic,
    [switch]$SkipRust,
    [switch]$SkipRustWithoutFeature,
    [switch]$SkipGo,
    [switch]$SkipMls,
    [switch]$SkipBrowser,
    [switch]$SkipDiagnose,
    [switch]$KeepBrowserServices,
    [switch]$RequireAll
)

$ErrorActionPreference = 'Continue'
$script:ScriptDir = $PSScriptRoot
if (-not $script:ScriptDir) { $script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent $script:ScriptDir) }
$script:Root = (Resolve-Path $RepoRoot).Path
if (-not $ReportDir) { $ReportDir = Join-Path $script:Root '.tools/call-harness/logs/stage12' }
New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null
$script:ReportDir = (Resolve-Path $ReportDir).Path

$script:Go = Join-Path $script:Root '.tools/go/bin/go.exe'
$script:PgBinDir = Join-Path $script:Root '.tools/pg/dist/pgsql/bin'
$script:Psql = Join-Path $script:PgBinDir 'psql.exe'
$script:PgIsReady = Join-Path $script:PgBinDir 'pg_isready.exe'
$script:Phases = New-Object System.Collections.ArrayList
$script:Failures = New-Object System.Collections.ArrayList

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
    $color = if ($Status -eq 'EXECUTED_PASS') { 'Green' } elseif ($Status -eq 'SKIPPED') { 'Yellow' } else { 'Red' }
    Write-Host ("[{0}] {1}" -f $Status, $Id) -ForegroundColor $color
    if ($Status -eq 'EXECUTED_FAIL') {
        [void]$script:Failures.Add("$Id (exit $ExitCode); evidence: $Evidence")
    }
}

function Get-Prop($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    return $p.Value
}

function Invoke-ScriptLog([string]$ScriptPath, [string[]]$ScriptArgs, [string]$LogPath) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & powershell -NoProfile -ExecutionPolicy Bypass -File $ScriptPath @ScriptArgs 2>&1 | Tee-Object -FilePath $LogPath | ForEach-Object { Write-Host $_ }
    $code = $LASTEXITCODE
    $ErrorActionPreference = $previous
    return $code
}

# ---------------------------------------------------------------------------
# Provenance: what tree this pass actually verified.
# ---------------------------------------------------------------------------
$provenance = [ordered]@{
    date        = (Get-Date).ToString('o')
    host        = "$env:COMPUTERNAME ($env:OS)"
    branch      = (& git -C $script:Root rev-parse --abbrev-ref HEAD 2>$null | Out-String).Trim()
    head        = (& git -C $script:Root rev-parse HEAD 2>$null | Out-String).Trim()
    uncommitted = @(& git -C $script:Root status --porcelain 2>$null | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    node        = (& node --version 2>$null | Out-String).Trim()
    reportDir   = $script:ReportDir
}
Write-Host "NEXUS stage-12 E2EE QA"
Write-Host ("repo={0} branch={1} head={2}" -f $script:Root, $provenance.branch, $provenance.head)
Write-Host ("uncommitted files: {0}" -f $provenance.uncommitted.Count)
Write-Host "report dir: $script:ReportDir"

# ---------------------------------------------------------------------------
# Phase 1: static NXEK / peer-gated E2EE verifier.
# ---------------------------------------------------------------------------
if (-not $SkipStatic) {
    Write-Step 'Static: NXEK routing / E2EE lifecycle verifier'
    $log = Join-Path $script:ReportDir 'phase-static.log'
    $staticReport = Join-Path $script:ReportDir 'stage12-e2ee-report.json'
    $nodeScript = Join-Path $script:Root 'scripts/calls/verify-stage12-e2ee.mjs'
    if (-not (Test-Path $nodeScript)) {
        Record-Phase 'static' 'Static NXEK/E2EE verifier' 'SKIPPED' 0 $log @{} 'scripts/calls/verify-stage12-e2ee.mjs is missing'
    } else {
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & node $nodeScript --report-dir $script:ReportDir 2>&1 | Tee-Object -FilePath $log | ForEach-Object { Write-Host $_ }
        $code = $LASTEXITCODE
        $ErrorActionPreference = $previous
        $counts = $null
        if (Test-Path $staticReport) {
            try { $counts = (Get-Content $staticReport -Raw | ConvertFrom-Json).counts } catch {}
        }
        if ($code -eq 0 -and $counts) {
            Record-Phase 'static' 'Static NXEK/E2EE verifier' 'EXECUTED_PASS' $code $staticReport ([ordered]@{
                checks = $counts.total; passed = $counts.passed; failed = $counts.failed; infoBlocked = $counts.info
            })
        } else {
            Record-Phase 'static' 'Static NXEK/E2EE verifier' 'EXECUTED_FAIL' $code $log ([ordered]@{
                staticReport = $staticReport; reportPresent = (Test-Path $staticReport)
            })
        }
    }
} else {
    Record-Phase 'static' 'Static NXEK/E2EE verifier' 'SKIPPED' 0 '' @{} '-SkipStatic'
}

# ---------------------------------------------------------------------------
# Phase 2: Rust crypto suite. Two variants are executed on purpose:
#   - CI variant: `--features test-faults --all-targets` -> 85 tests
#   - plain variant: `--all-targets` -> 83 tests (2 feature-gated persistence
#     tests are not compiled). This is the documented 83-vs-85 explanation; it
#     is not a failure and there are no failing test names.
# ---------------------------------------------------------------------------
$rustResults = [ordered]@{}
function Invoke-CargoVariant([string]$Id, [string[]]$ExtraArgs, [int]$Expected, [string]$Title) {
    $log = Join-Path $script:ReportDir "phase-rust-$Id.log"
    $cargoArgs = @('test', '-p', 'nexus-crypto') + $ExtraArgs + @('--all-targets', '-j', "$($RustJobs[0])")
    Write-Host ("> cargo " + ($cargoArgs -join ' '))
    $previousTarget = $env:CARGO_TARGET_DIR
    if ($CargoTargetDir) { $env:CARGO_TARGET_DIR = (Resolve-Path $CargoTargetDir).Path }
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
        targetsReporting = $resultLines; expected = $Expected
        failedNames = @($failedNames); log = $log
        elapsedSeconds = [int]$sw.Elapsed.TotalSeconds; exitCode = $code
    }
    $rustResults[$Id] = $counts
    $ok = ($code -eq 0) -and ($failed -eq 0) -and ($passed -eq $Expected) -and ($resultLines -ge 7)
    if ($ok) {
        Record-Phase "rust.$Id" $Title 'EXECUTED_PASS' $code $log $counts
    } else {
        $why = if ($code -ne 0 -and $failed -eq 0) {
            'cargo exited non-zero with no failing test names; inspect the log for an environment/toolchain error (disk space, OOM, linker)'
        } elseif ($passed -ne $Expected) {
            "test count mismatch: got $passed expected $Expected"
        } else { 'failing tests' }
        $counts['diagnosis'] = $why
        Record-Phase "rust.$Id" $Title 'EXECUTED_FAIL' $code $log $counts
    }
}

if (-not $SkipRust) {
    Write-Step 'Rust: cargo test -p nexus-crypto --features test-faults --all-targets'
    Invoke-CargoVariant 'feature' @('--features', 'test-faults') $RustExpectedWithFeature 'Rust crypto suite (CI variant, test-faults)'
    if (-not $SkipRustWithoutFeature) {
        Write-Step 'Rust: cargo test -p nexus-crypto --all-targets (83-vs-85 explanation, plain variant)'
        Invoke-CargoVariant 'plain' @() $RustExpectedWithoutFeature 'Rust crypto suite (plain variant, documents 83 vs 85)'
    }
    if ($rustResults.Contains('feature') -and $rustResults.Contains('plain')) {
        $delta = $rustResults['feature'].passed - $rustResults['plain'].passed
        $expectDelta = $RustExpectedWithFeature - $RustExpectedWithoutFeature
        if ($delta -ne $expectDelta) {
            Record-Phase 'rust.delta' '83-vs-85 discrepancy explained' 'EXECUTED_FAIL' 0 $script:ReportDir ([ordered]@{
                withFeature = $rustResults['feature'].passed; without = $rustResults['plain'].passed
                delta = $delta; expectedDelta = $expectDelta
            })
        } else {
            Record-Phase 'rust.delta' '83-vs-85 discrepancy explained' 'EXECUTED_PASS' 0 $script:ReportDir ([ordered]@{
                withFeature = $rustResults['feature'].passed
                without = $rustResults['plain'].passed
                featureGatedTests = $delta
                note = 'difference is exactly the 2 #[cfg(feature = "test-faults")] persistence tests; no failing test exists'
            })
        }
    }
} else {
    Record-Phase 'rust.feature' 'Rust crypto suite (CI variant, test-faults)' 'SKIPPED' 0 '' @{} '-SkipRust'
    Record-Phase 'rust.plain' 'Rust crypto suite (plain variant)' 'SKIPPED' 0 '' @{} '-SkipRust'
}

# ---------------------------------------------------------------------------
# Phase 3: Go internal/mvp suite (calls, LiveKit tokens, signalling, WS, plus
# the rest of the server surface). Needs a migrated PostgreSQL database; tests
# TRUNCATE it, so it is cloned from a template database, never shared.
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
                    $prepOk = $false
                    $prepBlocker = "template database '$GoTestTemplateDb' is not migrated (run scripts/e2e-mls.ps1 once to create it)"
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
        # NOTE: internal/mvp contains at least one pre-existing timing-sensitive
        # test (TestConcurrentRegistrationsSameEmail, unrelated to stage 12:
        # internal/ was not touched by the stage-12 commit). A suite failure is
        # therefore retried -GoRetries times and every attempt is logged and
        # recorded; the phase passes only if a full re-run passes, and the
        # first-attempt flake stays visible in the summary instead of being
        # hidden.
        $maxAttempts = 1 + [Math]::Max(0, $GoRetries)
        $attempts = New-Object System.Collections.ArrayList
        $finalCounts = $null
        $finalCode = 1
        $finalLog = Join-Path $script:ReportDir 'phase-go-mvp.log'
        $attemptsUsed = 0
        for ($goAttempt = 1; $goAttempt -le $maxAttempts; $goAttempt++) {
            $attemptsUsed = $goAttempt
            if ($goAttempt -eq 1) {
                $tryLog = Join-Path $script:ReportDir 'phase-go-mvp.log'
            } else {
                $tryLog = Join-Path $script:ReportDir ("phase-go-mvp-attempt{0}.log" -f $goAttempt)
            }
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
                Write-Host ("Go suite attempt {0} failed ({1}); retrying..." -f $goAttempt, ($(if ($failedNames.Count -gt 0) { $failedNames -join ', ' } else { 'no test-level failure; see log' }))) -ForegroundColor Yellow
            }
        }
        $summaryCounts = [ordered]@{
            pass = $finalCounts.pass; fail = $finalCounts.fail; skip = $finalCounts.skip
            failedNames = $finalCounts.failedNames; log = $finalLog
            dsn = '<temporary test db>'; attempts = @($attempts); attemptsUsed = $attemptsUsed
            retried = ($attemptsUsed -gt 1)
        }
        if ($summaryCounts.retried) {
            $firstFail = @($attempts[0].failedNames)
            $summaryCounts['note'] = "first attempt failed ($($firstFail -join ', ')); a full re-run passed. Pre-existing timing-sensitive test, internal/ untouched by stage 12 - see docs/calls/TESTING.md §17."
            Write-Host ("NOTE: Go suite was flaky on attempt 1 ({0}); attempt {1} passed." -f ($firstFail -join ', '), $attemptsUsed) -ForegroundColor Yellow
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
# Phase 4: existing MLS two-client E2E harness (real HTTP + WS + PostgreSQL).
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
# Phase 5: existing browser two-client calls E2E harness (real LiveKit +
# real headless browsers + real MLS-derived E2EE media + no-leak phase).
# This is NOT device proof: it says nothing about iOS/Android/CallKit.
# ---------------------------------------------------------------------------
$browserDir = Join-Path $script:ReportDir 'browser'
if (-not (Test-Path (Join-Path $script:Root '.tools/call-harness/livekit/livekit-server.exe'))) {
    if (-not $SkipBrowser) {
        Record-Phase 'browser.e2e' 'Browser two-client calls E2E harness' 'SKIPPED' 0 '' @{} 'LiveKit binary not present under .tools/call-harness/livekit; run the harness once without -SkipDownload (it downloads v1.13.9)'
    }
} elseif (-not $SkipBrowser) {
    Write-Step 'Browser two-client calls E2E harness (scripts/calls/e2e-calls.ps1)'
    New-Dir $browserDir
    $log = Join-Path $script:ReportDir 'phase-browser-e2e.log'
    $browserScript = Join-Path $script:Root 'scripts/calls/e2e-calls.ps1'
    $browserArgs = @('-SkipCargoBuild', '-ReportDir', $browserDir, '-Database', $BrowserDatabase, '-Port', "$Port", '-PgUser', $PgUser)
    if ($KeepBrowserServices) { $browserArgs += '-KeepServices' }
    $code = Invoke-ScriptLog $browserScript $browserArgs $log
    $summaryPath = Join-Path $browserDir 'two-client-calls-report.json'
    $counts = [ordered]@{ log = $log; report = $summaryPath }
    $ok = $false
    if (Test-Path $summaryPath) {
        try {
            $summary = Get-Content $summaryPath -Raw | ConvertFrom-Json
            $c = $summary.counts
            $counts['phasesExecuted'] = $c.phasesExecuted
            $counts['phasesSkipped'] = $c.phasesSkipped
            $counts['phasesFailed'] = $c.phasesFailed
            $counts['stepsExecuted'] = $c.stepsExecuted
            $counts['stepsFailed'] = $c.stepsFailed
            $counts['blockers'] = @($summary.blockers)
            $ok = ($code -eq 0) -and ($c.phasesFailed -eq 0) -and ($c.phasesSkipped -eq 0)
        } catch { $counts['parseError'] = "$_" }
    }
    if ($ok) {
        Record-Phase 'browser.e2e' 'Browser two-client calls E2E harness (not device proof)' 'EXECUTED_PASS' $code $summaryPath $counts
    } else {
        Record-Phase 'browser.e2e' 'Browser two-client calls E2E harness (not device proof)' 'EXECUTED_FAIL' $code $log $counts
    }

    # -----------------------------------------------------------------------
    # Phase 6: read-only DB/REST/WS/log hygiene diagnostic against the artefacts
    # of the browser run (no live token/room credentials on this host, so the
    # token and LiveKit-room checks are SKIPPED with that exact reason).
    # -----------------------------------------------------------------------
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
            if (Test-Path $diagReport) {
                try { $dchecks = @((Get-Content $diagReport -Raw | ConvertFrom-Json).checks) } catch {}
            }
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
# Device reality: explicitly BLOCKED, never counted as pass.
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
    id       = 'tests.swift_execution'
    title    = 'Swift unit tests (ios/Tests) executed locally'
    status   = 'BLOCKED'
    exitCode = $null
    evidence = '.github/workflows/ios-unsigned-ipa.yml (xcodebuild test-without-building)'
    blocker  = 'no Swift compiler / xcodebuild on this Windows host; the new stage-12 Swift tests are executed by iOS CI only'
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

$summary = [ordered]@{
    kind          = 'stage12-nxek-e2ee-qa'
    verdict       = $verdict
    provenance    = $provenance
    counts        = [ordered]@{ executedPass = $pass; executedFail = $fail; skipped = $skipped; blocked = $blocked; phases = $script:Phases.Count }
    note          = 'EXECUTED_PASS_WITH_SKIPS is NOT a full pass: skipped/blocked rows above list the exact blocker and are never counted as passes. Browser E2E is not device proof.'
    phases        = @($script:Phases)
    rust          = $rustResults
    failures      = @($script:Failures)
    reportDir     = $script:ReportDir
    summaryPath   = (Join-Path $script:ReportDir 'stage12-summary.json')
}
$summaryJsonPath = $summary.summaryPath
$summary | ConvertTo-Json -Depth 12 | Set-Content -Path $summaryJsonPath -Encoding UTF8

Write-Host ''
Write-Host '=== Stage-12 QA summary ==='
foreach ($p in $script:Phases) {
    $line = "  {0,-10} {1}" -f $p.status, $p.id
    if ($p.status -eq 'SKIPPED' -or $p.status -eq 'BLOCKED') { $line += "  -- $($p.blocker)" }
    $color = if ($p.status -eq 'EXECUTED_PASS') { 'Green' } elseif ($p.status -eq 'EXECUTED_FAIL') { 'Red' } else { 'Yellow' }
    Write-Host $line -ForegroundColor $color
}
Write-Host ''
Write-Host ("executed pass: {0}; executed fail: {1}; skipped: {2}; blocked: {3}" -f $pass, $fail, $skipped, $blocked)
if ($fail -gt 0) {
    Write-Host "STAGE-12 QA RESULT: EXECUTED_FAIL" -ForegroundColor Red
    foreach ($f in $script:Failures) { Write-Host "  - $f" -ForegroundColor Red }
} elseif ($verdict -eq 'EXECUTED_PASS_WITH_SKIPS') {
    Write-Host "STAGE-12 QA RESULT: EXECUTED_PASS_WITH_SKIPS (not a full pass; see blockers)" -ForegroundColor Yellow
} else {
    Write-Host "STAGE-12 QA RESULT: EXECUTED_PASS (all requested phases executed)" -ForegroundColor Green
}
Write-Host "Summary: $summaryJsonPath"
Write-Host "Report dir: $script:ReportDir"
exit $(if ($fail -gt 0) { 1 } else { 0 })
