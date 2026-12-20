#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot), [switch]$IncidentOnly, [switch]$BaseRenameOnly)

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
function Invoke-ConflictGuard([string]$Command) {
    $hook = @{ cwd = $worktree; tool_name = 'Bash'; tool_input = @{ command = $Command } } | ConvertTo-Json -Compress
    $response = $hook | & (Get-FactoryPowerShellCommand) -NoProfile -File (Join-Path $PluginRoot 'scripts/worker-git-guard.ps1') 2>&1
    return [pscustomobject]@{ exitCode = $LASTEXITCODE; message = $response -join "`n" }
}
function Invoke-ConflictProxy([string[]]$Arguments) {
    return Invoke-FactoryNativeProcess pwsh (@('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/codex-git-proxy.ps1')) + $Arguments) `
        -WorkingDirectory $worktree -Environment @{
            CLAUDE_FACTORY_WORKTREE = $worktree; CLAUDE_FACTORY_REAL_GIT = $realGit; CLAUDE_FACTORY_TASK_ID = 'conflict-task'
        }
}
function Update-ConflictRemote {
    & git -C $repository bundle create $remote refs/heads/develop
    Assert-Conflict ($LASTEXITCODE -eq 0) 'Could not update the local development bundle.'
    & git -C $repository fetch origin develop 2>&1 | Out-Null
    Assert-Conflict ($LASTEXITCODE -eq 0) 'Could not fetch the local development bundle.'
}

function Test-ResumedWorkerConflict {
    param($Task, $Lease, $Base, $Tip)

    . (Join-Path $PluginRoot 'tests/test-executable.ps1')
    $claude = Join-Path $fixtureRoot 'fixture-claude.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PluginRoot 'tests/FakeClaude.cs') -OutputAssembly $claude
    $registry = Join-Path $fixtureRoot 'sessions.tsv'
    $waiting = $Task | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $waiting.attempts = 2
    $waiting.review = $waiting.approval = $null
    $waiting.status = $waiting.backgroundSession.state = 'blocked'
    $now = [DateTime]::UtcNow
    $waiting.reworkRequestedAt = $now.AddMinutes(-45).ToString('o')
    Set-FactoryProperty $waiting.backgroundSession 'startedAt' $now.AddMinutes(-44).ToString('o')
    Set-FactoryProperty $waiting.backgroundSession 'lastActivityAt' $now.AddMinutes(-40).ToString('o')
    $reason = 'Worker session remained blocked for at least 31 minute(s). Waiting for: tool'
    Set-FactoryProperty $waiting 'holdReason' $reason
    Set-FactoryProperty $waiting 'error' $reason
    Set-FactoryProperty $waiting 'inSessionWaiting' ([pscustomobject]@{
        sessionId = 'conflict-session'; backgroundId = 'conflict-worker'; attempt = 2
        kind = 'blocked-timeout'; capturedAt = $now.AddMinutes(-1).ToString('o')
    })
    $reply = Publish-FactoryWorkerReply $context $waiting 'conflict-session' -Source UserPromptExpansion -CommandName factory -Prompt '/factory continue'
    $syncArgs = @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/sync-task.ps1'), '-Repository', $repository,
        '-TaskId', $waiting.id, '-Action', 'prepare', '-LeaseToken', $Lease.token)
    foreach ($case in @('replacement-session', 'still-blocked', 'working')) {
        $sessionId = if ($case -eq 'replacement-session') { $case } else { 'conflict-session' }
        $rowState = if ($case -eq 'still-blocked') { 'blocked' } else { 'working' }
        Save-ConflictTask $context $waiting
        Set-Content $registry "launch`tconflict-worker`t$worktree`tworker`tworking`tconflict-session"
        $marker = Join-Path $fixtureRoot "$case.unlocked"
        $environment = @{
            CLAUDE_FACTORY_CLAUDE_COMMAND = $claude; CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $registry
            CLAUDE_FACTORY_TEST_SYNC_DELAY_MARKER = $marker; CLAUDE_FACTORY_TEST_SYNC_DELAY_MILLISECONDS = '3000'
            CLAUDE_FACTORY_TASK_ID = $waiting.id; CLAUDE_FACTORY_WORKTREE = $worktree
        }
        $job = Start-ThreadJob {
            . (Join-Path $using:PluginRoot 'scripts/factory-common.ps1')
            Invoke-FactoryNativeProcess pwsh $using:syncArgs -WorkingDirectory $using:worktree -Environment $using:environment -TimeoutSeconds 60
        }
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(30)
            while (-not (Test-Path $marker) -and [DateTime]::UtcNow -lt $deadline -and $job.State -in @('NotStarted', 'Running')) {
                Start-Sleep -Milliseconds 50
            }
            Assert-Conflict (Test-Path $marker) 'Prepare did not reach the unlocked Git phase.'
            $resumed = (Read-FactoryJson $context.statePath).tasks[0]
            Assert-Conflict ($resumed.status -eq 'running' -and $resumed.inSessionReply.messageId -ceq $reply.messageId) 'Prepare did not consume the continuation.'

            # Simulate a concurrent detector timeout during Git. Only a fresh
            # working row for the original session can clear it.
            $resumed.status = $resumed.backgroundSession.state = 'blocked'
            $resumed.holdReason = $resumed.error = $reason
            $resumed.backgroundSession.sessionId = $sessionId
            $resumed.inSessionWaiting = [pscustomobject]@{
                sessionId = $sessionId; backgroundId = 'conflict-worker'; attempt = 2
                kind = 'blocked-timeout'; capturedAt = Get-FactoryUtcTimestamp
            }
            Set-Content $registry "launch`tconflict-worker`t$worktree`tworker`t$rowState`t$sessionId"
            Save-ConflictTask $context $resumed
        } finally {
            $run = Receive-Job $job -Wait -AutoRemoveJob -ErrorAction Stop
        }
        $after = (Read-FactoryJson $context.statePath).tasks[0]
        $conflict = Get-FactoryNestedValue $after 'syncConflict'
        Assert-Conflict ($run.exitCode -ne 0 -and $run.output -match 'Conflicts: changed.txt' -and
            (& git -C $worktree rev-parse HEAD).Trim() -ceq $Tip -and -not (& git -C $worktree status --porcelain)) "Expected an aborted conflict: $($run.output)"
        if ($case -ne 'working') {
            Assert-Conflict ($after.status -eq 'blocked' -and -not $conflict -and $run.output -notmatch 'git reset --hard') "Sync authorized recovery for $case."
            continue
        }
        Assert-Conflict ($after.status -eq 'running' -and $after.backgroundSession.state -eq 'working' -and
            $after.inSessionReply.messageId -ceq $reply.messageId -and $after.workerResult.commit -ceq $Task.commit -and
            $conflict -and $conflict.retainedCommit -ceq $Task.commit -and $conflict.unrecordedHead -ceq $Tip -and
            $conflict.baseCommit -ceq $Base -and $conflict.conflicts -ccontains 'changed.txt' -and
            $run.output.Contains("git reset --hard $Base")) "Resumed worker lost sync recovery: $($run.output)"
        Assert-Conflict ($resumed.backgroundSession.lastActivityAt -ceq $reply.capturedAt) 'Detector activity still predates the verified continuation.'
        Assert-Conflict ((Invoke-ConflictGuard "git reset --hard $Base").exitCode -eq 0) 'Guard refused the resumed worker recovery.'
    }
}

function Test-ConflictRecoveryAcrossBaseRename {
    $fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-rework-base-rename-' + [Guid]::NewGuid().ToString('N'))
    $repository = Join-Path $fixtureRoot 'repository'
    $savedHome = $env:CLAUDE_FACTORY_HOME
    $PSNativeCommandUseErrorActionPreference = $true
    try {
        $env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'fixture-home'
        & git init -b develop $repository | Out-Null
        & git -C $repository config user.name 'Factory Fixture'
        & git -C $repository config user.email 'fixture@example.invalid'
        & git -C $repository config commit.gpgsign false
        Set-Content -LiteralPath (Join-Path $repository 'old.txt') -Value 'base content'
        Set-Content -LiteralPath (Join-Path $repository 'overlap.txt') -Value 'base conflict file'
        & git -C $repository add old.txt overlap.txt
        & git -C $repository commit -m 'initial base' | Out-Null
        $oldBase = (& git -C $repository rev-parse HEAD).Trim()

        $context = Invoke-ConflictScript 'project-context.ps1' @('-Repository', $repository, '-Initialize')
        $worktree = Join-Path $context.worktreeRoot 'base-rename'
        $branch = 'factory-worker/base-rename'
        & git -C $repository worktree add -b $branch $worktree $oldBase | Out-Null
        Set-Content -LiteralPath (Join-Path $worktree 'old.txt') -Value 'retained task content'
        Set-Content -LiteralPath (Join-Path $worktree 'overlap.txt') -Value 'task conflict side'
        & git -C $worktree commit -am 'retained task change' | Out-Null
        $retained = (& git -C $worktree rev-parse HEAD).Trim()

        & git -C $repository mv old.txt renamed.txt
        Set-Content -LiteralPath (Join-Path $repository 'overlap.txt') -Value 'development conflict side'
        & git -C $repository add overlap.txt
        & git -C $repository commit -m 'development renames a file and changes the conflict file' | Out-Null
        $newBase = (& git -C $repository rev-parse HEAD).Trim()
        & git -C $repository update-ref refs/remotes/origin/develop $newBase
        Assert-Conflict (Test-FactoryReworkBaseConflict -Worktree $worktree -RetainedCommit $retained -BaseCommit $newBase) 'Base rename fixture does not exercise conflict recovery.'

        foreach ($preserveEdit in @($true, $false)) {
            & git -C $worktree reset --hard $newBase | Out-Null
            Set-Content -LiteralPath (Join-Path $worktree 'overlap.txt') -Value 'resolved task conflict'
            if ($preserveEdit) {
                Set-Content -LiteralPath (Join-Path $worktree 'renamed.txt') -Value 'retained task content'
            }
            & git -C $worktree commit -am 'resolve retained task on new base' | Out-Null
            $head = (& git -C $worktree rev-parse HEAD).Trim()
            $task = [pscustomobject]@{
                id = 'base-rename'; title = 'Base rename fixture'; brief = 'Recover a rework after a base rename'
                branch = $branch; worktree = $worktree; commit = $retained; publicationMode = 'direct'; attempts = 1
                status = 'running'; reworkRequestedAt = Get-FactoryUtcTimestamp
                backgroundSession = [pscustomobject]@{
                    runtime = 'claude'; id = 'base-rename-worker'; sessionId = "base-rename-$preserveEdit"; state = 'working'
                }
                workerResult = [pscustomobject]@{
                    status = 'completed'; commit = $retained; baseCommit = $oldBase; changedFiles = @('old.txt', 'overlap.txt')
                }
            }
            Save-ConflictTask $context $task
            $result = [pscustomobject]@{ taskId = $task.id; status = 'completed'; branch = $branch; worktree = $worktree; commit = $head; tests = @() }
            $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId $task.backgroundSession.sessionId -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
            $reconciled = Reconcile-Conflict $repository $context
            if ($preserveEdit) {
                Assert-Conflict ($reconciled.status -eq 'awaiting-review' -and $reconciled.commit -ceq $head -and
                    $reconciled.workerResult.changedFiles -ccontains 'renamed.txt') "Rework that edited the base rename destination was rejected: $($reconciled.error)"

                # Recheck the same result if the previous reconciliation already rejected it.
                $task.status = 'failed'
                $task.backgroundSession.state = 'done'
                Set-FactoryProperty $task 'error' 'Worker commit series is invalid: Conflict recovery dropped a task-changed file.'
                Set-FactoryProperty $task 'resultRecordedAt' $reconciled.resultRecordedAt
                Set-FactoryProperty $task 'conflictRecoveryCheckedAt' (Get-FactoryUtcTimestamp)
                Set-FactoryProperty $task 'conflictRecoveryCheckVersion' 'same-rework-conflicts-v4'
                Save-ConflictTask $context $task
                $rechecked = Reconcile-Conflict $repository $context
                Assert-Conflict ($rechecked.status -eq 'awaiting-review' -and $rechecked.commit -ceq $head -and
                    $rechecked.conflictRecoveryCheckVersion -ceq 'same-rework-conflicts-v7') "Previously rejected base rename was not recovered: $($rechecked.error)"
            } else {
                Assert-Conflict ($reconciled.status -eq 'failed' -and $reconciled.commit -ceq $retained -and
                    $reconciled.error -match 'dropped a task-changed file') "Rework that omitted the destination edit was not rejected as a dropped file: $($reconciled.error)"
            }
        }
        Write-Output 'Conflict recovery across a base rename passed.'
    } finally {
        $env:CLAUDE_FACTORY_HOME = $savedHome
        $resolvedRoot = [IO.Path]::GetFullPath($fixtureRoot)
        $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
        if ($resolvedRoot.StartsWith($tempRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
            [IO.Path]::GetFileName($resolvedRoot) -like 'factory-rework-base-rename-*') {
            Remove-Item -LiteralPath $resolvedRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Test-ConflictRecoveryAcrossBaseRename
if ($BaseRenameOnly) { return }

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-rework-conflict-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixtureRoot 'repository'
$remote = Join-Path $fixtureRoot 'remote.bundle'
$savedHome = $env:CLAUDE_FACTORY_HOME
try {
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
    & git init -b develop $repository | Out-Null
    & git -C $repository config user.name 'Factory Fixture'
    & git -C $repository config user.email 'fixture@example.invalid'
    & git -C $repository config commit.gpgsign false
    & git -C $repository config core.editor ':'
    $realGit = (Get-Command git -CommandType Application | Select-Object -First 1).Source
    Set-Content -LiteralPath (Join-Path $repository 'changed.txt') -Value 'B1'
    & git -C $repository add changed.txt
    & git -C $repository commit -m 'B1' | Out-Null
    $b1 = (& git -C $repository rev-parse HEAD).Trim()
    & git -C $repository remote add origin $remote
    Update-ConflictRemote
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
    Set-Content -LiteralPath (Join-Path $repository 'base-only.txt') -Value 'new develop file'
    & git -C $repository add changed.txt base-only.txt
    & git -C $repository commit -m 'B2' | Out-Null
    Update-ConflictRemote
    $b2 = (& git -C $repository rev-parse HEAD).Trim()
    # A worker may have appended a commit since its last recorded result.
    # A conflicted prepare must still record the development base for rework.
    $task.status = 'running'
    $task.backgroundSession.state = 'working'
    Set-FactoryProperty $task 'reworkRequestedAt' (Get-FactoryUtcTimestamp)
    Save-ConflictTask $context $task
    Assert-Conflict ((Invoke-ConflictGuard "git reset --hard $b2").exitCode -eq 2) 'The guard allowed a hard reset without a conflict.'
    Assert-Conflict ((Invoke-ConflictProxy @('cherry-pick', $oldCommit)).exitCode -eq 2) 'The Codex proxy allowed cherry-pick without a conflict.'
    Set-Content -LiteralPath (Join-Path $worktree 'worker-progress.txt') -Value 'new worker change'
    & git -C $worktree add worker-progress.txt
    & git -C $worktree commit -m 'worker progress before sync' | Out-Null
    $progress = (& git -C $worktree rev-parse HEAD).Trim()
    $workerLease = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', 'conflict-task', '-Phase', 'verify', '-OwnerPid', [string]$PID, '-NoHeartbeat')
    try {
        Test-ResumedWorkerConflict $task $workerLease $b2 $progress
        Save-ConflictTask $context $task
        $workerPrepare = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PluginRoot 'scripts/sync-task.ps1'), '-Repository', $repository, '-TaskId', 'conflict-task', '-Action', 'prepare', '-LeaseToken', [string]$workerLease.token)
        Assert-Conflict ($workerPrepare.exitCode -ne 0 -and $workerPrepare.output -match 'Conflicts: changed.txt') 'Worker-side prepare did not encounter the expected conflict.'
    } finally {
        $null = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', [string]$workerLease.token)
    }
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    $workerConflict = Get-FactoryNestedValue -Target $task -Name 'syncConflict'
    Assert-Conflict ($null -ne $workerConflict -and [string]$workerConflict.baseCommit -eq $b2) 'Worker-side prepare lost the conflict when HEAD differed from the recorded task commit.'
    Assert-Conflict ($workerPrepare.output -match "git reset --hard[\s|]+$b2") "Worker-side prepare omitted the exact recovery command: $($workerPrepare.output)"

    foreach ($target in @($b1, $progress, 'origin/develop', $b2.Substring(0, 12))) {
        Assert-Conflict ((Invoke-ConflictGuard "git reset --hard $target").exitCode -eq 2) "The guard allowed hard reset to '$target'."
    }
    Assert-Conflict ((Invoke-ConflictGuard "git reset --hard $b2 && git status").exitCode -eq 2) 'The guard allowed a compound hard reset command.'
    Assert-Conflict ((Invoke-ConflictProxy @('reset', '--hard', 'origin/develop')).exitCode -eq 2) 'The Codex proxy allowed a named reset target.'
    Assert-Conflict ((Invoke-ConflictProxy @('cherry-pick', $oldCommit)).exitCode -eq 2) 'The Codex proxy allowed cherry-pick before the reset.'
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'dirty tracked work'
    Assert-Conflict ((Invoke-ConflictGuard "git reset --hard $b2").message -match 'requires a clean worker worktree') 'The guard allowed a hard reset with tracked changes.'
    & git -C $worktree restore changed.txt
    Set-Content -LiteralPath (Join-Path $worktree 'base-only.txt') -Value 'untracked work'
    Assert-Conflict ((Invoke-ConflictProxy @('reset', '--hard', $b2)).stderr -match 'requires a clean worker worktree') 'The Codex proxy allowed a hard reset with untracked changes.'
    Remove-Item -LiteralPath (Join-Path $worktree 'base-only.txt')
    & git -C $repository update-ref refs/remotes/origin/develop $b1
    Assert-Conflict ((Invoke-ConflictGuard "git reset --hard $b2").message -match 'no longer the current development tip') 'The guard allowed a hard reset to a stale conflict base.'
    & git -C $repository update-ref refs/remotes/origin/develop $b2
    Assert-Conflict ((& git -C $worktree rev-parse HEAD).Trim() -ceq $progress) 'A denied reset changed the task tip.'
    $guard = Invoke-ConflictGuard "git reset --hard $b2"
    Assert-Conflict ($guard.exitCode -eq 0) "The Claude guard rejected the exact conflict base: $($guard.message)"

    & git -C $worktree branch conflict-backup $progress
    $reset = Invoke-ConflictProxy @('reset', '--hard', $b2)
    Assert-Conflict ($reset.exitCode -eq 0 -and (& git -C $worktree rev-parse HEAD).Trim() -ceq $b2) "The Codex proxy did not reset to the base: $($reset.output)"
    $pick = Invoke-ConflictProxy @('cherry-pick', $oldCommit)
    Assert-Conflict ($pick.exitCode -eq 1 -and $pick.output -match 'CONFLICT') "Cherry-pick did not reach the expected conflict: $($pick.output)"
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'B2 with worker behavior'
    & git -C $worktree add changed.txt
    $pick = Invoke-ConflictProxy @('cherry-pick', '--continue')
    Assert-Conflict ($pick.exitCode -eq 0) "Cherry-pick continuation failed: $($pick.output)"
    $pick = Invoke-ConflictProxy @('cherry-pick', $progress)
    Assert-Conflict ($pick.exitCode -eq 0) "Replaying the worker's later commit failed: $($pick.output)"
    $head = (& git -C $worktree rev-parse HEAD).Trim()
    $result = [pscustomobject]@{ taskId = $task.id; status = 'completed'; branch = $branch; worktree = $worktree; commit = $head; tests = @() }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'conflict-session' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
    $sameRework = Reconcile-Conflict $repository $context
    Assert-Conflict ($sameRework.status -eq 'awaiting-review' -and $sameRework.commit -ceq $head -and $null -eq $sameRework.syncConflict) "Replacement from the same rework was rejected: $($sameRework.error)"

    # The same worker can reach rework without having submitted any accepted result.
    & git -C $worktree reset --hard $progress | Out-Null
    $unrecorded = $task | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $unrecorded.commit = $null
    $unrecorded.workerResult = $null
    $unrecorded.review = $null
    $unrecorded.approval = $null
    $unrecorded.syncConflict = $null
    $unrecorded.backgroundSession.sessionId = 'unrecorded-conflict'
    Save-ConflictTask $context $unrecorded
    Assert-Conflict ((Invoke-ConflictGuard "git reset --hard $b2").exitCode -eq 2) 'The guard allowed an unrecorded task to reset without a conflict.'
    $lease = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', $unrecorded.id, '-Phase', 'verify', '-OwnerPid', [string]$PID, '-NoHeartbeat')
    try {
        $prepare = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/sync-task.ps1'), '-Repository', $repository, '-TaskId', $unrecorded.id, '-Action', 'prepare', '-LeaseToken', [string]$lease.token)
        Assert-Conflict ($prepare.exitCode -ne 0 -and $prepare.output -match 'Conflicts: changed.txt') "Unrecorded task did not hit the expected conflict: $($prepare.output)"
        Assert-Conflict ($prepare.output -match "git reset --hard[\s|]+$b2") "Unrecorded task did not get the exact recovery command: $($prepare.output)"
    } finally {
        $null = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', [string]$lease.token)
    }
    $unrecorded = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Conflict ($null -eq $unrecorded.commit -and $null -eq $unrecorded.workerResult -and
        (& git -C $worktree rev-parse HEAD).Trim() -ceq $progress) 'Conflicted prepare must leave the original tip and unvalidated task intact.'
    $guard = Invoke-ConflictGuard "git reset --hard $b2"
    Assert-Conflict ($guard.exitCode -eq 0) "The Claude guard rejected the recovery reset for an unrecorded task: $($guard.message)"
    $reset = Invoke-ConflictProxy @('reset', '--hard', $b2)
    Assert-Conflict ($reset.exitCode -eq 0 -and (& git -C $worktree rev-parse HEAD).Trim() -ceq $b2) "The Codex proxy rejected the recovery reset for an unrecorded task: $($reset.output)"
    $pick = Invoke-ConflictProxy @('cherry-pick', $oldCommit)
    Assert-Conflict ($pick.exitCode -eq 1 -and $pick.output -match 'CONFLICT') "Unrecorded cherry-pick did not reach the expected conflict: $($pick.output)"
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'B2 with unrecorded worker behavior'
    & git -C $worktree add changed.txt
    $pick = Invoke-ConflictProxy @('cherry-pick', '--continue')
    Assert-Conflict ($pick.exitCode -eq 0) "Unrecorded cherry-pick continuation failed: $($pick.output)"
    $partialReplay = (& git -C $worktree rev-parse HEAD).Trim()
    $pick = Invoke-ConflictProxy @('cherry-pick', $progress)
    Assert-Conflict ($pick.exitCode -eq 0) "Unrecorded task's later commit could not be replayed: $($pick.output)"
    $fullReplay = (& git -C $worktree rev-parse HEAD).Trim()

    # Resolve the recorded conflict entirely to B2, replaying only the
    # independent worker-progress.txt commit from the unrecorded series.
    & git -C $worktree reset --hard $b2 | Out-Null
    & git -C $worktree cherry-pick $progress | Out-Null
    Assert-Conflict ($LASTEXITCODE -eq 0) 'Could not replay the independent worker change.'
    $baseReplay = (& git -C $worktree rev-parse HEAD).Trim()
    foreach ($replacement in @($fullReplay, $partialReplay, $baseReplay)) {
        & git -C $worktree reset --hard $replacement | Out-Null
        $unrecorded.backgroundSession.sessionId = "unrecorded-result-$replacement"
        Save-ConflictTask $context $unrecorded
        $result = [pscustomobject]@{
            taskId = $unrecorded.id; status = 'completed'; branch = $branch; worktree = $worktree
            commit = $replacement; tests = @(); conflictsResolvedToBase = @('bogus.txt')
        }
        $null = Publish-FactoryWorkerEvent -Context $context -Task $unrecorded -SessionId $unrecorded.backgroundSession.sessionId -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
        $reconciled = Reconcile-Conflict $repository $context
        if ($replacement -ceq $fullReplay) {
            Assert-Conflict ($reconciled.status -eq 'awaiting-review' -and $reconciled.commit -ceq $fullReplay -and
                $reconciled.workerResult.baseCommit -ceq $b2 -and $null -eq $reconciled.syncConflict -and
                $reconciled.workerResult.changedFiles -ccontains 'worker-progress.txt' -and
                -not (Get-FactoryNestedValue $reconciled.workerResult 'conflictsResolvedToBase')) "Invalid full replay result: $($reconciled.error)"
        } elseif ($replacement -ceq $baseReplay) {
            Assert-Conflict ($reconciled.status -eq 'awaiting-review' -and $reconciled.commit -ceq $baseReplay -and
                $null -eq $reconciled.syncConflict -and ($reconciled.workerResult.changedFiles -join ',') -ceq 'worker-progress.txt' -and
                ($reconciled.workerResult.conflictsResolvedToBase -join ',') -ceq 'changed.txt') "Base-side replay was rejected or misreported: $($reconciled.error)"

            # A terminal task may already have consumed its one recheck under v5.
            $failed = $unrecorded | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
            $failed.status = 'failed'
            $failed.backgroundSession.state = 'done'
            Set-FactoryProperty $failed 'resultRecordedAt' $reconciled.resultRecordedAt
            Set-FactoryProperty $failed 'error' 'Worker commit series is invalid: Conflict recovery dropped a task-changed file.'
            Set-FactoryProperty $failed 'conflictRecoveryCheckedAt' (Get-FactoryUtcTimestamp)
            Set-FactoryProperty $failed 'conflictRecoveryCheckVersion' 'same-rework-conflicts-v5'
            Save-ConflictTask $context $failed
            $rechecked = Reconcile-Conflict $repository $context
            Assert-Conflict ($rechecked.status -eq 'awaiting-review' -and $rechecked.commit -ceq $baseReplay -and
                ($rechecked.workerResult.conflictsResolvedToBase -join ',') -ceq 'changed.txt') "Base-side replay was not recovered: $($rechecked.error)"
            . (Join-Path $PluginRoot 'scripts/reviewer.ps1')
            $evidence = Get-FactoryReviewEvidence $context (Read-FactoryJson $context.configPath) $rechecked
            Assert-Conflict ((($evidence.payload | ConvertFrom-Json).conflictsResolvedToBase -join ',') -ceq 'changed.txt') 'Review omitted the base-side resolution.'
            $inspect = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/factory-cli.ps1'),
                '-Repository', $repository, '-Command', 'inspect', '-Target', $unrecorded.id, '-NoReconcile')
            Assert-Conflict ($inspect.exitCode -eq 0 -and $inspect.stdout.Contains('Conflict resolved to base: changed.txt')) "Inspect omitted the base-side resolution: $($inspect.output)"
        } else {
            Assert-Conflict ($reconciled.status -eq 'failed' -and $null -eq $reconciled.commit -and
                $reconciled.error -match 'dropped a task-changed file') "An unrecorded replay that dropped a task file was accepted: $($reconciled.error)"
        }
    }

    # Finalize the same replacement with the original series already recorded.
    $finalizeTask = $task | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $finalizeTask.status = 'failed'
    $finalizeTask.backgroundSession.state = 'done'
    $finalizeTask.commit = $finalizeTask.workerResult.commit = $finalizeTask.syncConflict.retainedCommit = $progress
    $finalizeTask.syncConflict.unrecordedHead = $null
    $finalizeTask.workerResult.changedFiles = @('changed.txt', 'worker-progress.txt')
    Set-FactoryProperty $finalizeTask 'error' 'Worker commit series is invalid: Rework must append commits after the retained task history.'
    Save-ConflictTask $context $finalizeTask
    $checksPath = Join-Path $context.sessionsPath 'base-side-checks.json'
    & git -c core.whitespace=cr-at-eol -C $worktree diff --check "$b2..$baseReplay"
    Assert-Conflict ($LASTEXITCODE -eq 0) 'The base-side replay failed its whitespace check.'
    Write-FactoryJsonAtomic $checksPath @{ tests = @(@{ command = 'git diff --check'; status = 'passed'; summary = 'Clean replay.' }) }
    $lease = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', $task.id, '-Phase', 'verify', '-OwnerPid', [string]$PID, '-NoHeartbeat')
    try {
        $null = Invoke-ConflictScript 'sync-task.ps1' @('-Repository', $repository, '-TaskId', $task.id, '-Action', 'finalize', '-LeaseToken', $lease.token, '-TestsPath', $checksPath)
        $finalized = (Read-FactoryJson $context.statePath).tasks[0]
        Assert-Conflict ($finalized.status -eq 'awaiting-review' -and $finalized.commit -ceq $baseReplay -and
            ($finalized.workerResult.conflictsResolvedToBase -join ',') -ceq 'changed.txt') 'Finalize lost the base-side resolution.'
    } finally {
        $null = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', $lease.token)
    }

    & git -C $worktree reset --hard $oldCommit | Out-Null
    $task.status = 'awaiting-review'
    $task.backgroundSession.state = 'done'
    Set-FactoryProperty $task 'reworkRequestedAt' $null
    Set-FactoryProperty $task 'syncConflict' $null
    Save-ConflictTask $context $task
    $lease = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', 'conflict-task', '-Phase', 'review', '-OwnerPid', [string]$PID, '-NoHeartbeat')
    try {
        $prepareArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PluginRoot 'scripts/sync-task.ps1'), '-Repository', $repository, '-TaskId', 'conflict-task', '-Action', 'prepare', '-LeaseToken', [string]$lease.token)
        # A second retained commit conflicts independently, after prepare has already stopped.
        Set-Content -LiteralPath (Join-Path $worktree 'base-only.txt') -Value 'task version'
        & git -C $worktree add base-only.txt
        & git -C $worktree commit -m 'task also adds the development file' | Out-Null
        $later = $task | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
        $later.commit = $later.workerResult.commit = (& git -C $worktree rev-parse HEAD).Trim()
        $later.workerResult.changedFiles = @('changed.txt', 'base-only.txt')
        Save-ConflictTask $context $later
        $prepare = Invoke-FactoryNativeProcess pwsh $prepareArgs
        $later = (Read-FactoryJson $context.statePath).tasks[0]
        Assert-Conflict ($prepare.exitCode -ne 0 -and ($later.syncConflict.conflicts -join ',') -ceq 'changed.txt') "Expected only the first conflict: $($prepare.output)"

        # Reuse the resolved first pick and keep B2 for the entire second pick.
        & git -C $worktree reset --hard $partialReplay | Out-Null
        $pick = Invoke-FactoryNativeProcess git @('-C', $worktree, 'cherry-pick', $later.commit)
        Assert-Conflict ($pick.exitCode -eq 1 -and (& git -C $worktree diff --name-only --diff-filter=U) -ceq 'base-only.txt') 'The second pick did not conflict as expected.'
        & git -C $worktree cherry-pick --skip | Out-Null
        $later.status = 'failed'
        $later.backgroundSession.sessionId = 'later-conflict'
        $later.reworkRequestedAt = Get-FactoryUtcTimestamp
        $result = [pscustomobject]@{ taskId = $later.id; status = 'completed'; branch = $branch; worktree = $worktree; commit = $partialReplay; tests = @() }
        $event = Publish-FactoryWorkerEvent $context $later $later.backgroundSession.sessionId $worktree ("FACTORY_RESULT`n" + ($result | ConvertTo-Json))
        Set-FactoryProperty $later 'resultRecordedAt' $event.capturedAt
        Set-FactoryProperty $later 'error' 'Worker commit series is invalid: Conflict recovery dropped a task-changed file.'
        Set-FactoryProperty $later 'conflictRecoveryCheckedAt' (Get-FactoryUtcTimestamp)
        Set-FactoryProperty $later 'conflictRecoveryCheckVersion' 'same-rework-conflicts-v6'
        Save-ConflictTask $context $later
        $rechecked = Reconcile-Conflict $repository $context
        Assert-Conflict ($rechecked.status -eq 'awaiting-review' -and $rechecked.commit -ceq $partialReplay -and
            ($rechecked.workerResult.conflictsResolvedToBase -join ',') -ceq 'base-only.txt') "Later conflict was not recovered for review: $($rechecked.error)"

        & git -C $worktree reset --hard $oldCommit | Out-Null
        Save-ConflictTask $context $task
        $prepare = Invoke-FactoryNativeProcess pwsh $prepareArgs
        Assert-Conflict ($prepare.exitCode -ne 0 -and $prepare.output -match 'Conflicts: changed.txt') 'Sync did not produce a recorded conflict.'
    } finally {
        $null = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', [string]$lease.token)
    }
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Conflict ([string]$task.syncConflict.baseCommit -eq $b2) 'Conflict did not record B2.'
    $conflictedTask = $task | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    if (-not $IncidentOnly) {
    # Git reflog timestamps have second precision; keep the old tip and new
    # replacement on opposite sides of the rework time for markerless recovery.
    Start-Sleep -Milliseconds 1100
    $task.status = 'running'
    $task.reworkRequestedAt = [DateTime]::UtcNow.ToString('o')
    $reworkRequestedAt = $task.reworkRequestedAt
    $task.backgroundSession.state = 'working'
    Save-ConflictTask $context $task
    Start-Sleep -Milliseconds 1100
    & git -C $worktree reset --hard $b2 | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'B2 with worker behavior'
    & git -C $worktree add changed.txt
    & git -C $worktree commit -m 'replacement task' | Out-Null
    $replacement = (& git -C $worktree rev-parse HEAD).Trim()
    Set-Content -LiteralPath (Join-Path $repository 'later.txt') -Value 'B3'
    & git -C $repository add later.txt
    & git -C $repository commit -m 'B3' | Out-Null
    Update-ConflictRemote
    $b3 = (& git -C $repository rev-parse HEAD).Trim()
    $result = [pscustomobject]@{ taskId = 'conflict-task'; status = 'completed'; branch = $branch; worktree = $worktree; commit = $replacement; tests = @() }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'conflict-session' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $replacement -and $null -eq $task.review -and $null -eq $task.approval) "B2 replacement was rejected after development advanced to B3: $($task.error)"
    $task.backgroundSession.state = 'done'
    Save-ConflictTask $context $task
    $lease = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', 'conflict-task', '-Phase', 'review', '-OwnerPid', [string]$PID, '-NoHeartbeat')
    try {
        $prepared = Invoke-ConflictScript 'sync-task.ps1' @('-Repository', $repository, '-TaskId', 'conflict-task', '-Action', 'prepare', '-LeaseToken', [string]$lease.token)
        Assert-Conflict ($prepared.status -eq 'syncing') 'Accepted replacement could not sync onto B3.'
    } finally {
        $null = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', [string]$lease.token)
    }
    # An old reconciler recorded the event time when it failed the valid
    # replacement. Rechecking that exact failed result must recover the task.
    & git -C $worktree reset --hard $replacement | Out-Null
    $eventPath = Join-Path (Join-Path $context.eventsPath 'conflict-task') 'latest-result.json'
    $event = Read-FactoryJson -Path $eventPath
    $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.syncConflict.PSObject.Properties.Remove('retainedCommit')
    $task.status = 'failed'
    $task.reworkRequestedAt = $reworkRequestedAt
    $task.backgroundSession.state = 'done'
    Set-FactoryProperty $task 'resultRecordedAt' ([string]$event.capturedAt)
    Set-FactoryProperty $task 'error' 'Worker commit series is invalid: Rework must append commits after the retained task history.'
    Save-ConflictTask $context $task
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $replacement -and $null -eq $task.review -and $null -eq $task.approval) "Previously failed replacement was not recovered: $($task.error)"

    # A result already rejected by the old reconciler can have no marker at
    # all. The retained Git history must independently prove the conflict.
    $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.status = 'failed'
    $task.reworkRequestedAt = $reworkRequestedAt
    $task.backgroundSession.state = 'done'
    Set-FactoryProperty $task 'syncConflict' $null
    Set-FactoryProperty $task 'resultRecordedAt' ([string]$event.capturedAt)
    Set-FactoryProperty $task 'error' 'Worker commit series is invalid: Rework must append commits after the retained task history.'
    Save-ConflictTask $context $task
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $replacement -and $null -eq $task.review -and $null -eq $task.approval) "Previously failed markerless replacement was not recovered: $($task.error)"

    foreach ($case in @(
        @{ name = 'wrong-base'; base = $b1; path = 'changed.txt'; text = 'replacement from B1'; message = 'retained task history' },
        @{ name = 'markerless-wrong-base'; base = $b1; path = 'changed.txt'; text = 'markerless replacement from B1'; message = 'retained task history'; markerless = $true },
        @{ name = 'dropped-file'; base = $b2; path = 'unrelated.txt'; text = 'unrelated'; message = 'dropped a task-changed file' },
        @{ name = 'markerless-dropped-file'; base = $b2; path = 'unrelated.txt'; text = 'markerless unrelated'; message = 'dropped a task-changed file'; markerless = $true },
        @{ name = 'markerless-stale-base'; base = $b2; path = 'changed.txt'; text = 'replacement from stale B2'; message = 'retained task history'; markerless = $true },
        @{ name = 'non-ancestor'; base = $b2; path = 'changed.txt'; text = 'replacement from B2'; message = 'retained task history' }
    )) {
        if ($case.name -eq 'non-ancestor') {
            # This local tracking ref models development being rewritten away
            # from B2. No application or live repository is involved.
            & git -C $repository update-ref refs/remotes/origin/develop $b1
        }
        & git -C $worktree reset --hard $case.base | Out-Null
        Set-Content -LiteralPath (Join-Path $worktree $case.path) -Value $case.text
        & git -C $worktree add $case.path
        & git -C $worktree commit -m $case.name | Out-Null
        $caseHead = (& git -C $worktree rev-parse HEAD).Trim()
        $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
        $task.status = 'running'
        $task.reworkRequestedAt = if ($case.name -eq 'markerless-dropped-file') { $reworkRequestedAt } else { [DateTime]::UtcNow.ToString('o') }
        $task.backgroundSession.sessionId = $case.name
        $task.backgroundSession.state = 'working'
        if ($case.ContainsKey('markerless')) { Set-FactoryProperty $task 'syncConflict' $null }
        Save-ConflictTask $context $task
        $caseResult = [pscustomobject]@{ taskId = 'conflict-task'; status = 'completed'; branch = $branch; worktree = $worktree; commit = $caseHead; tests = @() }
        $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId $case.name -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($caseResult | ConvertTo-Json -Depth 10))
        $task = Reconcile-Conflict $repository $context
        Assert-Conflict ($task.status -eq 'failed' -and [string]$task.error -match $case.message) "$($case.name) replacement was accepted: $($task.error)"
    }
    }
    if (-not $IncidentOnly) {
        & git -C $repository update-ref refs/remotes/origin/develop $b3
    }
    # A replayed change that is deliberately reverted has no net path in the
    # replacement. --reference writes an abbreviated SHA plus a subject.
    & git -C $worktree reset --hard $b2 | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'replayed worker change'
    & git -C $worktree add changed.txt
    & git -C $worktree commit -m 'replayed worker task' | Out-Null
    $replayed = (& git -C $worktree rev-parse HEAD).Trim()
    & git -C $worktree revert --reference --no-edit $replayed | Out-Null
    $revertMessage = (& git -C $worktree log -1 --format=%B) -join "`n"
    Assert-Conflict ($revertMessage -match 'This reverts commit [a-f0-9]{7,39} \(') 'Fixture did not create a reference-style revert.'
    Set-Content -LiteralPath (Join-Path $worktree 'unrelated.txt') -Value 'new task work'
    & git -C $worktree add unrelated.txt
    & git -C $worktree commit -m 'new task work' | Out-Null
    $revertHead = (& git -C $worktree rev-parse HEAD).Trim()
    $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.status = 'running'
    $task.reworkRequestedAt = [DateTime]::UtcNow.ToString('o')
    $revertRequestedAt = $task.reworkRequestedAt
    $task.backgroundSession.sessionId = 'reference-revert'
    $task.backgroundSession.state = 'working'
    Save-ConflictTask $context $task
    $revertResult = [pscustomobject]@{ taskId = 'conflict-task'; status = 'completed'; branch = $branch; worktree = $worktree; commit = $revertHead; tests = @() }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'reference-revert' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($revertResult | ConvertTo-Json -Depth 10))
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $revertHead) "Reference-style revert was rejected: $($task.error)"
    $revertEvent = Read-FactoryJson -Path (Join-Path (Join-Path $context.eventsPath 'conflict-task') 'latest-result.json')
    $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.status = 'failed'
    $task.reworkRequestedAt = $revertRequestedAt
    $task.backgroundSession.sessionId = 'reference-revert'
    $task.backgroundSession.state = 'done'
    Set-FactoryProperty $task 'resultRecordedAt' ([string]$revertEvent.capturedAt)
    Set-FactoryProperty $task 'error' 'Worker commit series is invalid: Conflict recovery dropped a task-changed file.'
    Save-ConflictTask $context $task
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $revertHead) "Previously failed reference-style revert was not recovered: $($task.error)"
    $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.status = 'failed'
    $task.reworkRequestedAt = $revertRequestedAt
    $task.backgroundSession.sessionId = 'reference-revert'
    $task.backgroundSession.state = 'done'
    Set-FactoryProperty $task 'resultRecordedAt' ([string]$revertEvent.capturedAt)
    Set-FactoryProperty $task 'error' 'Worker commit series is invalid: Conflict recovery dropped a task-changed file.'
    Set-FactoryProperty $task 'conflictRecoveryCheckedAt' ([DateTime]::UtcNow.AddMinutes(-1).ToString('o'))
    Save-ConflictTask $context $task
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $revertHead -and $task.conflictRecoveryCheckVersion -ceq 'same-rework-conflicts-v7') "Old one-time recheck marker prevented recovery: $($task.error)"

    # The old series added a file. The replacement replays it and then moves
    # it; the new base-to-head diff contains only its destination path.
    & git -C $worktree reset --hard $oldCommit | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'old-added.txt') -Value 'task-owned content'
    & git -C $worktree add old-added.txt
    & git -C $worktree commit -m 'old task adds a file' | Out-Null
    $oldAddedCommit = (& git -C $worktree rev-parse HEAD).Trim()
    & git -C $worktree reset --hard $b2 | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'replayed worker change'
    Set-Content -LiteralPath (Join-Path $worktree 'old-added.txt') -Value 'task-owned content'
    & git -C $worktree add changed.txt old-added.txt
    & git -C $worktree commit -m 'replay old task files' | Out-Null
    & git -C $worktree mv old-added.txt new-added.txt
    & git -C $worktree commit -m 'rename task file' | Out-Null
    $renamedHead = (& git -C $worktree rev-parse HEAD).Trim()
    $renameStatus = (& git -C $worktree show --format= --name-status -M $renamedHead) -join "`n"
    Assert-Conflict ($renameStatus -match 'R\d{3}\s+old-added\.txt\s+new-added\.txt') 'Fixture did not create a detected rename.'
    $renamedFiles = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $renamedHead -BaseCommit $b2)
    Assert-Conflict ($renamedFiles -cnotcontains 'old-added.txt' -and $renamedFiles -ccontains 'new-added.txt') 'Fixture does not omit the old path from its net diff.'
    $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.commit = $oldAddedCommit
    $task.syncConflict.retainedCommit = $oldAddedCommit
    $task.workerResult.commit = $oldAddedCommit
    $task.workerResult.changedFiles = @('changed.txt', 'old-added.txt')
    $task.status = 'running'
    $task.reworkRequestedAt = [DateTime]::UtcNow.ToString('o')
    $task.backgroundSession.sessionId = 'renamed-file'
    $task.backgroundSession.state = 'working'
    Save-ConflictTask $context $task
    $renameResult = [pscustomobject]@{ taskId = 'conflict-task'; status = 'completed'; branch = $branch; worktree = $worktree; commit = $renamedHead; tests = @() }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'renamed-file' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($renameResult | ConvertTo-Json -Depth 10))
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $renamedHead) "Renamed task file was rejected: $($task.error)"

    # The replacement can rename an old task file and deliberately delete its
    # destination in a later commit. The net diff then contains neither name.
    & git -C $worktree reset --hard $b2 | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'replayed worker change'
    Set-Content -LiteralPath (Join-Path $worktree 'old-added.txt') -Value 'task-owned content'
    & git -C $worktree add changed.txt old-added.txt
    & git -C $worktree commit -m 'replay before deliberate deletion' | Out-Null
    & git -C $worktree mv old-added.txt new-added.txt
    & git -C $worktree commit -m 'rename before deliberate deletion' | Out-Null
    & git -C $worktree rm new-added.txt | Out-Null
    & git -C $worktree commit -m 'deliberately replace the renamed file' | Out-Null
    $deletedHead = (& git -C $worktree rev-parse HEAD).Trim()
    $deleteStatus = (& git -C $worktree show --format= --name-status -M $deletedHead) -join "`n"
    Assert-Conflict ($deleteStatus -match 'D\s+new-added\.txt') 'Fixture did not record an explicit later deletion.'
    $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.commit = $oldAddedCommit
    $task.syncConflict.retainedCommit = $oldAddedCommit
    $task.workerResult.commit = $oldAddedCommit
    $task.workerResult.changedFiles = @('changed.txt', 'old-added.txt')
    $task.status = 'running'
    $task.reworkRequestedAt = [DateTime]::UtcNow.ToString('o')
    $task.backgroundSession.sessionId = 'renamed-then-deleted'
    $task.backgroundSession.state = 'working'
    Save-ConflictTask $context $task
    $deleteResult = [pscustomobject]@{ taskId = 'conflict-task'; status = 'completed'; branch = $branch; worktree = $worktree; commit = $deletedHead; tests = @() }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'renamed-then-deleted' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($deleteResult | ConvertTo-Json -Depth 10))
    $task = Reconcile-Conflict $repository $context
    Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $deletedHead) "Deliberate deletion after rename was rejected: $($task.error)"

    # A replay can keep develop's side for one old-series file. Reverting that
    # replay explains the missing path even though neither derived commit
    # touches it; the subject identifies the original old-series commit.
    & git -C $worktree reset --hard $oldCommit | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $worktree 'docs') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'docs/kept-in-replay.md') -Value 'old guidance A'
    Set-Content -LiteralPath (Join-Path $worktree 'docs/kept-from-develop.md') -Value 'old guidance B'
    & git -C $worktree add docs
    & git -C $worktree commit -m 'docs: stage guidance replay' | Out-Null
    $oldDocsCommit = (& git -C $worktree rev-parse HEAD).Trim()
    foreach ($mode in @('same-subject', 'cherry-pick-trailer')) {
        & git -C $worktree reset --hard $b2 | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $worktree 'docs') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'replayed worker change'
        Set-Content -LiteralPath (Join-Path $worktree 'docs/kept-in-replay.md') -Value 'old guidance A'
        & git -C $worktree add changed.txt docs/kept-in-replay.md
        if ($mode -eq 'same-subject') {
            & git -C $worktree commit -m 'docs: stage guidance replay' | Out-Null
        } else {
            & git -C $worktree commit -m 'docs: replay under a new subject' -m "(cherry picked from commit $oldDocsCommit)" | Out-Null
        }
        $docsReplay = (& git -C $worktree rev-parse HEAD).Trim()
        & git -C $worktree revert --reference --no-edit $docsReplay | Out-Null
        Set-Content -LiteralPath (Join-Path $worktree 'new-task.txt') -Value "new task work $mode"
        & git -C $worktree add new-task.txt
        & git -C $worktree commit -m "new task work $mode" | Out-Null
        $docsHead = (& git -C $worktree rev-parse HEAD).Trim()
        $docsDerived = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $docsHead -BaseCommit $b2)
        Assert-Conflict ($docsDerived -cnotcontains 'docs/kept-from-develop.md') 'Fixture did not keep develop-side docs out of the derived net diff.'
        $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
        $task.commit = $oldDocsCommit
        $task.syncConflict.retainedCommit = $oldDocsCommit
        $task.workerResult.commit = $oldDocsCommit
        $task.workerResult.changedFiles = @('changed.txt', 'docs/kept-in-replay.md', 'docs/kept-from-develop.md')
        $task.status = 'running'
        $task.reworkRequestedAt = [DateTime]::UtcNow.ToString('o')
        $task.backgroundSession.sessionId = $mode
        $task.backgroundSession.state = 'working'
        Save-ConflictTask $context $task
        $docsResult = [pscustomobject]@{ taskId = 'conflict-task'; status = 'completed'; branch = $branch; worktree = $worktree; commit = $docsHead; tests = @() }
        $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId $mode -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($docsResult | ConvertTo-Json -Depth 10))
        $task = Reconcile-Conflict $repository $context
        Assert-Conflict ($task.status -eq 'awaiting-review' -and $task.commit -eq $docsHead) "Develop-side docs reverted by $mode were rejected: $($task.error)"
    }
    # Keep the real B2 conflict marker, but rebuild on the new development tip.
    Set-Content -LiteralPath (Join-Path $repository 'changed.txt') -Value 'new development conflict'
    & git -C $repository add changed.txt
    & git -C $repository commit -m 'advance development with overlapping changes' | Out-Null
    Update-ConflictRemote
    $newBase = (& git -C $repository rev-parse HEAD).Trim()
    $task = $conflictedTask | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String
    $task.status = 'running'
    $task.reworkRequestedAt = Get-FactoryUtcTimestamp
    $task.backgroundSession.sessionId = 'stale-conflict-base'
    $task.backgroundSession.state = 'working'
    & git -C $worktree reset --hard $newBase | Out-Null
    $pick = Invoke-FactoryNativeProcess git @('-C', $worktree, 'cherry-pick', $oldCommit)
    Assert-Conflict ($pick.exitCode -eq 1 -and $pick.output -match 'CONFLICT') 'The retained commit did not conflict with the new development base.'
    Set-Content -LiteralPath (Join-Path $worktree 'changed.txt') -Value 'new development with worker behavior'
    & git -C $worktree add changed.txt
    & git -C $worktree cherry-pick --continue | Out-Null
    Assert-Conflict ($LASTEXITCODE -eq 0) 'Could not finish the conflict-resolved replay.'
    $rebuiltHead = (& git -C $worktree rev-parse HEAD).Trim()
    Save-ConflictTask $context $task
    $result = [pscustomobject]@{ taskId = $task.id; status = 'completed'; branch = $branch; worktree = $worktree; commit = $rebuiltHead; tests = @() }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId $task.backgroundSession.sessionId -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
    $reconciled = Reconcile-Conflict $repository $context

    # Finalize must also work when the replacement was already rejected and
    # there is no PR or usable worker result for the replacement.
    $task.status = 'failed'
    $task.backgroundSession.sessionId = 'finalize-without-result'
    $task.backgroundSession.state = 'done'
    Set-FactoryProperty $task 'resultRecordedAt' $reconciled.resultRecordedAt
    Set-FactoryProperty $task 'error' 'Worker commit series is invalid: Rework must append commits after the retained task history.'
    Set-FactoryProperty $task 'conflictRecoveryCheckedAt' (Get-FactoryUtcTimestamp)
    Set-FactoryProperty $task 'conflictRecoveryCheckVersion' 'same-rework-conflicts-v3'
    Save-ConflictTask $context $task
    $checksPath = Join-Path $context.sessionsPath 'rebuilt-checks.json'
    & git -c core.whitespace=cr-at-eol -C $worktree diff --check "$newBase..$rebuiltHead"
    Assert-Conflict ($LASTEXITCODE -eq 0) 'The rebuilt series failed its whitespace check.'
    Write-FactoryJsonAtomic -Path $checksPath -Value @{
        tests = @(@{ command = 'git diff --check'; status = 'passed'; summary = 'The rebuilt series passed.' })
    }
    $lease = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', $task.id, '-Phase', 'verify', '-OwnerPid', [string]$PID, '-NoHeartbeat')
    try {
        $finalize = @('-Repository', $repository, '-TaskId', $task.id, '-Action', 'finalize', '-LeaseToken', $lease.token, '-TestsPath', $checksPath)
        $finalizeError = try { $null = Invoke-ConflictScript 'sync-task.ps1' $finalize } catch { $_.Exception.Message }
        $finalized = (Read-FactoryJson -Path $context.statePath).tasks[0]
        if (-not $finalizeError) {
            # A real conflict does not allow finalize to drop retained files.
            Save-ConflictTask $context $task
            Write-FactoryJsonAtomic -Path $checksPath -Value @{ tests = $finalized.workerResult.tests }
            & git -C $worktree reset --hard $newBase | Out-Null
            Set-Content -LiteralPath (Join-Path $worktree 'unrelated.txt') -Value 'unrelated replacement'
            & git -C $worktree add unrelated.txt
            & git -C $worktree commit -m 'drop the retained file' | Out-Null
            $failure = try { $null = Invoke-ConflictScript 'sync-task.ps1' $finalize } catch { $_.Exception.Message }
            $stillFailed = (Read-FactoryJson -Path $context.statePath).tasks[0]
            Assert-Conflict ($failure -match 'dropped a task-changed file' -and $stillFailed.status -eq 'failed' -and
                $stillFailed.commit -ceq $oldCommit -and (Test-Path -LiteralPath $checksPath)) "Finalize accepted a replacement that dropped a task file: $failure"
            & git -C $worktree reset --hard $rebuiltHead | Out-Null
        }
    } finally {
        $null = Invoke-ConflictScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', [string]$lease.token)
    }
    Assert-Conflict ($reconciled.status -eq 'awaiting-review' -and $reconciled.commit -ceq $rebuiltHead -and
        $reconciled.workerResult.baseCommit -ceq $newBase -and $null -eq $reconciled.syncConflict -and
        $null -eq $reconciled.review -and $null -eq $reconciled.approval -and
        $finalized.status -eq 'awaiting-review' -and $finalized.commit -ceq $rebuiltHead -and
        $finalized.workerResult.baseCommit -ceq $newBase -and @($finalized.workerResult.tests).Count -eq 1 -and
        $null -eq $finalized.syncConflict -and $null -eq $finalized.reworkRequestedAt -and
        $null -eq $finalized.review -and $null -eq $finalized.approval) "Reconcile: $($reconciled.error) Finalize: $finalizeError"

    $task.backgroundSession.sessionId = 'stale-conflict-base'
    Save-ConflictTask $context $task
    $rechecked = Reconcile-Conflict $repository $context
    Assert-Conflict ($rechecked.status -eq 'awaiting-review' -and $rechecked.commit -ceq $rebuiltHead) "Previously checked stale-marker result was not recovered: $($rechecked.error)"

    # The old marker cannot authorize a rewrite after the conflict disappears.
    & git -C $repository restore --source=$b1 --staged --worktree changed.txt
    & git -C $repository commit -m 'remove the development conflict' | Out-Null
    Update-ConflictRemote
    $cleanBase = (& git -C $repository rev-parse HEAD).Trim()
    & git -C $worktree reset --hard $cleanBase | Out-Null
    & git -C $worktree cherry-pick $oldCommit | Out-Null
    Assert-Conflict ($LASTEXITCODE -eq 0) 'Fixture still conflicts on the new development base.'
    $task.status = 'running'
    $task.reworkRequestedAt = Get-FactoryUtcTimestamp
    $task.backgroundSession.sessionId = 'stale-marker-without-conflict'
    $task.backgroundSession.state = 'working'
    Save-ConflictTask $context $task
    $result.commit = (& git -C $worktree rev-parse HEAD).Trim()
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId $task.backgroundSession.sessionId -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
    $reconciled = Reconcile-Conflict $repository $context
    Assert-Conflict ($reconciled.status -eq 'failed' -and $reconciled.error -match 'Rework must append') "An older marker authorized an unconflicted rewrite: $($reconciled.error)"
    Write-Output 'Sync conflict replacement, failed-result recovery, and invalid-base/file rejection passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $resolvedRoot = [IO.Path]::GetFullPath($fixtureRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    if ($resolvedRoot.StartsWith($tempRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedRoot) -like 'factory-rework-conflict-*') {
        Remove-Item -LiteralPath $resolvedRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
