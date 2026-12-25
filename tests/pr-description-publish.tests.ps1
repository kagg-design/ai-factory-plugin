#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')

$names = @('CLAUDE_FACTORY_HOME', 'PATH', 'FACTORY_TEST_PR_GH_STATE', 'FACTORY_TEST_PR_GH_RESPONSE', 'FACTORY_TEST_PR_GH_COUNT', 'FACTORY_TEST_PR_REPOSITORY', 'FACTORY_TEST_PR_GH_LOST_ANSWER',
    'FACTORY_TEST_PR_REAL_GIT', 'FACTORY_TEST_PR_BARE_REMOTE', 'FACTORY_TEST_PR_PUSH_REMOTE')
$previous = @{}
foreach ($name in $names) { $previous[$name] = [Environment]::GetEnvironmentVariable($name) }
$temp = [IO.Directory]::CreateTempSubdirectory('factory-pr-body-').FullName
$repository = Join-Path $temp 'repository'
$remote = Join-Path $temp 'remote.git'
$branch = 'factory-worker/pr-pilot-1'
$taskId = 'github:example/pr-pilot#42'
$pullPath = Join-Path $temp 'pull.json'

function Assert-Publish([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Invoke-PublishGit([string]$Directory, [string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess git (@('-C', $Directory) + $Arguments)
    if ($run.exitCode) { throw $run.output }
    return $run.stdout.Trim()
}
function Save-Worker([string]$Text) {
    # The push URL is not local, so the reviewed commit is already on the remote.
    [IO.File]::WriteAllText((Join-Path $worktree 'change.txt'), $Text)
    $null = Invoke-PublishGit $worktree @('add', '.')
    $null = Invoke-PublishGit $worktree @('commit', '-qm', $Text)
    $null = Invoke-PublishGit $worktree @('push', '-qf', $remote, "HEAD:refs/heads/$branch")
    return Invoke-PublishGit $worktree @('rev-parse', 'HEAD')
}
function Set-PublishTask([string]$Commit, [string]$Mode, [scriptblock]$Change = {}) {
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $old = @($state.tasks) | Select-Object -First 1
        $now = Get-FactoryUtcTimestamp
        $plan = [pscustomobject]@{
            version = if ($Mode -eq 'pr') { 2 } else { 3 }; taskId = $taskId; taskCommit = $Commit; remote = 'origin'; developmentBranch = 'develop'; developmentBase = $base
            productionBranch = ''; productionBase = ''; productionMode = 'development-only'; allowUnrelatedDevelopCommitsToProduction = $false
            integrationTestCommands = @(); releaseTestCommands = @(); autoPushDevelopment = $Mode -eq 'pr'; autoPromoteToProduction = $false
            publicationMode = $Mode; developmentChecks = @(); productionChecks = @(); createdAt = $now; planHash = ''
        }
        $plan.planHash = Get-FactoryIntegrationPlanHash $plan
        $task = [pscustomobject]@{
            id = $taskId; url = 'https://github.com/example/pr-pilot/issues/42'; source = [pscustomobject]@{ adapter = 'github'; id = 'example/pr-pilot#42' }
            title = 'Upload limit, fixes #7'; brief = 'RAW ISSUE TEXT'; sourceNotes = @('RAW COMMENT'); acceptanceCriteria = @(); status = 'awaiting-review'; attempts = 1
            branch = $branch; worktree = $worktree; commit = $Commit; approval = $null; publicationMode = $Mode; backgroundSession = $null; error = $null
            workerResult = [pscustomobject]@{ commit = $Commit; status = 'completed'; notes = 'RAW NOTES'; changedFiles = @('change.txt')
                tests = @([pscustomobject]@{ command = 'composer test'; status = 'passed'; summary = 'ok' }, [pscustomobject]@{ command = 'npm run e2e'; status = 'skipped'; summary = 'No browser' })
                prDescription = [pscustomobject]@{ summary = "Ограничивает загрузку.`n`nCloses #8, cc @octocat"
                    verification = @([pscustomobject]@{ step = 'Upload 11 MB'; expected = 'An error appears' }) } }
            review = [pscustomobject]@{ verdict = 'approved'; commit = $Commit; summary = 'RAW REVIEW'; riskNotes = @('RAW RISK'); integrationPlan = $plan }
            pr = if ($old) { $old.pr } else { $null }; createdAt = $now; updatedAt = $now
        }
        . $Change
        $state.tasks = @($task)
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $pull = @{
        number = 17; html_url = 'https://github.com/example/pr-pilot/pull/17'; state = 'open'
        head = @{ sha = $Commit; ref = $branch; repo = @{ full_name = 'example/pr-pilot' } }; base = @{ ref = 'develop'; repo = @{ full_name = 'example/pr-pilot' } }
    }
    $env:FACTORY_TEST_PR_GH_RESPONSE = $pull | ConvertTo-Json -Compress -Depth 5
    # GitHub moves the head of an open PR and keeps its description.
    if ([IO.File]::Exists($pullPath)) { $pull.body = (Read-Pull).body; [IO.File]::WriteAllText($pullPath, ($pull | ConvertTo-Json -Compress -Depth 5)) }
}
function Read-Pull { return [IO.File]::ReadAllText($pullPath) | ConvertFrom-Json -DateKind String }
function Read-Saved { return (Read-FactoryJson $context.statePath).tasks[0] }
function Open-Pull {
    return & (Join-Path $PluginRoot 'scripts/open-task-pr.ps1') -Repository $repository -TaskId $taskId | ConvertFrom-Json -DateKind String
}
function Open-LostPull {
    $env:FACTORY_TEST_PR_GH_LOST_ANSWER = '1'
    try { $null = Open-Pull; $failed = $false } catch { $failed = $_.Exception.Message -match 'HTTP 502' }
    $env:FACTORY_TEST_PR_GH_LOST_ANSWER = $null
    $claim = (Read-Saved).pr
    Assert-Publish ($failed -and $claim.status -eq 'opening' -and $claim.error -match 'HTTP 502') 'A lost answer did not leave a claim to retry.'
}

try {
    $env:CLAUDE_FACTORY_HOME = Join-Path $temp 'private'
    $null = Invoke-PublishGit $temp @('init', '-q', '-b', 'develop', $repository)
    $null = Invoke-PublishGit $repository @('config', 'user.name', 'PR body')
    $null = Invoke-PublishGit $repository @('config', 'user.email', 'pr@example.invalid')
    $null = Invoke-PublishGit $repository @('config', 'commit.gpgsign', 'false')
    [IO.File]::WriteAllText((Join-Path $repository 'pull_request_template.md'), "## Description`n`n## Testing`n`n## Release note`n- [ ] Added, ask @docs-team`n")
    $null = Invoke-PublishGit $repository @('add', '.')
    $null = Invoke-PublishGit $repository @('commit', '-qm', 'base')
    $base = Invoke-PublishGit $repository @('rev-parse', 'HEAD')
    $null = Invoke-PublishGit $temp @('clone', '-q', '--bare', $repository, $remote)
    $null = Invoke-PublishGit $repository @('remote', 'add', 'origin', $remote)
    $null = Invoke-PublishGit $repository @('remote', 'set-url', '--push', 'origin', 'git@github.com:example/pr-pilot.git')
    $context = & pwsh -NoProfile -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $worktree = Join-Path $context.worktreeRoot 'pr-pilot-1'
    $null = Invoke-PublishGit $repository @('worktree', 'add', '-qb', $branch, $worktree, 'develop')
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakePrGh.cs') -OutputAssembly (Join-Path $temp 'gh.exe')
    # This Git answers reads at the GitHub push URL from the local bare remote.
    $env:FACTORY_TEST_PR_REAL_GIT = (Get-Command git).Source
    $env:FACTORY_TEST_PR_BARE_REMOTE = $env:FACTORY_TEST_PR_PUSH_REMOTE = $remote
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakePrGit.cs') -OutputAssembly (Join-Path $temp 'git.exe')
    $env:PATH = "$temp;$($previous.PATH)"
    $env:FACTORY_TEST_PR_GH_STATE = $pullPath
    $env:FACTORY_TEST_PR_GH_COUNT = Join-Path $temp 'created'
    $env:FACTORY_TEST_PR_REPOSITORY = $env:FACTORY_TEST_PR_GH_LOST_ANSWER = $null

    # GitHub creates the PR, the answer is lost, and the retry adopts that PR.
    $first = Save-Worker 'First change'
    Set-PublishTask $first 'pr-only'
    Open-LostPull
    $request = [IO.File]::ReadAllText("$pullPath.create") | ConvertFrom-Json
    $opened = Open-Pull
    Assert-Publish ($opened.number -eq 17 -and $opened.description -eq 'current' -and $opened.template -eq 'used' -and (Read-Saved).status -eq 'pr-checks' -and
        [IO.File]::ReadAllText($env:FACTORY_TEST_PR_GH_COUNT) -eq '1' -and -not [IO.File]::Exists("$pullPath.patch")) "The retry created or rewrote a PR: $($opened | ConvertTo-Json -Compress)"
    Assert-Publish ($request.title -ceq 'Upload limit, fixes No. 7' -and $request.head -ceq $branch -and $request.base -ceq 'develop' -and -not (Get-ChildItem $context.sessionsPath -Filter 'pr-request-*')) 'Wrong PR request.'
    $start = "## Description`n`nОграничивает загрузку.`n`nCloses No. 8, cc @ octocat`n`nChanged files (1): change.txt`n`n`n## Testing`n`n1. Upload 11 MB`n   Expected: An error appears`n2. Open the Checks tab"
    Assert-Publish $request.body.StartsWith($start) "Unexpected posted body: $($request.body)"
    foreach ($part in @("## Release note`n- [ ] Added, ask @ docs-team`n", '- Passed (worker): `composer test`. ok', '- Skipped (worker): `npm run e2e`. No browser', "`nRelated to #42`n", "Reviewed commit: $first")) {
        Assert-Publish $request.body.Contains($part) "The posted body lost '$part'."
    }
    Assert-Publish ($request.body -cnotmatch 'RAW|Fixes #|Closes #') 'The posted body has private text or a closing reference.'

    # Rework replaces text that nobody edited, including after a failed update.
    $second = Save-Worker 'Second change'
    Set-PublishTask $second 'pr-only'
    Open-LostPull
    Assert-Publish ((Read-Pull).body -ceq $request.body) 'A failed update changed the description.'
    $opened = Open-Pull
    $updated = (Read-Pull).body
    Assert-Publish ($opened.description -eq 'current' -and $updated.Contains("Results for commit $second only") -and -not $updated.Contains($first)) 'The description kept outdated results.'

    # An operator's edit stays, and Factory says so.
    $edited = $updated.Replace('Upload 11 MB', 'Upload 12 MB').Replace("`n", "`r`n")
    $pull = Read-Pull; $pull.body = $edited
    [IO.File]::WriteAllText($pullPath, ($pull | ConvertTo-Json -Compress -Depth 5))
    [IO.File]::Delete("$pullPath.patch")
    Set-PublishTask (Save-Worker 'Third change') 'pr-only'
    $opened = Open-Pull
    Assert-Publish ($opened.description -eq 'edited' -and (Read-Pull).body -ceq $edited -and -not [IO.File]::Exists("$pullPath.patch")) 'Factory overwrote an edited description.'
    $inspect = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'inspect', $taskId, '-Repository', $repository, '-NoReconcile') -TimeoutSeconds 60
    Assert-Publish ($inspect.exitCode -eq 0 -and $inspect.output -match 'PR description: edited on GitHub') $inspect.output
    Assert-Publish ([IO.File]::ReadAllText($env:FACTORY_TEST_PR_GH_COUNT) -eq '1') 'Rework created another PR.'

    # Managed PRs close the issue only with the opt-in and a confirmed default branch.
    $last = (Read-Saved).commit
    foreach ($case in @(@($true, 'develop', 'Fixes #42'), @($true, 'main', 'Related to #42'), @($true, '', 'Related to #42'), @('true', 'develop', 'Related to #42'))) {
        $config = Read-FactoryJson $context.configPath
        $config.publication.closeIssueOnMerge = $case[0]
        Write-FactoryJsonAtomic $context.configPath $config
        $env:FACTORY_TEST_PR_REPOSITORY = if ($case[1]) { @{ full_name = 'example/pr-pilot'; default_branch = $case[1] } | ConvertTo-Json -Compress }
        [IO.File]::Delete($pullPath)
        Set-PublishTask $last 'pr' { $task.pr = $null }
        $null = Open-Pull
        $body = (Read-Pull).body
        Assert-Publish ($body.Contains("`n$($case[2])`n") -and [regex]::Matches($body, '#42').Count -eq 2 -and (Read-Saved).status -eq 'awaiting-review') "Wrong issue link for '$($case -join '/')'."
    }
    # An issue in another repository gets a plain link even with the opt-in.
    $config.publication.closeIssueOnMerge = $true
    Write-FactoryJsonAtomic $context.configPath $config
    $env:FACTORY_TEST_PR_REPOSITORY = @{ full_name = 'example/pr-pilot'; default_branch = 'develop' } | ConvertTo-Json -Compress
    [IO.File]::Delete($pullPath)
    Set-PublishTask $last 'pr' { $task.pr = $null; $task.url = 'https://github.com/example/other/issues/42'; $task.source.id = 'example/other#42' }
    $null = Open-Pull
    $body = (Read-Pull).body
    Assert-Publish ($body.Contains("`nRelated issue in another repository: https://github.com/example/other/issues/42`n") -and $body -cnotmatch 'Fixes #|Related to #') "Wrong foreign issue link: $body"

    # The operator command also reports an edited description.
    $pull = Read-Pull; $pull.body += "`nOperator note"
    [IO.File]::WriteAllText($pullPath, ($pull | ConvertTo-Json -Compress -Depth 5))
    $command = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'pr', $taskId, '-Repository', $repository) -TimeoutSeconds 60
    Assert-Publish ($command.exitCode -eq 0 -and $command.output -match 'PR description: edited on GitHub' -and (Read-Pull).body.EndsWith('Operator note')) $command.output

    # Without an approved review of this commit, inspect shows the text that an approval would publish.
    $null = Invoke-PublishGit $repository @('update-ref', 'refs/remotes/origin/develop', $base)
    foreach ($case in @(
        @('no review', $true, { $task.review = $null }), @('blocked', $true, { $task.review.verdict = 'blocked' }),
        @('changes required', $true, { $task.review.verdict = 'changes-required' }), @('older approval', $true, { $task.review.commit = $first }), @('approved', $false, {})
    )) {
        Set-PublishTask $last 'pr-only' { $task.pr = $null; . $case[2] }
        $inspect = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'inspect', $taskId, '-Repository', $repository, '-NoReconcile') -TimeoutSeconds 60
        foreach ($part in 'PR text / Title: Upload limit, fixes No. 7', 'PR text / Summary: Ограничивает загрузку.', 'PR text / How to verify: 1. Upload 11 MB', 'PR text / Known risks: ', 'PR text / Record: Source: https://github.com/example/pr-pilot/issues/42') {
            Assert-Publish ($inspect.exitCode -eq 0 -and $inspect.output.Contains($part) -eq $case[1]) "Wrong PR text for '$($case[0])', '$part': $($inspect.output)"
        }
    }

    # A local task with an old, sparse result still gets a usable description.
    [IO.File]::Delete($pullPath)
    Set-PublishTask $last 'pr' { $task.pr = $null; $task.url = 'factory://local/1'; $task.source = $null; $task.workerResult = [pscustomobject]@{ commit = $last } }
    $null = Open-Pull
    $body = (Read-Pull).body
    Assert-Publish ($body.Contains('- No completed check is recorded') -and $body.Contains('Compare the changed files') -and $body.Contains('- Third change') -and $body -notmatch 'Related issue|factory://|Source:') $body
    Write-Output 'PR description publication passed.'
} finally {
    foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
    Remove-Item -LiteralPath $temp -Recurse -Force
}
