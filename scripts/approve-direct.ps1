#requires -Version 7.6
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [string]$ClaudeCommand = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "factory-common.ps1")

function Invoke-DirectJsonScript {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptName,
        [string[]]$Arguments = @()
    )

    $native = Invoke-FactoryNativeProcess -Command "pwsh" -Arguments (@(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot $ScriptName)
    ) + @($Arguments))
    if ([int]$native.exitCode -ne 0) {
        $detail = ([string]$native.output).Trim()
        if (-not $detail) { $detail = "no diagnostic output" }
        throw "$ScriptName exited with code $($native.exitCode): $detail"
    }
    $output = ([string]$native.stdout).Trim()
    if (-not $output) { throw "$ScriptName returned no data." }
    try {
        return $output | ConvertFrom-Json -DateKind String
    } catch {
        throw "$ScriptName returned invalid JSON."
    }
}

$context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository -Initialize) |
    ConvertFrom-Json -DateKind String
$state = Read-FactoryJson -Path ([string]$context.statePath)
$task = Get-FactoryTask -State $state -TaskId $TaskId
$config = Read-FactoryJson -Path ([string]$context.configPath)
$readiness = Get-FactoryDirectApprovalReadiness -Config $config -State $state -Task $task -RepositoryRoot ([string]$context.repositoryRoot)
if (-not [bool]$readiness.ready) {
    throw "Direct approval is unavailable: $(@($readiness.blockers) -join '; '). Run 'factory config edit', then retry."
}
$commit = ([string]$task.commit).ToLowerInvariant()

$safeTaskId = ConvertTo-FactoryTaskArtifactName -TaskId $TaskId
$reviewPath = Join-Path ([string]$context.sessionsPath) "$safeTaskId.direct-review.$([Guid]::NewGuid().ToString('N')).json"
Write-FactoryJsonAtomic -Path $reviewPath -Value ([pscustomobject][ordered]@{
    commit = $commit
    verdict = "approved"
    summary = "Native operator-direct approval request."
    riskNotes = @()
    integrationTestCommands = @()
    releaseTestCommands = @()
})

try {
    $review = Invoke-DirectJsonScript -ScriptName "record-review.ps1" -Arguments @(
        "-Repository", [string]$context.repositoryRoot,
        "-TaskId", $TaskId,
        "-ReviewPath", $reviewPath,
        "-Mode", "operator-direct"
    )
    $approval = Invoke-DirectJsonScript -ScriptName "task-action.ps1" -Arguments @(
        "-Repository", [string]$context.repositoryRoot,
        "-Action", "go",
        "-TaskId", $TaskId,
        "-ClaudeCommand", $ClaudeCommand
    )
    [ordered]@{
        taskId = $TaskId
        status = [string]$approval.status
        approvedCommit = [string]$approval.approvedCommit
        approvedPlanHash = [string]$approval.approvedPlanHash
        approvalMode = [string]$approval.approvalMode
        approvalSource = [string]$approval.approvalSource
        reviewMode = [string]$review.mode
        reviewSummary = [string]$review.summary
        integrationTestCommands = @($review.integrationTestCommands)
        releaseTestCommands = @($review.releaseTestCommands)
    } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30
} finally {
    if (Test-Path -LiteralPath $reviewPath) {
        Remove-Item -LiteralPath $reviewPath -Force
    }
}
