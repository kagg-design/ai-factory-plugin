#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
$ErrorActionPreference = 'Stop'

function Assert-BlockedPromotion { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Invoke-FixtureGit { param([string]$Directory, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess git (@('-C', $Directory) + $Arguments)
    if ($run.exitCode -ne 0) { throw "git $($Arguments -join ' '): $($run.output)" }
    return ([string]$run.stdout).Trim()
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-blocked-promotion-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$remotePath = Join-Path $fixture 'remote.git'
$remote = '../remote.git'
$savedHome = $env:CLAUDE_FACTORY_HOME
$savedPath = $env:PATH
$previousClaudeCommand = $env:CLAUDE_FACTORY_CLAUDE_COMMAND
$previousSessionRegistry = $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE
$savedGitGlobal = $env:GIT_CONFIG_GLOBAL
$savedGitNoSystem = $env:GIT_CONFIG_NOSYSTEM
$savedRealGit = $env:FACTORY_TEST_PR_REAL_GIT
$fakeNames = @('FACTORY_TEST_PR_GH_STATE', 'FACTORY_TEST_PR_GH_RESPONSE', 'FACTORY_TEST_PR_GH_FIRST_RESPONSE',
    'FACTORY_TEST_PR_BARE_REMOTE', 'FACTORY_TEST_PR_CHECKS', 'FACTORY_TEST_PR_PROMOTION_STATE',
    'FACTORY_TEST_PR_PROMOTION_RESPONSE', 'FACTORY_TEST_PR_MASTER_BASE', 'FACTORY_TEST_PR_MASTER_HEAD',
    'FACTORY_TEST_PR_MASTER_BASE_STATUSES', 'FACTORY_TEST_PR_MASTER_HEAD_STATUSES',
    'FACTORY_TEST_PR_MASTER_BASE_WORKFLOWS', 'FACTORY_TEST_PR_MASTER_HEAD_WORKFLOWS')
$savedFake = @{}
foreach ($name in $fakeNames) { $savedFake[$name] = [Environment]::GetEnvironmentVariable($name) }
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    Set-FactoryTestClaude $fixture
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'fixture-data'
    $env:GIT_CONFIG_GLOBAL = 'NUL'
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $null = Invoke-FixtureGit $repository @('init', '-b', 'develop')
    $null = Invoke-FixtureGit $repository @('config', 'user.name', 'PR fixture')
    $null = Invoke-FixtureGit $repository @('config', 'user.email', 'pr@example.test')
    $null = Invoke-FixtureGit $repository @('config', 'commit.gpgsign', 'false')
    $null = New-Item -ItemType Directory -Path (Join-Path $fixture 'empty-hooks')
    $null = Invoke-FixtureGit $repository @('config', 'core.hooksPath', (Join-Path $fixture 'empty-hooks'))
    [IO.File]::WriteAllText((Join-Path $repository 'README.md'), "Base`n")
    $null = Invoke-FixtureGit $repository @('add', '.')
    $null = Invoke-FixtureGit $repository @('commit', '-m', 'base')
    $base = Invoke-FixtureGit $repository @('rev-parse', 'HEAD')
    $null = Invoke-FixtureGit $repository @('branch', 'master', $base)
    $null = Invoke-FixtureGit $fixture @('init', '--bare', $remotePath)
    [IO.File]::WriteAllText((Join-Path $remotePath 'objects/info/alternates'),
        ((Join-Path $repository '.git/objects').Replace('\', '/') + "`n"))
    $null = Invoke-FixtureGit $repository @('remote', 'add', 'origin', $remote)
    $null = Invoke-FixtureGit $remotePath @('update-ref', 'refs/heads/develop', $base)
    $null = Invoke-FixtureGit $remotePath @('update-ref', 'refs/heads/master', $base)
    $null = Invoke-FixtureGit $repository @('update-ref', 'refs/remotes/origin/master', $base)

    $contextRun = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'scripts/project-context.ps1'), '-Repository', $repository, '-Initialize')
    Assert-BlockedPromotion ($contextRun.exitCode -eq 0) $contextRun.output
    $context = $contextRun.stdout | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.publication.mode = 'pr'
    $config.productionBranch = 'master'
    $config.productionMode = 'merge-develop'
    $config.allowUnrelatedDevelopCommitsToProduction = $true
    Write-FactoryJsonAtomic $context.configPath $config

    $taskId = 'blocked-promotion'
    $branch = "factory-worker/$taskId"
    $worktree = Join-Path $context.worktreeRoot $taskId
    $null = Invoke-FixtureGit $repository @('worktree', 'add', '-b', $branch, $worktree, 'develop')
    [IO.File]::WriteAllText((Join-Path $worktree 'change.txt'), "Reviewed change`n")
    $null = Invoke-FixtureGit $worktree @('add', '.')
    $null = Invoke-FixtureGit $worktree @('commit', '-m', 'reviewed change')
    $commit = Invoke-FixtureGit $worktree @('rev-parse', 'HEAD')
    $null = Invoke-FixtureGit $repository @('merge', '--no-ff', '--no-edit', $branch)
    $developmentMerge = Invoke-FixtureGit $repository @('rev-parse', 'HEAD')
    $null = Invoke-FixtureGit $remotePath @('update-ref', 'refs/heads/develop', $developmentMerge)
    $null = Invoke-FixtureGit $repository @('update-ref', 'refs/remotes/origin/develop', $developmentMerge)
    $promotionBranch = "factory-promote/$taskId"
    $null = Invoke-FixtureGit $remotePath @('update-ref', "refs/heads/$promotionBranch", $developmentMerge)
    $plan = [pscustomobject]@{
        version=2;taskId=$taskId;taskCommit=$commit;remote='origin';developmentBranch='develop';developmentBase=$base
        productionBranch='master';productionBase=$base;productionMode='merge-develop';allowUnrelatedDevelopCommitsToProduction=$true
        integrationTestCommands=@();releaseTestCommands=@();autoPushDevelopment=$true;autoPromoteToProduction=$true
        publicationMode='pr';developmentChecks=@();productionChecks=@();developmentPostMergeChecks=@();planHash=''
    }
    $plan.planHash = Get-FactoryIntegrationPlanHash $plan
    $now = Get-FactoryUtcTimestamp
    $task = [pscustomobject]@{
        id=$taskId;title='Promotion fixture';brief='';sourceNotes=@();status='approved';error=$null
        branch=$branch;worktree=$worktree;commit=$commit;publicationMode='pr';backgroundSession=$null
        review=[pscustomobject]@{verdict='approved';commit=$commit;integrationPlan=$plan}
        approval=[pscustomobject]@{commit=$commit;planHash=$plan.planHash}
        pr=[pscustomobject]@{status='open';repository='example/pr-pilot';branch=$branch;base='develop';commit=$commit;number=17;url='https://github.com/example/pr-pilot/pull/17'}
        integration=$null;production=$null
        createdAt=$now;updatedAt=$now
    }
    $mutex = Enter-FactoryMutex $context.projectKey
    try { $state = Read-FactoryJson $context.statePath; $state.active = $true; $state.tasks = @($state.tasks) + @($task); Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }

    Build-FactoryTestExecutable -Path (Join-Path $PluginRoot 'tests/FakePrGh.cs') -OutputAssembly (Join-Path $fixture 'gh.exe')
    Build-FactoryTestExecutable -Path (Join-Path $PluginRoot 'tests/FakePrGit.cs') -OutputAssembly (Join-Path $fixture 'git.exe')
    $env:FACTORY_TEST_PR_REAL_GIT = (Get-Command git).Source
    $env:PATH = "$fixture;$savedPath"
    $env:FACTORY_TEST_PR_BARE_REMOTE = $remotePath
    $env:FACTORY_TEST_PR_GH_STATE = Join-Path $fixture 'development-pr.json'
    $env:FACTORY_TEST_PR_GH_RESPONSE = '{}'
    $developmentPull = [pscustomobject]@{
        number=17;state='open';merged=$false;merge_commit_sha=$null
        head=@{sha=$commit;ref=$branch;repo=@{full_name='example/pr-pilot'}}
        base=@{ref='develop';repo=@{full_name='example/pr-pilot'}}
    }
    $pipelineArgs = @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/integrate-pr-task.ps1'),
        '-Repository', $repository, '-TaskId', $taskId, '-PrAction', 'observe')
    $env:FACTORY_TEST_PR_GH_FIRST_RESPONSE = ''
    Write-FactoryJsonAtomic $env:FACTORY_TEST_PR_GH_STATE $developmentPull
    $stale = Invoke-FactoryNativeProcess pwsh $pipelineArgs -TimeoutSeconds 120
    $held = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId
    Assert-BlockedPromotion ($stale.exitCode -eq 0 -and
        ($stale.stdout | ConvertFrom-Json -DateKind String).status -eq 'pr-stale' -and
        $held.status -eq 'held' -and $null -eq $held.approval) "A changed development base with an unmerged PR did not hold: $($stale.output)"
    $mutex = Enter-FactoryMutex $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }

    # The first API snapshot predates the external merge. A Git ref lookup
    # already sees the merge, and a fresh PR lookup can confirm it.
    $env:FACTORY_TEST_PR_GH_FIRST_RESPONSE = $developmentPull | ConvertTo-Json -Compress -Depth 8
    $developmentPull.state = 'closed'; $developmentPull.merged = $true; $developmentPull.merge_commit_sha = $developmentMerge
    Write-FactoryJsonAtomic $env:FACTORY_TEST_PR_GH_STATE $developmentPull
    $env:FACTORY_TEST_PR_PROMOTION_STATE = Join-Path $fixture 'promotion-pr.json'
    $promotionPull = [pscustomobject]@{
        number=18;html_url='https://github.com/example/pr-pilot/pull/18';state='open';merged=$false;merge_commit_sha=$null;draft=$false
        mergeable=$true;mergeable_state='clean'
        head=@{sha=$developmentMerge;ref=$promotionBranch;repo=@{full_name='example/pr-pilot'}}
        base=@{ref='master';repo=@{full_name='example/pr-pilot'}}
    }
    $env:FACTORY_TEST_PR_PROMOTION_RESPONSE = $promotionPull | ConvertTo-Json -Compress -Depth 8
    $tickArgs = @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/factory-scheduler.ps1'),
        '-Action', 'tick', '-Repository', $repository)
    $external = Invoke-FactoryNativeProcess pwsh $tickArgs -TimeoutSeconds 120
    $state = Read-FactoryJson $context.statePath
    $integrated = Get-FactoryTask -State $state -TaskId $taskId
    $attention = Read-FactoryJson (Join-Path $context.projectData 'orchestrator-attention.json')
    $syncEdges = @($attention.events | Where-Object { $_.kind -eq 'sync-required' -and $_.taskId -eq $taskId })
    Assert-BlockedPromotion ($external.exitCode -eq 0 -and $integrated.status -eq 'production' -and
        $integrated.integration.mergeCommit -eq $developmentMerge -and $integrated.pr.status -eq 'merged' -and
        $integrated.approval.planHash -eq $plan.planHash -and -not $integrated.error -and $syncEdges.Count -eq 0) `
        "External development merge yielded task status '$($integrated.status)' and $($syncEdges.Count) sync-required edge(s): $($external.output)"

    $env:FACTORY_TEST_PR_CHECKS = '[{"name":"CI","bucket":"pending","state":"IN_PROGRESS","event":"pull_request"}]'
    $promotionRun = Invoke-FactoryNativeProcess pwsh $tickArgs -TimeoutSeconds 120
    $promoting = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId
    Assert-BlockedPromotion ($promotionRun.exitCode -eq 0 -and $promoting.status -eq 'production' -and
        @((ConvertFrom-Json -InputObject $promotionRun.stdout -DateKind String).errors).Count -eq 0 -and
        $promoting.production.prNumber -eq 18 -and $promoting.production.sourceCommit -eq $developmentMerge) `
        "External development merge did not open its exact promotion PR: $($promotionRun.output)"

    $env:FACTORY_TEST_PR_CHECKS = '[{"name":"CI","bucket":"fail","state":"FAILURE","event":"pull_request","link":""}]'
    $failed = Invoke-FactoryNativeProcess pwsh $pipelineArgs -TimeoutSeconds 120
    Assert-BlockedPromotion ($failed.exitCode -eq 0 -and
        ($failed.stdout | ConvertFrom-Json -DateKind String).status -eq 'blocked') "Promotion failure did not block: $($failed.output)"
    $stillOpen = Invoke-FactoryNativeProcess pwsh $pipelineArgs -TimeoutSeconds 120
    Assert-BlockedPromotion ($stillOpen.exitCode -eq 0 -and
        ($stillOpen.stdout | ConvertFrom-Json -DateKind String).status -eq 'pr-blocked' -and
        (Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId).status -eq 'blocked') "An unmerged blocked promotion was retried: $($stillOpen.output)"

    $promotionPull.state = 'closed'; $promotionPull.merged = $true; $promotionPull.merge_commit_sha = $developmentMerge
    Write-FactoryJsonAtomic $env:FACTORY_TEST_PR_PROMOTION_STATE $promotionPull
    $unreachable = Invoke-FactoryNativeProcess pwsh $pipelineArgs -TimeoutSeconds 120
    Assert-BlockedPromotion ($unreachable.exitCode -ne 0 -and
        (Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId).status -eq 'blocked') "A merged PR claim bypassed production ancestry: $($unreachable.output)"

    $null = Invoke-FixtureGit $repository @('checkout', 'master')
    $null = Invoke-FixtureGit $repository @('merge', '--no-ff', '--no-edit', $developmentMerge)
    $productionMerge = Invoke-FixtureGit $repository @('rev-parse', 'HEAD')
    $null = Invoke-FixtureGit $remotePath @('update-ref', 'refs/heads/master', $productionMerge)
    $null = Invoke-FixtureGit $repository @('update-ref', 'refs/remotes/origin/master', $productionMerge)
    $promotionPull.state = 'closed'; $promotionPull.merged = $true; $promotionPull.merge_commit_sha = $productionMerge
    Write-FactoryJsonAtomic $env:FACTORY_TEST_PR_PROMOTION_STATE $promotionPull
    $env:FACTORY_TEST_PR_MASTER_BASE = $base
    $env:FACTORY_TEST_PR_MASTER_HEAD = $productionMerge
    $env:FACTORY_TEST_PR_MASTER_BASE_STATUSES = @{total_count=1;statuses=@(@{context='Deploy';state='success';updated_at=$now;id=1})} | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_MASTER_HEAD_STATUSES = @{total_count=1;statuses=@(@{context='Deploy';state='success';updated_at=$now;id=2})} | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_MASTER_BASE_WORKFLOWS = '{"total_count":0,"workflow_runs":[]}'
    $env:FACTORY_TEST_PR_MASTER_HEAD_WORKFLOWS = '{"total_count":0,"workflow_runs":[]}'
    $tick = Invoke-FactoryNativeProcess pwsh $tickArgs -TimeoutSeconds 120
    $reconciled = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId
    Assert-BlockedPromotion ($tick.exitCode -eq 0 -and $reconciled.status -eq 'done' -and
        $reconciled.production.status -eq 'published' -and $reconciled.production.mergeCommit -eq $productionMerge -and
        $reconciled.production.verification.passedAt -and -not $reconciled.error) "Merged promotion remained blocked: $($tick.output)"
    Write-Output 'External development merge and blocked PR promotion reconciliation passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $env:PATH = $savedPath
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $previousClaudeCommand
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $previousSessionRegistry
    $env:GIT_CONFIG_GLOBAL = $savedGitGlobal
    $env:GIT_CONFIG_NOSYSTEM = $savedGitNoSystem
    $env:FACTORY_TEST_PR_REAL_GIT = $savedRealGit
    foreach ($name in $fakeNames) { [Environment]::SetEnvironmentVariable($name, $savedFake[$name]) }
    $resolved = [IO.Path]::GetFullPath($fixture)
    $prefix = Join-Path ([IO.Path]::GetTempPath()) 'factory-blocked-promotion-'
    if ($resolved.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
