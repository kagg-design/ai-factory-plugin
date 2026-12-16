#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/attention-state.ps1')

function Assert-SourceAttention { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Save-SourceAttentionState { param($Context, $State)
    $mutex = Enter-FactoryMutex -ProjectKey $Context.projectKey
    try { Write-FactoryJsonAtomic $Context.statePath $State }
    finally { Exit-FactoryMutex $mutex }
}
function Save-SourceAttentionRecord { param($Context, $Record)
    $mutex = Enter-FactoryMutex -ProjectKey "$($Context.projectKey)-attention"
    try { Write-FactoryJsonAtomic (Get-FactoryAttentionPath $Context) $Record }
    finally { Exit-FactoryMutex $mutex }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-source-attention-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$savedHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    & git -C $repository init -q
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the source attention fixture.' }
    $context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize) | ConvertFrom-Json -DateKind String
    $state = Read-FactoryJson $context.statePath
    $config = Read-FactoryJson $context.configPath
    $sha = 'a' * 40
    $state.active = $true
    $state.paused = $false
    $state.tasks = @(1..8 | ForEach-Object {
        $id = [string](700 + $_)
        [pscustomobject]@{
            id = $id; title = "Source $id"; status = 'done'; asanaMode = $false
            url = "https://app.asana.com/0/0/$id"; source = [pscustomobject]@{ adapter = 'asana'; id = $id; url = "https://app.asana.com/0/0/$id" }
            commit = $sha; runId = 'run-1'; attempts = 1
            integration = [pscustomobject]@{ status = 'published'; taskCommit = $sha }
            updatedAt = '2026-10-23T12:07:29.7299154Z'
        }
    })
    Save-SourceAttentionState $context $state

    $first = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $second = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-SourceAttention (@($first.events | Where-Object kind -eq 'source-completion').Count -eq 8) 'First scan did not journal eight source completions.'
    Assert-SourceAttention ($second.revision -eq $first.revision) 'Second scan journaled duplicate source completions.'

    # A caller can omit the source events temporarily. Restoring them must not
    # turn the same fingerprints into new edges.
    $state.paused = $true
    $gap = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $state.paused = $false
    $restored = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-SourceAttention ($gap.revision -eq $first.revision -and $restored.revision -eq $first.revision) 'A temporarily omitted event was re-journaled.'

    $confirmed = $state.tasks[0]
    $fingerprint = (Get-FactoryPendingSourceCompletion $confirmed $config).fingerprint
    $confirmed | Add-Member -NotePropertyName sourceCompletion -NotePropertyValue ([pscustomobject]@{ fingerprint = $fingerprint })
    Save-SourceAttentionState $context $state
    $third = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-SourceAttention ($third.revision -eq $first.revision -and @($third.activeKeys).Count -eq 7) 'Confirmation produced an edge or left its key active.'

    # Upgrade an old journal containing repeated rows, then inspect the actual
    # Codex scan, Claude claim selection, and factory wait batch.
    $legacy = Read-FactoryJson (Get-FactoryAttentionPath $context)
    $legacy.PSObject.Properties.Remove('sourceCompletionSeenKeys')
    $duplicate = @($legacy.events | Where-Object { $_.kind -eq 'source-completion' -and $_.taskId -eq '702' })[0] | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10 | ConvertFrom-Json -DateKind String
    $legacy.revision = [long]$legacy.revision + 1
    $duplicate.revision = $legacy.revision
    $legacy.events = @($legacy.events) + @($duplicate)
    Save-SourceAttentionRecord $context $legacy
    $migrated = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-SourceAttention ($migrated.revision -eq $legacy.revision -and @($migrated.sourceCompletionSeenKeys).Count -eq 8) 'Legacy journal keys were not migrated without another edge.'
    $claude = @(Get-FactoryClaudeDeliverableEvents -Attention $migrated | Where-Object kind -eq 'source-completion')
    Assert-SourceAttention ($claude.Count -eq 7 -and @($claude.key | Select-Object -Unique).Count -eq 7) 'Claude claim contained duplicate source keys.'
    $legacyClaim = [pscustomobject]@{ events = $legacy.events; throughRevision = $legacy.revision; token = 'legacy'; redelivered = $true }
    $prompt = Get-FactoryClaudeAttentionPrompt -Claim $legacyClaim
    Assert-SourceAttention (@($prompt -split "`n" | Where-Object { $_ -match '^- revision ' }).Count -eq 8) 'Legacy Claude claim prompt repeated a source key.'
    $codex = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/orchestrator-attention.ps1') -Repository $repository -Action scan) | ConvertFrom-Json -DateKind String
    $codexSources = @($codex.pendingAiActions | Where-Object kind -eq 'source-completion')
    Assert-SourceAttention ($codexSources.Count -eq 7 -and @($codexSources.key | Select-Object -Unique).Count -eq 7) 'Codex scan contained duplicate source keys.'
    $wait = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/wait-factory.ps1') -Repository $repository -TimeoutSeconds 1 -PollMilliseconds 100) | ConvertFrom-Json -DateKind String
    $waitSources = @($wait.actions | Where-Object kind -eq 'source-completion')
    Assert-SourceAttention ($wait.signaled -and $waitSources.Count -eq 8 -and @($waitSources.key | Select-Object -Unique).Count -eq 8) 'Wait batch contained duplicate source keys.'

    $state.tasks[1].attempts = 2
    $changed = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-SourceAttention ($changed.revision -eq $migrated.revision + 1) 'Changed source evidence did not produce one fresh edge.'
    Write-Output 'Source completion attention deduplication passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $resolved = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-source-attention-'
    if ($resolved.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
