#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts/worker-event.ps1')
. (Join-Path $PluginRoot 'scripts/orchestrator-session.ps1')
. (Join-Path $PluginRoot 'scripts/google-orchestrator.ps1')
. (Join-Path $PluginRoot 'scripts/attention-state.ps1')
. (Join-Path $PluginRoot 'scripts/google-attention.ps1')

function Assert-GooglePilot([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Write-GoogleFixtureState($Context, $State) {
    $mutex = Enter-FactoryMutex $Context.projectKey
    try { Write-FactoryJsonAtomic $Context.statePath $State }
    finally { Exit-FactoryMutex $mutex }
}

$googleConfig = [pscustomobject]@{
    googleCloud = [pscustomobject]@{ projectId = 'factory-synthetic-pilot'; location = 'us-central1' }
}
Assert-GooglePilot ((Get-FactoryGoogleSettings $googleConfig 'gemini-4-neon').authMode -eq 'gcloud-cli') 'Google configurations without an auth mode should use the gcloud session.'
Set-FactoryProperty $googleConfig.googleCloud 'authMode' 'adc'
Assert-GooglePilot ((Get-FactoryGoogleSettings $googleConfig 'gemini-4-neon').authMode -eq 'adc') 'An explicit ADC credential source was ignored.'
& {
    function Get-Command {
        param($Name, $ErrorAction)
        if ($Name -ne 'gcloud') { throw "Unexpected command: $Name" }
        [pscustomobject]@{ CommandType = 'ExternalScript'; Source = 'fixture-gcloud.ps1' }
    }

    function Invoke-FactoryNativeProcess {
        param($Command, $Arguments, $TimeoutSeconds, [switch]$KillProcessTreeOnTimeout)
        $actualArgs = $Arguments -join ' '
        Assert-GooglePilot ($actualArgs -eq $expectedArgs) "Unexpected gcloud arguments: $actualArgs"
        [pscustomobject]@{ stdout = 'fixture-token'; exitCode = 0 }
    }

    $expectedArgs = '-NoProfile -File fixture-gcloud.ps1 auth print-access-token --quiet'
    Assert-GooglePilot ((Get-FactoryGoogleAccessToken) -eq 'fixture-token') 'Default CLI token acquisition failed.'
    $expectedArgs = '-NoProfile -File fixture-gcloud.ps1 auth application-default print-access-token --quiet'
    Assert-GooglePilot ((Get-FactoryGoogleAccessToken -AuthMode 'adc') -eq 'fixture-token') 'Explicit ADC token acquisition failed.'
    function Invoke-FactoryNativeProcess {
        param($Command, $Arguments, $TimeoutSeconds, [switch]$KillProcessTreeOnTimeout)
        [pscustomobject]@{ stdout = ''; exitCode = 1; stderr = 'Reauthentication failed. private-test-marker' }
    }
    $diagnosed = $false
    try { $null = Get-FactoryGoogleAccessToken } catch {
        $diagnosed = $_.Exception.Message -like '*requires reauthentication*' -and $_.Exception.Message -notlike '*private-test-marker*'
    }
    Assert-GooglePilot $diagnosed 'Expired gcloud credentials did not produce a safe diagnostic.'
}

$legacy = [pscustomobject]@{ workerAgent = 'codex' }
Assert-GooglePilot ((Get-FactoryRuntimeSelection $legacy -ForStart).worker -eq 'claude') 'Legacy bare start stopped defaulting to Claude.'
Assert-GooglePilot ((Get-FactoryRuntimeSelection $legacy).orchestrator -eq 'codex') 'Legacy restart lost the persisted Codex selection.'
$split = [pscustomobject]@{ workerAgent = 'claude'; orchestrator = [pscustomobject]@{ runtime = 'google' } }
$pair = Get-FactoryRuntimeSelection $split -ForStart
Assert-GooglePilot ($pair.orchestrator -eq 'google' -and $pair.worker -eq 'claude') 'Configured Google and Claude roles were coupled.'
foreach ($agent in @('claude', 'codex')) {
    $selected = Get-FactoryRuntimeSelection $split -ForStart -Agent $agent
    Assert-GooglePilot ($selected.orchestrator -eq $agent -and $selected.worker -eq $agent) "Legacy -Agent $agent did not override both roles."
}

$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)
$root = Join-Path $temp ('factory-google-test-' + [Guid]::NewGuid().ToString('N'))
$repo = Join-Path $root 'repository'
$runtimeHome = Join-Path $root 'runtime'
$priorHome = $env:CLAUDE_FACTORY_HOME
try {
    New-Item -ItemType Directory -Path $repo -Force | Out-Null
    & git init -q -b develop $repo
    if ($LASTEXITCODE -ne 0) { throw 'Could not create the Google pilot fixture.' }
    & git -C $repo config core.longpaths true
    & git -C $repo config user.name 'Factory Test'
    & git -C $repo config user.email 'factory-test@example.invalid'
    [IO.File]::WriteAllText((Join-Path $repo 'README.md'), "Base README`n")
    & git -C $repo add README.md
    & git -C $repo commit -qm 'Fixture base'
    if ($LASTEXITCODE -ne 0) { throw 'Could not commit the Google pilot fixture.' }
    & git -C $repo remote add origin .
    if ($LASTEXITCODE -ne 0) { throw 'Could not configure the local fixture remote.' }
    $env:CLAUDE_FACTORY_HOME = $runtimeHome
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize | ConvertFrom-Json
    $config = Read-FactoryJson $context.configPath
    $config.nativeScheduler.enabled = $false
    $config.ide.phpstormWorktreeProject = $false
    $config.orchestrator.runtime = 'google'
    $config.orchestrator.model = 'gemini-4-neon'
    $config.googleCloud.projectId = 'factory-synthetic-pilot'
    $config.googleCloud.location = 'eu'
    Write-FactoryJsonAtomic $context.configPath $config

    $launch = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments @(
        '-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'start', '-Repository', $repo,
        '-ClaudeCommand', 'must-not-start-claude-orchestrator', '-Model', 'gemini-4-carbon'
    ) -TimeoutSeconds 30 -KillProcessTreeOnTimeout
    Assert-GooglePilot ($launch.exitCode -eq 0) "Google terminal failed to start: $($launch.output)"
    $selection = Get-FactoryRuntimeSelection (Read-FactoryJson $context.configPath)
    Assert-GooglePilot ($selection.orchestrator -eq 'google' -and $selection.worker -eq 'claude') 'The persisted pair differs from the launch.'
    $identityPath = Get-FactoryOrchestratorIdentityPath -Context $context -Runtime 'google'
    $sessionId = (Read-FactoryJson $identityPath).sessionId
    $sessionPath = Join-Path $context.sessionsPath "google-orchestrator-$sessionId.json"
    $background = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments @(
        '-NoProfile', '-NonInteractive', '-File', (Join-Path $PluginRoot 'start-factory.ps1'), '-Repository', $repo,
        '-RuntimeHome', $runtimeHome, '-ConsoleProjectId', $context.projectKey, '-ConsoleBackground'
    ) -TimeoutSeconds 30 -KillProcessTreeOnTimeout
    Assert-GooglePilot ($background.exitCode -eq 0 -and $background.output -notmatch 'Use /events' -and
        (Read-FactoryJson $identityPath).sessionId -eq $sessionId) "Background startup entered the Gemini input loop or lost its session: $($background.output)"

    $restart = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments @(
        '-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'restart', '-Repository', $repo,
        '-ClaudeCommand', 'must-not-start-claude-orchestrator'
    ) -TimeoutSeconds 30 -KillProcessTreeOnTimeout
    Assert-GooglePilot ($restart.exitCode -eq 0 -and (Read-FactoryJson $identityPath).sessionId -eq $sessionId) "Restart lost the Google conversation: $($restart.output)"
    $currentConfig = Read-FactoryJson $context.configPath
    Assert-GooglePilot ($currentConfig.activeRuntimes.model -eq 'gemini-4-carbon' -and $currentConfig.orchestrator.model -eq 'gemini-4-neon') 'The launch model was lost on restart or overwrote the project default.'

    $script:pilotApiCalls = 0
    function Invoke-FactoryGoogleModel {
        param($Settings, $Contents, $Instruction, $Tools)
        $script:pilotApiCalls++
        if ($script:pilotApiCalls -eq 1) {
            return ('{"role":"model","parts":[{"functionCall":{"id":"call-1","name":"factory_new_task","args":{"brief":"Fixture README update","mode":"auto"}},"thoughtSignature":"fixture"}]}' |
                ConvertFrom-Json)
        }
        Assert-GooglePilot ($Contents[1].parts[0].thoughtSignature -eq 'fixture') 'The model thought signature was lost.'
        Assert-GooglePilot ($Contents[-1].parts[0].functionResponse.id -eq 'call-1') 'The model tool call ID was lost.'
        if ($script:pilotApiCalls -eq 2) { throw 'Simulated interruption after enqueue.' }
        return ('{"role":"model","parts":[{"text":"Task queued."}]}' | ConvertFrom-Json)
    }

    $session = Read-FactoryJson $sessionPath
    $settings = Get-FactoryGoogleSettings -Config $config -Model 'gemini-4-neon'
    $interrupted = $false
    try { $null = Invoke-FactoryGoogleTurn $context $settings $session $sessionPath 'Start automatically: Fixture README update' 'unused' }
    catch {
        if ($_.Exception.Message -ne 'Simulated interruption after enqueue.') { throw }
        $interrupted = $true
    }
    Assert-GooglePilot $interrupted 'The interruption fixture did not run.'
    $tasks = @((Read-FactoryJson $context.statePath).tasks)
    Assert-GooglePilot ($tasks.Count -eq 1 -and $tasks[0].status -eq 'queued' -and $tasks[0].startMode -eq 'auto') 'Native local intake did not queue the task.'
    $session = Read-FactoryJson $sessionPath
    # Recreate a crash after the native queue write but before the tool response was saved.
    $session.contents = @($session.contents | Select-Object -First 2)
    Write-FactoryJsonAtomic $sessionPath $session
    $answer = Invoke-FactoryGoogleTurn $context $settings $session $sessionPath '' 'unused'
    $tasks = @((Read-FactoryJson $context.statePath).tasks)
    Assert-GooglePilot ($answer -eq 'Task queued.' -and $tasks.Count -eq 1 -and -not $session.pendingRequestId) 'Retry replayed the native task or lost the model result.'

    $fakeClaude = Join-Path $root 'fake-claude.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakeClaude.cs') -OutputAssembly $fakeClaude
    $environment = @{
        CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = Join-Path $root 'claude-sessions.tsv'
        CLAUDE_FACTORY_TEST_ARGV_FILE = Join-Path $root 'argv.txt'
        CLAUDE_FACTORY_TEST_SILENT = '1'
        PATH = $root + [IO.Path]::PathSeparator + $env:PATH
    }
    # No real model credentials or network. The first dispatch must back off.
    [IO.File]::WriteAllText((Join-Path $root 'gcloud.ps1'), 'exit 1')
    $config = Read-FactoryJson $context.configPath
    $config.nativeScheduler.enabled = $true
    $config.ciMonitoring.enabled = $false
    Write-FactoryJsonAtomic $context.configPath $config
    $tickArgs = @(
        '-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/factory-scheduler.ps1'),
        '-Repository', $repo, '-Action', 'tick', '-RuntimeHome', $runtimeHome, '-ClaudeCommand', $fakeClaude
    )
    $taskId = $tasks[0].id
    $workerLaunch = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments $tickArgs -Environment $environment -TimeoutSeconds 90 -KillProcessTreeOnTimeout
    Assert-GooglePilot ($workerLaunch.exitCode -eq 0 -and ($workerLaunch.stdout | ConvertFrom-Json).launchedCount -eq 1) "Scheduler Claude launch failed: $($workerLaunch.output)"
    $argv = [IO.File]::ReadAllLines($environment.CLAUDE_FACTORY_TEST_ARGV_FILE)
    $pinned = ($argv[[array]::IndexOf($argv,'--settings') + 1] | ConvertFrom-Json).env
    Assert-GooglePilot ($pinned.CLAUDE_FACTORY_HOME -eq $runtimeHome -and $pinned.CLAUDE_FACTORY_TASK_ID -ceq $taskId) 'Shared Claude host routing missing.'
    $task = Get-FactoryTask (Read-FactoryJson $context.statePath) $taskId
    Assert-GooglePilot ($task.backgroundSession.runtime -eq 'claude' -and $task.status -eq 'running') 'The queued task did not start in Claude.'

    [IO.File]::WriteAllText((Join-Path $task.worktree 'README.md'), "Updated fixture README`n")
    & git -C $task.worktree add README.md
    & git -C $task.worktree commit -qm 'Update fixture README'
    if ($LASTEXITCODE -ne 0) { throw 'Could not commit the fake worker result.' }
    $sha = (& git -C $task.worktree rev-parse HEAD).Trim()
    $marker = @{
        taskId = $task.id; status = 'completed'; branch = $task.branch; worktree = $task.worktree
        commit = $sha; notes = 'Fixture worker result'; blockingReason = ''
        tests = @(@{ command = 'git diff --check'; status = 'passed'; summary = 'clean' })
    }
    $null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId $task.backgroundSession.sessionId `
        -Worktree $task.worktree -Message ("FACTORY_RESULT`n" + ($marker | ConvertTo-Json -Depth 10))
    $null = Invoke-FactoryNativeProcess -Command $fakeClaude -Arguments @('stop', $task.backgroundSession.id) -Environment $environment
    $reconcile = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments $tickArgs -Environment $environment -TimeoutSeconds 90 -KillProcessTreeOnTimeout
    Assert-GooglePilot ($reconcile.exitCode -eq 0) "Worker result reconciliation failed: $($reconcile.output)"
    $task = Get-FactoryTask (Read-FactoryJson $context.statePath) $taskId
    Assert-GooglePilot ($task.status -eq 'awaiting-review' -and $task.commit -eq $sha -and $null -eq $task.approval) "Claude result expected awaiting-review; got $($task.status). Reason: $($task.error). Reconcile: $($reconcile.stdout)"
    $journal = Read-FactoryJson $context.attentionPath
    Assert-GooglePilot ($journal.googleRetry.failures -eq 1 -and $journal.orchestratorAcknowledgedRevision -lt $journal.revision) "Lost event on API failure: $($reconcile.output)"
    $journal.googleRetry.after = [DateTime]::UtcNow.AddMinutes(-1).ToString('o')
    Write-FactoryJsonAtomic $context.attentionPath $journal
    $script:eventCalls = 0
    $reply = '{"parts":[{"text":"Ready for independent review."}]}'
    function Invoke-FactoryGoogleModel {
        param($Settings, $Contents, $Instruction, $Tools)
        $script:eventCalls++
        $script:eventModel = $Settings.model
        return ($reply | ConvertFrom-Json)
    }
    $dispatch = Invoke-FactoryGoogleAttention $context $fakeClaude
    $journal = Read-FactoryJson $context.attentionPath
    Assert-GooglePilot ($dispatch.dispatched -and $journal.googleNotifications[-1].commit -ceq $sha -and $journal.googleNotifications[-1].action -eq 'review') 'Google did not acknowledge the review handoff.'
    Assert-GooglePilot ($script:eventModel -eq 'gemini-4-carbon') 'Scheduler ignored the launched model.'
    $again = Invoke-FactoryGoogleAttention $context $fakeClaude
    Assert-GooglePilot (-not $again.dispatched -and $script:eventCalls -eq 1 -and $journal.waitAcknowledgedRevision -eq 0) 'Dispatch repeated or consumed the manual wait cursor.'
    Assert-GooglePilot ((Show-FactoryGoogleEvents $context) -eq $journal.revision) 'Google terminal lost the handoff.'
    $state = Read-FactoryJson $context.statePath
    $task = Get-FactoryTask $state $taskId
    Assert-GooglePilot ($null -eq $task.approval -and $task.status -eq 'awaiting-review') 'Google approved an unreviewed task.'
    & (Join-Path $PSScriptRoot 'reviewer-cases.ps1') -PluginRoot $PluginRoot -Context $context -Root $root -TaskId $taskId
    $state.active = $true
    $state.paused = $true
    $task.status = 'awaiting-input'
    $task.commit = $null
    $task.workerResult = $null
    $task.backgroundSession = $null
    Write-GoogleFixtureState $context $state
    $paused = Invoke-FactoryGoogleAttention $context $fakeClaude
    Assert-GooglePilot (-not $paused.acknowledged) 'Paused dispatch consumed an event.'
    $state.paused = $false
    Write-GoogleFixtureState $context $state
    $human = Invoke-FactoryGoogleAttention $context $fakeClaude
    Assert-GooglePilot ($human.dispatched -and $script:eventCalls -eq 1 -and (Read-FactoryJson $context.attentionPath).googleNotifications[-1].action -eq 'operator') 'Human question was sent to the model.'
    $task.status = 'failed'
    $task.launchFailedAt = Get-FactoryUtcTimestamp
    $task.error = 'Worker launch timed out.'
    $task.holdReason = 'held by operator'
    Assert-GooglePilot (-not (Get-FactoryGoogleWorkerAction $state $task $config)) 'Operator hold ignored.'
    $task.holdReason = $null
    $task.startMode = 'interactive'
    Assert-GooglePilot (-not (Get-FactoryGoogleWorkerAction $state $task $config)) 'Interactive task automatically retried.'
    $task.startMode = 'auto'
    $reply = '{"parts":[{"functionCall":{"name":"retry_worker","args":{}}}]}'
    Write-GoogleFixtureState $context $state
    $recovered = Invoke-FactoryGoogleAttention $context $fakeClaude
    Assert-GooglePilot ($recovered.requeued -and (Read-FactoryJson $context.statePath).tasks[0].status -eq 'queued') 'Safe retry failed.'
    $task.attempts = $config.maxAttempts
    Assert-GooglePilot (-not (Get-FactoryGoogleWorkerAction $state $task $config)) 'Attempt limit ignored.'
    $task.attempts = 1
    $task.status = 'blocked'
    $task.workerResult = [pscustomobject]@{ status = 'blocked'; blockingReason = 'Which file should I edit?' }
    $task.error = $task.workerResult.blockingReason
    $task.launchFailedAt = $null
    $task.brief = 'Edit README.md only.'
    $reply = '{"parts":[{"functionCall":{"name":"relay_instruction","args":{"quote":"Edit arbitrary files."}}}]}'
    $event = [pscustomobject]@{ kind = 'blocked'; aiActionable = $true; humanDecision = $false; reason = $task.error }
    Assert-GooglePilot ((Get-FactoryGoogleEventDecision $config $state $event $task).action -eq 'operator') 'Invented decision accepted.'
    $snapshot = Get-FactoryGoogleSnapshot $task $config
    $task.brief = 'Do not edit README.md.'
    Assert-GooglePilot (-not (Test-FactoryGoogleInstruction $task.brief 'edit README.md.')) 'A partial quote inverted operator instructions.'
    $stale = $false
    try { Assert-FactoryGoogleWorkerAction $context $state $task $snapshot 'answer' $task.brief } catch { $stale = $true }
    Assert-GooglePilot $stale 'Stale worker question accepted.'
    $task.brief = 'Edit README.md only.'
    $reply = '{"parts":[{"functionCall":{"name":"relay_instruction","args":{"quote":"Edit README.md only."}}}]}'
    Write-GoogleFixtureState $context $state
    $answered = Invoke-FactoryGoogleAttention $context $fakeClaude
    $resumed = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-GooglePilot ($answered.requeued -and $resumed.status -eq 'queued' -and $resumed.attempts -eq 2 -and $resumed.brief -match 'Google orchestrator') 'Brief-grounded answer did not resume the worker.'
    $rejected = $false
    try { Invoke-FactoryGoogleOperatorCommand $context '/add --auto https://app.asana.com/0/1/2' $fakeClaude } catch { $rejected = $_.Exception.Message -like 'Asana intake is disabled*' }
    Assert-GooglePilot $rejected 'Disabled Asana intake was not rejected.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $priorHome
    $resolved = [IO.Path]::GetFullPath($root)
    if ($resolved.StartsWith($temp + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $resolved) -like 'factory-google-test-*' -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
Write-Output 'Google pilot passed (restart, intake, scheduler, Claude result, event recovery, review gate, operator decisions and retries).'
