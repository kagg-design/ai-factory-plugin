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

Invoke-WorktreeFixture {
    # Attempt two appended two commits, then disappeared without another result.
    $first = Invoke-WorktreeGit @('commit-tree', $tree, '-p', $tip, '-m', 'reported')
    $second = Invoke-WorktreeGit @('commit-tree', $tree, '-p', $first, '-m', 'correction')
    $third = Invoke-WorktreeGit @('commit-tree', $tree, '-p', $second, '-m', 'more work')
    $findings = 'Check both unreported commits and finish the correction.'
    $fakeClaude = Join-Path $fixture 'fake-claude.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakeClaude.cs') -OutputAssembly $fakeClaude
    foreach ($id in 'interrupted', 'advanced', 'dirty', 'current', 'pending', 'live', 'legacy', 'diverged') {
        $task = New-WorktreeTask $id
        $task.status = 'running'
        $task.attempts = 2
        $task.commit = $first
        $task.workerResult = [pscustomobject]@{ status = 'completed'; commit = $first }
        $task.backgroundSession = [pscustomobject]@{ runtime = 'claude'; id = 'missing'; state = 'blocked' }
        if ($id -in 'interrupted', 'pending', 'live', 'legacy') { Set-FactoryProperty $task reworkRequestedAt (Get-FactoryUtcTimestamp) }
        if ($id -eq 'pending') { Set-FactoryProperty $task pendingInstructions $findings }
        if ($id -eq 'live') { $task.backgroundSession.id = 'live-worker' }
        if ($id -eq 'legacy') {
            # A release before this fix already cleared the session at the wrong SHA.
            $task.status = 'awaiting-review'
            $task.backgroundSession = $null
        }
        $head = if ($id -eq 'diverged') { Invoke-WorktreeGit @('commit-tree', $tree, '-p', $tip, '-m', 'replacement') }
            elseif ($id -in 'interrupted', 'advanced', 'live', 'legacy') { $third }
            else { $first }
        $null = Invoke-WorktreeGit @('worktree', 'add', '-b', $task.branch, $task.worktree, $head)
        if ($id -eq 'dirty') { Set-Content -LiteralPath (Join-Path $task.worktree 'unfinished') -Value 'preserve' }
        Save-WorktreeTasks @($task)
    }

    $release = Invoke-WorktreeScript task-action interrupted @('-Action', 'release')
    $released = Get-FactoryTask (Read-FactoryJson $context.statePath) interrupted
    Assert-WorktreeFixture ($release.exitCode -eq 0 -and $released.status -eq 'blocked' -and -not $released.backgroundSession -and
        $released.error -match 'rework interrupted' -and $released.commit -ceq $first -and $released.workerResult.commit -ceq $first) "Stale result released for review: $($release.output)"
    $rework = Invoke-WorktreeScript task-action interrupted @('-Action', 'rework', '-Instructions', $findings, '-ClaudeCommand', (Join-Path $fixture 'absent.exe'))
    $queued = Get-FactoryTask (Read-FactoryJson $context.statePath) interrupted
    Assert-WorktreeFixture ($rework.exitCode -eq 0 -and $queued.status -eq 'queued' -and $queued.pendingInstructions -ceq $findings -and
        $queued.reworkRequestedAt -and -not $queued.backgroundSession -and $queued.commit -ceq $first -and $queued.workerResult.commit -ceq $first) "Sessionless rework failed: $($rework.output)"

    # Only the disposable fake CLI receives the launch. The remote is a local bundle.
    $launch = Invoke-WorktreeScript start-worker-session interrupted @('-ClaudeCommand', $fakeClaude)
    $running = Get-FactoryTask (Read-FactoryJson $context.statePath) interrupted
    Assert-WorktreeFixture ($launch.exitCode -eq 0 -and $running.status -eq 'running' -and $running.attempts -eq 3 -and
        $running.backgroundSession.id -eq 'test1234' -and -not $running.pendingInstructions -and $running.worktree -ceq $released.worktree -and
        $running.branch -ceq $released.branch -and (Invoke-WorktreeGit @('-C', $running.worktree, 'rev-parse', 'HEAD')) -ceq $third) "Replacement lost retained work: $($launch.output)"
    $prompt = Get-Content -Raw -LiteralPath (Join-Path $context.sessionsPath 'interrupted-a3-prompt.txt')
    Assert-WorktreeFixture ($prompt.Contains($findings) -and $prompt.Contains($first) -and $prompt.Contains('add one or more new logical commits')) 'Relaunch omitted findings or append-only instructions.'

    Assert-WorktreeFixture ($prompt -match '"Optional:" or "Unchecked:" are context, not required changes') 'Rework turned optional review notes into requirements.'

    # Without -Instructions, rework delivers the recorded review, one note per line.
    $labeled = New-WorktreeTask 'labeled'
    $labeled.status = 'awaiting-review'
    $labeled.commit = $first
    $labeled.workerResult = [pscustomobject]@{ status = 'completed'; commit = $first }
    Set-FactoryProperty $labeled review ([pscustomobject]@{
        commit = $first; verdict = 'changes-required'; summary = 'Removal loses focus.'
        riskNotes = @('Question: Should the list be sorted?', 'The export has no regression test.')
    })
    $null = Invoke-WorktreeGit @('worktree', 'add', '-b', $labeled.branch, $labeled.worktree, $first)
    Save-WorktreeTasks @($labeled)
    $rework = Invoke-WorktreeScript task-action labeled @('-Action', 'rework')
    Assert-WorktreeFixture ($rework.exitCode -eq 0) "Rework from the recorded review failed: $($rework.output)"
    $launch = Invoke-WorktreeScript start-worker-session labeled @('-ClaudeCommand', $fakeClaude)
    Assert-WorktreeFixture ($launch.exitCode -eq 0) "The recorded review was not delivered: $($launch.output)"
    $prompt = (Get-Content -Raw -LiteralPath (Join-Path $context.sessionsPath 'labeled-a2-prompt.txt')).Replace("`r`n", "`n")
    Assert-WorktreeFixture ($prompt.Contains('Review notes whose text starts with "Question:"') -and
        $prompt.Contains("`nRemoval loses focus.`n- Question: Should the list be sorted?`n- The export has no regression test.`n")) 'Rework merged a labeled review note with a required one.'

    $legacy = Invoke-WorktreeScript task-action legacy @('-Action', 'rework', '-Instructions', $findings)
    Assert-WorktreeFixture ($legacy.exitCode -eq 0 -and (Get-FactoryTask (Read-FactoryJson $context.statePath) legacy).status -eq 'queued') "Already released task stayed stranded: $($legacy.output)"
    foreach ($id in 'advanced', 'dirty', 'current', 'pending', 'diverged') {
        $release = Invoke-WorktreeScript task-action $id @('-Action', 'release')
        $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $id
        $expected = switch ($id) { 'current' { 'awaiting-review' } 'pending' { 'queued' } default { 'blocked' } }
        Assert-WorktreeFixture ($release.exitCode -eq 0 -and $saved.status -eq $expected) "Incorrect release for ${id}: $($release.output)"
        if ($id -eq 'pending') { Assert-WorktreeFixture ($saved.pendingInstructions -ceq $findings) 'Release lost undelivered instructions.' }
    }
    foreach ($id in 'dirty', 'diverged') {
        $refused = Invoke-WorktreeScript task-action $id @('-Action', 'rework', '-Instructions', $findings)
        Assert-WorktreeFixture ($refused.exitCode -ne 0 -and (Get-FactoryTask (Read-FactoryJson $context.statePath) $id).status -eq 'blocked') "Rework accepted a $id sessionless checkout."
    }

    $savedRegistry = $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = Join-Path $fixture 'sessions.tsv'
    try {
        $live = Get-FactoryTask (Read-FactoryJson $context.statePath) live
        Set-Content -LiteralPath $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE -Value "launch`tlive-worker`t$($live.worktree)`tlive`tblocked"
        $release = Invoke-WorktreeScript task-action live @('-Action', 'release', '-ClaudeCommand', $fakeClaude)
        $live = Get-FactoryTask (Read-FactoryJson $context.statePath) live
        Assert-WorktreeFixture ($release.exitCode -ne 0 -and $release.output -match 'still reported' -and $live.backgroundSession.id -eq 'live-worker') 'A stale result detached a live rework session.'
    } finally { $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $savedRegistry }
    Write-Output 'Retained release and sessionless rework tests passed.'
}
