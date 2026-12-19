#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/attention-state.ps1')

function Assert-SyncAttention {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Save-SyncAttentionFixtureState {
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-sync-attention-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$savedFactoryHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'fixture-data'
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    & git init --quiet $repository
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the sync attention fixture.' }
    $context = (& (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize) | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $state = Read-FactoryJson $context.statePath
    $taskId = 'local:stale-pr'
    $reviewedBase = 'a' * 40
    $firstBase = 'b' * 40
    $nextBase = 'c' * 40
    $productionBase = 'd' * 40
    $command = "factory sync $taskId"
    $task = [pscustomobject]@{
        id = $taskId; title = 'Stale worker PR'; status = 'held'; backgroundSession = $null
        error = "Development moved from reviewed base $reviewedBase to $firstBase. Run $command and review again."
        updatedAt = Get-FactoryUtcTimestamp
    }
    $state.tasks = @($task, [pscustomobject]@{
        id = 'operator-hold'; title = 'Operator hold'; status = 'held'; holdReason = 'held by operator'; backgroundSession = $null
        error = "Development moved from reviewed base $reviewedBase to $firstBase. Run factory sync operator-hold and review again."
    }, [pscustomobject]@{
        id = 'promotion-blocked'; title = 'Blocked promotion'; status = 'blocked'; backgroundSession = $null
        error = "Production moved from reviewed base $reviewedBase to $firstBase after development merged. Inspect the promotion PR."
    })
    Save-SyncAttentionFixtureState

    $first = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $firstEvents = @($first.events | Where-Object kind -eq 'sync-required')
    Assert-SyncAttention ($firstEvents.Count -eq 1) 'Expected one sync-required edge for a task held on a stale development base.'
    $edge = $firstEvents[0]
    Assert-SyncAttention ($edge.taskId -ceq $taskId -and $edge.aiActionable -and -not $edge.humanDecision -and $edge.audience -ceq 'orchestrator') 'The sync edge must be AI-actionable for the held task.'
    Assert-SyncAttention ($edge.reason.Contains($reviewedBase) -and $edge.reason.Contains($firstBase) -and $edge.command -ceq $command) 'The sync edge did not identify both bases and the task-specific command.'

    $codex = (& (Join-Path $PluginRoot 'scripts/orchestrator-attention.ps1') -Repository $repository -Action scan) | ConvertFrom-Json -DateKind String
    $claude = @(Get-FactoryClaudeDeliverableEvents -Attention $first | Where-Object kind -eq 'sync-required')
    Assert-SyncAttention ($claude.Count -eq 1 -and $claude[0].key -ceq $edge.key -and @($codex.pendingAiActions | Where-Object key -CEQ $edge.key).Count -eq 1) 'The sync edge did not reach both orchestrator delivery selectors.'
    $wait = (& pwsh -NoProfile -File (Join-Path $PluginRoot 'scripts/wait-factory.ps1') -Repository $repository -TimeoutSeconds 1) | ConvertFrom-Json -DateKind String
    Assert-SyncAttention ($wait.signaled -and @($wait.actions | Where-Object key -CEQ $edge.key).Count -eq 1) 'Default wait did not return the sync edge.'

    $task.updatedAt = Get-FactoryUtcTimestamp
    $repeat = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-SyncAttention ($repeat.revision -eq $first.revision) 'An unchanged base produced another sync edge.'

    $task.error = "Development moved from reviewed base $reviewedBase to $nextBase. Run $command and review again."
    $changed = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $changedEvents = @($changed.events | Where-Object kind -eq 'sync-required')
    Assert-SyncAttention ($changed.revision -eq $first.revision + 1 -and $changedEvents.Count -eq 2) 'A second development base move did not produce exactly one more edge.'
    Assert-SyncAttention ($changedEvents[-1].reason.Contains($nextBase) -and $changedEvents[-1].key -cne $edge.key -and $edge.key -cnotin $changed.activeKeys) 'The newer base did not replace the active sync edge.'

    $task.error = "Development moved from reviewed base $firstBase to $nextBase. Run $command and review again."
    $sameTarget = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-SyncAttention ($sameTarget.revision -eq $changed.revision) 'Changing the reviewed base produced another edge for the same target base.'

    $task.error = "Production moved from reviewed base $reviewedBase to $productionBase. Run $command and review again."
    $production = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $productionEvents = @(Get-FactoryClaudeDeliverableEvents -Attention $production | Where-Object kind -eq 'sync-required')
    Assert-SyncAttention ($production.revision -eq $changed.revision + 1 -and $productionEvents.Count -eq 1 -and $productionEvents[0].reason.Contains($productionBase)) 'A stale production base before merge did not become the current sync action.'

    $task.status = 'syncing'
    $syncing = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-SyncAttention (@(Get-FactoryClaudeDeliverableEvents -Attention $syncing | Where-Object kind -eq 'sync-required').Count -eq 0) 'A task that entered sync still had an active sync edge.'

    $blockedTask = [pscustomobject]@{
        id = 'local:ci-rework'; title = 'CI rework'; status = 'running'; updatedAt = Get-FactoryUtcTimestamp
        worktree = $repository; commit = $firstBase
        workerResult = [pscustomobject]@{ status = 'completed'; commit = $firstBase }
        backgroundSession = [pscustomobject]@{
            id = 'worker-one'; sessionId = 'thread-one'; state = 'blocked'
            blockedAt = Get-FactoryUtcTimestamp; blockedReason = 'Waiting for a pending tool call.'
        }
    }
    $state.tasks = @($state.tasks) + $blockedTask
    Save-SyncAttentionFixtureState
    $firstBlock = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $blockEvents = @($firstBlock.events | Where-Object taskId -eq $blockedTask.id)
    Assert-SyncAttention ($blockEvents.Count -eq 1) 'A runtime-blocked session on a running task must raise one attention edge.'
    $block = $blockEvents[0]
    Assert-SyncAttention ($block.kind -eq 'worker-session-blocked' -and $block.aiActionable -and -not $block.humanDecision -and
        $block.reason.Contains('worker-one') -and $block.reason.Contains('pending tool call') -and
        $block.command -eq "factory rework $($blockedTask.id)") 'The blocked Claude worker edge did not identify the session, reason, and rework action.'
    $wait = (& pwsh -NoProfile -File (Join-Path $PluginRoot 'scripts/wait-factory.ps1') -Repository $repository -Cursor $syncing.revision -TimeoutSeconds 1) | ConvertFrom-Json -DateKind String
    Assert-SyncAttention (@($wait.actions | Where-Object key -eq $block.key).Count -eq 1) 'Default wait did not deliver the blocked session edge.'

    $blockedTask.backgroundSession.blockedReason = 'The same tool call is still pending.'
    $blockedTask.updatedAt = Get-FactoryUtcTimestamp
    $repeatBlock = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-SyncAttention ($repeatBlock.revision -eq $firstBlock.revision) 'An unchanged blocked session produced a duplicate edge.'

    $blockedTask.backgroundSession.id = 'worker-two'
    $blockedTask.backgroundSession.sessionId = 'thread-two'
    Set-FactoryProperty $blockedTask.backgroundSession runtime 'codex'
    $nextBlock = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $blockEvents = @($nextBlock.events | Where-Object taskId -eq $blockedTask.id)
    Assert-SyncAttention ($blockEvents.Count -eq 2 -and $blockEvents[-1].reason.Contains('worker-two') -and
        $blockEvents[-1].command -eq "factory inspect $($blockedTask.id)" -and
        $block.key -notin $nextBlock.activeKeys) 'A replacement blocked session did not get its own attention edge.'

    $blockedTask.backgroundSession.state = 'working'
    $resumed = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-SyncAttention ($blockEvents[-1].key -notin $resumed.activeKeys) 'The block remained active after the worker resumed.'

    $blockedTask.backgroundSession.state = 'blocked'
    $blockedTask.backgroundSession.runtime = 'claude'
    $blockedTask.backgroundSession.blockedReason = 'waitingFor: a permission prompt to run Bash'
    $permissionBlock = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $deliverable = @(Get-FactoryClaudeDeliverableEvents -Attention $permissionBlock | Where-Object taskId -eq $blockedTask.id)
    Assert-SyncAttention ($deliverable.Count -eq 1 -and $deliverable[0].humanDecision -and -not $deliverable[0].aiActionable -and
        $deliverable[0].audience -eq 'human' -and $deliverable[0].command -eq "factory chat $($blockedTask.id)") 'An explicit permission prompt did not reach the operator as a human decision.'

    # The runtime can report the permission prompt separately from the display reason.
    . (Join-Path $PSScriptRoot 'test-executable.ps1')
    $fakeClaude = Join-Path $fixture 'fake-claude.exe'
    Build-FactoryTestExecutable -OutputAssembly $fakeClaude -TypeDefinition @'
using System;
public static class BlockedWorkerFixture {
    public static int Main(string[] args) {
        if (args.Length == 0 || args[0] != "agents") return 1;
        Console.WriteLine(@"[{""id"":""worker-three"",""state"":""blocked"",""blockedReason"":""Tool awaits confirmation"",""waitingFor"":""permission prompt""}]");
        return 0;
    }
}
'@
    $blockedTask.backgroundSession = [pscustomobject]@{ id = 'worker-three'; state = 'working' }
    $blockedTask.updatedAt = Get-FactoryUtcTimestamp
    Save-SyncAttentionFixtureState
    $null = & (Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1') -Repository $repository -ProjectContext $context -ClaudeCommand $fakeClaude
    $reconciledState = Read-FactoryJson $context.statePath
    $reconciledTask = $reconciledState.tasks | Where-Object id -eq $blockedTask.id
    Assert-SyncAttention ($reconciledTask.status -eq 'running' -and $reconciledTask.backgroundSession.state -eq 'blocked') 'Fixture did not reproduce a runtime block on a running task.'
    $reconciledBlock = Sync-FactoryAttentionState -Context $context -State $reconciledState -Config $config
    $deliverable = @(Get-FactoryClaudeDeliverableEvents -Attention $reconciledBlock | Where-Object taskId -eq $blockedTask.id)
    Assert-SyncAttention ($deliverable.Count -eq 1 -and $deliverable[0].humanDecision -and -not $deliverable[0].aiActionable -and
        $deliverable[0].reason.Contains('worker-three') -and $deliverable[0].reason.Contains('Tool awaits confirmation')) 'Reconciliation lost the permission classification or its display reason.'
    Write-Output 'Stale publication base and blocked worker session attention passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedFactoryHome
    $resolved = [IO.Path]::GetFullPath($fixture)
    $prefix = Join-Path ([IO.Path]::GetTempPath()) 'factory-sync-attention-'
    if ($resolved.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
