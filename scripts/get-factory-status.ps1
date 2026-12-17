#requires -Version 7.6
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [string]$ClaudeCommand = "claude",
    [string]$CodexCommand = "",
    [switch]$NoReconcile
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "orchestrator-session.ps1")

# One request-local context, with the same native checks and PowerShell 7
# runtime as the standalone commands. Only paths are reused: every status
# request reads live data again, with optional worker reconciliation.
$context = (& (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository) | ConvertFrom-Json -DateKind String
if (
    -not (Test-Path -LiteralPath ([string]$context.configPath) -PathType Leaf) -or
    -not (Test-Path -LiteralPath ([string]$context.statePath) -PathType Leaf)
) {
    # Preserve `status` on a repository that has never been initialized, while
    # avoiding schema/default rewrites on every read of an existing factory.
    $context = (& (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository -Initialize) | ConvertFrom-Json -DateKind String
}
$repositoryRoot = [string]$context.repositoryRoot
$reconcileWarning = ""
$claudeRows = $null
if (-not $NoReconcile) {
    try {
        $null = & (Join-Path $PSScriptRoot "reconcile-worker-sessions.ps1") `
            -Repository $repositoryRoot -ClaudeCommand $ClaudeCommand -CodexCommand $CodexCommand -ProjectContext $context `
            -ClaudeRowsOut ([ref]$claudeRows)
    } catch {
        $reconcileWarning = "Session reconciliation failed: $($_.Exception.Message); showing saved state."
    }
}

# Keep the existing dead-scheduler detection and its guarded state update.
$null = & (Join-Path $PSScriptRoot "factory-scheduler.ps1") `
    -Action status -Repository $repositoryRoot -ClaudeCommand $ClaudeCommand -ProjectContext $context

$testLease = $null
$testLeaseError = ""
try {
    $testLease = (& (Join-Path $PSScriptRoot "test-lease.ps1") `
        -Action status -Repository $repositoryRoot -ProjectContext $context) | ConvertFrom-Json -DateKind String
} catch {
    $testLeaseError = $_.Exception.Message
}

$config = Read-FactoryJson -Path ([string]$context.configPath)
[ordered]@{
    context = $context
    state = Read-FactoryJson -Path ([string]$context.statePath)
    config = $config
    claudeRemoteControl = Get-FactoryClaudeRemoteControlStatus -Context $context -Config $config -ClaudeCommand $ClaudeCommand -AgentRows $claudeRows
    reconcileWarning = $reconcileWarning
    testLease = $testLease
    testLeaseError = $testLeaseError
} | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100
