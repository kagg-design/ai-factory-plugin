#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet(
        "help", "init", "status", "stats", "ci", "pr", "merge", "inspect", "sessions", "review", "preview", "doctor", "chat", "add", "new", "answer", "go", "hold", "retry", "reject",
        "cleanup", "concurrency", "completion", "start", "restart", "rotate", "agents", "codex-server", "paths", "runtime", "config",
        "scheduler", "tick", "pause", "resume", "stop", "wait", "purge", "archive:seed", "rock", "source", "incident", "question", "console"
    )]
    [string]$Command = "help",

    [Parameter(Position = 1)]
    [ArgumentCompleter({
        param($CommandName, $ParameterName, $WordToComplete, $CommandAst, $FakeBoundParameters)

        $typedCommand = if ($FakeBoundParameters.ContainsKey("Command")) {
            [string]$FakeBoundParameters["Command"]
        } else {
            $elements = @($CommandAst.CommandElements)
            if ($elements.Count -ge 2) { [string]$elements[1].Extent.Text } else { "" }
        }
        $typedCommand = $typedCommand.Trim("'", '"').ToLowerInvariant()
        $prefix = [string]$WordToComplete

        $staticValues = @(switch ($typedCommand) {
            "help" {
                @(
                    "init", "status", "stats", "ci", "pr", "inspect", "sessions", "review", "preview", "doctor", "chat", "add", "new", "answer", "go", "hold", "retry", "reject",
                    "cleanup", "concurrency", "completion", "start", "restart", "agents", "codex-server", "paths", "runtime",
                    "rotate", "config", "scheduler", "tick", "pause", "resume", "stop", "wait",
                    "purge", "archive:seed", "question", "console", "help"
                )
            }
            "status" {
                @(
                    "all", "queued", "starting", "planning", "awaiting-input",
                    "running", "syncing", "awaiting-review", "approved",
                    "integrating", "production", "held", "rejected", "blocked",
                    "local-ready", "pr-checks", "pr-ready", "pr-failed", "failed", "done",
                    "--json", "--all"
                )
            }
            "init" { "--mode", "--profile", "--base", "--ci-only", "--check", "--install", "--install-scripts", "--reviewer", "--reviewer-model", "--google-project", "--dry-run", "--github", "--yes" }
            "stats" { "--days" }
            "completion" { "status", "enable" }
            "config" { "path", "edit" }
            "source" { "list", "confirm", "reports", "report", "asana-reports" }
            "runtime" { "status", "migrate" }
            "incident" { "list", "status", "report", "configure", "run", "retry", "resolve", "supersede", "reject", "acknowledge" }
            "rock" { "status", "questions", "answer", "pause", "resume", "import", "retry" }
            "ci" { "status", "acknowledge" }
            "question" { "list", "publish", "answer", "withdraw", "--json", "--all" }
            "codex-server" { "status", "start", "stop", "restart" }
            "scheduler" { "status", "start", "stop", "restart", "tick" }
            "rotate" { "status", "cancel" }
            "preview" { "status", "stop" }
            "console" { "setup", "start", "stop", "status", "install", "uninstall", "pair", "tailscale", "--port", "--open", "--phone", "--json" }
        })

        if ($staticValues.Count -gt 0) {
            foreach ($value in @($staticValues | Where-Object { $_ -like "$prefix*" })) {
                [Management.Automation.CompletionResult]::new($value, $value, "ParameterValue", $value)
            }
            if ($typedCommand -ne "preview") { return }
        }

        if ($typedCommand -notin @("inspect", "sessions", "review", "preview", "chat", "answer", "go", "pr", "hold", "reject", "cleanup", "retry")) { return }

        try {
            $commandInfo = Get-Command $CommandName -ErrorAction Stop
            $scriptPath = if ([string]$commandInfo.Source) { [string]$commandInfo.Source } else { [string]$commandInfo.Path }
            $pluginRoot = Split-Path -Parent $scriptPath
            $currentWorktree = (& git -C (Get-Location).Path rev-parse --show-toplevel 2>$null | Out-String).Trim()
            if (-not $currentWorktree) { return }
            $mainWorktreeLine = @(& git -C $currentWorktree worktree list --porcelain 2>$null) |
                Where-Object { $_ -like "worktree *" } |
                Select-Object -First 1
            $repositoryRoot = if ($mainWorktreeLine) {
                [IO.Path]::GetFullPath($mainWorktreeLine.Substring(9))
            } else {
                [IO.Path]::GetFullPath($currentWorktree)
            }
            $normalized = $repositoryRoot.TrimEnd([IO.Path]::DirectorySeparatorChar).ToLowerInvariant()
            $algorithm = [Security.Cryptography.SHA256]::Create()
            try {
                $bytes = [Text.Encoding]::UTF8.GetBytes($normalized)
                $hash = ([BitConverter]::ToString($algorithm.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant().Substring(0, 8)
            } finally {
                $algorithm.Dispose()
            }
            $safeRepositoryName = ((Split-Path $repositoryRoot -Leaf) -replace '[^A-Za-z0-9._-]', '-').Trim('-')
            if (-not $safeRepositoryName) { $safeRepositoryName = "repository" }
            $runtimeHome = if ($env:CLAUDE_FACTORY_HOME) {
                [IO.Path]::GetFullPath($env:CLAUDE_FACTORY_HOME)
            } else {
                $legacyRuntimeHome = [IO.Path]::GetFullPath((Join-Path $pluginRoot "runtime"))
                $recommendedRuntimeHome = if ($env:LOCALAPPDATA) {
                    [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA "ClaudeFactory"))
                } elseif ($env:USERPROFILE) {
                    [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE "AppData\Local\ClaudeFactory"))
                } else {
                    $legacyRuntimeHome
                }
                $legacyProjectData = Join-Path (Join-Path $legacyRuntimeHome "projects") "$safeRepositoryName-$hash"
                $recommendedProjectData = Join-Path (Join-Path $recommendedRuntimeHome "projects") "$safeRepositoryName-$hash"
                if (Test-Path -LiteralPath $recommendedProjectData -PathType Container) {
                    $recommendedRuntimeHome
                } elseif (Test-Path -LiteralPath $legacyProjectData -PathType Container) {
                    $legacyRuntimeHome
                } else {
                    $recommendedRuntimeHome
                }
            }
            $statePath = Join-Path (Join-Path (Join-Path $runtimeHome "projects") "$safeRepositoryName-$hash") "state.json"
            if (-not (Test-Path -LiteralPath $statePath)) { return }
            $state = [IO.File]::ReadAllText($statePath, (New-Object Text.UTF8Encoding($false))) | ConvertFrom-Json -DateKind String
            foreach ($task in @($state.tasks | Where-Object { [string]$_.id -like "$prefix*" })) {
                if (
                    $typedCommand -eq "preview" -and
                    (-not [string]$task.worktree -or [string]$task.status -in @("approved", "integrating", "production", "done"))
                ) { continue }
                $id = [string]$task.id
                $title = if ([string]$task.title) { [string]$task.title } else { "Untitled task" }
                [Management.Automation.CompletionResult]::new($id, "$id  $title", "ParameterValue", $title)
            }
        } catch {
            return
        }
    })]
    [string]$Target = "",

    [Parameter(Position = 2, ValueFromRemainingArguments = $true)]
    [string[]]$Remaining = @(),

    # pwsh -File binds a standalone -- as a parameter with an empty name.
    [Parameter(DontShow = $true)][Alias('')][switch]$EndOfOptions,
    [switch]$Yes,
    [switch]$Keep,
    [switch]$Force,
    [switch]$New,
    [switch]$ResolvePendingLaunch,
    [Alias("Resume")]
    [switch]$ResumeSession,
    [switch]$Continue,
    [string]$Model = "",
    [string]$Name = "",
    [ValidateSet("claude", "codex", "google")][string]$Agent = "",
    [string]$File = "",
    [switch]$Auto,
    [switch]$AutoGo,
    [switch]$Direct,
    [switch]$NoOpen,
    [ValidateRange(1, 1000)][int]$Limit = 50,

    [string]$Repository = (Get-Location).Path,
    [string]$ClaudeCommand = "claude",
    [string]$CodexCommand = "",
    [switch]$NoReconcile
)

$ErrorActionPreference = "Stop"
$pluginRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$cliScript = Join-Path $pluginRoot "scripts\factory-cli.ps1"

try {
    if ($Command -in @('new', 'add', 'sessions') -and -not $MyInvocation.Statement) {
        # With -File, PowerShell can silently bind --limit, --auto, etc. as
        # named parameters, even after --. Keep long options in argv order
        # and forward only explicit PowerShell parameters as named values.
        $argv = [Environment]::GetCommandLineArgs()
        $scriptIndex = 1
        while ($scriptIndex -lt $argv.Count -and [IO.Path]::GetFileName($argv[$scriptIndex]) -ne $MyInvocation.MyCommand.Name) {
            $scriptIndex++
        }
        if ($scriptIndex -lt $argv.Count -and $argv -like '--*') {
            $named = @{ Repository = (Get-Location).Path; Remaining = @() }
            $tokens = [Collections.Generic.List[string]]::new()
            $literal = $false
            for ($i = $scriptIndex + 1; $i -lt $argv.Count; $i++) {
                $arg = $argv[$i]
                if ($arg -eq '--') { $literal = $true }
                # -Repository selects the host project even when appended by
                # a pwsh -File caller. Never redirect intake via --repository.
                if ((-not $literal -or $arg -eq '-Repository') -and $arg -match '^-(?!-)([^:]+)(:.*)?$') {
                    $name = $MyInvocation.MyCommand.ResolveParameter($Matches[1]).Name
                    $named[$name] = $PSBoundParameters[$name]
                    if ($named[$name] -isnot [switch] -and -not $Matches[2]) { $i++ }
                } elseif (-not $named.ContainsKey('Command') -and $arg -eq $Command) {
                    $named.Command = $Command
                } else {
                    $tokens.Add($arg)
                }
            }
            $named.Remaining = $named.Remaining + $tokens.ToArray()
            & $cliScript @named
            exit $LASTEXITCODE
        }
    } elseif ($Command -eq 'new' -and $MyInvocation.Statement -match '(?<!\S)--(?!\S)') {
        # In a PowerShell command expression the binder consumes an unquoted
        # --. Recover its position without evaluating the caller's expressions.
        $ast = [Management.Automation.Language.Parser]::ParseInput($MyInvocation.Statement, [ref]$null, [ref]$null)
        $elements = $ast.EndBlock.Statements[0].PipelineElements[0].CommandElements
        for ($i = 1; $i -lt $elements.Count; $i++) {
            if ($elements[$i] -is [Management.Automation.Language.CommandParameterAst] -and $elements[$i].Extent.Text -eq '--') {
                $tokens = [Collections.Generic.List[string]]::new()
                if ($Target) { $tokens.Add($Target) }
                $tokens.AddRange($Remaining)
                $tokens.Insert($tokens.Count - ($elements.Count - $i - 1), '--')
                $Target = ''
                $Remaining = $tokens.ToArray()
                break
            }
        }
    }
    if ($EndOfOptions) { throw "Use -- only before literal text in factory new." }
    & $cliScript `
        -Command $Command `
        -Target $Target `
        -Remaining $Remaining `
        -Yes:$Yes `
        -Keep:$Keep `
        -Force:$Force `
        -New:$New `
        -ResolvePendingLaunch:$ResolvePendingLaunch `
        -ResumeSession:$ResumeSession `
        -Continue:$Continue `
        -Model $Model `
        -Name $Name `
        -Agent $Agent `
        -File $File `
        -Auto:$Auto `
        -AutoGo:$AutoGo `
        -Direct:$Direct `
        -NoOpen:$NoOpen `
        -Limit $Limit `
        -Repository $Repository `
        -ClaudeCommand $ClaudeCommand `
        -CodexCommand $CodexCommand `
        -NoReconcile:$NoReconcile
    exit $LASTEXITCODE
} catch {
    [Console]::Error.WriteLine("factory: $($_.Exception.Message)")
    exit 1
}
