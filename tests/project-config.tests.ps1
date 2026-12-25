#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')

function Assert-Config([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)
$root = Join-Path $tempBase ('factory-config-test-' + [Guid]::NewGuid().ToString('N'))
$path = Join-Path $root 'projects/example/config.json'
try {
    New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
    [IO.File]::WriteAllText($path, @'
{"version":8,"repo":"example","concurrency":3,"pollCron":"*/2 * * * *","productionBranch":"main","orchestrator":{"name":"old","attentionBridge":false},"launcher":{"configPaths":null,"epicGids":null},"publication":{"mode":"direct"},"metricsReporterNames":null,"repos":{"unrelated":{"securityCommand":"composer security"},"example":{"securityCommand":null}}}
'@, [Text.UTF8Encoding]::new($false))

    $expanded = Read-FactoryJson -Path $path
    Assert-Config ($expanded.codingConcurrency -eq 3) 'The legacy concurrency value was lost.'
    Assert-Config ($expanded.preview.enabled -and $expanded.orchestrator.attentionBridge -eq $false) 'Nested defaults or overrides were lost.'
    Assert-Config ($expanded.publication.developmentChecks -is [Array] -and @($expanded.publication.developmentChecks).Count -eq 0) 'An empty default array became null.'
    Assert-Config ($expanded.publication.developmentPostMergeChecks -is [Array] -and @($expanded.publication.developmentPostMergeChecks).Count -eq 0) 'An empty post-merge check array became null.'
    Assert-Config ($expanded.publication.testResultArtifacts -is [Array] -and -not @($expanded.publication.testResultArtifacts).Count) 'Test result artifacts are not off by default.'
    Assert-Config ($expanded.metricsReporterNames -is [Array]) 'A null legacy list was not normalized.'

    Assert-Config ((Get-FactoryPublicationMode $expanded) -eq 'direct' -and $expanded.developmentBranch -eq 'develop') 'Legacy branch or delivery default changed.'
    Assert-Config ($expanded.preview.enabled -and $expanded.ide.phpstormWorktreeProject -and '.env' -in $expanded.copyIgnoredFiles) 'Legacy setup changed.'
    Assert-Config ((Get-FactoryPublicationMode $expanded ([pscustomobject]@{publicationMode='pr'})) -eq 'pr') 'Existing PR task changed mode.'
    Assert-Config ((Get-FactoryPublicationMode $expanded ([pscustomobject]@{})) -eq 'direct') 'An old task without a mode was rerouted.'
    $compact = Get-FactoryProjectConfigOverrides -Config $expanded
    Assert-Config ($null -eq $compact.PSObject.Properties['concurrency'] -and $null -eq $compact.PSObject.Properties['pollCron']) 'Deprecated keys survived compaction.'
    Assert-Config ($null -eq $compact.PSObject.Properties['preview'] -and $null -eq $compact.PSObject.Properties['metricsReporterNames']) 'Default values survived compaction.'
    Assert-Config ($null -eq $compact.PSObject.Properties['repos']) 'Inert security profiles survived compaction.'
    Assert-Config ($compact.orchestrator.name -eq 'old' -and $null -eq $compact.PSObject.Properties['launcher']) 'The orchestrator alias was lost or ignored launcher keys survived.'
    Assert-Config ($compact.codingConcurrency -eq 3 -and $compact.orchestrator.attentionBridge -eq $false) 'Custom values were removed.'

    Write-FactoryJsonAtomic -Path $path -Value $expanded
    $saved = [IO.File]::ReadAllText($path) | ConvertFrom-Json -DateKind String
    Assert-Config (@($saved.PSObject.Properties).Count -lt 12) 'The on-disk config was not compacted.'
    Assert-Config ($saved.publication.mode -eq 'direct' -and $saved.productionMode -eq 'merge-develop') 'Production policy was not explicit.'
    $loaded = Read-FactoryJson -Path $path
    Assert-Config ($loaded.codingConcurrency -eq 3 -and $loaded.preview.enabled) 'Compact config did not expand correctly.'

    # Installation is a separate choice from CI-only verification and survives compaction.
    $loaded.publication.mode = 'pr-only'
    Set-FactoryProperty $loaded 'projectProfile' ([pscustomobject]@{version=1;stack='wordpress';verification='ci';dependencies='auto';installScripts=$true;checks=@()})
    Write-FactoryJsonAtomic $path $loaded
    $loaded = Read-FactoryJson $path
    $profile = Get-FactoryProjectProfile $loaded
    Assert-Config ($profile.verification -eq 'ci' -and $profile.dependencies -eq 'auto' -and $profile.installScripts -eq $true -and $profile.checks -is [array]) 'Compaction changed the CI installation policy.'
    foreach ($change in @{checks=@('composer test')}, @{dependencies='install'}, @{installScripts='false'}) {
        $broken = $loaded | ConvertTo-Json -Depth 100 | ConvertFrom-Json
        foreach ($name in $change.Keys) { $broken.projectProfile.$name = $change[$name] }
        $refused = $false
        try { $null = Get-FactoryProjectProfile $broken } catch { $refused = $true }
        Assert-Config $refused "Accepted an invalid CI profile: $($change.Keys)"
    }

    # Further variables for an installation are named one by one. Factory keeps its own.
    Assert-Config ($loaded.installEnvironment -is [array] -and -not $loaded.installEnvironment.Count) 'An installation receives further variables by default.'
    $loaded.installEnvironment = @('NPM_TOKEN')
    Write-FactoryJsonAtomic $path $loaded
    $loaded = Read-FactoryJson $path
    Assert-Config ((@(Get-FactoryInstallVariables $loaded) -join ',') -ceq 'NPM_TOKEN') 'Compaction changed the installation variables.'
    foreach ($name in 'npm_config_//example.test/:_authToken', 'COMPOSER_AUTH', 'SSH_AUTH_SOCK', 'PUPPETEER_SKIP_DOWNLOAD') {
        Assert-Config (@(Get-FactoryInstallVariables ([pscustomobject]@{installEnvironment=@($name)}))[0] -ceq $name) "Refused the variable '$name'."
    }
    foreach ($value in @('npm_config_prefix'), @('NPM_CONFIG_NODE-OPTIONS'), @('node_options'), @('npm_config_ignore_scripts'), @('npm_config_ignore-scripts'), @('npm_config_allow_git'),
        @('npm_config_script_shell'), @('npm_config_git'), @('NoDefaultCurrentDirectoryInExePath'), @('Path'), @('COMPOSER'), @('COMPOSER_VENDOR_DIR'), @('COMPOSER_BIN_DIR'),
        @('COREPACK_ENV_FILE'), @('NPM_TOKEN', 'PATH'), @('A=sentinel-secret'), @('npm_config_*'), @(' PATH'), @(''), @(1), 'NPM_TOKEN', $null) {
        $failure = try { $null = @(Get-FactoryInstallVariables ([pscustomobject]@{installEnvironment=$value})); '' } catch { $_.Exception.Message }
        Assert-Config ($failure -match 'Invalid installEnvironment' -and $failure -notmatch 'sentinel-secret') "Accepted the installation variables '$value'. $failure"
    }

    . (Join-Path $PluginRoot 'scripts/factory-incidents.ps1')
    $report = [pscustomobject]@{projects=@('example')}
    Assert-Config (Test-FactoryIncidentCodexAllowed $root $report) 'Legacy incident provider selection changed.'
    $loaded.allowedProviders = @('google')
    Write-FactoryJsonAtomic $path $loaded
    $restricted = Read-FactoryJson $path
    Assert-Config ($restricted.allowedProviders -is [array] -and ($restricted.allowedProviders -join ',') -ceq 'google') 'Config compaction dropped the project provider policy.'
    Assert-Config (-not (Test-FactoryIncidentCodexAllowed $root $report)) 'An old incident could still send data to a forbidden provider.'

    $repository = Join-Path $root 'fresh-repository'
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git -C $repository init -q
    if ($LASTEXITCODE -ne 0) { throw 'Could not create the project-context fixture repository.' }
    & {
        . (Join-Path $PluginRoot 'scripts/google-worker.ps1')
        $fixture = Join-Path $repository 'allowed.txt'
        [IO.File]::WriteAllText($fixture,'approved input')
        $refused = $false
        try { $null = Get-GoogleWorkerFiles $repository @('allowed.txt') }
        catch { $refused = $_.Exception.Message -like '*regular tracked files*' }
        Assert-Config $refused 'The Google worker accepted an untracked input.'
        & git -C $repository add allowed.txt
        $files = Get-GoogleWorkerFiles $repository @('allowed.txt','new.txt')
        Assert-Config ($files['allowed.txt'] -ceq 'approved input' -and $files.Contains('new.txt') -and $null -eq $files['new.txt']) 'Incorrect file selection.'
        [IO.File]::AppendAllText((Join-Path $repository '.git/info/exclude'),[Environment]::NewLine + 'ignored.txt' + [Environment]::NewLine)
        $refused = $false
        try { $null = Get-GoogleWorkerFiles $repository @('ignored.txt') }
        catch { $refused = $_.Exception.Message -like '*ignored path*' }
        Assert-Config $refused 'The Google worker accepted an ignored output.'
    }
    $previousHome = $env:CLAUDE_FACTORY_HOME
    try {
        $env:CLAUDE_FACTORY_HOME = Join-Path $root 'runtime'
        $context = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize |
            ConvertFrom-Json -DateKind String
        if ($LASTEXITCODE -ne 0) { throw 'Project context initialization failed.' }
        $initialText = [IO.File]::ReadAllText([string]$context.configPath)
        $initialConfig = $initialText | ConvertFrom-Json -DateKind String
        Assert-Config (@($initialConfig.PSObject.Properties).Count -eq 2 -and $initialConfig.repo -eq 'fresh-repository') 'A fresh project config contains default padding.'
        $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize
        if ($LASTEXITCODE -ne 0) { throw 'Project context repeat initialization failed.' }
        Assert-Config ([IO.File]::ReadAllText([string]$context.configPath) -ceq $initialText) 'Repeat initialization changed the compact config.'
        $originalState = [IO.File]::ReadAllBytes($context.statePath)
        $output = & pwsh -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') init --mode pr-only --ci-only --yes -Repository $repository
        Assert-Config ($LASTEXITCODE -eq 0 -and $output -match 'Existing Factory unchanged') 'Setup did not recognize the legacy project.'
        Assert-Config ([IO.File]::ReadAllText($context.configPath) -ceq $initialText) 'Setup rewrote legacy settings.'
        Assert-Config ([Linq.Enumerable]::SequenceEqual($originalState,[IO.File]::ReadAllBytes($context.statePath))) 'Setup rewrote the legacy queue.'

        $bad = Read-FactoryJson -Path ([string]$context.configPath)
        $bad.testLease.ttlMinutes = 1441
        Write-FactoryJsonAtomic -Path ([string]$context.configPath) -Value $bad
        $rejected = $false
        try {
            $null = & (Join-Path $PluginRoot 'scripts/test-lease.ps1') -Action status -Repository $repository -ProjectContext $context
        } catch {
            $rejected = $_.Exception.Message -like '*testLease.ttlMinutes*'
        }
        Assert-Config $rejected 'An excessive test lease TTL was accepted.'
    } finally {
        $env:CLAUDE_FACTORY_HOME = $previousHome
    }
} finally {
    $resolved = [IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith($tempBase + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $resolved) -like 'factory-config-test-*' -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
Write-Output 'Project config compaction checks passed.'
