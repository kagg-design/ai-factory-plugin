#requires -Version 7.6
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot 'session-index.ps1')

# Backfill of tasks that ran before the session index existed, in bounded
# chunks. It reads only Factory's own records: worker event history, Google
# worker requests, the current task session and orchestrator rotation records.

function Get-FactoryOrchestratorTimeline {
    param([Parameter(Mandatory = $true)]$Context, $Config)
    $points = [Collections.Generic.List[object]]::new()
    $directory = Join-Path ([string]$Context.projectData) 'orchestrator-rotations'
    if (Test-Path -LiteralPath $directory -PathType Container) {
        foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter '*.json' -File)) {
            try { $record = Read-FactoryJson -Path $file.FullName } catch { continue }
            $activated = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $record 'activatedAt')
            $runtime = [string](Get-FactoryNestedValue $record 'runtime' '')
            if ([string](Get-FactoryNestedValue $record 'status' '') -ne 'activated' -or -not $activated.success -or -not $runtime) { continue }
            $points.Add([pscustomobject]@{
                runtime = $runtime; at = $activated.value
                previous = [string](Get-FactoryNestedValue $record 'previousSessionId' '')
                next = [string](Get-FactoryNestedValue $record 'newSessionId' '')
            })
        }
    }
    $current = $null
    if ($null -ne $Config) { try { $current = Get-FactoryCurrentOrchestratorSession $Context $Config } catch { $current = $null } }
    # Only proven intervals: a session runs from its activation to the next
    # one. The session before the first record has no known start, and the
    # last activated one ends only if it is still the current session.
    $intervals = [Collections.Generic.List[object]]::new()
    $runtimes = @($points | ForEach-Object { $_.runtime }) + @(if ($current) { $current.runtime }) | Select-Object -Unique
    foreach ($runtime in $runtimes) {
        $ordered = @($points | Where-Object { $_.runtime -ceq $runtime } | Sort-Object at)
        for ($number = 0; $number -lt $ordered.Count; $number++) {
            $point = $ordered[$number]
            $to = if ($number + 1 -lt $ordered.Count) { $ordered[$number + 1].at }
                elseif ($current -and $current.runtime -ceq $runtime -and $current.sessionId -ceq $point.next) { [DateTime]::MaxValue }
                else { $null }
            if ($point.next -and $null -ne $to) { $intervals.Add([pscustomobject]@{ runtime = $runtime; sessionId = $point.next; from = $point.at; to = $to }) }
        }
        # A current session that no rotation opened is proven from its identity record.
        $written = ConvertFrom-FactoryRoundtripTimestamp $(if ($current) { $current.updatedAt })
        if ($current -and $current.runtime -ceq $runtime -and $written.success -and
            -not @($ordered | Where-Object { $_.next -ceq $current.sessionId }).Count) {
            $intervals.Add([pscustomobject]@{ runtime = $runtime; sessionId = $current.sessionId; from = $written.value; to = [DateTime]::MaxValue })
        }
    }
    return $intervals.ToArray()
}

function Get-FactoryTaskSessionHistory {
    param([Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)]$Task)
    $safe = ConvertTo-FactoryTaskArtifactName -TaskId ([string]$Task.id)
    $sessions = [ordered]@{}
    $history = Join-Path (Join-Path ([string]$Context.eventsPath) $safe) 'history'
    $events = if (Test-Path -LiteralPath $history -PathType Container) { @(Get-ChildItem -LiteralPath $history -Filter '*.json' -File | Sort-Object Name) } else { @() }
    foreach ($file in $events) {
        try { $event = Read-FactoryJson -Path $file.FullName } catch { continue }
        $sessionId = [string](Get-FactoryNestedValue $event 'sessionId' '')
        $captured = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $event 'capturedAt')
        if (-not $sessionId -or -not $captured.success) { continue }
        $hook = [string](Get-FactoryNestedValue $event 'hookEventName' '')
        if (-not $sessions.Contains($sessionId)) {
            $engine = if ($hook -like 'Codex*') { 'codex' } elseif ($hook -like 'Google*') { 'gemini' } else { 'claude' }
            $sessions[$sessionId] = [pscustomobject]@{ sessionId = $sessionId; engine = $engine; first = $captured.value; last = $captured.value; transcriptPath = ''; attempt = 0 }
        }
        $entry = $sessions[$sessionId]
        if ($captured.value -lt $entry.first) { $entry.first = $captured.value }
        if ($captured.value -gt $entry.last) { $entry.last = $captured.value }
        $path = [string](Get-FactoryNestedValue $event 'transcriptPath' '')
        if ($path) { $entry.transcriptPath = $path }
    }
    # Google requests carry the attempt and name the runner log beside them.
    $requests = @(Get-ChildItem -LiteralPath ([string]$Context.sessionsPath) -Filter "$safe-a*-google.json" -File -ErrorAction SilentlyContinue)
    foreach ($file in $requests) {
        try { $request = Read-FactoryJson -Path $file.FullName } catch { continue }
        $sessionId = [string](Get-FactoryNestedValue $request 'sessionId' '')
        if (-not $sessionId -or [string](Get-FactoryNestedValue $request 'taskId' '') -cne [string]$Task.id) { continue }
        if (-not $sessions.Contains($sessionId)) {
            $sessions[$sessionId] = [pscustomobject]@{ sessionId = $sessionId; engine = 'gemini'; first = $file.LastWriteTimeUtc; last = $file.LastWriteTimeUtc; transcriptPath = ''; attempt = 0 }
        }
        $sessions[$sessionId].attempt = [int](Get-FactoryNestedValue $request 'attempt' 0)
        $sessions[$sessionId].transcriptPath = $file.FullName -replace '\.json$', '.log'
    }
    $pattern = '(?i)' + [regex]::Escape($safe) + '-a(\d+)-codex\.jsonl$'
    foreach ($entry in $sessions.Values) {
        $match = [regex]::Match([string]$entry.transcriptPath, $pattern)
        if ($match.Success) { $entry.attempt = [int]$match.Groups[1].Value }
    }
    # Claude transcripts name no attempt. Only proven ones are assigned: the
    # recorded session, a session first seen after the current launch, the
    # only attempt, or the first attempt when the current one is the second.
    # Others keep attempt 0 (unknown) and get no orchestrator link.
    $current = [int](Get-FactoryNestedValue $Task 'attempts' 0)
    $currentSession = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'backgroundSession') 'sessionId' '')
    $launched = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $Task 'launchStartedAt')
    foreach ($entry in @($sessions.Values | Where-Object { -not $_.attempt })) {
        if ($current -lt 1) { break }
        if ($entry.sessionId -ceq $currentSession -or $current -eq 1 -or ($launched.success -and $entry.first -ge $launched.value)) { $entry.attempt = $current }
        elseif ($current -eq 2 -and $launched.success -and $entry.last -lt $launched.value) { $entry.attempt = 1 }
    }
    return @($sessions.Values)
}

function Add-FactoryTaskSessionBackfill {
    param([Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)]$Task, [object[]]$Orchestrators = @())
    $taskId = [string]$Task.id
    $added = 0
    $windows = @{}
    $closedTask = [string]$Task.status -in $script:FactorySessionIndexClosedTasks
    $currentSession = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'backgroundSession') 'sessionId' '')
    foreach ($session in @(Get-FactoryTaskSessionHistory $Context $Task)) {
        # The current session's end comes from its recorded state below.
        $ended = if ($session.sessionId -cne $currentSession) { ConvertTo-FactoryRoundtripTimestamp $session.last } else { '' }
        if (Set-FactorySessionIndexEntry -Context $Context -TaskId $taskId -Attempt $session.attempt -Role worker -Engine $session.engine `
                -SessionId $session.sessionId -TranscriptPath $session.transcriptPath -StartedAt (ConvertTo-FactoryRoundtripTimestamp $session.first) `
                -EndedAt $ended -Source 'backfill') { $added++ }
        if ($session.attempt -lt 1) { continue }
        $window = $windows[$session.attempt]
        if ($null -eq $window) { $windows[$session.attempt] = [pscustomobject]@{ from = $session.first; to = $session.last } }
        else { $window.from = [DateTime]::new([Math]::Min($window.from.Ticks, $session.first.Ticks), 'Utc'); $window.to = [DateTime]::new([Math]::Max($window.to.Ticks, $session.last.Ticks), 'Utc') }
    }
    if (Register-FactoryWorkerSessionIndex $Context $Task 'backfill') { $added++ }
    $attempt = [int](Get-FactoryNestedValue $Task 'attempts' 0)
    $launched = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $Task 'launchStartedAt')
    $finished = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $Task 'updatedAt')
    if ($attempt -gt 0 -and $launched.success) {
        $end = if ($closedTask -and $finished.success) { $finished.value } else { [DateTime]::UtcNow }
        $windows[$attempt] = [pscustomobject]@{ from = $launched.value; to = $end }
    }
    foreach ($number in @($windows.Keys)) {
        $window = $windows[$number]
        $past = $closedTask -or $number -lt $attempt
        foreach ($interval in @($Orchestrators | Where-Object { $_.from -le $window.to -and $_.to -ge $window.from })) {
            $start = if ($interval.from -gt $window.from) { $interval.from } else { $window.from }
            $end = if ($interval.to -lt $window.to) { $interval.to } else { $window.to }
            if (Set-FactorySessionIndexEntry -Context $Context -TaskId $taskId -Attempt $number -Role orchestrator `
                    -Engine (ConvertTo-FactorySessionEngine $interval.runtime) -SessionId $interval.sessionId `
                    -TranscriptPath (Get-FactoryOrchestratorTranscriptHint $Context $interval.runtime $interval.sessionId) `
                    -StartedAt (ConvertTo-FactoryRoundtripTimestamp $start) `
                    -EndedAt $(if ($past) { ConvertTo-FactoryRoundtripTimestamp $end } else { '' }) -Source 'backfill') { $added++ }
        }
    }
    if ($closedTask -and $finished.success) {
        $null = Close-FactorySessionIndexEntries $Context $taskId -EndedAt (ConvertTo-FactoryRoundtripTimestamp $finished.value)
    }
    return $added
}

function Invoke-FactorySessionIndexBackfill {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)]$State,
        $Config,
        [ValidateRange(1, 10000)][int]$MaximumTasks = 25,
        [ValidateRange(1, 600000)][int]$BudgetMilliseconds = 2000,
        [switch]$Force
    )
    # Bounded and resumable: each call backfills a chunk of tasks in task ID
    # order and persists a cursor after every task. An interrupted chunk
    # resumes after the last finished task; the index writes are idempotent.
    $marker = Join-Path (Join-Path ([string]$Context.projectData) 'session-index') 'backfill.json'
    $progress = $null
    if (Test-Path -LiteralPath $marker -PathType Leaf) { try { $progress = Read-FactoryJson -Path $marker } catch { $progress = $null } }
    if (-not $Force -and $null -ne $progress -and [string](Get-FactoryNestedValue $progress 'completedAt' '')) { return $null }
    if ($Force -or $null -eq $progress) {
        $progress = [pscustomobject][ordered]@{ version = 2; startedAt = Get-FactoryUtcTimestamp; cursor = ''; tasks = 0; entries = 0; warnings = @(); completedAt = $null }
    }
    $cursor = [string](Get-FactoryNestedValue $progress 'cursor' '')
    $byId = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($task in @($State.tasks)) { $byId[[string]$task.id] = $task }
    $ids = [string[]]@($byId.Keys | Where-Object { [string]::CompareOrdinal($_, $cursor) -gt 0 })
    [Array]::Sort($ids, [StringComparer]::Ordinal)
    $orchestrators = if ($ids.Count) { @(Get-FactoryOrchestratorTimeline $Context $Config) } else { @() }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $done = 0
    foreach ($id in $ids) {
        if ($done -ge $MaximumTasks -or ($done -gt 0 -and $watch.ElapsedMilliseconds -ge $BudgetMilliseconds)) { return [pscustomobject]$progress }
        try { $progress.entries = [int]$progress.entries + (Add-FactoryTaskSessionBackfill $Context $byId[$id] $orchestrators) }
        catch { $progress.warnings = @(@($progress.warnings) + "Session backfill skipped task '$id': $($_.Exception.Message)" | Select-Object -Last 50) }
        $progress.cursor = $id
        $progress.tasks = [int]$progress.tasks + 1
        $done++
        Write-FactoryJsonAtomic -Path $marker -Value $progress
    }
    Set-FactoryProperty $progress 'completedAt' (Get-FactoryUtcTimestamp)
    Write-FactoryJsonAtomic -Path $marker -Value $progress
    return [pscustomobject]$progress
}
