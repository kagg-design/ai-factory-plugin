#requires -Version 7.6
# One-shot administrative boundary. The browser supplies a project key, never
# a path, executable, provider, session ID, command line or redirect target.
param(
    [ValidateSet('list','start','stop','terminal','chat','provider-start','provider-stop',
        'scheduler-start','scheduler-stop','scheduler-restart')][string]$Action = 'list',
    [string]$ProjectId = ''
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'orchestrator-session.ps1')
. (Join-Path $PSScriptRoot 'orchestrator-name.ps1')
. (Join-Path $PSScriptRoot 'factory-status-json.ps1')
. (Join-Path $PSScriptRoot 'codex-runtime.ps1')
. (Join-Path $PSScriptRoot 'codex-orchestrator.ps1')
$consoleRoot = Split-Path -Parent $PSScriptRoot

function Get-ConsoleProject {
    param($Entry, [switch]$Verify)
    $state = Read-FactoryJson (Join-Path $Entry.projectData 'state.json')
    if ($null -eq $state.PSObject.Properties['tasks']) { throw 'Invalid factory state.' }
    $repo = Resolve-FactoryStatusRepository $Entry.projectKey $Entry.projectData $state
    if (-not $repo -or -not (Test-Path -LiteralPath $repo -PathType Container)) { throw 'Missing repository.' }
    $ctx = New-FactoryStatusContext $Entry $repo $consoleRoot
    if ($Verify) {
        # Git may resolve a path to another checkout after a move. Never initialize it.
        $ctx = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $repo | ConvertFrom-Json
        if ($ctx.projectKey -cne $Entry.projectKey -or -not (Test-FactorySamePath $ctx.projectData $Entry.projectData) -or
            -not (Test-FactorySamePath $ctx.repositoryRoot $repo)) { throw 'Factory identity changed.' }
    }
    $config = Read-FactoryJson $ctx.configPath
    $runtime = (Get-FactoryRuntimeSelection $config).orchestrator
    $pending = (Test-Path -LiteralPath (Get-FactoryOrchestratorRotationPendingPath $ctx $runtime)) -or
        ($runtime -eq 'claude' -and (Test-Path -LiteralPath (Join-Path $ctx.projectData 'orchestrator-launch.json')))
    [pscustomobject]@{ context=$ctx; config=$config; runtime=$runtime; pending=$pending }
}

function Enter-ConsoleSession {
    param([string]$Key)
    # Same ownership as start-factory. Never wait for the lifetime of a TUI.
    $mutex = [Threading.Mutex]::new($false, "Local\ClaudeFactorySession-$Key")
    try {
        if ($mutex.WaitOne(0)) { return $mutex }
    } catch [Threading.AbandonedMutexException] { return $mutex }
    $mutex.Dispose()
    return $null
}

function Test-ConsoleAttached {
    param([string]$Key)
    # A status probe must not take the mutex away from a concurrent start.
    $mutex = $null
    if (-not [Threading.Mutex]::TryOpenExisting("Local\ClaudeFactorySession-$Key", [ref]$mutex)) { return $false }
    $mutex.Dispose()
    return $true
}

function Get-ConsoleCodexStatus {
    param($Context)
    $server = Get-FactoryCodexSharedServerStatus -CodexCommand codex -RuntimeHome $Context.runtimeHome
    if (-not $server.alive) { return 'offline' }
    if ($server.endpoint -notmatch '^ws://127\.0\.0\.1:\d+/?$') { return 'unknown' }
    try {
        $remote = Get-FactoryCodexSharedRemoteControlStatus -CodexCommand codex -RuntimeHome $Context.runtimeHome -Endpoint $server.endpoint
        if ($remote.status -in @('connected','connecting','disabled','disconnected')) { return $remote.status }
    } catch {}
    return 'unknown'
}

function Get-ConsoleLaunchList {
    param([object[]]$Entries)
    $agents = $null
    $servers = @{}
    foreach ($entry in $Entries) {
        try {
            $project = Get-ConsoleProject $entry
            $ctx = $project.context
            $attached = Test-ConsoleAttached $entry.projectKey
            $scheduler = Get-FactoryNestedValue $project.config 'nativeScheduler'
            $record = [ordered]@{
                projectId=$entry.projectKey; runtime=$project.runtime; attached=$attached; pending=$project.pending
                schedulerEnabled=[bool](Get-FactoryNestedValue $scheduler 'enabled' $true)
                schedulerAuto=[bool](Get-FactoryNestedValue $scheduler 'startWithOrchestrator' $true)
                process='unknown'
                remote='unknown'; canChat=$false
            }
            if ($project.runtime -eq 'claude' -and -not $project.pending) {
                if ($null -eq $agents) {
                    try { $agents = @(Get-FactoryClaudeAgentRows -ClaudeCommand claude) } catch { $agents = @() }
                }
                $info = Get-FactoryClaudeRemoteControlStatus -Context $ctx -Config $project.config -AgentRows $agents
                if ($info) {
                    $record.process = $info.processState
                    $record.canChat = $info.processState -in @('running','stopped')
                    if ($info.processState -eq 'stopped') { $record.remote='offline' }
                    elseif ($info.processState -eq 'running' -and $info.url) { $record.remote='link available' }
                } elseif (-not $attached) { $record.process='not started' }
            } elseif ($project.runtime -eq 'codex' -and -not $project.pending) {
                $saved = Get-FactoryOrchestratorIdentityPath $ctx 'codex'
                if (Test-Path -LiteralPath $saved) {
                    $identity = Read-FactoryJson $saved
                    $record.canChat = (Get-FactoryNestedValue $identity 'backend') -eq 'shared-app-server' -and
                        [bool](Get-FactoryNestedValue $identity 'sessionId') -and (Test-FactorySamePath $identity.repositoryRoot $ctx.repositoryRoot)
                }
                if (-not $servers.ContainsKey($ctx.runtimeHome)) { $servers[$ctx.runtimeHome] = Get-ConsoleCodexStatus $ctx }
                $record.remote = $servers[$ctx.runtimeHome]
                if ($record.canChat) {
                    $record.process = if ($record.remote -eq 'offline') { 'saved thread' } else {
                        try { Get-ConsoleCodexThreadState $ctx $identity } catch { 'unknown' }
                    }
                } elseif (-not (Test-Path -LiteralPath $saved)) { $record.process='not started' }
            } elseif ($project.runtime -eq 'google' -and -not $project.pending) {
                $saved = Get-FactoryOrchestratorIdentityPath $ctx 'google'
                $record.process = if ($attached) { 'interactive' } elseif (Test-Path -LiteralPath $saved) { 'on demand' } else { 'not started' }
            }
            $record
        } catch { continue } # One bad record cannot disable the other cards.
    }
}

function New-ConsoleTerminalArguments {
    param($Context, [string]$Title, [string]$Shell)
    $label = ($Title -replace '[^\p{L}\p{N} ._-]', '_').Trim()
    if (-not $label -or $label.StartsWith('-')) { $label = $Context.projectKey }
    # wt splits commands on semicolons even in an argument list. There is no shell.
    $arguments = @('-w','Factory','new-tab','--title',$label,'--suppressApplicationTitle','-d',$Context.repositoryRoot,
        $Shell,'-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $consoleRoot 'start-factory.ps1'),
        '-Repository',$Context.repositoryRoot,'-RuntimeHome',$Context.runtimeHome,'-ConsoleProjectId',$Context.projectKey)
    foreach ($arg in $arguments) { if ($arg -match '[;"\x00-\x1f]') { throw 'Unsupported Windows Terminal path.' } }
    $arguments
}

function Start-ConsoleTerminal {
    param($Project)
    $ctx = $Project.context
    if (Test-ConsoleAttached $ctx.projectKey) { return @{ state='attached' } }
    $title = Get-FactoryOrchestratorAlias -Config $Project.config -Context $ctx
    $info = [Diagnostics.ProcessStartInfo]::new((Get-Command wt.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source)
    $info.UseShellExecute = $false
    foreach ($arg in (New-ConsoleTerminalArguments $ctx $title (Join-Path $PSHOME 'pwsh.exe'))) { $info.ArgumentList.Add($arg) }
    $wt = [Diagnostics.Process]::Start($info)
    try {
        # wt exits after routing a request. The project session mutex confirms
        # that the actual launcher took ownership, even in an existing window.
        $deadline = [DateTime]::UtcNow.AddSeconds(25)
        do {
            if ($wt.HasExited -and $wt.ExitCode -ne 0) { break }
            if (Test-ConsoleAttached $ctx.projectKey) { return @{ state='starting' } }
            Start-Sleep -Milliseconds 250
        } while ([DateTime]::UtcNow -lt $deadline)
        return @{ error='Windows Terminal did not confirm startup. Check the Factory window and refresh before retrying.' }
    } finally { $wt.Dispose() }
}

function Open-ConsoleChat {
    param($Project)
    $ctx = $Project.context
    $owner = Enter-ConsoleSession $ctx.projectKey
    try {
        # Neither path starts the scheduler, changes a pause, sends a prompt,
        # creates a conversation, or attaches a terminal.
        if ($Project.runtime -eq 'codex') {
            if ($owner) {
                $command = Resolve-FactoryCodexCommand -Config $Project.config
                Start-FactoryCodexOrchestrator -CodexCommand $command -PluginRoot $consoleRoot -Context $ctx -WakeOnly -ExitCodeVariableName unused *> $null
            }
            return @{ state='codex'; remote=(Get-ConsoleCodexStatus $ctx) }
        }
        if ($Project.runtime -ne 'claude') { return @{ error='This provider requires a local terminal.' } }
        $rows = @(Get-FactoryClaudeAgentRows -ClaudeCommand claude)
        $info = Get-FactoryClaudeRemoteControlStatus -Context $ctx -Config $Project.config -AgentRows $rows
        if (-not $info -or $info.processState -eq 'unknown') { return @{ error='No verified Claude session. Check the project locally with factory status.' } }
        $backgroundId = $info.backgroundId
        if ($info.processState -eq 'stopped') {
            if (-not $owner) { return @{ error='A terminal already owns this session. Check it locally.' } }
            $row = @($rows | Where-Object { (Get-FactoryNestedValue $_ 'id') -ceq $backgroundId })
            if ($row.Count -ne 1) { throw 'Ambiguous background session.' }
            $null = Resume-FactoryClaudeBackgroundOrchestrator -ClaudeCommand claude -Context $ctx -Row $row[0] -Name $row[0].name
        }
        # The job file may still contain the last URL while the process is stopped.
        # Re-read it after respawn, and only for the verified live row.
        $until = [DateTime]::UtcNow.AddSeconds(10)
        do {
            $info = Get-FactoryClaudeRemoteControlStatus -Context $ctx -Config $Project.config
            if ($info -and $info.backgroundId -ceq $backgroundId -and $info.processState -eq 'running' -and $info.url) {
                return @{ state='link'; url=$info.url }
            }
            Start-Sleep -Milliseconds 500
        } while ([DateTime]::UtcNow -lt $until)
        return @{ error='No live Claude link was confirmed. Check /remote-control in the local session.' }
    } finally {
        if ($owner) { $owner.ReleaseMutex(); $owner.Dispose() }
    }
}

function Invoke-ConsoleScheduler {
    param($Project, [ValidateSet('start','stop','restart')][string]$Operation)
    $ctx = $Project.context
    $result = & (Join-Path $consoleRoot 'scripts/factory-scheduler.ps1') -Action $Operation -Repository $ctx.repositoryRoot -RuntimeHome $ctx.runtimeHome |
        ConvertFrom-Json -DateKind String
    if ($null -eq $result -or (Get-FactoryNestedValue $result 'stopping' $false) -or
        [bool]$result.scheduler.running -ne ($Operation -ne 'stop')) {
        throw 'Scheduler transition not confirmed.'
    }
}

function Start-ConsoleBackground {
    param($Project, [bool]$WithScheduler)
    $ctx = $Project.context
    if (-not (Test-ConsoleAttached $ctx.projectKey)) {
        # Use the same startup checks, IDE projects and resume logic as the
        # CLI, without attaching a client or launching a second scheduler.
        & (Join-Path $consoleRoot 'start-factory.ps1') -Repository $ctx.repositoryRoot -RuntimeHome $ctx.runtimeHome `
            -ConsoleProjectId $ctx.projectKey -ConsoleBackground *> $null
        if ($LASTEXITCODE -ne 0) { throw 'Background startup failed.' }
    }
    $scheduler = Get-FactoryNestedValue $Project.config 'nativeScheduler'
    if ($WithScheduler -and (Get-FactoryNestedValue $scheduler 'enabled' $true) -and
        (Get-FactoryNestedValue $scheduler 'startWithOrchestrator' $true)) {
        try { Invoke-ConsoleScheduler $Project 'start' }
        catch { return @{ error='Provider ready, but scheduler startup was not confirmed. Check scheduler status.' } }
        return @{ state='started' }
    }
    return @{ state='provider-ready' }
}

# A Codex server may serve several factories. Only the exact saved thread
# can be interrupted. Never stop the shared server, archive or fork a thread.
function Get-ConsoleCodexThreadState {
    param($Context, $Identity, [switch]$Interrupt)
    $id = [string](Get-FactoryNestedValue $Identity 'sessionId')
    if (-not $id -or (Get-FactoryNestedValue $Identity 'backend') -ne 'shared-app-server' -or
        -not (Test-FactorySamePath $Identity.repositoryRoot $Context.repositoryRoot)) { throw 'Unverified Codex identity.' }
    $server = Get-FactoryCodexSharedServerStatus -CodexCommand codex -RuntimeHome $Context.runtimeHome
    if (-not $server.alive) { return 'saved thread' }
    if ($server.endpoint -notmatch '^ws://127\.0\.0\.1:\d+/?$') { throw 'Unexpected shared endpoint.' }
    $client = Start-FactoryCodexAppServerClient -CodexCommand codex -WorkingDirectory $Context.repositoryRoot -Endpoint $server.endpoint
    try {
        Initialize-FactoryCodexAppServerClient -Client $client
        $sent = $false
        $needTurn = $false
        $until = [DateTime]::UtcNow.AddSeconds(10)
        do {
            $request = Send-FactoryCodexAppServerRequest -Client $client -Method 'thread/read' -Params @{
                threadId=$id; includeTurns=$needTurn
            }
            $read = Receive-FactoryCodexAppServerResponse -Client $client -RequestId $request -TimeoutSeconds 10
            $thread = $read.thread
            if ($thread.id -cne $id -or -not (Test-FactorySamePath $thread.cwd $Context.repositoryRoot)) { throw 'Wrong Codex thread.' }
            $status = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $thread 'status') 'type')
            if ($status -in @('idle','notLoaded')) { return 'idle' }
            if ($status -ne 'active') { throw 'Unknown Codex thread state.' }
            if (-not $Interrupt) { return 'working' }
            if (-not $sent) {
                if (-not $needTurn) { $needTurn=$true; continue }
                $turns = @($thread.turns | Where-Object status -eq 'inProgress')
                if ($turns.Count -ne 1 -or -not $turns[0].id) { throw 'No unique active turn.' }
                $request = Send-FactoryCodexAppServerRequest -Client $client -Method 'turn/interrupt' -Params @{
                    threadId=$id; turnId=$turns[0].id
                }
                $null = Receive-FactoryCodexAppServerResponse -Client $client -RequestId $request -TimeoutSeconds 10
                $sent = $true
                $needTurn = $false
            }
            Start-Sleep -Milliseconds 250
        } while ([DateTime]::UtcNow -lt $until)
        throw 'Codex interrupt not confirmed.'
    } finally { Stop-FactoryCodexAppServerClient -Client $client }
}

function Stop-ConsoleProvider {
    param($Project, [bool]$Attached)
    $ctx = $Project.context
    $path = Get-FactoryOrchestratorIdentityPath $ctx $Project.runtime
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        if ($Attached) { throw 'Terminal session has no saved identity.' }
        return
    }
    if ($Project.runtime -eq 'codex') {
        $null = Get-ConsoleCodexThreadState $ctx (Read-FactoryJson $path) -Interrupt
    } elseif ($Project.runtime -eq 'claude') {
        $identity = Read-FactoryJson $path
        $rows = @(Get-FactoryClaudeAgentRows -ClaudeCommand claude)
        $info = Get-FactoryClaudeRemoteControlStatus -Context $ctx -Config $Project.config -AgentRows $rows
        if (-not $info -or $info.processState -eq 'unknown' -or -not $identity.backgroundId -or
            $identity.backgroundId -cne $info.backgroundId -or
            @($rows | Where-Object { (Get-FactoryNestedValue $_ 'id') -ceq $info.backgroundId }).Count -ne 1) {
            throw 'No unique verified Claude session.'
        }
        if ($info.processState -eq 'running') {
            Stop-FactoryClaudeSessionAndWait -ClaudeCommand claude -BackgroundId $info.backgroundId
        }
    }
    # Gemini has no resident agent outside its interactive terminal.
}

function Stop-ConsoleBackground {
    param($Project, [bool]$WithScheduler)
    $ctx = $Project.context
    $owner = Enter-ConsoleSession $ctx.projectKey
    try {
        if (-not $owner -and $Project.runtime -ne 'claude') {
            return @{ error='Close this factory terminal first, then retry. Nothing was stopped.' }
        }
        if ($WithScheduler) {
            Invoke-ConsoleScheduler $Project 'stop'
            # Never stop a worker behind its back or orphan an active task.
            if ((Get-FactoryLaunchedWorkerCount -State (Read-FactoryJson $ctx.statePath)) -gt 0) {
                return @{ error='Scheduler stopped. Active workers were left running. After they finish, stop the provider separately if needed.' }
            }
        }
        try { Stop-ConsoleProvider $Project (-not $owner) }
        catch {
            $prefix = if ($WithScheduler) { 'Scheduler stopped. ' } else { '' }
            return @{ error=$prefix + 'Could not confirm the provider stopped. Check the saved session with factory status.' }
        }
        return @{ state=if ($WithScheduler) { 'stopped' } else { 'provider-stopped' } }
    } finally {
        if ($owner) { $owner.ReleaseMutex(); $owner.Dispose() }
    }
}

function Invoke-ConsoleLauncher {
    $homes = @(Get-FactoryStatusRuntimeHomes $consoleRoot)
    $entries = (Get-FactoryStatusProjectEntries -RuntimeHomes $homes).entries
    if ($Action -eq 'list') { return @{ projects=@(Get-ConsoleLaunchList $entries) } }
    $match = @($entries | Where-Object { $_.projectKey -ceq $ProjectId })
    if ($match.Count -ne 1 -or $ProjectId -cnotmatch '^[a-zA-Z0-9._-]+-[a-f0-9]{8}\z') { return @{ error='Unknown factory.' } }
    $project = Get-ConsoleProject $match[0] -Verify
    if ($Action -in @('scheduler-start','scheduler-stop','scheduler-restart')) {
        Invoke-ConsoleScheduler $project $Action.Substring('scheduler-'.Length)
        return @{ state=$Action }
    }
    if ($project.pending) { return @{ error='Resolve the pending launch or rotation in PowerShell first.' } }
    switch ($Action) {
        'terminal' { return Start-ConsoleTerminal $project }
        'chat' { return Open-ConsoleChat $project }
        { $_ -in @('start','provider-start') } { return Start-ConsoleBackground $project ($Action -eq 'start') }
        { $_ -in @('stop','provider-stop') } { return Stop-ConsoleBackground $project ($Action -eq 'stop') }
        default { throw 'Unknown action.' }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { $result = Invoke-ConsoleLauncher }
    catch {
        # No raw diagnostics, tokens, provider output or conversation IDs over HTTP.
        $result = @{ error=if ($Action -eq 'terminal') { 'Check Windows Terminal (wt.exe), the repository and factory status.' }
            elseif ($Action -like 'scheduler-*' -or $Action -eq 'stop') { 'Scheduler change not confirmed. Check factory scheduler status.' }
            elseif ($Action -in @('start','provider-start')) { 'Background startup failed. Check factory status or open the terminal for details.' }
            else { 'Could not verify the saved factory session. Check factory status locally.' } }
    }
    $result | ConvertTo-Json -Compress -Depth 5
}
