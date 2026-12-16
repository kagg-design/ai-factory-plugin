#requires -Version 7.6
param([string]$PluginRoot = '')
$ErrorActionPreference = 'Stop'
if (-not $PluginRoot) { $PluginRoot = Split-Path -Parent $PSScriptRoot }
. (Join-Path $PluginRoot 'scripts\rock-common.ps1')

function Assert-RockIdle {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) "factory-rock-idle-$([Guid]::NewGuid().ToString('N'))"
$repository = Join-Path $fixture 'repository'
$runtimeHome = Join-Path $fixture 'runtime'
$rockConfigPath = Join-Path $fixture 'rock-config.json'
$savedHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = $runtimeHome
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    git -C $repository init --quiet
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the disposable repository.' }
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    function Write-FixtureState {
        param($Value)
        $mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
        try { Write-FactoryJsonAtomic $context.statePath $Value }
        finally { Exit-FactoryMutex $mutex }
    }
    $rockConfig = [ordered]@{
        claudePath = 'must-never-run'; timeoutMinutes = 1
        direct = @{ enabled = $true; memoryDir = (Join-Path $fixture 'rocks') }
        orchestrators = @(@{
            name = 'fixture'; epicGid = '100'; epicUrl = 'https://app.asana.com/0/0/100'
            repoPath = $repository; extraDirs = @(); ownedTasks = @(@{ taskId = '123'; repository = $repository }); watchedTasks = @()
        })
    }
    Write-FactoryJsonAtomic $rockConfigPath $rockConfig
    $config = Read-FactoryJson $context.configPath
    $config.rocks.enabled = $true
    $config.rocks.configPath = $rockConfigPath
    $config.nativeScheduler.enabled = $false # A tick is invoked directly; never launch the ROCK service.
    $config.ciMonitoring.enabled = $false
    Write-FactoryJsonAtomic $context.configPath $config
    $state = Read-FactoryJson $context.statePath
    $state.active = $true
    $state.paused = $false
    $state.tasks = @([pscustomobject]@{
        id = '123'; title = 'ROCK transition'; brief = 'Fixture'; acceptanceCriteria = @()
        status = 'awaiting-review'; attempts = 1; runId = 'fixture-run'; commit = ''
        backgroundSession = $null; createdAt = Get-FactoryUtcTimestamp; updatedAt = Get-FactoryUtcTimestamp
    })
    Write-FixtureState $state

    function Invoke-FixtureTick {
        $output = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts\factory-scheduler.ps1') -Action tick -Repository $repository -RuntimeHome $runtimeHome -ClaudeCommand 'must-never-run'
        if ($LASTEXITCODE -ne 0) { throw "Fixture scheduler tick failed: $($output | Out-String)" }
        return ($output | ConvertFrom-Json -DateKind String)
    }

    # The transition is settled, but its ROCK event is written after this tick.
    $first = Invoke-FixtureTick
    Assert-RockIdle (-not $first.skipped -and @($first.errors).Count -eq 0) 'The first scheduler tick did not complete cleanly.'
    Assert-RockIdle ([bool](Read-FactoryJson $context.statePath).active) 'The first empty check deactivated Factory before ROCK could publish the transition.'

    $rock = Get-FactoryRockConfiguration -ConfigPath $rockConfigPath
    $eventPath = Add-FactoryRockEvent $rock '100' 'late-transition' @{ kind = 'publication-ready'; taskId = '123' }
    Assert-RockIdle ((Read-FactoryJson $eventPath).status -eq 'pending') 'The delayed ROCK event was not created.'
    $second = Invoke-FixtureTick
    Assert-RockIdle (@($second.errors).Count -eq 0 -and [bool](Read-FactoryJson $context.statePath).active) 'Pending ROCK work did not keep Factory active without a resume.'
    Assert-RockIdle (@(Get-FactoryRockAttentionEvents $context $config | Where-Object kind -eq 'rock-factory-inactive').Count -eq 0) 'The delayed event produced a spurious human resume edge.'
    $cycle = Invoke-FactoryRockCoordinatorCycle $rock
    Assert-RockIdle ($cycle.completed -eq 1 -and (Read-FactoryJson $eventPath).status -eq 'completed') 'The delayed ROCK signal did not complete without a resume.'
    $null = Invoke-FixtureTick
    Assert-RockIdle ([bool](Read-FactoryJson $context.statePath).active) 'The first truly idle ROCK tick skipped the grace window.'
    $null = Invoke-FixtureTick
    Assert-RockIdle (-not [bool](Read-FactoryJson $context.statePath).active) 'A truly idle Factory did not deactivate after the grace window.'

    $config.rocks.enabled = $false
    Write-FactoryJsonAtomic $context.configPath $config
    $state = Read-FactoryJson $context.statePath
    $state.active = $true
    Write-FixtureState $state
    $null = Invoke-FixtureTick
    Assert-RockIdle (-not [bool](Read-FactoryJson $context.statePath).active) 'An idle Factory without direct ROCK did not deactivate immediately.'
    $config.rocks.enabled = $true
    Write-FactoryJsonAtomic $context.configPath $config

    $state = Read-FactoryJson $context.statePath
    $state.active = $true; $state.paused = $true
    Write-FixtureState $state
    $null = Invoke-FixtureTick
    $pausedState = Read-FactoryJson $context.statePath
    Assert-RockIdle ([bool]$pausedState.active -and [bool]$pausedState.paused) 'A scheduler tick changed an explicit operator pause.'
    $pausedState.active = $false; $pausedState.paused = $false
    Write-FixtureState $pausedState
    $null = Invoke-FixtureTick
    Assert-RockIdle (-not [bool](Read-FactoryJson $context.statePath).active) 'A scheduler tick reactivated an explicitly inactive Factory.'
    Write-Host 'ROCK idle deactivation tests passed.' -ForegroundColor Green
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $absolute = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-rock-idle-'
    if ($absolute.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)) {
        Remove-Item -LiteralPath $absolute -Recurse -Force
    }
}
