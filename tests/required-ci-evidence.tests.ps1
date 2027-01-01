#requires -Version 7.6
# PR-only gate with a required job, a verified test merge and JUnit artifacts.
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
$previousHome = $env:CLAUDE_FACTORY_HOME; $previousPath = $env:PATH; $previousGitHub = $env:FACTORY_TEST_GITHUB
$temp = [IO.Directory]::CreateTempSubdirectory('factory-pr-evidence-').FullName
try {
    . (Join-Path $PSScriptRoot 'pr-evidence.helpers.ps1')

    # A required integration job: absent, timed out, skipped, failed, then successful.
    $required = { $task.review.integrationPlan.developmentChecks = @('Integration') }
    $unit = @{ id = 1; name = 'Unit tests'; status = 'completed'; conclusion = 'success'; started_at = '2026-01-01T00:00:00Z' }
    $integration = @{ id = 2; name = 'Integration'; status = 'completed'; conclusion = 'success'; started_at = '2026-01-01T00:00:00Z' }
    Set-CheckRun $commit @($unit)
    Set-EvidenceTask $required
    $saved = Invoke-Observation 'pr-checks'
    Assert-PrEvidence ($saved.pr.checks.evidence.jobs[0].status -eq 'not reported') 'The missing job was not recorded.'
    Set-EvidenceTask { . $required; $task.pr.openedAt = [DateTime]::UtcNow.AddMinutes(-61).ToString('o') }
    $null = Invoke-Observation 'pr-failed'
    foreach ($conclusion in @('skipped', 'failure')) {
        $integration.conclusion = $conclusion
        Set-CheckRun $commit @($unit, $integration)
        Set-EvidenceTask $required
        Assert-PrEvidence ((Invoke-Observation 'pr-failed').pr.checks.evidence.jobs[0].status -eq $conclusion) "Lost the $conclusion job."
    }

    # GitHub may still return the test merge of an earlier head.
    $integration.conclusion = 'success'
    Set-CheckRun $commit @($unit)
    Set-CheckRun $merge @($integration)
    Set-GitHubResponse "commits_$merge" @{ sha = $merge; parents = @(@{ sha = $base }, @{ sha = 'd' * 40 }) }
    Set-EvidenceTask $required
    $null = Invoke-Observation 'pr-checks'
    Set-GitHubResponse "commits_$merge" @{ sha = $merge; parents = @(@{ sha = $base }, @{ sha = $commit }) }
    $saved = Invoke-Observation 'pr-ready'
    Assert-PrEvidence ($saved.pr.checks.evidence.mergeCommit -ceq $merge -and $saved.pr.checks.testGap.Contains($media)) 'A named job proved an individual test.'

    $pull.head.sha = 'e' * 40
    Set-GitHubResponse 'pulls_7' $pull
    $changed = Invoke-Observation 'pr-failed'
    Assert-PrEvidence ($null -eq $changed.pr.checks.evidence) 'A changed PR head kept earlier evidence.'
    Assert-PrEvidence ((Read-FactoryView @('inspect', 'evidence')) -notmatch 'CI job:') 'Inspect showed jobs of another PR head.'
    $pull.head.sha = $commit
    Set-GitHubResponse 'pulls_7' $pull
    # A named JUnit artifact of this commit is the only proof of an individual test.
    $config = Read-FactoryJson $context.configPath
    $config.publication.testResultArtifacts = @('integration-junit')
    Write-FactoryJsonAtomic $context.configPath $config
    $run = @{ id = 91; workflow_id = 5; event = 'pull_request'; status = 'completed'; head_sha = $commit; run_started_at = '2026-01-02T00:00:00Z' }
    $artifact = @{ id = 1; name = 'integration-junit'; expired = $false; size_in_bytes = 900; created_at = '2026-01-02T00:05:00Z'; workflow_run = @{ head_sha = $commit } }
    Set-GitHubResponse 'actions_runs' @{ total_count = 1; workflow_runs = @($run) }
    Set-GitHubResponse 'actions_runs_91_artifacts' @{ total_count = 1; artifacts = @($artifact) }
    $report = "<testsuite><testcase name=`"test_attach`" file=`"/home/runner/work/demo/demo/$media`"/></testsuite>"
    Set-TestArtifact 1 @{ '../../escape.xml' = $report; 'notes.txt' = 'ignored' }
    Set-EvidenceTask $required
    $saved = Invoke-Observation 'pr-ready'
    Assert-PrEvidence (-not $saved.pr.checks.testGap -and $saved.pr.checks.evidence.testResults[0].status -eq 'passed') "A matching result was not used: $($saved.pr.checks | ConvertTo-Json -Depth 8 -Compress)"
    Assert-PrEvidence ((Read-FactoryView @('inspect', 'evidence')).Contains("Changed test: $media / passed in CI (1 passed")) 'Inspect hid the confirmed test.'

    # The integration job uploads its report while a slower job still runs.
    $run.status = 'in_progress'
    Set-GitHubResponse 'actions_runs' @{ total_count = 1; workflow_runs = @($run) }
    Set-EvidenceTask $required
    $saved = Invoke-Observation 'pr-ready'
    Assert-PrEvidence (-not $saved.pr.checks.testGap -and -not $saved.pr.checks.evidence.pendingRuns.Count) 'A run in progress lost its uploaded report.'
    # Without the upload the result is pending, and a second read confirms it.
    Set-GitHubResponse 'actions_runs_91_artifacts' @{ total_count = 0; artifacts = @() }
    Set-EvidenceTask $required
    $saved = Invoke-Observation 'pr-ready'
    $pending = "CI test results pending: run 91 was in progress at $($saved.pr.checks.evidence.observedAt)."
    Assert-PrEvidence ([bool]$saved.pr.checks.evidence.observedAt) 'The observation has no time.'
    Assert-PrEvidence ($saved.pr.checks.testGap.Contains($pending) -and (Read-FactoryView @('inspect', 'evidence')).Contains("$pending Read them again with: factory pr evidence")) 'Pending results were not shown.'
    $run.status = 'completed'
    Set-GitHubResponse 'actions_runs' @{ total_count = 1; workflow_runs = @($run) }
    Set-GitHubResponse 'actions_runs_91_artifacts' @{ total_count = 1; artifacts = @($artifact) }
    Assert-PrEvidence (-not (Invoke-Observation 'pr-ready').pr.checks.testGap) 'A second read did not confirm the pending result.'

    # One bad artifact keeps the results of the others.
    $config.publication.testResultArtifacts = @('broken', 'huge', 'integration-junit')
    Write-FactoryJsonAtomic $context.configPath $config
    $broken = $artifact.Clone(); $broken.id = 2; $broken.name = 'broken'
    $huge = $artifact.Clone(); $huge.id = 3; $huge.name = 'huge'
    Set-GitHubResponse 'actions_runs_91_artifacts' @{ total_count = 3; artifacts = @($artifact, $broken, $huge) }
    Set-TestArtifact 2 @{ 'junit.xml' = '<testsuite>' }
    Set-TestArtifact 3 @{ 'junit.xml' = ' ' * (20MB + 1) }
    Set-EvidenceTask $required
    $saved = Invoke-Observation 'pr-ready'
    Assert-PrEvidence (-not $saved.pr.checks.testGap -and $saved.pr.checks.evidence.warning.Contains("'broken'") -and
        $saved.pr.checks.evidence.warning.Contains('exceeds 20 MB')) "A bad artifact discarded other results: $($saved.pr.checks | ConvertTo-Json -Depth 8 -Compress)"
    $config.publication.testResultArtifacts = @('integration-junit')
    Write-FactoryJsonAtomic $context.configPath $config

    # A rerun without a fresh upload, or a run of another commit, proves nothing.
    $run.run_started_at = '2026-01-03T00:00:00Z'
    Set-GitHubResponse 'actions_runs' @{ total_count = 1; workflow_runs = @($run) }
    Set-EvidenceTask $required
    Assert-PrEvidence ((Invoke-Observation 'pr-ready').pr.checks.testGap.Contains($media)) 'A stale artifact confirmed a test.'
    $run.run_started_at = '2026-01-02T00:00:00Z'; $run.head_sha = 'd' * 40
    Set-GitHubResponse 'actions_runs' @{ total_count = 1; workflow_runs = @($run) }
    Set-EvidenceTask $required
    Assert-PrEvidence ((Invoke-Observation 'pr-ready').pr.checks.testGap.Contains($media)) 'A run of another commit confirmed a test.'

    # An unreadable report keeps the job result but leaves the test unconfirmed.
    $run.head_sha = $commit
    Set-GitHubResponse 'actions_runs' @{ total_count = 1; workflow_runs = @($run) }
    Set-TestArtifact 1 @{ 'junit.xml' = '<testsuite>' }
    Set-EvidenceTask $required
    $saved = Invoke-Observation 'pr-ready'
    Assert-PrEvidence ($saved.pr.checks.evidence.warning -and $saved.pr.checks.testGap.Contains($media)) 'A broken report was not flagged.'
    Assert-PrEvidence ([IO.File]::ReadAllText((Join-Path $github 'requests')) -notmatch 'PUT |POST |DELETE |PATCH ') 'Observation changed GitHub.'
    Write-Output 'Required CI evidence checks passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome; $env:PATH = $previousPath; $env:FACTORY_TEST_GITHUB = $previousGitHub
    Remove-Item -LiteralPath $temp -Recurse -Force
}
