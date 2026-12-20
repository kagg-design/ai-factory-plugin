#requires -Version 7.6
# Read bridge for the local console (docs/dev/CONSOLE.md). The console keeps
# two bridges running, one for probes and events and one for metrics, and
# sends one JSON request per stdin line; each answer is one JSON line on
# stdout with the same id.
#
#   events  { projectData, taskId? }  Read-FactoryEvents -Detailed [-TaskId] and
#                                     Get-FactoryReplayedTaskStatuses
#   probe   { projects: [{ projectId, projectData }], homes: [...] }
#                                     metadata of state.json and the event log
#                                     files, and the project names of each home
#   metrics { projects: [{ projectId, name, projectData, ledgerStatuses, ledgerAt } or
#             { projectId, name, error }], weeks, now }
#                                     Read-FactoryEvents -Detailed per project, kept
#                                     while the log fingerprint is unchanged, and
#                                     Get-FactoryEventMetricsReport (FACTORY-METRICS.md)
#
# The bridge only reads. It opens no state file: the probe takes file
# metadata as a change trigger, and events come from Read-FactoryEvents, which
# takes no lock.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
. (Join-Path $PSScriptRoot 'factory-event-metrics.ps1')

function Test-ConsoleProjectData {
    param([string]$Path)
    if (-not $Path -or -not [IO.Path]::IsPathFullyQualified($Path)) { throw 'projectData must be an absolute path.' }
    $full = [IO.Path]::GetFullPath($Path)
    $parent = Split-Path -Leaf (Split-Path -Parent $full)
    if ($parent -cne 'projects' -or (Split-Path -Leaf $full) -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        throw 'projectData must be <runtimeHome>/projects/<projectId>.'
    }
    return $full
}

function Get-ConsoleEventLogFingerprint {
    param([string]$ProjectData)
    $directory = Join-Path $ProjectData 'events'
    if (-not [IO.Directory]::Exists($directory)) { return 'missing' }
    $files = @([IO.Directory]::GetFiles($directory, 'factory-events*.ndjson') | Sort-Object)
    return (@($files | ForEach-Object { "$([IO.Path]::GetFileName($_))=$(Get-FactoryFileVersion -Path $_)" }) -join '|')
}

# Metrics reads by project data directory. The console runs metrics in a
# bridge of its own, so this cache lives as long as that bridge: a factory's
# log is read again only when its fingerprint (the same one the probe takes)
# has changed.
$script:ConsoleMetricsReads = @{}

function Get-ConsoleMetricsRead {
    param([string]$ProjectData)
    # Taken before the read: a write during the read changes it, so the next request reads again.
    $fingerprint = Get-ConsoleEventLogFingerprint -ProjectData $ProjectData
    $cached = $script:ConsoleMetricsReads[$ProjectData]
    if ($null -ne $cached -and $cached.fingerprint -ceq $fingerprint) { return $cached }
    $read = Read-FactoryEvents -ProjectData $ProjectData -Detailed
    $cached = @{
        fingerprint = $fingerprint; read = $read
        taskFacts = Get-FactoryMetricTaskFacts -Events @($read.events)
        replayedStatuses = Get-FactoryReplayedTaskStatuses -Events @($read.events)
    }
    $script:ConsoleMetricsReads[$ProjectData] = $cached
    return $cached
}

function Invoke-ConsoleBridgeRequest {
    param($Request)
    switch ([string]$Request.op) {
        'events' {
            $projectData = Test-ConsoleProjectData -Path ([string]$Request.projectData)
            $taskId = [string](Get-FactoryNestedValue -Target $Request -Name 'taskId' -Default '')
            $read = Read-FactoryEvents -ProjectData $projectData -TaskId $taskId -Detailed
            return [ordered]@{
                events = @($read.events)
                complete = [bool]$read.complete
                passes = [int]$read.passes
                replayedStatuses = Get-FactoryReplayedTaskStatuses -Events @($read.events)
            }
        }
        'probe' {
            $projects = [ordered]@{}
            foreach ($project in @($Request.projects)) {
                $projectData = Test-ConsoleProjectData -Path ([string]$project.projectData)
                $projects[[string]$project.projectId] = [ordered]@{
                    state = Get-FactoryFileVersion -Path (Join-Path $projectData 'state.json')
                    events = Get-ConsoleEventLogFingerprint -ProjectData $projectData
                }
            }
            $homes = [ordered]@{}
            foreach ($runtimeHome in @($Request.homes)) {
                $directory = Join-Path ([string]$runtimeHome) 'projects'
                $homes[[string]$runtimeHome] = if ([IO.Directory]::Exists($directory)) {
                    (@([IO.Directory]::GetDirectories($directory) | ForEach-Object { [IO.Path]::GetFileName($_) } | Sort-Object) -join '|')
                } else { 'missing' }
            }
            return [ordered]@{ projects = $projects; homes = $homes }
        }
        'metrics' {
            $weeks = 0
            if (-not [int]::TryParse([string]$Request.weeks, [ref]$weeks) -or $weeks -lt 1 -or $weeks -gt 26) { throw 'weeks must be from 1 to 26.' }
            $factories = foreach ($project in @($Request.projects)) {
                $identity = @{ projectId = [string]$project.projectId; name = [string](Get-FactoryNestedValue $project 'name' '') }
                $given = Get-FactoryNestedValue -Target $project -Name 'error'
                if ($null -ne $given) { [pscustomobject]($identity + @{ error = $given }); continue }
                try {
                    $projectData = Test-ConsoleProjectData -Path ([string]$project.projectData)
                    $kept = Get-ConsoleMetricsRead -ProjectData $projectData
                    [pscustomobject]($identity + @{ read = $kept.read; taskFacts = $kept.taskFacts; replayedStatuses = $kept.replayedStatuses; ledgerStatuses = Get-FactoryNestedValue -Target $project -Name 'ledgerStatuses'; ledgerAt = Get-FactoryNestedValue -Target $project -Name 'ledgerAt' })
                } catch {
                    [pscustomobject]($identity + @{ error = [ordered]@{ kind = 'events-read'; message = $_.Exception.Message } })
                }
            }
            return Get-FactoryEventMetricsReport -Factories @($factories) -Weeks $weeks -Now ([string]$Request.now)
        }
        default { throw "Unknown bridge operation '$($Request.op)'." }
    }
}

while ($null -ne ($line = [Console]::In.ReadLine())) {
    if (-not $line.Trim()) { continue }
    $id = $null
    try {
        $request = $line | ConvertFrom-Json -DateKind String
        $id = $request.id
        $response = [ordered]@{ id = $id; ok = $true; result = Invoke-ConsoleBridgeRequest -Request $request }
    } catch {
        $response = [ordered]@{ id = $id; ok = $false; error = $_.Exception.Message }
    }
    [Console]::Out.WriteLine(($response | ConvertTo-Json -Depth 32 -Compress))
    [Console]::Out.Flush()
}
