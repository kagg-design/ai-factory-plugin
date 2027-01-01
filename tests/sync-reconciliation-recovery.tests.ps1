#requires -Version 7.6
param(
    [string]$PluginRoot = (Split-Path -Parent $PSScriptRoot),
    [ValidateSet('All', 'Recovery', 'MissingReview', 'LateFailure', 'Replay', 'CiReplay')][string]$Case = 'All'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'worker-reconciliation.helpers.ps1')
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')

function Invoke-RecoveryGit {
    param([string]$Path, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess git (@('-C', $Path) + $Arguments)
    if ($run.exitCode -ne 0) { throw $run.output }
    return $run.stdout.Trim()
}

function Invoke-RecoveryScript {
    param([string]$Name, [string[]]$Arguments, [string]$ExpectedError = '')
    $run = Invoke-FactoryNativeProcess pwsh (@('-NoProfile', '-File', (Join-Path $PluginRoot "scripts/$Name"), '-Repository', $repository) + $Arguments) `
        -Environment @{ NO_COLOR = '1'; COLUMNS = '300' }
    if ($ExpectedError) {
        if ($run.exitCode -eq 0 -or $run.output -notlike "*$ExpectedError*") { throw "Expected '$ExpectedError' from $Name. $($run.output)" }
    } elseif ($run.exitCode -ne 0) {
        throw "$Name failed. $($run.output)"
    } else {
        return $run.stdout | ConvertFrom-Json -DateKind String
    }
}

function New-RecoveryCommit {
    param([string]$Path, [string]$Message)
    $null = Invoke-RecoveryGit $Path @('add', '--all')
    $tree = Invoke-RecoveryGit $Path @('write-tree')
    $parent = Invoke-FactoryNativeProcess git @('-C', $Path, 'rev-parse', '--verify', 'HEAD')
    $parentArgs = if ($parent.exitCode -eq 0) { @('-p', $parent.stdout.Trim()) } else { @() }
    $commit = Invoke-RecoveryGit $Path (@('commit-tree', $tree, '-m', $Message) + $parentArgs)
    $null = Invoke-RecoveryGit $Path @('update-ref', 'HEAD', $commit)
    return $commit
}

function Save-RecoveryState {
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-sync-recovery-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$savedFactoryHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'factory-home'
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    $null = Invoke-RecoveryGit $repository @('init', '-b', 'develop')
    $null = Invoke-RecoveryGit $repository @('config', 'user.name', 'Factory Fixture')
    $null = Invoke-RecoveryGit $repository @('config', 'user.email', 'fixture@example.invalid')
    # The configured remote is this disposable repository itself. Fetches only
    # read fixture refs, and the test never contacts a PR service.
    $null = Invoke-RecoveryGit $repository @('remote', 'add', 'origin', $repository)
    Set-Content -LiteralPath (Join-Path $repository 'help.txt') -Value 'base'
    $base = New-RecoveryCommit $repository 'Fixture base'
    $null = Invoke-RecoveryGit $repository @('fetch', 'origin', 'develop')
    $context = Invoke-RecoveryScript 'project-context.ps1' @('-Initialize')
    $config = Read-FactoryJson $context.configPath
    $config.productionBranch = ''
    Set-FactoryProperty $config 'commitSize' ([pscustomobject]@{ target = 5; limit = 10; enforce = $true })
    Write-FactoryJsonAtomic $context.configPath $config
    $branch = 'factory-worker/recovery'
    $worktree = Join-Path $context.worktreeRoot 'recovery'
    $null = Invoke-RecoveryGit $repository @('worktree', 'add', '-b', $branch, $worktree, $base)
    $null = Invoke-RecoveryGit $worktree @('branch', '--set-upstream-to=origin/develop', $branch)
    Set-Content -LiteralPath (Join-Path $worktree 'help.txt') -Value 'task'
    $first = New-RecoveryCommit $worktree 'Update help'
    Set-Content -LiteralPath (Join-Path $worktree 'accepted.txt') -Value (1..30)
    $head = New-RecoveryCommit $worktree 'Accepted before the size gate'
    $tests = @([pscustomobject]@{ command = 'fixture check'; status = 'passed'; summary = 'Passed.' })
    $task = [pscustomobject]@{
        id = 'recovery'; status = 'awaiting-review'; publicationMode = 'pr'; branch = $branch; worktree = $worktree
        commit = $head; resultRecordedAt = Get-FactoryUtcTimestamp; review = $null; approval = $null; error = $null
        backgroundSession = [pscustomobject]@{ id = 'fixture'; sessionId = 'session-fixture'; runtime = 'claude'; state = 'working' }
        pr = [pscustomobject]@{ number = 1; status = 'open'; commit = $head }
        workerResult = [pscustomobject]@{
            taskId = 'recovery'; status = 'completed'; commit = $head; baseCommit = $base; commits = @($first, $head)
            branch = $branch; worktree = $worktree; tests = $tests
        }
    }
    $state = Read-FactoryJson $context.statePath
    $state.tasks = @($task)
    Save-RecoveryState
    $reportPath = Join-Path $context.sessionsPath 'fixture-tests.json'
    Write-FactoryJsonAtomic $reportPath @{ tests = $tests }
    $lease = Enter-TestWorkerLease $context $task.id review
    try {
        $finalize = @('-TaskId', $task.id, '-Action', 'finalize', '-LeaseToken', $lease.token, '-TestsPath', $reportPath)
        if ($Case -ne 'Replay') {
            $reviewPath = Join-Path $context.sessionsPath 'fixture-review.json'
            Write-FactoryJsonAtomic $reviewPath @{
                commit = $head; verdict = 'approved'; summary = 'Fixture review'; riskNotes = @(); humanCall = @{ required = $false }
            }
            $null = Invoke-RecoveryScript 'record-review.ps1' @('-TaskId', $task.id, '-ReviewPath', $reviewPath)
            $null = Invoke-RecoveryScript 'task-action.ps1' @('-TaskId', $task.id, '-Action', 'go')
            $state = Read-FactoryJson $context.statePath
            $task = $state.tasks[0]
            $approved = $task | ConvertTo-Json -Depth 50 -Compress
        }
        if ($Case -in @('All', 'Recovery', 'MissingReview', 'LateFailure')) {
            $eventDirectory = Join-Path $context.eventsPath $task.id
            $null = New-Item -ItemType Directory -Path $eventDirectory -Force
            Write-FactoryJsonAtomic (Join-Path $eventDirectory 'latest-result.json') @{
                sessionId = $task.backgroundSession.sessionId; capturedAt = Get-FactoryUtcTimestamp; payload = $task.workerResult
            }
            Set-FactoryProperty $task 'commitSizeCorrection' ([pscustomobject]@{ capturedAt = Get-FactoryUtcTimestamp })
            Save-RecoveryState
            $stopTaskId = $task.id
            $null = Invoke-TestWorkerReconciliation $context -WorkerStopTaskId $stopTaskId
            $state = Read-FactoryJson $context.statePath
            $task = $state.tasks[0]
            if ($task.status -ne 'failed' -or $task.error -notlike 'Reconciliation failed*sessionId*') {
                throw "Fixture did not trigger the reconciliation exception. Status $($task.status). $($task.error)"
            }
            Set-FactoryProperty $task 'commitSizeCorrection' $null
            $task.backgroundSession.state = 'done'
            Save-RecoveryState
            $null = Invoke-TestWorkerReconciliation $context -WorkerStopTaskId $stopTaskId
            $reconciliationError = $task.error
            $task.error = 'Unrelated worker failure.'
            Save-RecoveryState
            Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'finalize requires'
            $task.error = $reconciliationError
            $task.pr.commit = $first
            Save-RecoveryState
            Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'finalize requires'
            $task.pr.commit = $head
            Save-RecoveryState
            $null = Invoke-RecoveryGit $worktree @('reset', '--hard', $first)
            Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'differs from recorded commit'
            $null = Invoke-RecoveryGit $worktree @('reset', '--hard', $head)
            $planHash = $task.approval.planHash
            $task.approval.planHash = 'different-plan'
            Save-RecoveryState
            Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'does not match its immutable review plan'
            $task.approval.planHash = $planHash
            Save-RecoveryState
            $result = Invoke-RecoveryScript 'sync-task.ps1' $finalize
            $state = Read-FactoryJson $context.statePath
            $task = $state.tasks[0]
            if ($result.status -ne 'approved' -or $task.status -ne 'approved' -or $task.error) {
                throw 'Finalize did not restore the approved task.'
            }
            $before = $approved | ConvertFrom-Json -DateKind String
            foreach ($field in @('commit', 'workerResult', 'review', 'approval', 'pr', 'mergeGate')) {
                if ((Get-FactoryNestedValue $task $field | ConvertTo-Json -Depth 50 -Compress) -cne
                    (Get-FactoryNestedValue $before $field | ConvertTo-Json -Depth 50 -Compress)) {
                    throw "Recovery changed $field."
                }
            }

            if ($Case -in @('All', 'MissingReview')) {
                $recovered = $task | ConvertTo-Json -Depth 50 -Compress
                foreach ($missing in @('both', 'review', 'approval')) {
                    $task = $recovered | ConvertFrom-Json -DateKind String
                    $state.tasks = @($task)
                    $task.status = 'failed'
                    $task.error = $reconciliationError
                    if ($missing -in @('both', 'review')) { $task.review = $null }
                    if ($missing -in @('both', 'approval')) { $task.approval = $null }
                    Save-RecoveryState
                    if ($missing -eq 'both') {
                        Write-FactoryJsonAtomic $reportPath @{ tests = @(@{ command = 'fixture check'; status = 'failed'; summary = 'Failed.' }) }
                        Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'Sync check failed'
                        Write-FactoryJsonAtomic $reportPath @{ tests = $tests }
                        Set-FactoryProperty $task 'holdReason' 'held by operator'
                        Save-RecoveryState
                        Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'finalize requires'
                        Set-FactoryProperty $task 'holdReason' $null
                        Set-FactoryProperty $task 'reworkRequestedAt' (Get-FactoryUtcTimestamp)
                        Save-RecoveryState
                        Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'finalize requires'
                        Set-FactoryProperty $task 'reworkRequestedAt' $null
                        Save-RecoveryState
                    }
                    Write-FactoryJsonAtomic $reportPath @{ tests = $tests }
                    $result = Invoke-RecoveryScript 'sync-task.ps1' $finalize
                    $after = (Read-FactoryJson $context.statePath).tasks[0]
                    if ($result.status -ne 'awaiting-review' -or $after.status -ne 'awaiting-review' -or $after.error -or
                        $null -ne $after.review -or $null -ne $after.approval -or $after.commit -cne $head) {
                        throw "Finalize did not return a task missing $missing to fresh review."
                    }
                    foreach ($field in @('workerResult', 'pr', 'mergeGate')) {
                        if ((Get-FactoryNestedValue $after $field | ConvertTo-Json -Depth 50 -Compress) -cne
                            (Get-FactoryNestedValue $task $field | ConvertTo-Json -Depth 50 -Compress)) {
                            throw "Fresh-review recovery changed $field."
                        }
                    }
                    if (Test-Path -LiteralPath $reportPath) { throw 'Recovery did not consume the test report.' }
                    Invoke-RecoveryScript 'task-action.ps1' @('-TaskId', $task.id, '-Action', 'go') -ExpectedError 'has no approved formal review'
                }
                $state = Read-FactoryJson $context.statePath
                $task = $state.tasks[0]
            }

            if ($Case -in @('All', 'LateFailure')) {
                $task = $approved | ConvertFrom-Json -DateKind String
                $state.tasks = @($task)
                Save-RecoveryState
                $time = [DateTime]::UtcNow
                Write-FactoryJsonAtomic (Join-Path $eventDirectory 'latest-result.json') @{
                    sessionId = $task.backgroundSession.sessionId; capturedAt = $time.ToString('o'); payload = $task.workerResult
                }
                # A malformed follow-up marker fails after the newer result has passed Git validation.
                $latestPath = Join-Path $eventDirectory 'latest.json'
                $latestEvent = @{
                    sessionId = $task.backgroundSession.sessionId; capturedAt = $time.AddSeconds(1).ToString('o')
                    kind = 'invalid-marker'; transcriptPath = ''; lastAssistantMessage = ''; payload = @{ marker = 'FACTORY_RESULT' }
                }
                Write-FactoryJsonAtomic $latestPath $latestEvent
                $null = Invoke-TestWorkerReconciliation $context -WorkerStopTaskId $stopTaskId
                $state = Read-FactoryJson $context.statePath
                $task = $state.tasks[0]
                if ($task.status -ne 'failed' -or $task.error -notlike 'Reconciliation failed*property ''error''*') {
                    throw "Fixture did not trigger the follow-up exception. Status $($task.status). $($task.error)"
                }
                foreach ($field in @('review', 'approval', 'commit', 'workerResult', 'resultRecordedAt', 'pr', 'mergeGate')) {
                    if ((Get-FactoryNestedValue $task $field | ConvertTo-Json -Depth 50 -Compress) -cne
                        (Get-FactoryNestedValue $before $field | ConvertTo-Json -Depth 50 -Compress)) {
                        throw "Reconciliation exception changed the accepted $field."
                    }
                }
                $latestEvent.payload.error = 'Fixture marker parse error.'
                Write-FactoryJsonAtomic $latestPath $latestEvent
                $null = Invoke-TestWorkerReconciliation $context -WorkerStopTaskId $stopTaskId
                $state = Read-FactoryJson $context.statePath
                $task = $state.tasks[0]
                if ($task.status -ne 'awaiting-review' -or $task.error -or $null -ne $task.review -or $null -ne $task.approval) {
                    throw 'Successful reconciliation did not require fresh review of the newer result.'
                }
            }
        }

        if ($Case -in @('All', 'CiReplay')) {
            # The open PR and accepted result already include the second commit.
            # A CI rework can have nothing left to change when verification rebases it.
            $ciTask = $approved | ConvertFrom-Json -DateKind String
            $ciTask.status = 'running'
            $ciTask.review = $null
            $ciTask.approval = $null
            $ciTask.reworkRequestedAt = Get-FactoryUtcTimestamp
            Set-FactoryProperty $ciTask 'reworkCause' 'pr-ci-failure'
            $ciTask.backgroundSession.sessionId = 'ci-replay-session'
            $state.tasks = @($ciTask)
            Save-RecoveryState
            Set-Content -LiteralPath (Join-Path $repository 'advance.txt') -Value 'unrelated development change'
            $advanced = New-RecoveryCommit $repository 'Advance develop after PR approval'
            $prepared = Invoke-RecoveryScript 'sync-task.ps1' @('-TaskId', $ciTask.id, '-Action', 'prepare', '-LeaseToken', $lease.token)
            $series = Get-FactoryTaskCommitSeries $worktree $prepared.commit 'origin/develop'
            if ($prepared.oldCommit -cne $head -or $series.baseCommit -cne $advanced -or $series.commits.Count -ne 2) {
                throw 'Expected verification to replay both retained commits on new development.'
            }
            $ciTask.reworkCause = $null
            if (Test-FactoryReworkRetainsHistory $ciTask $series) { throw 'Operator rework accepted a replay without an append.' }
            $ciTask.reworkCause = 'pr-ci-failure'
            $ciTask.pr.commit = $first
            if (Test-FactoryReworkRetainsHistory $ciTask $series) { throw 'CI replay accepted a different PR head.' }
            $ciTask.pr.commit = $head

            $payload = @{ taskId = $ciTask.id; status = 'completed'; branch = $branch; worktree = $worktree; commit = $prepared.commit; tests = $tests }
            $eventDirectory = Join-Path $context.eventsPath $ciTask.id
            $null = New-Item -ItemType Directory -Path $eventDirectory -Force
            Write-FactoryJsonAtomic (Join-Path $eventDirectory 'latest-result.json') @{
                sessionId = $ciTask.backgroundSession.sessionId; capturedAt = Get-FactoryUtcTimestamp; payload = $payload
            }
            $null = Invoke-RecoveryScript 'reconcile-worker-sessions.ps1' @('-WorkerStopTaskId', $ciTask.id)
            $reconciled = (Read-FactoryJson $context.statePath).tasks[0]
            if ($reconciled.status -ne 'awaiting-review') { throw "CI replay rejected by reconciliation. $($reconciled.error)" }

            # Recover a failure recorded by older versions without a verification marker.
            $ciTask.status = 'failed'
            $ciTask.backgroundSession.state = 'done'
            $ciTask.error = 'Worker commit series is invalid: Rework must append commits after the retained task history.'
            Save-RecoveryState
            Write-FactoryJsonAtomic $reportPath @{ tests = $tests }
            # Same final tree and count, but the first commit now contains both changes.
            $tree = Invoke-RecoveryGit $worktree @('rev-parse', 'HEAD^{tree}')
            $combined = Invoke-RecoveryGit $worktree @('commit-tree', $tree, '-p', $advanced, '-m', 'Combined changes')
            $empty = Invoke-RecoveryGit $worktree @('commit-tree', $tree, '-p', $combined, '-m', 'Empty change')
            $null = Invoke-RecoveryGit $worktree @('reset', '--hard', $empty)
            Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'requires the retained task series'
            $null = Invoke-RecoveryGit $worktree @('reset', '--hard', $prepared.commit)
            $null = Invoke-RecoveryScript 'sync-task.ps1' $finalize
            $finalized = (Read-FactoryJson $context.statePath).tasks[0]
            foreach ($after in @($reconciled, $finalized)) {
                if ($after.status -ne 'awaiting-review' -or $after.commit -cne $prepared.commit -or $after.pr.commit -cne $head -or
                    $after.workerResult.baseCommit -cne $advanced -or $after.workerResult.commits.Count -ne 2 -or
                    $after.review -or $after.approval -or $after.error -or $after.reworkCause -or $after.reworkRequestedAt) {
                    throw 'CI replay did not return the full series to fresh review with the old PR head intact.'
                }
            }
            $state.tasks = @($task)
        }

        if ($Case -in @('All', 'Replay')) {
            $task.status = 'awaiting-review'
            $task.review = $null
            $task.approval = $null
            $task.backgroundSession.state = 'done'
            Save-RecoveryState
            $acceptedState = $state | ConvertTo-Json -Depth 50 -Compress
            Set-Content -LiteralPath (Join-Path $repository 'help.txt') -Value 'develop'
            $newBase = New-RecoveryCommit $repository 'Advance develop with conflicting help text'
            $null = Invoke-RecoveryGit $worktree @('reset', '--hard', $newBase)
            Set-Content -LiteralPath (Join-Path $worktree 'help.txt') -Value 'resolved task and develop changes'
            $null = New-RecoveryCommit $worktree 'Update help'
            Set-Content -LiteralPath (Join-Path $worktree 'accepted.txt') -Value (1..30)
            $replayed = New-RecoveryCommit $worktree 'Accepted before the size gate'
            $null = Invoke-RecoveryGit $worktree @('reset', '--hard', "$replayed^")
            Set-Content -LiteralPath (Join-Path $worktree 'accepted.txt') -Value (1..31)
            $altered = New-RecoveryCommit $worktree 'Accepted before the size gate'
            Write-FactoryJsonAtomic $reportPath @{ tests = $tests }
            Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError $altered
            $null = Invoke-RecoveryGit $worktree @('reset', '--hard', $replayed)
            Set-Content -LiteralPath (Join-Path $worktree 'new.txt') -Value (1..20)
            $extra = New-RecoveryCommit $worktree 'New oversized change'
            Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError $extra
            $null = Invoke-RecoveryGit $worktree @('reset', '--hard', $replayed)
            $result = Invoke-RecoveryScript 'sync-task.ps1' $finalize
            $task = (Read-FactoryJson $context.statePath).tasks[0]
            $sizes = @($task.workerResult.commitSizes)
            if ($result.commit -ne $replayed -or $task.status -ne 'awaiting-review' -or
                $sizes.Count -ne 1 -or $sizes[0].measured -ne 2 -or $sizes[0].commit -eq $replayed) {
                throw 'Finalize did not retain the accepted replay and measure the conflict resolution.'
            }

            # Also replay the large commit when taking the task's side resolves
            # a conflict in that commit itself.
            $state = $acceptedState | ConvertFrom-Json -DateKind String
            Save-RecoveryState
            Set-Content -LiteralPath (Join-Path $repository 'accepted.txt') -Value 'upstream version'
            $newBase = New-RecoveryCommit $repository 'Develop adds a competing file'
            $null = Invoke-RecoveryGit $worktree @('reset', '--hard', $newBase)
            Set-Content -LiteralPath (Join-Path $worktree 'help.txt') -Value 'resolved task and develop changes'
            $null = New-RecoveryCommit $worktree 'Update help'
            Set-Content -LiteralPath (Join-Path $worktree 'accepted.txt') -Value (1..30)
            $replayed = New-RecoveryCommit $worktree 'Accepted before the size gate'

            # A pass recorded before the sync does not certify the new HEAD,
            # and a failure recorded on the new HEAD stops finalize.
            $task = $state.tasks[0]
            $scan = [pscustomobject]@{ status = 'passed'; reason = 'scan-passed'; summary = 'Summary: clean'; exitCode = 0
                commit = $task.commit; attempt = [int](Get-FactoryNestedValue $task 'attempts' 0) }
            Set-FactoryProperty $task 'security' $scan
            Save-RecoveryState
            $skipped = @([pscustomobject]@{ command = 'fixture check'; status = 'skipped'; summary = 'Deferred.' })
            Write-FactoryJsonAtomic $reportPath @{ tests = $skipped }
            Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'requires at least one passed check'
            $scan.commit = $replayed; $scan.status = 'failed'
            Save-RecoveryState
            Write-FactoryJsonAtomic $reportPath @{ tests = $tests }
            Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'the last Factory security check failed'
            # So does an earlier failure that a later scan did not clear.
            $scan.status = 'passed'
            foreach ($mark in 'unresolvedFailure', 'clearedFailure') {
                $scan.commit = $task.commit
                Set-FactoryProperty $scan $mark $true
                Save-RecoveryState
                Invoke-RecoveryScript 'sync-task.ps1' $finalize -ExpectedError 'did not clear an earlier failure'
                $scan.PSObject.Properties.Remove($mark)
            }
            $scan.commit = $replayed
            Save-RecoveryState
            Write-FactoryJsonAtomic $reportPath @{ tests = $skipped }
            $result = Invoke-RecoveryScript 'sync-task.ps1' $finalize
            if ($result.commit -ne $replayed) { throw 'Finalize did not retain the replay resolved with the previously accepted content.' }
        }
    } finally {
        Exit-TestWorkerLease $context $lease
    }
    "Sync reconciliation recovery and replay checks passed ($Case)."
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedFactoryHome
    $resolvedFixture = [IO.Path]::GetFullPath($fixture)
    $tempPrefix = Join-Path ([IO.Path]::GetTempPath()) 'factory-sync-recovery-'
    if ($resolvedFixture.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolvedFixture)) {
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}
