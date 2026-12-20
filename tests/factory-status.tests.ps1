#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

. (Join-Path $PSScriptRoot 'test-executable.ps1')
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-status-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixtureRoot 'repository with spaces'
$runtime = Join-Path $fixtureRoot 'runtime'
$fakeRuntime = Join-Path $fixtureRoot 'status-runtime.exe'
$callsPath = Join-Path $fixtureRoot 'runtime-calls.txt'
$rowsPath = Join-Path $fixtureRoot 'claude-rows.json'
$pwshPath = Get-FactoryPowerShellCommand
$environment = @{
    CLAUDE_FACTORY_HOME = $runtime
    CLAUDE_CONFIG_DIR = (Join-Path $fixtureRoot 'claude')
    FACTORY_STATUS_TEST_CALLS = $callsPath
    FACTORY_STATUS_TEST_ROWS = $rowsPath
}
$previous = @{}
$previousPath = $env:PATH
$originalPowerShellFunction = Get-Item Function:\pwsh -ErrorAction SilentlyContinue

function Assert-Status {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Write-StatusState {
    param($Value)
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic -Path $context.statePath -Value $Value }
    finally { Exit-FactoryMutex -Mutex $mutex }
}
function New-StatusTask {
    param([string]$Id)
    [pscustomobject]@{
        id = $Id; title = "Status fixture $Id"; brief = ''; url = $null; source = $null
        acceptanceCriteria = @(); sourceNotes = @(); startMode = 'auto'; status = 'running'
        attempts = 1; agentId = $null; backgroundSession = $null; branch = $null
        commit = $null; worktree = $repository; plan = $null; workerResult = $null
        review = $null; approval = $null; error = $null
        createdAt = Get-FactoryUtcTimestamp; updatedAt = Get-FactoryUtcTimestamp
    }
}
function Read-StatusFixture {
    param([switch]$NoReconcile)
    (& (Join-Path $PluginRoot 'scripts\get-factory-status.ps1') -Repository $repository `
        -ClaudeCommand $fakeRuntime -CodexCommand $fakeRuntime -NoReconcile:$NoReconcile) | ConvertFrom-Json -DateKind String
}

try {
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    foreach ($entry in $environment.GetEnumerator()) {
        $previous[$entry.Key] = [Environment]::GetEnvironmentVariable($entry.Key, 'Process')
        [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, 'Process')
    }
    & git init --quiet $repository
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize status fixture.' }
    $fakeSource = Join-Path $fixtureRoot 'StatusRuntime.cs'
    @'
using System;
using System.IO;
public static class StatusRuntime {
    public static int Main(string[] args) {
        File.AppendAllText(Environment.GetEnvironmentVariable("FACTORY_STATUS_TEST_CALLS"), String.Join(" ", args) + "\n");
        if (args.Length > 0 && args[0] == "--version") { Console.WriteLine("codex-cli 0.154.0-test"); return 0; }
        if (args.Length > 0 && args[0] == "agents") { Console.WriteLine(File.ReadAllText(Environment.GetEnvironmentVariable("FACTORY_STATUS_TEST_ROWS"))); return 0; }
        return 1;
    }
}
'@ | Set-Content -LiteralPath $fakeSource -Encoding UTF8
    $compile = ". '" + (Join-Path $PSScriptRoot 'test-executable.ps1').Replace("'","''") + "'; " + "Build-FactoryTestExecutable -Path '" + $fakeSource.Replace("'", "''") + "' -OutputAssembly '" +
        $fakeRuntime.Replace("'", "''") + "'"
    & $pwshPath -NoProfile -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($compile)))
    if ($LASTEXITCODE -ne 0) { throw 'Could not compile status runtime fixture.' }
    [IO.File]::WriteAllText($rowsPath, '[]')
    [IO.File]::WriteAllText($callsPath, '')
    $context = (& (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize) | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson -Path $context.configPath
    $config.workerAgent = 'codex'
    $config.codexCommand = $fakeRuntime
    Write-FactoryJsonAtomic -Path $context.configPath -Value $config
    $state = Read-FactoryJson -Path $context.statePath
    $codexTask = New-StatusTask -Id 'codex-fixture'
    $transcriptPath = Join-Path $fixtureRoot 'codex.jsonl'
    [IO.File]::WriteAllText($transcriptPath, '{"type":"turn.failed","error":{"message":"fixture failure"}}')
    $codexTask.backgroundSession = [pscustomobject]@{
        runtime = 'codex'; id = 'codex-fixture'; name = 'codex-fixture'; sessionId = 'codex-thread'
        state = 'working'; processId = 0; transcriptPath = $transcriptPath
        lastMessagePath = ''; stderrPath = ''
    }
    $state.tasks = @($codexTask)
    $state.scheduler.status = 'running'
    $state.scheduler.pid = [int]::MaxValue
    Write-StatusState -Value $state

    # Any accidental return to nested context/scheduler/lease processes fails.
    function pwsh { throw 'Status attempted to launch a nested PowerShell process.' }
    $withoutReconcile = Read-StatusFixture -NoReconcile
    Assert-Status ($withoutReconcile.state.tasks[0].status -eq 'running') 'NoReconcile changed worker status.'
    Assert-Status ($withoutReconcile.state.scheduler.status -eq 'failed') 'Status missed the dead scheduler.'
    Assert-Status ($withoutReconcile.testLease.free) 'Initial test lane was not free.'

    # Existing status reads do not run the schema/default initialization path.
    $oldConfigWriteTime = [DateTime]::UtcNow.AddDays(-2)
    [IO.File]::SetLastWriteTimeUtc($context.configPath, $oldConfigWriteTime)
    $null = Read-StatusFixture -NoReconcile
    Assert-Status ([IO.File]::GetLastWriteTimeUtc($context.configPath) -eq $oldConfigWriteTime) 'Status rewrote an existing project config during initialization.'

    # A first status for a genuinely new repository retains the old behavior:
    # initialize its private files, then read the live empty factory.
    $newRepository = Join-Path $fixtureRoot 'new repository'
    New-Item -ItemType Directory -Path $newRepository -Force | Out-Null
    & git init --quiet $newRepository
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize new status repository fixture.' }
    $newStatus = (& (Join-Path $PluginRoot 'scripts\get-factory-status.ps1') -Repository $newRepository `
        -ClaudeCommand $fakeRuntime -CodexCommand $fakeRuntime -NoReconcile) | ConvertFrom-Json -DateKind String
    Assert-Status ((Test-Path -LiteralPath $newStatus.context.configPath) -and (Test-Path -LiteralPath $newStatus.context.statePath)) 'First status did not initialize a new factory.'

    $lease = [pscustomobject]@{ version = 1; holder = $null; queue = @(
        [pscustomobject]@{ taskId = 'live-waiter'; phase = 'verify'; token = 'live'; priority = 1; waiterPid = $PID; requestedAt = Get-FactoryUtcTimestamp },
        [pscustomobject]@{ taskId = 'dead-waiter'; phase = 'verify'; token = 'dead'; priority = 1; waiterPid = [int]::MaxValue; requestedAt = Get-FactoryUtcTimestamp }
    ); lastReclaim = $null }
    Write-FactoryJsonAtomic -Path $context.testLeasePath -Value $lease
    $fresh = Read-StatusFixture
    Assert-Status (-not $fresh.reconcileWarning -and -not $fresh.testLeaseError) 'Live collection suppressed a nested-call failure.'
    Assert-Status ($fresh.state.tasks[0].status -eq 'failed') 'Status did not import the worker failure.'
    Assert-Status (@($fresh.testLease.queue).Count -eq 1 -and $fresh.testLease.queue[0].taskId -eq 'live-waiter') 'Status reused an old lease or failed to remove a dead waiter.'
    Assert-Status (@(Get-Content -LiteralPath $callsPath | Where-Object { $_ -like 'agents*' }).Count -eq 0) 'Codex-only status queried Claude.'

    # Completed tasks retain their session metadata for inspection, but their
    # event/transcript artifacts are final and must not be reopened by status.
    $state = Read-FactoryJson -Path $context.statePath
    $doneTask = New-StatusTask -Id 'done-codex-fixture'
    $doneTask.status = 'done'
    $doneTask.backgroundSession = [pscustomobject]@{
        runtime = 'codex'; id = 'done-codex-fixture'; name = 'done-codex-fixture'; sessionId = 'done-thread'
        state = 'done'; processId = 0; transcriptPath = (Join-Path $fixtureRoot 'missing-done-transcript.jsonl')
        lastMessagePath = ''; stderrPath = ''
    }
    $state.tasks = @($state.tasks) + @($doneTask)
    Write-StatusState -Value $state
    $doneEventDirectory = Join-Path $context.eventsPath 'done-codex-fixture'
    New-Item -ItemType Directory -Path $doneEventDirectory -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $doneEventDirectory 'latest.json'), 'invalid json')
    $settledStateWriteTime = [DateTime]::UtcNow.AddDays(-2)
    [IO.File]::SetLastWriteTimeUtc($context.statePath, $settledStateWriteTime)
    $withDone = Read-StatusFixture
    Assert-Status (-not $withDone.reconcileWarning) 'Status reopened malformed artifacts for a completed task.'
    Assert-Status ([IO.File]::GetLastWriteTimeUtc($context.statePath) -eq $settledStateWriteTime) 'Status rewrote unchanged settled session metadata.'

    # File-backed Codex reconciliation does not need to discover or execute a
    # Codex binary. Put an observable `codex.exe` first on PATH to catch it.
    Copy-Item -LiteralPath $fakeRuntime -Destination (Join-Path $fixtureRoot 'codex.exe')
    $env:PATH = "$fixtureRoot;$previousPath"
    $config = Read-FactoryJson -Path $context.configPath
    $config.codexCommand = 'codex'
    Write-FactoryJsonAtomic -Path $context.configPath -Value $config
    $identity = [pscustomobject]@{
        repositoryRoot = $repository; name = 'Factory Fixture'
        sessionId = '12345678-2222-4333-8444-555555555555'; backgroundId = '12345678'
    }
    Write-FactoryJsonAtomic (Join-Path $context.projectData 'orchestrator-session.json') $identity
    [IO.File]::WriteAllText($callsPath, '')
    $withoutCodexProbe = (& (Join-Path $PluginRoot 'scripts\get-factory-status.ps1') -Repository $repository `
        -ClaudeCommand $fakeRuntime) | ConvertFrom-Json -DateKind String
    Assert-Status (-not $withoutCodexProbe.reconcileWarning) "Status without an explicit Codex path failed: $($withoutCodexProbe.reconcileWarning)"
    Assert-Status ($null -eq $withoutCodexProbe.claudeRemoteControl) 'A previous Claude identity leaked into Codex status.'
    Assert-Status (@(Get-Content -LiteralPath $callsPath | Where-Object { $_ -eq '--version' }).Count -eq 0) 'Status probed a Codex executable during file-backed reconciliation.'

    # Mixed and legacy queues still need Claude, and a failed listing must not
    # misclassify a working worker as a missing/stopped session.
    $state = Read-FactoryJson -Path $context.statePath
    $claudeTask = New-StatusTask -Id 'claude-fixture'
    $claudeTask.backgroundSession = [pscustomobject]@{ id = 'claude-fixture'; sessionId = 'claude-thread'; name = 'claude-fixture'; state = 'working' }
    $state.tasks = @($state.tasks) + @($claudeTask)
    Write-StatusState -Value $state
    $mixedConfig = Read-FactoryJson $context.configPath
    Set-FactoryProperty $mixedConfig 'activeRuntimes' ([pscustomobject]@{ orchestrator = 'claude'; worker = 'codex' })
    Write-FactoryJsonAtomic $context.configPath $mixedConfig
    $current = [pscustomobject]@{
        id = $identity.backgroundId; sessionId = $identity.sessionId; cwd = $repository; name = $identity.name
        kind = 'background'; state = 'done'; status = 'idle'; pid = $PID
    }
    $stale = [pscustomobject]@{
        id = 'deadbeef'; sessionId = 'older'; cwd = $repository; name = $identity.name
        kind = 'background'; state = 'stopped'; remoteControlUrl = 'https://claude.ai/code/session_Old'
    }
    $worker = [pscustomobject]@{ id = 'claude-fixture'; sessionId = 'claude-thread'; name = 'claude-fixture'; state = 'working' }
    ConvertTo-Json @($worker, $stale, $current) | Set-Content -LiteralPath $rowsPath
    $mixed = Read-StatusFixture
    Assert-Status (-not $mixed.reconcileWarning) "Mixed reconciliation failed: $($mixed.reconcileWarning)"
    $remote = $mixed.claudeRemoteControl
    Assert-Status ($remote.processState -eq 'running' -and $remote.detail -match "PID $PID.*unverified" -and
        -not $remote.url) 'Status used a stale bridge or mistook a resident done/idle turn for a stopped or connected session.'
    Assert-Status (@(Get-Content -LiteralPath $callsPath | Where-Object { $_ -like 'agents*' }).Count -eq 1) 'Mixed status did not query Claude exactly once.'
    [IO.File]::WriteAllText($rowsPath, 'invalid json')
    $unavailable = Read-StatusFixture
    Assert-Status ($unavailable.claudeRemoteControl.processState -eq 'unknown' -and -not $unavailable.claudeRemoteControl.url) 'Bad Agent View data reported a definite state.'
    Assert-Status (@(Get-Content -LiteralPath $callsPath | Where-Object { $_ -like 'agents*' }).Count -eq 2) 'Status repeated a failed Agent View query.'

    $jobRoot = Join-Path $env:CLAUDE_CONFIG_DIR "jobs/$($current.id)"
    New-Item -ItemType Directory -Path $jobRoot -Force | Out-Null
    $jobPath = Join-Path $jobRoot 'state.json'
    $job = [pscustomobject]@{ sessionId = $current.sessionId; cwd = $repository; bridgeSessionId = 'session_Current' }
    $job | ConvertTo-Json | Set-Content -LiteralPath $jobPath
    $current.pid = 0
    Set-FactoryProperty $current 'remoteControlUrl' 'https://claude.ai/code/session_Old?redirect=foreign'
    ConvertTo-Json @($stale, $current) | Set-Content -LiteralPath $rowsPath
    $offline = (Read-StatusFixture -NoReconcile).claudeRemoteControl
    Assert-Status ($offline.processState -eq 'stopped' -and $offline.detail -match 'offline' -and
        $offline.url -ceq 'https://claude.ai/code/session_Current') 'Stopped status lost the current bridge or trusted an invalid URL.'
    foreach ($invalid in @(
        @{ sessionId = 'old'; cwd = $repository; bridgeSessionId = 'session_Old' },
        @{ sessionId = $current.sessionId; cwd = "$repository-other"; bridgeSessionId = 'session_Foreign' },
        @{ sessionId = $current.sessionId; cwd = $repository; bridgeSessionId = "cse_Bad`n" }
    )) {
        $invalid | ConvertTo-Json | Set-Content -LiteralPath $jobPath
        $unverified = (Read-StatusFixture -NoReconcile).claudeRemoteControl
        Assert-Status ($unverified.processState -eq 'stopped' -and -not $unverified.url) 'Unverified job metadata supplied a bridge or hid the stopped process.'
    }
    Write-FactoryJsonAtomic $context.configPath $config
    $retained = @($unavailable.state.tasks | Where-Object { $_.id -eq 'claude-fixture' })[0]
    Assert-Status ($retained.status -eq 'running' -and $retained.backgroundSession.state -eq 'working') 'Unavailable Claude listing stopped a worker.'

    # Fresh malformed lease data is surfaced, not hidden by the earlier result.
    [IO.File]::WriteAllText($context.testLeasePath, 'invalid json')
    $badLease = Read-StatusFixture -NoReconcile
    Assert-Status ([bool]$badLease.testLeaseError) 'Status hid malformed live lease data.'
    [IO.File]::WriteAllText($context.testLeasePath, '{"version":1,"holder":null,"queue":[]}')

    $state = Read-FactoryJson -Path $context.statePath
    $badEventTask = New-StatusTask -Id 'bad-event-fixture'
    $badEventTask.backgroundSession = [pscustomobject]@{
        runtime = 'codex'; id = 'bad-event-fixture'; name = 'bad-event-fixture'; sessionId = 'bad-event-thread'
        state = 'working'; processId = 0; transcriptPath = (Join-Path $fixtureRoot 'nonterminal.jsonl')
        lastMessagePath = ''; stderrPath = ''
    }
    [IO.File]::WriteAllText($badEventTask.backgroundSession.transcriptPath, '{"type":"thread.started","thread_id":"bad-event-thread"}')
    $state.tasks = @($state.tasks) + @($badEventTask)
    Write-StatusState -Value $state
    $badEventDirectory = Join-Path $context.eventsPath 'bad-event-fixture'
    New-Item -ItemType Directory -Path $badEventDirectory -Force | Out-Null
    $badEventPath = Join-Path $badEventDirectory 'latest.json'
    [IO.File]::WriteAllText($badEventPath, 'invalid json')
    $badEvent = Read-StatusFixture
    $failedEventTask = @($badEvent.state.tasks | Where-Object { $_.id -eq 'bad-event-fixture' })[0]
    Assert-Status (-not $badEvent.reconcileWarning -and $failedEventTask.status -eq 'failed' -and
        $failedEventTask.error -like 'Reconciliation failed for task*') 'Status did not isolate a malformed worker event on its task.'
    Assert-Status (@($badEvent.state.tasks).Count -eq 4 -and $badEvent.testLease.free) 'Per-task reconciliation failure lost saved tasks or skipped lease status.'
    Remove-Item -LiteralPath $badEventPath

    # Exercise the public command in both hosts, including filtering and errors.
    foreach ($hostCommand in @($pwshPath, (Get-Command pwsh -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source))) {
        if (-not $hostCommand) { continue }
        $output = & $hostCommand -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') status failed `
            -Repository $repository -ClaudeCommand $fakeRuntime -CodexCommand $fakeRuntime -NoReconcile | Out-String
        Assert-Status ($LASTEXITCODE -eq 0 -and $output.Contains('codex-fixture') -and -not $output.Contains('claude-fixture')) 'Public status filtering or JSON transport failed.'
        Assert-Status ($output.Contains('test lane free')) 'Public status omitted live test-lane state.'
    }
    & git -C $repository -c user.name=FactoryTest -c user.email=test@example.invalid -c commit.gpgsign=false commit --allow-empty -qm 'review base'
    $reviewBase = (& git -C $repository rev-parse HEAD).Trim()
    & git -C $repository update-ref refs/remotes/origin/develop $reviewBase
    $reviewTask = New-StatusTask -Id 'stale-review'
    $reviewTask.status = 'awaiting-review'
    $reviewTask.commit = 'a' * 40
    $reviewTask.workerResult = [pscustomobject]@{ commit = $reviewTask.commit }
    $plan = [pscustomobject]@{
        version = 1; taskId = $reviewTask.id; taskCommit = $reviewTask.commit
        remote = 'origin'; developmentBranch = 'develop'; developmentBase = $reviewBase
        productionBranch = ''; productionBase = ''; productionMode = 'development-only'
        allowUnrelatedDevelopCommitsToProduction = $false
        integrationTestCommands = @('Write-Output checked'); releaseTestCommands = @()
        autoPushDevelopment = $true; autoPromoteToProduction = $false; createdAt = Get-FactoryUtcTimestamp
    }
    $plan | Add-Member -NotePropertyName planHash -NotePropertyValue (Get-FactoryIntegrationPlanHash $plan)
    $reviewTask.review = [pscustomobject]@{ verdict = 'approved'; commit = $reviewTask.commit; humanCall = [pscustomobject]@{ required = $false; reason = '' }; integrationPlan = $plan }
    $state = Read-FactoryJson -Path $context.statePath
    $state.tasks = @($state.tasks) + @($reviewTask)
    Write-StatusState -Value $state
    $ready = (& $pwshPath -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') status -Repository $repository -NoReconcile | Out-String)
    Assert-Status ($ready -match 'GO.*stale-review' -and $ready -match 'go stale-review') 'Current approved review did not offer GO.'
    & git -C $repository -c user.name=FactoryTest -c user.email=test@example.invalid -c commit.gpgsign=false commit --allow-empty -qm 'new development tip'
    $newTip = (& git -C $repository rev-parse HEAD).Trim()
    & git -C $repository update-ref refs/remotes/origin/develop $newTip
    $stale = (& $pwshPath -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') status -Repository $repository -NoReconcile | Out-String)
    $inspection = (& $pwshPath -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') inspect stale-review -Repository $repository -NoReconcile | Out-String)
    Assert-Status ($stale -match 'SYNC.*stale-review' -and $stale -match 'sync stale-review' -and $stale -notmatch 'GO.*stale-review') 'Stale review still advertised GO.'
    Assert-Status ($inspection -match 'Review base is behind' -and $inspection -match 'sync stale-review') 'Inspect hid the stale review base.'
    $evidenceTask = New-StatusTask -Id 'change-evidence'
    $evidenceTask.status = 'awaiting-review'
    $evidenceTask.commit = 'c' * 40
    $evidenceTask.workerResult = [pscustomobject]@{
        commit = $evidenceTask.commit
        notes = 'Fixture tests/fixtures/case.json: old input -> new output; checked by tests/CaseTest.php.'
        changedFiles = @('src/Feature.php', 'tests/fixtures/case.json', 'tests/CaseTest.php', 'docs/guide.md')
        commitSizes = @(
            [pscustomobject]@{ commit = ('d' * 40); added = 10; deleted = 2; aboveTarget = $false },
            [pscustomobject]@{ commit = $evidenceTask.commit; added = 5; deleted = 1; aboveTarget = $false }
        )
        tests = @([pscustomobject]@{ command = 'php tests/CaseTest.php'; status = 'passed'; summary = 'case passed' })
        publicMirrorCheck = [pscustomobject]@{ status = 'skipped'; summary = 'Gitleaks unavailable. Scan deferred to CI.' }
    }
    $state = Read-FactoryJson -Path $context.statePath
    $state.tasks = @($state.tasks) + @($evidenceTask)
    Write-StatusState -Value $state
    $evidenceInspect = (& $pwshPath -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') inspect change-evidence -Repository $repository -NoReconcile | Out-String)
    Assert-Status ($evidenceInspect -match 'Change map: 4 files; tests 1, fixtures 1, docs 1, other 1') 'Inspect did not group changed files.'
    Assert-Status ($evidenceInspect.Contains('Gitleaks unavailable. Scan deferred to CI.')) 'Inspect hid the skipped public mirror scan.'
    Assert-Status ($evidenceInspect -match 'Fixture: tests/fixtures/case.json' -and
        $evidenceInspect -match 'Series commit: dddddddd' -and
        $evidenceInspect -match 'Series commit: cccccccc' -and
        $evidenceInspect -match 'Test: passed') 'Inspect lost fixture, commit-series, or test evidence.'
    $go = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/task-action.ps1'), '-Repository', $repository, '-Action', 'go', '-TaskId', 'stale-review')
    Assert-Status ($go.exitCode -ne 0 -and $go.output -match 'Run sync and review again') 'GO accepted a review with a known stale base.'
    $afterGo = @( (Read-FactoryJson -Path $context.statePath).tasks | Where-Object id -eq 'stale-review' )[0]
    Assert-Status ($afterGo.status -eq 'awaiting-review' -and $null -eq $afterGo.approval) 'Rejected GO changed the task ledger.'

    # An approved task with an unconfirmed merge gate still needs to render in
    # both public views. Its next action takes a separate path from review GO.
    $gateTask = New-StatusTask -Id 'pending-merge-gate'
    $gateTask.status = 'approved'
    $gateTask.commit = 'b' * 40
    Set-FactoryProperty -Target $gateTask -Name 'mergeGate' -Value ([pscustomobject]@{
        commit = $gateTask.commit; requestedAt = Get-FactoryUtcTimestamp; confirmedAt = $null; via = $null
    })
    $gateTask.approval = [pscustomobject]@{ commit = $gateTask.commit; mode = 'reviewed' }
    $state = Read-FactoryJson -Path $context.statePath
    $state.tasks = @($state.tasks) + @($gateTask)
    Write-StatusState -Value $state
    $gateStatus = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'status', '-Repository', $repository, '-NoReconcile')
    $gateInspect = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'inspect', $gateTask.id, '-Repository', $repository, '-NoReconcile')
    Assert-Status ($gateStatus.exitCode -eq 0 -and $gateStatus.stdout -match 'Needs your action' -and
        $gateStatus.stdout -match 'MERGE GATE.*pending-merge-gate' -and
        $gateStatus.stdout -match 'factory merge pending-merge-gate --yes') "Status did not show the pending merge gate: $($gateStatus.stderr)"
    Assert-Status ($gateInspect.exitCode -eq 0 -and $gateInspect.stdout -match 'Task pending-merge-gate' -and
        $gateInspect.stdout -match 'factory merge pending-merge-gate --yes') "Inspect did not show the pending merge gate: $($gateInspect.stderr)"
    Write-Host 'Factory live status regressions passed.' -ForegroundColor Green
} finally {
    if ($null -ne $originalPowerShellFunction) {
        Set-Item Function:\pwsh -Value $originalPowerShellFunction.ScriptBlock
    } else { Remove-Item Function:\pwsh -ErrorAction SilentlyContinue }
    foreach ($entry in $previous.GetEnumerator()) {
        [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, 'Process')
    }
    $env:PATH = $previousPath
    $fullFixture = [IO.Path]::GetFullPath($fixtureRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    if ((Split-Path -Parent $fullFixture) -ne $tempRoot -or (Split-Path -Leaf $fullFixture) -notlike 'factory-status-*') {
        throw "Unsafe status fixture cleanup: $fullFixture"
    }
    Remove-Item -LiteralPath $fullFixture -Recurse -Force
}
