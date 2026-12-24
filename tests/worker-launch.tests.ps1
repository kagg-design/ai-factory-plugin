#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/worker-launch.ps1')

# Capture the final arguments for each resolution without contacting Claude.
function Invoke-FactoryNativeProcess {
    param($Command, $Arguments, $WorkingDirectory, $Environment)
    $script:workerCall = [pscustomobject]@{ argv = $Arguments; cwd = $WorkingDirectory }
    return [pscustomobject]@{ exitCode = 0; output = 'claude attach fixture123' }
}
function Wait-FactoryClaudeSessionVisible { return [pscustomobject]@{ id = 'fixture123' } }

$fixture = [IO.Directory]::CreateTempSubdirectory('factory-worker-launch-').FullName
$worktree = [IO.Directory]::CreateDirectory((Join-Path $fixture '.claude-factory-worktrees/project/worker-task-a1')).FullName
$launch = @{
    ClaudeCommand = 'unused'; PluginRoot = $PluginRoot; Worktree = $worktree
    SessionName = 'fixture'; PermissionMode = 'default'
    ShortPrompt = 'FACTORY_PROMPT_FILE=' + (Join-Path $fixture 'task-a2-prompt.txt')
    WorkerAgentPath = Join-Path $PluginRoot 'agents/worker.md'
    SystemPromptPath = Join-Path $fixture 'worker-system-prompt.txt'
}
foreach ($resolution in 'plugin', 'inline-fallback', 'system-prompt') {
    $result = Invoke-FactoryWorkerLaunch @launch -PreferredResolution $resolution
    $argv = $script:workerCall.argv
    if ($result.agentResolution -ne $resolution -or $script:workerCall.cwd -cne $worktree -or $argv -cnotcontains '--bg') {
        throw "Expected a $resolution background launch inside the assigned worktree."
    }
    $tools = [array]::IndexOf($argv, '--disallowedTools')
    if ($tools -lt 0 -or $argv[$tools + 1] -cne 'EnterWorktree,ExitWorktree' -or $argv[$tools + 2] -notlike '--*') {
        throw "$resolution must exclude only EnterWorktree and ExitWorktree and terminate the tool list before the prompt."
    }
    $mode = [array]::IndexOf($argv, '--permission-mode')
    if ($mode -lt 0 -or $argv[$mode + 1] -cne $launch.PermissionMode -or $argv[-1] -cne $launch.ShortPrompt) {
        throw "$resolution changed the configured permission mode or lost the prompt pointer."
    }
    if ($argv -match 'mcp-config') { throw "$resolution isolated MCP without operator consent." }

    $null = Invoke-FactoryWorkerLaunch @launch -PreferredResolution $resolution -IsolateMcp
    $isolated = $script:workerCall.argv
    $config = [array]::IndexOf($isolated, '--mcp-config')
    if ($isolated -cnotcontains '--strict-mcp-config' -or $isolated[$config + 1] -cne '{"mcpServers":{}}' -or $isolated[$config + 2] -notlike '--*') {
        throw "$resolution must pass an empty strict MCP config and terminate its list before the prompt."
    }
    $rest = @($isolated | Where-Object { $_ -notin '--strict-mcp-config', '--mcp-config', '{"mcpServers":{}}' })
    if (($rest -join "`n") -cne ($argv -join "`n")) { throw "$resolution isolation changed other launch arguments." }
}
$systemPrompt = [IO.File]::ReadAllText($launch.SystemPromptPath)
if ($systemPrompt -notmatch 'current directory is already .*isolated worktree' -or $systemPrompt -notmatch 'Never call .*EnterWorktree.*ExitWorktree') {
    throw 'The worker agent must explain existing isolation and prohibit both worktree tools.'
}
Write-Output 'Claude worker worktree isolation checks passed.'
