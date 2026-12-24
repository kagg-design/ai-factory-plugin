#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

# Storage contract of the NDJSON event log: concurrent appends, size rotation,
# lock-free readers, partial lines and non-fatal write failures.
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')

function Assert-EventLog {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "EVENT LOG: $Message" }
}

function New-EventLogFixtureEvent {
    param([string]$Writer, [int]$Sequence, [string]$Padding = '')
    return [pscustomobject]@{ schemaVersion = 1; eventId = [Guid]::NewGuid().ToString(); taskId = $Writer; type = 'test'; data = @{ seq = $Sequence; padding = $Padding } }
}

function Get-EventLogRawLines {
    param([string]$ProjectData)
    $paths = Get-FactoryEventLogPaths -ProjectData $ProjectData
    $files = @(Get-FactoryEventLogSegments -Paths $paths | ForEach-Object { [string]$_.path }) + @([string]$paths.active)
    return @($files | Where-Object { [IO.File]::Exists($_) } | ForEach-Object { [IO.File]::ReadAllLines($_) })
}

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-event-log-' + [Guid]::NewGuid().ToString('N'))
$jobs = @()
try {
    # Concurrent writers in separate processes, with rotation active throughout.
    $concurrent = Join-Path $fixtureRoot 'concurrent'
    New-Item -ItemType Directory -Path $concurrent -Force | Out-Null
    $writers = 4; $perWriter = 60
    $jobs = @(1..$writers | ForEach-Object {
        Start-Job -ArgumentList $PluginRoot, $concurrent, "writer-$_", $perWriter -ScriptBlock {
            param($Root, $ProjectData, $Writer, $Count)
            $ErrorActionPreference = 'Stop'
            . (Join-Path $Root 'scripts\factory-common.ps1')
            for ($i = 1; $i -le $Count; $i++) {
                $event = [pscustomobject]@{ schemaVersion = 1; eventId = [Guid]::NewGuid().ToString(); taskId = $Writer; type = 'test'; data = @{ seq = $i; padding = ('x' * 64) } }
                if (-not (Write-FactoryEvents -ProjectData $ProjectData -Events @($event) -MaxBytes 4096 -LockTimeoutMilliseconds 30000)) { throw "Write $i failed." }
            }
        }
    })
    $null = Wait-Job -Job $jobs -Timeout 180
    foreach ($job in $jobs) {
        Assert-EventLog ($job.State -eq 'Completed') "Concurrent writer $($job.Id) ended as $($job.State): $(Receive-Job $job 2>&1)"
        Receive-Job $job | Out-Null
    }
    $raw = @(Get-EventLogRawLines -ProjectData $concurrent)
    foreach ($line in $raw) {
        $parsed = $null
        try { $parsed = $line | ConvertFrom-Json -DateKind String } catch {}
        Assert-EventLog ($null -ne $parsed -and $parsed.eventId) "Interleaved or invalid NDJSON line: $line"
    }
    $events = @(Read-FactoryEvents -ProjectData $concurrent)
    Assert-EventLog ($raw.Count -eq $writers * $perWriter -and $events.Count -eq $writers * $perWriter) "Expected $($writers * $perWriter) events; raw $($raw.Count), read $($events.Count)."
    Assert-EventLog (@($events.eventId | Sort-Object -Unique).Count -eq $events.Count) 'Duplicate event IDs were read.'
    foreach ($writer in 1..$writers) {
        $sequence = @($events | Where-Object taskId -eq "writer-$writer" | ForEach-Object { [int]$_.data.seq })
        Assert-EventLog (($sequence -join ',') -eq ((1..$perWriter) -join ',')) "writer-$writer events were lost or reordered: $($sequence -join ',')"
    }
    $segments = @(Get-FactoryEventLogSegments -Paths (Get-FactoryEventLogPaths -ProjectData $concurrent))
    Assert-EventLog ($segments.Count -ge 2) 'Concurrent writes did not rotate the log.'
    $filtered = @(Read-FactoryEvents -ProjectData $concurrent -TaskId 'writer-2')
    Assert-EventLog ($filtered.Count -eq $perWriter -and @($filtered | Where-Object taskId -ne 'writer-2').Count -eq 0) 'Task filter returned foreign events.'

    # Readers racing writers and rotations always see a consistent prefix:
    # every writer's events read so far are 1..n with no hole.
    $racing = Join-Path $fixtureRoot 'racing'
    New-Item -ItemType Directory -Path $racing -Force | Out-Null
    $done = Join-Path $fixtureRoot 'race-done'
    $rounds = 10
    $raceSetup = {
        function Wait-RaceMarker([string]$Path) {
            $watch = [Diagnostics.Stopwatch]::StartNew()
            while (-not [IO.File]::Exists($Path)) {
                if ($watch.Elapsed.TotalSeconds -ge 60) { throw "Timed out waiting for $Path." }
                Start-Sleep -Milliseconds 10
            }
        }
    }
    $readers = @(1..3 | ForEach-Object {
        Start-Job -InitializationScript $raceSetup -ArgumentList $PluginRoot, $racing, "race-$_", $rounds, $done -ScriptBlock {
            param($Root, $ProjectData, $Writer, $Rounds, $Done)
            $ErrorActionPreference = 'Stop'
            . (Join-Path $Root 'scripts\factory-common.ps1')
            # Pause once per read after the real segment listing, before opening
            # the active file. Let the paired writer rotate, then scan normally.
            $listSegments = ${function:Get-FactoryEventLogSegments}
            $started = [Collections.Generic.HashSet[int]]::new()
            function Get-FactoryEventLogSegments {
                param($Paths)
                $segments = @(& $listSegments -Paths $Paths)
                if ($reads -lt $Rounds -and $started.Add($reads)) {
                    $gate = Join-Path $ProjectData "$Writer-$reads"
                    [IO.File]::WriteAllText("$gate.ready", '')
                    Wait-RaceMarker "$gate.written"
                }
                return $segments
            }
            $reads = 0; $racingReads = 0; $incomplete = 0; $violations = @()
            while ($reads -lt 80 -or -not [IO.File]::Exists($Done)) {
                $read = Read-FactoryEvents -ProjectData $ProjectData -Detailed
                $reads++
                if ($read.passes -gt 1) { $racingReads++ }
                elseif ($reads -le $Rounds) { $violations += "$Writer read $reads missed its rotation." }
                if (-not $read.complete) { $incomplete++ }
                foreach ($group in @($read.events | Group-Object taskId)) {
                    $sequence = @($group.Group | ForEach-Object { [int]$_.data.seq })
                    if (($sequence -join ',') -ne ((1..$sequence.Count) -join ',')) { $violations += "$($group.Name): $($sequence -join ',')" }
                }
            }
            [pscustomobject]@{ reads = $reads; racingReads = $racingReads; incomplete = $incomplete; violations = $violations }
        }
    })
    $jobs += $readers
    $raceWriters = @(1..3 | ForEach-Object {
        Start-Job -InitializationScript $raceSetup -ArgumentList $PluginRoot, $racing, "race-$_", $rounds -ScriptBlock {
            param($Root, $ProjectData, $Writer, $Rounds)
            $ErrorActionPreference = 'Stop'
            . (Join-Path $Root 'scripts\factory-common.ps1')
            $i = 0
            for ($round = 0; $round -lt $Rounds; $round++) {
                $gate = Join-Path $ProjectData "$Writer-$round"
                Wait-RaceMarker "$gate.ready"
                # Fifteen events exceed 3000 bytes even from an empty log.
                for ($n = 0; $n -lt 15; $n++) {
                    $i++
                    $event = [pscustomobject]@{ schemaVersion = 1; eventId = [Guid]::NewGuid().ToString(); taskId = $Writer; type = 'test'; data = @{ seq = $i; padding = ('r' * 120) } }
                    if (-not (Write-FactoryEvents -ProjectData $ProjectData -Events @($event) -MaxBytes 3000 -LockTimeoutMilliseconds 30000)) { throw "Write $i failed." }
                }
                [IO.File]::WriteAllText("$gate.written", '')
            }
        }
    })
    $jobs += $raceWriters
    $null = Wait-Job -Job $raceWriters -Timeout 180
    foreach ($job in $raceWriters) { Assert-EventLog ($job.State -eq 'Completed') "Racing writer ended as $($job.State): $(Receive-Job $job 2>&1)" }
    [IO.File]::WriteAllText($done, 'done')
    $null = Wait-Job -Job $readers -Timeout 180
    $summaries = @($readers | ForEach-Object { $output = @(Receive-Job $_ 2>&1); Assert-EventLog ($_.State -eq 'Completed') "Racing reader ended as $($_.State): $output"; $output | Where-Object { $null -ne $_.PSObject.Properties['reads'] } })
    $violations = @($summaries | ForEach-Object { $_.violations })
    Assert-EventLog ($violations.Count -eq 0) "A read during rotation returned an inconsistent snapshot: $($violations | Select-Object -First 3)"
    $racingReads = 0; $totalReads = 0; $incompleteReads = 0; foreach ($summary in $summaries) { $racingReads += [int]$summary.racingReads; $totalReads += [int]$summary.reads; $incompleteReads += [int]$summary.incomplete }
    Assert-EventLog ($racingReads -ge 30 -and @(Get-FactoryEventLogSegments -Paths (Get-FactoryEventLogPaths -ProjectData $racing)).Count -ge 10) "The race did not overlap reads with rotations ($racingReads racing reads)."
    Assert-EventLog (@(Read-FactoryEvents -ProjectData $racing).Count -eq 450) 'A final read after racing writers lost events.'
    $raceSummary = "$totalReads reads from $($summaries.Count) readers, $racingReads during rotation, $incompleteReads marked incomplete"

    # Rotation keeps segment numbering, size bound and order.
    $rotation = Join-Path $fixtureRoot 'rotation'
    New-Item -ItemType Directory -Path $rotation -Force | Out-Null
    foreach ($i in 1..30) { Assert-EventLog (Write-FactoryEvents -ProjectData $rotation -Events @(New-EventLogFixtureEvent 'rotation' $i ('y' * 40)) -MaxBytes 600) "Rotation write $i failed." }
    $paths = Get-FactoryEventLogPaths -ProjectData $rotation
    $segments = @(Get-FactoryEventLogSegments -Paths $paths)
    Assert-EventLog ($segments.Count -ge 3) "Expected several rotated segments; found $($segments.Count)."
    Assert-EventLog ((@($segments.number) -join ',') -eq ((1..$segments.Count) -join ',')) 'Segments are not numbered consecutively.'
    foreach ($segment in $segments) { Assert-EventLog ((Get-Item -LiteralPath $segment.path).Length -le 600) "Segment $($segment.path) exceeds the size limit." }
    $order = @(Read-FactoryEvents -ProjectData $rotation | ForEach-Object { [int]$_.data.seq })
    Assert-EventLog (($order -join ',') -eq ((1..30) -join ',')) "Rotation changed event order: $($order -join ',')"
    $read = Read-FactoryEvents -ProjectData $rotation -Detailed
    Assert-EventLog ($read.complete -and $read.passes -eq 1 -and $read.events.Count -eq 30) 'A quiet log was not read completely in one pass.'
    $gapCopy = Join-Path $fixtureRoot 'gap'
    Copy-Item -LiteralPath $rotation -Destination $gapCopy -Recurse
    Remove-Item -LiteralPath (Get-FactoryEventLogSegments -Paths (Get-FactoryEventLogPaths -ProjectData $gapCopy))[1].path
    $gap = Read-FactoryEvents -ProjectData $gapCopy -Detailed
    Assert-EventLog (-not $gap.complete -and $gap.events.Count -lt 30) 'A missing middle segment was not reported as incomplete.'
    $headCopy = Join-Path $fixtureRoot 'missing-first'
    Copy-Item -LiteralPath $rotation -Destination $headCopy -Recurse
    Remove-Item -LiteralPath (Get-FactoryEventLogSegments -Paths (Get-FactoryEventLogPaths -ProjectData $headCopy))[0].path
    $head = Read-FactoryEvents -ProjectData $headCopy -Detailed
    Assert-EventLog (-not $head.complete -and $head.events.Count -gt 0 -and [int]$head.events[-1].data.seq -eq 30) 'A missing first segment was not reported as incomplete.'

    # An open reader never blocks appends or rotation.
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $reader = [IO.FileStream]::new([string]$paths.active, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
    try {
        foreach ($i in 31..40) { Assert-EventLog (Write-FactoryEvents -ProjectData $rotation -Events @(New-EventLogFixtureEvent 'rotation' $i ('y' * 40)) -MaxBytes 600) "Write $i was blocked by a reader." }
    } finally { $reader.Dispose() }
    Assert-EventLog (@(Get-FactoryEventLogSegments -Paths $paths).Count -gt $segments.Count) 'Rotation did not proceed while a reader held the active file.'
    Assert-EventLog (@(Read-FactoryEvents -ProjectData $rotation).Count -eq 40) 'Events written during a read were lost.'

    # Readers tolerate a truncated last line; the next append terminates it.
    $truncated = Join-Path $fixtureRoot 'truncated'
    New-Item -ItemType Directory -Path $truncated -Force | Out-Null
    $null = Write-FactoryEvents -ProjectData $truncated -Events @((New-EventLogFixtureEvent 'cut' 1), (New-EventLogFixtureEvent 'cut' 2))
    $active = [string](Get-FactoryEventLogPaths -ProjectData $truncated).active
    [IO.File]::AppendAllText($active, '{"schemaVersion":1,"eventId":"partial","taskId":"cut","ty', $script:FactoryUtf8NoBom)
    Assert-EventLog (@(Read-FactoryEvents -ProjectData $truncated).Count -eq 2) 'A truncated last line was not ignored.'
    $cut = Read-FactoryEvents -ProjectData $truncated -Detailed
    Assert-EventLog ($cut.complete -and $cut.skipped.partial -eq 1 -and $cut.skipped.invalid -eq 0) "A partial last line was not counted: $($cut.skipped | ConvertTo-Json -Compress)"
    $null = Write-FactoryEvents -ProjectData $truncated -Events @(New-EventLogFixtureEvent 'cut' 3)
    $afterCut = @(Read-FactoryEvents -ProjectData $truncated)
    Assert-EventLog ((@($afterCut | ForEach-Object { [int]$_.data.seq }) -join ',') -eq '1,2,3') 'An append after a partial line was merged into it.'
    # The terminated partial line, a line that is not JSON and one without an eventId are unreadable.
    [IO.File]::AppendAllText($active, "not json`n{`"schemaVersion`":1,`"taskId`":`"cut`"}`n", $script:FactoryUtf8NoBom)
    $unreadable = Read-FactoryEvents -ProjectData $truncated -Detailed
    Assert-EventLog ($unreadable.events.Count -eq 3 -and $unreadable.skipped.invalid -eq 3 -and $unreadable.skipped.partial -eq 0) "Unreadable lines were not counted: $($unreadable.skipped | ConvertTo-Json -Compress)"
    $quiet = Read-FactoryEvents -ProjectData $rotation -Detailed
    Assert-EventLog ($quiet.skipped.invalid -eq 0 -and $quiet.skipped.partial -eq 0) 'A clean log reported skipped lines.'
    # A segment rotated with an unterminated last line is never written again: that line is unreadable, not in progress.
    $cutPaths = Get-FactoryEventLogPaths -ProjectData $truncated
    [IO.File]::AppendAllText($active, '{"schemaVersion":1,"eventId":"torn","ty', $script:FactoryUtf8NoBom)
    [IO.File]::Move($active, (Join-Path ([string]$cutPaths.directory) 'factory-events.000001.ndjson'))
    $torn = Read-FactoryEvents -ProjectData $truncated -Detailed
    Assert-EventLog ($torn.complete -and $torn.events.Count -eq 3 -and $torn.skipped.invalid -eq 4 -and $torn.skipped.partial -eq 0) "A torn rotated segment was counted as a write in progress: $($torn.skipped | ConvertTo-Json -Compress)"

    # Write failures and lock timeouts warn and return instead of throwing.
    $broken = Join-Path $fixtureRoot 'broken'
    New-Item -ItemType Directory -Path $broken -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $broken 'events'), 'not a directory')
    $written = Write-FactoryEvents -ProjectData $broken -Events @(New-EventLogFixtureEvent 'broken' 1) 2>$null
    Assert-EventLog ($written -eq $false) 'A blocked event directory did not report a skipped write.'
    Assert-EventLog ([IO.File]::ReadAllText((Join-Path $broken 'scheduler.stderr.log')) -match 'event-log-write-failed') 'A skipped write left no warning record.'
    $locked = Join-Path $fixtureRoot 'locked'
    New-Item -ItemType Directory -Path $locked -Force | Out-Null
    $marker = Join-Path $fixtureRoot 'lock-held'
    $holder = Start-Job -ArgumentList (Get-FactoryEventLogMutexName -Paths (Get-FactoryEventLogPaths -ProjectData $locked)), $marker -ScriptBlock {
        param($Name, $Marker)
        $mutex = [Threading.Mutex]::new($true, $Name)
        [IO.File]::WriteAllText($Marker, 'held'); Start-Sleep -Seconds 3; $mutex.ReleaseMutex(); $mutex.Dispose()
    }
    $jobs += $holder
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (-not [IO.File]::Exists($marker)) { Assert-EventLog ([DateTime]::UtcNow -lt $deadline) 'Lock holder did not start.'; Start-Sleep -Milliseconds 20 }
    $started = [DateTime]::UtcNow
    $written = Write-FactoryEvents -ProjectData $locked -Events @(New-EventLogFixtureEvent 'locked' 1) -LockTimeoutMilliseconds 200 2>$null
    Assert-EventLog ($written -eq $false -and ([DateTime]::UtcNow - $started).TotalSeconds -lt 2) 'A held event log lock stalled or failed the writer.'

    Write-Host "Factory event log tests passed (concurrent writers, consistent reads during rotation: $raceSummary; rotation order, gaps, lock-free readers, partial lines, non-fatal failures)."
} finally {
    foreach ($job in $jobs) { Stop-Job $job -ErrorAction SilentlyContinue; Remove-Job $job -Force -ErrorAction SilentlyContinue }
    $fixturePath = [IO.Path]::GetFullPath($fixtureRoot)
    if ([IO.Path]::GetFileName($fixturePath).StartsWith('factory-event-log-', [StringComparison]::Ordinal) -and (Test-Path -LiteralPath $fixturePath)) {
        Remove-Item -LiteralPath $fixturePath -Recurse -Force
    }
}
