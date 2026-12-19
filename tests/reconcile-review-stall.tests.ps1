#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot), [switch]$KeepTemp)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
. (Join-Path $PluginRoot 'scripts\worker-event.ps1')

function Assert-ReviewStall { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-review-stall-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$savedHome = $env:CLAUDE_FACTORY_HOME
$savedClaudeConfig = $env:CLAUDE_CONFIG_DIR
$savedRegistry = $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE
$savedClaude = $env:CLAUDE_FACTORY_CLAUDE_COMMAND
$savedPrompt = $env:CLAUDE_FACTORY_TEST_PERMISSION_PROMPT_ID
$savedTool = $env:CLAUDE_FACTORY_TEST_PERMISSION_PROMPT_TOOL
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
    # Claude can rewrite a transcript without appending a message. The same
    # old tool call may have finished, been interrupted, or still be running.
    $callTime = [DateTime]::UtcNow.AddMinutes(-136).ToString('o')
    $recent = [DateTime]::UtcNow.AddMinutes(-4).ToString('o')
    $call = @{ type = 'assistant'; timestamp = $callTime; message = @{ content = @(@{ type = 'tool_use'; name = 'Bash'; id = 'tool-1' }) } }
    $denied = @{ type = 'user'; timestamp = $callTime; message = @{ content = @(@{
        type = 'tool_result'; tool_use_id = 'tool-1'; is_error = $true
        content = "The user doesn't want to proceed with this tool use. The tool use was rejected. STOP what you are doing and wait for the user."
    }) } }
    $marker = @{ type = 'user'; timestamp = $callTime; rowSource = 'harness'; message = @{ content = @(
        @{ type = 'text'; text = '[Request interrupted by user for tool use]' }
    ) } }
    $workers += foreach ($id in 'interrupted', 'rejected', 'marker', 'later', 'rewrite', 'inflight', 'saved-activity', 'silent-tool') {
        $worker = New-StallTask $id 'running' 'working'
        $session = $worker.backgroundSession
        $session.sessionId = [guid]::NewGuid().ToString()
        $path = Join-Path $project "$($session.sessionId).jsonl"
        $rows = @($call)
        if ($id -in @('interrupted', 'rejected', 'later')) { $rows += $denied }
        if ($id -in @('interrupted', 'marker', 'later')) { $rows += $marker }
        if ($id -eq 'later') { $rows += @{ type = 'assistant'; timestamp = $recent; message = @{ content = 'Continuing' } } }
        if ($id -eq 'rewrite') {
            $rows += @{ type = 'user'; timestamp = $callTime; message = @{ content = @(
                @{ type = 'tool_result'; tool_use_id = 'tool-1'; content = 'Completed.' }
            ) } }
        }
        $rows += @{ type = 'file-history-snapshot'; timestamp = Get-FactoryUtcTimestamp }
        $rows | ForEach-Object { ConvertTo-Json $_ -Depth 8 -Compress } | Set-Content -LiteralPath $path
        if ($id -notin @('inflight', 'silent-tool')) { $session.lastActivityAt = $recent }
        if ($id -eq 'interrupted') {
            Set-FactoryProperty $worker 'attempts' 2
            $worker.reworkRequestedAt = $reworkTime
            $worker.launchStartedAt = $session.startedAt = [DateTime]::UtcNow.AddMinutes(-145).ToString('o')
            Write-FactoryJsonAtomic (Join-Path $context.eventsPath "$id/latest.json") ([pscustomobject]@{
                sessionId = $session.sessionId; kind = 'plan'; capturedAt = $session.startedAt
                transcriptPath = $path; lastAssistantMessage = 'Earlier plan'
            })
        } else { $worker.commit = $worker.workerResult = $worker.resultRecordedAt = $null }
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
        $updated = if ($_.id -in @('inflight', 'rewrite')) { "`t0`t$recent" } else { '' }
        "launch`t$($_.backgroundSession.id)`t$repository`t$($_.backgroundSession.name)`t$($_.backgroundSession.state)`t$($_.backgroundSession.sessionId)$updated"
    }
    [IO.File]::WriteAllLines($registry, [string[]]$registryRows)

    $output = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts\reconcile-worker-sessions.ps1') -Repository $repository -ClaudeCommand $fakeClaude
    Assert-ReviewStall ($LASTEXITCODE -eq 0) 'Review stall reconciliation failed.'
    $state = Read-FactoryJson -Path $context.statePath
    $tasks = $state.tasks
    $inputEvents = @(Get-FactoryOperatorActionEvents $state (Read-FactoryJson $context.configPath) | Where-Object kind -eq 'awaiting-input')
    foreach ($id in 'interrupted', 'rejected', 'marker') {
        $worker = Get-FactoryTask $state $id
        Assert-ReviewStall ($worker.status -eq 'awaiting-input' -and $worker.inSessionWaiting.kind -eq 'tool-interruption' -and
            $worker.backgroundSession.lastActivityAt -eq $callTime) "Tool interruption left $id in $($worker.status): $($worker.error)"
        Assert-ReviewStall (@($inputEvents | Where-Object { $_.taskId -eq $id -and $_.humanDecision -and -not $_.aiActionable -and
            $_.reason -match "claude attach background-$id" -and $_.reason -match '/factory continue' }).Count -eq 1) "Missing human recovery notice for $id."
    }
    foreach ($id in 'rewrite', 'silent-tool') {
        $worker = Get-FactoryTask $state $id
        Assert-ReviewStall ($worker.status -eq 'failed' -and $worker.error -eq "stalled, no activity since $callTime") "A rewrite concealed the stall of $id."
    }
    foreach ($id in 'inflight', 'saved-activity', 'later') {
        $worker = Get-FactoryTask $state $id
        Assert-ReviewStall ($worker.status -eq 'running' -and $worker.backgroundSession.lastActivityAt -eq $recent) "Wrong activity for $id. $($worker.error)"
    }
    $status = & pwsh -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') status awaiting-input -Repository $repository -ClaudeCommand $fakeClaude -NoReconcile | Out-String
    Assert-ReviewStall ($LASTEXITCODE -eq 0 -and $status -match 'waiting for operator' -and $status -notmatch '/ working|factory answer' -and
        $status -match 'claude attach background-interrupted' -and $status -match '/factory continue') 'Status omitted the interrupted session recovery commands.'
    $chat = & pwsh -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') chat interrupted -Repository $repository -ClaudeCommand $fakeClaude -NoReconcile | Out-String
    Assert-ReviewStall ($LASTEXITCODE -eq 0 -and $chat -match 'claude attach background-interrupted' -and $chat -match '/factory continue') 'Chat lost the exact recovery commands.'
    $markerSession = (Get-FactoryTask $state 'marker').backgroundSession.sessionId
    Add-Content $registry "launch`tbackground-marker`t$repository`tworker-marker`tworking`tother-session"
    $interrupted = Get-FactoryTask $state 'interrupted'
    $null = Publish-FactoryWorkerReply $context $interrupted $interrupted.backgroundSession.sessionId -Prompt '/factory continue'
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

    # Let the real detectors block delivered reworks, then resume the same
    # sessions without a relaunch. Keep the previous validated delivery.
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $fakeClaude
    $env:CLAUDE_FACTORY_TEST_PERMISSION_PROMPT_ID = 'background-permission'
    $env:CLAUDE_FACTORY_TEST_PERMISSION_PROMPT_TOOL = 'Read'
    $cases = @('timeout', 'permission', 'answered-timeout', 'stopped', 'wrong-uuid', 'wrong-id', 'wrong-path', 'old-attempt',
        'question', 'held', 'approved', 'published', 'other-error', 'current-result', 'blocked-result', 'pending', 'later-stop', 'still-blocked')
    foreach ($id in $cases) {
        $task = New-StallTask $id 'running' 'blocked'
        Set-FactoryProperty $task 'attempts' 2
        $task.reworkRequestedAt = $reworkTime
        $task.launchStartedAt = $task.backgroundSession.startedAt = $task.backgroundSession.lastActivityAt = $firstBlock.AddMinutes(-2).ToString('o')
        Set-FactoryProperty $task.backgroundSession 'blockedAt' $firstBlock.ToString('o')
        $state.tasks += $task
        Add-Content $registry "launch`tbackground-$id`t$repository`tworker-$id`tblocked`tsession-$id"
    }
    # The last Stop can still be a plan from before the current tool wait.
    Write-FactoryJsonAtomic (Join-Path $context.eventsPath 'timeout/latest.json') ([pscustomobject]@{
        sessionId = 'session-timeout'; kind = 'plan'; capturedAt = $firstBlock.AddMinutes(-1).ToString('o')
        transcriptPath = ''; lastAssistantMessage = 'Earlier plan'
    })
    $lock = Enter-FactoryMutex $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $lock }
    $reconcile = Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1'
    $null = & $reconcile -Repository $repository -ProjectContext $context -ClaudeCommand $fakeClaude
    $state = Read-FactoryJson $context.statePath
    $interrupted = Get-FactoryTask $state 'interrupted'
    Assert-ReviewStall ($interrupted.status -eq 'awaiting-input' -and $interrupted.inSessionWaiting.kind -eq 'tool-interruption') 'A working row, old plan or unverified prompt displaced the interruption.'
    Assert-ReviewStall ((Get-FactoryTask $state 'marker').backgroundSession.sessionId -eq $markerSession) 'A reused background ID rebound an interrupted session.'
    $continued = Publish-FactoryWorkerReply $context $interrupted $interrupted.backgroundSession.sessionId -Source UserPromptExpansion -CommandName factory -Prompt '/factory continue'
    foreach ($id in $cases) {
        $task = Get-FactoryTask $state $id
        Assert-ReviewStall ($task.status -eq 'blocked') "Detector did not block $id."
        $rowId = $task.backgroundSession.id
        $uuid = $task.backgroundSession.sessionId
        $cwd = $repository
        $rowState = 'working'
        switch ($id) {
            'timeout' {
                # The incident predates attempt numbers on the wait record.
                $task.inSessionWaiting.PSObject.Properties.Remove('attempt')
                $task.inSessionWaiting.PSObject.Properties.Remove('backgroundId')
                $task.backgroundSession.state = 'working'
            }
            'permission' {
                Assert-ReviewStall ($task.permissionPromptRecovery.state -eq 'exhausted') 'Delivered rework did not exhaust permission recovery.'
                $reply = Publish-FactoryWorkerReply $context $task $uuid -Source UserPromptExpansion -CommandName factory -Prompt '/factory continue'
            }
            'answered-timeout' {
                $rowState = 'blocked'
                $answer = Publish-FactoryWorkerReply $context $task $uuid -Source UserPromptExpansion -CommandName factory -Prompt '/factory continue'
            }
            'stopped' {
                $rowState = 'stopped'
                $null = Publish-FactoryWorkerReply $context $task $uuid -Source UserPromptExpansion -CommandName factory -Prompt '/factory continue'
            }
            'wrong-uuid' { $uuid = 'other-session' }
            'wrong-id' { Add-Content $registry "rm`t$rowId"; $rowId = 'other-background' }
            'wrong-path' { $cwd = Join-Path $fixture 'unrelated' }
            'old-attempt' { $task.attempts++ }
            'question' { Set-FactoryProperty $task 'asanaQuestion' ([pscustomobject]@{ text = 'Pending decision' }) }
            'held' { $task.status = 'held'; $task.holdReason = 'held by operator' }
            'approved' { $task.status = 'approved'; $task.approval = [pscustomobject]@{ commit = $commit } }
            'published' { Set-FactoryProperty $task 'integration' ([pscustomobject]@{ status = 'published' }) }
            'other-error' { $task.error = 'Worker history no longer matches development.' }
            'current-result' { $task.reworkRequestedAt = $null }
            'blocked-result' { $task.workerResult = [pscustomobject]@{ status = 'blocked'; blockingReason = 'Needs an answer' } }
            'pending' { $task.pendingInstructions = 'Not yet delivered' }
            'still-blocked' { $rowState = 'blocked' }
            'later-stop' {
                Write-FactoryJsonAtomic (Join-Path $context.eventsPath "$id/latest.json") ([pscustomobject]@{
                    sessionId = $uuid; kind = 'message'; capturedAt = Get-FactoryUtcTimestamp
                    transcriptPath = ''; lastAssistantMessage = 'Please confirm'
                })
            }
        }
        Add-Content $registry "launch`t$rowId`t$cwd`tworker-$id`t$rowState`t$uuid"
    }
    $lock = Enter-FactoryMutex $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $lock }
    foreach ($pass in 1, 2) {
        $run = & $reconcile -Repository $repository -ProjectContext $context -ClaudeCommand $fakeClaude | ConvertFrom-Json
        $saved = Read-FactoryJson $context.statePath
        $resumed = Get-FactoryTask $saved 'interrupted'
        Assert-ReviewStall ($resumed.status -eq 'running' -and $resumed.inSessionReply.messageId -eq $continued.messageId -and
            $resumed.backgroundSession.lastActivityAt -eq $continued.capturedAt -and -not $resumed.inSessionWaiting -and
            $resumed.attempts -eq 2 -and $resumed.commit -eq $commit -and $resumed.backgroundSession.sessionId -eq $continued.sessionId) "Interruption replayed or lost the rework on pass $pass."
        foreach ($id in $cases) {
            $task = Get-FactoryTask $saved $id
            $original = Get-FactoryTask $state $id
            if ($id -eq 'answered-timeout') {
                Assert-ReviewStall ($task.status -eq 'running' -and $task.inSessionReply.messageId -eq $answer.messageId -and
                    $task.backgroundSession.blockedAt -eq $answer.capturedAt) 'Fresh continuation did not reset the timeout while Agent View lagged.'
                continue
            }
            if ($id -notin @('timeout', 'permission')) {
                Assert-ReviewStall ($task.status -eq $original.status -and $task.holdReason -eq $original.holdReason -and
                    $task.backgroundSession.sessionId -eq $original.backgroundSession.sessionId) "Unexpected promotion or rebind of $id on pass $pass."
                continue
            }
            Assert-ReviewStall ($task.status -eq 'running' -and $task.backgroundSession.state -eq 'working' -and
                -not $task.error -and -not $task.holdReason -and -not $task.inSessionWaiting -and
                $task.attempts -eq 2 -and $task.reworkRequestedAt -eq $reworkTime -and $task.commit -eq $commit -and
                $task.workerResult.commit -eq $commit) "Rework $id did not resume intact on pass $pass. $($task.error)"
        }
        $permission = Get-FactoryTask $saved 'permission'
        Assert-ReviewStall (-not $permission.permissionPromptRecovery -and $permission.inSessionReply.messageId -eq $reply.messageId -and
            $permission.inSessionReply.attempt -eq 2) 'Continuation lost its authorization or kept the exhausted prompt.'
        Assert-ReviewStall (-not (Get-FactoryNestedValue (Get-FactoryTask $saved 'timeout') 'inSessionReply')) 'Runtime recovery fabricated operator input.'
        if ($pass -eq 2) { Assert-ReviewStall ($run.changed -eq 0) 'Repeated reconciliation replayed a transition.' }
    }
    # sync-task prepare uses the same lookup before the next scheduler tick.
    $direct = Get-FactoryTask $state 'permission'
    Assert-ReviewStall (Resume-FactoryTaskFromInSessionReply $context $direct -LookupSession) 'Immediate sync lookup refused the continuation.'
    Assert-ReviewStall ($direct.status -eq 'running' -and -not $direct.permissionPromptRecovery) 'Immediate sync retained the machine block.'
    Write-Output 'Review stall and rework regressions passed.'
} finally {
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $savedClaude
    $env:CLAUDE_FACTORY_TEST_PERMISSION_PROMPT_ID = $savedPrompt
    $env:CLAUDE_FACTORY_TEST_PERMISSION_PROMPT_TOOL = $savedTool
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
