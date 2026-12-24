#requires -Version 7.6
# Shared fixture for the worker MCP tests. Dot-source it with $PluginRoot set.
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/phpstorm-worktree-project.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')

function Assert-WorkerMcp {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Invoke-McpGit {
    param([string]$Directory, [Parameter(ValueFromRemainingArguments)][string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess git (@('-C', $Directory) + $Arguments)
    Assert-WorkerMcp ($run.exitCode -eq 0) "Fixture git $Arguments failed: $($run.output)"
    return $run.stdout
}
function Set-McpFixture {
    param([hashtable]$Settings = @{}, [scriptblock]$State = {})
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $config = Read-FactoryJson $context.configPath
        foreach ($name in $Settings.Keys) { Set-FactoryProperty $config $name $Settings[$name] }
        Write-FactoryJsonAtomic $context.configPath $config
        $current = Read-FactoryJson $context.statePath
        # Probe every resolution again instead of using the previous case's cache.
        Set-FactoryProperty $current 'agentResolutionCache' $null
        & $State $current
        Write-FactoryJsonAtomic $context.statePath $current
    } finally { Exit-FactoryMutex $mutex }
}
function Start-McpWorker {
    param([string]$TaskId, [string]$Mode = 'auto', [string]$Behavior = '')
    if (-not $TaskId) {
        $TaskId = (& (Join-Path $PluginRoot 'scripts/enqueue-task.ps1') -Repository $repository -LocalText "MCP $Mode $Behavior" -NoResume |
            ConvertFrom-Json -DateKind String).taskId
    }
    [IO.File]::WriteAllText($log, '')
    $env:CLAUDE_FACTORY_TEST_AGENT_BEHAVIOR = $Behavior
    $run = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PluginRoot 'scripts/start-worker-session.ps1'), '-Repository', $repository, '-TaskId', $TaskId,
        '-Mode', $Mode, '-ClaudeCommand', $env:CLAUDE_FACTORY_CLAUDE_COMMAND, '-CodexCommand', $env:CLAUDE_FACTORY_CODEX_COMMAND)
    return [pscustomobject]@{
        id = $TaskId; run = $run; task = Get-FactoryTask (Read-FactoryJson $context.statePath) $TaskId
        launches = @([IO.File]::ReadAllLines($log) | ForEach-Object { , $_.Split("`t") })
    }
}

$fixture = [IO.Directory]::CreateTempSubdirectory('factory-worker-mcp-').FullName
$repository = [IO.Directory]::CreateDirectory((Join-Path $fixture 'repository')).FullName
$saved = @{}
foreach ($entry in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
    if ($entry.Key -like 'CLAUDE_*') { $saved[$entry.Key] = $entry.Value }
}
foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $null) }
$env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
$env:CLAUDE_CONFIG_DIR = [IO.Directory]::CreateDirectory((Join-Path $fixture 'claude')).FullName
$env:CLAUDE_FACTORY_TEST_VERSION = '2.1.317'
$log = $env:CLAUDE_FACTORY_TEST_MCP_LOG = Join-Path $fixture 'launches.tsv'
$sentinel = Join-Path $fixture 'server-started'
Set-FactoryTestClaude $fixture
# An unset command makes Factory probe every installed Codex. Its log also shows
# that a Codex call reached this fake.
$env:CLAUDE_FACTORY_CODEX_COMMAND = Join-Path $fixture 'fake-codex.exe'
$env:CLAUDE_FACTORY_TEST_CODEX_LOG = Join-Path $fixture 'codex.tsv'
Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakeCodex.cs') -OutputAssembly $env:CLAUDE_FACTORY_CODEX_COMMAND

# Any process that starts one of these inert servers leaves the sentinel.
$server = @{ command = 'cmd.exe'; args = @('/d', '/c', "echo started>`"$sentinel`"") }
$servers = @{ mcpServers = @{ one = $server; two = $server; three = $server } } | ConvertTo-Json -Depth 5
$null = Invoke-McpGit $fixture init --quiet --bare origin.git
$null = Invoke-McpGit $repository init --quiet --initial-branch=main
$null = Invoke-McpGit $repository config user.name 'Factory Test'
$null = Invoke-McpGit $repository config user.email 'tests@example.invalid'
$null = Invoke-McpGit $repository remote add origin (Join-Path $fixture 'origin.git')
[IO.File]::WriteAllText((Join-Path $repository '.mcp.json'), $servers)
$null = Invoke-McpGit $repository add .mcp.json
$null = Invoke-McpGit $repository commit --quiet -m 'Three project servers'
$null = Invoke-McpGit $repository push --quiet origin main
$context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
$common = @{ developmentBranch = 'main'; copyIgnoredFiles = @(); ide = [pscustomobject]@{ phpstormWorktreeProject = $true } }
# Offer a worktree project, but hold its launch lock so no test opens a real IDE.
$null = [IO.Directory]::CreateDirectory((Join-Path $context.worktreeContainer '.idea'))
$ideLock = Enter-FactoryMutex -ProjectKey (Get-FactoryPhpStormProjectLockKey $context.worktreeContainer)

function Complete-McpFixture {
    Assert-WorkerMcp (-not (Test-Path $sentinel)) 'A project MCP server was started.'
    Assert-WorkerMcp (-not [IO.Directory]::GetFileSystemEntries($env:CLAUDE_CONFIG_DIR).Count) 'Factory changed the user Claude configuration.'
}
function Restore-McpEnvironment {
    Exit-FactoryMutex $ideLock
    foreach ($entry in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
        if ($entry.Key -like 'CLAUDE_*') { [Environment]::SetEnvironmentVariable($entry.Key, $null) }
    }
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
}
