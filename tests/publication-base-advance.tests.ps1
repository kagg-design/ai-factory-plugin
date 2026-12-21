#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'tests/test-executable.ps1')
$root = [IO.Directory]::CreateTempSubdirectory('factory-base-advance-').FullName
$repo = Join-Path $root 'repository'
$origin = Join-Path $root 'origin.git'
$peer = Join-Path $root 'peer'
$hooks = Join-Path $root 'hooks'
$fake = Join-Path $root 'claude-fake.exe'
$previousHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $root 'runtime'

function Assert-Advance([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
function Invoke-FixtureGit([string]$Directory) {
    $run = Invoke-FactoryNativeProcess git (@('-C',$Directory) + $args)
    if ($run.exitCode) { throw $run.output }
    return $run.stdout
}
function Get-FixtureTask([string]$Id) { Get-FactoryTask (Read-FactoryJson $context.statePath) $Id }
function Save-FixtureState($State) {
    $mutex = Enter-FactoryMutex $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $State }
    finally { Exit-FactoryMutex $mutex }
}
function Get-FixtureTip([string]$Branch = 'develop') { Invoke-FixtureGit $origin rev-parse "refs/heads/$Branch" }
function New-Advance([string]$Path, [string]$Branch = 'develop', [string]$RenameTo = '', [switch]$Pending) {
    $null = Invoke-FixtureGit $peer fetch origin $Branch
    $null = Invoke-FixtureGit $peer switch --detach FETCH_HEAD
    if ($RenameTo) { $null = Invoke-FixtureGit $peer mv $Path $RenameTo }
    else { [IO.File]::WriteAllText((Join-Path $peer $Path), [guid]::NewGuid().ToString()) }
    $null = Invoke-FixtureGit $peer add .
    $null = Invoke-FixtureGit $peer commit -m 'Concurrent change'
    $tip = Invoke-FixtureGit $peer rev-parse HEAD
    $target = if ($Pending) { "pending-$tip" } else { $Branch }
    $null = Invoke-FixtureGit $peer push origin "HEAD:refs/heads/$target"
    return $tip
}
function Set-FixturePushRace([string]$Branch, [string]$Pending) {
    # Git has already advertised the old tip when the hook runs. Advance the
    # actual bare ref once so receive-pack rejects the outdated expected SHA.
    $hook = Join-Path $hooks 'pre-push'
    $body = @'
#!/bin/sh
while read localref localsha remoteref remotetip
do
    if test "$remoteref" = "refs/heads/BRANCH" && test "$remotetip" != "NEXT"
    then
        git --git-dir="ORIGIN" update-ref "$remoteref" NEXT "$remotetip" || exit 1
        echo "$remotetip NEXT" >> "ORIGIN/BRANCH-race.log" || exit 1
    fi
done
'@
    $body = $body.Replace('ORIGIN',$origin.Replace('\','/')).Replace('NEXT',$Pending).Replace('BRANCH',$Branch)
    [IO.File]::WriteAllText($hook,$body.Replace([string][char]13,'') + [char]10,[Text.UTF8Encoding]::new($false))
    if (-not $IsWindows) { [IO.File]::SetUnixFileMode($hook,[IO.UnixFileMode]'UserRead,UserWrite,UserExecute') }
}
function New-ReviewedTask([string]$Id, [switch]$BeforeGo, [switch]$Release, [switch]$Rename) {
    $config.productionBranch = if ($Release) { 'release' } else { '' }
    Write-FactoryJsonAtomic $context.configPath $config
    $null = Invoke-FixtureGit $repo fetch origin develop
    $base = Invoke-FixtureGit $repo rev-parse FETCH_HEAD
    $branch = "factory-worker/$Id"
    $worker = Join-Path $context.worktreeRoot $Id
    $null = Invoke-FixtureGit $repo worktree add -b $branch $worker $base
    if ($Rename) {
        $null = Invoke-FixtureGit $worker mv 'old name.txt' "$Id.txt"
    } else {
        [IO.File]::WriteAllText((Join-Path $worker "$Id.txt"), "Reviewed task $Id")
    }
    $null = Invoke-FixtureGit $worker add .
    $null = Invoke-FixtureGit $worker commit -m "Review $Id"
    $sha = Invoke-FixtureGit $worker rev-parse HEAD
    $now = Get-FactoryUtcTimestamp
    $task = [pscustomobject]@{
        id=$Id; title="Publication $Id"; url=$null; source=$null; brief='Fixture'
        status='awaiting-review'; startMode='auto'; attempts=1; agentId=$null; backgroundSession=$null; publicationMode='direct'
        branch=$branch; worktree=$worker; commit=$sha; review=$null; approval=$null; plan=$null
        workerResult=@{ status='completed'; commit=$sha; branch=$branch; worktree=$worker; baseCommit=$base
            changedFiles=@("$Id.txt"); tests=@(@{command='git diff --check';status='passed';summary='Fixture'}); notes='Test' }
        error=$null; createdAt=$now; updatedAt=$now
    }
    $state = Read-FactoryJson $context.statePath
    $state.tasks = @($state.tasks) + @($task)
    Save-FixtureState $state
    $reviewPath = Join-Path $context.sessionsPath "$Id.review.json"
    # The check set already launches a fresh isolated PowerShell for each command.
    $probePath = (Join-Path $root 'probe.ps1').Replace("'", "''")
    $check = "& '$probePath' $Id"
    Write-FactoryJsonAtomic $reviewPath @{
        commit=$sha; verdict='approved'; summary='Reviewed'; riskNotes=@()
        humanCall=@{required=$true;reason='Fixture requires an operator decision.';categories=@('uncertain')
            plan='Publish after the operator GO.';risks=@('Fixture publication risk.');rollback='Revert the fixture commit.'}
        integrationTestCommands=@("$check integration")
        releaseTestCommands=$(if ($Release) { ,@("$check release") } else { ,@() })
    }
    $null = & (Join-Path $PluginRoot 'scripts/record-review.ps1') -Repository $repo -TaskId $Id -ReviewPath $reviewPath | ConvertFrom-Json -DateKind String
    if ($BeforeGo) { return Get-FixtureTask $Id }
    return Approve-FixtureTask $Id
}
function Approve-FixtureTask([string]$Id) {
    $null = & (Join-Path $PluginRoot 'scripts/task-action.ps1') -Repository $repo -TaskId $Id -Action go -ClaudeCommand $fake | ConvertFrom-Json -DateKind String
    $saved = Get-FixtureTask $Id
    Assert-Advance ($saved.approval.source -eq 'operator' -and $saved.review.humanCall.required) 'Missing operator GO.'
    return $saved
}
function Invoke-FixturePublication($Task, [string]$Failure = '') {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $run = Invoke-FactoryNativeProcess pwsh @('-NoProfile','-File',(Join-Path $PluginRoot 'scripts/integrate-task.ps1'),
        '-Repository',$repo,'-TaskId',$Task.id,'-ClaudeCommand',$fake)
    $saved = Get-FixtureTask $Task.id
    if ($Failure) {
        Assert-Advance ($run.exitCode -ne 0 -and $saved.status -eq 'awaiting-review' -and -not $saved.approval -and
            $saved.error -match $Failure) "$($Task.id) expected '$Failure', got $($saved.status) $($saved.error) $($run.output)"
        $contains = Invoke-FactoryNativeProcess git @('-C',$origin,'merge-base','--is-ancestor',$Task.commit,'develop')
        Assert-Advance ($contains.exitCode -ne 0) 'Failed publication pushed the task.'
    } else {
        Assert-Advance ($run.exitCode -eq 0 -and $saved.status -eq 'done' -and $saved.integration.status -eq 'published' -and
            $saved.integration.mergeCommit -ceq (Get-FixtureTip)) "$($Task.id) failed: $($run.output)"
        Assert-Advance ($saved.review.integrationPlan.planHash -ceq $Task.approval.planHash -and
            $saved.integration.approvedAt -ceq $Task.approval.approvedAt -and $saved.integration.taskCommit -ceq $Task.commit) 'Approval was replaced.'
    }
    Write-Host ('Publication {0} {1:N1}s' -f $Task.id,$clock.Elapsed.TotalSeconds)
    Write-Output $saved
}
try {
    $null = New-Item -ItemType Directory -Path $repo,$hooks
    Build-FactoryTestExecutable -Path (Join-Path $PluginRoot 'tests/FakeClaude.cs') -OutputAssembly $fake
    $null = Invoke-FixtureGit $repo init -b develop
    $null = Invoke-FixtureGit $repo config user.name Fixture
    $null = Invoke-FixtureGit $repo config user.email fixture@example.invalid
    $null = Invoke-FixtureGit $repo config commit.gpgsign false
    $null = Invoke-FixtureGit $repo config core.hooksPath $hooks
    [IO.File]::WriteAllText("$repo/old name.txt", 'rename me')
    $null = Invoke-FixtureGit $repo add .
    $null = Invoke-FixtureGit $repo commit -m initial
    $null = Invoke-FixtureGit $root init --bare -b develop $origin
    $null = Invoke-FixtureGit $repo remote add origin $origin
    $null = Invoke-FixtureGit $repo push -u origin develop
    $null = Invoke-FixtureGit $repo worktree add --detach $peer HEAD
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.developmentBranch = 'develop'
    $config.autoPushDevelopment = $true
    $config.autoPromoteToProduction = $true
    $config.productionMode = 'merge-develop'
    $config.allowUnrelatedDevelopCommitsToProduction = $true
    $config.repos = [pscustomobject]@{ exampleapp = [pscustomobject]@{ securityCommand = ''; securityPresentWhen = '' } }
    $config.nativeScheduler.enabled = $false
    $config.testLease.heartbeatSeconds = 1
    [IO.File]::WriteAllText("$root/probe.ps1", @'
param($Name,$Scope)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$base = git rev-parse 'HEAD^1'
[IO.File]::AppendAllText("$PSScriptRoot/$Name-$Scope.log", $base + [Environment]::NewLine)
if ($Scope -ne 'integration') { return }
if ($Name -eq 'fails' -and (Test-Path 'fail.txt')) { throw 'new base fails the approved check' }
if ($Name -eq 'moves' -and -not (Test-Path 'moves-base.txt')) {
    $tip = [IO.File]::ReadAllText("$PSScriptRoot/pending")
    git -C "$PSScriptRoot/origin.git" update-ref refs/heads/develop $tip $base
}
if ($Name -eq 'churn') {
    $tree = git rev-parse "$base^{tree}"
    $next = git -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit-tree $tree -p $base -m churn
    git -C "$PSScriptRoot/origin.git" fetch -q (Get-Location).Path $next
    git -C "$PSScriptRoot/origin.git" update-ref refs/heads/develop $next $base
}
'@)

    $task = New-ReviewedTask clean -BeforeGo
    $base = Get-FixtureTip
    $first = New-Advance one.txt
    $approved = Approve-FixtureTask clean
    $second = New-Advance two.txt
    # A pilot project can still have existing tasks pinned to direct publication.
    $config.publication.mode = 'pr'
    Write-FactoryJsonAtomic $context.configPath $config
    $saved = Invoke-FixturePublication $approved
    $config.publication.mode = 'direct'
    Write-FactoryJsonAtomic $context.configPath $config
    $advance = $saved.integration.baseAdvances[0]
    Assert-Advance ($advance.approvedBase -ceq $base -and $advance.actualBase -ceq $second -and
        $advance.approvalCarriedForward -and $advance.overlapChecked -and -not $advance.overlappingPaths.Count -and
        ($advance.commits -join ',') -ceq "$first,$second" -and $saved.review.integrationPlan.developmentBase -ceq $base -and
        (Get-Content "$root/clean-integration.log") -ceq $second) 'Clean advance audit or tested base mismatch.'
    $inspect = Invoke-FactoryNativeProcess pwsh @('-NoProfile','-File',"$PluginRoot/factory.ps1",'inspect','clean','-NoReconcile','-Repository',$repo)
    Assert-Advance ($inspect.exitCode -eq 0 -and $inspect.stdout.Contains($first) -and $inspect.stdout.Contains($second) -and
        $inspect.stdout.Contains('GO carried forward automatically')) "Inspect lost the advance: $($inspect.output)"
    Write-Output 'Clean advances before and after the operator GO, checks, audit and inspect passed.'

    $task = New-ReviewedTask overlap
    $null = New-Advance overlap.txt
    $null = Invoke-FixtureGit $peer rm overlap.txt
    $null = Invoke-FixtureGit $peer commit -m revert
    $null = Invoke-FixtureGit $peer push origin HEAD:refs/heads/develop
    $saved = Invoke-FixturePublication $task 'advance touches overlap.txt'
    Assert-Advance ($saved.integration.baseAdvances[0].commits.Count -eq 2) 'A reverted overlap was lost.'
    $task = New-ReviewedTask conflict
    $null = New-Advance conflict.txt
    $null = Invoke-FixturePublication $task 'conflict in conflict.txt'
    $task = New-ReviewedTask renamed -Rename
    $null = New-Advance 'old name.txt' -RenameTo 'other name.txt'
    $null = Invoke-FixturePublication $task 'advance touches old name.txt'
    $task = New-ReviewedTask rewritten
    $before = Get-FixtureTip
    $null = Invoke-FixtureGit $origin update-ref refs/heads/develop 'develop^' $before
    $null = Invoke-FixturePublication $task 'base rewritten'
    $null = Invoke-FixtureGit $origin update-ref refs/heads/develop $before
    Write-Output 'Reverted overlap, merge conflict, rename endpoints and rewritten base passed.'

    $task = New-ReviewedTask moves
    $next = New-Advance moves-base.txt -Pending
    [IO.File]::WriteAllText("$root/pending",$next)
    $saved = Invoke-FixturePublication $task
    Assert-Advance (@(Get-Content "$root/moves-integration.log").Count -eq 2 -and
        $saved.integration.baseCommit -ceq $next) 'A moving base did not rebuild the tested merge.'
    $task = New-ReviewedTask churn
    $saved = Invoke-FixturePublication $task 'limit of 3'
    Assert-Advance (@(Get-Content "$root/churn-integration.log").Count -eq 4 -and
        $saved.integration.baseAdvances.Count -eq 4) 'Repeated moves were not bounded.'
    $task = New-ReviewedTask fails
    $tip = New-Advance fail.txt
    $saved = Invoke-FixturePublication $task 'new base fails the approved check'
    Assert-Advance ((Get-FixtureTip) -ceq $tip -and $saved.integration.tests[0].status -eq 'failed') 'Failed checks published.'
    Write-Output 'Rebuild during checks, bounded churn and a failing check on the new base passed.'

    $task = New-ReviewedTask tampered
    $null = New-Advance innocent.txt
    $state = Read-FactoryJson $context.statePath
    Set-FactoryProperty (Get-FactoryTask $state tampered).review 'model' 'changed-after-go'
    Save-FixtureState $state
    $null = Invoke-FixturePublication $task 'review or reviewer changed'
    $null = Invoke-FixtureGit $repo fetch origin develop
    $null = Invoke-FixtureGit $repo push origin refs/remotes/origin/develop:refs/heads/release
    $task = New-ReviewedTask promote -Release
    $prod = New-Advance production.txt release
    $saved = Invoke-FixturePublication $task
    Assert-Advance ($saved.production.status -eq 'published' -and $saved.production.mergeCommit -ceq (Get-FixtureTip release) -and
        $saved.integration.baseAdvances[0].branch -ceq 'release' -and (Get-Content "$root/promote-release.log") -ceq $prod) 'Production advance lost.'
    $task = New-ReviewedTask blocked -Release
    $prod = New-Advance blocked.txt release
    $null = Invoke-FixturePublication $task 'advance touches blocked.txt'
    Assert-Advance ((Get-FixtureTip release) -ceq $prod) 'Production overlap was published.'
    Write-Output 'Reviewer binding and production advance checks passed.'

    $task = New-ReviewedTask pushrace
    $advertised = Get-FixtureTip
    $pending = New-Advance 'late development.txt' -Pending
    Set-FixturePushRace develop $pending
    $saved = Invoke-FixturePublication $task
    Assert-Advance ((Get-Content "$origin/develop-race.log" -Raw).Trim() -ceq "$advertised $pending") 'Expected one development ref race.'
    Assert-Advance ($saved.integration.baseCommit -ceq $pending -and
        @(Get-Content "$root/pushrace-integration.log").Count -eq 2) 'Development push rejection did not rebuild the candidate.'
    Remove-Item -LiteralPath (Join-Path $hooks 'pre-push')

    $task = New-ReviewedTask lateprod -Release
    $advertised = Get-FixtureTip release
    $pending = New-Advance 'late production.txt' release -Pending
    Set-FixturePushRace release $pending
    $saved = Invoke-FixturePublication $task
    Assert-Advance ((Get-Content "$origin/release-race.log" -Raw).Trim() -ceq "$advertised $pending") 'Expected one production ref race.'
    $runs = @(Get-Content "$root/lateprod-integration.log")
    Assert-Advance ($saved.production.baseCommit -ceq $pending -and $saved.production.attempts -eq 2 -and
        @(Get-Content "$root/lateprod-release.log").Count -eq 2 -and $runs.Count -eq 2 -and
        $runs[0] -ceq $runs[1] -and (Invoke-FixtureGit $origin rev-parse 'develop^1') -ceq $runs[0]) 'Late production race republished development or skipped checks.'
    Write-Output 'Development and production push rejection recovery passed.'
} finally {
    if ($null -eq $previousHome) { Remove-Item Env:CLAUDE_FACTORY_HOME -ErrorAction SilentlyContinue }
    else { $env:CLAUDE_FACTORY_HOME = $previousHome }
}
