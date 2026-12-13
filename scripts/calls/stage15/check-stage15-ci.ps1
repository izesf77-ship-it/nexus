# NEXUS stage-15 QA: GitHub Actions evidence for the final SHA.
#
# The stage-15 fixes must be verified by CI that actually executes the Swift
# XCTest bundle (ios/Tests: roster parsing, MLS group setup, call lifecycle) and
# builds the Android app. A run that is queued, skipped by a dispatch input, or
# has its simulator-test step skipped is NOT a pass: the script inspects the run
# steps and records SKIPPED/FAIL with the exact reason.
#
# release-alpha pushes do NOT auto-trigger these workflows (they are
# `workflow_dispatch` for that branch); the lead dispatches them. This script is
# therefore a read-only evidence phase: it never pushes and never dispatches.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts/calls/stage15/check-stage15-ci.ps1
#   ... -Sha <sha> -WaitMinutes 120 -ReportDir .tools/call-harness/logs/stage15
#
# Exit code: 0 when every required workflow is completed+successful and its test
# step actually ran; 1 when any required workflow failed or was skipped;
# 3 when a required run is still pending (not a failure, but not a pass either).

[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$Sha = '',
    [string]$ReportDir = '',
    [string[]]$RequiredWorkflows = @('ios-unsigned-ipa', 'android-apk'),
    [string[]]$OptionalWorkflows = @('ci'),
    [int]$WaitMinutes = 0,
    [int]$PollSeconds = 60,
    [string]$SummaryPath = '',
    [switch]$RequireAll
)

$ErrorActionPreference = 'Continue'
$script:Root = if ($RepoRoot) { (Resolve-Path $RepoRoot).Path } else {
    $here = $PSScriptRoot
    (Resolve-Path (Join-Path $here '..\..')).Path
}
if (-not $ReportDir) { $ReportDir = Join-Path $script:Root '.tools/call-harness/logs/stage15' }
New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null
$script:ReportDir = (Resolve-Path $ReportDir).Path
$script:Log = Join-Path $script:ReportDir 'phase-ci.log'
$script:JsonPath = Join-Path $script:ReportDir 'stage15-ci.json'

function Write-Log([string]$Text) {
    $line = "[{0}] {1}" -f (Get-Date).ToString('HH:mm:ss'), $Text
    Write-Host $line
    Add-Content -Path $script:Log -Value $line -Encoding UTF8
}

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Write-Log 'gh CLI not available: CI evidence cannot be collected (SKIPPED, not a pass)'
    $r = [ordered]@{ kind = 'stage15-ci'; status = 'SKIPPED'; blocker = 'gh CLI not installed'; sha = $Sha; runs = @() }
    $r | ConvertTo-Json -Depth 8 | Set-Content -Path $script:JsonPath -Encoding UTF8
    exit 3
}

if (-not $Sha) {
    $Sha = (& git -C $script:Root rev-parse HEAD 2>$null | Out-String).Trim()
}
if (-not $Sha) {
    Write-Log 'cannot resolve SHA'
    exit 2
}
# `gh run list --commit` matches only the full 40-hex SHA: resolve short SHAs
# through the local repo before querying.
if ($Sha -notmatch '^[0-9a-fA-F]{40}$') {
    $resolved = (& git -C $script:Root rev-parse --verify "$Sha^{commit}" 2>$null | Out-String).Trim()
    if ($resolved -match '^[0-9a-fA-F]{40}$') {
        Write-Log "resolved short SHA $Sha -> $resolved"
        $Sha = $resolved
    }
}
Write-Log "checking CI for SHA $Sha"

# Is that SHA pushed to origin at all? CI runs are attached to pushed commits.
$remoteBranches = (& git -C $script:Root branch -r --contains $Sha 2>$null | Out-String)
$pushed = $remoteBranches -match 'origin/'
if (-not $pushed) {
    Write-Log "SHA $Sha is not present on any origin/* branch: CI cannot have run for it yet"
    $r = [ordered]@{
        kind = 'stage15-ci'; status = 'SKIPPED'; sha = $Sha
        blocker = 'SHA is not pushed to origin (lead pushes/commits after QA); no workflow run can exist for it'
        runs = @()
    }
    $r | ConvertTo-Json -Depth 8 | Set-Content -Path $script:JsonPath -Encoding UTF8
    exit 3
}

function Get-Runs([string]$Commit) {
    $raw = & gh run list --commit $Commit --limit 50 --json databaseId,workflowName,status,conclusion,headSha,url,event,createdAt 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "gh run list failed: $raw" }
    try { return @($raw | ConvertFrom-Json) } catch { return @() }
}

function Get-JobSteps([long]$RunId) {
    $raw = & gh run view $RunId --json jobs 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { return $null }
    try { return ($raw | ConvertFrom-Json).jobs } catch { return $null }
}

function Find-Step($Jobs, [string]$Pattern) {
    foreach ($job in @($Jobs)) {
        foreach ($step in @($job.steps)) {
            if ($step.name -match $Pattern) { return $step }
        }
    }
    return $null
}

$deadline = (Get-Date).AddMinutes([Math]::Max(0, $WaitMinutes))
$results = New-Object System.Collections.ArrayList

# Required iOS/Android: simulator XCTest and APK verification must really run.
$workflowChecks = @{
    'ios-unsigned-ipa' = @{
        requiredStep = 'Simulator smoke test \(app launch and unit tests\)'
        stepWhy = 'simulator XCTest bundle (roster parsing/MLS group/call lifecycle) must execute: xcodebuild test-without-building'
        extraStep = 'Build unsigned IPA'
    }
    'android-apk' = @{
        requiredStep = 'Verify APK'
        stepWhy = 'the Skip/Gradle Android app with the shared call core must build and be verified'
        extraStep = 'Assemble APK'
    }
    'ci' = @{
        requiredStep = 'tests \(with fault injection\)'
        stepWhy = 'Rust crypto suite with fault injection must run'
        extraStep = 'test \(includes E2E with Rust CLI\)'
    }
}

$allWorkflows = @($RequiredWorkflows) + @($OptionalWorkflows)
do {
    $runs = @()
    try { $runs = Get-Runs $Sha } catch {
        Write-Log "gh run list error: $_"
    }
    $results.Clear()
    $pending = $false
    foreach ($wf in $allWorkflows) {
        $required = $RequiredWorkflows -contains $wf
        $run = $runs | Where-Object { $_.workflowName -eq $wf } | Sort-Object { [datetime]$_.createdAt } -Descending | Select-Object -First 1
        if (-not $run) {
            $status = if ($required) { 'SKIPPED' } else { 'SKIPPED' }
            [void]$results.Add([ordered]@{
                workflow = $wf; required = $required; status = $status; runId = $null
                blocker = if ($required) { "no '$wf' run exists for this SHA (release-alpha needs workflow_dispatch; the lead dispatches it)" }
                          else { "no '$wf' run for this SHA (this workflow does not trigger on release-alpha pushes)" }
                url = $null
            })
            continue
        }
        $runStatus = $run.status
        $conclusion = $run.conclusion
        if ($runStatus -ne 'completed') {
            if ((Get-Date) -lt $deadline) {
                $pending = $true
                [void]$results.Add([ordered]@{
                    workflow = $wf; required = $required; status = 'PENDING'; runId = $run.databaseId
                    blocker = "run is $runStatus"; url = $run.url
                })
            } else {
                [void]$results.Add([ordered]@{
                    workflow = $wf; required = $required; status = 'SKIPPED'; runId = $run.databaseId
                    blocker = "run still $runStatus after waiting ${WaitMinutes}m; not counted as a pass"; url = $run.url
                })
            }
            continue
        }
        $steps = Get-JobSteps $run.databaseId
        $check = $workflowChecks[$wf]
        $stepStatus = $null
        $stepDetail = ''
        $testExecution = 'n/a'
        if ($check -and $steps) {
            $step = Find-Step $steps $check.requiredStep
            if ($null -eq $step) {
                $stepStatus = 'missing'
                $stepDetail = "required step '$($check.requiredStep)' not found in run jobs"
            } else {
                $stepStatus = $step.conclusion
                $stepDetail = "step '$($step.name)' conclusion=$($step.conclusion)"
            }
        } elseif ($check) {
            $stepStatus = 'unknown'
            $stepDetail = 'could not read run jobs/steps via gh'
        }
        # A green step is not proof that the tests inside it ran: the iOS
        # workflow intentionally exits 0 with SMOKE_SKIPPED=1 when no simulator
        # on the runner can boot ("This IPA is built and verified, but no test
        # ran against it"). Download the completed run log and classify
        # execution honestly; a skipped test bundle is NEVER a pass.
        if ($wf -eq 'ios-unsigned-ipa' -and $runStatus -eq 'completed') {
            $runLog = Join-Path $script:ReportDir ("ci-run-{0}.log" -f $run.databaseId)
            if (-not (Test-Path $runLog)) {
                Write-Log "downloading run log for $($run.databaseId) to classify test execution"
                & gh run view $run.databaseId --log *> $runLog
            }
            if (Test-Path $runLog) {
                $smokeSkipped = Select-String -Path $runLog -Pattern 'SMOKE_SKIPPED: 1|no test ran against it' -Quiet
                $testsRan = Select-String -Path $runLog -Pattern "Test Suite .*(passed|failed)|Executed \d+ tests?, with" -Quiet
                if ($smokeSkipped) {
                    $testExecution = 'skipped-by-runner'
                    $stepDetail += '; TEST EXECUTION SKIPPED: no simulator on the runner could boot (SMOKE_SKIPPED=1, "This IPA is built and verified, but no test ran against it")'
                } elseif ($testsRan) {
                    $testExecution = 'executed'
                    $stepDetail += '; XCTest bundle executed (Test Suite/Executed markers found in log)'
                } else {
                    $testExecution = 'unproven'
                    $stepDetail += '; could not prove the XCTest bundle executed from the run log'
                }
            } else {
                $testExecution = 'unproven'
                $stepDetail += '; could not download run log to prove test execution'
            }
        }
        $stepOk = ($null -eq $check) -or ($stepStatus -eq 'success')
        $testsProven = ($wf -ne 'ios-unsigned-ipa') -or ($testExecution -eq 'executed')
        $ok = ($conclusion -eq 'success') -and $stepOk -and $testsProven
        $status = if ($ok) { 'EXECUTED_PASS' } elseif ($conclusion -eq 'success' -and $stepOk -and -not $testsProven) {
            # build passed but the tests did not run: coverage gap, not a pass
            'SKIPPED'
        } else { 'EXECUTED_FAIL' }
        [void]$results.Add([ordered]@{
            workflow = $wf; required = $required; status = $status; runId = $run.databaseId
            conclusion = $conclusion; event = $run.event; createdAt = $run.createdAt
            stepDescription = $stepDetail; url = $run.url
            testExecution = $testExecution
            blocker = if ($ok) { '' } elseif ($conclusion -eq 'success' -and $stepOk) {
                'the workflow/build is green but the required tests were not executed (see testExecution) - never counted as a pass'
            } else { 'workflow conclusion and/or required test step is not success' }
        })
    }
    if ($pending -and ((Get-Date) -lt $deadline)) {
        Write-Log "required run(s) still in progress; sleeping $PollSeconds s (deadline $($deadline.ToString('HH:mm:ss')))"
        Start-Sleep -Seconds $PollSeconds
    }
} while ($pending -and ((Get-Date) -lt $deadline))

$failed = @($results | Where-Object { $_.status -eq 'EXECUTED_FAIL' }).Count
$passed = @($results | Where-Object { $_.status -eq 'EXECUTED_PASS' }).Count
$skipped = @($results | Where-Object { $_.status -eq 'SKIPPED' }).Count
$pendingCnt = @($results | Where-Object { $_.status -eq 'PENDING' }).Count
$requiredFailed = @($results | Where-Object { $_.required -and $_.status -eq 'EXECUTED_FAIL' }).Count
$requiredMissing = @($results | Where-Object { $_.required -and $_.status -eq 'SKIPPED' }).Count

$verdict = if ($failed -gt 0 -or $requiredFailed -gt 0) { 'EXECUTED_FAIL' }
    elseif ($pendingCnt -gt 0) { 'PENDING' }
    elseif ($requiredMissing -gt 0 -or ($RequireAll -and $skipped -gt 0)) { 'SKIPPED' }
    else { 'EXECUTED_PASS' }

$report = [ordered]@{
    kind = 'stage15-ci'
    status = $verdict
    sha = $Sha
    branchContainsSha = ($remoteBranches -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    counts = [ordered]@{ passed = $passed; failed = $failed; skipped = $skipped; pending = $pendingCnt }
    note = 'a queued/skipped run or a skipped simulator-test step is never counted as a pass; release-alpha needs workflow_dispatch'
    runs = @($results)
    reportDir = $script:ReportDir
}
$report | ConvertTo-Json -Depth 10 | Set-Content -Path $script:JsonPath -Encoding UTF8

# Optional: update an existing stage-15 orchestrator summary in place, so a CI
# phase that was still pending when the local matrix finished can be recorded
# by the same evidence script once the dispatched runs complete.
if ($SummaryPath -and (Test-Path $SummaryPath)) {
    try {
        $summary = Get-Content $SummaryPath -Raw | ConvertFrom-Json
        $phaseStatus = switch ($verdict) {
            'EXECUTED_PASS' { 'EXECUTED_PASS' }
            'EXECUTED_FAIL' { 'EXECUTED_FAIL' }
            default { 'SKIPPED' }
        }
        $blocker = if ($phaseStatus -eq 'EXECUTED_PASS') { '' } else {
            (@($results | Where-Object { $_.blocker } | ForEach-Object { "$($_.workflow): $($_.blocker)" }) -join '; ')
        }
        $phase = [ordered]@{
            id       = 'ci.evidence'
            title    = 'CI evidence (iOS simulator XCTest + Android APK) for final SHA'
            status   = $phaseStatus
            exitCode = $(if ($phaseStatus -eq 'EXECUTED_PASS') { 0 } elseif ($phaseStatus -eq 'EXECUTED_FAIL') { 1 } else { 3 })
            evidence = $script:JsonPath
            blocker  = $blocker
            details  = [ordered]@{ sha = $Sha; counts = $report.counts; runs = @($results); note = 'recorded by check-stage15-ci.ps1 after the local matrix finished; the queued/pending run is never a pass' }
        }
        $phases = @($summary.phases)
        $found = $false
        for ($i = 0; $i -lt $phases.Count; $i++) {
            if ($phases[$i].id -eq 'ci.evidence') { $phases[$i] = $phase; $found = $true }
        }
        if (-not $found) { $phases += $phase }
        $summary.phases = $phases
        $pass = @($phases | Where-Object { $_.status -eq 'EXECUTED_PASS' }).Count
        $fail = @($phases | Where-Object { $_.status -eq 'EXECUTED_FAIL' }).Count
        $skip = @($phases | Where-Object { $_.status -eq 'SKIPPED' }).Count
        $block = @($phases | Where-Object { $_.status -eq 'BLOCKED' }).Count
        $summary.counts = [ordered]@{ executedPass = $pass; executedFail = $fail; skipped = $skip; blocked = $block; phases = $phases.Count }
        $summary.verdict = if ($fail -gt 0) { 'EXECUTED_FAIL' } elseif (($skip -gt 0) -or ($block -gt 0)) { 'EXECUTED_PASS_WITH_SKIPS' } else { 'EXECUTED_PASS' }
        $summary.ci = $report
        $summary | ConvertTo-Json -Depth 14 | Set-Content -Path $SummaryPath -Encoding UTF8
        Write-Log "orchestrator summary updated: $SummaryPath ($($summary.verdict))"
    } catch {
        Write-Log "could not update summary $($SummaryPath): $_"
    }
}

Write-Log ''
Write-Log "=== stage-15 CI evidence for $Sha ==="
foreach ($r in $results) {
    $blk = if ($r.blocker) { " -- $($r.blocker)" } else { '' }
    Write-Log ("  {0,-14} {1}{2}" -f $r.status, $r.workflow, $blk)
}
Write-Log "verdict: $verdict (passed=$passed failed=$failed skipped=$skipped pending=$pendingCnt)"
Write-Log "report: $script:JsonPath"
if ($verdict -eq 'EXECUTED_FAIL') { exit 1 }
if ($verdict -eq 'PENDING' -or $verdict -eq 'SKIPPED') { exit 3 }
exit 0


