#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/worker-event.ps1')
function Assert-Conflict { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Invoke-ConflictScript {
    param([string]$Name, [string[]]$Arguments = @())
    $run = Invoke-FactoryNativeProcess -Command pwsh -Arguments (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PluginRoot "scripts/$Name")) + $Arguments)
    if ($run.exitCode -ne 0) { throw "$Name failed: $($run.output)" }
    return ([string]$run.stdout).Trim() | ConvertFrom-Json -DateKind String
}
function Save-ConflictTask {
    param($Context, $Task)
    $state = Read-FactoryJson -Path $Context.statePath
    $state.tasks = @($Task)
    $mutex = Enter-FactoryMutex -ProjectKey $Context.projectKey
    try { Write-FactoryJsonAtomic -Path $Context.statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $mutex }
}
function Reconcile-Conflict {
    param($Repository, $Context)
    $run = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1'), '-Repository', $Repository, '-ClaudeCommand', 'missing-factory-claude-fixture')
    Assert-Conflict ($run.exitCode -eq 0) "Reconcile failed: $($run.output)"
    return (Read-FactoryJson -Path $Context.statePath).tasks[0]
}

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-rework-conflict-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixtureRoot 'repository'
$remote = Join-Path $fixtureRoot 'remote.git'
$savedHome = $env:CLAUDE_FACTORY_HOME
try {
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
    & git init -b develop $repository | Out-Null
    & git -C $repository config user.name 'Factory Fixture'
    & git -C $repository config user.email 'fixture@example.invalid'
    & git -C $repository config commit.gpgsign false
    Set-Content -LiteralPath (Join-Path $repository 'changed.txt') -Value 'B1'
    & git -C $repository add changed.txt
    & git -C $repository commit -m 'B1' | Out-Null
    $b1 = (& git -C $repository rev-parse HEAD).Trim()
    & git init --bare $remote | Out-Null
    & git -C $repository remote add origin $remote
    & git -C $repository push -u origin develop | Out-Null
    $context = Invoke-ConflictScript 'project-context.ps1' @('-Repository', $repository, '-Initialize')
    $worktree = Join-Path $context.worktreeRoot 'conflict-task'
    $branch = 'factory-worker/conflict-task'
    & git -C $repository worktree add -b $branch $worktree develop | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'old worker change'
    & git -C $worktree add changed.txt
    & git -C $worktree commit -m 'old worker task' | Out-Null
    $oldCommit = (& git -C $worktree rev-parse HEAD).Trim()
    $task = [pscustomobject]@{
        id = 'conflict-task'; title = 'Conflict recovery fixture'; brief = 'Recover a sync conflict'; status = 'awaiting-review'
        attempts = 1; branch = $branch; worktree = $worktree; commit = $oldCommit; publicationMode = 'direct'
        backgroundSession = [pscustomobject]@{ runtime = 'claude'; id = 'conflict-worker'; sessionId = 'conflict-session'; state = 'done' }
        workerResult = [pscustomobject]@{ status = 'completed'; taskId = 'conflict-task'; branch = $branch; worktree = $worktree; commit = $oldCommit; changedFiles = @('changed.txt'); tests = @() }
        review = [pscustomobject]@{ verdict = 'approved'; commit = $oldCommit }
        approval = [pscustomobject]@{ commit = $oldCommit }
    }
    Save-ConflictTask $context $task
    Set-Content -LiteralPath (Join-Path $repository 'changed.txt') -Value 'B2'
    & git -C $repository add changed.txt
    & git -C $repository commit -m 'B2' | Out-Null
    & git -C $repository push origin develop | Out-Null
    $b2 = (& git -C $repository rev-parse HEAD).Trim()
    # A worker may have appended a commit since its last recorded result.
    # A conflicted prepare must still record the development base for rework.
    $task.status = 'running'
    $task.backgroundSession.state = 'working'
    Save-ConflictTask $context $task
    Set-Content -LiteralPath (Join-Path $worktree 'worker-progress.txt') -Value 'new worker change'
    & git -C $worktree add worker-progress.txt
    & git -C $worktree commit -m 'worker progress before sync' | Out-Null
    $workerLease = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', 'conflict-task', '-Phase', 'verify', '-OwnerPid', [string]$PID, '-NoHeartbeat')
    try {
        $workerPrepare = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PluginRoot 'scripts/sync-task.ps1'), '-Repository', $repository, '-TaskId', 'conflict-task', '-Action', 'prepare', '-LeaseToken', [string]$workerLease.token)
        Assert-Conflict ($workerPrepare.exitCode -ne 0 -and $workerPrepare.output -match 'Conflicts: changed.txt') 'Worker-side prepare did not encounter the expected conflict.'
    } finally {
        $null = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', [string]$workerLease.token)
    }
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    $workerConflict = Get-FactoryNestedValue -Target $task -Name 'syncConflict'
    Assert-Conflict ($null -ne $workerConflict -and [string]$workerConflict.baseCommit -eq $b2) 'Worker-side prepare lost the conflict when HEAD differed from the recorded task commit.'
    & git -C $worktree reset --hard $oldCommit | Out-Null
    $task.status = 'awaiting-review'
    $task.backgroundSession.state = 'done'
    Set-FactoryProperty $task 'syncConflict' $null
    Save-ConflictTask $context $task
    $lease = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', 'conflict-task', '-Phase', 'review', '-OwnerPid', [string]$PID, '-NoHeartbeat')
    try {
        $prepare = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PluginRoot 'scripts/sync-task.ps1'), '-Repository', $repository, '-TaskId', 'conflict-task', '-Action', 'prepare', '-LeaseToken', [string]$lease.token)
        Assert-Conflict ($prepare.exitCode -ne 0 -and $prepare.output -match 'Conflicts: changed.txt') 'Sync did not produce a recorded conflict.'
    } finally {
        $null = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', [string]$lease.token)
    }
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Conflict ([string]$task.syncConflict.baseCommit -eq $b2) 'Conflict did not record B2.'
    $conflictedTask = $task | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    # A blocked question replaces workerResult even though task.commit still
    # identifies the earlier task series. The worker may also have committed
    # more work before the conflicted prepare and blocked result.
    & git -C $repository update-ref refs/remotes/origin/develop $b2
    & git -C $worktree reset --hard $oldCommit | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'retained-extra.txt') -Value 'work before blocked question'
    & git -C $worktree add retained-extra.txt
    & git -C $worktree commit -m 'work before blocked question' | Out-Null
    $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.status = 'running'
    $task.backgroundSession.sessionId = 'blocked-before-rework'
    $task.backgroundSession.state = 'working'
    Save-ConflictTask $context $task
    $blockedResult = [pscustomobject]@{ taskId = 'conflict-task'; status = 'blocked'; commit = ''; blockingReason = 'How should the conflict be resolved?' }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'blocked-before-rework' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($blockedResult | ConvertTo-Json -Depth 10))
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'blocked' -and -not [string]$task.workerResult.commit -and
        $null -eq $task.workerResult.PSObject.Properties['changedFiles']) "Blocked question did not replace the retained worker result: status=$($task.status), error=$($task.error), result=$($task.workerResult | ConvertTo-Json -Compress -Depth 5)"
    Start-Sleep -Seconds 2 # Git reflog timestamps have one-second precision.
    $task.status = 'running'
    $task.reworkRequestedAt = [DateTime]::UtcNow.ToString('o')
    $task.backgroundSession.sessionId = 'blocked-rebuild'
    $task.backgroundSession.state = 'working'
    Save-ConflictTask $context $task
    $blockedReworkTask = $task | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    & git -C $worktree reset --hard $b2 | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'rebuilt task change'
    Set-Content -LiteralPath (Join-Path $worktree 'retained-extra.txt') -Value 'rebuilt extra work'
    & git -C $worktree add changed.txt retained-extra.txt
    & git -C $worktree commit -m 'blocked result rebuild' | Out-Null
    $blockedReplacement = (& git -C $worktree rev-parse HEAD).Trim()
    $blockedRebuildResult = [pscustomobject]@{ taskId = 'conflict-task'; status = 'completed'; branch = $branch; worktree = $worktree; commit = $blockedReplacement; tests = @() }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'blocked-rebuild' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($blockedRebuildResult | ConvertTo-Json -Depth 10))
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $blockedReplacement) "Blocked-result rebuild was rejected: $($task.error)"
    $blockedEvent = Read-FactoryJson -Path (Join-Path (Join-Path $context.eventsPath 'conflict-task') 'latest-result.json')
    $task = $blockedReworkTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.status = 'failed'
    $task.backgroundSession.state = 'done'
    Set-FactoryProperty $task 'resultRecordedAt' ([string]$blockedEvent.capturedAt)
    Set-FactoryProperty $task 'error' 'Worker commit series is invalid: Conflict recovery dropped a task-changed file.'
    Save-ConflictTask $context $task
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $blockedReplacement) "Previously failed blocked-result rebuild was not recovered: $($task.error)"

    $task = $blockedReworkTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.reworkRequestedAt = [DateTime]::UtcNow.ToString('o')
    $task.backgroundSession.sessionId = 'blocked-dropped-file'
    Save-ConflictTask $context $task
    & git -C $worktree reset --hard $b2 | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'rebuilt without extra work'
    & git -C $worktree add changed.txt
    & git -C $worktree commit -m 'blocked rebuild dropped file' | Out-Null
    $droppedCommit = (& git -C $worktree rev-parse HEAD).Trim()
    $droppedResult = [pscustomobject]@{ taskId = 'conflict-task'; status = 'completed'; branch = $branch; worktree = $worktree; commit = $droppedCommit; tests = @() }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'blocked-dropped-file' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($droppedResult | ConvertTo-Json -Depth 10))
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'failed' -and [string]$task.error -match 'dropped a task-changed file') "Blocked-result rebuild that dropped a file was accepted: $($task.error)"
    Write-Output 'Blocked-result conflict recovery and dropped-file regression passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $resolvedRoot = [IO.Path]::GetFullPath($fixtureRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    if ($resolvedRoot.StartsWith($tempRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedRoot) -like 'factory-rework-conflict-*') {
        Remove-Item -LiteralPath $resolvedRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
