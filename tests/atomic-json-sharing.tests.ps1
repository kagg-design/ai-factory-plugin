#requires -Version 7.6
param([Parameter(Mandatory = $true)][string]$PluginRoot)

$ErrorActionPreference = 'Stop'
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-atomic-json-sharing-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixtureRoot 'repository'
$savedHome = $env:CLAUDE_FACTORY_HOME
$holder = $null
try {
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git init --quiet $repository
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize atomic JSON fixture repository.' }
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
    . (Join-Path $PluginRoot 'scripts/factory-common.ps1')
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize |
        ConvertFrom-Json -DateKind String
    $statePath = [string]$context.statePath
    $backupPath = "$statePath.previous.bak"
    $state = Read-FactoryJson -Path $statePath
    $state.tasks = @([pscustomobject]@{ id = 'sharing-fixture'; status = 'held'; title = 'Before replacement' })
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
    try { Write-FactoryJsonAtomic -Path $statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $mutex }
    $previousState = [IO.File]::ReadAllText($statePath)

    # File.Replace must wait out a short exclusive hold on its recovery copy.
    # This hold exceeds the former 8-attempt (~0.8 second) retry window.
    $marker = Join-Path $fixtureRoot 'backup-locked'
    $holder = Start-Job -ScriptBlock {
        param($Path, $Marker)
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        try {
            [IO.File]::WriteAllText($Marker, 'locked')
            Start-Sleep -Milliseconds 1600
        } finally { $stream.Dispose() }
    } -ArgumentList $backupPath, $marker
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    while (-not [IO.File]::Exists($marker)) {
        if ([DateTime]::UtcNow -gt $deadline) { throw 'Backup lock holder did not start.' }
        Start-Sleep -Milliseconds 10
    }

    $state.tasks[0].title = 'After replacement'
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
    try { Write-FactoryJsonAtomic -Path $statePath -Value $state }
    finally { Exit-FactoryMutex -Mutex $mutex }
    $null = Wait-Job $holder -Timeout 10
    Receive-Job $holder -ErrorAction Stop | Out-Null
    if ($holder.State -ne 'Completed') { throw 'Backup lock holder did not finish.' }
    if ([string](Read-FactoryJson -Path $statePath).tasks[0].title -ne 'After replacement') {
        throw 'The JSON replacement was lost after contention.'
    }
    if ([IO.File]::ReadAllText($backupPath) -cne $previousState) {
        throw 'The recovery copy does not contain the preceding ledger.'
    }
    Write-Host 'Atomic JSON sharing regression passed.'
} finally {
    if ($null -ne $holder) {
        if ($holder.State -eq 'Running') { $null = Wait-Job $holder -Timeout 10 }
        if ($holder.State -eq 'Running') { Stop-Job $holder }
        Remove-Job $holder -Force
    }
    $env:CLAUDE_FACTORY_HOME = $savedHome
    Write-Host "Atomic JSON sharing fixture: $fixtureRoot"
}
