#requires -Version 7.6
param(
    [string]$Repository = ".",
    [switch]$Initialize
)

$ErrorActionPreference = "Stop"
$pluginRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot "factory-common.ps1")
. (Join-Path $PSScriptRoot 'asana-common.ps1')

function Resolve-FactoryProjectContext {
$repoInput = (Resolve-Path $Repository).Path
$currentWorktree = (& git -C $repoInput rev-parse --show-toplevel 2>$null).Trim()
if (-not $currentWorktree) { throw "Not inside a Git repository: $repoInput" }
$currentWorktree = [IO.Path]::GetFullPath($currentWorktree)

$worktreeLines = @(& git -C $currentWorktree worktree list --porcelain 2>$null)
$mainWorktreeLine = $worktreeLines | Where-Object { $_ -like "worktree *" } | Select-Object -First 1
$repoRoot = if ($mainWorktreeLine) {
    [IO.Path]::GetFullPath($mainWorktreeLine.Substring(9))
} else {
    $currentWorktree
}

$normalized = $repoRoot.TrimEnd([IO.Path]::DirectorySeparatorChar).ToLowerInvariant()
$sha = [System.Security.Cryptography.SHA256]::Create()
try {
    $bytes = [Text.Encoding]::UTF8.GetBytes($normalized)
    $hash = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant().Substring(0, 8)
} finally {
    $sha.Dispose()
}

$repoName = Split-Path $repoRoot -Leaf
$safeRepoName = ($repoName -replace '[^A-Za-z0-9._-]', '-').Trim('-')
if (-not $safeRepoName) { $safeRepoName = "repository" }
$projectKey = "$safeRepoName-$hash"
$legacyRuntimeHome = [IO.Path]::GetFullPath((Join-Path $pluginRoot "runtime"))
$recommendedRuntimeHome = if ($env:LOCALAPPDATA) {
    [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA "ClaudeFactory"))
} elseif ($env:USERPROFILE) {
    [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE "AppData\Local\ClaudeFactory"))
} else {
    $legacyRuntimeHome
}
$legacyProjectData = Join-Path (Join-Path $legacyRuntimeHome "projects") $projectKey
$recommendedProjectData = Join-Path (Join-Path $recommendedRuntimeHome "projects") $projectKey
$runtimeSource = "external-default"
$runtimeHome = if ($env:CLAUDE_FACTORY_HOME) {
    $runtimeSource = "explicit"
    [IO.Path]::GetFullPath($env:CLAUDE_FACTORY_HOME)
} elseif (Test-Path -LiteralPath $recommendedProjectData -PathType Container) {
    $runtimeSource = "external-existing"
    $recommendedRuntimeHome
} elseif (Test-Path -LiteralPath $legacyProjectData -PathType Container) {
    $runtimeSource = "legacy-existing"
    $legacyRuntimeHome
} else {
    $recommendedRuntimeHome
}
$projectData = Join-Path (Join-Path $runtimeHome "projects") $projectKey
$configPath = Join-Path $projectData "config.json"
$statePath = Join-Path $projectData "state.json"
$sessionsPath = Join-Path $projectData "sessions"
$eventsPath = Join-Path $projectData "events"
$previewPath = Join-Path $projectData "preview.json"
$testLeasePath = Join-Path $projectData "test-lease.json"
$attentionPath = Join-Path $projectData "orchestrator-attention.json"
$previewRoot = Join-Path $projectData "preview"
$worktreeContainer = Join-Path (Split-Path $repoRoot -Parent) ".claude-factory-worktrees"
$worktreeRoot = Join-Path $worktreeContainer $projectKey

if ($Initialize) {
    New-Item -ItemType Directory -Path $projectData -Force | Out-Null
    New-Item -ItemType Directory -Path $sessionsPath -Force | Out-Null
    New-Item -ItemType Directory -Path $eventsPath -Force | Out-Null
    New-Item -ItemType Directory -Path $worktreeRoot -Force | Out-Null

    $routingConfig = if (Test-Path -LiteralPath $configPath) { Read-FactoryJson -Path $configPath } else { Read-FactoryJson -Path (Join-Path $pluginRoot 'config.default.json') }
    $detectedRepo = if (-not [string](Get-FactoryNestedValue $routingConfig 'repo')) { Get-FactoryOwnRepo -Config $routingConfig -Repository $repoRoot } else { [string]$routingConfig.repo }
    $initializeMutex = Enter-FactoryMutex -ProjectKey $projectKey
    try {
        $config = if (Test-Path -LiteralPath $configPath) {
            Read-FactoryJson -Path $configPath
        } else {
            [pscustomobject]@{ version = 0; repo = $detectedRepo }
        }
        $defaults = Get-FactoryProjectConfigDefaults
        Set-FactoryProperty -Target $config -Name 'version' -Value $defaults.version
        if (-not [string]$config.repo) { Set-FactoryProperty -Target $config -Name 'repo' -Value $detectedRepo }
        $compact = Get-FactoryProjectConfigOverrides -Config $config
        $expectedText = ($compact | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100) + [Environment]::NewLine
        if (-not (Test-Path -LiteralPath $configPath) -or
            [IO.File]::ReadAllText($configPath, $script:FactoryUtf8NoBom) -cne $expectedText) {
            Write-FactoryJsonAtomic -Path $configPath -Value $compact
        }

        if (-not (Test-Path -LiteralPath $statePath)) {
            $state = Read-FactoryJson -Path (Join-Path $pluginRoot "resources\state.template.json")
            Write-FactoryJsonAtomic -Path $statePath -Value $state
        } else {
            $state = Read-FactoryJson -Path $statePath
            $stateBefore = $state | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 -Compress
            $stateDefaults = Read-FactoryJson -Path (Join-Path $pluginRoot "resources\state.template.json")
            Add-MissingFactoryProperties -Target $state -Defaults $stateDefaults
            Set-FactoryProperty -Target $state -Name "version" -Value $stateDefaults.version

            foreach ($task in @($state.tasks)) {
                foreach ($property in @{
                    source = $null
                    startMode = "auto"
                    backgroundSession = $null
                    rejectionReason = $null
                    rejectedAt = $null
                    plan = $null
                    review = $null
                    approval = $null
                    integration = $null
                    production = $null
                    cleanup = $null
                    reworkRequestedAt = $null
                    planRecordedAt = $null
                    resultRecordedAt = $null
                    pendingInstructions = $null
                    holdReason = $null
                    heldFromStatus = $null
                    attemptPrepared = $false
                    answerHash = $null
                    testDatabase = $null
                    syncPreparation = $null
                    launchStartedAt = $null
                    launchCompletedAt = $null
                    launchFailedAt = $null
                    launchProcessId = $null
                    launchProcessStartTimeUtc = $null
                }.GetEnumerator()) {
                    if ($null -eq $task.PSObject.Properties[$property.Key]) {
                        $task | Add-Member -NotePropertyName $property.Key -NotePropertyValue $property.Value
                    }
                }
            }
            if (($state | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 -Compress) -cne $stateBefore) {
                Write-FactoryJsonAtomic -Path $statePath -Value $state
            }
        }
    } finally {
        Exit-FactoryMutex -Mutex $initializeMutex
    }
}

[ordered]@{
    pluginRoot = $pluginRoot
    runtimeHome = $runtimeHome
    runtimeSource = $runtimeSource
    legacyRuntimeHome = $legacyRuntimeHome
    legacyProjectData = $legacyProjectData
    recommendedRuntimeHome = $recommendedRuntimeHome
    recommendedProjectData = $recommendedProjectData
    repositoryRoot = $repoRoot
    currentWorktree = $currentWorktree
    projectKey = $projectKey
    projectData = $projectData
    configPath = $configPath
    statePath = $statePath
    sessionsPath = $sessionsPath
    eventsPath = $eventsPath
    previewPath = $previewPath
    testLeasePath = $testLeasePath
    attentionPath = $attentionPath
    previewRoot = $previewRoot
    worktreeContainer = $worktreeContainer
    worktreeRoot = $worktreeRoot
    resultSchemaPath = (Join-Path $pluginRoot "resources\result.schema.json")
    planSchemaPath = (Join-Path $pluginRoot "resources\plan.schema.json")
    reviewSchemaPath = (Join-Path $pluginRoot "resources\review.schema.json")
    intakeSchemaPath = (Join-Path $pluginRoot "resources\intake.schema.json")
} | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 5
}

# Initialization may emit progress or warnings. Keep stdout as one JSON object.
$context = Resolve-FactoryProjectContext 3>&1 4>&1 5>&1 6>&1 |
    ConvertFrom-FactoryProjectContextOutput
$context | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 5
