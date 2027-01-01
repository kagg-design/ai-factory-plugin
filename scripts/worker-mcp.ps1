#requires -Version 7.6
# MCP policy for background Claude workers. Dot-source after factory-common.ps1;
# the prompt check also needs the transcript readers of quality-gates.ps1.
# Factory never approves a server or edits Claude's own MCP and trust settings.

function Get-FactoryWorkerMcpMode {
    param($Config)

    $mode = Get-FactoryNestedValue $Config 'workerMcpMode' 'project'
    if ($mode -isnot [string] -or $mode -cnotin @('project', 'isolated')) {
        throw "Invalid workerMcpMode '$mode'. Use 'project' or 'isolated' in the private project config."
    }
    return $mode
}

function Assert-FactoryWorkerMcpIsolation {
    param(
        [Parameter(Mandatory = $true)][string]$ClaudeCommand, [Parameter(Mandatory = $true)][string]$ClaudeVersion,
        [int]$ProbeTimeoutSeconds = 30
    )

    # Check before the first launch: an unisolated session or fallback could
    # already load the servers that the operator asked to exclude.
    $recovery = "No worker was started. Update Claude Code, or set workerMcpMode to 'project' with factory config edit."
    # Older releases accept the flag but still ask to approve project servers.
    if ([version]$ClaudeVersion -lt [version]'2.1.246') {
        throw "workerMcpMode 'isolated' requires Claude Code 2.1.246 or newer; found $ClaudeVersion. $recovery"
    }
    $help = Invoke-FactoryNativeProcess -Claude -Command $ClaudeCommand -Arguments @('--help') -TimeoutSeconds $ProbeTimeoutSeconds `
        -KillProcessTreeOnTimeout -ReturnOnTimeout
    # A failed probe says nothing about the flags, so do not report them missing.
    $failure = if ($help.timedOut) { "did not finish within $ProbeTimeoutSeconds seconds" }
        elseif ($help.outputCaptureIncomplete) { "exited, but another process kept its output open, so the output may be incomplete" }
        elseif ($help.exitCode -ne 0) { "exited with code $($help.exitCode)" }
    if ($failure) { throw "Could not check MCP isolation support: 'claude --help' for Claude Code $ClaudeVersion $failure. $recovery" }
    foreach ($flag in '--strict-mcp-config', '--mcp-config') {
        if ($help.output -notmatch "(?m)^\s*$flag\b") {
            throw "Claude Code $ClaudeVersion does not report $flag, required by workerMcpMode 'isolated'. $recovery"
        }
    }
}

function Get-FactoryProjectMcpNotice {
    # Takes the committed .mcp.json text. Names no server, command or variable.
    param([string]$Content)

    if (-not $Content.Trim()) { return '' }
    $count = try {
        $servers = ($Content | ConvertFrom-Json -AsHashtable -DateKind String)['mcpServers']
        if ($null -eq $servers) { 0 } elseif ($servers -is [Collections.IDictionary]) { $servers.Count } else { -1 }
    } catch { -1 }
    if ($count -eq 0) { return '' }
    $found = if ($count -lt 0) { 'an unreadable server list' } else { "$count project MCP server(s)" }
    return ".mcp.json defines $found. Claude may ask to approve them in each new worktree, and --auto does not answer that prompt. " +
        'Attach to each waiting worker to approve them there, or set workerMcpMode to isolated with factory config edit.'
}

function Test-FactoryWorkerReachedPrompt {
    param($Task, $SessionRow, [bool]$HasCurrentEvent)

    if ($HasCurrentEvent -or (Get-FactoryNestedValue $SessionRow 'lastAssistantMessage')) { return $true }
    $sessionId = [string](Get-FactoryNestedValue $Task.backgroundSession 'sessionId')
    foreach ($path in (Get-FactoryClaudeTranscriptPaths $Task $SessionRow)) {
        if (-not [IO.File]::Exists($path)) { continue }
        if (Get-FactoryClaudeTranscriptActivity $path $sessionId) { return $true }
        # Startup metadata alone is not a turn. A large file cannot be only that.
        # A file that vanishes here must not abort the whole reconciliation pass.
        try { if ([IO.FileInfo]::new($path).Length -gt 64KB) { return $true } } catch { continue }
    }
    return $false
}

function Update-FactoryWorkerPromptStall {
    # Caller owns the state lock. Returns true when the session record changed.
    param($Task, $SessionRow, [bool]$HasCurrentEvent, [bool]$PermissionPrompt, [int]$TimeoutSeconds, [DateTime]$NowUtc = [DateTime]::UtcNow)

    $session = $Task.backgroundSession
    if (Get-FactoryNestedValue $session 'promptReachedAt') { return $false }
    $recorded = Get-FactoryNestedValue $session 'promptStall'
    $dialog = [string](Get-FactoryNestedValue $SessionRow 'waitingFor') -match '(?i)\bdialog open\b'
    $live = $null -ne $SessionRow -and $Task.status -in @('starting', 'planning', 'running') -and
        (Get-FactoryNestedValue $session 'state') -in @('working', 'blocked')
    if (-not $live) {
        if ($recorded) { Set-FactoryProperty $session 'promptStall' $null }
        return $null -ne $recorded
    }
    $launched = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $Task 'launchCompletedAt' (Get-FactoryNestedValue $session 'startedAt'))
    $late = $launched.success -and ($NowUtc - $launched.value).TotalSeconds -ge $TimeoutSeconds
    if (-not $late -and -not $dialog) { return $false }
    # A permission prompt belongs to a tool call, so the first turn has started.
    if ($PermissionPrompt -or (Test-FactoryWorkerReachedPrompt $Task $SessionRow $HasCurrentEvent)) {
        Set-FactoryProperty $session 'promptReachedAt' (ConvertTo-FactoryRoundtripTimestamp $NowUtc)
        Set-FactoryProperty $session 'promptStall' $null
        return $true
    }
    if ($recorded) { return $false }

    $id = [string]$session.id
    # Claude's own dialog text can name repository servers, so leave it out.
    $observed = if ($dialog) { 'Claude reports an open dialog before the first turn.' } else { "No first turn was recorded within $TimeoutSeconds seconds of launch." }
    # Only Claude can confirm which dialog is open. The file is a hint.
    $isolated = (Get-FactoryNestedValue $session 'mcpMode' 'project') -eq 'isolated'
    $hasServers = [IO.File]::Exists((Join-Path ([string]$Task.worktree) '.mcp.json'))
    $cause = if ($hasServers -and $isolated) {
        ' This worker was started with MCP isolation, but the worktree has .mcp.json, so isolation may not have applied.'
    } elseif ($hasServers) { ' The worktree has .mcp.json, so an MCP approval is possible but not confirmed.' }
    $advice = if (-not $isolated) { ' To exclude MCP servers first, set workerMcpMode to isolated with factory config edit.' }
        elseif ($hasServers) { ' If Claude shows an MCP approval, set workerMcpMode to project with factory config edit and report the problem.' }
    # Launch marked the rework instructions as delivered, so they must be sent again.
    $restart = if ((Get-FactoryNestedValue $Task 'commit') -or (Get-FactoryNestedValue $Task 'reworkRequestedAt')) {
        "in the orchestrator chat, repeat the original instructions with /factory rework $($Task.id) `"INSTRUCTIONS`""
    } else { "claude stop $id, then factory retry $($Task.id)" }
    Set-FactoryProperty $session 'promptStall' ([pscustomobject]@{
        detectedAt = ConvertTo-FactoryRoundtripTimestamp $NowUtc
        launchedAt = if ($launched.success) { ConvertTo-FactoryRoundtripTimestamp $launched.value } else { $null }
        reason = "Task $($Task.id) has not reached its worker prompt. Inspect it with claude attach $id. $observed$cause To relaunch: $restart.$advice"
    })
    return $true
}
