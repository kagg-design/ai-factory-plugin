#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot), [switch]$KeepTemp)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')

function Assert-ReviewStall { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-review-stall-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$savedHome = $env:CLAUDE_FACTORY_HOME
$savedClaudeConfig = $env:CLAUDE_CONFIG_DIR
$savedRegistry = $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    & git -C $repository init -q
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the review stall fixture repository.' }
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
    $env:CLAUDE_CONFIG_DIR = Join-Path $fixture 'claude'
    $registry = Join-Path $fixture 'sessions.tsv'
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $registry
    $fakeClaude = Join-Path $fixture 'claude-fixture.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PluginRoot 'tests\FakeClaude.cs') -OutputAssembly $fakeClaude
    $context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize) | ConvertFrom-Json -DateKind String
    $old = [DateTime]::UtcNow.AddHours(-3).ToString('o')
    $resultTime = [DateTime]::UtcNow.AddHours(-4).ToString('o')
    $reworkTime = [DateTime]::UtcNow.AddHours(-2.5).ToString('o')
    $commit = 'a' * 40

    function New-StallTask { param([string]$Id, [string]$Status, [string]$SessionState)
        [pscustomobject]@{
            id = $Id; title = $Id; status = $Status; startMode = 'auto'
            worktree = $repository; branch = "factory-worker/$Id"; commit = $commit
            workerResult = [pscustomobject]@{ taskId = $Id; status = 'completed'; commit = $commit }
            review = $null; approval = $null; pr = $null; pendingInstructions = $null
            resultRecordedAt = $resultTime; reworkRequestedAt = $null
            createdAt = $old; updatedAt = $old; launchStartedAt = $old; error = $null
            backgroundSession = [pscustomobject]@{
                runtime = 'claude'; id = "background-$Id"; sessionId = "session-$Id"
                name = "worker-$Id"; state = $SessionState; startedAt = $old
                lastActivityAt = $old; transcriptPath = ''
            }
        }
    }

    $waiting = New-StallTask 'review-wait' 'awaiting-review' 'blocked'
    $waiting.review = [pscustomobject]@{ verdict = 'approved'; commit = $commit; humanCall = [pscustomobject]@{ required = $true } }
    $waiting.pr = [pscustomobject]@{ number = 117; status = 'open'; commit = $commit }
    $reworkWorking = New-StallTask 'rework-working' 'running' 'working'
    $reworkBlocked = New-StallTask 'rework-blocked' 'running' 'blocked'
    foreach ($task in @($reworkWorking, $reworkBlocked)) {
        $task.pendingInstructions = 'Deliver the requested correction.'
        $task.reworkRequestedAt = $reworkTime
    }
    $unvalidatedWait = New-StallTask 'unvalidated-wait' 'awaiting-review' 'working'
    $unvalidatedWait.workerResult = $null
    $failedWait = New-StallTask 'failed-wait' 'failed' 'stopped'
    $failedWait.review = [pscustomobject]@{ verdict = 'approved'; commit = $commit; humanCall = [pscustomobject]@{ required = $true } }
    $failedWait.pr = [pscustomobject]@{ number = 118; status = 'open'; commit = $commit }
    $failedWait.error = "stalled, no activity since $old"
    $failedRework = New-StallTask 'failed-rework' 'failed' 'stopped'
    $failedRework.review = [pscustomobject]@{ verdict = 'approved'; commit = $commit }
    $failedRework.pendingInstructions = 'Undelivered rework instructions.'
    $failedRework.reworkRequestedAt = [DateTime]::UtcNow.AddHours(-5).ToString('o')
    $failedRework.error = "stalled, no activity since $old"
    $failedReworkTimestamp = New-StallTask 'failed-rework-timestamp' 'failed' 'stopped'
    $failedReworkTimestamp.review = [pscustomobject]@{ verdict = 'approved'; commit = $commit }
    $failedReworkTimestamp.reworkRequestedAt = $reworkTime
    $failedReworkTimestamp.error = "stalled, no activity since $old"
    $wrongReview = New-StallTask 'wrong-review' 'failed' 'stopped'
    $wrongReview.review = [pscustomobject]@{ verdict = 'approved'; commit = ('b' * 40) }
    $wrongReview.error = "stalled, no activity since $old"
    $otherFailure = New-StallTask 'other-failure' 'failed' 'stopped'
    $otherFailure.review = [pscustomobject]@{ verdict = 'approved'; commit = $commit }
    $otherFailure.error = "stalled, no activity since $old; separate failure"

    # Agent View stayed blocked after launch. Only the previous attempt has a Stop event.
    $firstBlock = [DateTime]::UtcNow.AddMinutes(-31)
    $toolTime = $firstBlock.AddMinutes(20)
    $project = Join-Path $env:CLAUDE_CONFIG_DIR ('projects/' + ($repository -replace '[^a-zA-Z0-9]', '-'))
    $null = New-Item -ItemType Directory -Path $project -Force
    $workers = foreach ($id in @('active', 'working', 'committing', 'fresh', 'idle')) {
        $worker = New-StallTask $id 'running' $(if ($id -eq 'working') { 'working' } else { 'blocked' })
        $worker.commit = $worker.workerResult = $worker.resultRecordedAt = $null
        $session = $worker.backgroundSession
        $session.sessionId = [Guid]::NewGuid().ToString()
        $session.startedAt = $session.lastActivityAt = $worker.launchStartedAt = $firstBlock.AddSeconds(-5).ToString('o')
        if ($id -notin @('working', 'fresh')) { Set-FactoryProperty $session 'blockedAt' $firstBlock.ToString('o') }
        if ($id -eq 'idle') {
            # With only a known wait time, a poll must not manufacture activity.
            $session.startedAt = $session.lastActivityAt = $worker.launchStartedAt = $null
        }
        if ($id -in @('active', 'working')) {
            $path = Join-Path $project "$($session.sessionId).jsonl"
            [IO.File]::WriteAllText($path, '{"type":"assistant","message":{"content":[{"type":"tool_use"}]}}')
            [IO.File]::SetLastWriteTimeUtc($path, $toolTime)
        }
        if ($id -eq 'committing') {
            $log = Join-Path $repository ".git/logs/refs/heads/$($worker.branch)"
            $null = New-Item -ItemType File -Path $log -Force
            [IO.File]::SetLastWriteTimeUtc($log, $toolTime)
        }
        $worker
    }
    $previousId = [Guid]::NewGuid().ToString()
    $previousPath = Join-Path $project "$previousId.jsonl"
    [IO.File]::WriteAllText($previousPath, '{}')
    foreach ($id in @('active', 'idle')) {
        Write-FactoryJsonAtomic (Join-Path $context.eventsPath "$id/latest.json") ([pscustomobject]@{
            sessionId = $previousId; kind = 'message'; capturedAt = Get-FactoryUtcTimestamp; transcriptPath = $previousPath
        })
    }

    $state = Read-FactoryJson -Path $context.statePath
    $state.tasks = @($waiting, $reworkWorking, $reworkBlocked, $unvalidatedWait, $failedWait, $failedRework, $failedReworkTimestamp, $wrongReview, $otherFailure) + $workers
    $lock = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic -Path $context.statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $lock }
    $registryRows = (@($waiting, $reworkWorking, $reworkBlocked, $unvalidatedWait) + $workers) | ForEach-Object {
        "launch`t$($_.backgroundSession.id)`t$repository`t$($_.backgroundSession.name)`t$($_.backgroundSession.state)`t$($_.backgroundSession.sessionId)"
    }
    [IO.File]::WriteAllLines($registry, [string[]]$registryRows)

    $output = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts\reconcile-worker-sessions.ps1') -Repository $repository -ClaudeCommand $fakeClaude
    Assert-ReviewStall ($LASTEXITCODE -eq 0) 'Review stall reconciliation failed.'
    $state = Read-FactoryJson -Path $context.statePath
    $tasks = $state.tasks
    foreach ($id in @('active', 'working', 'committing')) {
        $worker = Get-FactoryTask $state $id
        Assert-ReviewStall ($worker.status -eq 'running') "Recent activity did not protect $id from timeout: $($worker.error)"
        Assert-ReviewStall ($worker.backgroundSession.lastActivityAt -eq $toolTime.ToString('o')) "Wrong activity time for $id before the first Stop."
        if ($id -ne 'working') {
            Assert-ReviewStall ($worker.backgroundSession.blockedAt -eq $toolTime.ToString('o')) "Stale blocked time for $id."
        }
    }
    $fresh = Get-FactoryTask $state 'fresh'
    Assert-ReviewStall ($fresh.status -eq 'running' -and (ConvertTo-FactoryUtcDateTime $fresh.backgroundSession.blockedAt) -gt $toolTime) 'A newly observed wait inherited the old task update time.'
    $idle = Get-FactoryTask $state 'idle'
    Assert-ReviewStall ($idle.status -eq 'blocked' -and $idle.inSessionWaiting.kind -eq 'blocked-timeout' -and
        $idle.holdReason -match 'remained blocked for at least 31 minute') 'An idle worker lost its timeout or reported the configured threshold instead of elapsed time.'
    $events = @(Get-FactoryOperatorActionEvents $state (Read-FactoryJson $context.configPath) | Where-Object kind -eq 'blocked')
    Assert-ReviewStall ($events.Count -eq 1 -and $events[0].taskId -eq 'idle' -and $events[0].reason -eq $idle.holdReason) 'Only the idle worker should raise the blocked timeout alert.'
    $waitingAfter = @($tasks | Where-Object id -eq 'review-wait')[0]
    Assert-ReviewStall ($waitingAfter.status -eq 'awaiting-review' -and $waitingAfter.review.verdict -eq 'approved' -and
        $waitingAfter.pr.number -eq 117 -and -not $waitingAfter.error) 'Approved review waiting for go was failed or changed.'
    foreach ($id in @('rework-working', 'rework-blocked')) {
        $task = @($tasks | Where-Object id -eq $id)[0]
        Assert-ReviewStall ($task.status -eq 'failed' -and $task.error -match '^stalled, no activity since ' -and
            $task.pendingInstructions -eq 'Deliver the requested correction.') "Active $id lost stall protection."
    }
    $unvalidatedAfter = @($tasks | Where-Object id -eq 'unvalidated-wait')[0]
    Assert-ReviewStall ($unvalidatedAfter.status -eq 'failed' -and $unvalidatedAfter.error -match '^stalled, no activity since ') 'An awaiting-review task without a completed result lost stall protection.'
    $recovered = @($tasks | Where-Object id -eq 'failed-wait')[0]
    Assert-ReviewStall ($recovered.status -eq 'awaiting-review' -and -not $recovered.error -and
        $recovered.review.verdict -eq 'approved' -and $recovered.pr.number -eq 118 -and
        $recovered.commit -eq $commit -and $recovered.workerResult.commit -eq $commit) 'Validated review wait was not safely recovered.'
    foreach ($id in @('failed-rework', 'failed-rework-timestamp', 'wrong-review')) {
        $task = @($tasks | Where-Object id -eq $id)[0]
        Assert-ReviewStall ($task.status -eq 'failed' -and $task.error -match '^stalled, no activity since ') "$id was incorrectly recovered."
    }
    $otherAfter = @($tasks | Where-Object id -eq 'other-failure')[0]
    Assert-ReviewStall ($otherAfter.status -eq 'failed' -and $otherAfter.error -eq $otherFailure.error) 'A different failure with a stall prefix was incorrectly recovered.'
    Write-Output 'Review stall and rework regressions passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $env:CLAUDE_CONFIG_DIR = $savedClaudeConfig
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $savedRegistry
    $resolved = [IO.Path]::GetFullPath($fixture)
    if ((Split-Path $resolved -Leaf) -notlike 'factory-review-stall-*' -or
        -not $resolved.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()), [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Unexpected review stall fixture cleanup path.'
    }
    if ($KeepTemp) { Write-Host "Retained review stall fixture: $resolved" }
    elseif (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
