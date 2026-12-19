#requires -Version 7.6
# Read bridge for the local console (docs/dev/CONSOLE.md). The console keeps
# one bridge running and sends one JSON request per stdin line; each answer is
# one JSON line on stdout with the same id.
#
#   events  { projectData, taskId? }  Read-FactoryEvents -Detailed [-TaskId] and
#                                     Get-FactoryReplayedTaskStatuses
#   probe   { projects: [{ projectId, projectData }], homes: [...] }
#                                     metadata of state.json and the event log
#                                     files, and the project names of each home
#
# The bridge only reads. It opens no state file: the probe takes file
# metadata as a change trigger, and events come from Read-FactoryEvents, which
# takes no lock.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')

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
