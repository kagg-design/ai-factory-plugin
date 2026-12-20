#requires -Version 7.6
# Append-only NDJSON event log for factory task transitions.
# Schema and contract: docs/dev/FACTORY-EVENT-LOG.md. Dot-sourced by factory-common.ps1.

# Scripts invoked with & can inherit these functions without the loader's
# script variables. Only the actor pin belongs to the calling script.

function Get-FactoryEventLogPaths {
    param([Parameter(Mandatory = $true)][string]$ProjectData)

    $directory = Join-Path ([IO.Path]::GetFullPath($ProjectData)) 'events'
    return [pscustomobject]@{ directory = $directory; active = Join-Path $directory 'factory-events.ndjson' }
}

function Get-FactoryEventLogMaxBytes {
    $configured = 0L
    if ([long]::TryParse([string]$env:CLAUDE_FACTORY_EVENT_LOG_MAX_BYTES, [ref]$configured) -and $configured -gt 0) {
        return $configured
    }
    return [long]8MB
}

function Get-FactoryEventLogSegments {
    param([Parameter(Mandatory = $true)]$Paths)

    if (-not [IO.Directory]::Exists([string]$Paths.directory)) { return @() }
    $segments = foreach ($path in [IO.Directory]::GetFiles([string]$Paths.directory, 'factory-events.*.ndjson')) {
        $match = [regex]::Match([IO.Path]::GetFileName($path), '^factory-events\.(\d{6,})\.ndjson$')
        if ($match.Success) { [pscustomobject]@{ number = [long]$match.Groups[1].Value; path = $path } }
    }
    return @($segments | Sort-Object number)
}

function Get-FactoryEventLogMutexName {
    param([Parameter(Mandatory = $true)]$Paths)
    return "Local\ClaudeFactoryEvents-$((Get-FactoryTextSha256 -Value ([string]$Paths.directory).ToLowerInvariant()).Substring(0, 32))"
}

function Write-FactoryEventLogWarning {
    param([string]$ProjectData, [string]$Message)

    try { [Console]::Error.WriteLine("WARNING: $Message") } catch {}
    try {
        $entry = [ordered]@{ timestamp = Get-FactoryUtcTimestamp; event = 'event-log-write-failed'; pid = $PID; error = $Message }
        [IO.File]::AppendAllText((Join-Path $ProjectData 'scheduler.stderr.log'),
            ($entry | ConvertTo-Json -EscapeHandling EscapeHtml -Compress) + [Environment]::NewLine)
    } catch {}
}

function Write-FactoryEvents {
    <# Appends events as one write. Never throws: returns $false after a warning. #>
    param(
        [Parameter(Mandatory = $true)][string]$ProjectData,
        [object[]]$Events = @(),
        [long]$MaxBytes = 0,
        [int]$LockTimeoutMilliseconds = 1000
    )

    if (@($Events).Count -eq 0) { return $true }
    try {
        $paths = Get-FactoryEventLogPaths -ProjectData $ProjectData
        $text = [Text.StringBuilder]::new()
        foreach ($event in @($Events)) {
            [void]$text.Append(($event | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10 -Compress)).Append("`n")
        }
        $bytes = [Text.Encoding]::UTF8.GetBytes($text.ToString())
        $limit = if ($MaxBytes -gt 0) { $MaxBytes } else { Get-FactoryEventLogMaxBytes }
        [void][IO.Directory]::CreateDirectory([string]$paths.directory)
        # One short named mutex per log orders appends and rotation across processes.
        $mutex = [Threading.Mutex]::new($false, (Get-FactoryEventLogMutexName -Paths $paths))
        $owned = $false
        try {
            try { $owned = $mutex.WaitOne($LockTimeoutMilliseconds) } catch [Threading.AbandonedMutexException] { $owned = $true }
            if (-not $owned) { throw "timed out after $LockTimeoutMilliseconds ms waiting for the event log lock" }
            $activeInfo = [IO.FileInfo]::new([string]$paths.active)
            if ($activeInfo.Exists -and $activeInfo.Length -gt 0 -and $activeInfo.Length + $bytes.Length -gt $limit) {
                $last = @(Get-FactoryEventLogSegments -Paths $paths | Select-Object -Last 1)
                $next = if ($last.Count -gt 0) { [long]$last[0].number + 1 } else { 1L }
                $segmentPath = Join-Path ([string]$paths.directory) ('factory-events.{0:D6}.ndjson' -f $next)
                # Readers open with FileShare.Delete, so they never block this rename.
                try { [IO.File]::Move([string]$paths.active, $segmentPath) } catch {
                    Write-FactoryEventLogWarning -ProjectData $ProjectData -Message "Factory event log rotation deferred: $($_.Exception.Message)"
                }
            }
            $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
            $stream = [IO.FileStream]::new([string]$paths.active, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, $share)
            try {
                $prefix = @()
                if ($stream.Length -gt 0) {
                    # Terminate a line left partial by an interrupted writer.
                    [void]$stream.Seek(-1, [IO.SeekOrigin]::End)
                    if ($stream.ReadByte() -ne 10) { $prefix = @([byte]10) }
                }
                [void]$stream.Seek(0, [IO.SeekOrigin]::End)
                if ($prefix.Count -gt 0) { $stream.WriteByte(10) }
                $stream.Write($bytes, 0, $bytes.Length)
                $stream.Flush()
            } finally { $stream.Dispose() }
        } finally {
            if ($owned) { $mutex.ReleaseMutex() }
            $mutex.Dispose()
        }
        return $true
    } catch {
        Write-FactoryEventLogWarning -ProjectData $ProjectData -Message "Factory event log write skipped: $($_.Exception.Message)"
        return $false
    }
}

function Read-FactoryEventLogFile {
    <#
    The complete lines of one log file. A partial last line is dropped and
    counted in -Statistics.partial, or in .invalid with -Rotated: a rotated
    segment is never written again, so its unterminated line stays broken.
    #>
    param([Parameter(Mandatory = $true)][string]$Path, [hashtable]$Statistics = $null, [switch]$Rotated)

    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
    try {
        $buffer = [IO.MemoryStream]::new()
        $stream.CopyTo($buffer)
        $text = [Text.Encoding]::UTF8.GetString($buffer.ToArray())
    } finally { $stream.Dispose() }
    $lines = $text.Split("`n")
    # The final element is empty after a complete line, or a partial write otherwise.
    if ($null -ne $Statistics -and $lines[-1].Trim()) { if ($Rotated) { $Statistics.invalid++ } else { $Statistics.partial++ } }
    return @($lines | Select-Object -First ([Math]::Max(0, $lines.Count - 1)))
}

function Add-FactoryEventLogLines {
    param([Collections.Generic.List[object]]$Events, [Collections.Generic.HashSet[string]]$Seen, [string[]]$Lines, [string]$TaskId, [hashtable]$Statistics = $null)

    foreach ($line in $Lines) {
        $json = $line.TrimEnd("`r")
        if (-not $json.Trim()) { continue }
        # A line that is not a JSON object with an eventId is unreadable; it is counted, never returned.
        try { $event = $json | ConvertFrom-Json -DateKind String } catch { if ($null -ne $Statistics) { $Statistics.invalid++ }; continue }
        $eventId = [string](Get-FactoryNestedValue -Target $event -Name 'eventId' -Default '')
        if (-not $eventId) { if ($null -ne $Statistics) { $Statistics.invalid++ }; continue }
        if (-not $Seen.Add($eventId)) { continue }
        if ($TaskId -and [string](Get-FactoryNestedValue -Target $event -Name 'taskId' -Default '') -cne $TaskId) { continue }
        $Events.Add($event)
    }
}

function Read-FactoryEvents {
    <#
    Returns events in append order across rotated segments; never takes a lock.
    Rotated segments are immutable, so they are read once; the active file
    counts only when no rotation happened while it was read. If rotations keep
    racing the scan, the segments read so far, a consistent prefix, are
    returned and the result is marked incomplete. Segments are numbered from 1
    without gaps: a missing number, the first included, also marks it
    incomplete, and the events after the gap are still returned.
    -Detailed returns { events, complete, passes, skipped }, otherwise a warning
    is written. skipped counts the lines left out: invalid (not JSON, or no
    eventId, or an unterminated last line of a rotated segment) and partial
    (an unterminated last line of the active file, usually a write in progress).
    #>
    param([Parameter(Mandatory = $true)][string]$ProjectData, [string]$TaskId = '', [switch]$Detailed, [int]$MaxPasses = 50)

    $paths = Get-FactoryEventLogPaths -ProjectData $ProjectData
    $events = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $lastSegment = 0L
    $complete = $false
    $missingSegment = $false
    $pass = 0
    $skipped = @{ invalid = 0; partial = 0 }
    while (-not $complete -and $pass -lt $MaxPasses) {
        $pass++
        foreach ($segment in @(Get-FactoryEventLogSegments -Paths $paths)) {
            if ([long]$segment.number -le $lastSegment) { continue }
            # The factory never deletes segments; a vanished or skipped number, 1 included, is a gap.
            if ([long]$segment.number -ne $lastSegment + 1) { $missingSegment = $true }
            try { Add-FactoryEventLogLines $events $seen (Read-FactoryEventLogFile -Path ([string]$segment.path) -Statistics $skipped -Rotated) $TaskId $skipped }
            catch [IO.FileNotFoundException] { $missingSegment = $true }
            $lastSegment = [long]$segment.number
        }
        $active = @()
        # The active file counts only on the pass that keeps it, and so do its skipped lines.
        $activeSkipped = @{ invalid = 0; partial = 0 }
        try { $active = Read-FactoryEventLogFile -Path ([string]$paths.active) -Statistics $activeSkipped }
        catch [IO.FileNotFoundException] {} catch [IO.DirectoryNotFoundException] {}
        $newest = @(Get-FactoryEventLogSegments -Paths $paths | Select-Object -Last 1)
        if ($newest.Count -eq 0 -or [long]$newest[0].number -le $lastSegment) {
            Add-FactoryEventLogLines $events $seen $active $TaskId $activeSkipped
            $skipped.invalid += $activeSkipped.invalid; $skipped.partial += $activeSkipped.partial
            $complete = $true
        }
    }
    $complete = $complete -and -not $missingSegment
    if (-not $complete -and -not $Detailed) {
        Write-Warning "Factory event log read is incomplete after $pass pass(es); returning the consistent prefix."
    }
    if ($Detailed) {
        return [pscustomobject]@{ events = $events.ToArray(); complete = $complete; passes = $pass
            skipped = [pscustomobject]@{ invalid = [int]$skipped.invalid; partial = [int]$skipped.partial } }
    }
    return $events.ToArray()
}

function Set-FactoryEventActor {
    <#
    Pins the actor for ledger writes of the calling script. The pin lives in
    that script's scope, so a script run with & keeps its own. Unless
    -ScriptOnly, CLAUDE_FACTORY_EVENT_ACTOR is set too, for child processes
    that act on the same actor's behalf. A long-lived child that is another
    actor pins its own at entry, or is started through
    Invoke-FactoryWithoutEventActor: orchestrators, the shared Codex
    app-server and the incident runner.
    #>
    param([Parameter(Mandatory = $true)][ValidateSet('factory', 'orchestrator', 'worker', 'operator')][string]$Actor, [switch]$ScriptOnly)

    Set-Variable -Name FactoryEventActorPin -Scope Script -Value $Actor
    if (-not $ScriptOnly) { $env:CLAUDE_FACTORY_EVENT_ACTOR = $Actor }
}

function Invoke-FactoryWithEventActor {
    <# Runs a child launch with CLAUDE_FACTORY_EVENT_ACTOR set for that child only, and returns its output. #>
    param([Parameter(Mandatory = $true)][ValidateSet('factory', 'orchestrator', 'worker', 'operator')][string]$Actor, [Parameter(Mandatory = $true)][scriptblock]$Launch)

    $previous = [Environment]::GetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', 'Process')
    [Environment]::SetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', $Actor, 'Process')
    try { & $Launch } finally { [Environment]::SetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', $previous, 'Process') }
}

function Invoke-FactoryWithoutEventActor {
    <# Runs a child launch with CLAUDE_FACTORY_EVENT_ACTOR unset, so the child resolves its own actor, and returns its output. #>
    param([Parameter(Mandatory = $true)][scriptblock]$Launch)

    $previous = [Environment]::GetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', 'Process')
    [Environment]::SetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', $null, 'Process')
    try { & $Launch } finally { [Environment]::SetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', $previous, 'Process') }
}

function Get-FactoryEventActor {
    $pinned = [string](Get-Variable -Name FactoryEventActorPin -Scope Script -ValueOnly -ErrorAction SilentlyContinue)
    if ($pinned) { return $pinned }
    $explicit = [string]$env:CLAUDE_FACTORY_EVENT_ACTOR
    if ($explicit -and $explicit -in @('factory', 'orchestrator', 'worker', 'operator')) { return $explicit.ToLowerInvariant() }
    if ($env:CLAUDE_FACTORY_TASK_ID) { return 'worker' }
    if ($env:CLAUDE_FACTORY_ORCHESTRATOR) { return 'orchestrator' }
    return 'operator'
}

function Get-FactoryEventSessionInfo {
    param($Task)

    $session = if ($null -ne $Task) { Get-FactoryNestedValue -Target $Task -Name 'backgroundSession' } else { $null }
    $id = [string](Get-FactoryNestedValue -Target $session -Name 'id' -Default '')
    if (-not $id) { return $null }
    $state = [string](Get-FactoryNestedValue -Target $session -Name 'state' -Default (Get-FactoryNestedValue -Target $session -Name 'status' -Default ''))
    $sessionId = [string](Get-FactoryNestedValue -Target $session -Name 'sessionId' -Default '')
    return [pscustomobject]@{
        id = $id; sessionId = $(if ($sessionId) { $sessionId } else { $id }); state = $state
        runtime = [string](Get-FactoryNestedValue -Target $session -Name 'runtime' -Default 'claude')
        open = $state -notin @('done', 'stopped', 'failed')
    }
}

function Test-FactoryEventTimeAfter {
    param($Later, $Earlier)

    $a = [DateTimeOffset]::MinValue; $b = [DateTimeOffset]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal
    return [DateTimeOffset]::TryParse([string]$Later, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$a) -and
        [DateTimeOffset]::TryParse([string]$Earlier, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$b) -and $a -gt $b
}

function Get-FactoryEventOpenQuestion {
    <#
    The question a task waits on, with a stable ID, or $null. In priority order:
    a pending Asana or ROCK question record; a blocked worker result not yet
    answered; an unvalidated worker message the task waits on in its session.
    A recorded plan, an invalid marker or a bare awaiting-input is no question.
    #>
    param($Task)

    if ($null -eq $Task) { return $null }
    $record = Get-FactoryNestedValue -Target $Task -Name 'asanaQuestion'
    if ($null -ne $record) {
        $storyGid = [string](Get-FactoryNestedValue $record 'storyGid' '')
        return [pscustomobject]@{
            kind = 'record'; channel = [string](Get-FactoryNestedValue $record 'channel' 'asana')
            id = $(if ($storyGid) { $storyGid } else { "asana:$([string](Get-FactoryNestedValue $record 'askedAt' ''))" })
            requiresHuman = [bool](Get-FactoryNestedValue $record 'requiresHuman' $false)
        }
    }
    $answeredAt = Get-FactoryNestedValue -Target $Task -Name 'answeredAt'
    $repliedAt = Get-FactoryNestedValue (Get-FactoryNestedValue -Target $Task -Name 'inSessionReply') 'capturedAt'
    $resultAt = Get-FactoryNestedValue -Target $Task -Name 'resultRecordedAt'
    if ([string](Get-FactoryNestedValue (Get-FactoryNestedValue -Target $Task -Name 'workerResult') 'status' '') -eq 'blocked') {
        $answered = if ($resultAt) { (Test-FactoryEventTimeAfter $answeredAt $resultAt) -or (Test-FactoryEventTimeAfter $repliedAt $resultAt) } else { [bool]$answeredAt }
        if (-not $answered) {
            return [pscustomobject]@{ kind = 'result'; channel = 'factory'; requiresHuman = $true
                id = "result:$(if ($resultAt) { [string]$resultAt } else { "attempt-$([int](Get-FactoryNestedValue $Task 'attempts' 0))" })" }
        }
    }
    $waiting = Get-FactoryNestedValue -Target $Task -Name 'inSessionWaiting'
    $waitedAt = Get-FactoryNestedValue -Target $waiting -Name 'capturedAt'
    if ([string](Get-FactoryNestedValue $waiting 'kind' '') -eq 'message' -and $waitedAt -and
        [string](Get-FactoryNestedValue $Task 'status' '') -in @('awaiting-input', 'held') -and
        -not (Test-FactoryEventTimeAfter $repliedAt $waitedAt) -and -not (Test-FactoryEventTimeAfter $answeredAt $waitedAt) -and
        -not (Test-FactoryEventTimeAfter $resultAt $waitedAt)) {
        return [pscustomobject]@{ kind = 'message'; channel = 'session'; requiresHuman = $true
            id = "session:$([string](Get-FactoryNestedValue $waiting 'sessionId' '')):$([string]$waitedAt)" }
    }
    return $null
}

function New-FactoryEventRecord {
    param(
        [string]$ProjectId, $Task, [string]$Type, [string]$Actor, $Session = $null,
        [switch]$Transition, $FromStatus = $null, $ToStatus = $null, [Collections.IDictionary]$Data = @{}
    )

    $record = [ordered]@{
        schemaVersion = 1
        seq = $null
        eventId = [Guid]::NewGuid().ToString()
        ts = Get-FactoryUtcTimestamp
        projectId = $ProjectId
        taskId = [string](Get-FactoryNestedValue -Target $Task -Name 'id' -Default '')
        attempt = [int](Get-FactoryNestedValue -Target $Task -Name 'attempts' -Default 0)
        type = $Type
    }
    if ($Transition) { $record.fromStatus = $FromStatus; $record.toStatus = $ToStatus }
    $record.actor = $Actor
    if ($null -ne $Session) { $record.sessionId = [string]$Session.sessionId }
    $record.data = $Data
    return [pscustomobject]$record
}

function Get-FactoryEventTaskFingerprints {
    <# One string per task ID over every field event derivation reads. Equal strings mean no event. #>
    param([object[]]$Tasks = @())

    # Missing members read as null here; the caller runs under strict mode.
    Set-StrictMode -Off
    $prints = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($t in $Tasks) {
        if ($null -eq $t) { continue }
        $s = $t.backgroundSession; $q = $t.asanaQuestion; $w = $t.inSessionWaiting; $r = $t.inSessionReply
        $prints[[string]$t.id] = [pscustomobject]@{
            task = $t
            print = "$($t.status)|$($t.attempts)|$($s.id)|$($s.sessionId)|$($s.state)|$($s.status)|$($s.runtime)|$($q.storyGid)|$($q.askedAt)|$($q.channel)|$($q.requiresHuman)|$($t.answeredAt)|$($t.answerHash)|$($t.approval.approvedAt)|$($t.approval.source)|$($w.kind)|$($w.sessionId)|$($w.capturedAt)|$($r.messageId)|$($r.capturedAt)|$($t.workerResult.status)|$($t.resultRecordedAt)"
        }
    }
    return , $prints
}

function New-FactoryLedgerEvents {
    <# Derives events from one committed ledger replacement. Only identifiers and states are copied. #>
    param(
        $Previous, [Parameter(Mandatory = $true)]$Current, [Parameter(Mandatory = $true)][string]$ProjectId,
        [string[]]$RemovedTaskIds = @(), [hashtable]$Statistics = $null, [switch]$NormalizeCurrent
    )

    $actor = Get-FactoryEventActor
    $beforePrints = Get-FactoryEventTaskFingerprints -Tasks @((Get-FactoryNestedValue -Target $Previous -Name 'tasks' -Default @()))
    $currentPrints = Get-FactoryEventTaskFingerprints -Tasks @($Current.tasks)
    $before = @{}
    foreach ($entry in $beforePrints.GetEnumerator()) { $before[$entry.Key] = $entry.Value.task }
    $events = [Collections.Generic.List[object]]::new()
    $diffed = 0
    foreach ($entry in $currentPrints.GetEnumerator()) {
        # The scheduler rewrites the ledger every tick; most tasks are unchanged.
        $previousPrint = $null
        if ($beforePrints.TryGetValue($entry.Key, [ref]$previousPrint) -and $previousPrint.print -ceq $entry.Value.print) { continue }
        $diffed++
        $task = $entry.Value.task
        # An unserialized ledger may hold hashtables; read changed tasks as they will be stored.
        if ($NormalizeCurrent) { $task = $task | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 -Compress | ConvertFrom-Json -DateKind String }
        $old = $before[$entry.Key]
        $oldSession = Get-FactoryEventSessionInfo -Task $old
        $newSession = Get-FactoryEventSessionInfo -Task $task
        if ($null -ne $oldSession -and $oldSession.open -and ($null -eq $newSession -or $newSession.id -cne $oldSession.id -or -not $newSession.open)) {
            # A closed state ends the same session; clearing or replacing the record releases it.
            $endedState = if ($null -ne $newSession -and $newSession.id -ceq $oldSession.id) { $newSession.state } else { 'released' }
            $events.Add((New-FactoryEventRecord $ProjectId $task 'worker-session.ended' $actor $oldSession -Data @{ runtime = $oldSession.runtime; backgroundId = $oldSession.id; state = $endedState }))
        }
        if ($null -ne $newSession -and ($null -eq $oldSession -or $newSession.id -cne $oldSession.id)) {
            $events.Add((New-FactoryEventRecord $ProjectId $task 'worker-session.started' $actor $newSession -Data @{ runtime = $newSession.runtime; backgroundId = $newSession.id }))
            if (-not $newSession.open) {
                $events.Add((New-FactoryEventRecord $ProjectId $task 'worker-session.ended' $actor $newSession -Data @{ runtime = $newSession.runtime; backgroundId = $newSession.id; state = $newSession.state }))
            }
        }
        if ($null -ne $newSession -and $null -ne $oldSession -and $newSession.id -ceq $oldSession.id -and $newSession.open -and -not $oldSession.open) {
            # A closed session resumed under the same ID is a new start.
            $events.Add((New-FactoryEventRecord $ProjectId $task 'worker-session.started' $actor $newSession -Data @{ runtime = $newSession.runtime; backgroundId = $newSession.id; resumed = $true }))
        }
        $status = [string](Get-FactoryNestedValue -Target $task -Name 'status' -Default '')
        $oldStatus = if ($null -ne $old) { [string](Get-FactoryNestedValue -Target $old -Name 'status' -Default '') } else { $null }
        $oldQuestion = Get-FactoryEventOpenQuestion -Task $old
        $question = Get-FactoryEventOpenQuestion -Task $task
        # The record of a ROCK or Asana question may be cleared while its blocked result still waits.
        $continued = $null -ne $oldQuestion -and $null -ne $question -and $oldQuestion.kind -eq 'record' -and $question.kind -eq 'result' -and
            [string](Get-FactoryNestedValue $old 'resultRecordedAt' '') -ceq [string](Get-FactoryNestedValue $task 'resultRecordedAt' '')
        if ($null -ne $question -and -not $continued -and ($null -eq $oldQuestion -or $question.id -cne $oldQuestion.id)) {
            # The worker asks; the commit that records its question may be the factory's.
            $events.Add((New-FactoryEventRecord $ProjectId $task 'question.asked' 'worker' $newSession -Data @{
                channel = $question.channel; questionId = $question.id; requiresHuman = $question.requiresHuman
            }))
        }
        # An answer pairs with the question open before this commit; it is never synthesized.
        $answeredAt = [string](Get-FactoryNestedValue -Target $task -Name 'answeredAt' -Default '')
        $reply = Get-FactoryNestedValue -Target $task -Name 'inSessionReply'
        $replyId = [string](Get-FactoryNestedValue -Target $reply -Name 'messageId' -Default '')
        $answerActor = $null
        if ($answeredAt -and $answeredAt -cne [string](Get-FactoryNestedValue -Target $old -Name 'answeredAt' -Default '')) {
            $answerActor = $actor; $via = 'answer'
        } elseif ($replyId -and $replyId -cne [string](Get-FactoryNestedValue (Get-FactoryNestedValue $old 'inSessionReply') 'messageId' '')) {
            # The worker hook records an operator's in-session reply; the reconciler commits it.
            $answerActor = if ([string](Get-FactoryNestedValue $reply 'origin' '') -eq 'operator') { 'operator' } else { $actor }; $via = 'session'
        }
        if ($null -ne $answerActor -and $null -ne $oldQuestion) {
            $events.Add((New-FactoryEventRecord $ProjectId $task 'question.answered' $answerActor $newSession -Data @{
                questionId = $oldQuestion.id; via = $via; answerHash = $(if ($via -eq 'answer') { [string](Get-FactoryNestedValue $task 'answerHash' '') } else { '' })
            }))
        }
        $approval = Get-FactoryNestedValue -Target $task -Name 'approval'
        $approvedAt = [string](Get-FactoryNestedValue -Target $approval -Name 'approvedAt' -Default '')
        if ($approvedAt -and $approvedAt -cne [string](Get-FactoryNestedValue (Get-FactoryNestedValue $old 'approval') 'approvedAt' '')) {
            $automatic = [string](Get-FactoryNestedValue $approval 'source' '') -eq 'auto-go'
            $events.Add((New-FactoryEventRecord $ProjectId $task 'go' $(if ($automatic) { 'orchestrator' } else { $actor }) $newSession -Data @{
                mode = $(if ($automatic) { 'automatic' } else { 'manual' }); approvalMode = [string](Get-FactoryNestedValue $approval 'mode' '')
                commit = [string](Get-FactoryNestedValue $approval 'commit' '')
            }))
        }
        if ($status -and ($null -eq $old -or $status -cne $oldStatus)) {
            $events.Add((New-FactoryEventRecord $ProjectId $task "task.$status" $actor $newSession -Transition -FromStatus $oldStatus -ToStatus $status))
        }
    }
    foreach ($id in @($RemovedTaskIds | Select-Object -Unique)) {
        # A declared removal of a task still in the ledger removes nothing.
        $old = $before[[string]$id]
        if ($null -eq $old -or $currentPrints.ContainsKey([string]$id)) { continue }
        $oldSession = Get-FactoryEventSessionInfo -Task $old
        if ($null -ne $oldSession -and $oldSession.open) {
            $events.Add((New-FactoryEventRecord $ProjectId $old 'worker-session.ended' $actor $oldSession -Data @{ runtime = $oldSession.runtime; backgroundId = $oldSession.id; state = 'removed' }))
        }
        $events.Add((New-FactoryEventRecord $ProjectId $old 'task.removed' $actor $oldSession -Transition -FromStatus ([string](Get-FactoryNestedValue $old 'status' '')) -ToStatus $null))
    }
    if ($null -ne $Statistics) { $Statistics.diffedTasks = $diffed; $Statistics.tasks = $currentPrints.Count }
    return $events.ToArray()
}

function ConvertTo-FactoryEventSequence {
    <# A sequence number as [long], or $null when the value is missing or not a non-negative integer. Never throws. #>
    param($Value)

    if ($null -eq $Value -or $Value -is [bool] -or $Value -is [Collections.IDictionary] -or $Value -is [Management.Automation.PSCustomObject]) { return $null }
    if ($Value -is [Collections.IEnumerable] -and $Value -isnot [string]) { return $null }
    $text = if ($Value -is [IFormattable]) { $Value.ToString($null, [Globalization.CultureInfo]::InvariantCulture) } else { [string]$Value }
    $parsed = 0L
    if ([long]::TryParse($text, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) { return $parsed }
    return $null
}

function Get-FactoryEventLogTailSequence {
    <# The seq of the newest complete line in the last bytes of one log file, or $null. Never throws. #>
    param([Parameter(Mandatory = $true)][string]$Path, [int]$TailBytes = 65536)

    try {
        $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        try {
            $start = [Math]::Max(0L, $stream.Length - $TailBytes)
            [void]$stream.Seek($start, [IO.SeekOrigin]::Begin)
            $buffer = [IO.MemoryStream]::new()
            $stream.CopyTo($buffer)
        } finally { $stream.Dispose() }
        $lines = [Text.Encoding]::UTF8.GetString($buffer.ToArray()).Split("`n")
        # The last element is empty or partial; the first may begin mid-line.
        $first = if ($start -gt 0) { 1 } else { 0 }
        for ($index = $lines.Count - 2; $index -ge $first; $index--) {
            try { $event = $lines[$index].TrimEnd("`r") | ConvertFrom-Json -DateKind String } catch { continue }
            $seq = ConvertTo-FactoryEventSequence (Get-FactoryNestedValue $event 'seq')
            if ($null -ne $seq) { return $seq }
        }
    } catch {}
    return $null
}

function Get-FactoryEventLogLastSequence {
    <# The highest seq at the end of the log: the active file, else the newest segment; 0 for none. Never throws. #>
    param([Parameter(Mandatory = $true)][string]$ProjectData)

    try {
        $paths = Get-FactoryEventLogPaths -ProjectData $ProjectData
        if (-not [IO.Directory]::Exists([string]$paths.directory)) { return 0L }
        $files = @([string]$paths.active) + @(Get-FactoryEventLogSegments -Paths $paths | Select-Object -Last 1 | ForEach-Object { [string]$_.path })
        foreach ($file in $files) {
            if (-not [IO.File]::Exists($file)) { continue }
            $seq = Get-FactoryEventLogTailSequence -Path $file
            if ($null -ne $seq) { return $seq }
        }
    } catch {}
    return 0L
}

function Set-FactoryEventSequence {
    param($State, [long]$Sequence)
    if ($State -is [Collections.IDictionary]) { $State['eventSequence'] = $Sequence } else { Set-FactoryProperty -Target $State -Name 'eventSequence' -Value $Sequence }
}

function New-FactoryLedgerEventPlan {
    <#
    Called by Write-FactoryJsonAtomic before state.json is serialized, under the
    project mutex. Derives the events of this replacement, numbers them from the
    ledger's eventSequence and stores the new counter in Current, so the
    numbers commit with the change: a missing number in the log is a lost event.
    Numbering continues after the highest seq at the end of the log when that
    is ahead of the counter, as after restoring state.json.previous.bak, or
    when the counter is missing or malformed: no number is reused.
    The first commit of a ledger without a counter writes one task.baseline per
    existing task. Never throws: on failure the counter is carried unchanged.
    #>
    param([Parameter(Mandatory = $true)][string]$StatePath, $Previous, $Current, [string[]]$RemovedTaskIds = @())

    $projectData = Split-Path -Parent $StatePath
    $projectId = Split-Path -Leaf $projectData
    $stored = $null
    try {
        $counted = $null -ne $Previous -and $null -ne $Previous.PSObject.Properties['eventSequence']
        if ($counted) {
            $stored = ConvertTo-FactoryEventSequence $Previous.eventSequence
            if ($null -eq $stored) { Write-FactoryEventLogWarning -ProjectData $projectData -Message 'Factory event log counter eventSequence in state.json is malformed; numbering continues after the log.' }
        }
        $events = [Collections.Generic.List[object]]::new()
        if ($null -ne $Previous -and -not $counted) {
            $actor = Get-FactoryEventActor
            foreach ($task in @($Previous.tasks)) {
                if ($null -eq $task) { continue }
                $events.Add((New-FactoryEventRecord $projectId $task 'task.baseline' $actor (Get-FactoryEventSessionInfo -Task $task) -Transition -FromStatus $null -ToStatus ([string](Get-FactoryNestedValue $task 'status' ''))))
            }
        }
        foreach ($event in @(New-FactoryLedgerEvents -Previous $Previous -Current $Current -ProjectId $projectId -RemovedTaskIds $RemovedTaskIds -NormalizeCurrent)) { $events.Add($event) }
        $sequence = if ($null -ne $stored) { $stored } else { 0L }
        # Only a commit that numbers events, or repairs the counter, reads the log tail.
        if ($events.Count -gt 0 -or $null -eq $stored) {
            $sequence = [Math]::Max($sequence, (Get-FactoryEventLogLastSequence -ProjectData $projectData))
        }
        foreach ($event in $events) { $sequence++; $event.seq = $sequence }
        Set-FactoryEventSequence -State $Current -Sequence $sequence
        return [pscustomobject]@{ projectData = $projectData; events = $events.ToArray() }
    } catch {
        try { if ($null -ne $stored) { Set-FactoryEventSequence -State $Current -Sequence $stored } } catch {}
        Write-FactoryEventLogWarning -ProjectData $projectData -Message "Factory event log derivation skipped: $($_.Exception.Message)"
        return $null
    }
}

function Write-FactoryLedgerTransitionEvents {
    <# Called by Write-FactoryJsonAtomic after state.json is replaced, under the project mutex. Never throws. #>
    param($Plan)

    if ($null -eq $Plan -or @($Plan.events).Count -eq 0) { return }
    # The project mutex is held: wait only briefly for the log, then skip with a warning.
    $null = Write-FactoryEvents -ProjectData ([string]$Plan.projectData) -Events @($Plan.events) -LockTimeoutMilliseconds 200
}

function Get-FactoryReplayedTaskStatuses {
    <# Folds events into the last status per task: the ledger contract for replay. #>
    param([object[]]$Events = @())

    $statuses = [ordered]@{}
    foreach ($event in @($Events)) {
        $id = [string](Get-FactoryNestedValue -Target $event -Name 'taskId' -Default '')
        $type = [string](Get-FactoryNestedValue -Target $event -Name 'type' -Default '')
        if ($type -eq 'task.removed') { $statuses.Remove($id); continue }
        if ($type -like 'task.*' -and $null -ne $event.PSObject.Properties['toStatus']) {
            $statuses[$id] = [string]$event.toStatus
        }
    }
    return $statuses
}
