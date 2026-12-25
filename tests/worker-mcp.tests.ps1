#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'worker-mcp.helpers.ps1')

function Assert-McpIsolated {
    param($Launch, [string]$Resolution, [int]$Count)
    Assert-WorkerMcp ($Launch.run.exitCode -eq 0) "Isolated $Resolution launch failed: $($Launch.run.output)"
    Assert-WorkerMcp ($Launch.task.backgroundSession.agentResolution -ceq $Resolution -and $Launch.launches.Count -eq $Count) "Expected $Count launches ending in $Resolution."
    foreach ($argv in $Launch.launches) {
        $config = [array]::IndexOf($argv, '--mcp-config')
        Assert-WorkerMcp ($argv[0] -ceq 'prompt' -and $argv -ccontains '--strict-mcp-config' -and
            $argv[$config + 1] -ceq '{"mcpServers":{}}' -and $argv[$config + 2] -like '--*') "An attempt before $Resolution could load project servers: $argv"
        Assert-WorkerMcp ($argv[[array]::IndexOf($argv, '--permission-mode') + 1] -ceq 'auto' -and
            $argv[[array]::IndexOf($argv, '--disallowedTools') + 1] -ceq 'EnterWorktree,ExitWorktree' -and
            $argv[[array]::IndexOf($argv, '--plugin-dir') + 1] -and $argv -match 'CLAUDE_FACTORY_EVENT_ACTOR' -and
            $argv[-1] -like 'FACTORY_PROMPT_FILE=*') "Isolation changed worker guards or routing: $argv"
    }
    $session = $Launch.task.backgroundSession
    Assert-WorkerMcp ($session.id -and $session.sessionId -and $session.mcpMode -ceq 'isolated') 'Isolation lost the session identity or its recorded mode.'
    Assert-WorkerMcp (-not (Invoke-McpGit $Launch.task.worktree status --porcelain) -and
        -not (Test-Path (Join-Path $Launch.task.worktree '.claude'))) 'Factory wrote MCP or trust settings into the worktree.'
}

try {
    Set-McpFixture ($common + @{ workerMcpMode = 'isolated' })
    foreach ($case in @(@('', 'plugin', 1), @('fallback-once', 'inline-fallback', 2), @('fallback-to-system', 'system-prompt', 3))) {
        Set-McpFixture
        $isolated = Start-McpWorker -Behavior $case[0]
        Assert-McpIsolated $isolated $case[1] $case[2]
    }
    $prompt = Get-Content -Raw -LiteralPath ($isolated.launches[-1][-1] -replace '^FACTORY_PROMPT_FILE=', '')
    Assert-WorkerMcp ($prompt -match 'without configured MCP servers' -and $prompt -notmatch 'PHPSTORM_WORKTREE_SEARCH') 'The isolated worker was told to use an excluded MCP server.'

    # A retry starts at the cached resolution and must stay isolated there.
    Set-McpFixture -State { param($State)
        $task = Get-FactoryTask $State $isolated.id
        $task.status = 'failed'; $task.backgroundSession.state = 'stopped'
        $State.agentResolutionCache = [pscustomobject]@{ claudeVersion = '2.1.317'; preferredResolution = 'system-prompt' }
    }
    $null = & (Join-Path $PluginRoot 'scripts/task-action.ps1') -Repository $repository -Action retry -TaskId $isolated.id `
        -ClaudeCommand $env:CLAUDE_FACTORY_CLAUDE_COMMAND -CodexCommand $env:CLAUDE_FACTORY_CODEX_COMMAND
    Assert-McpIsolated (Start-McpWorker $isolated.id) 'system-prompt' 1
    Set-McpFixture
    $planning = Start-McpWorker -Mode interactive
    Assert-McpIsolated $planning 'plugin' 1
    Assert-WorkerMcp ($planning.task.status -eq 'planning') 'Isolation skipped the interactive plan.'

    Complete-McpFixture
    Write-Output 'Isolated Claude workers never load project MCP on any launch path, retry or plan.'
} finally { Restore-McpEnvironment }
