#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

# Factory measures from an event log fixture: operator waits, a task done
# without operator input, failures, a week boundary, baselines and gaps.
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
. (Join-Path $PluginRoot 'scripts\factory-event-metrics.ps1')

function Assert-Metrics {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "EVENT METRICS: $Message" }
}

$script:fixture = [Collections.Generic.List[object]]::new()
function Add-MetricEvent {
    param([string]$TaskId, [string]$At, [string]$Type, [string]$Actor = 'factory', [hashtable]$Data = @{}, [string]$To = '')
    $event = [ordered]@{ schemaVersion = 1; seq = $null; eventId = [Guid]::NewGuid().ToString(); ts = $At; projectId = 'metrics-01020304'; taskId = $TaskId; attempt = 1; type = $Type }
    if ($Type -like 'task.*') { $event.fromStatus = $null; $event.toStatus = $To }
    $event.actor = $Actor; $event.data = $Data
    $script:fixture.Add([pscustomobject]$event)
}
function Add-MetricStatus { param([string]$TaskId, [string]$At, [string]$Status, [string]$Actor = 'factory') Add-MetricEvent $TaskId $At "task.$Status" $Actor -To $Status }

# A: a human question (2 h) and a manual GO after awaiting-review (3 h).
Add-MetricStatus A '2026-12-14T08:00:00Z' queued
Add-MetricEvent A '2026-12-14T08:10:00Z' worker-session.started -Data @{ runtime = 'claude'; backgroundId = 'bg-a' }
Add-MetricStatus A '2026-12-14T08:10:00Z' starting
Add-MetricStatus A '2026-12-14T08:15:00Z' running
Add-MetricEvent A '2026-12-14T09:00:00Z' question.asked worker @{ channel = 'factory'; questionId = 'result:a'; requiresHuman = $true }
Add-MetricStatus A '2026-12-14T09:00:00Z' awaiting-input
Add-MetricEvent A '2026-12-14T11:00:00Z' question.answered operator @{ questionId = 'result:a'; via = 'answer' }
Add-MetricStatus A '2026-12-14T11:00:00Z' running operator
Add-MetricStatus A '2026-12-14T12:00:00Z' awaiting-review
Add-MetricEvent A '2026-12-14T15:00:00Z' go operator @{ mode = 'manual' }
Add-MetricStatus A '2026-12-14T15:00:00Z' approved operator
Add-MetricStatus A '2026-12-14T15:05:00Z' integrating
Add-MetricStatus A '2026-12-14T15:30:00Z' done
# B: done without operator input; its automatic GO is no operator wait.
Add-MetricStatus B '2026-12-14T10:00:00Z' queued
Add-MetricStatus B '2026-12-14T10:05:00Z' starting
Add-MetricStatus B '2026-12-14T10:06:00Z' running
Add-MetricStatus B '2026-12-14T11:00:00Z' awaiting-review
Add-MetricEvent B '2026-12-14T11:30:00Z' go orchestrator @{ mode = 'automatic' }
Add-MetricStatus B '2026-12-14T11:30:00Z' approved orchestrator
Add-MetricStatus B '2026-12-14T12:00:00Z' done
# C: two failures, never done.
Add-MetricStatus C '2026-12-15T09:00:00Z' queued
Add-MetricStatus C '2026-12-15T09:10:00Z' starting
Add-MetricStatus C '2026-12-15T10:00:00Z' failed
Add-MetricStatus C '2026-12-15T10:30:00Z' queued operator
Add-MetricStatus C '2026-12-15T10:35:00Z' starting
Add-MetricStatus C '2026-12-15T11:00:00Z' failed
# D: created on Sunday, done on Monday; held 4 h, then a manual GO after 1 h.
Add-MetricStatus D '2026-12-13T20:00:00Z' queued
Add-MetricStatus D '2026-12-13T20:30:00Z' starting
Add-MetricStatus D '2026-12-13T21:00:00Z' held operator
Add-MetricStatus D '2026-12-14T01:00:00Z' running operator
Add-MetricStatus D '2026-12-14T02:00:00Z' awaiting-review
Add-MetricEvent D '2026-12-14T03:00:00Z' go operator @{ mode = 'manual' }
Add-MetricStatus D '2026-12-14T03:00:00Z' approved operator
Add-MetricStatus D '2026-12-14T03:30:00Z' done
# E: done on Sunday, so it counts in the previous week.
Add-MetricStatus E '2026-12-13T10:00:00Z' queued
Add-MetricStatus E '2026-12-13T11:00:00Z' running
Add-MetricStatus E '2026-12-13T22:00:00Z' awaiting-review
Add-MetricEvent E '2026-12-13T22:30:00Z' go operator @{ mode = 'manual' }
Add-MetricStatus E '2026-12-13T22:30:00Z' approved operator
Add-MetricStatus E '2026-12-13T23:00:00Z' done
# F: over 24 h; its ROCK question is answered by the orchestrator, so it is no operator wait.
Add-MetricStatus F '2026-12-10T08:00:00Z' queued
Add-MetricStatus F '2026-12-10T09:00:00Z' starting
Add-MetricEvent F '2026-12-11T08:00:00Z' question.asked worker @{ channel = 'rock'; questionId = 'q-rock'; requiresHuman = $false }
Add-MetricStatus F '2026-12-11T08:00:00Z' awaiting-input
Add-MetricEvent F '2026-12-12T08:00:00Z' question.answered orchestrator @{ questionId = 'q-rock'; via = 'answer' }
Add-MetricStatus F '2026-12-12T08:00:00Z' running orchestrator
Add-MetricStatus F '2026-12-15T06:00:00Z' awaiting-review
Add-MetricEvent F '2026-12-15T07:00:00Z' go orchestrator @{ mode = 'automatic' }
Add-MetricStatus F '2026-12-15T07:00:00Z' approved orchestrator
Add-MetricStatus F '2026-12-15T08:00:00Z' done
# G: in the log only from its baseline; done, but without creation, pickup or waits.
Add-MetricStatus G '2026-12-14T00:00:00Z' baseline
$script:fixture[-1].toStatus = 'running'
Add-MetricStatus G '2026-12-15T12:00:00Z' done
# H: already done at its baseline, so it never counts as done.
Add-MetricStatus H '2026-12-14T00:00:00Z' baseline
$script:fixture[-1].toStatus = 'done'

# Append order is commit order; one seq after C's first failure is lost.
$ordered = @($script:fixture | Sort-Object -Stable { [DateTimeOffset]::Parse($_.ts) })
$seq = 0
foreach ($event in $ordered) {
    $seq++
    if ($event.taskId -eq 'C' -and $event.ts -eq '2026-12-15T10:30:00Z') { $seq++ }
    $event.seq = $seq
}
$events = @($ordered | ForEach-Object { $_ | ConvertTo-Json -Depth 10 -Compress | ConvertFrom-Json -DateKind String })

$read = Get-FactoryMetricTaskFacts -Events $events
$facts = @{}; foreach ($fact in $read.facts) { $facts[$fact.taskId] = $fact }
Assert-Metrics ($read.untimed -eq 0 -and $facts.Count -eq 8) 'Every fixture task has facts.'
$a = $facts['A']
Assert-Metrics ($a.createdAt -eq (ConvertTo-FactoryMetricTime '2026-12-14T08:00:00Z') -and $a.pickupAt -eq (ConvertTo-FactoryMetricTime '2026-12-14T08:10:00Z') -and $a.doneAt -eq (ConvertTo-FactoryMetricTime '2026-12-14T15:30:00Z')) 'A: creation, pickup and done times.'
Assert-Metrics ($a.waitHours -eq 5 -and $a.waitByKind.question -eq 2 -and $a.waitByKind.go -eq 3 -and $a.waitByKind.input -eq 0 -and $a.operatorInput) "A: a question and a manual GO wait 5 h: $($a.waitByKind | ConvertTo-Json -Compress)"
Assert-Metrics ($facts['B'].waitHours -eq 0 -and -not $facts['B'].operatorInput) 'B: an automatic GO is no operator input.'
Assert-Metrics ($facts['C'].failures.Count -eq 2 -and $null -eq $facts['C'].doneAt) 'C: two failures and not done.'
$d = $facts['D']
Assert-Metrics ($d.waitByKind.held -eq 4 -and $d.waitByKind.go -eq 1 -and $d.operatorInput -and $d.pickupAt -eq (ConvertTo-FactoryMetricTime '2026-12-13T20:30:00Z')) "D: held 4 h and GO 1 h: $($d.waitByKind | ConvertTo-Json -Compress)"
Assert-Metrics ($facts['F'].waitHours -eq 0 -and -not $facts['F'].operatorInput) 'F: a question for the orchestrator is no operator wait.'
$g = $facts['G']
Assert-Metrics (-not $g.historyComplete -and $null -eq $g.createdAt -and $null -eq $g.pickupAt -and $g.doneAt -eq (ConvertTo-FactoryMetricTime '2026-12-15T12:00:00Z')) 'G: a baseline task has no creation or pickup.'
Assert-Metrics ($null -eq $facts['H'].doneAt) 'H: done before the log is not done in it.'

# A reopened task is no longer done; a question cleared by a move to running ends its wait.
$reopened = @(
    [pscustomobject]@{ taskId = 'R'; ts = '2026-12-14T08:00:00Z'; type = 'task.queued'; actor = 'factory'; toStatus = 'queued'; data = @{} }
    [pscustomobject]@{ taskId = 'R'; ts = '2026-12-14T09:00:00Z'; type = 'question.asked'; actor = 'worker'; data = @{ questionId = 's1'; requiresHuman = $true } }
    [pscustomobject]@{ taskId = 'R'; ts = '2026-12-14T09:00:00Z'; type = 'task.blocked'; actor = 'factory'; toStatus = 'blocked'; data = @{} }
    [pscustomobject]@{ taskId = 'R'; ts = '2026-12-14T10:30:00Z'; type = 'task.running'; actor = 'factory'; toStatus = 'running'; data = @{} }
    [pscustomobject]@{ taskId = 'R'; ts = '2026-12-14T11:00:00Z'; type = 'task.done'; actor = 'factory'; toStatus = 'done'; data = @{} }
    [pscustomobject]@{ taskId = 'R'; ts = '2026-12-14T12:00:00Z'; type = 'task.running'; actor = 'operator'; toStatus = 'running'; data = @{} }
    [pscustomobject]@{ taskId = 'R'; ts = 'not a time'; type = 'task.done'; actor = 'factory'; toStatus = 'done'; data = @{} }
)
$r = Get-FactoryMetricTaskFacts -Events $reopened
Assert-Metrics ($r.untimed -eq 1 -and $null -eq $r.facts[0].doneAt -and $r.facts[0].waitByKind.question -eq 1.5) 'A reopened task, an unanswered question and an untimed event.'

# A done time before creation and pickup (clock skew) is a gap, never a negative duration within 24 h.
$skewed = [pscustomobject]@{ complete = $true; passes = 1; skipped = @{ invalid = 0; partial = 0 }; events = @(
    [pscustomobject]@{ seq = 1; taskId = 'S'; ts = '2026-12-15T10:00:00Z'; type = 'task.queued'; actor = 'factory'; toStatus = 'queued'; data = @{} }
    [pscustomobject]@{ seq = 2; taskId = 'S'; ts = '2026-12-15T10:05:00Z'; type = 'task.running'; actor = 'factory'; toStatus = 'running'; data = @{} }
    [pscustomobject]@{ seq = 3; taskId = 'S'; ts = '2026-12-15T09:00:00Z'; type = 'task.done'; actor = 'factory'; toStatus = 'done'; data = @{} }
) }
$skew = Get-FactoryEventMetricsReport -Factories @([pscustomobject]@{ projectId = 'skew-01020304'; read = $skewed }) -Weeks 1 -Now '2026-12-16T12:00:00Z'
$skewWeek = $skew.factories[0].weeks[0]
Assert-Metrics ($skewWeek.measures.tasksDone -eq 1 -and $skewWeek.measures.creationToDone.count -eq 0 -and $skewWeek.measures.creationToDone.excluded -eq 1 -and $skewWeek.measures.pickupToDone.count -eq 0 -and $null -eq $skewWeek.measures.creationToDone.within24h) "Clock skew is left out: $($skewWeek.measures.creationToDone | ConvertTo-Json -Compress)"
$skewGap = $skew.factories[0].gaps[0]

# An event lost on Sunday affects a task done on Monday: the gap is listed in both weeks.
$lostOnSunday = [pscustomobject]@{ complete = $true; passes = 1; skipped = @{ invalid = 0; partial = 0 }; events = @(
    [pscustomobject]@{ seq = 1; taskId = 'W'; ts = '2026-12-13T10:00:00Z'; type = 'task.queued'; actor = 'factory'; toStatus = 'queued'; data = @{} }
    [pscustomobject]@{ seq = 2; taskId = 'W'; ts = '2026-12-13T11:00:00Z'; type = 'task.running'; actor = 'factory'; toStatus = 'running'; data = @{} }
    [pscustomobject]@{ seq = 4; taskId = 'W'; ts = '2026-12-13T13:00:00Z'; type = 'task.running'; actor = 'operator'; toStatus = 'running'; data = @{} }
    [pscustomobject]@{ seq = 5; taskId = 'W'; ts = '2026-12-14T09:00:00Z'; type = 'task.done'; actor = 'factory'; toStatus = 'done'; data = @{} }
    [pscustomobject]@{ seq = 6; taskId = 'V'; ts = '2026-12-14T12:00:00Z'; type = 'task.queued'; actor = 'factory'; toStatus = 'queued'; data = @{} }
    [pscustomobject]@{ seq = 7; taskId = 'V'; ts = '2026-12-14T13:00:00Z'; type = 'task.done'; actor = 'factory'; toStatus = 'done'; data = @{} }
) }
$lost = Get-FactoryEventMetricsReport -Factories @([pscustomobject]@{ projectId = 'lost-01020304'; read = $lostOnSunday }) -Weeks 3 -Now '2026-12-16T12:00:00Z'
$lostWeeks = $lost.factories[0].weeks
Assert-Metrics (@($lost.factories[0].gaps).Count -eq 1 -and $lost.factories[0].gaps[0].kind -eq 'missing-seq') 'seq 3 is lost on Sunday.'
Assert-Metrics ($lostWeeks[2].measures.tasksDone -eq 2 -and $lostWeeks[2].measures.doneWithoutOperatorInput.count -eq 2 -and (@($lostWeeks[2].gaps) -join ',') -eq 'g1') "Monday's week lists the gap of a task done in it: $(@($lostWeeks[2].gaps) -join ',')"
Assert-Metrics ((@($lostWeeks[1].gaps) -join ',') -eq 'g1' -and @($lostWeeks[0].gaps).Count -eq 0) 'The gap stays in the week of the lost event, and no other.'
$onlyV = @(Get-FactoryMetricWindowGaps -Gaps @($lost.factories[0].gaps) -Facts @((Get-FactoryMetricTaskFacts -Events $lostOnSunday.events).facts | Where-Object { $_.taskId -eq 'V' }) -Start ([DateTime]'2026-12-14T00:00:00Z').ToUniversalTime() -End ([DateTime]'2026-12-21T00:00:00Z').ToUniversalTime())
Assert-Metrics ($onlyV.Count -eq 0) 'A task that began after the gap does not list it.'
Assert-Metrics (@($skew.factories[0].gaps).Count -eq 1 -and $skewGap.kind -eq 'clock-skew' -and $skewGap.taskId -eq 'S' -and $skewGap.message -match 'before its creation and pickup' -and (@($skewWeek.gaps) -join ',') -eq 'g1') "Clock skew gap: $($skewGap | ConvertTo-Json -Compress)"

# The weekly report, read through Read-FactoryEvents from an NDJSON fixture.
$root = Join-Path ([IO.Path]::GetTempPath()) ('factory-event-metrics-' + [Guid]::NewGuid().ToString('N'))
$projectData = Join-Path $root 'projects\metrics-01020304'
try {
    $paths = Get-FactoryEventLogPaths -ProjectData $projectData
    New-Item -ItemType Directory -Path $paths.directory -Force | Out-Null
    [IO.File]::WriteAllText($paths.active, ((@($ordered | ForEach-Object { $_ | ConvertTo-Json -Depth 10 -Compress }) -join "`n") + "`n"), $script:FactoryUtf8NoBom)
    $logRead = Read-FactoryEvents -ProjectData $projectData -Detailed
    $factories = @(
        [pscustomobject]@{ projectId = 'metrics-01020304'; name = 'metrics'; read = $logRead; ledgerStatuses = @{ C = 'queued' } }
        [pscustomobject]@{ projectId = 'broken-0badf00d'; name = 'broken'; error = @{ kind = 'events-read'; message = 'access denied' } }
    )
    $report = Get-FactoryEventMetricsReport -Factories $factories -Weeks 2 -Now '2026-12-16T12:00:00Z' | ConvertTo-Json -Depth 32 | ConvertFrom-Json -DateKind String
    Assert-Metrics ($report.timeZone -eq 'UTC' -and $report.weekStart -eq 'Monday' -and $report.definitions.creation -eq 'first-event') 'The report names its time zone and creation source.'
    Assert-Metrics ($report.baseline.groups[0].tickets -eq 71 -and $report.baseline.groups[0].medianHours -eq 4.2 -and $report.baseline.groups[0].within24h -eq 0.8 -and $report.baseline.groups[1].tickets -eq 64 -and $report.baseline.groups[1].within24h -eq 0.78 -and $report.baseline.period.start -eq '2026-11-16') 'The fixed baseline.'
    $factory = $report.factories[0]
    Assert-Metrics ($factory.weeks.Count -eq 2 -and $factory.weeks[0].start -eq '2026-12-07T00:00:00.0000000Z' -and $factory.weeks[1].start -eq '2026-12-14T00:00:00.0000000Z' -and $factory.weeks[1].current -and -not $factory.weeks[0].current) 'Two UTC weeks from Monday, the last current.'
    $week = $factory.weeks[1].measures
    Assert-Metrics ($week.tasksDone -eq 5) "Current week: five tasks done, got $($week.tasksDone)."
    Assert-Metrics ($week.creationToDone.count -eq 4 -and $week.creationToDone.excluded -eq 1 -and $week.creationToDone.medianHours -eq 7.5 -and $week.creationToDone.within24h -eq 0.75) "Creation to done: $($week.creationToDone | ConvertTo-Json -Compress)"
    Assert-Metrics ($week.pickupToDone.count -eq 4 -and $week.pickupToDone.medianHours -eq 7.17 -and $week.pickupToDone.within24h -eq 0.75) "Pickup to done: $($week.pickupToDone | ConvertTo-Json -Compress)"
    $wait = $week.operatorWait
    Assert-Metrics ($wait.count -eq 4 -and $wait.medianHours -eq 2.5 -and $wait.within24h -eq 1 -and $wait.totalHours -eq 10 -and $wait.byKind.question -eq 2 -and $wait.byKind.held -eq 4 -and $wait.byKind.go -eq 4 -and $wait.byKind.input -eq 0) "Operator wait: $($wait | ConvertTo-Json -Compress)"
    Assert-Metrics ($week.doneWithoutOperatorInput.count -eq 2 -and $week.doneWithoutOperatorInput.of -eq 4 -and $week.doneWithoutOperatorInput.share -eq 0.5) 'Done without operator input: B and F.'
    Assert-Metrics ($week.failures.events -eq 2 -and $week.failures.tasks -eq 1) 'Failures: two moves to failed of one task.'
    Assert-Metrics ($week.escapedDefects.status -eq 'not-recorded' -and $null -eq $week.escapedDefects.value) 'Escaped defects are not recorded.'
    $last = $factory.weeks[0].measures
    Assert-Metrics ($last.tasksDone -eq 1 -and $last.creationToDone.medianHours -eq 13 -and $last.operatorWait.totalHours -eq 0.5 -and $last.doneWithoutOperatorInput.share -eq 0 -and $last.failures.events -eq 0) 'Previous week: E, done on Sunday.'
    Assert-Metrics ((@($factory.gaps.kind) -join ',') -eq 'missing-seq,replay-mismatch') "Gaps: $(@($factory.gaps.kind) -join ',')"
    Assert-Metrics ($factory.gaps[0].missing -eq 1 -and $factory.gaps[1].taskId -eq 'C' -and $factory.gaps[1].replayedStatus -eq 'failed') 'The lost seq and the replay mismatch are described.'
    Assert-Metrics (@($factory.weeks[0].gaps).Count -eq 0 -and (@($factory.weeks[1].gaps) -join ',') -eq 'g1,g2') 'Gaps sit next to the week they affect.'
    $broken = $report.factories[1]
    Assert-Metrics ($null -eq $broken.weeks[1].measures -and $broken.gaps[0].kind -eq 'unreadable-factory' -and $broken.gaps[0].message -eq 'access denied') 'An unreadable factory is a gap, not zeros.'
    Assert-Metrics ($report.total.factories -eq 2 -and $report.total.weeks[1].measures.tasksDone -eq 5 -and $report.total.weeks[1].measures.creationToDone.medianHours -eq 7.5) 'The total pools the tasks.'
    # A task whose last event is newer than the ledger read may just have moved: no mismatch is reported for it.
    $kindsAt = { param($LedgerAt) @(Get-FactoryMetricLogGaps -Read $logRead -LedgerStatuses @{ C = 'queued' } -Now ([DateTime]'2026-12-16T12:00:00Z').ToUniversalTime() -LedgerAt $LedgerAt | ForEach-Object { $_.kind }) -join ',' }
    Assert-Metrics ((& $kindsAt '2026-12-15T10:59:00Z') -eq 'missing-seq' -and (& $kindsAt '2026-12-15T11:00:00Z') -eq 'missing-seq,replay-mismatch') 'The replay is checked only for tasks the ledger read could see.'
    Assert-Metrics ((@($report.total.weeks[0].gaps) -join ',') -eq 'broken-0badf00d/g1' -and @($report.total.weeks[1].gaps).Count -eq 3) "Total gaps: $(@($report.total.weeks[1].gaps) -join ',')"

    # Unreadable and partial lines and an incomplete read affect the weeks they can touch.
    [IO.File]::AppendAllText($paths.active, "garbage`n{`"eventId`":`"half", $script:FactoryUtf8NoBom)
    [IO.File]::WriteAllText((Join-Path $paths.directory 'factory-events.000002.ndjson'), '')
    $damaged = Get-FactoryEventMetricsReport -Factories @([pscustomobject]@{ projectId = 'metrics-01020304'; read = (Read-FactoryEvents -ProjectData $projectData -Detailed) }) -Weeks 2 -Now '2026-12-16T12:00:00Z'
    $kinds = @($damaged.factories[0].gaps | ForEach-Object { $_.kind })
    Assert-Metrics (($kinds -join ',') -eq 'incomplete-read,unreadable-lines,partial-line,missing-seq') "Damaged log gaps: $($kinds -join ',')"
    Assert-Metrics ((@($damaged.factories[0].weeks[0].gaps) -join ',') -eq 'g1,g2' -and (@($damaged.factories[0].weeks[1].gaps) -join ',') -eq 'g1,g2,g3,g4') 'The partial line only touches the latest week.'
    Assert-Metrics ($damaged.factories[0].weeks[1].measures.tasksDone -eq 5) 'Measures stay computed next to their gaps.'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

# factory-metrics.ps1 on the same fixture, through project-context and Read-FactoryEvents.
$savedHome = $env:CLAUDE_FACTORY_HOME
$cliRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-metrics-cli-' + [Guid]::NewGuid().ToString('N'))
try {
    $env:CLAUDE_FACTORY_HOME = Join-Path $cliRoot 'runtime'
    $repository = Join-Path $cliRoot 'repo'
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git -C $repository init -q
    Assert-Metrics ($LASTEXITCODE -eq 0) 'git init failed.'
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $paths = Get-FactoryEventLogPaths -ProjectData $context.projectData
    New-Item -ItemType Directory -Path $paths.directory -Force | Out-Null
    [IO.File]::WriteAllText($paths.active, ((@($ordered | ForEach-Object { $_ | ConvertTo-Json -Depth 10 -Compress }) -join "`n") + "`n"), $script:FactoryUtf8NoBom)
    $ledger = Read-FactoryJson -Path $context.statePath
    Set-FactoryProperty -Target $ledger -Name 'tasks' -Value @([pscustomobject]@{ id = 'C'; status = 'queued' })
    Set-FactoryProperty -Target $ledger -Name 'eventSequence' -Value $seq
    [IO.File]::WriteAllText($context.statePath, ($ledger | ConvertTo-Json -Depth 20), $script:FactoryUtf8NoBom)
    $metrics = Join-Path $PluginRoot 'factory-metrics.ps1'
    $snapshot = { @(Get-ChildItem -LiteralPath $context.projectData -File -Recurse | ForEach-Object { "$($_.FullName):$((Get-FileHash -LiteralPath $_.FullName).Hash)" }) -join '|' }
    $before = & $snapshot
    $dry = @(& $metrics -Repository $repository -Until '2026-12-16T12:00:00Z' -Weeks 2 -Post -DryRun) -join "`n"
    Assert-Metrics ((& $snapshot) -eq $before) 'DryRun wrote files.'
    Assert-Metrics ($dry -like "[[]factory-metrics[]] $($context.projectKey)*" -and $dry -match 'no Asana data') 'The summary names the factory and its source.'
    Assert-Metrics ($dry -match 'Window 2026-12-09T12:00:00\.0000000Z to 2026-12-16T12:00:00\.0000000Z: done 6; creation to done median 7\.5 h, 80% within 24 h \(n=5, 1 left out\)') "Window line: $dry"
    Assert-Metrics ($dry -match 'Week of 2026-12-14 \(current\): done 5; creation to done median 7\.5 h, 75% within 24 h' -and $dry -match 'Week of 2026-12-07: done 1;') 'Week lines.'
    Assert-Metrics ($dry -match 'operator wait median 2\.5 h, 100% within 24 h \(n=4, 1 left out\), total 10 h \(question 2 h, input 0 h, held 4 h, GO or MY CALL 4 h\)') 'Operator wait line.'
    Assert-Metrics ($dry -match 'done without operator input 2/4 \(50%\); failures 2 \(1 task\(s\)\); escaped defects not recorded') 'Input, failures and escaped defects.'
    Assert-Metrics ($dry -match 'Whole board 71 tickets, median 4\.2 h, 80% within 24 h' -and $dry -match 'cannot separate waiting from work') 'The baseline is printed.'
    Assert-Metrics ($dry -match '- g1 missing-seq: seq \d+ missing' -and $dry -match "- g2 replay-mismatch: Task C: the ledger says 'queued'" -and $dry -match '\[gaps: g1, g2\]') 'Gaps are printed next to the affected lines.'
    foreach ($run in 1..2) { $null = & $metrics -Repository $repository -Until '2026-12-16T12:00:00Z' -Weeks 2 -Post }
    $folder = Join-Path $context.projectData 'metrics\event-log'
    $rows = @(Import-Csv -LiteralPath (Join-Path $folder 'weekly.csv'))
    Assert-Metrics ($rows.Count -eq 2 -and $rows[0].done -eq '6' -and $rows[0].gaps -eq '2' -and $rows[0].escaped_defects -eq 'not recorded') 'Each -Post appends one weekly row.'
    $latest = Get-Content -LiteralPath (Join-Path $folder 'latest.json') -Raw | ConvertFrom-Json -DateKind String
    Assert-Metrics ($latest.factories[0].weeks[1].measures.tasksDone -eq 5 -and (Get-Content -LiteralPath (Join-Path $folder 'latest.md') -Raw) -like '[[]factory-metrics[]]*') 'latest.json and latest.md are written.'
    Assert-Metrics ((Get-Help $metrics -Full | Out-String) -match 'no\s+longer\s+reads\s+Asana') 'The help text documents the change.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    Remove-Item -LiteralPath $cliRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output 'Event metrics checks passed (task facts, weekly measures, baseline, gaps, factory-metrics.ps1).'
