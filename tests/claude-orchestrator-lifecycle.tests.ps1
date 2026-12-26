#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

. (Join-Path $PSScriptRoot 'test-executable.ps1')
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\orchestrator-session.ps1')

function Assert-Lifecycle {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

# A completed turn and a released conversation are different things. No OS
# process is killed by PID: the native Claude listing owns the session identity.
foreach ($stateName in @('done', 'stopped', 'failed')) {
    foreach ($reportedPid in @($null, 0, -1)) {
        $row = [pscustomobject]@{ state = $stateName; status = 'idle'; pid = $reportedPid }
        Assert-Lifecycle (Test-FactoryTerminalAgentRow $row) 'A terminal row without a positive PID remained resident.'
    }
    $resident = [pscustomobject]@{ state = $stateName; status = 'idle'; pid = 4242 }
    Assert-Lifecycle (-not (Test-FactoryTerminalAgentRow $resident)) 'A resident terminal row was treated as closed.'
}
Assert-Lifecycle (Test-FactoryTerminalAgentRow ([pscustomobject]@{ status = 'done' })) 'Status-only terminal rows stopped working.'
Assert-Lifecycle (-not (Test-FactoryTerminalAgentRow ([pscustomobject]@{ state = 'working'; status = 'idle' }))) 'An idle worker was treated as closed.'

$residentOrchestrator = [pscustomobject]@{
    id = 'resident'; sessionId = 'resident-session'; kind = 'background'
    state = 'done'; status = 'idle'; pid = 4242; startedAt = 1
}
$otherOrchestrator = [pscustomobject]@{
    id = 'other'; sessionId = 'other-session'; kind = 'background'; state = 'working'; startedAt = 2
}
$selected = Select-FactoryBackgroundOrchestrator -Rows @($residentOrchestrator, $otherOrchestrator) -PreferredSessionId 'resident-session'
Assert-Lifecycle ($selected.id -eq 'resident') 'The stored resident conversation lost priority to another orchestrator.'
$selected = Select-FactoryBackgroundOrchestrator -Rows @($residentOrchestrator)
Assert-Lifecycle ($selected.id -eq 'resident') 'A resident completed conversation could not be discovered without a stored identity.'
$residentOrchestrator.pid = 0
Assert-Lifecycle ($null -eq (Select-FactoryBackgroundOrchestrator -Rows @($residentOrchestrator))) 'A completed conversation without a PID was selected for attachment.'

$oldRow = [pscustomobject]@{ id = 'old'; sessionId = 'old-session'; kind = 'background'; name = 'Claude Factory Orchestrator'; cwd = 'C:\fixture'; state = 'done'; startedAt = 1000 }
$numberedRow = [pscustomobject]@{ id = 'numbered'; sessionId = 'new-session'; kind = 'background'; name = 'Claude Factory Orchestrator (2)'; cwd = 'C:\fixture'; state = 'done'; startedAt = 3000 }
$unrelatedRow = [pscustomobject]@{ id = 'unrelated'; sessionId = 'other-session'; kind = 'background'; name = 'Claude Factory Orchestrator notes'; cwd = 'C:\fixture'; state = 'done'; startedAt = 4000 }
$foreignRow = [pscustomobject]@{ id = 'foreign'; sessionId = 'foreign-session'; kind = 'background'; name = 'Claude Factory Orchestrator (2)'; cwd = 'C:\other'; state = 'working'; startedAt = 5000 }
$renamedRow = [pscustomobject]@{ id = 'renamed'; sessionId = 'recorded-session'; kind = 'interactive'; name = 'Custom title'; cwd = 'C:\fixture'; state = 'working'; startedAt = 6000 }
$matched = @(Get-FactoryMatchingOrchestratorRows -Rows @($oldRow, $numberedRow, $unrelatedRow, $foreignRow, $renamedRow) -RepositoryRoot 'C:\fixture' -Name 'Claude Factory Orchestrator' -SessionId 'recorded-session')
Assert-Lifecycle ($matched.Count -eq 3 -and @($matched | Where-Object id -eq 'numbered').Count -eq 1 -and @($matched | Where-Object id -eq 'renamed').Count -eq 1) 'Numbered names/recorded UUID were missed or unrelated rows matched.'
$recovered = Select-FactoryOrchestratorConversation -Rows @($oldRow, $numberedRow) -PreferredSessionId 'old-session' -IdentityUpdatedAt '1970-01-01T00:00:02.000Z'
Assert-Lifecycle ($recovered.id -eq 'numbered') 'A newer stopped numbered conversation lost to stale saved identity.'
$preserved = Select-FactoryOrchestratorConversation -Rows @($oldRow, $numberedRow) -PreferredSessionId 'old-session' -IdentityUpdatedAt '1970-01-01T00:00:04.000Z'
Assert-Lifecycle ($preserved.id -eq 'old') 'Older history overrode a deliberately refreshed identity.'
Assert-Lifecycle ($null -eq (Select-FactoryOrchestratorConversation -Rows @($oldRow, $numberedRow) -PreferredSessionId 'rotation-session' -IdentityUpdatedAt '1970-01-01T00:00:04.000Z')) 'Old rows overrode a new rotation UUID that has no Agent View row yet.'

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-claude-lifecycle-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixtureRoot 'repository'
$runtime = Join-Path $fixtureRoot 'runtime'
$fakeClaude = Join-Path $fixtureRoot 'fake-claude.exe'
$argvPath = Join-Path $fixtureRoot 'argv.txt'
$backgroundArgvPath = Join-Path $fixtureRoot 'background-argv.txt'
$launchCountPath = Join-Path $fixtureRoot 'launch-count.txt'
$respawnPath = Join-Path $fixtureRoot 'respawns.txt'
$transcriptsPath = Join-Path $fixtureRoot 'transcripts'
$registryPath = Join-Path $fixtureRoot 'sessions.tsv'
$stopsPath = Join-Path $fixtureRoot 'stops.txt'
$sessionId = '11111111-2222-4333-8444-555555555555'
$environment = @{
    CLAUDE_FACTORY_HOME = $runtime
    CLAUDE_CONFIG_DIR = (Join-Path $fixtureRoot 'claude')
    CLAUDE_FACTORY_ORCHESTRATOR = $null
    CLAUDECODE = $null
    CLAUDE_FACTORY_TEST_AGENT_CWD = $repository
    CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $registryPath
    CLAUDE_FACTORY_TEST_ARGV_FILE = $argvPath
    CLAUDE_FACTORY_TEST_BACKGROUND_ARGV_FILE = $backgroundArgvPath
    CLAUDE_FACTORY_TEST_ORCHESTRATOR_ACTOR_FILE = (Join-Path $fixtureRoot 'orchestrator-actor.txt')
    CLAUDE_FACTORY_EVENT_ACTOR = 'factory'
    CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_COUNT_FILE = $launchCountPath
    CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE = $null
    CLAUDE_FACTORY_TEST_ORCHESTRATOR_TRANSCRIPTS = $transcriptsPath
    CLAUDE_FACTORY_TEST_RESPAWN_FILE = $respawnPath
    CLAUDE_FACTORY_TEST_RESPAWN_TRANSIENT_FILE = (Join-Path $fixtureRoot 'transient.txt')
    CLAUDE_FACTORY_TEST_RESPAWN_FAIL = $null
    CLAUDE_FACTORY_TEST_ATTACH_FAIL = $null
    CLAUDE_FACTORY_TEST_STOP_FILE = $stopsPath
    CLAUDE_FACTORY_TEST_RM_FILE = (Join-Path $fixtureRoot 'removed.txt')
    CLAUDE_FACTORY_TEST_LIVE_TERMINAL_ID = 'test1234'
    CLAUDE_FACTORY_TEST_AGENT_LIVE_STATUS = 'idle'
    CLAUDE_FACTORY_TEST_AGENT_STATUS = $null
    CLAUDE_FACTORY_TEST_NO_AGENTS = $null
    CLAUDE_FACTORY_TEST_ORCHESTRATOR_SESSION_ID = $null
    CLAUDE_FACTORY_TEST_INTERACTIVE_ORCHESTRATOR = $null
    CLAUDE_FACTORY_TEST_STOP_FAIL_ID = $null
    CLAUDE_FACTORY_TEST_SILENT = '1'
}
$savedEnvironment = @{}
foreach ($name in $environment.Keys) {
    $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    [Environment]::SetEnvironmentVariable($name, $environment[$name], 'Process')
}

function Invoke-LifecycleCommand {
    param([string]$Action, [string[]]$ExtraArguments = @())
    return Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments (@(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PluginRoot 'factory.ps1'),
        $Action, '-Repository', $repository, '-ClaudeCommand', $fakeClaude
    ) + $ExtraArguments)
}

try {
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    New-Item -ItemType Directory -Path $transcriptsPath -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $transcriptsPath "$sessionId.jsonl"), '{"type":"user","message":"Do not replay me"}')
    & git init --quiet $repository
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the lifecycle fixture.' }
    Build-FactoryTestExecutable -Path (Join-Path $PluginRoot 'tests\FakeClaude.cs') -OutputAssembly $fakeClaude
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.nativeScheduler.enabled = $false
    $config.nativeScheduler.startWithOrchestrator = $false
    Set-FactoryProperty -Target $config.orchestrator -Name 'name' -Value 'Fixture'
    Write-FactoryJsonAtomic $context.configPath $config
    $identityPath = Join-Path $context.projectData 'orchestrator-session.json'
    Write-FactoryOrchestratorIdentity -Path $identityPath -RepositoryRoot $repository -Name 'Factory Fixture' -SessionId $sessionId -BackgroundId 'test1234'
    $fixtureState = Read-FactoryJson $context.statePath
    $fixtureState.active = $true
    $fixtureState.tasks = @([pscustomobject]@{
        id = 'unrelated-running-task'; title = 'Worker must remain untouched'; status = 'running'
        backgroundSession = [pscustomobject]@{ id = 'unrelated-worker'; state = 'working' }
        worktree = (Join-Path $fixtureRoot 'active-worktree'); branch = 'factory-worker/unrelated-running-task'
    })
    $fixtureMutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $fixtureState }
    finally { Exit-FactoryMutex -Mutex $fixtureMutex }
    # Normalize this fixture once before checking byte-identical preservation.
    $null = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize
    $beforeState = [IO.File]::ReadAllText($context.statePath)
    [IO.File]::WriteAllText($registryPath, (
        "launch`ttest1234`t$repository`tFactory Fixture`tworking`n" +
        "launch`tforeign-orchestrator`t$repository-other`tFactory Fixture`tworking`n" +
        "launch`tunrelated-worker`t$repository`tfactory-worker-unrelated`tworking`n"
    ), $script:FactoryUtf8NoBom)

    $listed = @(Get-FactoryClaudeAgentRows -ClaudeCommand $fakeClaude | Where-Object {
        [string](Get-FactoryNestedValue $_ 'id' '') -eq 'test1234'
    })[0]
    Assert-Lifecycle ($listed.state -eq 'done' -and $listed.status -eq 'idle' -and $listed.pid -gt 0) 'The fixture did not reproduce the reported Claude row.'

    # Agent View lists the local conversation. Claude stores the bridge ID in
    # the job even when it has released the process after an idle turn.
    $jobDirectory = Join-Path $env:CLAUDE_CONFIG_DIR 'jobs/test1234'
    New-Item -ItemType Directory -Path $jobDirectory -Force | Out-Null
    $jobPath = Join-Path $jobDirectory 'state.json'
    $job = [pscustomobject]@{ sessionId = $sessionId; cwd = $repository; bridgeSessionId = 'cse_01CurrentBridge' }
    $job | ConvertTo-Json | Set-Content -LiteralPath $jobPath -Encoding utf8
    $url = 'https://claude.ai/code/session_01CurrentBridge'
    $env:CLAUDE_FACTORY_TEST_LIVE_TERMINAL_ID = ''
    $env:CLAUDE_FACTORY_TEST_AGENT_STATUS = 'done'
    $stoppedStatus = Invoke-LifecycleCommand 'status' @('-NoReconcile')
    Assert-Lifecycle ($stoppedStatus.exitCode -eq 0 -and $stoppedStatus.output -match 'Remote Control.*offline.*stopped.*factory start' -and
        $stoppedStatus.output.Contains($url)) "Status missed idle shutdown or the bridge URL: $($stoppedStatus.output)"
    $stoppedDoctor = Invoke-LifecycleCommand 'doctor'
    Assert-Lifecycle ($stoppedDoctor.output -match '\[WARN\] claudeRemoteControl.*offline.*stopped' -and
        $stoppedDoctor.output.Contains($url)) "Doctor missed idle shutdown or the bridge URL: $($stoppedDoctor.output)"
    $env:CLAUDE_FACTORY_TEST_AGENT_STATUS = $null
    $env:CLAUDE_FACTORY_TEST_LIVE_TERMINAL_ID = 'test1234'

    $started = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($started.exitCode -eq 0) "Start failed: $($started.output)"
    Assert-Lifecycle ($started.output -match 'Remote Control.*offline.*factory start' -and $started.output.Contains('Ctrl+T')) 'Start omitted the wake and pin instructions.'
    $argv = [IO.File]::ReadAllLines($argvPath)
    Assert-Lifecycle ($argv[0] -eq 'attach' -and $argv[1] -eq 'test1234') 'Start tried to resume a still-resident conversation instead of attaching it.'
    Assert-Lifecycle (-not [IO.File]::Exists($stopsPath)) 'Start stopped a resident session.'
    Remove-Item -LiteralPath $argvPath -Force
    $headless = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments @(
        '-NoProfile', '-NonInteractive', '-File', (Join-Path $PluginRoot 'start-factory.ps1'), '-Repository', $repository,
        '-ClaudeCommand', $fakeClaude, '-RuntimeHome', $runtime, '-ConsoleProjectId', $context.projectKey, '-ConsoleBackground')
    Assert-Lifecycle ($headless.exitCode -eq 0 -and $headless.output -match 'Reusing background orchestrator: test1234') "Background start lost the resident: $($headless.output)"
    Assert-Lifecycle (-not (Test-Path $argvPath) -and -not (Test-Path $backgroundArgvPath)) 'Background start attached a terminal or forked the conversation.'
    # Trace the two project checks in the real console launch. Neither fixture
    # directory has .idea, so this cannot open the developer's IDE.
    $consoleStart = @'
$null = Set-PSBreakpoint -Command Invoke-FactoryPhpStormProjectOpen -Action { [Console]::WriteLine('Checking IDE project'); continue }
& $args[0] -Repository $args[1] -ClaudeCommand $args[2] -RuntimeHome $args[3] -ConsoleProjectId $args[4]
exit $LASTEXITCODE
'@
    $viaConsole = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments @(
        '-NoProfile', '-CommandWithArgs', $consoleStart, (Join-Path $PluginRoot 'start-factory.ps1'),
        $repository, $fakeClaude, $runtime, $context.projectKey)
    Assert-Lifecycle ($viaConsole.exitCode -eq 0 -and $viaConsole.output -match 'Reusing background orchestrator: test1234') "Terminal did not reuse the saved row: $($viaConsole.output)"
    Assert-Lifecycle ([regex]::Matches($viaConsole.stdout, 'Checking IDE project').Count -eq 2) 'Console startup skipped the repository or worktree PhpStorm check.'
    Assert-Lifecycle ([IO.File]::ReadAllLines($argvPath)[0] -eq 'attach') 'Open terminal did not attach.'

    # A failed stop must never fall through to a second writer for the same UUID.
    Remove-Item -LiteralPath $argvPath -Force
    $env:CLAUDE_FACTORY_TEST_STOP_FAIL_ID = 'test1234'
    $refused = Invoke-LifecycleCommand 'restart'
    Assert-Lifecycle ($refused.exitCode -ne 0 -and $refused.output -match 'Failed to stop background session') 'Restart did not refuse a failed Claude stop.'
    Assert-Lifecycle (-not [IO.File]::Exists($argvPath)) 'Restart resumed the conversation after its process failed to stop.'
    Remove-Item Env:\CLAUDE_FACTORY_TEST_STOP_FAIL_ID

    $restarted = Invoke-LifecycleCommand 'restart'
    Assert-Lifecycle ($restarted.exitCode -eq 0) "Restart failed: $($restarted.output)"
    Assert-Lifecycle ($restarted.output -match 'Remote Control.*offline.*factory start' -and $restarted.output.Contains('Ctrl+T')) 'Restart omitted the wake and pin instructions.'
    Assert-Lifecycle ($restarted.output -match 'Stopped:.*test1234') 'Restart omitted the resident done/idle session from the stopped list.'
    Assert-Lifecycle ([IO.File]::ReadAllText($respawnPath).Trim() -eq 'test1234') 'Restart did not respawn the existing background session.'
    Assert-Lifecycle (-not (Test-Path $backgroundArgvPath)) 'Restart used --bg --resume, which forks a registered conversation.'
    $attachArgs = [IO.File]::ReadAllLines($argvPath)
    Assert-Lifecycle ($attachArgs[0] -eq 'attach' -and $attachArgs[1] -eq 'test1234') 'Restart did not attach the verified background row.'
    $stoppedIds = [IO.File]::ReadAllLines($stopsPath)
    Assert-Lifecycle (-not ($stoppedIds -contains 'foreign-orchestrator') -and -not ($stoppedIds -contains 'unrelated-worker')) 'Restart stopped an unrelated session.'
    $identity = Read-FactoryJson $identityPath
    Assert-Lifecycle ($identity.sessionId -eq $sessionId -and $identity.backgroundId -eq 'test1234') 'Restart did not save the verified resumed background identity.'
    Assert-Lifecycle ([IO.File]::ReadAllText($context.statePath) -ceq $beforeState) 'Orchestrator lifecycle changed the task ledger.'

    $startedAgain = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($startedAgain.exitCode -eq 0) "Start after stop failed: $($startedAgain.output)"
    $argv = [IO.File]::ReadAllLines($argvPath)
    Assert-Lifecycle ($argv[0] -eq 'attach') 'Repeated start did not reuse the background session.'
    Assert-Lifecycle (-not (Test-Path $launchCountPath)) 'Repeated start launched another orchestrator.'
    Assert-Lifecycle ([IO.File]::ReadAllLines($respawnPath).Count -eq 1) 'Repeated start respawned a live orchestrator.'

    # History loss must not replay the original intent. Native failures and
    # late UUID confirmation must never trigger a replacement --bg launch.
    $savedRow = @(Get-FactoryClaudeAgentRows -ClaudeCommand $fakeClaude | Where-Object { (Get-FactoryNestedValue $_ 'id' '') -eq 'test1234' })[0]
    $transcriptPath = Join-Path $transcriptsPath "$sessionId.jsonl"
    $registryBeforeMissing=[IO.File]::ReadAllText($registryPath)
    $identityBeforeMissing=[IO.File]::ReadAllText($identityPath)
    $env:CLAUDE_FACTORY_TEST_LIVE_TERMINAL_ID=''
    [IO.File]::AppendAllText($registryPath, "rm`torchestrator-static`n", $script:FactoryUtf8NoBom)
    [IO.File]::AppendAllText($registryPath, "stop`ttest1234`n", $script:FactoryUtf8NoBom)
    Remove-Item -LiteralPath $transcriptPath
    $missingHistory = ''
    try { Resume-FactoryClaudeBackgroundOrchestrator -ClaudeCommand $fakeClaude -Context $context -Row $savedRow -Name 'Factory Fixture' }
    catch { $missingHistory = $_.Exception.Message }
    Assert-Lifecycle ($missingHistory -match 'saved transcript is missing' -and [IO.File]::ReadAllLines($respawnPath).Count -eq 1) 'Missing history was allowed to replay the original intent.'
    $probeRows=@(Get-FactoryClaudeAgentRows -ClaudeCommand $fakeClaude)
    $probeCandidate=Get-FactoryMissingClaudeOrchestratorRow -Rows $probeRows -Context $context -Name 'Factory Fixture' -SessionId $sessionId -IdentityUpdatedAt (Read-FactoryJson $identityPath).updatedAt
    Assert-Lifecycle ($null -ne $probeCandidate) "Missing-transcript preflight missed the terminal row: $($probeRows|ConvertTo-Json -Compress -Depth 4)"
    $recoveredMissing=Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($recoveredMissing.exitCode -eq 0) "Automatic missing-transcript start failed: $($recoveredMissing.output)"
    $missingArgs=[IO.File]::ReadAllLines($backgroundArgvPath)
    Assert-Lifecycle ($recoveredMissing.exitCode -eq 0 -and $recoveredMissing.output -match 'Saved Claude transcript is missing' -and
        (Read-FactoryJson $identityPath).sessionId -ne $sessionId -and -not (Test-Path (Get-FactoryOrchestratorRotationPendingPath $context 'claude'))) "Missing transcript did not trigger a fresh native handoff: $($recoveredMissing.output)"
    Assert-Lifecycle ($missingArgs -contains '--append-system-prompt' -and -not ($missingArgs -contains $context.projectData) -and
        (@($missingArgs|Where-Object {$_ -match '## Durable factory snapshot'}).Count -eq 1)) 'Automatic handoff used the untrusted private directory or omitted native state.'
    Assert-Lifecycle ([IO.File]::ReadAllText($context.statePath) -ceq $beforeState -and [IO.File]::ReadAllLines($respawnPath).Count -eq 1) 'Missing-history recovery changed tasks or replayed the old conversation.'
    [IO.File]::WriteAllText($registryPath,$registryBeforeMissing,$script:FactoryUtf8NoBom)
    [IO.File]::WriteAllText($identityPath,$identityBeforeMissing,$script:FactoryUtf8NoBom)
    $env:CLAUDE_FACTORY_TEST_LIVE_TERMINAL_ID='test1234'
    Remove-Item -LiteralPath $backgroundArgvPath -Force
    [IO.File]::WriteAllText($transcriptPath, '{"type":"user","message":"Do not replay me"}')
    $env:CLAUDE_FACTORY_TEST_RESPAWN_FAIL = '1'
    $failedRespawn = ''
    try { Resume-FactoryClaudeBackgroundOrchestrator -ClaudeCommand $fakeClaude -Context $context -Row $savedRow -Name 'Factory Fixture' }
    catch { $failedRespawn = $_.Exception.Message }
    Assert-Lifecycle ($failedRespawn -match 'could not respawn' -and -not (Test-Path $backgroundArgvPath)) 'Failed respawn launched a replacement.'
    Remove-Item Env:\CLAUDE_FACTORY_TEST_RESPAWN_FAIL
    # Synthetic failure cleanup; never discard an unknown live launch receipt.
    $respawnReceipt = Join-Path $context.projectData 'orchestrator-launch.json'
    Remove-Item -LiteralPath $respawnReceipt
    $lateRespawn = ''
    try { Resume-FactoryClaudeBackgroundOrchestrator -ClaudeCommand $fakeClaude -Context $context -Row $savedRow -Name 'Factory Fixture' -TimeoutMilliseconds 1 }
    catch { $lateRespawn = $_.Exception.Message }
    Assert-Lifecycle ($lateRespawn -match 'did not confirm' -and (Read-FactoryJson $respawnReceipt).operation -eq 'respawn') 'Transient UUID was accepted or pending respawn was forgotten.'
    $respawnsBeforeRecovery = [IO.File]::ReadAllText($respawnPath)
    $lateRespawnRecovery = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($lateRespawnRecovery.exitCode -eq 0 -and [IO.File]::ReadAllText($respawnPath) -ceq $respawnsBeforeRecovery) "Late respawn recovery restarted the process again: $($lateRespawnRecovery.output)"
    Assert-Lifecycle ((Read-FactoryJson $identityPath).sessionId -eq $sessionId -and -not (Test-Path $respawnReceipt)) 'Late respawn recovery lost the original conversation.'
    # Reproduce a stale saved UUID plus a newer numbered Claude copy, first
    # with both stopped and then with the numbered copy still resident.
    $oldSessionId = 'aaaaaaaa-1111-4222-8333-bbbbbbbbbbbb'
    foreach ($residentCopy in @($false, $true)) {
        $env:CLAUDE_FACTORY_TEST_LIVE_TERMINAL_ID = if ($residentCopy) { 'test1234' } else { '' }
        [IO.File]::WriteAllText($registryPath, (
            "launch`torchestrator-static`t$repository`tFactory Fixture`tdone`t$oldSessionId`t1000`n" +
            "launch`ttest1234`t$repository`tFactory Fixture (2)`tworking`t$sessionId`t3000`n" +
            $(if (-not $residentCopy) { "stop`ttest1234`n" } else { '' }) +
            "launch`tforeign-orchestrator`t$repository-other`tFactory Fixture (2)`tdone`n" +
            "launch`tunrelated-worker`t$repository`tfactory-worker-unrelated`tdone`n"
        ), $script:FactoryUtf8NoBom)
        Write-FactoryJsonAtomic $identityPath ([ordered]@{ version = 1; repositoryRoot = $repository; name = 'Factory Fixture'; sessionId = $oldSessionId; backgroundId = $null; updatedAt = '1970-01-01T00:00:02.000Z' })
        $action = if ($residentCopy) { 'restart' } else { 'start' }
        $recovery = Invoke-LifecycleCommand $action
        Assert-Lifecycle ($recovery.exitCode -eq 0) "Numbered $action failed: $($recovery.output)"
        Assert-Lifecycle ([IO.File]::ReadAllLines($respawnPath)[-1] -eq 'test1234' -and -not (Test-Path $backgroundArgvPath)) 'Recovery forked instead of respawning the newer conversation.'
        Assert-Lifecycle ((Read-FactoryJson $identityPath).sessionId -eq $sessionId) 'Recovered identity was not persisted.'
        $remaining = @(Get-FactoryClaudeAgentRows -ClaudeCommand $fakeClaude)
        Assert-Lifecycle (@($remaining | Where-Object { [string](Get-FactoryNestedValue $_ 'id' '') -eq 'orchestrator-static' }).Count -eq 0) 'Obsolete completed orchestrator remained in Agent View.'
        foreach ($retainedId in @('test1234', 'foreign-orchestrator', 'unrelated-worker')) {
            Assert-Lifecycle (@($remaining | Where-Object { [string](Get-FactoryNestedValue $_ 'id' '') -eq $retainedId }).Count -eq 1) "Recovery removed unrelated/retained session $retainedId."
        }
        Assert-Lifecycle ([IO.File]::ReadAllText($context.statePath) -ceq $beforeState) 'Numbered recovery changed the task ledger.'
    }

    # Fresh and explicit replacement identities come from Claude, not from an
    # unsupported --session-id flag. Bootstrap must not replay old work.
    [IO.File]::WriteAllText($registryPath, "rm`torchestrator-static`n", $script:FactoryUtf8NoBom)
    Remove-Item -LiteralPath $identityPath -Force
    $env:CLAUDE_FACTORY_TEST_LIVE_TERMINAL_ID = ''
    $fresh = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($fresh.exitCode -eq 0) "Fresh background start failed: $($fresh.output)"
    $freshIdentity = Read-FactoryJson $identityPath
    $freshArgs = [IO.File]::ReadAllLines($backgroundArgvPath)
    Assert-Lifecycle ($freshArgs -contains '--bg' -and -not ($freshArgs -contains '--session-id') -and -not ($freshArgs -contains '--resume')) 'Fresh launch did not let Claude assign its background identity.'
    foreach ($preservedFlag in @('--plugin-dir', '--add-dir', '--permission-mode', '--name', '--remote-control')) {
        Assert-Lifecycle ($freshArgs -contains $preservedFlag) "Background launch lost $preservedFlag."
    }
    Assert-Lifecycle ($freshArgs[-1] -match 'Do not call tools, resume previous actions') 'UI startup can replay previous work.'
    # The CLI pins operator for itself; the orchestrator it starts resolves its own actor.
    $orchestratorActor = [IO.File]::ReadAllText((Join-Path $fixtureRoot 'orchestrator-actor.txt'))
    Assert-Lifecycle ($orchestratorActor -ceq 'actor=') "The orchestrator inherited an event actor: $orchestratorActor"
    Assert-Lifecycle ([IO.File]::ReadAllLines($argvPath)[1] -eq $freshIdentity.backgroundId) 'Fresh launch attached a guessed background ID.'
    [IO.File]::AppendAllText($registryPath, "stop`t$($freshIdentity.backgroundId)`n", $script:FactoryUtf8NoBom)
    $replacement = Invoke-LifecycleCommand 'start' @('-New')
    Assert-Lifecycle ($replacement.exitCode -eq 0 -and (Read-FactoryJson $identityPath).sessionId -ne $freshIdentity.sessionId) 'Explicit new conversation reused the old UUID.'

    # Fail closed on invalid/unknown launches. Never overwrite the saved UUID,
    # attach a foreign session, or retry by launching a second writer.
    $receiptPath = Join-Path $context.projectData 'orchestrator-launch.json'
    foreach ($mode in @('no-id', 'fork', 'wrong-repository', 'stopped', 'invisible')) {
        [IO.File]::WriteAllText($registryPath, "rm`torchestrator-static`n", $script:FactoryUtf8NoBom)
        Write-FactoryOrchestratorIdentity $identityPath $repository 'Factory Fixture' $sessionId
        $identityBeforeFailure = [IO.File]::ReadAllText($identityPath)
        $env:CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE = $mode
        $failed = Invoke-LifecycleCommand 'start'
        Assert-Lifecycle ($failed.exitCode -ne 0) "Invalid launch '$mode' was accepted."
        Assert-Lifecycle ([IO.File]::ReadAllText($identityPath) -ceq $identityBeforeFailure) "Invalid launch '$mode' changed the saved UUID."
        Assert-Lifecycle ([IO.File]::ReadAllLines($argvPath)[0] -ne 'attach') "Invalid launch '$mode' attached an unverified session."
        $countBeforeRetry = [IO.File]::ReadAllText($launchCountPath)
        $failedRetry = Invoke-LifecycleCommand 'start'
        Assert-Lifecycle ($failedRetry.exitCode -ne 0 -and [IO.File]::ReadAllText($launchCountPath) -ceq $countBeforeRetry) "Retry of '$mode' launched a second session."
        $stopsBeforeRefusal = [IO.File]::ReadAllText($stopsPath)
        $unsafeRestart = Invoke-LifecycleCommand 'restart'
        Assert-Lifecycle ($unsafeRestart.exitCode -ne 0 -and [IO.File]::ReadAllText($stopsPath) -ceq $stopsBeforeRefusal) "Restart of '$mode' stopped a session with an unresolved launch."
        Assert-Lifecycle ([IO.File]::ReadAllText($identityPath) -ceq $identityBeforeFailure) "Restart of '$mode' adopted an unverified conversation."
        if ($mode -eq 'invisible') {
            $receipt = Read-FactoryJson $receiptPath
            [IO.File]::AppendAllText($registryPath, "launch`t$($receipt.backgroundId)`t$repository`tFactory Fixture`tblocked`t$sessionId`n", $script:FactoryUtf8NoBom)
            $lateRecovery = Invoke-LifecycleCommand 'start'
            Assert-Lifecycle ($lateRecovery.exitCode -eq 0 -and [IO.File]::ReadAllText($launchCountPath) -ceq $countBeforeRetry) 'Late visibility recovery relaunched the orchestrator.'
            Assert-Lifecycle (-not (Test-Path -LiteralPath $receiptPath)) 'Verified recovery retained the pending receipt.'
        }
        if (Test-Path -LiteralPath $receiptPath) { Remove-Item -LiteralPath $receiptPath -Force }
    }
    Remove-Item Env:\CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE

    [IO.File]::WriteAllText($registryPath, "rm`torchestrator-static`nlaunch`tunrelated-worker`t$repository`tfactory-worker-unrelated`tworking`n", $script:FactoryUtf8NoBom)
    Write-FactoryOrchestratorIdentity $identityPath $repository 'Factory Fixture' $sessionId
    $env:CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE='failure'
    $definiteFailure=Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($definiteFailure.exitCode -ne 0 -and (Read-FactoryJson $receiptPath).status -eq 'failed') 'An unrelated live worker made a definite no-row Claude failure look unknown.'
    Remove-Item Env:\CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE
    $definiteRetry=Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($definiteRetry.exitCode -eq 0 -and -not (Test-Path $receiptPath)) "A definite failed launch required manual receipt resolution: $($definiteRetry.output)"
    [IO.File]::AppendAllText($registryPath, "rm`tunrelated-worker`n", $script:FactoryUtf8NoBom)

    # A lost launch response has no background ID. Normal retries must not
    # launch again; an explicit recovery checks Agent View before clearing it.
    [IO.File]::WriteAllText($registryPath, "rm`torchestrator-static`n", $script:FactoryUtf8NoBom)
    Remove-Item -LiteralPath $identityPath -Force
    $env:CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE = 'no-id'
    $lostLaunch = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($lostLaunch.exitCode -ne 0 -and -not (Read-FactoryJson $receiptPath).backgroundId) 'A launch without an ID did not leave an unresolved receipt.'
    $countAfterLostLaunch = [IO.File]::ReadAllText($launchCountPath)
    $changedConfig = Read-FactoryJson $context.configPath
    Set-FactoryProperty $changedConfig.orchestrator 'name' 'Renamed'
    Write-FactoryJsonAtomic $context.configPath $changedConfig
    $aliasRetry = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($aliasRetry.exitCode -ne 0 -and $aliasRetry.output -match 'Factory Fixture' -and $aliasRetry.output -match 'Factory Renamed' -and $aliasRetry.output -match [regex]::Escape($repository)) 'Alias mismatch did not report both names and the same repository.'
    Assert-Lifecycle ([IO.File]::ReadAllText($launchCountPath) -ceq $countAfterLostLaunch) 'Alias retry launched a duplicate.'
    Set-FactoryProperty $changedConfig.orchestrator 'name' 'Fixture'
    Write-FactoryJsonAtomic $context.configPath $changedConfig
    $unknownRetry = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($unknownRetry.exitCode -ne 0 -and $unknownRetry.output -match 'ResolvePendingLaunch' -and [IO.File]::ReadAllText($launchCountPath) -ceq $countAfterLostLaunch) 'Unknown launch retried without an explicit resolution path.'
    [IO.File]::AppendAllText($registryPath, "launch`tlate-stopped`t$repository`tFactory Fixture`tstopped`t$sessionId`n", $script:FactoryUtf8NoBom)
    $stoppedUnresolved = Invoke-LifecycleCommand 'start' @('-ResolvePendingLaunch')
    Assert-Lifecycle ($stoppedUnresolved.exitCode -ne 0 -and (Test-Path $receiptPath) -and [IO.File]::ReadAllText($launchCountPath) -ceq $countAfterLostLaunch) 'Explicit resolution discarded a matching Agent View row.'
    [IO.File]::AppendAllText($registryPath, "rm`tlate-stopped`n", $script:FactoryUtf8NoBom)
    [IO.File]::AppendAllText($registryPath, "launch`tunnamed-live`t$repository`tunnamed-live`tworking`t$sessionId`n", $script:FactoryUtf8NoBom)
    $unidentifiedLive = Invoke-LifecycleCommand 'start' @('-ResolvePendingLaunch')
    Assert-Lifecycle ($unidentifiedLive.exitCode -ne 0 -and $unidentifiedLive.output -match 'Another live background row' -and (Test-Path $receiptPath) -and [IO.File]::ReadAllText($launchCountPath) -ceq $countAfterLostLaunch) 'Explicit resolution ignored a live unnamed row in the repository.'
    [IO.File]::AppendAllText($registryPath, "rm`tunnamed-live`n", $script:FactoryUtf8NoBom)
    $env:CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE = 'failure'
    $failedResolution = Invoke-LifecycleCommand 'start' @('-ResolvePendingLaunch')
    $replacementReceipt = Read-FactoryJson $receiptPath
    Assert-Lifecycle ($failedResolution.exitCode -ne 0 -and $replacementReceipt.status -eq 'failed' -and $replacementReceipt.resolvedPreviousLaunch.name -eq 'Factory Fixture' -and [int]([IO.File]::ReadAllText($launchCountPath)) -eq [int]$countAfterLostLaunch + 1) 'Failed explicit resolution lost the prior receipt or definite-failure status.'
    Remove-Item Env:\CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE
    $resolved = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($resolved.exitCode -eq 0 -and -not (Test-Path $receiptPath) -and [int]([IO.File]::ReadAllText($launchCountPath)) -eq [int]$countAfterLostLaunch + 2) "Definite no-row failure did not retry safely: $($resolved.output)"
    Assert-Lifecycle ((Read-FactoryJson $identityPath).sessionId -and [IO.File]::ReadAllText($context.statePath) -ceq $beforeState) 'Definite-failure retry did not save a verified identity or changed task state.'

    # A late live row is recovered without a second launch, including after an
    # alias change. Conflicting live rows remain unresolved for inspection.
    [IO.File]::WriteAllText($registryPath, "rm`torchestrator-static`n", $script:FactoryUtf8NoBom)
    Remove-Item -LiteralPath $identityPath -Force
    $env:CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE = 'no-id'
    $null = Invoke-LifecycleCommand 'start'
    $countWithLateRow = [IO.File]::ReadAllText($launchCountPath)
    Remove-Item Env:\CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE
    [IO.File]::AppendAllText($registryPath, "launch`tlate-one`t$repository`tFactory Fixture`tblocked`t$sessionId`n", $script:FactoryUtf8NoBom)
    [IO.File]::AppendAllText($registryPath, "launch`tlate-two`t$repository`tFactory Fixture`tblocked`t$oldSessionId`n", $script:FactoryUtf8NoBom)
    $ambiguous = Invoke-LifecycleCommand 'start' @('-ResolvePendingLaunch')
    Assert-Lifecycle ($ambiguous.exitCode -ne 0 -and (Test-Path $receiptPath) -and [IO.File]::ReadAllText($launchCountPath) -ceq $countWithLateRow) 'Ambiguous live rows were discarded or duplicated.'
    [IO.File]::AppendAllText($registryPath, "rm`tlate-two`n", $script:FactoryUtf8NoBom)
    Set-FactoryProperty $changedConfig.orchestrator 'name' 'Renamed'
    Write-FactoryJsonAtomic $context.configPath $changedConfig
    $lateRecovery = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($lateRecovery.exitCode -eq 0 -and [IO.File]::ReadAllText($launchCountPath) -ceq $countWithLateRow) "Late live row was not recovered: $($lateRecovery.output)"
    Assert-Lifecycle ((Read-FactoryJson $identityPath).backgroundId -eq 'late-one' -and -not (Test-Path $receiptPath)) 'Late live recovery did not retain the original conversation.'
    Set-FactoryProperty $changedConfig.orchestrator 'name' 'Fixture'
    Write-FactoryJsonAtomic $context.configPath $changedConfig
    [IO.File]::AppendAllText($registryPath, "rm`tlate-one`n", $script:FactoryUtf8NoBom)
    Remove-Item -LiteralPath $identityPath -Force

    # Failed attachment is not a failed launch: preserve the verified session
    # and simply reattach on the next start, with no fresh bootstrap turn.
    [IO.File]::WriteAllText($registryPath, "rm`torchestrator-static`n", $script:FactoryUtf8NoBom)
    $env:CLAUDE_FACTORY_TEST_ATTACH_FAIL = '1'
    $badAttach = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($badAttach.exitCode -ne 0) 'The attach exit code was lost.'
    $verifiedBeforeRetry = [IO.File]::ReadAllText($identityPath)
    $countBeforeRetry = [IO.File]::ReadAllText($launchCountPath)
    Remove-Item Env:\CLAUDE_FACTORY_TEST_ATTACH_FAIL
    $attachRetry = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($attachRetry.exitCode -eq 0 -and [IO.File]::ReadAllText($launchCountPath) -ceq $countBeforeRetry) 'Failed attachment caused a new launch.'
    Assert-Lifecycle ((Read-FactoryJson $identityPath).sessionId -eq ($verifiedBeforeRetry | ConvertFrom-Json -DateKind String).sessionId) 'Failed attachment lost the saved UUID.'

    # Rotation is acknowledged only after the replacement row is verified.
    $beforeRotation = Read-FactoryJson $identityPath
    [IO.File]::AppendAllText($registryPath, "stop`t$($beforeRotation.backgroundId)`n", $script:FactoryUtf8NoBom)
    $rotation = Request-FactoryOrchestratorRotation -Context $context -Config $config -State (Read-FactoryJson $context.statePath)
    $env:CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE = 'failure'
    $rotationFailure = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($rotationFailure.exitCode -ne 0 -and $null -ne (Get-FactoryPendingOrchestratorRotation $context 'claude') -and (Read-FactoryJson $receiptPath).status -eq 'failed') 'Definite failed launch consumed the pending rotation or retained an unknown receipt.'
    Assert-Lifecycle ((Read-FactoryJson $identityPath).sessionId -eq $beforeRotation.sessionId) 'Failed rotation replaced the saved conversation.'
    Remove-Item Env:\CLAUDE_FACTORY_TEST_ORCHESTRATOR_LAUNCH_MODE
    $rotated = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($rotated.exitCode -eq 0 -and $null -eq (Get-FactoryPendingOrchestratorRotation $context 'claude')) 'Verified rotation was not completed.'
    Assert-Lifecycle ((Read-FactoryJson $identityPath).sessionId -ne $beforeRotation.sessionId) 'Rotation did not create a new conversation.'
    $rotationArgs = [IO.File]::ReadAllLines($backgroundArgvPath)
    Assert-Lifecycle ($rotationArgs -contains '--append-system-prompt' -and -not ($rotationArgs -contains $context.projectData) -and
        (@($rotationArgs|Where-Object {$_ -match '## Durable factory snapshot'}).Count -eq 1)) 'Rotation lost the inline handoff or required trust for private project data.'
    Assert-Lifecycle ([IO.File]::ReadAllText($context.statePath) -ceq $beforeState) 'Background lifecycle changed the task ledger.'

    # Changing the configured label retains the exact conversation. The old
    # stopped Agent View row is removed only after verifying its transcript.
    $beforeRename = Read-FactoryJson $identityPath
    [IO.File]::WriteAllText((Join-Path $transcriptsPath "$($beforeRename.sessionId).jsonl"), '{"type":"user","message":"Keep this conversation"}')
    $renamedConfig = Read-FactoryJson $context.configPath
    Set-FactoryProperty -Target $renamedConfig.orchestrator -Name 'name' -Value 'ExampleApp'
    Write-FactoryJsonAtomic $context.configPath $renamedConfig
    $legacyAliasName = 'Factory ' + [char]0x00B7 + ' ExampleApp'
    [IO.File]::AppendAllText($registryPath, "launch`t$($beforeRename.backgroundId)`t$repository`t$legacyAliasName`tworking`t$($beforeRename.sessionId)`t4000`n", $script:FactoryUtf8NoBom)
    Write-FactoryOrchestratorIdentity $identityPath $repository $legacyAliasName $beforeRename.sessionId $beforeRename.backgroundId
    $renamed = Invoke-LifecycleCommand 'restart'
    Assert-Lifecycle ($renamed.exitCode -eq 0) "Named restart failed: $($renamed.output)"
    $afterRename = Read-FactoryJson $identityPath
    $expectedName = 'Factory ExampleApp'
    Assert-Lifecycle ($afterRename.sessionId -eq $beforeRename.sessionId -and $afterRename.name -ceq $expectedName) 'Named restart changed the conversation UUID or kept the old label.'
    $namedArgs = [IO.File]::ReadAllLines($backgroundArgvPath)
    Assert-Lifecycle ($namedArgs -contains $expectedName -and $namedArgs -contains '--resume' -and $namedArgs -contains $beforeRename.sessionId) 'Named restart did not pass the label and exact UUID to Claude.'
    Assert-Lifecycle ([IO.File]::ReadAllText($context.statePath) -ceq $beforeState) 'Named restart changed the task ledger.'
    $launchesBeforeOverride = [IO.File]::ReadAllText($launchCountPath)
    $override = Invoke-LifecycleCommand 'start' @('-Name', 'Profiles')
    Assert-Lifecycle ($override.exitCode -eq 0) "-Name start failed: $($override.output)"
    Assert-Lifecycle ((Read-FactoryJson $context.configPath).orchestrator.name -ceq 'Profiles') '-Name did not persist the short label.'
    Assert-Lifecycle ([IO.File]::ReadAllText($launchCountPath) -ceq $launchesBeforeOverride) '-Name started a second live orchestrator.'

    # A source update changes only the default label. Reuse a live old label;
    # an explicit restart may rename it while retaining its exact conversation.
    $beforeFolderRename = Read-FactoryJson $identityPath
    $folderConfig = Read-FactoryJson $context.configPath
    $folderConfig.orchestrator.PSObject.Properties.Remove('name')
    Write-FactoryJsonAtomic $context.configPath $folderConfig
    $oldFolderName = 'Factory AmLogge-7b36'
    [IO.File]::AppendAllText($registryPath, "launch`t$($beforeFolderRename.backgroundId)`t$repository`t$oldFolderName`tworking`t$($beforeFolderRename.sessionId)`t5000`n", $script:FactoryUtf8NoBom)
    Write-FactoryOrchestratorIdentity $identityPath $repository $oldFolderName $beforeFolderRename.sessionId $beforeFolderRename.backgroundId
    $liveOldLabel = Invoke-LifecycleCommand 'start'
    Assert-Lifecycle ($liveOldLabel.exitCode -eq 0 -and [IO.File]::ReadAllText($launchCountPath) -ceq $launchesBeforeOverride) 'Changing the default label replaced a live orchestrator.'
    Assert-Lifecycle ((Read-FactoryJson $identityPath).name -ceq $oldFolderName) 'A normal start renamed the live conversation.'
    [IO.File]::WriteAllText((Join-Path $transcriptsPath "$($beforeFolderRename.sessionId).jsonl"), '{"type":"user","message":"Keep this conversation too"}')
    $folderRestart = Invoke-LifecycleCommand 'restart'
    Assert-Lifecycle ($folderRestart.exitCode -eq 0) "Folder-name restart failed: $($folderRestart.output)"
    $afterFolderRename = Read-FactoryJson $identityPath
    $folderName = 'Factory ' + (Split-Path $repository -Leaf)
    Assert-Lifecycle ($afterFolderRename.name -ceq $folderName -and $afterFolderRename.sessionId -eq $beforeFolderRename.sessionId) 'Folder-name restart changed the UUID or retained the abbreviated label.'
    Assert-Lifecycle ([IO.File]::ReadAllText($context.statePath) -ceq $beforeState) 'Folder-name restart changed the task ledger.'
    $env:CLAUDE_FACTORY_TEST_LIVE_TERMINAL_ID=''
    [IO.File]::AppendAllText($registryPath, "stop`t$($afterFolderRename.backgroundId)`n", $script:FactoryUtf8NoBom)
    Remove-Item -LiteralPath (Join-Path $transcriptsPath "$($afterFolderRename.sessionId).jsonl") -Force
    $missingRestart=Invoke-LifecycleCommand 'restart'
    Assert-Lifecycle ($missingRestart.exitCode -eq 0 -and $missingRestart.output -match 'Saved transcript missing: fresh native handoff prepared' -and
        (Read-FactoryJson $identityPath).sessionId -ne $afterFolderRename.sessionId -and
        [IO.File]::ReadAllText($context.statePath) -ceq $beforeState) "Restart did not recover a missing transcript with a fresh handoff: $($missingRestart.output)"
    Write-Host 'Claude orchestrator lifecycle tests passed (background-first launch, attach/restart, numbered recovery, unknown launches, task preservation).'
} finally {
    foreach ($name in $savedEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process')
    }
    # This fixture starts no real Claude process or scheduler; retain its files
    # in the OS temporary directory so failures can be inspected.
}
