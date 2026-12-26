#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/console-launch.ps1')
function Assert-Launcher([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }

# Isolate even the Git checkout and provider listing. Only the provider boundary
# is faked, so the real transcript checks and exact-session receipt still run.
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('console-launch-' + [guid]::NewGuid().ToString('N'))
$repo = Join-Path $fixture 'my repo'
$oldHome = $env:CLAUDE_FACTORY_HOME
$oldConfig = $env:CLAUDE_CONFIG_DIR
try {
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'private'
    $env:CLAUDE_CONFIG_DIR = Join-Path $fixture 'provider'
    $null = New-Item -ItemType Directory -Path $repo -Force
    & git init -q $repo
    if ($LASTEXITCODE) { throw 'Fixture git init failed.' }
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize | ConvertFrom-Json
    $state = Read-FactoryJson $context.statePath
    $state.paused = $true
    $lock = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $state } finally { Exit-FactoryMutex $lock }
    $ProjectId = $context.projectKey
    # End-to-end through the same non-interactive entry point used by Node.
    # A Gemini session needs no credentials or model call until the first prompt.
    $cfg = Read-FactoryJson $context.configPath
    $original = [IO.File]::ReadAllText($context.configPath)
    $cfg.orchestrator.runtime = 'google'
    $cfg.orchestrator.model = 'gemini-4-neon'
    Set-FactoryProperty $cfg 'activeRuntimes' ([pscustomobject]@{orchestrator='google';worker='claude';model='gemini-4-neon'})
    $cfg.googleCloud.projectId = 'factory-synthetic-pilot'
    $cfg.googleCloud.location = 'eu'
    $cfg.ide.phpstormWorktreeProject = $false
    $cfg.nativeScheduler.enabled = $true
    $cfg.nativeScheduler.startWithOrchestrator = $true
    Write-FactoryJsonAtomic $context.configPath $cfg
    $googleId = [guid]::NewGuid().ToString('N')
    Write-FactoryOrchestratorIdentity -Path (Get-FactoryOrchestratorIdentityPath $context 'google') -RepositoryRoot $repo -Name 'Factory example' -SessionId $googleId
    Write-FactoryJsonAtomic (Join-Path $context.sessionsPath "google-orchestrator-$googleId.json") ([pscustomobject]@{version=1;contents=@();pendingRequestId=$null})
    Assert-Launcher ((Get-FactoryRuntimeSelection (Read-FactoryJson $context.configPath)).orchestrator -eq 'google') 'Fixture must use only Gemini'
    function Invoke-LauncherFixture([string]$Operation) {
        $out = & pwsh -NoProfile -NonInteractive -File (Join-Path $PluginRoot 'scripts/console-launch.ps1') -Action $Operation -ProjectId $ProjectId
        $result = $out | ConvertFrom-Json
        Assert-Launcher ($LASTEXITCODE -eq 0 -and $result.PSObject.Properties['state']) "Unexpected $Operation reply: $out"
        $result.state
    }
    try {
        Assert-Launcher ((Invoke-LauncherFixture 'start') -eq 'started') 'Background start did not start the scheduler'
        $identity = Get-FactoryOrchestratorIdentityPath $context 'google'
        $saved = (Read-FactoryJson $identity).sessionId
        $first = (Read-FactoryJson $context.statePath).scheduler.pid
        Assert-Launcher ($first -gt 0 -and -not (Test-ConsoleAttached $ProjectId)) 'Background start attached a terminal or lost its scheduler'
        Assert-Launcher ((Invoke-LauncherFixture 'scheduler-restart') -eq 'scheduler-restart') 'Native restart failed'
        $second = (Read-FactoryJson $context.statePath).scheduler.pid
        Assert-Launcher ($second -gt 0 -and $second -ne $first) 'Restart kept the old scheduler'
        Assert-Launcher ((Invoke-LauncherFixture 'stop') -eq 'stopped') 'Stop factory failed'
        $snapshot = Read-FactoryJson $context.statePath
        Assert-Launcher ($snapshot.paused -and -not $snapshot.scheduler.pid -and (Read-FactoryJson $identity).sessionId -eq $saved) 'Stop changed the pause, lost history or left the scheduler running'
        Assert-Launcher ((Invoke-LauncherFixture 'provider-start') -eq 'provider-ready' -and -not (Read-FactoryJson $context.statePath).scheduler.pid) 'Provider-only startup launched the scheduler'
        Assert-Launcher ((Invoke-LauncherFixture 'scheduler-start') -eq 'scheduler-start') 'Scheduler-only start failed'
        Assert-Launcher ((Invoke-LauncherFixture 'scheduler-stop') -eq 'scheduler-stop' -and (Read-FactoryJson $identity).sessionId -eq $saved) 'Scheduler-only stop changed the session'
    } finally {
        $null = & (Join-Path $PluginRoot 'scripts/factory-scheduler.ps1') -Action stop -Repository $repo -RuntimeHome $env:CLAUDE_FACTORY_HOME
        [IO.File]::WriteAllText($context.configPath, $original)
    }
    $before = [IO.File]::ReadAllText($context.statePath)
    $sessionId = [guid]::NewGuid().ToString()
    $transcript = Join-Path $fixture "$sessionId.jsonl"
    Write-FactoryOrchestratorIdentity -Path (Join-Path $context.projectData 'orchestrator-session.json') -RepositoryRoot $repo -Name 'Factory example' -SessionId $sessionId -BackgroundId 'bg123'
    $script:agent = [pscustomobject]@{ id='bg123'; kind='background'; sessionId=$sessionId; cwd=$repo; state='stopped'
        name='Factory example'; pid=0; transcriptPath=$transcript; remoteControlUrl='https://claude.ai/code/session_old' }
    $script:respawns = 0
    function Get-FactoryClaudeAgentRows { param($ClaudeCommand) return $script:agent }
    function Invoke-FactoryNativeProcess {
        param($Command,$Arguments,$WorkingDirectory)
        Assert-Launcher ($Command -eq 'claude' -and ($Arguments -join ' ') -ceq 'respawn bg123' -and $WorkingDirectory -eq $repo) 'Unexpected command'
        $script:respawns++
        $script:agent.pid = $PID
        $script:agent.state = 'working'
        $script:agent.remoteControlUrl = 'https://claude.ai/code/session_live'
        return @{ exitCode=0 }
    }
    $entries = (Get-FactoryStatusProjectEntries @($env:CLAUDE_FACTORY_HOME)).entries
    $list = @(Get-ConsoleLaunchList $entries)
    Assert-Launcher ($list.Count -eq 1 -and $list[0].remote -eq 'offline' -and $list[0].canChat) 'Stopped chat must be wakeable, not online'
    Assert-Launcher (($list | ConvertTo-Json) -notmatch 'session_old') 'Old links must not escape'
    $Action = 'chat'
    $reason = ''
    try { $null = Invoke-ConsoleLauncher } catch { $reason = $_.Exception.Message }
    Assert-Launcher ($reason -match 'transcript' -and !$script:respawns) "Missing history was accepted: $reason"
    [IO.File]::WriteAllText($transcript, '{}')
    $live = Invoke-ConsoleLauncher
    Assert-Launcher ($live.url -ceq 'https://claude.ai/code/session_live') 'Wake followed a stale URL'
    $null = Invoke-ConsoleLauncher
    Assert-Launcher ($script:respawns -eq 1) 'Duplicate wake'
    Assert-Launcher ([IO.File]::ReadAllText($context.statePath) -ceq $before) 'Wake changed the paused queue'
    $script:operations = [Collections.Generic.List[string]]::new()
    function Invoke-ConsoleScheduler {
        param($Project,$Operation)
        Assert-Launcher ($Project.context.projectKey -eq $ProjectId) 'Wrong scheduler target'
        $script:operations.Add($Operation)
    }
    function Stop-FactoryClaudeSessionAndWait {
        param($ClaudeCommand,$BackgroundId)
        Assert-Launcher ($ClaudeCommand -eq 'claude' -and $BackgroundId -ceq 'bg123') 'Unverified Claude stop'
        $script:operations.Add('stop-claude')
        $script:agent.state='stopped'
        $script:agent.pid=0
    }
    $Action = 'scheduler-restart'
    Assert-Launcher ((Invoke-ConsoleLauncher).state -eq 'scheduler-restart') 'Scheduler restart failed'
    Assert-Launcher (($script:operations -join ',') -eq 'restart') 'Restart touched the provider'
    $Action = 'stop'
    & {
        function Get-FactoryLaunchedWorkerCount { return 1 }
        Assert-Launcher ((Invoke-ConsoleLauncher).error -match 'Active workers') 'Full stop concealed active work'
        Assert-Launcher (($script:operations -join ',') -eq 'restart,stop') 'Stop interrupted active work'
    }
    $script:operations.Clear()
    Assert-Launcher ((Invoke-ConsoleLauncher).state -eq 'stopped') 'Stop factory failed'
    Assert-Launcher (($script:operations -join ',') -eq 'stop,stop-claude') 'Stop did not drain scheduler before stopping the saved provider'
    $Action = 'provider-stop'
    $null = Invoke-ConsoleLauncher
    Assert-Launcher ($script:operations.Count -eq 2) 'Repeated stop was not idempotent'
    Assert-Launcher ([IO.File]::ReadAllText($context.statePath) -ceq $before -and (Test-Path $transcript)) 'Stop lost paused queue or conversation'
    $script:agent.cwd = $fixture
    Assert-Launcher ([bool](Invoke-ConsoleLauncher).error) 'Wrong repository accepted'
    Assert-Launcher ($script:operations.Count -eq 2) 'Foreign orchestrator stopped'
    $Action = 'chat'
    Assert-Launcher ([bool](Invoke-ConsoleLauncher).error) 'Foreign chat accepted'
    # A shared Codex server may have many other factories. Interrupt the
    # verified turn only, and observe it going idle before acknowledging.
    $script:turnActive = $true
    $script:turnCwd = $repo
    function Get-FactoryCodexSharedServerStatus { @{alive=$true;endpoint='ws://127.0.0.1:12345'} }
    function Start-FactoryCodexAppServerClient { @{ transport='fake' } }
    function Initialize-FactoryCodexAppServerClient {}
    function Stop-FactoryCodexAppServerClient {}
    function Send-FactoryCodexAppServerRequest {
        param($Client,$Method,$Params)
        Assert-Launcher ($Params.threadId -ceq 'thread1') 'Wrong Codex thread requested'
        if ($Method -eq 'turn/interrupt') {
            Assert-Launcher ($Params.turnId -ceq 'turn1') 'Wrong active turn interrupted'
            $script:turnActive=$false
        } else { Assert-Launcher ($Method -eq 'thread/read') 'Unexpected Codex action' }
        return $Method
    }
    function Receive-FactoryCodexAppServerResponse {
        param($Client,$RequestId)
        if ($RequestId -eq 'turn/interrupt') { return @{} }
        [pscustomobject]@{thread=[pscustomobject]@{ id='thread1'; cwd=$script:turnCwd
            status=[pscustomobject]@{type=if ($script:turnActive) {'active'} else {'idle'}}
            turns=@([pscustomobject]@{id='turn1';status='inProgress'}) }}
    }
    $thread = [pscustomobject]@{sessionId='thread1';backend='shared-app-server';repositoryRoot=$repo}
    Assert-Launcher ((Get-ConsoleCodexThreadState $context $thread) -eq 'working' -and $script:turnActive) 'Status interrupted an active turn'
    $script:turnCwd = $fixture
    $refused = $false
    try { Get-ConsoleCodexThreadState $context $thread -Interrupt } catch { $refused = $true }
    Assert-Launcher ($refused -and $script:turnActive) 'Foreign Codex conversation changed'
    $script:turnCwd = $repo
    Assert-Launcher ((Get-ConsoleCodexThreadState $context $thread -Interrupt) -eq 'idle' -and -not $script:turnActive) 'Targeted turn stop failed'
    $argv = @(New-ConsoleTerminalArguments $context 'example; new-tab' 'pwsh.exe')
    $existing = Enter-ConsoleSession $ProjectId
    try {
        $result = Start-ConsoleTerminal ([pscustomobject]@{context=$context})
        Assert-Launcher ($result.state -eq 'attached') 'Double click was not deduplicated'
    } finally { $existing.ReleaseMutex(); $existing.Dispose() }
    Assert-Launcher (($argv[0..2] -join ' ') -eq '-w Factory new-tab' -and $argv -contains $repo -and
        $argv[-1] -eq $ProjectId -and -not ($argv -match ';')) 'Terminal arguments are not isolated'
    $context.repositoryRoot += ';nt'
    $refused = $false
    try { $null = New-ConsoleTerminalArguments $context 'example' 'pwsh.exe' } catch { $refused = $true }
    Assert-Launcher $refused 'Terminal command separator accepted'
    $Action = 'start'
    $ProjectId = 'unknown-00000000'
    Assert-Launcher ([bool](Invoke-ConsoleLauncher).error) 'Missing factory started'
    Write-Output 'Console launcher checks passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $oldHome
    $env:CLAUDE_CONFIG_DIR = $oldConfig
    if ((Split-Path $fixture -Leaf) -match '^console-launch-[a-f0-9]{32}$' -and (Test-Path -LiteralPath $fixture)) {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
