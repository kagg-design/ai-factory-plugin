#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/rock-change-monitor.ps1')
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-rock-monitor-' + [Guid]::NewGuid().ToString('N'))
$monitor = $null
try {
    $nested = Join-Path $fixture '100/events'
    $null = New-Item -ItemType Directory -Path $nested -Force
    $monitor = [ClaudeFactory.RockChangeMonitor]::new($fixture)
    [IO.File]::WriteAllText((Join-Path $nested 'event.json'), '{}')
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while ($monitor.Revision -eq 0 -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
    if ($monitor.Revision -eq 0 -or -not $monitor.Healthy) { throw 'ROCK memory change was not signalled.' }
    $createdRevision = $monitor.Revision
    [IO.File]::WriteAllText((Join-Path $nested 'event.json'), '{"version":1}')
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while ($monitor.Revision -le $createdRevision -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
    if ($monitor.Revision -le $createdRevision) { throw 'An existing ROCK file update was not signalled.' }
    Write-Output 'ROCK change monitor passed.'
} finally {
    if ($null -ne $monitor) { $monitor.Dispose() }
    $resolved = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-rock-monitor-'
    if ($resolved.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
