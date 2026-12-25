#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

# Check the instructions that each worker runtime receives for behavior-sensitive
# changes. These checks prove delivery, not how well a model follows the text.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'worker-mcp.helpers.ps1')
. (Join-Path $PluginRoot 'scripts/worker-launch.ps1')

function Get-BehaviorSection {
    param([string]$Text, [string]$Source)
    $match = [regex]::Match($Text.Replace("`r`n", "`n"), '(?ms)^## Behavior-sensitive changes\n.*?(?=^## )')
    Assert-WorkerMcp $match.Success "$Source does not deliver the behavior guidance."
    return $match.Value.Trim()
}

try {
    $claude = Get-BehaviorSection ([IO.File]::ReadAllText((Join-Path $PluginRoot 'agents/worker.md'))) 'The Claude contract'
    $codex = Get-BehaviorSection ([IO.File]::ReadAllText((Join-Path $PluginRoot 'resources/codex-worker-instructions.md'))) 'The Codex contract'
    Assert-WorkerMcp ($claude -ceq $codex) 'Claude and Codex workers received different behavior guidance.'
    foreach ($rule in @(
        'match the change and skip the rest', 'backend-only\s+or documentation change needs no UI checks',
        'comparable flow in the repository', 'empty, small, large, unreadable and error\s+states, removal, focus, keyboard use and undo/redo',
        'Do not invent a limit', 'Do not add a feature that neither the\s+requirements nor the comparable flow has', 'new disallowed choice is\s+rejected', 'separate test that a previously saved value is kept',
        'starts at the real\s+entry point', 'helper test does not show that the real operation calls the helper',
        'do not start a browser or a local\s+service', 'approved in its configuration', 'mark them `unverified`'
    )) { Assert-WorkerMcp ($claude -match $rule) "The worker guidance lost the rule '$rule'." }
    Assert-WorkerMcp ($claude -notmatch '(?i)wordpress|laravel|\bMB\b') 'The worker guidance depends on one stack or size limit.'

    # A real launch writes the Codex contract into the prompt of each project type.
    Set-McpFixture ($common + @{ workerAgent = 'codex' })
    $ci = [pscustomobject]@{ version = 1; stack = 'generic'; verification = 'ci'; dependencies = 'none'; checks = @() }
    foreach ($mode in 'targeted', 'ci') {
        if ($mode -eq 'ci') {
            Set-McpFixture @{ projectProfile = $ci; publication = [pscustomobject]@{ mode = 'pr-only' } }
        }
        $started = Start-McpWorker -Behavior $mode
        Assert-WorkerMcp ($started.run.exitCode -eq 0) "The $mode Codex worker did not start: $($started.run.output)"
        $promptPath = Join-Path $context.sessionsPath "$(ConvertTo-FactoryTaskArtifactName $started.id)-a1-prompt.txt"
        # Match the read/write handle held by Start-Process -RedirectStandardInput
        # on Windows even when FakeCodex exits before this assertion.
        $redirectedInput = [IO.File]::Open($promptPath, 'Open', 'ReadWrite', 'ReadWrite')
        try {
            $prompt = Get-Content -Raw -LiteralPath $promptPath
        } finally { $redirectedInput.Dispose() }
        Assert-WorkerMcp ((Get-BehaviorSection $prompt "The $mode Codex prompt") -ceq $claude) "The $mode Codex prompt changed the guidance."
        Assert-WorkerMcp ($prompt -match "`"verificationMode`":\s*`"$mode`"") "The Codex prompt lost $mode verification."
        Assert-WorkerMcp (($prompt -match 'Do not start local services or run project\s+suites in this mode') -eq ($mode -eq 'ci')) "The ban on local services is wrong for $mode."
    }

    # Capture the final Claude arguments and files without contacting Claude.
    function Invoke-FactoryNativeProcess {
        param($Command, $Arguments, $WorkingDirectory, $Environment)
        $script:claudeArguments = $Arguments
        return [pscustomobject]@{ exitCode = 0; output = 'claude attach fixture123' }
    }
    function Wait-FactoryClaudeSessionVisible { return [pscustomobject]@{ id = 'fixture123' } }
    $launch = @{
        ClaudeCommand = 'unused'; PluginRoot = $PluginRoot; Worktree = $repository; SessionName = 'fixture'
        PermissionMode = 'default'; ShortPrompt = 'FACTORY_PROMPT_FILE=fixture'
        WorkerAgentPath = Join-Path $PluginRoot 'agents/worker.md'; SystemPromptPath = Join-Path $fixture 'system-prompt.txt'
    }
    $null = Invoke-FactoryWorkerLaunch @launch -PreferredResolution 'inline-fallback'
    $inline = $script:claudeArguments[[array]::IndexOf($script:claudeArguments, '--agents') + 1] | ConvertFrom-Json
    Assert-WorkerMcp ((Get-BehaviorSection $inline.worker.prompt 'The inline Claude agent') -ceq $claude) 'The inline agent changed the guidance.'
    $null = Invoke-FactoryWorkerLaunch @launch -PreferredResolution 'system-prompt'
    Assert-WorkerMcp ((Get-BehaviorSection ([IO.File]::ReadAllText($launch.SystemPromptPath)) 'The Claude system prompt') -ceq $claude) 'The system prompt changed the guidance.'
    Complete-McpFixture
    Write-Output 'Behavior guidance delivery passed (Claude inline and system prompt, Codex targeted and CI).'
} finally { Restore-McpEnvironment }
