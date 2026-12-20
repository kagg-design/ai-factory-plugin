#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/attention-state.ps1')

function Assert-AutoGoAttention { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-auto-go-attention-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$savedHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    & git -C $repository init -q
    & git -C $repository -c user.name=Fixture -c user.email=fixture@example.test -c commit.gpgsign=false commit -q --allow-empty -m base
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the auto-go attention fixture.' }
    $context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize) | ConvertFrom-Json -DateKind String
    $state = Read-FactoryJson $context.statePath
    $config = Read-FactoryJson $context.configPath
    $config.orchestrator.autoGoApprovedReviews = $true
    $commit = 'a' * 40
    $firstPlanHash = '1' * 64
    $freshPlanHash = '2' * 64
    $task = [pscustomobject]@{
        id = 'failed-publication'; title = 'Failed publication'; status = 'awaiting-review'
        publicationMode = 'direct'; commit = $commit; updatedAt = Get-FactoryUtcTimestamp; worktree = $repository
        workerResult = [pscustomobject]@{ commit = $commit; tests = @([pscustomobject]@{ status = 'passed' }) }
        review = [pscustomobject]@{
            verdict = 'approved'; commit = $commit; summary = 'Approved'; runtime = 'claude'; model = 'fixture'
            baseCommit = (& git -C $repository rev-parse HEAD).Trim()
            humanCall = [pscustomobject]@{ required = $false; reason = ''; categories = @(); plan = ''; risks = @(); rollback = ''; policyVersion = 1 }
            integrationPlan = [pscustomobject]@{ planHash = $firstPlanHash }
        }
        approval = $null; integration = $null; production = $null
    }
    $state.tasks = @($task)

    $first = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $original = @($first.events | Where-Object { $_.taskId -eq $task.id -and $_.kind -eq 'auto-go' })
    Assert-AutoGoAttention ($original.Count -eq 1) 'The initial approved review did not raise one auto-go edge.'
    $null = Update-FactoryAttentionRecord -Context $context -Mutator {
        param($record)
        Set-FactoryProperty $record 'orchestratorAcknowledgedRevision' ([long]$original[0].revision)
    }

    $task.integration = [pscustomobject]@{ status = 'failed'; taskCommit = $commit; error = 'Synthetic test failure.' }
    $failed = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $reReview = @(Get-FactoryClaudeDeliverableEvents $failed | Where-Object { $_.taskId -eq $task.id })
    Assert-AutoGoAttention ($reReview.Count -eq 1 -and $reReview[0].kind -eq 'awaiting-review' -and
        $reReview[0].command -eq "factory review $($task.id)") 'Failed publication offered go instead of a deliverable re-review edge.'
    Assert-AutoGoAttention (-not (@($failed.activeKeys) -contains [string]$original[0].key)) 'The stale auto-go edge stayed active after publication failed.'

    # record-review.ps1 replaces the plan and clears failed publication state.
    $task.review.integrationPlan.planHash = $freshPlanHash
    $task.integration = $null
    $fresh = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $deliverable = @(Get-FactoryClaudeDeliverableEvents $fresh | Where-Object { $_.taskId -eq $task.id })
    Assert-AutoGoAttention ($deliverable.Count -eq 1 -and $deliverable[0].kind -eq 'auto-go' -and
        [long]$deliverable[0].revision -gt [long]$reReview[0].revision -and
        [string]$deliverable[0].key -cne [string]$original[0].key) 'Fresh approved review did not deliver a new auto-go edge.'
    $repeat = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-AutoGoAttention ($repeat.revision -eq $fresh.revision) 'Unchanged fresh review raised duplicate auto-go edges.'
    $task.review.integrationPlan.planHash = '3' * 64
    $replaced = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $next = @(Get-FactoryClaudeDeliverableEvents $replaced | Where-Object { $_.taskId -eq $task.id -and $_.kind -eq 'auto-go' })
    Assert-AutoGoAttention ($next.Count -eq 1 -and [long]$next[0].revision -gt [long]$deliverable[0].revision -and
        [string]$next[0].key -cne [string]$deliverable[0].key) 'A replacement review on the same commit reused an active auto-go key.'
    Write-Output 'Auto-go failed-publication attention transitions passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
