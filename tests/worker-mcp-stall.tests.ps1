#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'worker-mcp.helpers.ps1')
. (Join-Path $PluginRoot 'scripts/quality-gates.ps1')
. (Join-Path $PluginRoot 'scripts/worker-mcp.ps1')

try {
    Set-McpFixture $common
    $normal = Start-McpWorker

    # The file alone is not a stall. Report one only after the launch deadline
    # when no turn exists, and clear it when Claude records the first message.
    function Get-McpReconciled {
        param([int]$AgeSeconds, [string]$Id = $normal.id, [scriptblock]$Change = {})
        Set-McpFixture -State { param($State)
            $task = Get-FactoryTask $State $Id
            $task.launchCompletedAt = [DateTime]::UtcNow.AddSeconds(-$AgeSeconds).ToString('o')
            & $Change $task
        }
        $run = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1'),
            '-Repository', $repository, '-ClaudeCommand', $env:CLAUDE_FACTORY_CLAUDE_COMMAND, '-CodexCommand', $env:CLAUDE_FACTORY_CODEX_COMMAND)
        Assert-WorkerMcp ($run.exitCode -eq 0) "Reconciliation failed: $($run.output)"
        $state = Read-FactoryJson $context.statePath
        return [pscustomobject]@{
            task = Get-FactoryTask $state $Id
            events = @(Get-FactoryOperatorActionEvents $state (Read-FactoryJson $context.configPath) | Where-Object kind -in 'prompt-stall', 'stalled-launch', 'worker-session-blocked')
        }
    }
    $young = Get-McpReconciled 60
    Assert-WorkerMcp (-not $young.events.Count) 'An unapproved .mcp.json was reported before the launch deadline.'

    # An open dialog needs no deadline. Its text may name repository servers.
    $env:CLAUDE_FACTORY_TEST_WAITING_FOR = 'dialog open: approve secret-server'
    $dialog = Get-McpReconciled 60
    Assert-WorkerMcp ($dialog.events.Count -eq 1 -and $dialog.events[0].reason -match 'reports an open dialog before the first turn' -and
        -not $dialog.events[0].reason.Contains('secret-server')) "An open startup dialog was not reported at once: $($dialog.events[0].reason)"
    $env:CLAUDE_FACTORY_TEST_WAITING_FOR = $null

    foreach ($state in 'working', 'blocked') {
        $env:CLAUDE_FACTORY_TEST_AGENT_STATUS = $state
        $stalled = Get-McpReconciled 301 -Change { param($Task) $Task.backgroundSession.promptStall = $null }
        $event = $stalled.events[0]
        Assert-WorkerMcp ($stalled.events.Count -eq 1 -and $event.kind -eq 'prompt-stall' -and $event.humanDecision -and -not $event.aiActionable -and
            $event.command -eq "factory chat $($normal.id)" -and $event.reason.Contains($normal.id) -and $event.reason -match 'claude attach test1234' -and
            $event.reason -match 'claude stop test1234, then factory retry' -and $event.reason -match 'possible but not confirmed') "The $state consent wait has no actionable status: $($event.reason)"
        Assert-WorkerMcp ($stalled.task.status -eq 'running' -and -not $stalled.task.error) 'A suspected prompt changed the task state.'
    }
    $env:CLAUDE_FACTORY_TEST_AGENT_STATUS = $null
    $status = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'status', '-Repository', $repository, '-NoReconcile')
    Assert-WorkerMcp ($status.stdout -match 'SESSION BLOCKED' -and $status.stdout -match 'has not reached its worker prompt') "Text status hides the stalled launch: $($status.output)"

    # The same record explains the timeout that later fails and stops the session.
    $snapshot = Read-FactoryJson $context.statePath
    $expired = Get-McpReconciled 10800 -Change { param($Task)
        $old = [DateTime]::UtcNow.AddHours(-3).ToString('o')
        Set-FactoryProperty $Task 'launchStartedAt' $old
        foreach ($name in 'startedAt', 'lastActivityAt') { Set-FactoryProperty $Task.backgroundSession $name $old }
    }
    Assert-WorkerMcp ($expired.task.status -eq 'failed' -and $expired.task.error -match '^stalled, no activity since \S+Z\. Task \S+ has not reached its worker prompt\. No first turn' -and
        $expired.task.error -notmatch 'claude attach' -and $expired.task.backgroundSession.state -eq 'stopped') "The stall timeout lost its explanation: $($expired.task.error)"
    # Return the task and the fake session to the live state for the next case.
    Set-McpFixture -State { param($State) $State.tasks = $snapshot.tasks }
    [IO.File]::AppendAllText($env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE, "respawn`ttest1234`n")

    $transcripts = [IO.Directory]::CreateDirectory((Join-Path $env:CLAUDE_CONFIG_DIR "projects/$($normal.task.worktree -replace '[^a-zA-Z0-9]', '-')")).FullName
    $transcript = Join-Path $transcripts "$($normal.task.backgroundSession.sessionId).jsonl"
    [IO.File]::WriteAllText($transcript, '{"type":"mode"}')
    Assert-WorkerMcp ((Get-McpReconciled 301).events.Count -eq 1) 'Startup metadata was treated as a worker turn.'
    @{ type = 'user'; timestamp = Get-FactoryUtcTimestamp; message = @{ content = 'FACTORY_PROMPT_FILE=x' } } |
        ConvertTo-Json -Compress | Set-Content -LiteralPath $transcript
    $reached = Get-McpReconciled 301
    Assert-WorkerMcp (-not $reached.events.Count -and $reached.task.backgroundSession.promptReachedAt) 'The stall stayed after the worker reached its prompt.'

    # The advice depends on how this worker was launched.
    function New-McpStallTask {
        param([string]$Mode = 'project', [string]$Worktree = $repository, [string]$Rework)
        return [pscustomobject]@{
            id = 'advice'; status = 'running'; worktree = $Worktree; launchCompletedAt = [DateTime]::UtcNow.AddHours(-1).ToString('o'); reworkRequestedAt = $Rework
            backgroundSession = [pscustomobject]@{ id = 'bg'; sessionId = '22222222-2222-4333-8444-555555555555'; state = 'working'; mcpMode = $Mode; transcriptPath = '' }
        }
    }
    function Get-McpStallReason {
        param($Task)
        $null = Update-FactoryWorkerPromptStall $Task ([pscustomobject]@{ state = 'working' }) $false $false 300
        return [string](Get-FactoryNestedValue (Get-FactoryNestedValue $Task.backgroundSession 'promptStall') 'reason')
    }
    $reason = Get-McpStallReason (New-McpStallTask isolated)
    Assert-WorkerMcp ($reason -match 'isolation may not have applied' -and $reason -match 'workerMcpMode to project .*report' -and
        $reason -notmatch 'workerMcpMode to isolated') "An isolated stall suggests isolation again: $reason"
    $reason = Get-McpStallReason (New-McpStallTask isolated $env:CLAUDE_CONFIG_DIR)
    Assert-WorkerMcp ($reason -match 'has not reached' -and $reason -notmatch 'mcp') "An isolated stall without servers blames MCP: $reason"
    $reason = Get-McpStallReason (New-McpStallTask -Rework (Get-FactoryUtcTimestamp))
    Assert-WorkerMcp ($reason -match 'repeat the original instructions with /factory rework advice "INSTRUCTIONS"' -and
        $reason -notmatch 'factory retry') "A stalled rework would lose its instructions: $reason"

    # Claude shortens a long project folder name and appends a hash.
    $long = New-McpStallTask -Worktree (Join-Path $fixture ('long/' * 50))
    $folder = ($long.worktree.TrimEnd('\', '/') -replace '[^a-zA-Z0-9]', '-').Substring(0, 200) + '-1a2b3c'
    $longTranscript = Join-Path ([IO.Directory]::CreateDirectory((Join-Path $env:CLAUDE_CONFIG_DIR "projects/$folder")).FullName) "$($long.backgroundSession.sessionId).jsonl"
    [IO.File]::Copy($transcript, $longTranscript)
    Assert-WorkerMcp (-not (Get-McpStallReason $long) -and $long.backgroundSession.promptReachedAt) 'A turn in a shortened project folder was missed.'

    # A transcript that vanishes during the check counts as not reached.
    $long.backgroundSession = (New-McpStallTask).backgroundSession
    function Get-FactoryClaudeTranscriptActivity { param($Path) [IO.File]::Delete($Path) }
    Assert-WorkerMcp ((Get-McpStallReason $long) -and -not [IO.File]::Exists($longTranscript)) 'A vanished transcript was treated as a worker turn.'
    [IO.Directory]::Delete((Join-Path $env:CLAUDE_CONFIG_DIR 'projects'), $true)

    Complete-McpFixture
    Write-Output 'A launch without a worker turn is reported after its deadline and clears afterwards.'
} finally { Restore-McpEnvironment }
