#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
. (Join-Path $PluginRoot 'scripts\worker-event.ps1')
function Assert-Series { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Invoke-SeriesScript {
    param([string]$Name, [string[]]$Arguments = @())
    $run = Invoke-FactoryNativeProcess -Command pwsh -Arguments (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PluginRoot "scripts\$Name")) + $Arguments)
    if ($run.exitCode -ne 0) { throw "$Name failed: $($run.output)" }
    return ([string]$run.stdout).Trim() | ConvertFrom-Json -DateKind String
}
function Save-SeriesTask {
    param($Context, $Task)
    $mutex = Enter-FactoryMutex -ProjectKey $Context.projectKey
    try {
        $state = Read-FactoryJson -Path $Context.statePath
        $state.tasks = @($Task)
        Write-FactoryJsonAtomic -Path $Context.statePath -Value $state
    } finally { Exit-FactoryMutex -Mutex $mutex }
}

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-commit-series-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixtureRoot 'repository'
$remote = Join-Path $fixtureRoot 'remote.git'
$savedHome = $env:CLAUDE_FACTORY_HOME
$savedSessionRegistry = $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE
try {
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
    & git init -b develop $repository | Out-Null
    & git -C $repository config user.name 'Factory Fixture'
    & git -C $repository config user.email 'fixture@example.invalid'
    & git -C $repository config commit.gpgsign false
    & git -C $repository config core.autocrlf true
    Set-Content -LiteralPath (Join-Path $repository 'base.txt') -Value 'base'
    & git -C $repository add base.txt
    & git -C $repository commit -m 'base' | Out-Null
    & git init --bare $remote | Out-Null
    & git -C $repository remote add origin $remote
    & git -C $repository push -u origin develop | Out-Null

    $context = Invoke-SeriesScript 'project-context.ps1' @('-Repository', $repository, '-Initialize')
    $config = Read-FactoryJson -Path $context.configPath
    $config.productionBranch = ''
    $config.autoPushDevelopment = $true
    Write-FactoryJsonAtomic -Path $context.configPath -Value $config
    $worktree = Join-Path $context.worktreeRoot 'series-task'
    & git -C $repository worktree add -b factory-worker/series-task $worktree develop | Out-Null
    foreach ($item in @(
        @{ file = 'first.txt'; text = 'first'; message = 'feat: first behavior' },
        @{ file = 'second.txt'; text = ((1..260 | ForEach-Object { "line $_" }) -join "`n"); message = 'feat: second behavior' },
        @{ file = 'first.txt'; text = 'first revised'; message = 'test: verify first behavior' }
    )) {
        Set-Content -LiteralPath (Join-Path $worktree $item.file) -Value $item.text
        & git -C $worktree add $item.file
        & git -C $worktree commit -m $item.message | Out-Null
    }
    $head = (& git -C $worktree rev-parse HEAD).Trim()
    $series = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $head -BaseRef 'origin/develop'
    Assert-Series (@($series.commits).Count -eq 3) 'Task history did not retain three logical commits.'
    $sizes = @(Get-FactoryTaskCommitSizes -Worktree $worktree -Commits @($series.commits))
    Assert-Series ($sizes.Count -eq 3 -and $sizes[1].aboveTarget -and -not $sizes[0].aboveTarget) 'Commit size guidance did not flag the larger commit.'
    $reason = 'The fixture must stay together so its rollback can run atomically.'
    Set-FactoryProperty $sizes[1] 'oversizeReason' $reason
    Set-FactoryProperty $config 'commitSize' ([pscustomobject]@{ excludeGlobs = @('second.txt') })
    Write-FactoryJsonAtomic -Path $context.configPath -Value $config
    $changed = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $head -BaseCommit $series.baseCommit)
    Assert-Series ($changed.Count -eq 2 -and $changed -contains 'first.txt' -and $changed -contains 'second.txt') 'Task changed files were not derived from the full series.'
    $renameWorktree = Join-Path $fixtureRoot 'rename-worker'
    & git -C $repository worktree add -b rename-fixture $renameWorktree develop | Out-Null
    & git -C $renameWorktree mv base.txt renamed-base.txt
    & git -C $renameWorktree commit -m 'refactor: rename fixture file' | Out-Null
    $renameHead = (& git -C $renameWorktree rev-parse HEAD).Trim()
    $renamedFiles = @(Get-FactoryChangedFiles -Worktree $renameWorktree -Commit $renameHead -BaseCommit $series.baseCommit)
    Assert-Series ($renamedFiles -contains 'base.txt' -and $renamedFiles -contains 'renamed-base.txt') 'Changed files omitted one side of a rename.'
    $merge = (& git -C $worktree commit-tree 'HEAD^{tree}' -p HEAD -p $series.baseCommit -m 'invalid merge').Trim()
    $rejectedMerge = $false
    try { $null = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $merge -BaseRef 'origin/develop' }
    catch { $rejectedMerge = $_.Exception.Message -match 'linear series' }
    Assert-Series $rejectedMerge 'A merge commit inside task history was accepted.'

    $state = Read-FactoryJson -Path $context.statePath
    $task = [pscustomobject]@{
        id = 'series-task'; title = 'Series fixture'; brief = 'Verify commit series'; status = 'awaiting-review'
        attempts = 1; branch = 'factory-worker/series-task'; worktree = $worktree; commit = $head
        publicationMode = 'direct'; backgroundSession = $null; pr = $null; integration = $null
        workerResult = [pscustomobject]@{
            status = 'completed'; taskId = 'series-task'; branch = 'factory-worker/series-task'
            worktree = $worktree; commit = $head; baseCommit = $series.baseCommit; commits = @($series.commits)
            changedFiles = $changed
            commitSizes = @($sizes[1])
            tests = @([pscustomobject]@{ command = 'git diff --check'; status = 'passed'; summary = 'Clean.' })
        }
        review = $null; approval = $null; syncPreparation = $null; pendingInstructions = $null
    }
    $state.tasks = @($task)
    $stateMutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic -Path $context.statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $stateMutex }

    Set-Content -LiteralPath (Join-Path $repository 'new-base.txt') -Value 'new base'
    & git -C $repository add new-base.txt
    & git -C $repository commit -m 'chore: advance develop' | Out-Null
    & git -C $repository push origin develop | Out-Null
    $lease = Invoke-SeriesScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', 'series-task', '-Phase', 'verify', '-OwnerPid', [string]$PID, '-NoHeartbeat')
    try {
        $prepared = Invoke-SeriesScript 'sync-task.ps1' @('-Repository', $repository, '-TaskId', 'series-task', '-Action', 'prepare', '-LeaseToken', [string]$lease.token)
        Assert-Series ($prepared.status -eq 'syncing') 'Multi-commit synchronization did not require fresh validation.'
        $rebased = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit ([string]$prepared.commit) -BaseRef 'origin/develop'
        Assert-Series (@($rebased.commits).Count -eq 3) 'Synchronization collapsed or dropped task commits.'
        $reportPath = Join-Path $context.sessionsPath 'series-tests.json'
        Write-FactoryJsonAtomic -Path $reportPath -Value ([pscustomobject]@{
            tests = @([pscustomobject]@{ command = 'git diff --check'; status = 'passed'; summary = 'Clean.' })
        })
        $final = Invoke-SeriesScript 'sync-task.ps1' @('-Repository', $repository, '-TaskId', 'series-task', '-Action', 'finalize', '-TestsPath', $reportPath, '-LeaseToken', [string]$lease.token)
        Assert-Series ($final.status -eq 'awaiting-review') 'Multi-commit synchronization did not finish.'
    } finally {
        $null = Invoke-SeriesScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', [string]$lease.token)
    }
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Series (@($task.workerResult.commits).Count -eq 3 -and @($task.workerResult.changedFiles).Count -eq 2 -and @($task.workerResult.commitSizes | Where-Object aboveTarget).Count -eq 1) 'Sync result lost series metadata, changed files, or size guidance.'
    $replayedSize = $task.workerResult.commitSizes[1]
    Assert-Series ($replayedSize.commit -eq $task.workerResult.commits[1] -and $replayedSize.commit -ne $sizes[1].commit -and
        $replayedSize.measured -eq 260 -and $replayedSize.oversizeReason -ceq $reason) 'Sync remeasured a retained commit or lost its reason when the SHA changed.'
    $inspection = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts\factory-cli.ps1'), 'inspect', 'series-task', '-Repository', $repository, '-NoReconcile')
    Assert-Series ($inspection.exitCode -eq 0 -and [string]$inspection.stdout -match 'Series commit:.*measured=260.*aboveTarget=True.*aboveLimit=False') 'Factory inspect did not display advisory commit sizes.'
    $reviewPath = Join-Path $context.sessionsPath 'series-review.json'
    Write-FactoryJsonAtomic -Path $reviewPath -Value ([pscustomobject]@{
        commit = [string]$task.commit; verdict = 'approved'; summary = 'Series is coherent.'
        riskNotes = @(); humanCall = [pscustomobject]@{ required = $false; reason = '' }
        integrationTestCommands = @('git diff --check')
    })
    $review = Invoke-SeriesScript 'record-review.ps1' @('-Repository', $repository, '-TaskId', 'series-task', '-ReviewPath', $reviewPath)
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Series ($review.verdict -eq 'approved' -and @($task.review.commits).Count -eq 3) 'Review did not record the full task series.'
    Assert-Series (@($task.review.integrationPlan.taskCommits).Count -eq 3) 'Publication plan did not pin the task series.'
    Assert-Series ((Get-FactoryIntegrationPlanHash -Plan $task.review.integrationPlan) -eq $task.review.integrationPlan.planHash) 'Task series changed the publication plan hash.'

    $task.status = 'running'
    $task.review = $null
    $task.approval = $null
    Set-FactoryProperty $task 'reworkRequestedAt' ([DateTime]::UtcNow.AddSeconds(-10).ToString('o'))
    $task.backgroundSession = [pscustomobject]@{ runtime = 'claude'; id = 'series-worker'; sessionId = 'series-session'; state = 'working'; name = 'series fixture' }
    $state = Read-FactoryJson -Path $context.statePath
    $state.tasks = @($task)
    $stateMutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic -Path $context.statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $stateMutex }
    Set-Content -LiteralPath (Join-Path $worktree 'correction.txt') -Value 'review correction'
    & git -C $worktree add correction.txt
    & git -C $worktree commit -m 'fix: address review' | Out-Null
    $correctedHead = (& git -C $worktree rev-parse HEAD).Trim()
    $result = [pscustomobject]@{
        taskId = 'series-task'; status = 'completed'; branch = 'factory-worker/series-task'
        worktree = $worktree; commit = $correctedHead
        tests = @([pscustomobject]@{ command = 'git diff --check'; status = 'passed'; summary = 'Clean.' })
    }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'series-session' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
    $reconcile = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts\reconcile-worker-sessions.ps1'), '-Repository', $repository, '-ClaudeCommand', 'missing-factory-claude-fixture')
    Assert-Series ($reconcile.exitCode -eq 0) "Rework reconciliation failed: $($reconcile.output)"
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Series ($task.status -eq 'awaiting-review' -and $task.commit -eq $correctedHead -and @($task.workerResult.commits).Count -eq 4) 'Rework did not append and validate a new commit.'

    $task.status = 'running'
    $task.reworkRequestedAt = [DateTime]::UtcNow.AddSeconds(-10).ToString('o')
    $task.backgroundSession.sessionId = 'unchanged-session'
    $state = Read-FactoryJson -Path $context.statePath
    $state.tasks = @($task)
    $stateMutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic -Path $context.statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $stateMutex }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'unchanged-session' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
    $reconcile = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts\reconcile-worker-sessions.ps1'), '-Repository', $repository, '-ClaudeCommand', 'missing-factory-claude-fixture')
    Assert-Series ($reconcile.exitCode -eq 0) "Unchanged rework reconciliation failed: $($reconcile.output)"
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Series ($task.status -eq 'failed' -and [string]$task.error -match 'Rework must append') 'Rework accepted an unchanged task HEAD.'

    # A failed PR check can be unrelated to the diff. The worker must be able
    # to report the same clean commit, but the cleared review and approval must
    # stay cleared so publication still requires a fresh decision.
    $task.status = 'approved'
    $task.publicationMode = 'pr'
    Set-FactoryProperty $task 'pr' ([pscustomobject]@{ status = 'open'; commit = $correctedHead })
    $task.review = [pscustomobject]@{ verdict = 'approved'; commit = $correctedHead }
    $task.approval = [pscustomobject]@{ commit = $correctedHead }
    $task.backgroundSession.state = 'done'
    $state = Read-FactoryJson -Path $context.statePath
    $state.tasks = @($task)
    $stateMutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic -Path $context.statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $stateMutex }
    $fakeClaude = Join-Path $fixtureRoot 'claude-fake.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PluginRoot 'tests/FakeClaude.cs') -OutputAssembly $fakeClaude
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = Join-Path $fixtureRoot 'agent-sessions.tsv'
    [IO.File]::WriteAllText($env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE,
        "launch`tseries-worker`t$worktree`tseries-fixture`tstopped`n")
    $queued = Invoke-SeriesScript 'task-action.ps1' @('-Repository', $repository, '-TaskId', 'series-task',
        '-Action', 'rework', '-CiFailureRework', '-Instructions', 'Investigate the failed CI check.', '-ClaudeCommand', $fakeClaude)
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Series ($queued.status -eq 'queued' -and $task.reworkCause -eq 'pr-ci-failure' -and
        $null -eq $task.review -and $null -eq $task.approval) 'CI rework did not preserve its cause and clear publication authority.'
    $task.status = 'running'
    $task.backgroundSession = [pscustomobject]@{ runtime = 'claude'; id = 'ci-flake-worker'; sessionId = 'ci-flake-session'; state = 'working'; name = 'CI flake fixture' }
    $state = Read-FactoryJson -Path $context.statePath
    $state.tasks = @($task)
    $stateMutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic -Path $context.statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $stateMutex }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'ci-flake-session' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
    $reconcile = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts\reconcile-worker-sessions.ps1'), '-Repository', $repository, '-ClaudeCommand', 'missing-factory-claude-fixture')
    Assert-Series ($reconcile.exitCode -eq 0) "CI rework reconciliation failed: $($reconcile.output)"
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Series ($task.status -eq 'awaiting-review' -and $task.commit -eq $correctedHead -and
        $null -eq $task.review -and $null -eq $task.approval -and
        -not [string]$task.reworkRequestedAt -and -not [string]$task.reworkCause) 'Unchanged CI rework was not returned to fresh review.'

    $task.status = 'running'
    $task.reworkRequestedAt = [DateTime]::UtcNow.AddSeconds(-10).ToString('o')
    $task.backgroundSession.sessionId = 'rewrite-session'
    $state = Read-FactoryJson -Path $context.statePath
    $state.tasks = @($task)
    $stateMutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic -Path $context.statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $stateMutex }
    & git -C $worktree reset --hard ([string]$task.workerResult.baseCommit) | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'replacement.txt') -Value 'rewritten history'
    & git -C $worktree add replacement.txt
    & git -C $worktree commit -m 'invalid replacement' | Out-Null
    $result.commit = (& git -C $worktree rev-parse HEAD).Trim()
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'rewrite-session' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
    $reconcile = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts\reconcile-worker-sessions.ps1'), '-Repository', $repository, '-ClaudeCommand', 'missing-factory-claude-fixture')
    Assert-Series ($reconcile.exitCode -eq 0) "Rewritten history reconciliation failed: $($reconcile.output)"
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Series ($task.status -eq 'failed' -and [string]$task.error -match 'Rework must append') 'Rework accepted rewritten task history.'

    # A newer development base alone does not justify a markerless rewrite.
    # The old task series must actually conflict with that base.
    Set-Content -LiteralPath (Join-Path $repository 'unrelated-development.txt') -Value 'unrelated development change'
    & git -C $repository add unrelated-development.txt
    & git -C $repository commit -m 'chore: unrelated development change' | Out-Null
    & git -C $repository push origin develop | Out-Null
    $newBase = (& git -C $repository rev-parse HEAD).Trim()
    & git -C $worktree reset --hard $newBase | Out-Null
    Set-Content -LiteralPath (Join-Path $worktree 'replacement.txt') -Value 'ordinary rewrite on new base'
    & git -C $worktree add replacement.txt
    & git -C $worktree commit -m 'invalid markerless rewrite' | Out-Null
    $task.status = 'running'
    $task.reworkRequestedAt = [DateTime]::UtcNow.AddSeconds(-10).ToString('o')
    $task.backgroundSession.sessionId = 'markerless-rewrite-session'
    $task.backgroundSession.state = 'working'
    Set-FactoryProperty $task 'syncConflict' $null
    $state = Read-FactoryJson -Path $context.statePath
    $state.tasks = @($task)
    $stateMutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic -Path $context.statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $stateMutex }
    $result.commit = (& git -C $worktree rev-parse HEAD).Trim()
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId 'markerless-rewrite-session' -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
    $reconcile = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1'), '-Repository', $repository, '-ClaudeCommand', 'missing-factory-claude-fixture')
    Assert-Series ($reconcile.exitCode -eq 0) "Markerless rewrite reconciliation failed: $($reconcile.output)"
    $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
    Assert-Series ($task.status -eq 'failed' -and [string]$task.error -match 'Rework must append') 'Markerless ordinary rewrite was accepted.'

    # Exercise the real verification rebase for both ordinary and CI rework.
    $beforeRebase = $task | ConvertTo-Json -Depth 30
    foreach ($case in @(
        @{ name = 'CI'; cause = 'pr-ci-failure' },
        @{ name = 'operator'; cause = $null }
    )) {
        $task = $beforeRebase | ConvertFrom-Json -DateKind String
        $task.status = 'running'
        $task.reworkCause = $case.cause
        $task.reworkRequestedAt = [DateTime]::UtcNow.AddSeconds(-10).ToString('o')
        $task.backgroundSession.sessionId = "$($case.name)-rebase-session"
        $task.backgroundSession.state = 'working'
        $task.error = $null
        Save-SeriesTask $context $task
        & git -C $worktree reset --hard $correctedHead | Out-Null
        Set-Content -LiteralPath (Join-Path $worktree 'rework-fix.txt') -Value 'review correction after development advanced'
        & git -C $worktree add rework-fix.txt
        & git -C $worktree commit -m 'fix: address rework feedback' | Out-Null
        $appendedHead = (& git -C $worktree rev-parse HEAD).Trim()
        Assert-Series ((& git -C $worktree rev-parse 'HEAD^').Trim() -eq $correctedHead) 'Fixture must append directly to the retained PR tip.'
        $lease = Invoke-SeriesScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', 'series-task', '-Phase', 'verify', '-OwnerPid', [string]$PID, '-NoHeartbeat')
        try {
            $prepared = Invoke-SeriesScript 'sync-task.ps1' @('-Repository', $repository, '-TaskId', 'series-task', '-Action', 'prepare', '-LeaseToken', [string]$lease.token)
        } finally {
            $null = Invoke-SeriesScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', [string]$lease.token)
        }
        Assert-Series ($prepared.verificationPrepared -and $prepared.oldCommit -eq $appendedHead -and
            $prepared.baseCommit -eq $newBase -and $prepared.commit -ne $appendedHead) "Factory verification did not rebase the $($case.name) append."
        $recoveryTask = (Read-FactoryJson -Path $context.statePath).tasks[0]
        $result.commit = [string]$prepared.commit
        $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId $task.backgroundSession.sessionId -Worktree $worktree -Message ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10))
        $reconcile = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1'), '-Repository', $repository, '-ClaudeCommand', 'missing-factory-claude-fixture')
        Assert-Series ($reconcile.exitCode -eq 0) "Rebased $($case.name) reconciliation failed: $($reconcile.output)"
        $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
        Assert-Series ($task.status -eq 'awaiting-review' -and $task.commit -eq $prepared.commit -and
            $task.workerResult.baseCommit -eq $newBase -and @($task.workerResult.commits).Count -eq 5 -and
            $task.pr.commit -eq $correctedHead -and $null -eq $task.review -and $null -eq $task.approval) "Factory rejected or misrecorded its own rebase for $($case.name) rework: $($task.error)"
        Assert-Series ($task.workerResult.commitSizes[1].measured -eq 260 -and
            $task.workerResult.commitSizes[1].oversizeReason -ceq $reason -and $task.workerResult.commitSizes[-1].measured -eq 1) 'Verification rebase lost retained or appended measurements.'

        # Recreate the older failed state and manually replay its series on a base
        # that has advanced again since the original verification sync.
        $recoveryTask.status = 'failed'
        $recoveryTask.backgroundSession.state = 'done'
        $recoveryTask.resultRecordedAt = $task.resultRecordedAt
        $appendFailure = 'Worker commit series is invalid: Rework must append commits after the retained task history.'
        $recoveryTask.error = $appendFailure
        Save-SeriesTask $context $recoveryTask
        $null = Invoke-SeriesScript 'reconcile-worker-sessions.ps1' @('-Repository', $repository, '-ClaudeCommand', 'missing-factory-claude-fixture')
        Assert-Series ((Read-FactoryJson -Path $context.statePath).tasks[0].status -eq 'failed') 'Reconciliation adopted the legacy failure without a fresh test report.'
        $developmentFile = "$($case.name)-recovery-base.txt"
        Set-Content -LiteralPath (Join-Path $repository $developmentFile) -Value 'more development work'
        & git -C $repository add $developmentFile
        & git -C $repository commit -m 'chore: advance develop again' | Out-Null
        & git -C $repository push origin develop | Out-Null
        $recoveryBase = (& git -C $repository rev-parse HEAD).Trim()
        & git -C $worktree rebase --onto $recoveryBase $newBase | Out-Null
        Assert-Series ($LASTEXITCODE -eq 0) "Could not replay the $($case.name) series on the latest development base."
        $recoveryHead = (& git -C $worktree rev-parse HEAD).Trim()
        $recoverySeries = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $recoveryHead -BaseRef $recoveryBase

        & git -C $worktree diff --check "$recoveryBase..$recoveryHead"
        Assert-Series ($LASTEXITCODE -eq 0) "Replayed $($case.name) fixture has whitespace errors."
        $reportPath = Join-Path $context.sessionsPath "$($case.name)-recovery-tests.json"
        Write-FactoryJsonAtomic -Path $reportPath -Value ([pscustomobject]@{ tests = $result.tests })
        $lease = Invoke-SeriesScript 'test-lease.ps1' @('-Action', 'acquire', '-Repository', $repository, '-TaskId', 'series-task', '-Phase', 'review', '-OwnerPid', [string]$PID, '-NoHeartbeat')
        try {
            $finalizeArgs = @('-Repository', $repository, '-TaskId', 'series-task', '-Action', 'finalize', '-LeaseToken', [string]$lease.token)
            $recoveryTask.error = 'Unrelated worker failure.'
            Save-SeriesTask $context $recoveryTask
            $failure = try { $null = Invoke-SeriesScript 'sync-task.ps1' ($finalizeArgs + @('-TestsPath', $reportPath)) } catch { $_.Exception.Message }
            Assert-Series ($failure -match 'finalize requires' -and (Test-Path -LiteralPath $reportPath)) 'Finalize allowed an unrelated task failure.'

            $recoveryTask.error = $appendFailure
            $recoveryTask.pr.commit = $recoveryHead
            Save-SeriesTask $context $recoveryTask
            $failure = try { $null = Invoke-SeriesScript 'sync-task.ps1' ($finalizeArgs + @('-TestsPath', $reportPath)) } catch { $_.Exception.Message }
            Assert-Series ($failure -match 'finalize requires' -and (Test-Path -LiteralPath $reportPath)) 'Finalize allowed a PR that no longer matched the retained task commit.'

            $recoveryTask.pr.commit = $correctedHead
            Save-SeriesTask $context $recoveryTask
            $failure = try { $null = Invoke-SeriesScript 'sync-task.ps1' $finalizeArgs } catch { $_.Exception.Message }
            Assert-Series ($failure -match 'requires a test-results JSON file') "$($case.name) rework recovery did not require a test report: $failure"

            # Keep the same final tree and commit count, but make the first commit
            # absorb the second one's change and leave the second commit empty.
            $wrongHead = $recoveryBase
            $trees = @($recoverySeries.commits | ForEach-Object { "$($_)^{tree}" })
            $trees[0] = $trees[1]
            foreach ($tree in $trees) {
                $wrongHead = (& git -C $worktree commit-tree $tree -p $wrongHead -m 'rewritten fixture commit').Trim()
            }
            & git -C $worktree reset --hard $wrongHead | Out-Null
            $failure = try { $null = Invoke-SeriesScript 'sync-task.ps1' ($finalizeArgs + @('-TestsPath', $reportPath)) } catch { $_.Exception.Message }
            $stillFailed = (Read-FactoryJson -Path $context.statePath).tasks[0]
            Assert-Series ($failure -match 'requires the retained task series' -and $stillFailed.status -eq 'failed' -and
                $stillFailed.commit -eq $correctedHead -and (Test-Path -LiteralPath $reportPath)) "Finalize adopted a reordered $($case.name) rework prefix."

            & git -C $worktree reset --hard $recoveryHead | Out-Null
            $final = Invoke-SeriesScript 'sync-task.ps1' ($finalizeArgs + @('-TestsPath', $reportPath))
        } finally {
            $null = Invoke-SeriesScript 'test-lease.ps1' @('-Action', 'release', '-Repository', $repository, '-Token', [string]$lease.token)
        }
        $task = (Read-FactoryJson -Path $context.statePath).tasks[0]
        Assert-Series ($final.adoptedResolvedHead -and $task.status -eq 'awaiting-review' -and $task.commit -eq $recoveryHead -and
            $task.workerResult.baseCommit -eq $recoveryBase -and @($task.workerResult.tests).Count -eq 1 -and
            -not $task.error -and -not $task.reworkCause -and -not $task.reworkRequestedAt -and
            $task.pr.commit -eq $correctedHead -and $null -eq $task.review -and $null -eq $task.approval) "Finalize did not return the recovered $($case.name) rework to fresh review."
        $newBase = $recoveryBase
    }
    Write-Output 'Commit series, synchronization, review, and append-only rework passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $savedSessionRegistry
    $resolvedRoot = [IO.Path]::GetFullPath($fixtureRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    if ($resolvedRoot.StartsWith($tempRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedRoot) -like 'factory-commit-series-*') {
        Remove-Item -LiteralPath $resolvedRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
