#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'worker-mcp.helpers.ps1')
. (Join-Path $PluginRoot 'scripts/worker-mcp.ps1')

function Get-McpDoctorCheck {
    param([string]$Mode, [string]$Version = '2.1.317', [string]$Runtime = 'claude')
    Set-McpFixture ($common + @{ workerMcpMode = $Mode; workerAgent = $Runtime })
    $env:CLAUDE_FACTORY_TEST_VERSION = $Version
    $run = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/factory-doctor.ps1'),
        '-Repository', $repository, '-ClaudeCommand', $env:CLAUDE_FACTORY_CLAUDE_COMMAND, '-CodexCommand', $env:CLAUDE_FACTORY_CODEX_COMMAND) -WorkingDirectory $repository
    Assert-WorkerMcp ($run.exitCode -eq 0) "Doctor failed: $($run.output)"
    return ($run.stdout | ConvertFrom-Json -DateKind String).checks | Where-Object name -ceq 'workerMcp'
}
function Get-McpSetupPlan {
    # Setup plans only for a project without private settings.
    $runtime = $env:CLAUDE_FACTORY_HOME
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'unconfigured'
    try {
        $run = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/init-project.ps1'),
            '-Repository', $repository, '-Options', '--dry-run')
    } finally { $env:CLAUDE_FACTORY_HOME = $runtime }
    Assert-WorkerMcp ($run.exitCode -eq 0) "Setup preview failed: $($run.output)"
    return $run.stdout
}

try {
    $warning = '3 project MCP server\(s\)\. Claude may ask to approve them'
    $setup = Get-McpSetupPlan
    Assert-WorkerMcp ($setup -match $warning -and $setup -match '--auto does not answer' -and -not $setup.Contains('cmd.exe')) "Setup hides a possible MCP approval: $setup"
    $listing = $env:CLAUDE_FACTORY_TEST_MCP_DIRECTORY_FILE = Join-Path $fixture 'mcp-list.tsv'
    $check = Get-McpDoctorCheck project
    $entries, $directory = [IO.File]::ReadAllText($listing).Split("`t")
    Assert-WorkerMcp ($entries -eq '0' -and [IO.Path]::GetFileName($directory) -like 'factory-doctor-*' -and
        -not [IO.Directory]::Exists($directory)) "Doctor listed MCP servers from a project folder or left its own: $directory"
    Assert-WorkerMcp (-not $check.passed -and $check.severity -eq 'warning' -and $check.detail -match $warning -and
        -not $check.detail.Contains('cmd.exe')) "Doctor hides a possible MCP approval: $($check.detail)"
    Set-McpFixture @{ remote = 'missing' }
    $check = Get-McpDoctorCheck project
    Assert-WorkerMcp (-not $check.passed -and $check.severity -eq 'warning' -and
        $check.detail -match 'could not read \.mcp\.json from missing/main') "Doctor treated an unreadable branch as one without servers: $($check.detail)"
    Set-McpFixture @{ remote = 'origin' }

    $check = Get-McpDoctorCheck isolated
    Assert-WorkerMcp ($check.passed -and $check.detail -match 'from the project, user configuration or plugins') "Doctor does not describe isolation: $($check.detail)"
    foreach ($case in @(@('isolated', '2.1.245', 'requires Claude Code 2.1.246'), @('strict', '2.1.317', 'Invalid workerMcpMode'))) {
        $check = Get-McpDoctorCheck $case[0] $case[1]
        Assert-WorkerMcp (-not $check.passed -and $check.severity -eq 'required' -and $check.detail -match $case[2]) "Doctor accepted unusable isolation: $($check.detail)"
    }
    $check = Get-McpDoctorCheck strict -Runtime codex
    Assert-WorkerMcp ($check.passed -and $check.severity -eq 'info') 'The Claude setting affected another runtime.'
    Assert-WorkerMcp ([IO.File]::ReadAllLines($env:CLAUDE_FACTORY_TEST_CODEX_LOG) -ccontains "mcp`tlist") 'Doctor did not use the fake Codex.'

    foreach ($quiet in '', '{}', '{"mcpServers":{}}') {
        Assert-WorkerMcp (-not (Get-FactoryProjectMcpNotice $quiet)) "Reported an approval without servers: $quiet"
    }
    Assert-WorkerMcp ((Get-FactoryProjectMcpNotice '{broken') -match 'unreadable server list') 'An unreadable .mcp.json was treated as empty.'

    Complete-McpFixture
    Write-Output 'Setup and doctor warn about possible project MCP approval and check isolation.'
} finally { Restore-McpEnvironment }
