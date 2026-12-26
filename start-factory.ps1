#requires -Version 7.6
[CmdletBinding()]
param(
    [string]$Repository = (Get-Location).Path,
    [string]$Name = "",
    [switch]$Resume,
    [switch]$Continue,
    [switch]$New,
    [switch]$ResolvePendingLaunch,
    [string]$ClaudeCommand = "claude",
    [string]$RuntimeHome = "",
    [string]$Model = "",
    [ValidateSet("claude", "codex", "google")][string]$Agent = "",
    [string]$CodexCommand = "",
    [switch]$ResumeActiveRuntimes,
    [string]$ConsoleProjectId = "",
    [switch]$ConsoleBackground
)

$ErrorActionPreference = "Stop"
if ($ConsoleBackground -and -not $ConsoleProjectId) { throw 'Background startup requires a verified Console project.' }
$selectedModes = @(@($Resume, $Continue, $New) | Where-Object { $_ })
if ($selectedModes.Count -gt 1) {
    throw "-Resume, -Continue, and -New are mutually exclusive."
}
if ($ResolvePendingLaunch -and ($Resume -or $Continue -or $New -or $Agent -eq 'codex')) {
    throw "-ResolvePendingLaunch is only for a normal Claude start with an unresolved launch receipt."
}

$pluginRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$standaloneRoot = Join-Path $pluginRoot "standalone"
. (Join-Path $pluginRoot "scripts\factory-common.ps1")
. (Join-Path $pluginRoot "scripts\worker-launch.ps1")
. (Join-Path $pluginRoot 'scripts\phpstorm-worktree-project.ps1')
. (Join-Path $pluginRoot "scripts\orchestrator-session.ps1")
. (Join-Path $pluginRoot "scripts\orchestrator-name.ps1")
. (Join-Path $pluginRoot "scripts\codex-runtime.ps1")
. (Join-Path $pluginRoot "scripts\codex-orchestrator.ps1")

function Start-FactoryLauncherScheduler {
    param($Context, [string]$PluginRoot, [string]$ClaudeCommand)

    # Console starts the scheduler separately after a successful background
    # start. Opening just a terminal must leave a stopped scheduler alone.
    if ($ConsoleProjectId) { return }
    $factoryConfig = Read-FactoryJson -Path ([string]$Context.configPath)
    $nativeScheduler = if ($null -ne $factoryConfig.PSObject.Properties["nativeScheduler"]) {
        $factoryConfig.nativeScheduler
    } else { $null }
    if ($null -ne $nativeScheduler -and (-not [bool]$nativeScheduler.enabled -or -not [bool]$nativeScheduler.startWithOrchestrator)) {
        return
    }
    $schedulerResult = Invoke-FactoryNativeProcess -Command "pwsh" -Arguments @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PluginRoot "scripts\factory-scheduler.ps1"),
        "-Action", "start", "-Repository", [string]$Context.repositoryRoot,
        "-ClaudeCommand", $ClaudeCommand, "-RuntimeHome", [string]$Context.runtimeHome
    )
    if ([int]$schedulerResult.exitCode -eq 0) {
        $schedulerStart = [string]$schedulerResult.stdout | ConvertFrom-Json -DateKind String
        Write-Host "Native scheduler: PID $($schedulerStart.scheduler.pid)" -ForegroundColor Green
        if ([string](Get-FactoryNestedValue -Target $schedulerStart -Name "warning" -Default "")) {
            Write-Warning ([string]$schedulerStart.warning)
        }
    } else {
        Write-Warning "Native scheduler did not start: $($schedulerResult.output)"
    }
}
if ($RuntimeHome) { $env:CLAUDE_FACTORY_HOME = [IO.Path]::GetFullPath($RuntimeHome) }

if ($ConsoleProjectId) {
    # A click must never initialize a moved or deleted project, or switch providers.
    $known = & (Join-Path $pluginRoot 'scripts\project-context.ps1') -Repository $Repository | ConvertFrom-Json
    if ($known.projectKey -cne $ConsoleProjectId -or
        -not (Test-Path -LiteralPath $known.statePath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $known.configPath -PathType Leaf)) {
        throw 'This factory changed. Refresh the console before starting.'
    }
    $ResumeActiveRuntimes = $true
}

$contextJson = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $pluginRoot "scripts\project-context.ps1") -Repository $Repository -Initialize
$context = $contextJson | ConvertFrom-Json -DateKind String
$factoryConfig = Read-FactoryJson -Path ([string]$context.configPath)
$startupSnapshot = $factoryConfig | ConvertTo-Json -Compress -Depth 100
$orchestratorAlias = Get-FactoryOrchestratorAlias -Config $factoryConfig -Context $context -NameOverride $Name
$sessionName = Get-FactoryOrchestratorDisplayName -Alias $orchestratorAlias
if ($Name) {
    $orchestratorConfig = Get-FactoryNestedValue -Target $factoryConfig -Name 'orchestrator'
    if ($null -eq $orchestratorConfig) { $orchestratorConfig = [pscustomobject]@{} }
    Set-FactoryProperty -Target $orchestratorConfig -Name 'name' -Value $orchestratorAlias
    Set-FactoryProperty -Target $factoryConfig -Name 'orchestrator' -Value $orchestratorConfig
}
$orchestratorSettings = Get-FactoryNestedValue -Target $factoryConfig -Name "orchestrator"
$configuredRuntime = [string](Get-FactoryNestedValue -Target $orchestratorSettings -Name "runtime")
$activeRuntimes = Resolve-FactoryRuntimePair -Config $factoryConfig
$activeRecord = Get-FactoryNestedValue -Target $factoryConfig -Name "activeRuntimes"
$activateRotation = -not $Agent -and $null -ne $activeRecord -and
    (Test-Path -LiteralPath (Get-FactoryOrchestratorRotationPendingPath -Context $context -Runtime $activeRuntimes.orchestrator) -PathType Leaf)
$selection = if ($ResumeActiveRuntimes -or $activateRotation) { Get-FactoryRuntimeSelection $factoryConfig } else {
    Get-FactoryRuntimeSelection -Config $factoryConfig -ForStart -Agent $Agent
}
$selectedAgent = $selection.orchestrator
$workerAgent = $selection.worker
$reviewer = Get-FactoryReviewerSelection $factoryConfig
if ($selectedAgent -notin @("claude", "codex", "google")) { throw "Unsupported orchestrator runtime '$selectedAgent'." }
if ($workerAgent -eq 'google') {
    . (Join-Path $pluginRoot 'scripts/google-worker.ps1')
    $null = Get-FactoryGoogleWorkerSettings $factoryConfig
}
if ($ResolvePendingLaunch -and $selectedAgent -ne 'claude') {
    throw "-ResolvePendingLaunch is only for a normal Claude start with an unresolved launch receipt."
}
# The common legacy Claude flag can still select its inherited worker model.
if ($Model -and $selectedAgent -eq 'claude' -and $workerAgent -eq 'claude' -and (-not $configuredRuntime -or $Agent)) {
    $env:CLAUDE_FACTORY_MODEL = $Model
}
$orchestratorModel = if ($Model) { $Model } elseif ((-not $Agent -or $Agent -eq 'google') -and $configuredRuntime -eq $selectedAgent) {
    [string](Get-FactoryNestedValue -Target $orchestratorSettings -Name "model")
} else { "" }

$googleSettings = $null
if ($selectedAgent -eq 'google') {
    . (Join-Path $pluginRoot 'scripts/google-orchestrator.ps1')
    if (-not $Model -and ($ResumeActiveRuntimes -or $activateRotation)) {
        $orchestratorModel = [string](Get-FactoryNestedValue $activeRecord 'model' $orchestratorModel)
    }
    $googleSettings = Get-FactoryGoogleSettings -Config $factoryConfig -Model $orchestratorModel
    # Keep the effective model for scheduler/restart without changing the configured default.
    Set-FactoryProperty $selection 'model' $orchestratorModel
}

$resolvedCodexCommand = ""
if ($selectedAgent -eq "codex" -or $workerAgent -eq "codex") {
    $configuredCodexCommand = Get-FactoryConfiguredCodexCommand -Config $factoryConfig -ExplicitCommand $CodexCommand
    $resolvedCodexCommand = Resolve-FactoryCodexCommand -Config $factoryConfig -ExplicitCommand $configuredCodexCommand
    $capabilities = Get-FactoryCodexCapabilities -CodexCommand $resolvedCodexCommand
    if (-not [bool]$capabilities.supported) {
        throw "Cannot start the Codex factory runtime: $($capabilities.detail)"
    }
    # Persist the portable setting, not an installer-version directory that will
    # become stale after the next Codex update.
    Set-FactoryProperty -Target $factoryConfig -Name "codexCommand" -Value $configuredCodexCommand
}
$claudeExecutable = $null
if ($selectedAgent -eq 'claude') {
    $claudeExecutable = Get-FactoryClaudeExecutable $ClaudeCommand
    # Child processes may start in another folder. Leave a bare name as it is,
    # so a running scheduler finds Claude again after an update moves it.
    if ($ClaudeCommand -match '[\\/]') { $ClaudeCommand = $claudeExecutable.path }
}
if ($configuredRuntime -or $selectedAgent -eq 'google') {
    Set-FactoryProperty -Target $factoryConfig -Name "activeRuntimes" -Value $selection
} else {
    Set-FactoryProperty -Target $factoryConfig -Name "workerAgent" -Value $workerAgent
    $factoryConfig.PSObject.Properties.Remove("activeRuntimes")
}

$safeProjectKey = ([string]$context.projectKey) -replace '[^A-Za-z0-9_.-]', '-'
$sessionMutex = New-Object System.Threading.Mutex($false, "Local\ClaudeFactorySession-$safeProjectKey")
$ownsMutex = $false
$orchestratorEnvironmentWasSet = Test-Path Env:\CLAUDE_FACTORY_ORCHESTRATOR
$previousOrchestratorEnvironment = [Environment]::GetEnvironmentVariable("CLAUDE_FACTORY_ORCHESTRATOR", "Process")
# The launcher's own ledger writes keep its caller's actor. The orchestrators,
# the shared Codex app-server and the scheduler it starts resolve their own.
Set-FactoryEventActor -Actor (Get-FactoryEventActor) -ScriptOnly
$previousEventActorEnvironment = [Environment]::GetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', 'Process')
[Environment]::SetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', $null, 'Process')
try {
    try {
        $ownsMutex = $sessionMutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $ownsMutex = $true
    }
    if (-not $ownsMutex) {
        throw "A factory session is already running for '$($context.repositoryRoot)'."
    }

    # Runtime selection changes only after this launcher owns the project's lead
    # session. A failed attempt to switch a live factory must not retarget workers.
    $pendingRotation = Get-FactoryPendingOrchestratorRotation -Context $context -Runtime $selectedAgent
    if ($ConsoleProjectId -and $null -ne $pendingRotation) {
        throw 'Resolve the pending rotation from PowerShell before starting from the console.'
    }
    if ($null -ne $pendingRotation -and ($Resume -or $Continue)) {
        throw "A $selectedAgent orchestrator rotation is pending. Start normally to activate it, or run 'factory rotate cancel' before using -Resume/-Continue."
    }
    if (((Read-FactoryJson $context.configPath) | ConvertTo-Json -Compress -Depth 100) -cne $startupSnapshot) {
        throw 'Project settings changed during startup. Retry with the current provider policy.'
    }
    Write-FactoryJsonAtomic -Path ([string]$context.configPath) -Value $factoryConfig
    $startNewConversation = [bool]($New -or $null -ne $pendingRotation)
    Invoke-FactoryPhpStormStartupProjects -Context $context -Config $factoryConfig

    Write-Host "Repository: $($context.repositoryRoot)" -ForegroundColor Cyan
    Write-Host "Project config: $($context.configPath)" -ForegroundColor Cyan
    Write-Host "Factory state: $($context.statePath)" -ForegroundColor Cyan
    Write-Host "Worktrees: $($context.worktreeRoot)" -ForegroundColor Cyan
    Write-Host "Orchestrator runtime: $selectedAgent" -ForegroundColor Cyan
    if ($selectedAgent -eq "claude") {
        Write-Host "Claude CLI: $($claudeExecutable.path) ($($claudeExecutable.source))" -ForegroundColor Cyan
        if ($ConsoleBackground) {
            Write-Host "Session view: background orchestrator" -ForegroundColor Cyan
        } elseif (-not $Resume -and -not $Continue) {
            Write-Host "Session view: background orchestrator attached in this terminal; left arrow opens Agent View" -ForegroundColor Cyan
            Write-Host "Claude Remote Control goes offline when the idle background process stops. Run factory start locally to wake it." -ForegroundColor Cyan
            Write-Host "Pin the session with Ctrl+T in Agent View to keep it running. Use factory status for its Remote Control URL." -ForegroundColor Cyan
        }
    } elseif ($selectedAgent -eq "codex") {
        Write-Host "Session view: shared Codex app-server (terminal, agents dashboard, and Remote phone)" -ForegroundColor Cyan
        Write-Host "Codex CLI: $resolvedCodexCommand" -ForegroundColor Cyan
    } else {
        Write-Host "Session view: local terminal with Google Cloud API" -ForegroundColor Cyan
    }
    Write-Host "Worker runtime: $workerAgent" -ForegroundColor Cyan
    if ($workerAgent -eq 'google') { Write-Host "Worker model: $($factoryConfig.workerModel)" -ForegroundColor Cyan }
    if ($factoryConfig.allowedProviders.Count -lt 3) {
        Write-Host "Allowed providers: $($factoryConfig.allowedProviders -join ', ')" -ForegroundColor Cyan
    }
    if ($reviewer) { Write-Host "Reviewer: $($reviewer.runtime) / $($reviewer.model)" -ForegroundColor Cyan }
    Write-Host "Command: $(if ($selectedAgent -eq 'claude') { '/factory' } else { 'factory' })" -ForegroundColor Cyan
    if ($null -ne $pendingRotation) {
        Write-Host "Orchestrator rotation: $([string]$pendingRotation.rotationId)" -ForegroundColor Green
        Write-Host "Handoff: $([string]$pendingRotation.handoffPath)" -ForegroundColor Green
    }
    Write-Host ""

    if ($selectedAgent -eq 'google') {
        Start-FactoryLauncherScheduler -Context $context -PluginRoot $pluginRoot -ClaudeCommand $ClaudeCommand
        $env:CLAUDE_FACTORY_ORCHESTRATOR = "1"
        Start-FactoryGoogleOrchestrator -Context $context -Settings $googleSettings -Name $sessionName `
            -ClaudeCommand $ClaudeCommand -New:$startNewConversation -RequireExisting:($Resume -or $Continue) -Rotation $pendingRotation -PrepareOnly:$ConsoleBackground
        exit 0
    }

    if ($selectedAgent -eq "codex") {
        Start-FactoryLauncherScheduler -Context $context -PluginRoot $pluginRoot -ClaudeCommand $ClaudeCommand
        $env:CLAUDE_FACTORY_ORCHESTRATOR = "1"
        $factoryCodexExitCode = 1
        Start-FactoryCodexOrchestrator `
            -CodexCommand $resolvedCodexCommand `
            -PluginRoot $pluginRoot `
            -Context $context `
            -New:$startNewConversation `
            -Resume:$Resume `
            -Continue:$Continue `
            -Model $orchestratorModel `
            -SessionName $sessionName `
            -Rotation $pendingRotation `
            -Background:$ConsoleBackground `
            -ExitCodeVariableName "factoryCodexExitCode"
        exit $factoryCodexExitCode
    }

    $identityPath = Join-Path ([string]$context.projectData) "orchestrator-session.json"
    $identity = if (Test-Path -LiteralPath $identityPath) {
        try { Read-FactoryJson -Path $identityPath } catch { $null }
    } else { $null }
    $storedSessionId = if (
        -not $startNewConversation -and $null -ne $identity -and
        [string]$identity.repositoryRoot -and [string]$identity.sessionId -and
        (Test-FactorySamePath -Left ([string]$identity.repositoryRoot) -Right ([string]$context.repositoryRoot))
    ) { [string]$identity.sessionId } else { "" }

    $agentRows = @(Get-FactoryClaudeAgentRows -ClaudeCommand $ClaudeCommand)
    $matchingRows = @(Get-FactoryMatchingOrchestratorRows `
        -Rows $agentRows `
        -RepositoryRoot ([string]$context.repositoryRoot) `
        -Name $sessionName -SessionId $storedSessionId)
    if(-not $startNewConversation -and -not ($Resume -or $Continue -or $ResolvePendingLaunch) -and
        -not (Test-Path -LiteralPath (Join-Path ([string]$context.projectData) 'orchestrator-launch.json'))){
        $missing=Get-FactoryMissingClaudeOrchestratorRow -Rows $agentRows -Context $context -Name $sessionName `
            -SessionId $storedSessionId -IdentityUpdatedAt (Get-FactoryNestedValue $identity 'updatedAt' $null)
        if($null -ne $missing){
            $pendingRotation=Request-FactoryOrchestratorRotation -Context $context -Config $factoryConfig -State (Read-FactoryJson $context.statePath)
            $startNewConversation=$true
            $storedSessionId=''
            Write-Host 'Saved Claude transcript is missing; launching a fresh orchestrator from a native handoff.' -ForegroundColor Yellow
        }
    }
    $interactiveRows = @($matchingRows | Where-Object {
        [string]$_.kind -eq "interactive" -and -not (Test-FactoryTerminalAgentRow -Row $_)
    })
    if ($interactiveRows.Count -gt 0) {
        $interactiveIds = @($interactiveRows | ForEach-Object {
            if ($null -ne $_.PSObject.Properties["sessionId"]) { [string]$_.sessionId } else { "unknown" }
        }) -join ", "
        throw "An interactive factory orchestrator is already running for '$($context.repositoryRoot)' (session: $interactiveIds)."
    }

    $pendingLaunchPath = Join-Path ([string]$context.projectData) 'orchestrator-launch.json'
    $recoveredLaunch = $false

    $claudeArguments = @(
        "--plugin-dir", $pluginRoot,
        "--add-dir", $standaloneRoot,
        "--permission-mode", "auto",
        "--name", $sessionName,
        "--remote-control", $sessionName
    )
    if ($orchestratorModel) { $claudeArguments += @("--model", $orchestratorModel) }
    if ($null -ne $pendingRotation) {
        $claudeArguments += @(
            "--append-system-prompt", (Get-FactoryOrchestratorRotationPrompt -Rotation $pendingRotation -Inline)
        )
    }
    if (Test-Path -LiteralPath $pendingLaunchPath) {
        if ($New -or $Resume -or $Continue) {
            throw "An orchestrator launch is pending. Run 'factory start' without selection flags to recover it first."
        }
        $env:CLAUDE_FACTORY_ORCHESTRATOR = "1"
        $background = Start-FactoryClaudeBackgroundOrchestrator -ClaudeCommand $ClaudeCommand -Context $context -Name $sessionName `
            -Arguments $claudeArguments -ResolvePendingLaunch:$ResolvePendingLaunch -Rotation $pendingRotation
        $storedSessionId = [string]$background.sessionId
        $startNewConversation = $false
        $recoveredLaunch = $true
    } else {
        if ($ResolvePendingLaunch) { throw "There is no pending Claude orchestrator launch to resolve in '$($context.repositoryRoot)'." }
        $background = Select-FactoryBackgroundOrchestrator `
            -Rows $matchingRows `
            -PreferredSessionId $storedSessionId
    }
    if ($null -ne $background -and $startNewConversation) {
        $backgroundId = [string]$background.id
        throw "Cannot create a new factory orchestrator while background session '$backgroundId' still exists. Exit or stop/remove it first, then run factory start again."
    }

    if (-not $startNewConversation -and -not $Resume -and -not $Continue -and -not $recoveredLaunch) {
        $conversation = Select-FactoryOrchestratorConversation -Rows $matchingRows -PreferredSessionId $storedSessionId -IdentityUpdatedAt (Get-FactoryNestedValue $identity 'updatedAt' $null)
        if ($null -ne $conversation) {
            $storedSessionId = [string]$conversation.sessionId
            Write-FactoryOrchestratorIdentity -Path $identityPath -RepositoryRoot $context.repositoryRoot -Name ([string]$conversation.name) -SessionId $storedSessionId
        }
        if ($storedSessionId) {
            Remove-FactoryObsoleteOrchestratorRows -Rows $matchingRows -RetainedSessionId $storedSessionId -ClaudeCommand $ClaudeCommand
        }
    }

    if ($null -eq $background -and $storedSessionId -and -not $startNewConversation -and -not $Resume -and -not $Continue) {
        $savedRows = @($matchingRows | Where-Object {
            [string](Get-FactoryNestedValue $_ 'kind' '') -eq 'background' -and
            [string](Get-FactoryNestedValue $_ 'sessionId' '') -eq $storedSessionId -and
            [string](Get-FactoryNestedValue $_ 'id' '')
        } | Sort-Object { [long](Get-FactoryNestedValue $_ 'startedAt' 0) } -Descending)
        # Discovery accepts old labels, but native respawn keeps the old name.
        # A stopped row with a changed label must use verified rm + exact UUID
        # resume instead, just as an explicitly changed configured alias does.
        $currentNamePattern = '^' + [regex]::Escape($sessionName) + '(?: \([1-9][0-9]*\))?$'
        $sameNameFamily = $savedRows.Count -gt 0 -and [string]$savedRows[0].name -cmatch $currentNamePattern
        if ($sameNameFamily) {
            Write-Host "Restarting saved background orchestrator: $($savedRows[0].id)" -ForegroundColor Green
            $background = Resume-FactoryClaudeBackgroundOrchestrator -ClaudeCommand $ClaudeCommand -Context $context -Row $savedRows[0] -Name $sessionName
        } elseif ($savedRows.Count -gt 0) {
            $oldRow = $savedRows[0]
            $freshRows = @(Get-FactoryClaudeAgentRows -ClaudeCommand $ClaudeCommand | Where-Object {
                [string](Get-FactoryNestedValue $_ 'id' '') -eq [string]$oldRow.id -and
                [string](Get-FactoryNestedValue $_ 'sessionId' '') -eq $storedSessionId -and
                (Test-FactorySamePath ([string](Get-FactoryNestedValue $_ 'cwd' '')) ([string]$context.repositoryRoot))
            })
            if ($freshRows.Count -ne 1 -or -not (Test-FactoryTerminalAgentRow $freshRows[0])) {
                throw "Cannot rename orchestrator '$($oldRow.id)': its saved Agent View row is missing or still running. No new session was launched."
            }
            $null = Assert-FactoryClaudeOrchestratorTranscript -Row $freshRows[0] -Context $context
            $removed = Remove-FactoryAgentSessionRow -ClaudeCommand $ClaudeCommand -BackgroundId ([string]$oldRow.id)
            if (-not $removed.removed) {
                throw "Cannot rename orchestrator '$($oldRow.id)': $($removed.warning). No new session was launched."
            }
            Write-Host "Reusing conversation $storedSessionId with name $sessionName" -ForegroundColor Green
        }
    }

    if ($null -ne $background) {
        $backgroundId = [string]$background.id
        $liveBackgroundRows = @($matchingRows | Where-Object {
            [string]$_.kind -eq "background" -and
            $null -ne $_.PSObject.Properties["id"] -and [string]$_.id -and
            -not (Test-FactoryTerminalAgentRow -Row $_)
        })
        if ($liveBackgroundRows.Count -gt 1) {
            $otherIds = @($liveBackgroundRows | Where-Object {
                [string]$_.id -ne $backgroundId
            } | ForEach-Object { [string]$_.id }) -join ", "
            Write-Warning "Multiple live orchestrator rows exist. Reusing '$backgroundId'; inspect obsolete rows in Agent View: $otherIds"
        }
        $backgroundSessionId = if ($null -ne $background.PSObject.Properties["sessionId"]) {
            [string]$background.sessionId
        } else { $storedSessionId }
        if ($backgroundSessionId) {
            Write-FactoryOrchestratorIdentity `
                -Path $identityPath `
                -RepositoryRoot ([string]$context.repositoryRoot) `
                -Name ([string]$background.name) `
                -SessionId $backgroundSessionId `
                -BackgroundId $backgroundId
            Invoke-FactorySessionIndexSafely 'Claude orchestrator attach' {
                Register-FactoryOrchestratorSessionIndex $context 'claude' $backgroundSessionId ([string](Get-FactoryNestedValue $background 'transcriptPath' ''))
            }
        }
        if ([string]$background.name -cne $sessionName) {
            Write-Warning "This running conversation is named '$([string]$background.name)'. The configured name '$sessionName' will apply after factory restart."
        }
        Write-Host "Reusing background orchestrator: $backgroundId" -ForegroundColor Green
        if ($ConsoleBackground) { exit 0 }
        Start-FactoryLauncherScheduler -Context $context -PluginRoot $pluginRoot -ClaudeCommand $ClaudeCommand
        Set-Location $context.repositoryRoot
        $env:CLAUDE_FACTORY_ORCHESTRATOR = "1"
        & $claudeExecutable.path attach $backgroundId
        exit $LASTEXITCODE
    }

    if ($Resume) {
        # Preserve the explicit legacy picker. Normal start/restart never uses
        # it: --bg with a bare --resume may fork an unrelated conversation.
        $claudeArguments += "--resume"
    } elseif ($Continue) {
        $claudeArguments += "--continue"
    } else {
        Set-Location $context.repositoryRoot
        $env:CLAUDE_FACTORY_ORCHESTRATOR = "1"
        Write-Host "$(if ($storedSessionId) { "Resuming factory conversation in background: $storedSessionId" } else { 'Creating background factory conversation...' })" -ForegroundColor Green
        $launched = Start-FactoryClaudeBackgroundOrchestrator -ClaudeCommand $ClaudeCommand -Context $context `
            -Name $sessionName -Arguments $claudeArguments -SessionId $storedSessionId -Rotation $pendingRotation
        if ($ConsoleBackground) { exit 0 }
        Start-FactoryLauncherScheduler -Context $context -PluginRoot $pluginRoot -ClaudeCommand $ClaudeCommand
        Write-Host "Attaching factory orchestrator: $($launched.id)" -ForegroundColor Green
        & $claudeExecutable.path attach ([string]$launched.id)
        exit $LASTEXITCODE
    }

    Set-Location $context.repositoryRoot
    $env:CLAUDE_FACTORY_ORCHESTRATOR = "1"
    Start-FactoryLauncherScheduler -Context $context -PluginRoot $pluginRoot -ClaudeCommand $ClaudeCommand
    & $claudeExecutable.path @claudeArguments
    exit $LASTEXITCODE
} finally {
    if ($orchestratorEnvironmentWasSet) {
        $env:CLAUDE_FACTORY_ORCHESTRATOR = $previousOrchestratorEnvironment
    } else {
        Remove-Item Env:\CLAUDE_FACTORY_ORCHESTRATOR -ErrorAction SilentlyContinue
    }
    [Environment]::SetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', $previousEventActorEnvironment, 'Process')
    if ($ownsMutex) {
        try { $sessionMutex.ReleaseMutex() } catch {}
    }
    $sessionMutex.Dispose()
}
