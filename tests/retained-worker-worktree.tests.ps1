#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'worker-worktree-fixture.ps1')

Invoke-WorktreeFixture {
    $other = Invoke-WorktreeGit @('commit-tree', $tree, '-m', 'unrelated root')
    Set-Content -LiteralPath (Join-Path $repository '.git/info/exclude') -Value 'fixture-marker'
    Set-Content -LiteralPath (Join-Path $repository 'fixture-marker') -Value 'must not be copied'
    $old = New-WorktreeTask 'legacy' $legacy
    $old.status = 'held'
    $old.holdReason = 'background session stopped without a FACTORY_RESULT'
    $old.backgroundSession = [pscustomobject]@{ id = 'fixture-stopped'; state = 'stopped' }
    $split = New-WorktreeTask 'split'
    $split.status = 'held'
    $split.holdReason = $old.holdReason
    $split.backgroundSession = [pscustomobject]@{ id = 'split-stopped'; state = 'stopped' }
    $valid = New-WorktreeTask 'related'
    $unregistered = New-WorktreeTask 'unregistered'
    $wrong = New-WorktreeTask 'wrong-branch'
    $null = New-Item -ItemType Directory -Path $unregistered.worktree
    foreach ($task in @($old, $split, $valid, $wrong)) {
        $base = if ($task.id -eq 'split') { $other } else { $tip }
        $null = Invoke-WorktreeGit @('worktree', 'add', '-b', $task.branch, $task.worktree, $base)
    }
    $wrong.branch = $valid.branch
    Save-WorktreeTasks @($old, $split, $valid, $unregistered, $wrong)

    foreach ($task in @($old, $unregistered, $wrong)) {
        $retry = Invoke-WorktreeScript task-action $task.id @('-Action', 'retry')
        $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
        Assert-WorktreeFixture ($retry.exitCode -ne 0 -and $saved.status -eq $task.status) "Retry accepted $($task.id): $($retry.output)"
    }
    Assert-WorktreeFixture ((Get-FactoryTask (Read-FactoryJson $context.statePath) $old.id).backgroundSession.id -eq 'fixture-stopped') 'Retry lost the stopped session.'
    $lease = & (Join-Path $PluginRoot 'scripts/test-lease.ps1') -Repository $repository -TaskId $old.id -Action acquire -Phase verify -OwnerPid $PID -NoHeartbeat |
        ConvertFrom-Json -DateKind String
    try {
        $sync = Invoke-WorktreeScript sync-task $old.id @('-Action', 'prepare', '-LeaseToken', $lease.token)
        Assert-WorktreeFixture ($sync.exitCode -ne 0 -and $sync.output -match 'outside') "Sync accepted legacy path: $($sync.output)"
    } finally {
        $null = & (Join-Path $PluginRoot 'scripts/test-lease.ps1') -Repository $repository -TaskId $old.id -Action release -Token $lease.token
    }

    $retry = Invoke-WorktreeScript task-action $split.id @('-Action', 'retry')
    $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $split.id
    Assert-WorktreeFixture ($retry.exitCode -ne 0 -and $saved.status -eq 'blocked' -and $saved.backgroundSession.id -eq 'split-stopped' -and
        $saved.error -match 'no common ancestor.*main.*factory reject split') "Retry missed unrelated history: $($retry.output)"
    $retry = Invoke-WorktreeScript task-action $valid.id @('-Action', 'retry')
    Assert-WorktreeFixture ($retry.exitCode -eq 0 -and ($retry.stdout | ConvertFrom-Json).status -eq 'queued') "Related retry failed: $($retry.output)"

    $rework = New-WorktreeTask 'rework'
    $rework.status = 'failed'
    $rework.commit = $other
    $rework.workerResult = [pscustomobject]@{ commit = $other }
    Set-FactoryProperty $rework 'launchFailedAt' (Get-FactoryUtcTimestamp)
    Set-FactoryProperty $rework 'reworkRequestedAt' (Get-FactoryUtcTimestamp)
    Set-FactoryProperty $rework 'pendingInstructions' 'Preserve findings'
    $null = Invoke-WorktreeGit @('worktree', 'add', '-b', $rework.branch, $rework.worktree, $other)
    Save-WorktreeTasks @($rework)
    $retry = Invoke-WorktreeScript task-action $rework.id @('-Action', 'retry')
    $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $rework.id
    Assert-WorktreeFixture ($retry.exitCode -ne 0 -and $saved.status -eq 'blocked' -and $saved.workerResult.commit -ceq $other -and
        $saved.pendingInstructions -eq 'Preserve findings') "Rework bypassed history or lost delivery: $($retry.output)"

    # A queued task can bypass retry, and a fetch can expose a rewrite since retry.
    $queuedOld = New-WorktreeTask 'queued-old' $legacy
    $queuedSplit = New-WorktreeTask 'queued-split'
    $branchOnly = New-WorktreeTask 'branch-only'
    foreach ($task in @($queuedOld, $queuedSplit, $branchOnly)) {
        $task.status = 'queued'
        $base = if ($task.id -eq 'queued-old') { $tip } else { $other }
        $null = Invoke-WorktreeGit @('branch', $task.branch, $base)
        if ($task.id -ne 'branch-only') { $null = Invoke-WorktreeGit @('worktree', 'add', $task.worktree, $task.branch) }
    }
    Save-WorktreeTasks @($queuedOld, $queuedSplit, $branchOnly)
    foreach ($task in @($queuedOld, $queuedSplit, $branchOnly)) {
        $null = Invoke-WorktreeGit @('update-ref', 'refs/remotes/offline/main', $other)
        $launch = Invoke-WorktreeScript start-worker-session $task.id
        $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
        Assert-WorktreeFixture ($launch.exitCode -ne 0 -and -not $saved.backgroundSession -and -not $saved.launchProcessId -and
            -not (Test-Path -LiteralPath (Join-Path $task.worktree 'fixture-marker'))) "Launch prepared $($task.id): $($launch.output)"
        if ($task.id -eq 'queued-old') {
            Assert-WorktreeFixture ($saved.error -match 'outside.*factory inspect queued-old') "Wrong location error: $($saved.error)"
        } else {
            Assert-WorktreeFixture ($saved.status -eq 'blocked' -and $saved.error -match "no common ancestor.*main.*factory reject $($task.id)") "Wrong history error: $($saved.error)"
        }
    }
    Assert-WorktreeFixture (-not (Test-Path -LiteralPath $branchOnly.worktree)) 'Launch created a worktree for an unrelated retained branch.'
    Write-Output 'Retained retry, launch, sync, ownership and development history tests passed.'
}
