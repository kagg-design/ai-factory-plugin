#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'worker-mcp.helpers.ps1')

try {
    # The default keeps normal project MCP, including its approval prompt.
    Set-McpFixture $common
    $normal = Start-McpWorker
    Assert-WorkerMcp ($normal.run.exitCode -eq 0 -and $normal.launches.Count -eq 1 -and $normal.launches[0][0] -ceq 'consent' -and
        -not ($normal.launches[0] -match 'mcp-config') -and $normal.task.backgroundSession.mcpMode -ceq 'project') "The default changed project MCP: $($normal.run.output)"

    $prompt = Get-Content -Raw -LiteralPath ($normal.launches[0][-1] -replace '^FACTORY_PROMPT_FILE=', '')
    Assert-WorkerMcp ($prompt -match 'PHPSTORM_WORKTREE_SEARCH' -and $prompt -notmatch 'without configured MCP servers') 'The default lost its PhpStorm search instructions.'

    # Refuse before any session when the CLI cannot isolate or the value is wrong.
    foreach ($case in @(
        @{ version = '2.1.245'; error = 'requires Claude Code 2.1.246' }, @{ noFlag = '1'; error = 'does not report --strict-mcp-config' },
        @{ help = 'fail'; error = 'exited with code 7\. No worker was started' },
        @{ mode = 'Isolated'; error = 'Invalid workerMcpMode' }
    )) {
        Set-McpFixture @{ workerMcpMode = if ($case['mode']) { $case['mode'] } else { 'isolated' } }
        $env:CLAUDE_FACTORY_TEST_VERSION = if ($case['version']) { $case['version'] } else { '2.1.317' }
        $env:CLAUDE_FACTORY_TEST_NO_STRICT_MCP = $case['noFlag']
        $env:CLAUDE_FACTORY_TEST_HELP = $case['help']
        $refused = Start-McpWorker -Behavior 'fallback-to-system'
        Assert-WorkerMcp ($refused.run.exitCode -ne 0 -and $refused.launches.Count -eq 0 -and $refused.task.status -eq 'failed' -and
            $refused.task.error -match $case.error -and -not $refused.task.backgroundSession) "Unsupported isolation still launched: $($refused.task.error)"
    }
    $env:CLAUDE_FACTORY_TEST_NO_STRICT_MCP = $null

    . (Join-Path $PluginRoot 'scripts/worker-mcp.ps1')
    $env:CLAUDE_FACTORY_TEST_HELP = 'hang'
    $timeout = try { Assert-FactoryWorkerMcpIsolation $env:CLAUDE_FACTORY_CLAUDE_COMMAND '2.1.317' -ProbeTimeoutSeconds 1 } catch { $_.Exception.Message }
    Assert-WorkerMcp ($timeout -match 'did not finish within 1 seconds\. No worker was started') "A hung capability probe has no clear failure: $timeout"
    $env:CLAUDE_FACTORY_TEST_HELP = $null
    # A descendant can hold the pipes after the command itself exited.
    $held = & {
        function Invoke-FactoryNativeProcess { [pscustomobject]@{ timedOut = $false; outputCaptureIncomplete = $true; exitCode = 0; output = '  --strict-mcp-config  --mcp-config' } }
        try { Assert-FactoryWorkerMcpIsolation 'claude' '2.1.317' } catch { $_.Exception.Message }
    }
    Assert-WorkerMcp ($held -match 'exited, but another process kept its output open.*No worker was started' -and $held -notmatch 'did not finish') "An incomplete capability probe was misreported or accepted: $held"

    $null = Invoke-McpGit $repository rm --quiet .mcp.json
    $null = Invoke-McpGit $repository commit --quiet -m 'No project servers'
    $null = Invoke-McpGit $repository push --quiet origin main
    foreach ($mode in 'project', 'isolated') {
        Set-McpFixture @{ workerMcpMode = $mode }
        $plain = Start-McpWorker
        Assert-WorkerMcp ($plain.run.exitCode -eq 0 -and $plain.launches[0][0] -ceq 'prompt') "A project without MCP failed in $mode mode."
    }

    Complete-McpFixture
    Write-Output 'Default MCP, unsupported CLIs and projects without MCP passed.'
} finally { Restore-McpEnvironment }
