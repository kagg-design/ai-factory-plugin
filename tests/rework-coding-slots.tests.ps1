#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')

function Assert-ReworkSlots($State, [int]$Expected, [string]$Step) {
    $count = Get-FactoryLaunchedWorkerCount $State
    if ($count -ne $Expected) {
        throw "$Step expected $Expected occupied coding slots, got $count."
    }
}

function New-ReworkSlotTask([string]$Runtime) {
    $commit = 'a' * 40
    return [pscustomobject]@{
        id = "fixture-$Runtime"
        status = 'running'
        attempts = 2
        reworkRequestedAt = '2026-12-12T14:57:43.0000000Z'
        reworkInstructionsDeliveredAt = '2026-12-12T14:58:16.0000000Z'
        pendingInstructions = $null
        commit = $commit
        workerResult = [pscustomobject]@{ status = 'completed'; commit = $commit }
        resultRecordedAt = '2026-12-12T14:57:11.0000000Z'
        backgroundSession = [pscustomobject]@{
            runtime = $Runtime
            id = "$Runtime-rework"
            state = 'working'
            startedAt = '2026-12-12T14:58:16.0000000Z'
        }
        reviewer = [pscustomobject]@{ runtime = 'google'; model = 'fixture' }
        review = $null
        approval = $null
    }
}

& {
    foreach ($runtime in @('google','claude','codex')) {
        $task = New-ReworkSlotTask $runtime
        $state = [pscustomobject]@{tasks=@($task)}
        Assert-ReworkSlots $state 1 "$runtime rework with a retained result"
        if (-not (Test-FactoryTaskHasValidatedResult $task)) { throw 'Lost the retained Git result.' }
        foreach ($status in @('starting','planning','awaiting-input','running')) {
            $task.status = $status
            Assert-ReworkSlots $state 1 "$runtime $status"
        }
        foreach ($ended in @('done','stopped','failed')) {
            $task.backgroundSession.state = $ended
            Assert-ReworkSlots $state 0 "$runtime $ended"
        }
        $task.backgroundSession.state = 'working'
        $task.status = 'awaiting-review'
        if (Test-FactoryPendingReview $task) { throw 'The old commit became eligible for a review during rework.' }
        # Reconciliation accepts the new result and clears the rework marker
        # while the runtime may still report a resident session.
        $task.commit = 'b' * 40
        $task.workerResult.commit = $task.commit
        $task.reworkRequestedAt = $null
        $task.resultRecordedAt = '2026-12-12T15:00:25.0000000Z'
        Assert-ReworkSlots $state 0 "$runtime completed rework"
        if (-not (Test-FactoryPendingReview $task) -or (Test-FactoryReviewWorkerClosed $task)) {
            throw 'Pending review and worker closure must be independent.'
        }
        $task.backgroundSession.state = 'done'
        if (-not (Test-FactoryReviewWorkerClosed $task)) { throw 'Completed worker still blocks review.' }
        $task.backgroundSession = $null
        $task.status = 'starting'
        $task.reworkRequestedAt = '2026-12-12T15:01:00.0000000Z'
        Assert-ReworkSlots $state 0 "$runtime reserved without a worker"
    }

    $state = [pscustomobject]@{tasks=@(
        (New-ReworkSlotTask 'google')
        (New-ReworkSlotTask 'codex')
        [pscustomobject]@{status='queued';id='waiting'}
    )}
    $state.tasks[1].status = 'queued'
    $state.tasks[1].backgroundSession = $null
    Assert-ReworkSlots $state 1 'One slot with two queued tasks'
    $state.tasks[1] = New-ReworkSlotTask 'codex'
    $restored = $state | ConvertTo-Json -Depth 10 | ConvertFrom-Json -DateKind String
    Assert-ReworkSlots $restored 2 'Two live reworks after scheduler restart'
    $restored.tasks[0].backgroundSession.state = 'done'
    Assert-ReworkSlots $restored 1 'Last remaining rework'
    $restored.tasks[1].backgroundSession.state = 'done'
    Assert-ReworkSlots $restored 0 'All reworks closed'
}

Write-Host 'Rework slot accounting passed for Google, Claude and Codex.'
