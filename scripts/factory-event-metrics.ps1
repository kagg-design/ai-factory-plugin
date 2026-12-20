#requires -Version 7.6
# Factory measures computed only from the event log read contract
# (docs/dev/FACTORY-EVENT-LOG.md): Read-FactoryEvents -Detailed results in,
# plain objects out. No Asana, no Factory field, no state file is read here.
# Used by the console read bridge and factory-metrics.ps1; see
# docs/dev/FACTORY-METRICS.md for the definitions.

function ConvertTo-FactoryMetricTime {
    <# A UTC [DateTime] from an event timestamp or a date, or $null. An unspecified kind is read as UTC. #>
    param($Value)

    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    if ($Value -is [DateTime]) {
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) { return [DateTime]::SpecifyKind($Value, [DateTimeKind]::Utc) }
        return $Value.ToUniversalTime()
    }
    $parsed = [DateTimeOffset]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal
    if ($null -ne $Value -and [DateTimeOffset]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
        return $parsed.UtcDateTime
    }
    return $null
}

function Get-FactoryMetricTaskFact {
    <#
    The measures of one task from its events in append order. Operator waits
    are disjoint segments, so overlapping reasons are never counted twice:
      question  an open question that requires a human, or that the operator
                answered, until its answer, a newer question, or a move to a
                status other than awaiting-input, held or blocked;
      input     awaiting-input while no question for the orchestrator is open;
      held      held;
      go        awaiting-review that ended with a manual GO or an operator
                decision. The log has no review event, so this includes the
                AI review time, and MY CALL cannot be told from GO.
    #>
    param([string]$TaskId, [object[]]$Events)

    Set-StrictMode -Off
    $baseline = $Events[0].type -eq 'task.baseline'
    $human = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($event in $Events) {
        if (($event.type -eq 'question.asked' -and $event.data.requiresHuman -eq $true) -or
            ($event.type -eq 'question.answered' -and $event.actor -eq 'operator')) { [void]$human.Add([string]$event.data.questionId) }
    }
    $segments = [Collections.Generic.List[object]]::new()
    $pending = [Collections.Generic.List[object]]::new()
    $failures = [Collections.Generic.List[DateTime]]::new()
    $status = $null; $question = $null; $current = $null; $manual = $false; $hadInput = $false
    $pickup = $null; $done = $null
    # A task already past queued when the log began was picked up before it.
    $pickupKnown = -not $baseline -or [string]$Events[0].toStatus -in @('', 'queued')
    foreach ($event in $Events) {
        $at = $event.at
        $episodeEnded = $false
        switch -CaseSensitive ([string]$event.type) {
            'question.asked' { $id = [string]$event.data.questionId; $question = @{ id = $id; human = $human.Contains($id) } }
            'question.answered' {
                if ($event.actor -eq 'operator') { $hadInput = $true }
                if ($null -ne $question -and (-not $event.data.questionId -or [string]$event.data.questionId -ceq $question.id)) { $question = $null }
            }
            'go' {
                if ($event.data.mode -eq 'manual') { $hadInput = $true; if ($status -eq 'awaiting-review') { $manual = $true } }
            }
            'worker-session.started' { if ($null -eq $pickup) { $pickup = $at } }
        }
        if ($event.type -like 'task.*' -and $event.hasStatus) {
            $next = [string]$event.toStatus
            if ($status -eq 'awaiting-review' -and $next -ne 'awaiting-review') {
                $episodeEnded = $true
                if ($event.actor -eq 'operator') { $manual = $true }
            }
            if ($null -ne $question -and $next -notin @('awaiting-input', 'held', 'blocked')) { $question = $null }
            if ($null -eq $pickup -and $next -in @('starting', 'planning', 'running')) { $pickup = $at }
            if ($event.type -ne 'task.baseline') {
                if ($next -eq 'done') { $done = $at } else { $done = $null }
                if ($next -eq 'failed') { $failures.Add($at) }
            }
            $status = $next
        }
        $kind = if ($null -ne $question -and $question.human) { 'question' }
            elseif ($status -eq 'awaiting-input' -and $null -eq $question) { 'input' }
            elseif ($status -eq 'held') { 'held' }
            elseif ($status -eq 'awaiting-review') { 'review' }
            else { $null }
        if ($kind -cne $current.kind) {
            # Several events of one commit share a time; a zero-length state is no wait.
            if ($null -ne $current -and $at -gt $current.start) {
                $segment = [pscustomobject]@{ kind = $current.kind; start = $current.start; end = $at }
                if ($current.kind -eq 'review') { $pending.Add($segment) } else { $segments.Add($segment) }
            }
            $current = if ($kind) { @{ kind = $kind; start = $at } } else { $null }
        }
        if ($episodeEnded) {
            if ($manual) { foreach ($segment in $pending) { $segment.kind = 'go'; $segments.Add($segment) } }
            $pending.Clear(); $manual = $false
        }
    }
    $byKind = [ordered]@{ question = 0.0; input = 0.0; held = 0.0; go = 0.0 }
    foreach ($segment in $segments) { $byKind[$segment.kind] += ($segment.end - $segment.start).TotalHours }
    $waitHours = 0.0; foreach ($value in $byKind.Values) { $waitHours += $value }
    return [pscustomobject]@{
        taskId = $TaskId
        historyComplete = -not $baseline
        createdAt = $(if ($baseline) { $null } else { $Events[0].at })
        pickupAt = $(if ($pickupKnown) { $pickup } else { $null })
        doneAt = $done
        failures = $failures.ToArray()
        waits = $segments.ToArray()
        waitHours = $waitHours
        waitByKind = $byKind
        operatorInput = $hadInput -or $segments.Count -gt 0
        firstEventAt = $Events[0].at
        lastEventAt = $Events[-1].at
    }
}

function Get-FactoryMetricTaskFacts {
    <# Facts per task ID from a whole-log read, in first-seen order. Events without a readable ts are counted in untimed. #>
    param([object[]]$Events = @())

    Set-StrictMode -Off
    $byTask = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new([StringComparer]::Ordinal)
    $order = [Collections.Generic.List[string]]::new()
    $untimed = 0
    foreach ($event in @($Events)) {
        $id = [string]$event.taskId
        if (-not $id) { continue }
        $at = ConvertTo-FactoryMetricTime $event.ts
        if ($null -eq $at) { $untimed++; continue }
        $list = $null
        if (-not $byTask.TryGetValue($id, [ref]$list)) { $list = [Collections.Generic.List[object]]::new(); $byTask[$id] = $list; $order.Add($id) }
        $list.Add([pscustomobject]@{
            at = $at; type = [string]$event.type; actor = [string]$event.actor; data = $event.data
            hasStatus = $null -ne $event.PSObject.Properties['toStatus']; toStatus = $event.toStatus
        })
    }
    $facts = foreach ($id in $order) { Get-FactoryMetricTaskFact -TaskId $id -Events $byTask[$id].ToArray() }
    return [pscustomobject]@{ facts = @($facts); untimed = $untimed }
}

function Get-FactoryMetricsBaseline {
    <# Fixed reference values, measured once from board timestamps; never recomputed. #>
    return [ordered]@{
        source = 'Asana board timestamps (task created and completed)'
        period = [ordered]@{ start = '2026-11-16'; end = '2026-12-13' }
        measure = 'creation to completion'
        note = 'The baseline came from Asana timestamps and cannot separate waiting from work.'
        groups = @(
            [ordered]@{ key = 'board'; label = 'Whole board'; tickets = 71; medianHours = 4.2; within24h = 0.8 }
            [ordered]@{ key = 'largest-factory'; label = 'Largest factory alone'; tickets = 64; medianHours = 4.2; within24h = 0.78 }
        )
    }
}

function Get-FactoryMetricsDefinitions {
    return [ordered]@{
        timeZone = 'Weeks are UTC, Monday 00:00 to the next Monday 00:00.'
        creation = 'first-event'
        creationLabel = 'Creation is the earliest event the log has for the task (task queued). No event carries the ticket creation time. Tasks whose history starts with a baseline are left out.'
        pickup = 'Pickup is the first worker session start, or the first move to starting, planning or running.'
        done = 'A task counts in the week of its last move to done, unless it left done again.'
        timeMeasures = 'Time measures are medians with the share within 24 h, as in the baseline.'
        operatorWait = 'Time a task waited on a human: a question that requires one (or that the operator answered) until answered, awaiting input, held, and awaiting review that ended with a manual GO or an operator decision. The log records no review event, so awaiting GO and MY CALL include the AI review time and cannot be told apart.'
        withoutOperatorInput = 'Done tasks with no human question, operator answer, awaiting input, hold or manual GO. Tasks whose history starts with a baseline are left out.'
        failures = 'Moves to failed in the week, and the number of tasks they belong to.'
        escapedDefects = 'The event log has no escaped-defect signal, so escaped defects are not recorded. They are never estimated.'
    }
}

function Get-FactoryMetricWeeks {
    <# Count UTC weeks starting on Monday, oldest first; the last one holds Now. #>
    param([DateTime]$Now, [int]$Count)

    $today = (ConvertTo-FactoryMetricTime $Now).Date
    $current = $today.AddDays(-(([int]$today.DayOfWeek + 6) % 7))
    return @(for ($index = $Count - 1; $index -ge 0; $index--) {
        $start = $current.AddDays(-7 * $index)
        [pscustomobject]@{ start = $start; end = $start.AddDays(7); current = $index -eq 0 }
    })
}

function Get-FactoryMetricDurations {
    param([Collections.Generic.List[double]]$Hours, [int]$Excluded)

    $median = $null; $within = $null
    if ($Hours.Count) {
        $Hours.Sort()
        $middle = [int][Math]::Floor($Hours.Count / 2)
        $median = if ($Hours.Count % 2) { $Hours[$middle] } else { ($Hours[$middle - 1] + $Hours[$middle]) / 2 }
        $median = [Math]::Round($median, 2, [MidpointRounding]::AwayFromZero)
        $inside = 0; foreach ($value in $Hours) { if ($value -le 24) { $inside++ } }
        $within = [Math]::Round($inside / $Hours.Count, 4, [MidpointRounding]::AwayFromZero)
    }
    return [ordered]@{ count = $Hours.Count; excluded = $Excluded; medianHours = $median; within24h = $within }
}

function Measure-FactoryMetricWindow {
    <# The measures of the tasks done in [Start, End), and the failures in it. Loops, not pipelines: it runs per week. #>
    param([object[]]$Facts = @(), [DateTime]$Start, [DateTime]$End)

    $done = 0; $whole = 0; $without = 0
    $created = [Collections.Generic.List[double]]::new(); $picked = [Collections.Generic.List[double]]::new()
    $waited = [Collections.Generic.List[double]]::new()
    $byKind = [ordered]@{ question = 0.0; input = 0.0; held = 0.0; go = 0.0 }
    $failures = 0; $failedTasks = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($fact in $Facts) {
        foreach ($failure in $fact.failures) { if ($failure -ge $Start -and $failure -lt $End) { $failures++; [void]$failedTasks.Add($fact.taskId) } }
        if ($null -eq $fact.doneAt -or $fact.doneAt -lt $Start -or $fact.doneAt -ge $End) { continue }
        $done++
        # A done time before pickup or creation is clock skew, reported as a gap; it is never a negative duration.
        if ($null -ne $fact.pickupAt -and $fact.pickupAt -le $fact.doneAt) { $picked.Add(($fact.doneAt - $fact.pickupAt).TotalHours) }
        if (-not $fact.historyComplete) { continue }
        $whole++
        if ($fact.createdAt -le $fact.doneAt) { $created.Add(($fact.doneAt - $fact.createdAt).TotalHours) }
        $waited.Add($fact.waitHours)
        foreach ($kind in @($byKind.Keys)) { $byKind[$kind] += $fact.waitByKind[$kind] }
        if (-not $fact.operatorInput) { $without++ }
    }
    $total = 0.0; foreach ($value in $waited) { $total += $value }
    $waits = Get-FactoryMetricDurations -Hours $waited -Excluded ($done - $whole)
    $waits.totalHours = [Math]::Round($total, 2, [MidpointRounding]::AwayFromZero)
    foreach ($kind in @($byKind.Keys)) { $byKind[$kind] = [Math]::Round($byKind[$kind], 2, [MidpointRounding]::AwayFromZero) }
    $waits.byKind = $byKind
    return [ordered]@{
        tasksDone = $done
        creationToDone = Get-FactoryMetricDurations -Hours $created -Excluded ($done - $created.Count)
        pickupToDone = Get-FactoryMetricDurations -Hours $picked -Excluded ($done - $picked.Count)
        operatorWait = $waits
        doneWithoutOperatorInput = [ordered]@{
            count = $without; of = $whole; excluded = $done - $whole
            share = $(if ($whole) { [Math]::Round($without / $whole, 4, [MidpointRounding]::AwayFromZero) } else { $null })
        }
        failures = [ordered]@{ events = $failures; tasks = $failedTasks.Count }
        escapedDefects = [ordered]@{ status = 'not-recorded'; value = $null }
    }
}

function Get-FactoryMetricLogGaps {
    <#
    Every reason the log may lack events, with the time range it can affect
    (from/to $null: unbounded). LedgerStatuses maps task IDs to the ledger's
    status; a task the log replays as unfinished but the ledger does not list
    is a mismatch too. Without LedgerStatuses no replay check runs. LedgerAt,
    when given, is when the ledger read began: a task with an event newer
    than that may have moved after the ledger was read, so it is not checked.
    Facts (Get-FactoryMetricTaskFacts) add a clock-skew gap for each task
    done before its creation or pickup.
    #>
    param($Read, $LedgerStatuses = $null, [DateTime]$Now, [int]$Untimed = 0, [object[]]$Facts = @(), $LedgerAt = $null, $Replayed = $null)

    Set-StrictMode -Off
    $gaps = [Collections.Generic.List[object]]::new()
    $add = {
        param([string]$Kind, $From, $To, [string]$Message, [Collections.IDictionary]$Extra = @{})
        $gap = [ordered]@{ id = "g$($gaps.Count + 1)"; kind = $Kind; from = $From; to = $To; message = $Message }
        foreach ($key in $Extra.Keys) { $gap[$key] = $Extra[$key] }
        $gaps.Add($gap)
    }
    $events = @($Read.events)
    $times = [object[]]::new($events.Count)
    $lastAt = @{}; $newest = $null
    for ($index = 0; $index -lt $events.Count; $index++) {
        $event = $events[$index]
        $at = ConvertTo-FactoryMetricTime $event.ts
        $times[$index] = $at
        if ($null -eq $at) { continue }
        $lastAt[[string]$event.taskId] = $at
        if ($null -eq $newest -or $at -gt $newest) { $newest = $at }
    }
    if ($Read.complete -ne $true) {
        & $add 'incomplete-read' $null $null "The event log read is incomplete after $([int]$Read.passes) pass(es): a rotated segment is missing, or rotations raced the read. Events after the gap are still counted."
    }
    $invalid = [int]$Read.skipped.invalid; $partial = [int]$Read.skipped.partial
    if ($invalid) { & $add 'unreadable-lines' $null $null "$invalid line(s) of the event log are not readable events and were left out." @{ count = $invalid } }
    if ($partial) { & $add 'partial-line' $newest $Now "$partial unterminated last line(s), usually a write in progress, were left out." @{ count = $partial } }
    if ($Untimed) { & $add 'untimed-events' $null $null "$Untimed event(s) have no readable time and were left out." @{ count = $Untimed } }
    $previous = $null; $previousAt = $null
    for ($index = 0; $index -lt $events.Count; $index++) {
        $value = $events[$index].seq
        # JSON numbers read as [long]; anything else goes through the contract's parser.
        $seq = if ($value -is [long] -or $value -is [int]) { [long]$value } else { ConvertTo-FactoryEventSequence $value }
        if ($null -eq $seq -or $seq -lt 0) { continue }
        $at = $times[$index]
        $after = if ($null -eq $previous) { 0L } else { $previous }
        if ($seq -gt $after + 1) {
            $missing = $seq - $after - 1
            & $add 'missing-seq' $previousAt $at "seq $($after + 1)$(if ($missing -gt 1) { "-$($seq - 1)" }) missing ($missing event(s) lost)." @{ afterSeq = $after; beforeSeq = $seq; missing = $missing }
        } elseif ($null -ne $previous -and $seq -le $previous) {
            & $add 'out-of-order' $previousAt $at "seq $seq arrived after seq $previous." @{ afterSeq = $previous; beforeSeq = $seq; missing = 0 }
        }
        $previous = if ($null -eq $previous) { $seq } else { [Math]::Max($previous, $seq) }
        if ($null -ne $at) { $previousAt = $at }
    }
    if ($null -ne $LedgerStatuses) {
        $ledger = [ordered]@{}
        $pairs = if ($LedgerStatuses -is [Collections.IDictionary]) { $LedgerStatuses.GetEnumerator() } else { $LedgerStatuses.PSObject.Properties }
        foreach ($pair in $pairs) { $ledger[[string]$pair.Name] = [string]$pair.Value }
        $replayed = if ($null -ne $Replayed) { $Replayed } else { Get-FactoryReplayedTaskStatuses -Events $events }
        $ledgerTime = if ($null -ne $LedgerAt) { ConvertTo-FactoryMetricTime $LedgerAt }
        $settled = { param([string]$Id) $null -eq $ledgerTime -or -not $lastAt.ContainsKey($Id) -or $lastAt[$Id] -le $ledgerTime }
        foreach ($id in $ledger.Keys) {
            $replay = if ($replayed.Contains($id)) { [string]$replayed[$id] } else { $null }
            if ($replay -cne $ledger[$id] -and (& $settled $id)) {
                & $add 'replay-mismatch' $lastAt[$id] $Now "Task ${id}: the ledger says '$($ledger[$id])', the event log replays $(if ($null -eq $replay) { 'no status' } else { "'$replay'" })." @{ taskId = $id; ledgerStatus = $ledger[$id]; replayedStatus = $replay }
            }
        }
        foreach ($id in $replayed.Keys) {
            if (-not $ledger.Contains([string]$id) -and [string]$replayed[$id] -ne 'done' -and (& $settled ([string]$id))) {
                & $add 'replay-mismatch' $lastAt[[string]$id] $Now "Task ${id}: the event log replays '$($replayed[$id])', but the ledger does not list it as unfinished." @{ taskId = [string]$id; ledgerStatus = $null; replayedStatus = [string]$replayed[$id] }
            }
        }
    }
    foreach ($fact in @($Facts)) {
        if ($null -eq $fact.doneAt) { continue }
        $early = [ordered]@{}
        if ($null -ne $fact.createdAt -and $fact.createdAt -gt $fact.doneAt) { $early.creation = $fact.createdAt }
        if ($null -ne $fact.pickupAt -and $fact.pickupAt -gt $fact.doneAt) { $early.pickup = $fact.pickupAt }
        if (-not $early.Count) { continue }
        $latest = ($early.Values | Measure-Object -Maximum).Maximum
        $what = @($early.Keys) -join ' and '
        & $add 'clock-skew' $fact.doneAt $latest "Task $($fact.taskId): done at $($fact.doneAt.ToString('o')), before its $what (event times out of order); its $what to done time is left out." @{ taskId = [string]$fact.taskId }
    }
    return $gaps.ToArray()
}

function Get-FactoryMetricWindowGaps {
    <#
    IDs of the gaps that can affect the measures of [Start, End): a gap whose
    range overlaps the window, or overlaps the lifetime (first event to done)
    of a task done in it, because a task counts in the week it was done even
    when the events it lost fall earlier. Gap times are [DateTime] or text.
    #>
    param([object[]]$Gaps = @(), [object[]]$Facts = @(), [DateTime]$Start, [DateTime]$End)

    Set-StrictMode -Off
    $lives = [Collections.Generic.List[object]]::new()
    foreach ($fact in $Facts) {
        if ($null -eq $fact.doneAt -or $fact.doneAt -lt $Start -or $fact.doneAt -ge $End -or $null -eq $fact.firstEventAt) { continue }
        # A clock-skewed task can be done before its first event.
        $lives.Add($(if ($fact.firstEventAt -le $fact.doneAt) { , @($fact.firstEventAt, $fact.doneAt) } else { , @($fact.doneAt, $fact.firstEventAt) }))
    }
    return @(foreach ($gap in @($Gaps)) {
        $from = if ($null -ne $gap.from) { ConvertTo-FactoryMetricTime $gap.from }
        $to = if ($null -ne $gap.to) { ConvertTo-FactoryMetricTime $gap.to }
        $touches = ($null -eq $from -or $from -lt $End) -and ($null -eq $to -or $to -ge $Start)
        foreach ($life in $lives) {
            if ($touches) { break }
            $touches = ($null -eq $from -or $from -le $life[1]) -and ($null -eq $to -or $to -ge $life[0])
        }
        if ($touches) { $gap.id }
    })
}

function ConvertTo-FactoryMetricWeeks {
    param([object[]]$Weeks, [object[]]$Facts, [object[]]$Gaps, [switch]$Unreadable)

    return @(foreach ($week in $Weeks) {
        [ordered]@{
            start = $week.start.ToString('o'); end = $week.end.ToString('o'); current = $week.current
            gaps = @(Get-FactoryMetricWindowGaps -Gaps $Gaps -Facts $Facts -Start $week.start -End $week.end)
            measures = $(if ($Unreadable) { $null } else { Measure-FactoryMetricWindow -Facts $Facts -Start $week.start -End $week.end })
        }
    })
}

function ConvertTo-FactoryMetricGapOutput {
    param($Gap)
    $copy = [ordered]@{}
    foreach ($key in $Gap.Keys) { $value = $Gap[$key]; $copy[$key] = if ($value -is [DateTime]) { $value.ToString('o') } else { $value } }
    return $copy
}

function Get-FactoryEventMetricsReport {
    <#
    Weekly measures per factory and in total. Factories are objects with
    projectId, name, read (a Read-FactoryEvents -Detailed result),
    ledgerStatuses and ledgerAt (optional, see Get-FactoryMetricLogGaps) and
    error (set when the factory could not be read). taskFacts
    (Get-FactoryMetricTaskFacts) and replayedStatuses of the same read may be
    given, so a caller that keeps a read does not derive them again. The total pools the tasks of every factory, so its medians are
    never medians of medians, and lists the gaps of every factory.
    #>
    param([object[]]$Factories = @(), [ValidateRange(1, 26)][int]$Weeks = 8, $Now = [DateTime]::UtcNow)

    Set-StrictMode -Off
    $at = ConvertTo-FactoryMetricTime $Now
    if ($null -eq $at) { throw 'Now must be a time.' }
    $weekList = Get-FactoryMetricWeeks -Now $at -Count $Weeks
    $pooled = [Collections.Generic.List[object]]::new()
    $totalGaps = [Collections.Generic.List[object]]::new()
    $entries = @(foreach ($factory in @($Factories)) {
        $projectId = [string]$factory.projectId
        $unreadable = $null -ne $factory.error -or $null -eq $factory.read
        if ($unreadable) {
            $message = if ($factory.error.message) { [string]$factory.error.message } else { 'The factory could not be read.' }
            $gaps = @([ordered]@{ id = 'g1'; kind = 'unreadable-factory'; from = $null; to = $null; message = $message })
            $facts = @()
        } else {
            $read = if ($null -ne $factory.taskFacts) { $factory.taskFacts } else { Get-FactoryMetricTaskFacts -Events @($factory.read.events) }
            $facts = @($read.facts)
            $gaps = @(Get-FactoryMetricLogGaps -Read $factory.read -LedgerStatuses $factory.ledgerStatuses -Now $at -Untimed $read.untimed -Facts $facts -LedgerAt $factory.ledgerAt -Replayed $factory.replayedStatuses)
        }
        foreach ($fact in $facts) { $pooled.Add($fact) }
        foreach ($gap in $gaps) {
            $copy = [ordered]@{ id = "$projectId/$($gap.id)"; projectId = $projectId }
            foreach ($key in $gap.Keys) { if ($key -ne 'id') { $copy[$key] = $gap[$key] } }
            $totalGaps.Add($copy)
        }
        [ordered]@{
            projectId = $projectId; name = [string]$factory.name; error = $factory.error
            read = $(if ($unreadable) { $null } else { [ordered]@{ complete = $factory.read.complete -eq $true; passes = $factory.read.passes; events = @($factory.read.events).Count; skipped = $factory.read.skipped } })
            gaps = @($gaps | ForEach-Object { ConvertTo-FactoryMetricGapOutput $_ })
            weeks = @(ConvertTo-FactoryMetricWeeks -Weeks $weekList -Facts $facts -Gaps $gaps -Unreadable:$unreadable)
        }
    })
    return [ordered]@{
        schemaVersion = 1; generatedAt = $at.ToString('o'); timeZone = 'UTC'; weekStart = 'Monday'; weeks = $Weeks
        definitions = Get-FactoryMetricsDefinitions
        baseline = Get-FactoryMetricsBaseline
        factories = $entries
        total = [ordered]@{
            factories = $entries.Count
            gaps = @($totalGaps | ForEach-Object { ConvertTo-FactoryMetricGapOutput $_ })
            weeks = @(ConvertTo-FactoryMetricWeeks -Weeks $weekList -Facts $pooled.ToArray() -Gaps $totalGaps.ToArray())
        }
    }
}
