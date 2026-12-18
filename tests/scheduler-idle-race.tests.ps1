#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-idle-race-' + [Guid]::NewGuid().ToString('N'))
$repo = Join-Path $fixture 'repository'
$privateHome = Join-Path $fixture 'private'
$previousHome = $env:CLAUDE_FACTORY_HOME
try {
    $null = New-Item -ItemType Directory -Path $repo -Force
    git -C $repo init --quiet
    if ($LASTEXITCODE) { throw 'Could not create the isolated repository.' }
    $env:CLAUDE_FACTORY_HOME = $privateHome
    $scripts = Join-Path $PluginRoot 'scripts'
    $ctx = & "$scripts/project-context.ps1" -Repository $repo -Initialize | ConvertFrom-Json -DateKind String
    $settings = Get-Content $ctx.configPath -Raw | ConvertFrom-Json -AsHashtable
    $settings.ciMonitoring = @{enabled=$false}
    $settings.asana = @{enabled=$false}
    $settings.rocks = @{enabled=$false}
    $settings.orchestrator = @{runtime='claude';attentionBridge=$false}
    $settings.allowedProviders = @('claude')
    $settings | ConvertTo-Json -Depth 20 | Set-Content $ctx.configPath

    $null = & "$scripts/enqueue-task.ps1" -Repository $repo -LocalText 'Synthetic idle race' -NoResume
    $null = . "$scripts/factory-scheduler.ps1" -Action status -Repository $repo -RuntimeHome $privateHome -ClaudeCommand unused
    $baseline = Read-FactoryJson $ctx.statePath
    $baseline.active = $true
    $baseline.paused = $false
    $baseline.tasks[0].status = 'awaiting-review'
    Set-FactoryProperty $baseline.tasks[0] 'reviewer' $null
    $baseline.tasks[0].commit = 'a' * 40
    $baseline.tasks[0].workerResult = @{commit=$baseline.tasks[0].commit; status='completed'}

    # Interleave the other writer after the tick has counted runnable work.
    # This runs the actual idle transition without relying on process timing.
    function Test-FactoryRockHasPendingWork {
        param($Config)
        if ($transition -eq 'unchanged') { return $false }
        $mutex = Enter-FactoryMutex -ProjectKey $ctx.projectKey
        try {
            $fresh = Read-FactoryJson $ctx.statePath
            if ($fresh.tasks[0].status -eq $transition) { return $false }
            $fresh.tasks[0].status = $transition
            $fresh.updatedAt = Get-FactoryUtcTimestamp
            $fresh.tasks[0].updatedAt = $fresh.updatedAt
            if ($transition -eq 'queued') {
                $fresh.tasks[0].reworkRequestedAt = $fresh.updatedAt
                $fresh.tasks[0].pendingInstructions = 'Add a regression test'
            } elseif ($transition -eq 'approved') {
                $fresh.tasks[0].approval = @{commit=$fresh.tasks[0].commit; source='operator'}
            } elseif ($transition -eq 'held') {
                # No runnable task remains, but this revision has not been evaluated yet.
                $fresh.tasks[0].holdReason = 'Operator requested a pause'
            }
            Write-FactoryJsonAtomic $ctx.statePath $fresh
        } finally {
            Exit-FactoryMutex $mutex
        }
        return $false
    }

    foreach ($transition in @('approved','queued','held','unchanged')) {
        $baseline.updatedAt = '2026-12-12T15:41:49.0000000Z'
        $setupLock = Enter-FactoryMutex -ProjectKey $ctx.projectKey
        try { Write-FactoryJsonAtomic $ctx.statePath $baseline }
        finally { Exit-FactoryMutex $setupLock }
        $tick = Invoke-SchedulerTick
        if ($tick.skipped -or $tick.errors.Count) { throw "Tick failed $($tick.errors)" }
        $saved = Read-FactoryJson $ctx.statePath
        if ($transition -eq 'unchanged') {
            if ($saved.active -or $tick.idleInvalidated) { throw 'Unchanged idle queue stayed active.' }
        } else {
            if ($saved.tasks[0].status -ne $transition -or -not $saved.active) {
                throw "A stale idle transition disabled concurrent $transition work."
            }
            if (-not $tick.idleInvalidated) { throw 'The daemon could sleep through the new work.' }
            if ($transition -eq 'held') {
                $nextTick = Invoke-SchedulerTick
                if ($nextTick.idleInvalidated -or (Read-FactoryJson $ctx.statePath).active) {
                    throw 'A stable held task kept the scheduler busy.'
                }
            }
        }
    }
    Write-Host 'Scheduler idle transition preserved concurrent GO and rework.'

    # A delivered rework retains the previous result. Cover both a fresh
    # timeout and a pending recovery saved by a previous scheduler.
    . (Join-Path $PSScriptRoot 'test-executable.ps1')
    $ClaudeCommand = Join-Path $fixture 'blocked.exe'
    Build-FactoryTestExecutable -OutputAssembly $ClaudeCommand -TypeDefinition @'
using System;
class Blocked {
    public static int Main(string[] args) {
        if (args.Length == 0 || args[0] != "agents") return 1;
        Console.WriteLine(@"[{""id"":""rework"",""state"":""blocked"",""waitingFor"":""permission prompt"",""pendingToolCall"":{""name"":""Bash""}},
            {""id"":""pending"",""state"":""blocked""},{""id"":""retry"",""state"":""blocked""}]");
        return 0;
    }
}
'@
    function Save-PromptFixture($State) {
        $lock = Enter-FactoryMutex -ProjectKey $ctx.projectKey
        try { Write-FactoryJsonAtomic $ctx.statePath $State }
        finally { Exit-FactoryMutex $lock }
    }
    $calls = [Collections.Generic.List[string]]::new()
    function Invoke-SchedulerChildJson {
        param($ScriptName, $Arguments)
        if ($ScriptName -eq 'reconcile-worker-sessions.ps1') {
            return & "$scripts/$ScriptName" -Repository $repo -ProjectContext $ctx -ClaudeCommand $ClaudeCommand |
                ConvertFrom-Json -DateKind String
        }
        if ($ScriptName -ne 'task-action.ps1') { throw "Unexpected child $ScriptName" }
        $calls.Add($Arguments[[array]::IndexOf($Arguments,'-TaskId') + 1])
        throw 'Synthetic failure stopping the blocked session.'
    }
    $now = [DateTime]::UtcNow
    $prompt = $baseline.tasks[0]
    $prompt.status = 'running'
    $prompt.attempts = 2
    $prompt.resultRecordedAt = $now.AddMinutes(-7).ToString('o')
    $prompt.reworkRequestedAt = $now.AddMinutes(-6).ToString('o')
    Set-FactoryProperty $prompt 'reworkInstructionsDeliveredAt' $now.AddMinutes(-5).ToString('o')
    $prompt.backgroundSession = @{ runtime='claude'; id='rework'; state='blocked'; blockedAt=$now.AddMinutes(-3).ToString('o') }
    $legacy = $prompt | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String
    $legacy.id = 'pending'
    $legacy.status = 'blocked'
    $legacy.backgroundSession.id = 'pending'
    Set-FactoryProperty $legacy 'permissionPromptRecovery' @{
        state='pending'; attempts=0; sessionId='pending'; pendingTool='Bash'; detectedAt=$now.ToString('o')
    }
    $baseline.tasks += $legacy

    # An unrelated recovery must still run. Once it fails, it is the only
    # remaining work and must keep the queue active through the delay.
    $baseline.tasks += [pscustomobject]@{
        id='retry'; title='Transient failure'; status='blocked'; attempts=1; worktree=$null; startMode='auto'
        backgroundSession=@{runtime='claude'; id='retry'; state='blocked'}
        permissionPromptRecovery=@{state='pending'; attempts=0; sessionId='retry'; pendingTool='Read'; detectedAt=$now.ToString('o')}
    }
    Save-PromptFixture $baseline
    foreach ($pass in 1,2) {
        $tick = Invoke-SchedulerTick
        $saved = Read-FactoryJson $ctx.statePath
        $recovery = $saved.tasks[2].permissionPromptRecovery
        if ($tick.errors.Count -or $saved.scheduler.failureCount -or $saved.scheduler.lastError -or
            -not $saved.active -or -not $tick.permissionPending -or
            $calls.Count -ne 1 -or $calls[0] -ne 'retry' -or $recovery.lastError -notmatch 'Synthetic failure' -or
            (ConvertTo-FactoryUtcDateTime $recovery.retryAfter) -le $now) {
            throw "Recovery failed the tick, went idle or retried during backoff on pass $pass. $($tick.errors)"
        }
        foreach ($task in $saved.tasks[0,1]) {
            if ($task.status -ne 'blocked' -or $task.permissionPromptRecovery.state -ne 'exhausted' -or
                $task.error -notmatch 'rework' -or $task.error -notmatch 'Bash' -or
                $task.commit -ne $prompt.commit -or $task.workerResult.commit -ne $prompt.commit -or
                $task.reworkRequestedAt -ne $prompt.reworkRequestedAt -or $task.pendingInstructions -or
                $task.reworkInstructionsDeliveredAt -ne $prompt.reworkInstructionsDeliveredAt -or
                $task.backgroundSession.id -ne $task.permissionPromptRecovery.sessionId) {
                throw "Recovery lost rework evidence or did not escalate $($task.id)."
            }
        }
        if ($pass -eq 1) {
            # A late child failure from an earlier attempt cannot use up the retry.
            $stale = (Read-FactoryJson $ctx.statePath).tasks[2]
            $stale.attempts--
            Save-SchedulerPermissionRecoveryFailure $stale 'Late failure' 1000
        }
    }
    $recovery.retryAfter = $now.AddMinutes(-1).ToString('o')
    Save-PromptFixture $saved
    $tick = Invoke-SchedulerTick
    $saved = Read-FactoryJson $ctx.statePath
    if ($tick.errors.Count -or $calls.Count -ne 2 -or $saved.active -or
        $saved.tasks[2].permissionPromptRecovery.state -ne 'exhausted') { throw 'Delayed recovery was not bounded.' }
    $events = (Read-FactoryJson $ctx.attentionPath).events
    foreach ($task in $saved.tasks) {
        $edges = @($events | Where-Object { $_.taskId -eq $task.id -and $_.kind -eq 'permission-prompt-exhausted' })
        if ($edges.Count -ne 1 -or -not $edges[0].humanDecision -or $edges[0].aiActionable -or $edges[0].audience -ne 'human') {
            throw "Expected a single human permission alert for $($task.id)."
        }
    }
    Write-Host 'Scheduler isolated permission recovery and respected the retry deadline.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
}
