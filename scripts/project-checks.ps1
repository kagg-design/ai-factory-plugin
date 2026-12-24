#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Repository,
    [Parameter(Mandatory)][string]$TaskId,
    [Parameter(Mandatory)][ValidateSet('worker','sync','review')][string]$Scope,
    [string]$ExpectedCommit
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
. (Join-Path $PSScriptRoot 'test-evidence.ps1')
$context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository | ConvertFrom-Json -DateKind String
$config = Read-FactoryJson $context.configPath
$profile = Get-FactoryProjectProfile $config
if (-not $profile) { throw 'Project checks require a configured profile.' }
$task = Get-FactoryTask (Read-FactoryJson $context.statePath) $TaskId
$root = $task.worktree
if (-not $root -or -not (Test-FactoryPathInsideRoot $root $context.worktreeRoot) -or $task.branch -notlike 'factory-worker/*') {
    throw 'Checks require the recorded worker worktree.'
}
function Read-CheckGit([string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess git $Arguments -WorkingDirectory $root -TimeoutSeconds 20
    if ($run.exitCode) { throw 'Could not verify the task checkout or diff.' }
    return $run.stdout.Trim()
}
function Assert-CheckTarget {
    if ((Read-CheckGit @('branch','--show-current')) -cne $task.branch -or
        (Read-CheckGit @('rev-parse','HEAD')) -cne $head -or
        (Read-CheckGit @('status','--porcelain')) -or
        -not (Test-FactorySamePath (Read-CheckGit @('rev-parse','--show-toplevel')) $root)) {
        throw 'Checks require a clean recorded branch and the exact candidate commit.'
    }
}
$head = Read-CheckGit @('rev-parse','HEAD')
if (($ExpectedCommit -and $head -cne $ExpectedCommit) -or ($Scope -eq 'review' -and $head -cne $task.commit)) {
    throw 'Project checks target changed.'
}
Assert-CheckTarget
$range = "refs/remotes/$($config.remote)/$($config.developmentBranch)...$head"
$null = Read-CheckGit @('diff','--check','--no-ext-diff','--no-textconv',$range,'--')
$results = [Collections.Generic.List[object]]::new()
$testResults = @()
$testResultsWarning = ''
$results.Add([pscustomobject]@{command="git diff --check $range";status='passed';summary='Clean diff.'})
if ($profile.verification -eq 'ci') {
    $results.Add([pscustomobject]@{command='GitHub CI';status='skipped';summary='Project tests deferred until the PR exists. No suite ran here. The diff check is not test execution.'})
} elseif ($profile.checks.Count) {
    $environment = @{}
    $database = Get-FactoryTestDatabaseSettings $config $context.repositoryRoot
    if ($database) {
        if (-not (Test-FactoryWorkerTestDatabaseName $database $TaskId $task.testDatabase)) { throw 'Worker database identity changed.' }
        $environment = Get-FactoryTestDatabaseProcessEnvironment $database $task.testDatabase
    }
    $resultPath = Join-Path $context.sessionsPath ("profile-" + [Guid]::NewGuid().ToString('N') + '.json')
    try {
        $setup = Invoke-FactoryIsolatedTestSetup $config $context.repositoryRoot $root $Scope $TaskId $resultPath
        if ($setup) {
            foreach ($entry in $setup.environment.PSObject.Properties) {
                if ($environment.ContainsKey($entry.Name)) { throw 'Setup cannot override the isolated database.' }
                $environment[$entry.Name] = $entry.Value
            }
        }
    } finally { if ([IO.File]::Exists($resultPath)) { [IO.File]::Delete($resultPath) } }
    # A trusted check can write JUnit XML here to prove which tests it ran.
    $reports = [IO.Directory]::CreateTempSubdirectory('factory-test-results-').FullName
    $environment['FACTORY_TEST_RESULTS_DIR'] = $reports
    try {
        foreach ($check in $profile.checks) {
            Assert-CheckTarget
            $program = '$ErrorActionPreference="Stop"; $global:LASTEXITCODE=0; ' + $check + '; if (-not $?) { exit 1 }; exit $LASTEXITCODE'
            $run = Invoke-FactoryNativeProcess pwsh @('-NoProfile','-Command',$program) -WorkingDirectory $root -Environment $environment
            if ($run.exitCode) { throw "Project check failed ($($run.exitCode)): $check" }
            $results.Add([pscustomobject]@{command=$check;status='passed';summary='Exited successfully.'})
        }
        Assert-CheckTarget
        # The checks passed. A broken report only leaves the tests unconfirmed.
        try { $testResults = @(Read-FactoryTestResults $reports $root $head (Get-FactoryTestChanges $root $range).tests 'local') }
        catch { $testResultsWarning = ConvertTo-FactoryEvidenceText "Could not read local test results: $($_.Exception.Message)" }
    } finally { Remove-Item -LiteralPath $reports -Recurse -Force }
}
[ordered]@{commit=$head;scope=$Scope;tests=@($results);testResults=$testResults;testResultsWarning=$testResultsWarning} | ConvertTo-Json -Depth 8
