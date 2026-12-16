#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/attention-state.ps1')

function Assert-CleanupAttention {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Save-CleanupAttentionState {
    param($Context, $State)
    $mutex = Enter-FactoryMutex -ProjectKey $Context.projectKey
    try { Write-FactoryJsonAtomic $Context.statePath $State }
    finally { Exit-FactoryMutex $mutex }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-cleanup-attention-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$savedHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    & git -C $repository init -q
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize cleanup attention fixture.' }
    $context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize) | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $state = Read-FactoryJson $context.statePath
    $startedAt = '2026-10-28T16:09:18Z'
    $task = [pscustomobject]@{
        id = 'cleanup-race'; title = 'Cleanup race'; status = 'cleaning'; updatedAt = $startedAt
        cleanup = [pscustomobject]@{ status = 'running'; attemptId = 'attempt-one'; pid = 0; startedAt = $startedAt }
    }
    $state.tasks = @($task)
    Save-CleanupAttentionState $context $state

    # The caller holds a snapshot from before cleanup finalized. By the time
    # its owner is checked, the persisted task is already done.
    $staleState = Read-FactoryJson $context.statePath
    $state.tasks[0].status = 'done'
    $state.tasks[0].cleanup.status = 'completed'
    Save-CleanupAttentionState $context $state
    $completed = Sync-FactoryAttentionState -Context $context -State $staleState -Config $config
    Assert-CleanupAttention (@($completed.events | Where-Object kind -eq 'cleanup-interrupted').Count -eq 0) 'Completed cleanup generated a cleanup-interrupted journal revision from a stale snapshot.'
    Assert-CleanupAttention ($completed.revision -eq 0) 'Completed cleanup generated an unexpected attention revision.'
    $idleJournalVersion = Get-FactoryFileVersion -Path $context.attentionPath
    $null = Sync-FactoryAttentionState -Context $context -State $staleState -Config $config
    Assert-CleanupAttention ((Get-FactoryFileVersion -Path $context.attentionPath) -ceq $idleJournalVersion) 'An unchanged attention scan rewrote its journal.'

    # A genuinely interrupted cleanup must still produce one stable edge.
    $state.tasks[0].status = 'cleaning'
    $state.tasks[0].cleanup.status = 'running'
    $state.tasks[0].cleanup.attemptId = 'attempt-two'
    Save-CleanupAttentionState $context $state
    $deadState = Read-FactoryJson $context.statePath
    $interrupted = Sync-FactoryAttentionState -Context $context -State $deadState -Config $config
    $repeat = Sync-FactoryAttentionState -Context $context -State $deadState -Config $config
    Assert-CleanupAttention (@($interrupted.events | Where-Object kind -eq 'cleanup-interrupted').Count -eq 1) 'Dead cleanup owner did not produce exactly one edge.'
    Assert-CleanupAttention ($interrupted.revision -eq $repeat.revision) 'Repeated dead-owner scans generated duplicate edges.'

    # The old owner may also be replaced by a new live cleanup attempt.
    $state.tasks[0].cleanup.attemptId = 'attempt-three'
    $state.tasks[0].cleanup.pid = $PID
    $state.tasks[0].cleanup | Add-Member -NotePropertyName processStartTimeUtc -NotePropertyValue ((Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o'))
    Save-CleanupAttentionState $context $state
    $resumed = Sync-FactoryAttentionState -Context $context -State $deadState -Config $config
    Assert-CleanupAttention (@($resumed.activeKeys).Count -eq 0 -and $resumed.revision -eq $repeat.revision) 'A replacement live cleanup owner left the interrupted edge active.'

    $state.tasks[0].cleanup.status = 'completed'
    $state.tasks[0].cleanup.pid = 0
    Save-CleanupAttentionState $context $state
    $completedRecord = Sync-FactoryAttentionState -Context $context -State $deadState -Config $config
    Assert-CleanupAttention (@($completedRecord.activeKeys).Count -eq 0 -and $completedRecord.revision -eq $repeat.revision) 'A completed cleanup record generated an interrupted edge.'
    Write-Output 'Cleanup attention snapshot race passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $resolved = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-cleanup-attention-'
    if ($resolved.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
