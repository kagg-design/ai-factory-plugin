#requires -Version 7.6
# PR-only handoff with unnamed checks: rendered evidence and handoff state.
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
$previousHome = $env:CLAUDE_FACTORY_HOME; $previousPath = $env:PATH; $previousGitHub = $env:FACTORY_TEST_GITHUB
$temp = [IO.Directory]::CreateTempSubdirectory('factory-pr-evidence-').FullName
try {
    . (Join-Path $PSScriptRoot 'pr-evidence.helpers.ps1')

    # Before CI is observed, nothing counts as execution.
    Set-EvidenceTask
    $view = Read-FactoryView @('inspect', 'evidence')
    Assert-PrEvidence ($view.Contains("Changed test: $media / execution unconfirmed, no CI result")) $view

    # The reported incident: one green unit job and a new integration test.
    Set-GitHubResponse 'checks' @(@{ name = 'Unit tests'; bucket = 'pass'; event = 'pull_request'; state = 'SUCCESS'; link = 'https://example.test' })
    $saved = Invoke-Observation 'pr-ready'
    Assert-PrEvidence ($saved.pr.checks.evidence.commit -ceq $commit -and $saved.pr.checks.summary.Contains("unconfirmed for changed test files: $media") -and
        $saved.pr.checks.summary -match 'CI passed: Unit tests') $saved.pr.checks.summary
    $view = Read-FactoryView @('inspect', 'evidence')
    Assert-PrEvidence ($view.Contains("Changed test: $media / execution unconfirmed") -and $view.Contains('CI job: Unit tests / passed')) $view
    Assert-PrEvidence ((Read-FactoryView @('status')).Contains('Test execution unconfirmed')) 'Status hid the handoff gap.'
    $event = @(Get-FactoryOperatorActionEvents -State (Read-FactoryJson $context.statePath) -Config (Read-FactoryJson $context.configPath) | Where-Object kind -eq 'pr-ready')
    Assert-PrEvidence ($event.Count -eq 1 -and $event[0].reason.Contains($media)) 'The handoff notice hid the gap.'

    # Job names come from the PR branch, so terminal sequences are removed.
    $esc = [string][char]27
    Set-GitHubResponse 'checks' @(@{ name = "Unit$esc[31m$esc]0;x$([char]7) tests"; bucket = 'pass'; event = 'pull_request'; state = 'SUCCESS'; link = "https://example.test/$esc[2J" })
    Set-EvidenceTask { $task.review | Add-Member changedCiConfig @('.github/workflows/tests.yml'); $task.review | Add-Member changedTestSupport @('tests/bootstrap.php') }
    $saved = Invoke-Observation 'pr-ready'
    $stored = $saved.pr.checks | ConvertTo-Json -Depth 9 | ConvertFrom-Json -Depth 9
    Assert-PrEvidence ($stored.evidence.jobs[0].name -ceq 'Unit tests' -and $stored.evidence.jobs[0].link -ceq 'https://example.test/' -and
        $stored.summary -notmatch '[\x00-\x1f\x7f-\x9f]') "Unsafe job text was stored: $($stored | ConvertTo-Json -Compress -Depth 9)"
    Set-EvidenceTask { $task.status = 'pr-ready'; $task.pr = $saved.pr; $task.pr.checks.evidence.jobs[0].name = "Old$esc[31m job"
        $task.review | Add-Member changedCiConfig @('.github/workflows/tests.yml'); $task.review | Add-Member changedTestSupport @('tests/bootstrap.php') }
    $view = Read-FactoryView @('inspect', 'evidence')
    Assert-PrEvidence (-not $view.Contains($esc) -and $view.Contains('CI job: Old job / passed')) 'Inspect printed a terminal sequence.'
    $flag = 'CI configuration changed in this diff: .github/workflows/tests.yml'
    Assert-PrEvidence ($view.Contains("$flag. Job names") -and $view.Contains('Test support files: tests/bootstrap.php')) $view
    Assert-PrEvidence ((Read-FactoryView @('status')).Contains('CI configuration changed') -and $saved.pr.checks.testGap.Contains($flag)) 'The handoff hid the CI change.'

    # A task title or a file name can hide or reorder text on screen.
    $bidi = [string][char]0x202e; $zero = [string][char]0x200b
    # Tag characters are surrogate pairs, which \p{Cf} alone does not match.
    $tags = -join (0xE0001, 0xE0020, 0xE0041, 0xE007F | ForEach-Object { [char]::ConvertFromUtf32($_) })
    Set-EvidenceTask { $task.title = "Evi$($bidi)dence$($zero)$tags title"; $task.review.changedTests = @("tests/$($bidi)Media$($zero)$($tags)Test.php") }
    $marked = Read-FactoryView @('inspect', 'evidence')
    Assert-PrEvidence ($marked -notmatch '\p{Cf}|\uDB40' -and $marked.Contains('Evidence title') -and $marked.Contains('Changed test: tests/MediaTest.php /')) "Inspect kept invisible format characters: $marked"

    # Rework replaces the commit. The earlier success must not carry over.
    Set-EvidenceTask { $task.commit = 'f' * 40; $task.status = 'awaiting-review'; $task.review = $task.review; $task.pr = $saved.pr }
    $view = Read-FactoryView @('inspect', 'evidence')
    Assert-PrEvidence ($view -match 'PR checks: stale' -and $view -notmatch 'CI job:|CI passed') $view

    Set-EvidenceTask { $task.review.changedTests = @() }
    Assert-PrEvidence (-not (Invoke-Observation 'pr-ready').pr.checks.testGap) 'A change without tests reported a gap.'
    Set-EvidenceTask { $task.review.PSObject.Properties.Remove('changedTests') }
    $null = Invoke-Observation 'pr-ready'
    Assert-PrEvidence ((Read-FactoryView @('inspect', 'evidence')) -match 'not recorded by this earlier review') 'A legacy review was not readable.'

    Assert-PrEvidence ([IO.File]::ReadAllText((Join-Path $github 'requests')) -notmatch 'PUT |POST |DELETE |PATCH ') 'Observation changed GitHub.'
    Write-Output 'PR test evidence checks passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome; $env:PATH = $previousPath; $env:FACTORY_TEST_GITHUB = $previousGitHub
    Remove-Item -LiteralPath $temp -Recurse -Force
}
