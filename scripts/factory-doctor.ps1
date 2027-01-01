#requires -Version 7.6
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [string]$ClaudeCommand = "claude",
    [string]$CodexCommand = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "orchestrator-session.ps1")
. (Join-Path $PSScriptRoot "worker-launch.ps1")
. (Join-Path $PSScriptRoot "codex-runtime.ps1")
. (Join-Path $PSScriptRoot 'worker-mcp.ps1')
. (Join-Path $PSScriptRoot 'pre-push-hook.ps1')
$context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository -Initialize) |
    ConvertFrom-Json -DateKind String
$config = Read-FactoryJson -Path $context.configPath
$runtimeSelection = Get-FactoryRuntimeSelection -Config $config
$workerRuntime = $runtimeSelection.worker
$CodexCommand = Resolve-FactoryCodexCommand -Config $config -ExplicitCommand $CodexCommand
$state = Read-FactoryJson -Path $context.statePath
$checks = New-Object System.Collections.Generic.List[object]

function Add-DoctorCheck {
    param(
        [string]$Name,
        [bool]$Passed,
        [string]$Detail,
        [ValidateSet("required", "warning", "info")][string]$Severity = "required",
        [switch]$NeedsClaude
    )
    # One missing client must not read as several separate failures.
    if ($NeedsClaude -and $claudeFailure) {
        $Passed = $false
        $Severity = "info"
        $Detail = "not checked; fix claudeExecutable first"
    }
    $checks.Add([pscustomobject]@{
        name = $Name
        passed = $Passed
        severity = $Severity
        detail = $Detail
    })
}

$claudeRoles = @(
    if ($runtimeSelection.orchestrator -eq "claude") { "orchestrator" }
    if ($workerRuntime -eq "claude") { "worker" }
    if ([string](Get-FactoryNestedValue (Get-FactoryNestedValue $config "reviewer") "runtime") -eq "claude") { "reviewer" }
)
$claudePath = ""
$claudeFailure = ""
$claudeDetail = "not selected"
$claudeVersion = $null
if ($claudeRoles.Count) {
    try {
        $claudeExecutable = Get-FactoryClaudeExecutable $ClaudeCommand
        $claudePath = $claudeExecutable.path
        try { $claudeVersion = Invoke-FactoryNativeProcess -Claude -Command $ClaudeCommand -Arguments @("--version") -TimeoutSeconds 30 -KillProcessTreeOnTimeout }
        catch { throw "$claudePath did not answer --version: $($_.Exception.Message) Run it in a terminal to find the cause, or set `$env:CLAUDE_FACTORY_CLAUDE_COMMAND to the full path of a working claude.exe." }
        $claudeNumber = if ($claudeVersion -and [int]$claudeVersion.exitCode -eq 0 -and $claudeVersion.output -match '\d+\.\d+\.\d+') { $Matches[0] } else { "unknown" }
        $claudeDetail = "$claudePath, version $claudeNumber ($($claudeExecutable.source); $($claudeRoles -join ', '))"
    } catch { $claudeDetail = $claudeFailure = $_.Exception.Message }
}
Add-DoctorCheck -Name "claudeExecutable" -Passed (-not $claudeFailure) -Severity $(if ($claudeRoles.Count) { "required" } else { "info" }) -Detail $claudeDetail
if ($claudePath -and $claudeExecutable.skippedShims.Count) {
    # The shim can belong to a newer installation than the selected executable.
    Add-DoctorCheck -Name "claudeShims" -Passed $false -Severity "warning" `
        -Detail "ignored script shims earlier on PATH: $($claudeExecutable.skippedShims -join ', '). If claudeExecutable shows the wrong installation, set `$env:CLAUDE_FACTORY_CLAUDE_COMMAND to the full path of the intended claude.exe."
}

$versionText = "not selected"
$versionMatch = [regex]::Match("", '(\d+\.\d+\.\d+)')
$versionOk = $workerRuntime -ne "claude"
if ($workerRuntime -eq "claude") {
    if ($claudeVersion) {
        $versionText = ([string]$claudeVersion.output).Trim()
        $versionMatch = [regex]::Match($versionText, '(\d+\.\d+\.\d+)')
        $versionOk = [int]$claudeVersion.exitCode -eq 0 -and $versionMatch.Success -and [version]$versionMatch.Groups[1].Value -ge [version]"2.1.139"
    }
}
Add-DoctorCheck -Name "claudeVersion" -NeedsClaude:($workerRuntime -eq "claude") -Passed $versionOk -Severity $(if ($workerRuntime -ne "claude") { "info" } else { "required" }) -Detail $versionText
$requiredCmdlets = @("ConvertFrom-Json", "ConvertTo-Json")
$missingCmdlets = @(
    $requiredCmdlets | Where-Object {
        $null -eq (Get-Command $_ -ErrorAction SilentlyContinue)
    }
)
Add-DoctorCheck `
    -Name "powershellRuntime" `
    -Passed ($missingCmdlets.Count -eq 0) `
    -Detail $(if ($missingCmdlets.Count -eq 0) {
        "$($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion); required cmdlets available; PSModulePath=$env:PSModulePath"
    } else {
        "Missing: $($missingCmdlets -join ', '); PSModulePath=$env:PSModulePath"
    })

$workerAgentOk = $false
$workerAgentDetail = "unreadable"
try {
    $inlineWorker = Read-FactoryInlineWorkerAgent -Path (Join-Path ([string]$context.pluginRoot) "agents\worker.md")
    $workerAgentOk = [bool]$inlineWorker.prompt
    $maxTurnsDetail = if ($null -ne $inlineWorker.maxTurns) {
        "; maxTurns $($inlineWorker.maxTurns) is not enforced on that fallback"
    } else { "" }
    $workerAgentDetail = "$([Text.Encoding]::UTF8.GetByteCount([string]$inlineWorker.prompt)) prompt bytes; additive system-prompt file fallback ready$maxTurnsDetail"
} catch {
    $workerAgentDetail = $_.Exception.Message
}
Add-DoctorCheck `
    -Name "workerAgentDefinition" `
    -Passed $(if ($workerRuntime -ne "claude") { $true } else { $workerAgentOk }) `
    -Severity $(if ($workerRuntime -ne "claude") { "info" } else { "required" }) `
    -Detail $(if ($workerRuntime -ne "claude") { "Claude worker definition is not selected." } else { $workerAgentDetail })

$resolutionCache = if ($null -ne $state.PSObject.Properties["agentResolutionCache"]) { $state.agentResolutionCache } else { $null }
$currentClaudeVersion = if ($versionMatch.Success) { $versionMatch.Groups[1].Value } else { "" }
$cacheVersion = if ($null -ne $resolutionCache -and $null -ne $resolutionCache.PSObject.Properties["claudeVersion"]) {
    [string]$resolutionCache.claudeVersion
} else { "" }
$cacheSameVersion = [bool]$currentClaudeVersion -and $cacheVersion -eq $currentClaudeVersion
$cachedPreference = if ($null -ne $resolutionCache -and $null -ne $resolutionCache.PSObject.Properties["preferredResolution"]) {
    [string]$resolutionCache.preferredResolution
} else { "" }
$cachedOutcomes = if ($null -ne $resolutionCache -and $null -ne $resolutionCache.PSObject.Properties["outcomes"]) {
    $resolutionCache.outcomes
} else { $null }
$pluginOutcome = if ($null -ne $cachedOutcomes -and $null -ne $cachedOutcomes.PSObject.Properties["plugin"]) { [string]$cachedOutcomes.plugin } else { "" }
$inlineOutcome = if ($null -ne $cachedOutcomes -and $null -ne $cachedOutcomes.PSObject.Properties["inlineFallback"]) { [string]$cachedOutcomes.inlineFallback } else { "" }
$systemOutcome = if ($null -ne $cachedOutcomes -and $null -ne $cachedOutcomes.PSObject.Properties["systemPrompt"]) { [string]$cachedOutcomes.systemPrompt } else { "" }
$terminalFailures = @("failed", "unsupported")
$noWorkingResolution = (
    $cacheSameVersion -and
    -not $cachedPreference -and
    $pluginOutcome -in $terminalFailures -and
    $inlineOutcome -in $terminalFailures -and
    $systemOutcome -in $terminalFailures
)
$checkedAt = if ($null -ne $resolutionCache -and $null -ne $resolutionCache.PSObject.Properties["checkedAt"]) { [string]$resolutionCache.checkedAt } else { "unknown time" }
$resolutionDetail = if ($noWorkingResolution) {
    "no working resolution for Claude $currentClaudeVersion (plugin=$pluginOutcome, inline=$inlineOutcome, system-prompt=$systemOutcome); last checked $checkedAt"
} elseif ($cacheSameVersion -and $cachedPreference -eq "inline-fallback") {
    "legacy inline-fallback cache for Claude $currentClaudeVersion will migrate to additive system-prompt on the next launch"
} elseif ($cacheSameVersion -and $cachedPreference) {
    "$cachedPreference for Claude $currentClaudeVersion, checked $checkedAt"
} elseif ($cacheVersion -and -not $cacheSameVersion) {
    "cached result is for Claude $cacheVersion; Claude $currentClaudeVersion will probe plugin -> inline -> system-prompt"
} else {
    "not probed; the next worker launch will try plugin -> inline -> additive system-prompt file"
}
Add-DoctorCheck `
    -Name "workerAgentResolution" `
    -NeedsClaude:($workerRuntime -eq "claude") `
    -Passed $(if ($workerRuntime -ne "claude") { $true } else { $workerAgentOk -and $versionOk -and -not $noWorkingResolution }) `
    -Severity $(if ($workerRuntime -ne "claude") { "info" } else { "required" }) `
    -Detail $(if ($workerRuntime -ne "claude") { "Claude worker resolution is inactive; selected runtime is $workerRuntime." } else { $resolutionDetail })

if ($workerRuntime -ne 'claude') {
    Add-DoctorCheck -Name 'workerMcp' -Passed $true -Severity 'info' -Detail "applies to Claude workers; selected runtime is $workerRuntime"
} else {
    try {
        if ((Get-FactoryWorkerMcpMode $config) -ceq 'isolated') {
            if (-not $versionOk) { throw 'Cannot check MCP isolation without a supported Claude Code version.' }
            Assert-FactoryWorkerMcpIsolation -ClaudeCommand $ClaudeCommand -ClaudeVersion $currentClaudeVersion
            Add-DoctorCheck -Name 'workerMcp' -Passed $true -Detail 'isolated: new Claude workers load no MCP servers from the project, user configuration or plugins'
        } else {
            # Read the ref that new worktrees start from, not the open checkout.
            $mcpBase = "$(Get-FactoryNestedValue $config 'remote' 'origin')/$($config.developmentBranch)"
            $mcpEntry = Invoke-FactoryNativeProcess git @('-C', [string]$context.repositoryRoot, 'ls-tree', '--name-only', $mcpBase, '--', '.mcp.json')
            $mcpFile = if ($mcpEntry.exitCode -eq 0 -and $mcpEntry.stdout) {
                Invoke-FactoryNativeProcess git @('-C', [string]$context.repositoryRoot, 'show', "${mcpBase}:.mcp.json")
            } else { $mcpEntry }
            $mcpNotice = if ($mcpFile.exitCode -ne 0) { "could not read .mcp.json from $mcpBase; fetch the branch and run factory doctor again" }
                elseif ($mcpEntry.stdout) { Get-FactoryProjectMcpNotice $mcpFile.stdout }
            Add-DoctorCheck -Name 'workerMcp' -Passed (-not $mcpNotice) -Severity 'warning' -Detail $(if ($mcpNotice) { $mcpNotice } else { 'project: no servers in the committed .mcp.json' })
        }
    } catch {
        $isolated = (Get-FactoryNestedValue $config 'workerMcpMode') -ceq 'isolated'
        Add-DoctorCheck -Name 'workerMcp' -NeedsClaude:$isolated -Passed $false -Detail $_.Exception.Message
    }
}

$codexCapabilities = if ($workerRuntime -eq "codex") {
    Get-FactoryCodexCapabilities -CodexCommand $CodexCommand
} else {
    [pscustomobject]@{ supported = $true; version = ""; detail = "not selected" }
}
Add-DoctorCheck `
    -Name "codexWorkerRuntime" `
    -Passed ([bool]$codexCapabilities.supported) `
    -Severity $(if ($workerRuntime -eq "codex") { "required" } else { "info" }) `
    -Detail $(if ($workerRuntime -eq "codex") { "$([string]$codexCapabilities.version); $([string]$codexCapabilities.detail)" } else { "not selected" })

$manifestPath = if ($workerRuntime -eq "codex") {
    Join-Path $context.pluginRoot ".codex-plugin\plugin.json"
} else {
    Join-Path $context.pluginRoot ".claude-plugin\plugin.json"
}
$manifestOk = $false
$manifestDetail = "missing"
try {
    $manifest = Read-FactoryJson -Path $manifestPath
    $expectedManifestName = if ($workerRuntime -eq "codex") { "ai-factory-plugin" } else { "factory" }
    $manifestOk = [string]$manifest.name -eq $expectedManifestName
    $manifestDetail = "$($manifest.name) v$($manifest.version)"
} catch {
    $manifestDetail = $_.Exception.Message
}
Add-DoctorCheck -Name "pluginManifest" -Passed $manifestOk -Detail $manifestDetail

Add-DoctorCheck -Name "repositoryRoot" -Passed (Test-Path -LiteralPath $context.repositoryRoot) -Detail ([string]$context.repositoryRoot)
Add-DoctorCheck -Name "runtimePath" -Passed (Test-Path -LiteralPath $context.projectData) -Detail ([string]$context.projectData)
$runtimeInsidePlugin = (
    (Test-FactorySamePath -Left ([string]$context.runtimeHome) -Right ([string]$context.pluginRoot)) -or
    (Test-FactoryPathWithin -Path ([string]$context.runtimeHome) -Parent ([string]$context.pluginRoot))
)
Add-DoctorCheck `
    -Name "runtimePlacement" `
    -Passed (-not $runtimeInsidePlugin) `
    -Severity "warning" `
    -Detail $(if ($runtimeInsidePlugin) {
        "runtime is inside the plugin checkout and ignored by Git; 'git clean -x' can erase it. Run 'factory runtime' before cleanup or migration."
    } else {
        "runtime is outside the plugin checkout: $([string]$context.runtimeHome)"
    })
Add-DoctorCheck -Name "stateJson" -Passed ($null -ne $state.tasks) -Detail "v$($state.version), $(@($state.tasks).Count) task(s)"
. (Join-Path $PSScriptRoot 'autopilot-intake.ps1')
$boardIntakeNotice = Get-FactoryAutopilotNotice -Config $config
Add-DoctorCheck -Name 'boardIntake' -Passed (-not $boardIntakeNotice) -Severity 'warning' -Detail $(if ($boardIntakeNotice) { $boardIntakeNotice } elseif ([bool]$config.asana.enabled) { 'autopilot pickup on' } else { 'Asana off' })
$boardIntakeFailures = Get-FactoryAutopilotFailureNotice (Get-FactoryAutopilotFailures -ProjectData ([string]$context.projectData) -State $state)
Add-DoctorCheck -Name 'boardIntakeFailures' -Passed (-not $boardIntakeFailures) -Severity 'warning' -Detail $(if ($boardIntakeFailures) { $boardIntakeFailures } else { 'no failed pickups' })
$codingConcurrency = Get-FactoryCodingConcurrency -Config $config
$codingConcurrencySource = Get-FactoryCodingConcurrencySource -Config $config
Add-DoctorCheck -Name "configJson" -Passed ($codingConcurrency -ge 1 -and $workerRuntime -in @("claude", "codex", "google")) -Detail "v$($config.version), coding concurrency $codingConcurrency/$($config.maxConcurrency) via $codingConcurrencySource, fixed test lane 1, orchestrator=$($runtimeSelection.orchestrator), runtime=$workerRuntime"

Add-DoctorCheck -Name 'allowedProviders' -Passed $true -Detail ($config.allowedProviders -join ', ')
if ($workerRuntime -eq 'google') {
    try {
        . (Join-Path $PSScriptRoot 'google-worker.ps1')
        $workerSettings = Get-FactoryGoogleWorkerSettings $config
        $available = $null -ne (Get-Command gcloud -ErrorAction SilentlyContinue) -and
            (-not $config.googleWorker.nodeTests -or $null -ne (Get-Command node -ErrorAction SilentlyContinue))
        $workerDetail = "$($workerSettings.model), $($config.googleWorker.files.Count) explicit files, $($config.googleWorker.readRoots.Count) read roots, $($config.googleWorker.writeRoots.Count) write roots"
        $indexPort = Get-FactoryNestedValue $config.googleWorker 'phpStormPort' 0
        if ($indexPort) { $workerDetail += ", PhpStorm MCP on loopback port $indexPort with Git fallback" }
        if (Test-GoogleWorkerPhpUnit $config.googleWorker) {
            $unit = $config.googleWorker.phpUnit
            $php = Resolve-GoogleWorkerPhp $unit
            $runner = if ($unit.runner -ceq 'vendor/bin/pest') { 'Pest' } else { 'PHPUnit' }
            $timeout = Get-FactoryNestedValue $unit 'timeoutSeconds' 120
            $workerDetail += ", $runner $($unit.target) via $php ($timeout s per check)"
            $laravel = Get-FactoryNestedValue $config.googleWorker 'laravel'
            if (Get-FactoryNestedValue $laravel 'enabled' $false) {
                $workerDetail += ', Laravel with isolated PostgreSQL'
                if (Get-FactoryNestedValue $laravel 'pint' $false) { $workerDetail += ', Pint' }
                $level = Get-FactoryNestedValue $laravel 'phpStanLevel' -1
                if ($level -ge 0) { $workerDetail += ", PHPStan level $level" }
                foreach ($check in @(Get-FactoryNestedValue $laravel 'artisanChecks' @())) {
                    $workerDetail += ", artisan $check"
                }
            }
        }
        Add-DoctorCheck -Name 'googleWorker' -Passed $available -Detail "$workerDetail, local client check only"
    } catch { Add-DoctorCheck -Name 'googleWorker' -Passed $false -Detail $_.Exception.Message }
}
try {
    $route = Get-FactoryReviewRoute $config
    $reviewer = $route.reviewer
    $afterReview = $route.publication.Substring(0,1).ToUpperInvariant() + $route.publication.Substring(1)
    if ($reviewer) {
        $client = switch ($reviewer.runtime) {
            'google' { 'gcloud' }
            'claude' { $claudePath }
            'codex' { Resolve-FactoryCodexCommand -Config $config -ExplicitCommand $CodexCommand }
        }
        $isClaude = $reviewer.runtime -eq 'claude'
        $available = $isClaude -or $null -ne (Get-Command $client -ErrorAction SilentlyContinue)
        Add-DoctorCheck -Name 'reviewer' -NeedsClaude:$isClaude -Passed $available -Detail "$($reviewer.runtime)/$($reviewer.model) via $client. Local client $(if ($available) { 'found' } else { 'missing' }), provider access and model not verified. $afterReview"
    } else {
        Add-DoctorCheck -Name 'reviewer' -Passed $true -Severity 'info' -Detail "$($route.who) $afterReview To add a reviewer, set reviewer.runtime and reviewer.model with factory config edit."
    }
} catch { Add-DoctorCheck -Name 'reviewer' -Passed $false -Detail $_.Exception.Message }
$delivery = try { Get-FactoryPublicationMode $config } catch { '' }
$publicationReadiness = try { Get-FactoryPublicationReadiness -Config $config -State $state -RepositoryRoot ([string]$context.repositoryRoot) }
    catch { [pscustomobject]@{ ready = $false; blockers = @($_.Exception.Message) } }
$publicationDetail = if ([bool]$publicationReadiness.ready) {
    $remoteName = if ([string]$config.remote) { [string]$config.remote } else { "origin" }
    if ($delivery -eq 'local') {
        "local review only on $remoteName/$($config.developmentBranch), no push"
    } elseif ($delivery -in @('pr','pr-only')) {
        "GitHub $delivery to $remoteName/$($config.developmentBranch), CI on the PR"
    } elseif ([bool]$publicationReadiness.developmentOnly) {
        "development-only: ready for $remoteName/$($config.developmentBranch); $(@($publicationReadiness.integrationTestCommands).Count) integration check(s); production disabled"
    } else {
        "ready for $remoteName/$($config.developmentBranch) -> $remoteName/$($config.productionBranch); $(@($publicationReadiness.integrationTestCommands).Count) integration and $(@($publicationReadiness.releaseTestCommands).Count) release check(s)"
    }
} else {
    "not ready: $(@($publicationReadiness.blockers) -join '; '); run 'factory config edit'"
}
Add-DoctorCheck `
    -Name "publicationPipeline" `
    -Passed ([bool]$publicationReadiness.ready) `
    -Severity "warning" `
    -Detail $publicationDetail

$profile = try { Get-FactoryProjectProfile $config } catch {
    Add-DoctorCheck -Name 'projectProfile' -Passed $false -Detail $_.Exception.Message
    $null
}
if ($profile) {
    Add-DoctorCheck -Name 'projectProfile' -Passed $true -Severity 'info' -Detail "$($profile.stack), verification $($profile.verification), dependencies $($profile.dependencies)$(if ($profile.verification -eq 'ci' -and $profile.dependencies -eq 'auto') { " (installed for Git hooks, install scripts $(if (Get-FactoryNestedValue $profile 'installScripts' $false) { 'on' } else { 'off' }), no local project tests)" }), $($profile.checks.Count) project check(s)"
    if ($delivery -in @('pr','pr-only')) {
        Add-DoctorCheck -Name 'githubCli' -Passed ($null -ne (Get-Command gh -ErrorAction SilentlyContinue)) -Detail 'GitHub PR delivery requires an authenticated gh client.'
    }
}
$hookTargets = [ordered]@{}
if ($delivery -in @('pr','pr-only')) { $hookTargets['prePushHook'] = [string]$context.repositoryRoot }
else { Add-DoctorCheck -Name 'prePushHook' -Passed $true -Severity 'info' -Detail 'checked only for PR delivery' }
foreach ($hookTask in @($state.tasks)) {
    # Only an existing worktree shows what the push will find.
    $hookWorktree = [string](Get-FactoryNestedValue $hookTask 'worktree')
    if ((Get-FactoryNestedValue $hookTask 'status') -in @('starting','planning','running','blocked','failed','awaiting-review') -and
        (Get-FactoryPublicationMode $null $hookTask) -in @('pr','pr-only') -and $hookWorktree -and [IO.Directory]::Exists($hookWorktree) -and
        (Test-FactoryPathInsideRoot $hookWorktree ([string]$context.worktreeRoot))) { $hookTargets["prePushHook:$($hookTask.id)"] = $hookWorktree }
}
foreach ($hookName in $hookTargets.Keys) {
    $hookCheck = Get-FactoryPrePushHook -Checkout $hookTargets[$hookName] -RepositoryRoot ([string]$context.repositoryRoot) -Config $config `
        -Scope $(if ($hookName -ceq 'prePushHook') { 'repository' } else { 'worker' })
    Add-DoctorCheck -Name $hookName -Passed ($hookCheck.status -in @('none','found')) -Severity 'warning' -Detail $hookCheck.detail
}
if (-not $profile -or $profile.dependencies -ne 'none') {
    $installVariables = @()
    $installFailure = ''
    try { $installVariables = @(Get-FactoryInstallVariables $config) } catch { $installFailure = $_.Exception.Message }
    $installDetail = if ($installFailure) { $installFailure } elseif ($installVariables.Count) {
        "Composer and npm also receive: $(@($installVariables | ForEach-Object { if ([Environment]::GetEnvironmentVariable($_)) { $_ } else { "$_ (not set here)" } }) -join ', ')"
    } else { "Composer and npm receive a fixed list of variables. If an install needs another one, such as NPM_TOKEN, add its name to installEnvironment with 'factory config edit'." }
    Add-DoctorCheck -Name 'installEnvironment' -Passed (-not $installFailure) -Severity $(if ($installFailure) { 'required' } else { 'info' }) -Detail $installDetail
}
$databaseIsolationSettings = $null
try {
    $databaseIsolationSettings = Get-FactoryTestDatabaseSettings -Config $config -RepositoryRoot ([string]$context.repositoryRoot)
    if ($null -eq $databaseIsolationSettings) {
        Add-DoctorCheck -Name "testDatabaseIsolation" -Passed $true -Severity "info" -Detail "disabled"
    } else {
        $roleCheck = Invoke-FactoryPostgresMaintenance `
            -Settings $databaseIsolationSettings `
            -Sql "SELECT CASE WHEN rolcreatedb THEN 1 ELSE 0 END FROM pg_roles WHERE rolname = current_user"
        $versionCheck = Invoke-FactoryPostgresMaintenance -Settings $databaseIsolationSettings -Sql "SHOW server_version_num"
        $canCreate = ([string]$roleCheck.stdout).Trim() -eq "1"
        $serverVersion = 0
        [void][int]::TryParse(([string]$versionCheck.stdout).Trim(), [ref]$serverVersion)
        Add-DoctorCheck `
            -Name "testDatabaseIsolation" `
            -Passed ($canCreate -and $serverVersion -ge 130000) `
            -Detail "PostgreSQL server_version_num=$serverVersion; CREATEDB=$canCreate; prefix=$($databaseIsolationSettings.databasePrefix); separate maintenance file=$($databaseIsolationSettings.maintenanceEnvironmentPath -cne $databaseIsolationSettings.connectionEnvironmentPath)"
    }
} catch {
    Add-DoctorCheck -Name "testDatabaseIsolation" -Passed $false -Detail $_.Exception.Message
}

if ($null -eq $databaseIsolationSettings) {
    Add-DoctorCheck -Name "orphanedWorkerTestDatabases" -Passed $true -Severity "info" -Detail "isolation disabled"
} else {
    try {
        $orphans = @(Get-FactoryOrphanedWorkerTestDatabases -Settings $databaseIsolationSettings -Tasks @($state.tasks))
        $oldest = if ($orphans.Count -gt 0) { $orphans[0] } else { "none" }
        $detail = if ($orphans.Count -eq 0) { "0 orphaned worker test databases" } else {
            "$($orphans.Count) orphaned worker test databases; oldest catalog entry: $oldest. After review, remove each with: psql -d $([string]$databaseIsolationSettings.maintenanceDatabase) -c 'DROP DATABASE <name> WITH (FORCE)'"
        }
        Add-DoctorCheck -Name "orphanedWorkerTestDatabases" -Passed ($orphans.Count -eq 0) -Severity "warning" -Detail $detail
    } catch {
        Add-DoctorCheck -Name "orphanedWorkerTestDatabases" -Passed $false -Severity "warning" -Detail $_.Exception.Message
    }
}

$testLeaseCheck = Invoke-FactoryNativeProcess -Command "pwsh" -Arguments @(
    "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "test-lease.ps1"),
    "-Action", "status", "-Repository", [string]$context.repositoryRoot
)
if ([int]$testLeaseCheck.exitCode -eq 0) {
    $testLeaseInfo = ([string]$testLeaseCheck.stdout).Trim() | ConvertFrom-Json -DateKind String
    $leaseHolder = Get-FactoryNestedValue -Target $testLeaseInfo -Name "holder"
    $lastReclaim = Get-FactoryNestedValue -Target $testLeaseInfo -Name "lastReclaim"
    $heartbeatUnreadable = $null -ne $leaseHolder -and -not [bool](Get-FactoryNestedValue -Target $testLeaseInfo -Name "heartbeatReadable" -Default $true)
    $heartbeatStalled = [bool](Get-FactoryNestedValue -Target $testLeaseInfo -Name "heartbeatStalled" -Default $false)
    $heartbeatMissing = (
        $null -ne $leaseHolder -and
        [bool](Get-FactoryNestedValue -Target $testLeaseInfo -Name "holderProcessAlive" -Default $false) -and
        -not [bool](Get-FactoryNestedValue -Target $testLeaseInfo -Name "heartbeatPidAlive" -Default $false)
    )
    $leaseDetail = if ($heartbeatUnreadable) {
        "$([string]$testLeaseInfo.heartbeatWarning) Run 'factory doctor' after repairing '$([string]$testLeaseInfo.path)'; heartbeat log $([string]$testLeaseInfo.heartbeatLogPath)"
    } elseif ($heartbeatStalled) {
        "heartbeat has not advanced for live holder '$([string]$leaseHolder.taskId)'/$([string]$leaseHolder.phase); log $([string]$testLeaseInfo.heartbeatLogPath)"
    } elseif ($heartbeatMissing) {
        "heartbeat process is not alive for live holder '$([string]$leaseHolder.taskId)'/$([string]$leaseHolder.phase); log $([string]$testLeaseInfo.heartbeatLogPath)"
    } elseif ([bool]$testLeaseInfo.stale) {
        "stale $([string]$leaseHolder.phase) lease for '$([string]$leaseHolder.taskId)', heartbeat $([string]$leaseHolder.heartbeatAt); run test-lease.ps1 -Action reclaim"
    } elseif ($null -ne $leaseHolder) {
        "held by '$([string]$leaseHolder.taskId)' for $([string]$leaseHolder.phase); $(@($testLeaseInfo.queue).Count) queued"
    } elseif ($null -ne $lastReclaim) {
        "free; last reclaimed '$([string]$lastReclaim.taskId)'/$([string]$lastReclaim.phase) at $([string]$lastReclaim.reclaimedAt); log $([string]$testLeaseInfo.reclaimLogPath)"
    } else {
        "free; $(@($testLeaseInfo.queue).Count) queued; TTL $([int]$testLeaseInfo.ttlSeconds)s"
    }
    $leaseHealthy = -not ([bool]$testLeaseInfo.stale -or $heartbeatUnreadable -or $heartbeatStalled -or $heartbeatMissing)
    Add-DoctorCheck -Name "testLaneLease" -Passed $leaseHealthy -Severity "warning" -Detail $leaseDetail
} else {
    Add-DoctorCheck -Name "testLaneLease" -Passed $false -Severity "warning" -Detail ([string]$testLeaseCheck.output)
}

$remote = if ([string]$config.remote) { [string]$config.remote } else { "origin" }
$remoteUrl = (& git -C $context.repositoryRoot remote get-url $remote 2>$null | Out-String).Trim()
Add-DoctorCheck -Name "gitRemote" -Passed ($LASTEXITCODE -eq 0 -and [bool]$remoteUrl) -Detail $(if ($remoteUrl) { "$remote = $remoteUrl" } else { "Missing remote '$remote'" })

foreach ($branchName in @([string]$config.developmentBranch, [string]$config.productionBranch)) {
    if (-not $branchName) { continue }
    & git -C $context.repositoryRoot rev-parse --verify "$remote/$branchName^{commit}" *> $null
    Add-DoctorCheck -Name "remoteBranch:$branchName" -Passed ($LASTEXITCODE -eq 0) -Detail "$remote/$branchName"
}

$registeredFactoryWorktrees = New-Object System.Collections.Generic.List[string]
foreach ($line in @(& git -C $context.repositoryRoot worktree list --porcelain 2>$null)) {
    if ($line -like "worktree *") {
        $path = [IO.Path]::GetFullPath($line.Substring(9))
        if ($path.StartsWith([IO.Path]::GetFullPath([string]$context.worktreeRoot), [StringComparison]::OrdinalIgnoreCase)) {
            $registeredFactoryWorktrees.Add($path)
        }
    }
}
Add-DoctorCheck -Name "worktreeRegistry" -Passed $true -Severity "info" -Detail "$($registeredFactoryWorktrees.Count) factory worktree(s)"

$blockedWorkerTasks = @(
    @($state.tasks) | Where-Object {
        $taskStatus = [string](Get-FactoryNestedValue -Target $_ -Name "status" -Default "")
        $session = Get-FactoryNestedValue -Target $_ -Name "backgroundSession"
        $sessionState = [string](Get-FactoryNestedValue -Target $session -Name "state" -Default "")
        $sessionState -eq "blocked" -and $taskStatus -in @("starting", "planning", "running", "blocked")
    }
)
$blockedWorkerDetail = if ($blockedWorkerTasks.Count -eq 0) {
    "none"
} else {
    @($blockedWorkerTasks | ForEach-Object {
        $session = Get-FactoryNestedValue -Target $_ -Name "backgroundSession"
        $blockedAt = Get-FactoryNestedValue -Target $session -Name "blockedAt"
        $parsedBlockedAt = ConvertFrom-FactoryRoundtripTimestamp -Value $blockedAt
        $age = if ([bool]$parsedBlockedAt.success) {
            [Math]::Max(0, [int]([DateTime]::UtcNow - ([DateTime]$parsedBlockedAt.value)).TotalMinutes)
        } else { 0 }
        $reason = [string](Get-FactoryNestedValue -Target $session -Name "blockedReason" -Default "reason unavailable")
        "'$([string]$_.id)' ${age}m: $reason"
    }) -join "; "
}
Add-DoctorCheck -Name "blockedWorkerSessions" -Passed ($blockedWorkerTasks.Count -eq 0) -Severity "warning" -Detail $blockedWorkerDetail

try {
    $isolatedSetup = Get-FactoryIsolatedTestSetupSettings -Config $config
    Add-DoctorCheck `
        -Name "isolatedTestSetup" `
        -Passed $true `
        -Severity "info" `
        -Detail $(if ($null -eq $isolatedSetup) { "disabled" } else { "enabled: $([string]$isolatedSetup.command); candidate attestation required" })
} catch {
    Add-DoctorCheck -Name "isolatedTestSetup" -Passed $false -Severity "required" -Detail $_.Exception.Message
}

$safeProjectKey = ([string]$context.projectKey) -replace '[^A-Za-z0-9_.-]', '-'
$sessionMutex = New-Object System.Threading.Mutex($false, "Local\ClaudeFactorySession-$safeProjectKey")
$factorySessionActive = $false
try {
    try {
        $acquired = $sessionMutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $acquired = $true
    }
    if ($acquired) {
        $sessionMutex.ReleaseMutex()
    } else {
        $factorySessionActive = $true
    }
} finally {
    $sessionMutex.Dispose()
}
Add-DoctorCheck -Name "factorySessionLock" -Passed $true -Severity "info" -Detail $(if ($factorySessionActive) { "active" } else { "not active" })

$agentViewOk = $workerRuntime -ne "claude"
$agentRows = $null
$agentViewDetail = if ($workerRuntime -ne "claude") { "not used by the $workerRuntime runtime" } else { "unavailable" }
if ($claudeFailure) {
    # Later calls would wait for the same unresponsive client without a limit.
    $agentRows = @()
} elseif ($workerRuntime -eq "claude") {
    $agentRows = @()
    try {
        $agentRows = @(Get-FactoryClaudeAgentRows -ClaudeCommand $ClaudeCommand)
        $agentViewOk = $true
        $agentViewDetail = "$($agentRows.Count) known background session(s)"
    } catch {
        $agentViewDetail = $_.Exception.Message
    }
}
Add-DoctorCheck -Name "agentView" -NeedsClaude:($workerRuntime -eq "claude") -Passed $agentViewOk -Severity $(if ($workerRuntime -ne "claude") { "info" } else { "required" }) -Detail $agentViewDetail
$claudeRemote = Get-FactoryClaudeRemoteControlStatus -Context $context -Config $config -ClaudeCommand $ClaudeCommand -AgentRows $agentRows
if ($null -ne $claudeRemote) {
    Add-DoctorCheck -Name 'claudeRemoteControl' -NeedsClaude -Severity 'warning' -Passed ($claudeRemote.processState -eq 'running' -and $claudeRemote.url) `
        -Detail ((Format-FactoryClaudeRemoteControl $claudeRemote) -join ' ')
}

$connectorCommand = if ($workerRuntime -eq "codex") { $CodexCommand } else { $ClaudeCommand }
$mcpText = if ($workerRuntime -eq 'google' -or ($workerRuntime -eq 'claude' -and $claudeFailure)) { '' } else {
    # Claude's list runs a health check that can start configured servers. Keep
    # the repository's own servers out of it by listing from an empty folder.
    $mcpDirectory = $null
    try {
        if ($workerRuntime -eq 'claude') { $mcpDirectory = [IO.Directory]::CreateTempSubdirectory('factory-doctor-').FullName }
        $mcpResult = Invoke-FactoryNativeProcess -Command $connectorCommand -Claude:($workerRuntime -eq 'claude') -Arguments @("mcp", "list") -WorkingDirectory ([string]$mcpDirectory)
        ([string]$mcpResult.output).Trim()
    } catch { $_.Exception.Message } finally {
        if ($mcpDirectory) { try { [IO.Directory]::Delete($mcpDirectory, $true) } catch { } }
    }
}
$asanaMentioned = $mcpText -match '(?i)\basana\b'
Add-DoctorCheck `
    -Name "asanaConnector" `
    -NeedsClaude:($workerRuntime -eq "claude") `
    -Passed $(if ($workerRuntime -ne "claude") { $true } else { $asanaMentioned }) `
    -Severity $(if ($workerRuntime -ne "claude") { "info" } else { "warning" }) `
    -Detail $(if ($asanaMentioned) {
        "Asana appears in the selected runtime's MCP configuration."
    } elseif ($workerRuntime -ne "claude") {
        "not connected; optional for local tasks created with factory new"
    } else {
        "Asana was not found in 'claude mcp list' outside the repository; confirm it inside the factory session with /mcp."
    })

$schedulerCheck = Invoke-FactoryNativeProcess -Command "pwsh" -Arguments @(
    "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "factory-scheduler.ps1"),
    "-Action", "status", "-Repository", [string]$context.repositoryRoot,
    "-ClaudeCommand", $ClaudeCommand, "-RuntimeHome", [string]$context.runtimeHome
)
$schedulerCommandPassed = [int]$schedulerCheck.exitCode -eq 0
$schedulerInfo = $null
$schedulerDetail = if ($schedulerCommandPassed) {
    $schedulerInfo = [string]$schedulerCheck.stdout | ConvertFrom-Json -DateKind String
    if ([string]$schedulerInfo.status -eq "busy") {
        "native PID $($schedulerInfo.pid), busy $($schedulerInfo.activity) task '$($schedulerInfo.activityTaskId)' since $($schedulerInfo.activitySince), heartbeat $($schedulerInfo.heartbeatAt)"
    } elseif ([string]$schedulerInfo.status -eq "failed") {
        "native scheduler failed: $($schedulerInfo.lastError); stderr $($schedulerInfo.stderrPath)"
    } elseif ([bool]$schedulerInfo.running) {
        "native PID $($schedulerInfo.pid), heartbeat $($schedulerInfo.heartbeatAt), logs $($schedulerInfo.stdoutPath) and $($schedulerInfo.stderrPath)"
    } else {
        "native scheduler stopped; last exit '$($schedulerInfo.lastExitReason)', logs $($schedulerInfo.stdoutPath) and $($schedulerInfo.stderrPath)"
    }
} else {
    ([string]$schedulerCheck.output -replace '[\r\n\t]+', ' ').Trim()
}
$schedulerPassed = $schedulerCommandPassed -and (
    $null -eq $schedulerInfo -or
    ([string]$schedulerInfo.status -ne "failed" -and -not [bool](Get-FactoryNestedValue -Target $schedulerInfo -Name "actionRequired" -Default $false))
)
Add-DoctorCheck -Name "scheduler" -Passed $schedulerPassed -Severity "warning" -Detail $schedulerDetail

$nativeRunnableTasks = @($state.tasks | Where-Object {
    [string](Get-FactoryNestedValue -Target $_ -Name "status" -Default "") -in @("queued", "approved", "pr-checks")
})
$nativeRunnableDetail = if ($nativeRunnableTasks.Count -eq 0) {
    "none"
} else {
    @($nativeRunnableTasks | ForEach-Object { "'$([string]$_.id)'/$([string]$_.status)" }) -join "; "
}
Add-DoctorCheck -Name "runnableNativeWork" -Passed $true -Severity "info" -Detail "$($nativeRunnableTasks.Count): $nativeRunnableDetail"

$claudeHealth = Get-FactoryClaudeAttentionHealth -Context $context -Config $config
if ($claudeHealth.enabled) {
    $consumerDetail = if ($claudeHealth.needsAction) { $claudeHealth.reason }
        elseif ($claudeHealth.alive) { $claudeHealth.consumer | ConvertTo-Json -EscapeHandling EscapeHtml -Compress }
        else { "No live consumer. Start/restart the Claude orchestrator to re-arm delivery." }
    Add-DoctorCheck -Name "claudeAttentionConsumer" -Passed (-not $claudeHealth.needsAction) -Severity "warning" -Detail $consumerDetail
}

$attentionEvents = @(Get-FactoryOperatorActionEvents -State $state -Config $config -Context $context)
$aiActions = @($attentionEvents | Where-Object { [bool](Get-FactoryNestedValue -Target $_ -Name "aiActionable" -Default $false) })
$humanDecisions = @($attentionEvents | Where-Object { [bool](Get-FactoryNestedValue -Target $_ -Name "humanDecision" -Default $false) })
$aiDetail = if ($aiActions.Count -eq 0) { "none" } else {
    @($aiActions | ForEach-Object { "'$([string]$_.taskId)'/$([string]$_.kind): $([string]$_.reason)" }) -join "; "
}
$humanDetail = if ($humanDecisions.Count -eq 0) { "none" } else {
    @($humanDecisions | ForEach-Object { "'$([string]$_.taskId)'/$([string]$_.kind): $([string]$_.reason)" }) -join "; "
}
Add-DoctorCheck -Name "aiActionsWaiting" -Passed ($aiActions.Count -eq 0) -Severity "warning" -Detail "$($aiActions.Count): $aiDetail"
Add-DoctorCheck -Name "humanDecisionsWaiting" -Passed ($humanDecisions.Count -eq 0) -Severity "warning" -Detail "$($humanDecisions.Count): $humanDetail"

$blockedTasks = @($state.tasks | Where-Object { [string](Get-FactoryNestedValue -Target $_ -Name "status" -Default "") -eq "blocked" })
$blockedTaskDetail = if ($blockedTasks.Count -eq 0) { "none" } else {
    @($blockedTasks | ForEach-Object {
        $reason = [string](Get-FactoryNestedValue -Target $_ -Name "error" -Default (
            Get-FactoryNestedValue -Target $_ -Name "holdReason" -Default "reason unavailable"
        ))
        "'$([string]$_.id)': $reason"
    }) -join "; "
}
Add-DoctorCheck -Name "blockedTasks" -Passed ($blockedTasks.Count -eq 0) -Severity "warning" -Detail "$($blockedTasks.Count): $blockedTaskDetail"

$requiredFailures = @($checks | Where-Object { $_.severity -eq "required" -and -not $_.passed })
$warnings = @($checks | Where-Object { $_.severity -eq "warning" -and -not $_.passed })
[ordered]@{
    healthy = ($requiredFailures.Count -eq 0)
    projectKey = [string]$context.projectKey
    repository = [string]$context.repositoryRoot
    requiredFailures = $requiredFailures.Count
    warnings = $warnings.Count
    checks = @($checks | ForEach-Object { $_ })
} | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30
