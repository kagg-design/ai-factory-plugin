#requires -Version 7.6
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot 'session-index.ps1')

# Read-only transcript parsers. A file is opened with shared read access so a
# running session can keep appending, and streamed line by line into the
# parsers, so a large transcript is never held in memory. Nothing is written,
# moved or copied.

function ConvertFrom-FactoryTranscriptTime {
    param([string]$Text)
    if (-not $Text) { return $null }
    $styles = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
    $value = [DateTime]::MinValue
    if ([DateTime]::TryParse($Text, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$value)) { return $value }
    return $null
}

function Get-FactoryTranscriptLineTime {
    param([string]$Line)
    # Codex rollout lines start with their timestamp. Other lines get a fast
    # parse that reads only the top-level timestamp.
    if ($Line.StartsWith('{"timestamp":"', [StringComparison]::Ordinal)) {
        $end = $Line.IndexOf('"', 14)
        if ($end -gt 14) { return ConvertFrom-FactoryTranscriptTime $Line.Substring(14, $end - 14) }
        return $null
    }
    try {
        $document = [Text.Json.JsonDocument]::Parse($Line)
        try {
            $root = $document.RootElement
            $property = [Text.Json.JsonElement]::new()
            if ($root.ValueKind -eq [Text.Json.JsonValueKind]::Object -and $root.TryGetProperty('timestamp', [ref]$property) -and
                $property.ValueKind -eq [Text.Json.JsonValueKind]::String) { return ConvertFrom-FactoryTranscriptTime $property.GetString() }
        } finally { $document.Dispose() }
    } catch { }
    return $null
}

function Read-FactoryTranscriptRecords {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$State,
        [object[]]$Windows = @(),
        [switch]$Text
    )
    # Writes { number; value } records to the pipeline. Windows (from/to) let a
    # shared orchestrator transcript skip other tasks' turns before parsing.
    # Each line is handled in this loop, without a call per line: an
    # orchestrator transcript can hold a hundred thousand lines outside the
    # task's windows. Their top-level timestamp is found as text when the key
    # occurs once in the line at the top level (the braces outside strings of
    # the shorter side say so); a lone nested one, as in a file-history-snapshot
    # line, leaves the line untimed, as the parser does. A line with more than
    # one is parsed to find it.
    if ($null -eq $Windows) { $Windows = @() }
    $windowed = -not $Text -and $Windows.Count -gt 0
    $key = '"timestamp":"'
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $styles = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
    $ordinal = [StringComparison]::Ordinal
    $strings = [regex]::new('"(?:[^"\\]|\\.)*"', [Text.RegularExpressions.RegexOptions]::Compiled)
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share, 65536)
    try {
        $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false), $true, 65536)
        $number = 0
        $line = $reader.ReadLine()
        while ($null -ne $line) {
            $next = $reader.ReadLine()
            $number++
            $current = $line
            $line = $next
            $last = $false
            if ($null -eq $next) {
                # Transcripts are append-only: the last byte read tells whether the
                # final line was finished, even if the writer has appended since.
                $stream.Position = $stream.Position - 1
                if ($stream.ReadByte() -ne 10) {
                    if ($Text) { $State.partialLastLine = $true; break }
                    $last = $true
                }
            }
            if ([string]::IsNullOrWhiteSpace($current)) { continue }
            if ($Text) { [pscustomobject]@{ number = $number; value = $current }; continue }
            if ($windowed) {
                $time = $null
                $at = $current.IndexOf($key, $ordinal)
                if ($at -ge 0 -and $current.LastIndexOf($key, $ordinal) -eq $at) {
                    $from = $at + $key.Length
                    $close = $current.IndexOf('"', $from)
                    $parsed = [DateTime]::MinValue
                    if ($close -gt $from) {
                        # Top level: one open brace before the key, or one more close after the value.
                        $side = if ($at -le $current.Length - $close) { $strings.Replace($current.Substring(0, $at), '') } else { $strings.Replace($current.Substring($close + 1), '') }
                        $opens = $side.Length - $side.Replace('{', '').Length
                        $closes = $side.Length - $side.Replace('}', '').Length
                        $top = if ($at -le $current.Length - $close) { $opens - $closes -eq 1 } else { $closes - $opens -eq 1 }
                        if ($top -and [DateTime]::TryParse($current.Substring($from, $close - $from), $culture, $styles, [ref]$parsed)) { $time = $parsed }
                    }
                } elseif ($current.Contains('"timestamp"')) {
                    $time = Get-FactoryTranscriptLineTime $current
                }
                if ($null -ne $time) {
                    $inside = $false
                    foreach ($window in $Windows) { if ($time -ge $window.from -and $time -le $window.to) { $inside = $true; break } }
                    if (-not $inside) { $State.outsideWindow++; continue }
                }
            }
            try { $value = ConvertFrom-Json -InputObject $current -DateKind String -NoEnumerate }
            catch {
                # A running writer can leave its last line unfinished.
                if ($last) { $State.partialLastLine = $true } else { $State.skippedLines++ }
                continue
            }
            [pscustomobject]@{ number = $number; value = $value }
        }
    } finally { $stream.Dispose() }
}

function Format-FactoryToolInput {
    param($Value, [int]$MaximumLength = 160)
    if ($Value -is [string] -and $Value.TrimStart().StartsWith('{')) {
        try { $Value = ConvertFrom-Json -InputObject $Value -DateKind String -NoEnumerate } catch { }
    }
    $text = if ($null -eq $Value) { '' } elseif ($Value -is [string]) { $Value } else {
        $primary = $null
        foreach ($name in @('command', 'cmd', 'file_path', 'path', 'pattern', 'url', 'query', 'description', 'prompt')) {
            $candidate = Get-FactoryNestedValue $Value $name
            if ($candidate -is [array]) { $candidate = $candidate -join ' ' }
            if ($candidate -is [string] -and $candidate) { $primary = $candidate; break }
        }
        if ($primary) { $primary } else { ConvertTo-Json -InputObject $Value -Compress -Depth 4 -WarningAction SilentlyContinue }
    }
    $text = ([string]$text -replace '\s+', ' ').Trim()
    if ($text.Length -gt $MaximumLength) { $text = $text.Substring(0, $MaximumLength - 3) + '...' }
    return $text
}

function Measure-FactoryToolOutput {
    param($Value)
    if ($null -eq $Value) { return 0 }
    if ($Value -is [string]) { return $Value.Length }
    if ($Value -is [array]) { return [int](@($Value | ForEach-Object { Measure-FactoryToolOutput $_ }) | Measure-Object -Sum).Sum }
    foreach ($name in @('text', 'content', 'output', 'aggregated_output')) {
        $inner = Get-FactoryNestedValue $Value $name
        if ($null -ne $inner) { return Measure-FactoryToolOutput $inner }
    }
    return (ConvertTo-Json -InputObject $Value -Compress -Depth 6 -WarningAction SilentlyContinue).Length
}

function New-FactoryToolStep {
    param([string]$Name, $InputValue)
    return [pscustomobject][ordered]@{ name = if ($Name) { $Name } else { 'tool' }; input = Format-FactoryToolInput $InputValue; outputLength = $null }
}

function New-FactoryTranscriptMessage {
    param([string]$Anchor, [string]$Role, [string]$Timestamp, [string]$Text, [object[]]$Tools = @())
    return [pscustomobject][ordered]@{
        anchor = $Anchor; role = $Role; timestamp = if ($Timestamp) { $Timestamp } else { $null }
        text = $Text; tools = @($Tools)
    }
}

function ConvertFrom-FactoryClaudeTranscript {
    param([Parameter(ValueFromPipeline = $true)]$Record, [string]$AnchorPrefix)
    begin { $messages = [Collections.Generic.List[object]]::new(); $steps = @{} }
    process {
        $value = $record.value
        $type = [string](Get-FactoryNestedValue $value 'type' '')
        if ($type -notin @('user', 'assistant') -or [bool](Get-FactoryNestedValue $value 'isMeta' $false)) { return }
        $message = Get-FactoryNestedValue $value 'message'
        $content = Get-FactoryNestedValue $message 'content'
        $texts = [Collections.Generic.List[string]]::new()
        $tools = [Collections.Generic.List[object]]::new()
        if ($content -is [string]) { $texts.Add($content) }
        foreach ($block in @(if ($content -isnot [string]) { $content })) {
            switch ([string](Get-FactoryNestedValue $block 'type' '')) {
                'text' { $texts.Add([string](Get-FactoryNestedValue $block 'text' '')) }
                'tool_use' {
                    $step = New-FactoryToolStep ([string](Get-FactoryNestedValue $block 'name' '')) (Get-FactoryNestedValue $block 'input')
                    $steps[[string](Get-FactoryNestedValue $block 'id' '')] = $step
                    $tools.Add($step)
                }
                'tool_result' {
                    $step = $steps[[string](Get-FactoryNestedValue $block 'tool_use_id' '')]
                    if ($null -ne $step) { $step.outputLength = Measure-FactoryToolOutput (Get-FactoryNestedValue $block 'content') }
                }
            }
        }
        # Thinking blocks and turns that only return tool results collapse
        # into the tool steps above instead of becoming separate messages.
        if ($texts.Count -eq 0 -and $tools.Count -eq 0) { return }
        $role = [string](Get-FactoryNestedValue $message 'role' $type)
        $messages.Add((New-FactoryTranscriptMessage "$AnchorPrefix$($record.number)" $role `
            ([string](Get-FactoryNestedValue $value 'timestamp' '')) ($texts -join "`n") $tools.ToArray()))
    }
    end { return $messages.ToArray() }
}

function ConvertFrom-FactoryCodexTranscript {
    param([Parameter(ValueFromPipeline = $true)]$Record, [string]$AnchorPrefix)
    # One parser for both formats: codex exec --json events and the native
    # rollout files (timestamp + payload) that also hold interactive turns.
    begin { $messages = [Collections.Generic.List[object]]::new(); $steps = @{} }
    process {
        $value = $record.value
        $type = [string](Get-FactoryNestedValue $value 'type' '')
        $anchor = "$AnchorPrefix$($record.number)"
        $timestamp = [string](Get-FactoryNestedValue $value 'timestamp' '')
        $payload = Get-FactoryNestedValue $value 'payload'
        if ($type -eq 'response_item' -and $null -ne $payload) {
            $kind = [string](Get-FactoryNestedValue $payload 'type' '')
            $callId = [string](Get-FactoryNestedValue $payload 'call_id' '')
            if ($kind -eq 'message') {
                $text = @(@(Get-FactoryNestedValue $payload 'content' @()) | ForEach-Object { [string](Get-FactoryNestedValue $_ 'text' '') } | Where-Object { $_ }) -join "`n"
                $role = [string](Get-FactoryNestedValue $payload 'role' 'assistant')
                if ($role -eq 'developer') { $role = 'system' }
                if ($text) { $messages.Add((New-FactoryTranscriptMessage $anchor $role $timestamp $text)) }
            } elseif ($kind -in @('function_call', 'custom_tool_call', 'local_shell_call')) {
                $arguments = Get-FactoryNestedValue $payload 'arguments' (Get-FactoryNestedValue $payload 'input' (Get-FactoryNestedValue $payload 'action'))
                $step = New-FactoryToolStep ([string](Get-FactoryNestedValue $payload 'name' 'shell')) $arguments
                if ($callId) { $steps[$callId] = $step }
                $messages.Add((New-FactoryTranscriptMessage $anchor 'assistant' $timestamp '' @($step)))
            } elseif ($kind -like '*_output' -and $callId -and $steps.ContainsKey($callId)) {
                $steps[$callId].outputLength = Measure-FactoryToolOutput (Get-FactoryNestedValue $payload 'output')
            }
            return
        }
        if ($type -in @('thread.started', 'turn.started')) { $steps = @{}; return }
        if ($type -in @('error', 'turn.failed')) {
            $detail = [string](Get-FactoryNestedValue $value 'message' (Get-FactoryNestedValue (Get-FactoryNestedValue $value 'error') 'message' 'Codex reported an error.'))
            $messages.Add((New-FactoryTranscriptMessage $anchor 'system' $timestamp $detail))
            return
        }
        if ($type -notin @('item.started', 'item.updated', 'item.completed')) { return }
        $item = Get-FactoryNestedValue $value 'item'
        $itemType = [string](Get-FactoryNestedValue $item 'type' '')
        $itemId = [string](Get-FactoryNestedValue $item 'id' '')
        if ($itemType -eq 'agent_message') {
            if ($type -eq 'item.completed') { $messages.Add((New-FactoryTranscriptMessage $anchor 'assistant' $timestamp ([string](Get-FactoryNestedValue $item 'text' '')))) }
            return
        }
        if ($itemType -in @('reasoning', 'todo_list', '')) { return }
        $step = if ($itemId) { $steps[$itemId] } else { $null }
        if ($null -eq $step) {
            $inputValue = Get-FactoryNestedValue $item 'command' (Get-FactoryNestedValue $item 'query' (Get-FactoryNestedValue $item 'arguments' (Get-FactoryNestedValue $item 'changes')))
            $name = [string](Get-FactoryNestedValue $item 'tool' $itemType)
            $step = New-FactoryToolStep $name $inputValue
            if ($itemId) { $steps[$itemId] = $step }
            $messages.Add((New-FactoryTranscriptMessage $anchor 'assistant' $timestamp '' @($step)))
        }
        if ($type -eq 'item.completed') {
            $step.outputLength = Measure-FactoryToolOutput (Get-FactoryNestedValue $item 'aggregated_output' (Get-FactoryNestedValue $item 'result' (Get-FactoryNestedValue $item 'message' '')))
        }
    }
    end { return $messages.ToArray() }
}

function ConvertFrom-FactoryGoogleWorkerLog {
    param([Parameter(ValueFromPipeline = $true)]$Record, [string]$AnchorPrefix)
    # The runner log is host output; the worker result itself is an event.
    begin { $messages = [Collections.Generic.List[object]]::new() }
    process { $messages.Add((New-FactoryTranscriptMessage "$AnchorPrefix$($Record.number)" 'system' '' ([string]$Record.value).Trim())) }
    end { return $messages.ToArray() }
}

function Find-FactoryClaudeTranscript {
    param([string]$SessionId, [string[]]$WorkingDirectories = @())
    if ($SessionId -cnotmatch '^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$') { return '' }
    $projects = Get-FactoryClaudeProjectsPath
    if (-not (Test-Path -LiteralPath $projects -PathType Container)) { return '' }
    # Claude names a project folder after its working directory.
    $folders = @($WorkingDirectories | Where-Object { $_ } | ForEach-Object { Join-Path $projects ($_ -replace '[^A-Za-z0-9]', '-') }) +
        @(Get-ChildItem -LiteralPath $projects -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    foreach ($folder in $folders) {
        $candidate = Join-Path $folder "$SessionId.jsonl"
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return ''
}

function Find-FactoryCodexRollout {
    param([string]$ThreadId)
    if ($ThreadId -cnotmatch '^[0-9a-fA-F][0-9a-fA-F-]{15,63}$') { return '' }
    $root = Get-FactoryCodexHomePath
    foreach ($name in @('sessions', 'archived_sessions')) {
        $directory = Join-Path $root $name
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
        $match = @(Get-ChildItem -LiteralPath $directory -Recurse -File -Filter "rollout-*$ThreadId.jsonl" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1)
        if ($match.Count) { return $match[0].FullName }
    }
    return ''
}

function Read-FactorySessionMessages {
    param([Parameter(Mandatory = $true)]$Entry, [Parameter(Mandatory = $true)][string]$Path, [string]$AnchorPrefix, [object[]]$Windows = @())
    # The transcript is read once, as a stream; only messages are kept.
    $result = [pscustomobject]@{ messages = @(); partialLastLine = $false; skippedLines = 0; outsideWindow = 0 }
    $result.messages = switch ([string]$Entry.engine) {
        'gemini' { Read-FactoryTranscriptRecords $Path $result -Text | ConvertFrom-FactoryGoogleWorkerLog -AnchorPrefix $AnchorPrefix }
        'codex' { Read-FactoryTranscriptRecords $Path $result $Windows | ConvertFrom-FactoryCodexTranscript -AnchorPrefix $AnchorPrefix }
        default { Read-FactoryTranscriptRecords $Path $result $Windows | ConvertFrom-FactoryClaudeTranscript -AnchorPrefix $AnchorPrefix }
    }
    $result.messages = @($result.messages)
    return $result
}

function Get-FactoryTaskConversation {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)][string]$TaskId,
        $Task = $null,
        [ValidateRange(0, [int]::MaxValue)][int]$Offset = 0,
        [ValidateRange(1, 5000)][int]$Limit = 500
    )
    $index = Read-FactorySessionIndex $Context $TaskId
    $segments = @{}
    $ordered = [Collections.Generic.List[object]]::new()
    $position = 0
    foreach ($entry in @($index.entries)) {
        $key = [string](Get-FactoryNestedValue $entry 'sessionId' '')
        if (-not $key) { $key = [string](Get-FactoryNestedValue $entry 'backgroundId' 'unknown') }
        $segment = [int]$segments[$key]
        $segments[$key] = $segment + 1
        $start = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $entry 'startedAt')
        $end = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $entry 'endedAt')
        $ordered.Add([pscustomobject]@{
            entry = $entry; key = $key; segment = $segment; position = $position++
            start = if ($start.success) { $start.value } else { [DateTime]::MinValue }
            end = if ($end.success) { $end.value } else { [DateTime]::MaxValue }
            record = $null; kept = $null; clock = $null
        })
    }
    $workTrees = @([string](Get-FactoryNestedValue $Task 'worktree' ''), [string]$Context.repositoryRoot)
    $rollouts = @{}
    $files = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    $sessions = [Collections.Generic.List[object]]::new()
    $streams = [Collections.Generic.List[object]]::new()
    $missing = [Collections.Generic.List[object]]::new()
    $unscoped = [Collections.Generic.List[object]]::new()
    $sorted = @($ordered | Sort-Object { [int]$_.entry.attempt }, start, { [string]$_.entry.role -ne 'orchestrator' }, position)
    foreach ($item in $sorted) {
        $entry = $item.entry
        $engine = [string]$entry.engine
        $sessionId = [string](Get-FactoryNestedValue $entry 'sessionId' '')
        $recorded = [string](Get-FactoryNestedValue $entry 'transcriptPath' '')
        $path = $recorded
        $prefix = "$($item.key):$($item.segment):"
        if ($engine -eq 'codex' -and $sessionId) {
            # The native rollout holds every turn, including interactive ones.
            if (-not $rollouts.ContainsKey($sessionId)) { $rollouts[$sessionId] = Find-FactoryCodexRollout $sessionId }
            if ($rollouts[$sessionId]) { $path = $rollouts[$sessionId]; $prefix = "$($item.key):rollout:" }
        } elseif (-not $path -and $engine -eq 'claude') {
            $path = Find-FactoryClaudeTranscript $sessionId $workTrees
        }
        $attempt = [int](Get-FactoryNestedValue $entry 'attempt' 0)
        $session = [ordered]@{
            role = [string]$entry.role; engine = $engine; attempt = if ($attempt -gt 0) { $attempt } else { $null }; sessionId = $sessionId
            backgroundId = Get-FactoryNestedValue $entry 'backgroundId'; transcriptPath = if ($path) { $path } else { $null }
            recordedTranscriptPath = if ($recorded) { $recorded } else { $null }
            startedAt = Get-FactoryNestedValue $entry 'startedAt'; endedAt = Get-FactoryNestedValue $entry 'endedAt'
            source = Get-FactoryNestedValue $entry 'source'; status = 'ok'; messageCount = 0
            partialLastLine = $false; skippedLines = 0; outsideWindow = 0; untimed = 0; error = $null
        }
        $record = [pscustomobject]$session
        $item.record = $record
        $sessions.Add($record)
        $orchestrator = $session.role -eq 'orchestrator'
        $file = if ($path -and $files.ContainsKey($path)) { $files[$path] } else { $null }
        if (-not $orchestrator -and $null -ne $file -and $file.worker) { $record.status = 'superseded'; continue }
        $problem = if (-not $path) { 'No transcript path is recorded or discoverable.' }
            elseif (-not (Test-FactoryTranscriptPathAllowed $Context $path)) { 'Transcript path is outside the Factory sessions, Claude projects and CODEX_HOME folders.' }
            elseif (-not (Test-Path -LiteralPath $path -PathType Leaf)) { 'Transcript file is missing.' }
            else { '' }
        if ($problem) {
            $record.status = if ($problem -like '*outside*') { 'rejected' } else { 'missing' }
            $record.error = $problem
            $missing.Add([pscustomobject]@{ sessionId = $sessionId; role = $session.role; attempt = $session.attempt; transcriptPath = $session.transcriptPath; reason = $problem })
            continue
        }
        if ($engine -eq 'gemini' -and $orchestrator) {
            # Google orchestrator turns carry no time, so no attempt owns them.
            $record.status = 'unscoped'
            $record.error = 'Google orchestrator turns have no timestamps and cannot be limited to this attempt.'
            $unscoped.Add([pscustomobject]@{ sessionId = $sessionId; role = $session.role; attempt = $session.attempt; transcriptPath = $path; reason = $record.error })
            continue
        }
        # Each transcript is read once, however many attempts share it.
        if ($null -eq $file) {
            $file = [pscustomobject]@{ path = $path; engine = $engine; prefix = $prefix; position = $item.position; worker = $false; items = [Collections.Generic.List[object]]::new() }
            $files[$path] = $file
        } elseif ($item.position -lt $file.position) { $file.prefix = $prefix; $file.position = $item.position }
        if (-not $orchestrator) { $file.worker = $true }
        $item.kept = [Collections.Generic.List[object]]::new()
        $item.clock = $item.start
        $file.items.Add($item)
    }
    foreach ($file in $files.Values) {
        # An orchestrator serves many tasks: each attempt keeps only its own
        # window, and a turn belongs to the first attempt whose window holds it.
        $windows = @(if (-not $file.worker) { $file.items | ForEach-Object { [pscustomobject]@{ from = $_.start; to = $_.end } } })
        try { $read = Read-FactorySessionMessages ([pscustomobject]@{ engine = $file.engine }) $file.path $file.prefix $windows }
        catch {
            $reason = ($_.Exception.Message -replace '[\r\n]+', ' ')
            foreach ($item in $file.items) {
                $item.record.status = 'unreadable'
                $item.record.error = $reason
                $missing.Add([pscustomobject]@{ sessionId = $item.record.sessionId; role = $item.record.role; attempt = $item.record.attempt; transcriptPath = $file.path; reason = $reason })
            }
            continue
        }
        $outside = [int]$read.outsideWindow
        $untimed = 0
        $fileClock = $null
        foreach ($message in @($read.messages)) {
            $stamp = ConvertFrom-FactoryTranscriptTime $message.timestamp
            if ($null -ne $stamp) { $fileClock = $stamp }
            $owner = $null
            foreach ($candidate in $file.items) {
                if ($candidate.record.role -ne 'orchestrator') { $owner = $candidate; break }
                if ($null -ne $fileClock -and $fileClock -ge $candidate.start -and $fileClock -le $candidate.end) { $owner = $candidate; break }
            }
            if ($null -eq $owner) { if ($null -eq $fileClock) { $untimed++ } else { $outside++ }; continue }
            if ($null -ne $stamp) { $owner.clock = $stamp }
            $owner.kept.Add([pscustomobject]@{ at = $owner.clock; message = [pscustomobject][ordered]@{
                anchor = $message.anchor; sessionRole = $owner.record.role; engine = $file.engine; attempt = $owner.record.attempt
                sessionId = $owner.record.sessionId; role = $message.role; timestamp = $message.timestamp; text = $message.text; tools = @($message.tools)
            } })
        }
        foreach ($item in $file.items) {
            $item.record.messageCount = $item.kept.Count
            $item.record.partialLastLine = [bool]$read.partialLastLine
            $item.record.skippedLines = [int]$read.skippedLines
            if ($item.record.role -eq 'orchestrator') { $item.record.outsideWindow = $outside; $item.record.untimed = $untimed }
            if ($item.kept.Count) { $streams.Add([pscustomobject]@{ items = $item.kept; next = 0 }) }
        }
    }
    # Merge sessions by time while keeping each transcript in its own order.
    $messages = [Collections.Generic.List[object]]::new()
    while ($true) {
        $best = $null
        foreach ($stream in $streams) {
            if ($stream.next -ge $stream.items.Count) { continue }
            if ($null -eq $best -or $stream.items[$stream.next].at -lt $best.items[$best.next].at) { $best = $stream }
        }
        if ($null -eq $best) { break }
        $messages.Add($best.items[$best.next].message)
        $best.next++
    }
    # The output is bounded: one page of the merged conversation.
    $page = @(if ($Offset -lt $messages.Count) { $messages.GetRange($Offset, [Math]::Min($Limit, $messages.Count - $Offset)) })
    $next = $Offset + $page.Count
    return [pscustomobject][ordered]@{
        taskId = $TaskId; generatedAt = Get-FactoryUtcTimestamp; indexed = @($index.entries).Count -gt 0
        sessions = $sessions.ToArray(); missing = $missing.ToArray(); unscoped = $unscoped.ToArray()
        paging = [pscustomobject][ordered]@{
            offset = $Offset; limit = $Limit; returned = $page.Count; total = $messages.Count
            nextOffset = if ($next -lt $messages.Count) { $next } else { $null }
        }
        messages = $page
    }
}
