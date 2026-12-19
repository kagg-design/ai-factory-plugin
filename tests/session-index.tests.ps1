#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\session-index.ps1')
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-session-index-' + [Guid]::NewGuid().ToString('N'))
$data = Join-Path $fixtureRoot 'data'
$context = [pscustomobject]@{
    projectKey = 'session-index-test-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    projectData = $data; sessionsPath = Join-Path $data 'sessions'; eventsPath = Join-Path $data 'events'
    statePath = Join-Path $data 'state.json'; repositoryRoot = Join-Path $fixtureRoot 'repo'
}
$config = [pscustomobject]@{ activeRuntimes = [pscustomobject]@{ orchestrator = 'claude'; worker = 'claude' } }

function Assert-Index { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "Session index: $Message" } }
function Save-State { param([object[]]$Tasks) [IO.File]::WriteAllText($context.statePath, (@{ tasks = $Tasks } | ConvertTo-Json -Depth 20)) }
function Save-Identity {
    param([string]$SessionId)
    $identity = @{ version = 1; repositoryRoot = $context.repositoryRoot; sessionId = $SessionId }
    [IO.File]::WriteAllText((Join-Path $data 'orchestrator-session.json'), ($identity | ConvertTo-Json))
}
function Get-Entries { param([string]$TaskId, [string]$Role = '') @((Read-FactorySessionIndex $context $TaskId).entries | Where-Object { -not $Role -or $_.role -eq $Role }) }
function New-Session { param([string]$Runtime, [string]$Id, [string]$SessionId, [string]$State, [string]$Transcript)
    [pscustomobject]@{ runtime = $Runtime; id = $Id; sessionId = $SessionId; state = $State; startedAt = '2026-12-01T10:05:01.0000000Z'; transcriptPath = $Transcript }
}

try {
    foreach ($path in @($context.sessionsPath, $context.eventsPath, $context.repositoryRoot)) { New-Item -ItemType Directory -Path $path -Force | Out-Null }
    # Storage: a launch entry is completed in place; a new transcript is a segment.
    $set = @{ Context = $context; TaskId = 'T-0'; Attempt = 1; Role = 'worker'; Engine = 'codex'; BackgroundId = 'codex-10' }
    $thread = '0199aaaa-0000-7000-8000-000000000001'
    $first = Join-Path $context.sessionsPath 'a-codex.jsonl'
    Assert-Index (Set-FactorySessionIndexEntry @set -TranscriptPath $first -StartedAt '2026-12-01T10:00:00.0000000Z') 'a launch entry is written.'
    $null = Set-FactorySessionIndexEntry @set -SessionId $thread -TranscriptPath $first -StartedAt '2026-12-01T09:59:00.0000000Z'
    Assert-Index (-not (Set-FactorySessionIndexEntry @set -SessionId $thread -TranscriptPath $first)) 'an unchanged entry was rewritten.'
    $entries = Get-Entries 'T-0'
    Assert-Index ($entries.Count -eq 1 -and $entries[0].sessionId -ceq $thread -and $entries[0].startedAt -ceq '2026-12-01T09:59:00.0000000Z') 'the launch entry learns its thread and earliest start.'
    $null = Set-FactorySessionIndexEntry @set -SessionId $thread -TranscriptPath (Join-Path $context.sessionsPath 'correction-codex.jsonl')
    $segments = Get-Entries 'T-0'
    Assert-Index ($segments.Count -eq 2 -and $segments[0].endedAt -and -not $segments[1].endedAt -and $segments[1].sessionId -ceq $thread) 'a new transcript of the same thread is a later segment.'
    Assert-Index (Close-FactorySessionIndexEntries $context 'T-0' -EndedAt '2026-12-01T12:00:00.0000000Z') 'open entries close.'
    Assert-Index ((Get-Entries 'T-0')[1].endedAt -ceq '2026-12-01T12:00:00.0000000Z' -and -not (Close-FactorySessionIndexEntries $context 'T-0')) 'closing is idempotent.'
    Assert-Index (-not (Close-FactorySessionIndexEntries $context 'T-none') -and -not (Test-Path -LiteralPath (Get-FactorySessionIndexPath $context 'T-none'))) 'closing an unindexed task wrote a file.'
    # Only Factory sessions, Claude projects and CODEX_HOME hold transcripts.
    $outside = @{ Context = $context; TaskId = 'T-path'; Attempt = 1; Role = 'worker'; Engine = 'claude'; SessionId = 'p1' }
    $null = Set-FactorySessionIndexEntry @outside -TranscriptPath (Join-Path $fixtureRoot 'outside.jsonl')
    $null = Set-FactorySessionIndexEntry @outside -TranscriptPath (Join-Path $context.sessionsPath '..\escape.jsonl')
    Assert-Index ((Get-Entries 'T-path').Count -eq 1 -and $null -eq (Get-Entries 'T-path')[0].transcriptPath) 'a transcript path outside the allowed folders was recorded.'
    $unknown = $outside.Clone()
    $unknown.Attempt = 0
    Assert-Index (-not (Set-FactorySessionIndexEntry @unknown) -and (Set-FactorySessionIndexEntry @unknown -Source backfill)) 'only a backfill records an unknown attempt.'
    Assert-Index ($null -eq @(Get-Entries 'T-path' | Where-Object { -not $_.attempt })[0].attempt) 'an unknown attempt is stored as null.'
    Write-Host 'Session index storage regressions passed.' -ForegroundColor Green
    $o1 = '11111111-1111-4111-8111-111111111111'
    $o2 = '33333333-3333-4333-8333-333333333333'
    Save-Identity $o1
    $task = [pscustomobject]@{
        id = 'T-1'; status = 'running'; attempts = 1; createdAt = '2026-12-01T10:00:00.0000000Z'
        launchStartedAt = '2026-12-01T10:05:00.0000000Z'; updatedAt = '2026-12-01T10:05:00.0000000Z'
        backgroundSession = New-Session 'claude' 'bg1' '' 'working' ''
    }
    Save-State @($task)
    Register-FactoryLaunchSessionIndex $context $config $task
    Assert-Index ((Get-Entries 'T-1').Count -eq 2) 'launch records one worker and one orchestrator.'
    $orchestrator = (Get-Entries 'T-1' 'orchestrator')[0]
    Assert-Index ($orchestrator.sessionId -ceq $o1 -and $orchestrator.startedAt -ceq $task.createdAt) 'first orchestrator window starts at task creation.'

    # Reconciliation later learns the UUID and transcript of the same Claude row.
    $s1 = '22222222-2222-4222-8222-222222222222'
    $task.backgroundSession = New-Session 'claude' 'bg1' $s1 'done' (Join-Path $context.sessionsPath "$s1.jsonl")
    $task.backgroundSession | Add-Member -NotePropertyName lastSeenAt -NotePropertyValue '2026-12-01T11:00:00.0000000Z'
    $null = Sync-FactorySessionIndex $context ([pscustomobject]@{ tasks = @($task) })
    $worker = Get-Entries 'T-1' 'worker'
    Assert-Index ($worker.Count -eq 1 -and $worker[0].sessionId -ceq $s1 -and $worker[0].backgroundId -ceq 'bg1') 'reconcile fills the launch entry.'
    Assert-Index ($worker[0].endedAt -ceq '2026-12-01T11:00:00.0000000Z') 'an ended session records its end.'
    $stamp = (Read-FactorySessionIndex $context 'T-1').updatedAt
    $null = Sync-FactorySessionIndex $context ([pscustomobject]@{ tasks = @($task) })
    Assert-Index ((Read-FactorySessionIndex $context 'T-1').updatedAt -ceq $stamp) 'an unchanged session rewrote the index.'

    # A second attempt closes the first and links the same orchestrator again.
    $task.attempts = 2
    $task.launchStartedAt = '2026-12-02T12:00:00.0000000Z'
    $task.backgroundSession = New-Session 'claude' 'bg2' '44444444-4444-4444-8444-444444444444' 'working' ''
    Save-State @($task)
    Register-FactoryLaunchSessionIndex $context $config $task
    $entries = Get-Entries 'T-1'
    Assert-Index ($entries.Count -eq 4) 'each attempt has its own entries.'
    Assert-Index (-not @($entries | Where-Object { $_.attempt -eq 1 -and -not $_.endedAt }).Count) 'a new attempt closes the previous one.'
    Assert-Index (@($entries | Where-Object { $_.attempt -eq 2 -and $_.role -eq 'orchestrator' -and $_.startedAt -ceq $task.launchStartedAt }).Count -eq 1) 'retry orchestrator window.'
    Assert-Index ((Register-FactoryOrchestratorSessionIndex $context 'claude' $o2) -eq 1) 'a new orchestrator links open tasks.'
    $current = @(Get-Entries 'T-1' 'orchestrator' | Where-Object attempt -eq 2)
    Assert-Index ($current.Count -eq 2 -and $current[0].endedAt -and -not $current[1].endedAt -and $current[1].sessionId -ceq $o2) 'orchestrator replacement.'


    # A finished task closes its open entries once, at its final update.
    $task.status = 'done'
    $task.updatedAt = Get-FactoryUtcTimestamp
    [IO.File]::SetLastWriteTimeUtc((Get-FactorySessionIndexPath $context 'T-1'), [DateTime]::UtcNow.AddHours(-1))
    $null = Sync-FactorySessionIndex $context ([pscustomobject]@{ tasks = @($task) })
    Assert-Index (-not @(Get-Entries 'T-1' | Where-Object { -not $_.endedAt }).Count) 'a finished task kept open entries.'
    Assert-Index (@(Get-Entries 'T-1' | Where-Object { $_.endedAt -ceq $task.updatedAt }).Count -eq 2) 'finished entries end at the task update.'
    Write-Host 'Session index registration regressions passed.' -ForegroundColor Green

    # Backfill: Claude attempts from event history, a rotation and a Google request.
    . (Join-Path $PluginRoot 'scripts\session-backfill.ps1')
    $old = [pscustomobject]@{
        id = 'T-3'; status = 'done'; attempts = 2; launchStartedAt = '2026-12-02T12:00:00.0000000Z'; updatedAt = '2026-12-02T14:00:00.0000000Z'
        backgroundSession = New-Session 'claude' 'bg9' '66666666-6666-4666-8666-666666666666' 'done' ''
    }
    $history = Join-Path (Join-Path $context.eventsPath (ConvertTo-FactoryTaskArtifactName 'T-3')) 'history'
    New-Item -ItemType Directory -Path $history -Force | Out-Null
    $events = @(
        @('55555555-5555-4555-8555-555555555555', '2026-12-01T10:00:00.0000000Z'),
        @('55555555-5555-4555-8555-555555555555', '2026-12-01T11:00:00.0000000Z'),
        @('66666666-6666-4666-8666-666666666666', '2026-12-02T13:00:00.0000000Z'))
    $number = 0
    foreach ($item in $events) {
        $event = @{ sessionId = $item[0]; capturedAt = $item[1]; hookEventName = 'Stop'; transcriptPath = Join-Path $context.sessionsPath "$($item[0]).jsonl" }
        [IO.File]::WriteAllText((Join-Path $history ("{0:d3}.json" -f ++$number)), ($event | ConvertTo-Json))
    }
    $rotations = Join-Path $data 'orchestrator-rotations'
    New-Item -ItemType Directory -Path $rotations -Force | Out-Null
    # o0 ran before the first record, so its start is unknown and it is never linked.
    $o0 = '00000000-0000-4000-8000-000000000000'
    $rotation = @{ status = 'activated'; runtime = 'claude'; activatedAt = '2026-12-01T09:00:00.0000000Z'; previousSessionId = $o0; newSessionId = $o1 }
    [IO.File]::WriteAllText((Join-Path $rotations 'r0.json'), ($rotation | ConvertTo-Json))
    $rotation = @{ status = 'activated'; runtime = 'claude'; activatedAt = '2026-12-02T09:00:00.0000000Z'; previousSessionId = $o1; newSessionId = $o2 }
    [IO.File]::WriteAllText((Join-Path $rotations 'r1.json'), ($rotation | ConvertTo-Json))
    Save-Identity $o2
    $google = [pscustomobject]@{
        id = 'T-4'; status = 'running'; attempts = 1; launchStartedAt = '2026-12-03T08:00:00.0000000Z'; updatedAt = '2026-12-03T08:00:00.0000000Z'
        backgroundSession = $null
    }
    $prefix = Join-Path $context.sessionsPath "$(ConvertTo-FactoryTaskArtifactName 'T-4')-a1"
    $request = @{ sessionId = 'g1'; taskId = 'T-4'; attempt = 1 }
    [IO.File]::WriteAllText("$prefix-google.json", ($request | ConvertTo-Json))
    $google.backgroundSession = New-Session 'google' 'g1' 'g1' 'working' "$prefix-google.log"
    # Three attempts: the earlier sessions cannot be told apart, so their attempt stays unknown.
    $third = [pscustomobject]@{
        id = 'T-6'; status = 'running'; attempts = 3; launchStartedAt = '2026-12-03T12:00:00.0000000Z'; updatedAt = '2026-12-03T12:00:00.0000000Z'
        backgroundSession = New-Session 'claude' 'bg6' '99999999-9999-4999-8999-999999999999' 'working' ''
    }
    $history = Join-Path (Join-Path $context.eventsPath (ConvertTo-FactoryTaskArtifactName 'T-6')) 'history'
    New-Item -ItemType Directory -Path $history -Force | Out-Null
    foreach ($item in @(@('77777777-7777-4777-8777-777777777777', '2026-12-01T10:30:00.0000000Z'), @('88888888-8888-4888-8888-888888888888', '2026-12-02T10:30:00.0000000Z'))) {
        $event = @{ sessionId = $item[0]; capturedAt = $item[1]; hookEventName = 'Stop'; transcriptPath = '' }
        [IO.File]::WriteAllText((Join-Path $history "$($item[0]).json"), ($event | ConvertTo-Json))
    }
    # Bounded: one task per call, resumed from the persisted cursor.
    $backfillState = [pscustomobject]@{ tasks = @($third, $google, $old) }
    $chunk = Invoke-FactorySessionIndexBackfill $context $backfillState $config -MaximumTasks 1
    Assert-Index ($chunk.cursor -ceq 'T-3' -and $chunk.tasks -eq 1 -and -not $chunk.completedAt) 'the first chunk stops after its limit.'
    Assert-Index ((Read-FactoryJson (Join-Path $data 'session-index\backfill.json')).cursor -ceq 'T-3' -and -not @(Get-Entries 'T-4').Count) 'the cursor is persisted before the next task.'
    $chunk = Invoke-FactorySessionIndexBackfill $context $backfillState $config -MaximumTasks 1
    Assert-Index ($chunk.cursor -ceq 'T-4' -and -not $chunk.completedAt -and -not @(Get-Entries 'T-6').Count) 'the next chunk resumes after the cursor.'
    $summary = Invoke-FactorySessionIndexBackfill $context $backfillState $config -MaximumTasks 1
    Assert-Index ($summary.completedAt -and $summary.tasks -eq 3 -and -not @($summary.warnings).Count) 'backfill completed without warnings.'
    $workers = @(Get-Entries 'T-3' 'worker' | Sort-Object attempt)
    Assert-Index ($workers.Count -eq 2 -and $workers[0].sessionId -like '5555*' -and $workers[1].sessionId -like '6666*') 'history sessions map to attempts.'
    Assert-Index ($workers[0].endedAt -ceq '2026-12-01T11:00:00.0000000Z' -and $workers[0].source -eq 'backfill') 'an earlier attempt ends at its last event.'
    Assert-Index ($workers[1].startedAt -ceq '2026-12-01T10:05:01.0000000Z') 'the recorded session start wins over a later event.'
    $linked = @(Get-Entries 'T-3' 'orchestrator' | Sort-Object attempt)
    Assert-Index ($linked.Count -eq 2 -and $linked[0].sessionId -ceq $o1 -and $linked[1].sessionId -ceq $o2) 'rotation windows link attempts.'
    $unknown = @(Get-Entries 'T-6' 'worker' | Where-Object { $null -eq $_.attempt })
    Assert-Index ($unknown.Count -eq 2 -and @(Get-Entries 'T-6' 'worker' | Where-Object attempt -eq 3).Count -eq 1) 'unproven attempts stay unknown.'
    Assert-Index (@(Get-Entries 'T-6' 'orchestrator').Count -eq 1 -and (Get-Entries 'T-6' 'orchestrator')[0].attempt -eq 3) 'an unknown attempt got an orchestrator link.'
    Assert-Index (-not @(@('T-3', 'T-4', 'T-6') | ForEach-Object { Get-Entries $_ } | Where-Object { $_.sessionId -ceq $o0 }).Count) 'a session with no proven start was linked.'
    Assert-Index (-not @(Get-Entries 'T-3' | Where-Object { -not $_.endedAt }).Count) 'a finished backfilled task is closed.'
    $gemini = Get-Entries 'T-4' 'worker'
    Assert-Index ($gemini.Count -eq 1 -and $gemini[0].engine -eq 'gemini' -and $gemini[0].transcriptPath -ceq "$prefix-google.log") 'Google request backfill.'
    Assert-Index ((Get-Entries 'T-4' 'orchestrator')[0].sessionId -ceq $o2) 'an open task links the current orchestrator.'
    Assert-Index ($null -eq (Invoke-FactorySessionIndexBackfill $context ([pscustomobject]@{ tasks = @($old) }) $config)) 'backfill runs once.'
    Assert-Index ([bool](Invoke-FactorySessionIndexBackfill $context ([pscustomobject]@{ tasks = @($old) }) $config -Force).completedAt) 'a forced backfill runs again.'
    Write-Host 'Session index backfill regressions passed.' -ForegroundColor Green
} finally {
    # Only remove the unique, locally created fixture directory.
    $fullFixture = [IO.Path]::GetFullPath($fixtureRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    if ((Split-Path -Parent $fullFixture) -ne $tempRoot -or (Split-Path -Leaf $fullFixture) -notlike 'factory-session-index-*') {
        throw "Unsafe session index fixture cleanup: $fullFixture"
    }
    if (Test-Path -LiteralPath $fullFixture) { Remove-Item -LiteralPath $fullFixture -Recurse -Force }
}
