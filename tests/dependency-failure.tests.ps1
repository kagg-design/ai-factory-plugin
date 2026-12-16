#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/attention-state.ps1')

function Assert-DependencyFailure { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-dependency-failure-' + [Guid]::NewGuid().ToString('N'))
$previousHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
try {
    New-Item -ItemType Directory -Path $fixture -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $fixture 'composer.json'), '{}')
    [IO.File]::WriteAllText((Join-Path $fixture 'composer.lock'), '{"packages":[],"packages-dev":[]}')
    $diagnostic = 'Composer detected issues in your platform: Your Composer dependencies require a PHP version ">= 8.5.0". You are running 8.4.27.'
    $output = ('checkdir warning: path too long; truncating' + "`n") * 30000 + $diagnostic
    $invoker = { [pscustomobject]@{ exitCode = 2; output = $output } }
    $logDirectory = Join-Path $fixture 'sessions/dependency-logs'
    $failure = ''
    try { $null = @(Sync-FactoryWorktreeDependencies -Worktree $fixture -Invoker $invoker -LogDirectory $logDirectory) }
    catch { $failure = $_.Exception.Message }
    Assert-DependencyFailure ($failure.Length -gt 0) 'The dependency failure did not propagate.'
    Assert-DependencyFailure ($failure.Length -lt 10000) "The dependency failure retained $($failure.Length) characters of output in state-bound error text."
    Assert-DependencyFailure ($failure.Contains('composer install --no-interaction --no-progress') -and $failure.Contains('exit code 2')) 'The bounded error lost the command or exit code.'
    Assert-DependencyFailure ($failure.Contains($diagnostic)) 'The bounded error lost the actionable platform diagnostic.'
    Assert-DependencyFailure ($failure.IndexOf($diagnostic) -lt $failure.IndexOf('checkdir warning')) 'The actionable diagnostic did not precede the repetitive warning tail.'
    $logs = @(Get-ChildItem -LiteralPath $logDirectory -File)
    Assert-DependencyFailure ($logs.Count -eq 1 -and $failure.Contains($logs[0].FullName)) 'The failure did not reference one retained session log.'
    Assert-DependencyFailure ([IO.File]::ReadAllText($logs[0].FullName) -ceq $output) 'The session log did not retain the full dependency output.'

    # A legacy task may still contain an oversized error. Attention must not
    # copy it into new edges, old journal rows, or a pending Claude claim.
    $state = [pscustomobject]@{ paused = $true; tasks = @([pscustomobject]@{
        id = 'fixture'; title = 'Dependency fixture'; status = 'failed'; error = $output; updatedAt = '2026-11-13T17:54:00Z'
    }); scheduler = [pscustomobject]@{ status = 'stopped' } }
    $config = [pscustomobject]@{ workerLaunchTimeoutSeconds = 300 }
    $projectKey = 'dependency-failure-' + [Guid]::NewGuid().ToString('N')
    $projectData = Join-Path (Join-Path $env:CLAUDE_FACTORY_HOME 'projects') $projectKey
    New-Item -ItemType Directory -Path $projectData -Force | Out-Null
    $context = [pscustomobject]@{
        projectKey = $projectKey
        projectData = $projectData
        attentionPath = Join-Path $projectData 'orchestrator-attention.json'
        statePath = Join-Path $projectData 'state.json'
    }
    function Get-FactoryCiStatus { [pscustomobject]@{ error = ''; entries = @() } }
    function Get-FactoryCiAttentionEvents { @() }
    function Get-FactoryRockAttentionEvents { @() }
    function Get-FactoryIncidentAttentionEvents { @() }
    $event = @(Get-FactoryOperatorActionEvents -State $state -Config $config | Where-Object kind -eq 'failed')[0]
    Assert-DependencyFailure ($event.reason.Length -le 4096) 'A legacy task error produced an unbounded attention reason.'
    $state.tasks[0].error = $failure
    $newEvent = @(Get-FactoryOperatorActionEvents -State $state -Config $config | Where-Object kind -eq 'failed')[0]
    Assert-DependencyFailure ($newEvent.reason.Length -le 4096 -and $newEvent.reason.Contains($logs[0].FullName)) 'A new failure lost its full-output reference in attention.'
    $state.tasks[0].error = $output
    $attention = New-FactoryAttentionState
    $attention.events = @([pscustomobject]@{ revision = 1; key = 'old'; kind = 'failed'; taskId = 'old'; status = 'failed'; reason = $output })
    $attention.claudeClaim = [pscustomobject]@{ status = 'delivered'; events = @([pscustomobject]@{ revision = 1; key = 'old'; reason = $output }) }
    Write-FactoryJsonAtomic $context.attentionPath $attention
    $null = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $saved = Read-FactoryJson $context.attentionPath
    Assert-DependencyFailure ((Get-Item -LiteralPath $context.attentionPath).Length -lt 20000) 'The attention journal retained oversized legacy reasons.'
    Assert-DependencyFailure ($saved.events[0].reason.Length -le 4096 -and $saved.claudeClaim.events[0].reason.Length -le 4096) 'Legacy journal or claim reasons were not compacted.'
    $legacyError = "Dependency command failed in '$fixture': composer install --no-interaction --no-progress: $output"
    $state.tasks[0].error = $legacyError
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }
    $savedState = Read-FactoryJson $context.statePath
    Assert-DependencyFailure ($savedState.tasks[0].error.Length -lt 6000 -and (Get-Item -LiteralPath $context.statePath).Length -lt 10000) 'A state write did not compact a legacy dependency failure.'
    $legacyLogs = @(Get-ChildItem -LiteralPath (Join-Path $projectData 'sessions/dependency-logs') -Filter 'dependency-legacy-*.log' -File)
    Assert-DependencyFailure ($legacyLogs.Count -eq 1 -and [IO.File]::ReadAllText($legacyLogs[0].FullName) -ceq $legacyError) 'Legacy failure output was not retained in a session log.'
    Write-Output 'Dependency failure output and attention bounding passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
    $resolved = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-dependency-failure-'
    if ($resolved.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
