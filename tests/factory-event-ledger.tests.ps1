#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

# Ledger-to-event derivation through the guarded writer: unchanged tasks cost
# no diff, and a held event log lock cannot stall the project mutex.
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')

function Assert-LedgerEvents { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "EVENT LEDGER: $Message" } }

function Save-LedgerFixture {
    param([scriptblock]$Mutate, [string[]]$RemovedTaskIds = @())
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson -Path $context.statePath
        & $Mutate $state
        Write-FactoryJsonAtomic -Path $context.statePath -Value $state -RemovedTaskIds $RemovedTaskIds
    } finally { Exit-FactoryMutex -Mutex $mutex }
}

function Get-LedgerFixtureEvents { param([string]$TaskId = '') return @(Read-FactoryEvents -ProjectData $context.projectData -TaskId $TaskId) }
function Get-LedgerFixtureTask { param($State, [string]$Id) return @($State.tasks | Where-Object id -eq $Id)[0] }

function New-LedgerFixtureTask {
    param([string]$Id, [string]$Status = 'queued')
    return [pscustomobject]@{ id = $Id; title = $Id; brief = ('b' * 4000); status = $Status; attempts = 1
        backgroundSession = $null; asanaQuestion = $null; approval = $null; workerResult = $null; answeredAt = $null }
}

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-event-ledger-' + [Guid]::NewGuid().ToString('N'))
$savedEnvironment = @{}
foreach ($name in @('CLAUDE_FACTORY_HOME', 'CLAUDE_FACTORY_EVENT_ACTOR', 'CLAUDE_FACTORY_TASK_ID', 'CLAUDE_FACTORY_ORCHESTRATOR', 'CLAUDE_FACTORY_EVENT_LOG_MAX_BYTES')) {
    $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process'); [Environment]::SetEnvironmentVariable($name, $null, 'Process')
}
$holder = $null
try {
    $repository = Join-Path $fixtureRoot 'repository'
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
    & git init --quiet $repository
    Assert-LedgerEvents ($LASTEXITCODE -eq 0) 'Could not initialize the fixture repository.'
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    Set-FactoryEventActor -Actor factory

    # A scheduler tick rewrites every task unchanged: no task is diffed, no event written.
    Save-LedgerFixture { param($s) $s.tasks = @(1..300 | ForEach-Object { New-LedgerFixtureTask "bulk-$_" }) }
    $baseline = (Get-LedgerFixtureEvents).Count
    $previous = Read-FactoryJson -Path $context.statePath
    $current = Read-FactoryJson -Path $context.statePath
    $statistics = @{}
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $unchanged = @(New-FactoryLedgerEvents -Previous $previous -Current $current -ProjectId 'p' -Statistics $statistics)
    $timer.Stop()
    Assert-LedgerEvents ($unchanged.Count -eq 0 -and $statistics.diffedTasks -eq 0 -and $statistics.tasks -eq 300) "An unchanged ledger was diffed: $($statistics.diffedTasks) task(s), $($unchanged.Count) event(s)."
    (Get-LedgerFixtureTask $current 'bulk-7').status = 'starting'
    (Get-LedgerFixtureTask $current 'bulk-9').brief = 'Edited text is not an event field.'
    $changed = @(New-FactoryLedgerEvents -Previous $previous -Current $current -ProjectId 'p' -Statistics $statistics)
    Assert-LedgerEvents ($statistics.diffedTasks -eq 1 -and $changed.Count -eq 1 -and $changed[0].type -eq 'task.starting') 'Only the changed task should be diffed.'
    Save-LedgerFixture { param($s) foreach ($t in $s.tasks) { $t.brief = "$($t.brief)." } }
    Assert-LedgerEvents ((Get-LedgerFixtureEvents).Count -eq $baseline) 'A content-only rewrite appended events.'

    # A file invoked with & inherits the writer functions but has its own script scope.
    $nestedWriter = Join-Path $fixtureRoot 'nested-writer.ps1'
    @'
param([switch]$Rock)
if ($Rock) {
    . (Join-Path $PluginRoot 'scripts\rock-common.ps1')
    Save-LedgerFixture { param($s) (Get-LedgerFixtureTask $s 'bulk-8').status = 'starting' }
} else {
    Set-FactoryEventActor -Actor orchestrator -ScriptOnly
    Save-LedgerFixture {
        param($s)
        $task = Get-LedgerFixtureTask $s 'bulk-8'
        $task.status = 'running'
        $task.backgroundSession = @{ id = 'nested'; state = 'working' }
    }
}
'@ | Set-Content -LiteralPath $nestedWriter
    # The unpinned child should see its environment even though the parent is pinned.
    Invoke-FactoryWithEventActor -Actor worker { & $nestedWriter -Rock }
    & $nestedWriter
    $nested = @(Get-LedgerFixtureEvents 'bulk-8' | Where-Object seq -gt $baseline)
    $history = @($nested | ForEach-Object { "$($_.type):$($_.actor):$($_.schemaVersion)" }) -join ','
    Assert-LedgerEvents ($history -ceq 'task.starting:worker:1,worker-session.started:orchestrator:1,task.running:orchestrator:1') "Nested writer lost or misattributed events: $history"
    Assert-LedgerEvents ((Get-FactoryEventActor) -ceq 'factory' -and $env:CLAUDE_FACTORY_EVENT_ACTOR -ceq 'factory') 'A child script actor pin leaked to the caller.'
    $warnings = Join-Path $context.projectData 'scheduler.stderr.log'
    Assert-LedgerEvents (-not [IO.File]::Exists($warnings) -or [IO.File]::ReadAllText($warnings) -notmatch 'event-log-write-failed') 'Nested ledger writes produced event log warnings.'

    # A held event log lock costs the project mutex at most the short commit wait.
    $marker = Join-Path $fixtureRoot 'lock-held'
    $holder = Start-Job -ArgumentList (Get-FactoryEventLogMutexName -Paths (Get-FactoryEventLogPaths -ProjectData $context.projectData)), $marker -ScriptBlock {
        param($Name, $Marker)
        $mutex = [Threading.Mutex]::new($true, $Name)
        [IO.File]::WriteAllText($Marker, 'held'); Start-Sleep -Seconds 5; $mutex.ReleaseMutex(); $mutex.Dispose()
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (-not [IO.File]::Exists($marker)) { Assert-LedgerEvents ([DateTime]::UtcNow -lt $deadline) 'Lock holder did not start.'; Start-Sleep -Milliseconds 20 }
    $started = [DateTime]::UtcNow
    Save-LedgerFixture { param($s) (Get-LedgerFixtureTask $s 'bulk-1').status = 'held' } 2>$null
    $elapsed = ([DateTime]::UtcNow - $started).TotalMilliseconds
    Assert-LedgerEvents ($elapsed -lt 1500) "A held event log lock stalled the ledger commit for $elapsed ms."
    Assert-LedgerEvents ((Get-LedgerFixtureTask (Read-FactoryJson -Path $context.statePath) 'bulk-1').status -eq 'held') 'A held event log lock failed the transition.'
    $null = Wait-Job $holder -Timeout 60

    # Questions: a plan or an invalid marker is no question; one open question
    # is asked once however often the task re-enters waiting, and each answer
    # pairs with it, including an operator's in-session reply.
    function Set-T { param([int]$Second) return "2026-12-18T10:00:$('{0:D2}' -f $Second).0000000Z" }
    Save-LedgerFixture { param($s) $s.tasks = @($s.tasks) + @(@('plan', 'marker', 'msg', 'blk', 'rock', 'sess', 'gone') | ForEach-Object {
        $t = New-LedgerFixtureTask $_ 'running'
        $t.backgroundSession = [pscustomobject]@{ runtime = 'claude'; id = "bg-$_"; sessionId = "s-$_"; state = 'working'; startedAt = (Set-T 1) }
        $t }) }
    Save-LedgerFixture { param($s)
        $t = Get-LedgerFixtureTask $s 'plan'; $t.status = 'awaiting-input'; Set-FactoryProperty $t 'plan' @{ taskId = 'plan' }
        Set-FactoryProperty $t 'inSessionWaiting' ([pscustomobject]@{ sessionId = 's-plan'; capturedAt = (Set-T 2); kind = 'plan' })
        $t = Get-LedgerFixtureTask $s 'marker'; $t.status = 'awaiting-input'; Set-FactoryProperty $t 'markerErrorRecordedAt' (Set-T 2)
        Set-FactoryProperty $t 'inSessionWaiting' ([pscustomobject]@{ sessionId = 's-marker'; capturedAt = (Set-T 2); kind = 'invalid-marker' })
        $t = Get-LedgerFixtureTask $s 'msg'; $t.status = 'awaiting-input'
        Set-FactoryProperty $t 'inSessionWaiting' ([pscustomobject]@{ sessionId = 's-msg'; capturedAt = (Set-T 2); kind = 'message' })
        $t = Get-LedgerFixtureTask $s 'blk'; $t.status = 'blocked'; $t.workerResult = [pscustomobject]@{ status = 'blocked' }; Set-FactoryProperty $t 'resultRecordedAt' (Set-T 3)
        $t = Get-LedgerFixtureTask $s 'rock'; $t.asanaQuestion = [pscustomobject]@{ channel = 'rock'; storyGid = 'rock:q1'; attempt = 1; askedAt = (Set-T 2); requiresHuman = $false; text = 'SECRET' } }
    foreach ($round in 1..2) {
        Save-LedgerFixture { param($s) foreach ($id in @('msg', 'blk', 'rock', 'plan')) { $t = Get-LedgerFixtureTask $s $id; Set-FactoryProperty $t 'heldFromStatus' $t.status; $t.status = 'held' } }
        Save-LedgerFixture { param($s) foreach ($id in @('msg', 'blk', 'rock', 'plan')) { $t = Get-LedgerFixtureTask $s $id; $t.status = $t.heldFromStatus } }
    }
    Save-LedgerFixture { param($s) $t = Get-LedgerFixtureTask $s 'rock'; $t.status = 'blocked'; $t.workerResult = [pscustomobject]@{ status = 'blocked' }; Set-FactoryProperty $t 'resultRecordedAt' (Set-T 4) }
    Save-LedgerFixture { param($s)
        $t = Get-LedgerFixtureTask $s 'msg'; $t.status = 'running'
        Set-FactoryProperty $t 'inSessionReply' ([pscustomobject]@{ sessionId = 's-msg'; capturedAt = (Set-T 5); messageId = 'm-1'; origin = 'operator'; fromStatus = 'awaiting-input' })
        foreach ($id in @('blk', 'rock')) {
            $t = Get-LedgerFixtureTask $s $id; $t.status = 'queued'; $t.attempts = 2; $t.answeredAt = (Set-T 6); Set-FactoryProperty $t 'answerHash' ('a' * 64); $t.backgroundSession = $null
            if ($id -eq 'rock') { $t.asanaQuestion = $null }
        } }
    # The worker waits again on the same captured message: already answered, not a new question.
    Save-LedgerFixture { param($s) (Get-LedgerFixtureTask $s 'msg').status = 'awaiting-input' }
    $questions = @(Get-LedgerFixtureEvents | Where-Object type -like 'question.*')
    $pairs = @($questions | ForEach-Object { "$($_.taskId):$($_.type):$($_.data.questionId):$($_.actor)" }) -join ','
    $expectedPairs = "msg:question.asked:session:s-msg:$(Set-T 2):worker,blk:question.asked:result:$(Set-T 3):worker,rock:question.asked:rock:q1:worker," +
        "msg:question.answered:session:s-msg:$(Set-T 2):operator,blk:question.answered:result:$(Set-T 3):factory,rock:question.answered:rock:q1:factory"
    Assert-LedgerEvents ($pairs -ceq $expectedPairs) "Questions and answers do not pair once each. Got: $pairs"

    # Sessions: a closed session resumed under its ID starts again; removal
    # ends an open session; a declared removal of a present task is no event.
    Save-LedgerFixture { param($s) (Get-LedgerFixtureTask $s 'sess').backgroundSession.state = 'done' }
    Save-LedgerFixture { param($s) (Get-LedgerFixtureTask $s 'sess').backgroundSession.state = 'working' }
    Save-LedgerFixture -RemovedTaskIds @('gone', 'sess') { param($s) $s.tasks = @($s.tasks | Where-Object id -ne 'gone') }
    $sessionTypes = @(Get-LedgerFixtureEvents | Where-Object { $_.taskId -in @('sess', 'gone') -and ($_.type -like 'worker-session.*' -or $_.type -eq 'task.removed') } |
        ForEach-Object { "$($_.taskId):$($_.type):$(Get-FactoryNestedValue $_.data 'state' '')" }) -join ','
    Assert-LedgerEvents ($sessionTypes -ceq 'sess:worker-session.started:,gone:worker-session.started:,sess:worker-session.ended:done,sess:worker-session.started:,gone:worker-session.ended:removed,gone:task.removed:') "Session lifecycle events are wrong: $sessionTypes"

    # Sequence numbers commit with the ledger: they rise by one per event, and
    # the one event lost to the held log lock is a visible gap.
    $ledger = Read-FactoryJson -Path $context.statePath
    $numbers = @(Get-LedgerFixtureEvents | ForEach-Object { [long]$_.seq })
    $ordered = @(for ($i = 1; $i -lt $numbers.Count; $i++) { if ($numbers[$i] -le $numbers[$i - 1]) { $i } })
    $missing = @(1..([long]$ledger.eventSequence) | Where-Object { $_ -notin $numbers })
    Assert-LedgerEvents ($ordered.Count -eq 0 -and $numbers[0] -eq 1 -and $numbers[-1] -eq [long]$ledger.eventSequence) 'Sequence numbers do not rise with the ledger counter.'
    Assert-LedgerEvents ($missing.Count -eq 1) "Expected one gap for the event lost to the held lock; missing: $($missing -join ',')"

    # A ledger without a counter (written before the event log, or rebuilt)
    # gets one baseline event per task, numbered after the log's last event.
    $raw = Get-Content -LiteralPath $context.statePath -Raw | ConvertFrom-Json -DateKind String
    $raw.PSObject.Properties.Remove('eventSequence')
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { [IO.File]::WriteAllText($context.statePath, ($raw | ConvertTo-Json -Depth 100)) } finally { Exit-FactoryMutex -Mutex $mutex }
    $lastBefore = $numbers[-1]
    Save-LedgerFixture { param($s) (Get-LedgerFixtureTask $s 'bulk-2').status = 'failed' }
    $after = @(Get-LedgerFixtureEvents | Where-Object { [long]$_.seq -gt $lastBefore })
    $baselines = @($after | Where-Object type -eq 'task.baseline')
    Assert-LedgerEvents ($baselines.Count -eq @($raw.tasks).Count -and $after[0].type -eq 'task.baseline' -and $after[-1].type -eq 'task.failed') 'Baseline events did not precede the first counted change.'
    Assert-LedgerEvents ([long]$after[0].seq -eq $lastBefore + 1 -and [long]$after[-1].seq -eq [long](Read-FactoryJson -Path $context.statePath).eventSequence) 'Baseline numbering did not continue after the log.'
    Assert-LedgerEvents ([string]@($baselines | Where-Object taskId -eq 'bulk-2')[0].toStatus -eq 'queued') 'A baseline did not record the task state before the change.'
    Save-LedgerFixture { param($s) (Get-LedgerFixtureTask $s 'bulk-3').status = 'failed' }
    Assert-LedgerEvents (@(Get-LedgerFixtureEvents | Where-Object type -eq 'task.baseline').Count -eq $baselines.Count) 'Baseline events were written twice.'
    $replayed = Get-FactoryReplayedTaskStatuses -Events @(Get-LedgerFixtureEvents)
    $expected = @((Read-FactoryJson -Path $context.statePath).tasks | ForEach-Object { "$($_.id)=$($_.status)" }) -join ';'
    Assert-LedgerEvents ((@($replayed.Keys | ForEach-Object { "$_=$($replayed[$_])" }) -join ';') -ceq $expected) 'Replay including baselines differs from the ledger.'

    # A malformed, null or string counter never fails the ledger write and
    # never reuses a number: numbering continues after the log, without baselines.
    $baselineCount = @(Get-LedgerFixtureEvents | Where-Object type -eq 'task.baseline').Count
    $counterCases = @(@{ name = 'abc'; json = '"abc"' }, @{ name = 'object'; json = '{}' }, @{ name = 'null'; json = 'null' }, @{ name = 'negative'; json = '-5' },
        @{ name = 'stale string'; json = '"1"' }, @{ name = 'numeric string'; json = $null })
    $round = 10
    foreach ($case in $counterCases) {
        $round++
        $lastBefore = [long]@(Get-LedgerFixtureEvents)[-1].seq
        $raw = Get-Content -LiteralPath $context.statePath -Raw
        $counterJson = if ($null -ne $case.json) { $case.json } else { '"' + $lastBefore + '"' }
        $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
        try { [IO.File]::WriteAllText($context.statePath, ($raw -replace '"eventSequence":\s*[^,\r\n]+', "`"eventSequence`": $counterJson")) } finally { Exit-FactoryMutex -Mutex $mutex }
        Assert-LedgerEvents ((Get-Content -LiteralPath $context.statePath -Raw) -match ([regex]::Escape("`"eventSequence`": $counterJson"))) "The $($case.name) counter fixture was not written."
        Save-LedgerFixture { param($s) (Get-LedgerFixtureTask $s "bulk-$round").status = 'held' } 2>$null
        $ledger = Read-FactoryJson -Path $context.statePath
        $newest = @(Get-LedgerFixtureEvents)[-1]
        Assert-LedgerEvents ((Get-LedgerFixtureTask $ledger "bulk-$round").status -eq 'held') "A $($case.name) counter failed the ledger write."
        Assert-LedgerEvents ($newest.type -eq 'task.held' -and [long]$newest.seq -eq $lastBefore + 1) "A $($case.name) counter numbered the next event $($newest.seq) after $lastBefore."
        Assert-LedgerEvents ($ledger.eventSequence -is [long] -and [long]$ledger.eventSequence -eq $lastBefore + 1) "A $($case.name) counter was not repaired in the ledger."
    }
    Assert-LedgerEvents (@(Get-LedgerFixtureEvents | Where-Object type -eq 'task.baseline').Count -eq $baselineCount) 'A present but malformed counter wrote baselines.'

    # Restoring the recovery copy moves the counter back; the next numbered
    # commit continues after the log, so no seq repeats.
    Save-LedgerFixture { param($s) (Get-LedgerFixtureTask $s 'bulk-29').status = 'held' }
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { [IO.File]::Copy("$($context.statePath).previous.bak", $context.statePath, $true) } finally { Exit-FactoryMutex -Mutex $mutex }
    $restoredCounter = [long](Read-FactoryJson -Path $context.statePath).eventSequence
    $lastBefore = [long]@(Get-LedgerFixtureEvents)[-1].seq
    Assert-LedgerEvents ($restoredCounter -lt $lastBefore) 'The recovery copy did not move the counter back.'
    Save-LedgerFixture { param($s) (Get-LedgerFixtureTask $s 'bulk-30').status = 'held' }
    $numbers = @(Get-LedgerFixtureEvents | ForEach-Object { [long]$_.seq })
    Assert-LedgerEvents ($numbers[-1] -eq $lastBefore + 1 -and @($numbers | Group-Object | Where-Object Count -gt 1).Count -eq 0) 'A restored ledger reused sequence numbers.'
    Assert-LedgerEvents ([long](Read-FactoryJson -Path $context.statePath).eventSequence -eq $lastBefore + 1) 'A restored ledger counter did not catch up with the log.'

    Write-Host ("Factory event ledger tests passed (questions paired, sessions resumed and removed, sequence gaps, baselines, malformed and restored counters, unchanged 300-task derivation {0:N0} ms, lock-held commit {1:N0} ms)." -f $timer.Elapsed.TotalMilliseconds, $elapsed)
} finally {
    if ($null -ne $holder) { Stop-Job $holder -ErrorAction SilentlyContinue; Remove-Job $holder -Force -ErrorAction SilentlyContinue }
    foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process') }
    $fixturePath = [IO.Path]::GetFullPath($fixtureRoot)
    if ([IO.Path]::GetFileName($fixturePath).StartsWith('factory-event-ledger-', [StringComparison]::Ordinal) -and (Test-Path -LiteralPath $fixturePath)) {
        Remove-Item -LiteralPath $fixturePath -Recurse -Force
    }
}
