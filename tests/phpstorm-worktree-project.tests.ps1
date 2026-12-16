#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/phpstorm-worktree-project.ps1')
. (Join-Path $PluginRoot 'scripts/worker-launch.ps1')

function Assert-PhpStormFixture([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)
$root = Join-Path $tempBase ('factory-phpstorm-test-' + [Guid]::NewGuid().ToString('N'))
$container = Join-Path $root '.claude-factory-worktrees'
$worktree = Join-Path $container 'sample-project/worker-sample-a1'
$script:launches = [Collections.Generic.List[object]]::new()
$script:windows = @()
$script:logs = [Collections.Generic.List[string]]::new()
$processLookup = { [pscustomobject]@{ Id = 42; Path = 'C:\Program Files\JetBrains\PhpStorm\bin\phpstorm64.exe' } }
$windowLookup = { param($ids) Assert-PhpStormFixture ($ids.Count -eq 1 -and $ids[0] -eq 42) 'Wrong PhpStorm process was inspected.'; $script:windows }
$launcher = { param($path, $project) $script:launches.Add([pscustomobject]@{ path = $path; project = $project }) }
$logger = { param($line) $script:logs.Add($line) }

try {
    New-Item -ItemType Directory -Path $worktree -Force | Out-Null
    $defaults = [IO.File]::ReadAllText((Join-Path $PluginRoot 'config.default.json')) | ConvertFrom-Json -DateKind String
    Assert-PhpStormFixture ($defaults.ide.phpstormWorktreeProject -eq $true) 'PhpStorm worktree project must default on for every Factory.'
    $arguments = @{ Enabled = $true; ProjectPath = $container; ProcessLookup = $processLookup; WindowLookup = $windowLookup; Launcher = $launcher; Log = $logger }
    Assert-PhpStormFixture (-not (Invoke-FactoryPhpStormProjectOpen @arguments)) 'Missing .idea launched PhpStorm.'
    Assert-PhpStormFixture ($script:launches.Count -eq 0) 'Missing .idea invoked launcher.'
    Assert-PhpStormFixture (-not (Get-FactoryPhpStormWorkerInstructions -Enabled $true -ContainerPath $container -Worktree $worktree)) 'Missing .idea added prompt text.'

    $idea = Join-Path $container '.idea'
    New-Item -ItemType Directory -Path $idea -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $idea '.name'), 'factory-worktrees', [Text.UTF8Encoding]::new($false))
    $arguments.ProcessLookup = { @() }
    Assert-PhpStormFixture (-not (Invoke-FactoryPhpStormProjectOpen @arguments)) 'Missing process launched PhpStorm.'
    $arguments.ProcessLookup = $processLookup
    $script:windows = @('factory-worktrees - worker-sample-a1')
    Assert-PhpStormFixture (-not (Invoke-FactoryPhpStormProjectOpen @arguments)) 'Open project window launched PhpStorm again.'
    Assert-PhpStormFixture ($script:launches.Count -eq 0) 'A skip case invoked launcher.'

    $script:windows = @('Other Project - PhpStorm')
    Assert-PhpStormFixture (Invoke-FactoryPhpStormProjectOpen @arguments) 'Closed project was not launched.'
    Assert-PhpStormFixture ($script:launches.Count -eq 1) 'Project launcher did not run exactly once.'
    Assert-PhpStormFixture ($script:launches[0].path -ceq 'C:\Program Files\JetBrains\PhpStorm\bin\phpstorm64.exe') 'Launcher did not use the running process Path.'
    Assert-PhpStormFixture ($script:launches[0].project -ceq ([IO.Path]::GetFullPath($container))) 'Launcher argument was not the container path.'
    $sharedMutex = Enter-FactoryMutex -ProjectKey (Get-FactoryPhpStormProjectLockKey $container)
    try {
        $job = Start-ThreadJob -ArgumentList $PluginRoot, $container -ScriptBlock {
            param($root, $path)
            . (Join-Path $root 'scripts/factory-common.ps1')
            . (Join-Path $root 'scripts/phpstorm-worktree-project.ps1')
            Invoke-FactoryPhpStormProjectOpen -Enabled $true -ProjectPath $path `
                -ProcessLookup { throw 'Mutex did not guard the process lookup.' } -Log { param($line) }
        }
        try {
            $null = Wait-Job $job
            $busyResult = @(Receive-Job $job -ErrorAction Stop)
            Assert-PhpStormFixture ($busyResult.Count -eq 1 -and $busyResult[0] -eq $false) 'A concurrent factory launched the same project.'
        } finally { Remove-Job $job -Force }
        Assert-PhpStormFixture ($script:launches.Count -eq 1) 'A busy project mutex invoked the launcher.'
    } finally { Exit-FactoryMutex $sharedMutex }

    $shellSearchRule = 'Do not search the code with shell tools: no grep -r, rg, find, Select-String or Get-ChildItem -Recurse over the tree. Use search_text / search_regex / search_file / search_symbol with the paths above. grep on a single named file, or on command output, is fine.'
    $instructions = Get-FactoryPhpStormWorkerInstructions -Enabled $true -ContainerPath $container -Worktree $worktree
    Assert-PhpStormFixture ($instructions.Contains('projectPath = ' + $worktree)) 'Prompt omitted the exact worktree projectPath.'
    Assert-PhpStormFixture ($instructions.Contains('paths: ["sample-project/worker-sample-a1/**"]')) 'Prompt omitted the exact relative search glob.'
    Assert-PhpStormFixture ($instructions.Contains($shellSearchRule)) 'Prompt omitted the indexed-search-only instruction.'
    Assert-PhpStormFixture ($instructions.Contains('PhpStorm project "factory-worktrees"')) 'Prompt omitted the project name.'
    Assert-PhpStormFixture ($instructions.Contains('get_file_problems') -and $instructions.Contains('vendor and node_modules')) 'Prompt omitted result paths or index exclusions.'
    Assert-PhpStormFixture ($instructions.Contains('If analyze_calls does not accept paths')) 'Prompt omitted the path-safe fallback for older MCP schemas.'
    Assert-PhpStormFixture ($instructions.Contains('one search_file call: q = "composer.json", projectPath = ' + $worktree + ', paths = ["sample-project/worker-sample-a1/**"]')) 'Prompt omitted the exact index confirmation call.'
    Assert-PhpStormFixture ($instructions.Contains('roots: [] means this project IS open and has no VCS mappings')) 'Prompt treats an empty VCS list as a closed project.'
    Assert-PhpStormFixture ($instructions.Contains('Only an error saying projectPath "doesn''t correspond to any open project" means it is not open')) 'Prompt omitted the closed-project error condition.'
    Assert-PhpStormFixture (-not (Get-FactoryPhpStormWorkerInstructions -Enabled $false -ContainerPath $container -Worktree $worktree)) 'Disabled key added a prompt section.'
    Assert-PhpStormFixture (-not (Invoke-FactoryPhpStormProjectOpen -Enabled $false -ProjectPath $container -ProcessLookup $processLookup -WindowLookup $windowLookup -Launcher $launcher -Log $logger)) 'Disabled key launched PhpStorm.'

    $script:capturedArguments = @()
    function Invoke-FactoryNativeProcess {
        param($Command, $Arguments, $WorkingDirectory, $Environment)
        $script:capturedArguments = @($Arguments)
        return [pscustomobject]@{ exitCode = 0; output = 'claude attach fixture123' }
    }
    function Wait-FactoryClaudeSessionVisible { return [pscustomobject]@{ id = 'fixture123' } }
    $systemPromptPath = Join-Path $root 'worker-system-prompt.txt'
    $launchArguments = @{
        ClaudeCommand = 'unused'; PluginRoot = $PluginRoot; Worktree = $worktree
        SessionName = 'fixture'; PermissionMode = 'auto'; ShortPrompt = 'FACTORY_PROMPT_FILE=fixture'
        WorkerAgentPath = (Join-Path $PluginRoot 'agents/worker.md'); SystemPromptPath = $systemPromptPath
        AdditionalSystemPrompt = $instructions; PreferredResolution = 'plugin'
    }
    $native = Invoke-FactoryWorkerLaunch @launchArguments
    Assert-PhpStormFixture ($native.agentResolution -eq 'plugin') 'Native worker launch did not resolve.'
    Assert-PhpStormFixture ($script:capturedArguments -contains '--append-system-prompt-file') 'Native worker launch omitted the dynamic system prompt.'
    $nativePrompt = [IO.File]::ReadAllText($systemPromptPath)
    Assert-PhpStormFixture ($nativePrompt.Contains('paths: ["sample-project/worker-sample-a1/**"]')) 'Native worker system prompt lost the worktree glob.'
    Assert-PhpStormFixture ($nativePrompt.Contains($shellSearchRule)) 'Native worker system prompt lost the indexed-search-only instruction.'
    Assert-PhpStormFixture ($nativePrompt.Contains('roots: [] means this project IS open') -and $nativePrompt.Contains('one search_file call: q = "composer.json"')) 'Native worker system prompt lost the index confirmation instructions.'
    $launchArguments.PreferredResolution = 'system-prompt'
    $fallbackLaunch = Invoke-FactoryWorkerLaunch @launchArguments
    Assert-PhpStormFixture ($fallbackLaunch.agentResolution -eq 'system-prompt') 'System prompt fallback did not resolve.'
    $fallbackPrompt = [IO.File]::ReadAllText($systemPromptPath)
    Assert-PhpStormFixture ($fallbackPrompt.Contains('paths: ["sample-project/worker-sample-a1/**"]')) 'Fallback system prompt lost the worktree glob.'
    Assert-PhpStormFixture ($fallbackPrompt.Contains($shellSearchRule)) 'Fallback system prompt lost the indexed-search-only instruction.'
    Assert-PhpStormFixture ($fallbackPrompt.Contains('roots: [] means this project IS open') -and $fallbackPrompt.Contains('one search_file call: q = "composer.json"')) 'Fallback system prompt lost the index confirmation instructions.'
    $launchArguments.AdditionalSystemPrompt = ''
    $launchArguments.PreferredResolution = 'plugin'
    $launchArguments.SystemPromptPath = Join-Path $root 'disabled-system-prompt.txt'
    $null = Invoke-FactoryWorkerLaunch @launchArguments
    Assert-PhpStormFixture ($script:capturedArguments -notcontains '--append-system-prompt-file') 'Disabled key added a dynamic system prompt.'
    Assert-PhpStormFixture (-not (Test-Path -LiteralPath $launchArguments.SystemPromptPath)) 'Disabled key wrote a dynamic system prompt.'

    $arguments.ProcessLookup = { throw 'simulated process lookup failure' }
    Assert-PhpStormFixture (-not (Invoke-FactoryPhpStormProjectOpen @arguments)) 'Process lookup error escaped.'
    $afterErrorLaunch = Invoke-FactoryWorkerLaunch @launchArguments
    Assert-PhpStormFixture ($afterErrorLaunch.agentResolution -eq 'plugin') 'Worker launch did not continue after IDE failure.'
    Assert-PhpStormFixture ($script:logs.Count -eq 1 -and $script:logs[0].Contains('simulated process lookup failure')) 'IDE error did not log one line.'
    Assert-PhpStormFixture ($script:launches.Count -eq 1) 'Lookup failure invoked launcher.'
    $arguments.ProcessLookup = $processLookup
    $arguments.WindowLookup = { throw 'simulated window lookup failure' }
    Assert-PhpStormFixture (-not (Invoke-FactoryPhpStormProjectOpen @arguments)) 'Window lookup error escaped.'
    $arguments.WindowLookup = $windowLookup
    $arguments.Launcher = { throw 'simulated launcher failure' }
    Assert-PhpStormFixture (-not (Invoke-FactoryPhpStormProjectOpen @arguments)) 'Launcher error escaped.'
    Assert-PhpStormFixture ($script:logs.Count -eq 3) 'IDE errors did not each log one line.'

    $repository = Join-Path $root 'main-repository'
    $repositoryIdea = Join-Path $repository '.idea'
    New-Item -ItemType Directory -Path $repositoryIdea -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $repositoryIdea '.name'), 'main-repository', [Text.UTF8Encoding]::new($false))
    $script:launches = [Collections.Generic.List[object]]::new()
    $script:windows = @('Unrelated Project - PhpStorm')
    $startupContext = [pscustomobject]@{ repositoryRoot = $repository; worktreeContainer = $container }
    $startupConfig = [pscustomobject]@{ ide = [pscustomobject]@{ phpstormWorktreeProject = $true } }
    Invoke-FactoryPhpStormStartupProjects -Context $startupContext -Config $startupConfig `
        -ProcessLookup $processLookup -WindowLookup $windowLookup -Launcher $launcher -Log $logger
    Assert-PhpStormFixture ($script:launches.Count -eq 2) 'Factory startup did not check both the main and worktree projects.'
    Assert-PhpStormFixture ($script:launches[0].project -ceq $repository -and $script:launches[1].project -ceq $container) 'Factory startup opened the wrong project paths or order.'
    $startupConfig.ide.phpstormWorktreeProject = $false
    Invoke-FactoryPhpStormStartupProjects -Context $startupContext -Config $startupConfig `
        -ProcessLookup $processLookup -WindowLookup $windowLookup -Launcher $launcher -Log $logger
    Assert-PhpStormFixture ($script:launches.Count -eq 2) 'Disabled config still opened startup projects.'

    [IO.File]::WriteAllText((Join-Path $idea '.name'), '', [Text.UTF8Encoding]::new($false))
    $fallback = Get-FactoryPhpStormWorkerInstructions -Enabled $true -ContainerPath $container -Worktree $worktree
    Assert-PhpStormFixture ($fallback.Contains('PhpStorm project ".claude-factory-worktrees"')) 'Empty .name did not fall back to folder name.'
} finally {
    $resolved = [IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith($tempBase + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $resolved) -like 'factory-phpstorm-test-*' -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
Write-Output 'PhpStorm worktree project checks passed.'
