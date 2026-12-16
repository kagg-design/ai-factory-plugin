#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-scheduler-log-rotation-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$runtime = Join-Path $fixture 'runtime'
$previousHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = $runtime
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    & git -C $repository init -q
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize log rotation fixture.' }
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize |
        ConvertFrom-Json -DateKind String
    $logPath = Join-Path ([string]$context.projectData) 'scheduler.stdout.log'
    $oldLine = '{"event":"old","payload":"' + ('x' * 1000) + '"}' + [Environment]::NewLine
    $recentLine = '{"event":"recent"}' + [Environment]::NewLine
    [IO.File]::WriteAllText($logPath, ($oldLine * 5000) + $recentLine, [Text.UTF8Encoding]::new($false))
    if ([IO.FileInfo]::new($logPath).Length -le 4MB) { throw 'Log rotation fixture is too small.' }

    $scheduler = Join-Path $PluginRoot 'scripts/factory-scheduler.ps1'
    $result = & pwsh -NoProfile -ExecutionPolicy Bypass -File $scheduler -Action tick `
        -Repository $repository -RuntimeHome $runtime | ConvertFrom-Json -DateKind String
    if ($LASTEXITCODE -ne 0 -or @($result.errors).Count) { throw 'Fixture tick failed.' }
    $archivePath = "$logPath.1"
    if (-not [IO.File]::Exists($archivePath)) { throw 'Oversized scheduler log was not rotated.' }
    if ([IO.FileInfo]::new($archivePath).Length -gt 4MB -or [IO.FileInfo]::new($logPath).Length -gt 4MB) {
        throw 'Scheduler log rotation exceeded its retention cap.'
    }
    $archive = [IO.File]::ReadAllLines($archivePath)
    if ($archive.Count -eq 0 -or ($archive[-1] | ConvertFrom-Json).event -ne 'recent' -or
        ($archive[0] | ConvertFrom-Json).event -ne 'old') {
        throw 'Scheduler log rotation lost recent complete JSONL entries.'
    }
    if (-not (([IO.File]::ReadAllText($logPath)) -match '"event":"tick"')) {
        throw 'Scheduler did not append the new event after rotation.'
    }
    Write-Output 'Scheduler log rotation passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
    $resolved = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-scheduler-log-rotation-'
    if ($resolved.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
