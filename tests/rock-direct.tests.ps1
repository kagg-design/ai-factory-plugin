#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$PluginRoot)
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\rock-actions.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')
function Assert-Rock { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Assert-RockThrows { param([scriptblock]$Code, [string]$Pattern) $caught = ''; try { & $Code | Out-Null } catch { $caught = $_.Exception.Message }; Assert-Rock ($caught -match $Pattern) "Expected '$Pattern', got '$caught'." }
$manifest = Read-FactoryJson (Join-Path $PluginRoot 'MANIFEST.json')
foreach ($required in @('scripts/rock-common.ps1', 'scripts/rock-actions.ps1', 'scripts/rock-control.ps1', 'scripts/rock-direct-cycle.ps1', 'scripts/rock-coordinator.ps1', 'scripts/rock-browser.ps1',
    'resources/rock-direct-instructions.md', 'resources/rock-result.schema.json',
    'tests/rock-direct.tests.ps1', 'tests/rock-scheduler-compat.tests.ps1', 'tests/codex-slot-fill.helpers.ps1')) {
    Assert-Rock ($required -in @($manifest.files) -and (Test-Path -LiteralPath (Join-Path $PluginRoot $required) -PathType Leaf)) "Bundle omits a required ROCK file: $required"
}
$testRoot = Join-Path ([IO.Path]::GetTempPath()) "factory-rock-tests-$([Guid]::NewGuid().ToString('N'))"
$oldFactoryHome = $env:CLAUDE_FACTORY_HOME
$oldClaudeCommand = $env:CLAUDE_FACTORY_CLAUDE_COMMAND
$oldSessionRegistry = $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE
$oldAgentCwd = $env:CLAUDE_FACTORY_TEST_AGENT_CWD
$oldStopFailId = $env:CLAUDE_FACTORY_TEST_STOP_FAIL_ID
$oldEventActor = $env:CLAUDE_FACTORY_EVENT_ACTOR
$env:CLAUDE_FACTORY_HOME = Join-Path $testRoot 'factory'
$repository = Join-Path $testRoot 'repository'
$configurationPath = Join-Path $testRoot 'rock-config.json'
function Update-RockFixtureState {
    param([scriptblock]$Mutator)
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
    try { $state = Read-FactoryJson $context.statePath; & $Mutator $state; Write-FactoryJsonAtomic $context.statePath $state } finally { Exit-FactoryMutex $mutex }
}
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    git -C $repository init --quiet
    git -C $repository config user.name 'ROCK Test'
    git -C $repository config user.email 'rock-test@example.test'
    git -C $repository config commit.gpgsign false
    [IO.File]::WriteAllText((Join-Path $repository 'README.txt'), 'fixture')
    git -C $repository add README.txt
    git -C $repository commit --quiet -m fixture
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $configuration = [ordered]@{
        claudePath = 'must-never-run'; timeoutMinutes = 1
        direct = @{ enabled = $true; memoryDir = (Join-Path $testRoot 'rocks') }
        orchestrators = @(
            @{ name = 'alpha'; epicGid = '100'; epicUrl = 'https://app.asana.com/0/0/100?focus=true#comment'; repoPath = $repository; extraDirs = @(); ownedTasks = @(@{taskId='123';repository=$repository;requiresMergeGate=$true}, @{taskId='124';repository=$repository}); watchedTasks = @() },
            @{ name = 'beta'; epicGid = '200'; epicUrl = 'https://app.asana.com/0/0/200'; repoPath = $repository; extraDirs = @(); ownedTasks = @(); watchedTasks = @(@{taskId='123';repository=$repository}) }
        )
    }
    Write-FactoryJsonAtomic $configurationPath $configuration
    $rock = Get-FactoryRockConfiguration -ConfigPath $configurationPath
    Assert-Rock ($rock.orchestrators[0].epicUrl -ceq 'https://app.asana.com/0/0/100') 'Direct ROCK did not strip the browser query and fragment.'
    $configuration.orchestrators[0].epicUrl = 'https://app.asana.com/0/0/999?focus=true'
    Write-FactoryJsonAtomic $configurationPath $configuration
    Assert-RockThrows { Get-FactoryRockConfiguration -ConfigPath $configurationPath } 'epicUrl.*epicGid'
    $configuration.orchestrators[0].epicUrl = 'https://app.asana.com/0/0/100?focus=true#comment'
    Write-FactoryJsonAtomic $configurationPath $configuration
    $owner = Get-FactoryRockOrchestrator $rock '100'
    $watcher = Get-FactoryRockOrchestrator $rock '200'
    $config = Read-FactoryJson $context.configPath
    $config.rocks.enabled = $true; $config.rocks.configPath = $configurationPath
    $config.nativeScheduler.enabled = $false
    $config.asana.tokenEnv = 'FACTORY_ROCK_TEST_' + [Guid]::NewGuid().ToString('N')
    Write-FactoryJsonAtomic $context.configPath $config
    Update-RockFixtureState { param($state) $state.active = $true }
    & {
        $counter = [pscustomobject]@{value=0}
        function Start-Process { param($FilePath,$WindowStyle,$ArgumentList,[switch]$PassThru) $counter.value++; return [pscustomobject]@{Id=12345} }
        $config.launcher.path = Join-Path $PluginRoot 'rock-cycle.ps1'
        Start-FactoryRockCycle -Config $config -Reason Done -Gid '123'
        Assert-Rock ($counter.value -eq 0) 'Direct owner received a duplicate legacy launcher wake.'
        Start-FactoryRockCycle -Config $config -Reason Done -Gid '999'
        Assert-Rock ($counter.value -eq 1) 'A direct pilot disabled legacy wake-ups for unbound tasks.'
    }

    Assert-Rock ((Get-FactoryRockPaths $rock '100').root -ne (Get-FactoryRockPaths $rock '200').root) 'ROCKs share state.'
    $renamed = $owner.name; $owner.name = 'renamed'
    Assert-Rock ((Get-FactoryRockPaths $rock '100').root -like '*\100') 'Rename changes ROCK storage identity.'
    $owner.name = $renamed
    Assert-Rock (Test-FactoryRockBinding $owner '123' $repository) 'Owner binding missing.'
    Assert-Rock (-not (Test-FactoryRockBinding $watcher '123' $repository)) 'Watcher has owner authority.'
    Assert-Rock (Test-FactoryRockBinding $watcher '123' $repository -IncludeWatched) 'Watcher did not receive observations.'
    Assert-RockThrows { Get-FactoryRockPaths $rock '..\escape' } 'identity'
    $dryRun = @(& (Join-Path $PluginRoot 'rock-cycle.ps1') -ConfigPath $configurationPath -DryRun)
    Assert-Rock (($dryRun -join ' ') -match 'Direct ROCK' -and -not (Test-Path -LiteralPath $rock.direct.memoryDir)) 'Direct dry-run wrote state or launched work.'
    $configuration.direct.memoryDir = Join-Path $repository 'private'
    Write-FactoryJsonAtomic $configurationPath $configuration
    Assert-RockThrows { Get-FactoryRockConfiguration -ConfigPath $configurationPath } 'outside Git'
    $configuration.direct.memoryDir = Join-Path $testRoot 'rocks'
    Write-FactoryJsonAtomic $configurationPath $configuration
    $configuration.orchestrators[1].ownedTasks = @(@{taskId='123';repository=$repository})
    Assert-RockThrows { Write-FactoryJsonAtomic $configurationPath $configuration; Get-FactoryRockConfiguration -ConfigPath $configurationPath } 'multiple ROCK owners|Duplicate'
    $configuration.orchestrators[1].ownedTasks = @()
    Write-FactoryJsonAtomic $configurationPath $configuration

    $payload = @{ kind = 'done'; taskId = '123'; repository = $repository; owner = $true }
    $head = (& git -C $repository rev-parse HEAD).Trim()
    $probe = Join-Path $testRoot 'child-scope.ps1'
    [IO.File]::WriteAllText($probe, '. (Join-Path $args[0] "scripts\rock-common.ps1"); Invoke-FactoryNativeProcess -Command git -Arguments @("--version") | ConvertTo-Json')
    $nativeProbe = & $probe $PluginRoot | ConvertFrom-Json -DateKind String
    Assert-Rock ($nativeProbe.exitCode -eq 0 -and $nativeProbe.stdout -match 'git version') 'Public child scope lost native-process UTF-8 configuration.'
    $codePath = Write-FactoryRockCodeEvidence -Orchestrator $owner -Event ([pscustomobject]@{payload=[pscustomobject]@{commit=$head;taskId='123';repository=$repository}}) -Path (Join-Path $testRoot 'code-evidence.json')
    $codeEvidence = Read-FactoryJson $codePath
    Assert-Rock ($codeEvidence.available -and $codeEvidence.commit -ceq $head -and $codeEvidence.diff -match 'fixture') 'Exact local commit evidence was not captured.'
    Assert-Rock (@($codeEvidence.files | Where-Object { $_.path -eq 'README.txt' -and $_.content -eq 'fixture' }).Count -eq 1) 'Exact full-file evidence was not captured from the task commit.'
    Assert-RockThrows { Write-FactoryRockCodeEvidence -Orchestrator $watcher -Event ([pscustomobject]@{payload=[pscustomobject]@{commit=$head;taskId='124';repository=$repository}}) -Path (Join-Path $testRoot 'forbidden-code.json') } 'configured ROCK task'
    $eventPath = Add-FactoryRockEvent $rock '100' 'completed-123' $payload
    $again = Add-FactoryRockEvent $rock '100' 'completed-123' @{ kind = 'tampered' }
    Assert-Rock ($again -ceq $eventPath -and (Read-FactoryJson $again).payload.kind -eq 'done') 'Event deduplication changed original evidence.'
    $eventId = (Read-FactoryJson $eventPath).id
    $valid = @{ version = 1; eventId = $eventId; summary = 'Current checkpoint'; decisions = @('Keep the existing contract'); actions = @() } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    $result = ConvertFrom-FactoryRockResult $valid $eventId
    Assert-Rock ($result.summary -eq 'Current checkpoint') 'Result could not be parsed.'
    $wrapped = @{result="ROCK_RESULT`n$valid";is_error=$false} | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 15
    Assert-Rock ((ConvertFrom-FactoryRockResult $wrapped $eventId).eventId -ceq $eventId) 'CLI JSON envelope was not parsed.'
    $wrapRockText = { param([string]$text) @{result=$text;is_error=$false} | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 15 }
    $preamble = "Some prose.`n`nROCK_RESULT`n$valid"
    Assert-Rock ((ConvertFrom-FactoryRockResult (& $wrapRockText $preamble) $eventId).summary -ceq $result.summary) 'ROCK_RESULT after prose was not parsed.'
    $fenced = '```json' + "`n$valid`n" + '```'
    foreach ($text in @("ROCK_RESULT`n$fenced", "Some prose.`n`nROCK_RESULT`n$fenced")) {
        Assert-Rock ((ConvertFrom-FactoryRockResult (& $wrapRockText $text) $eventId).eventId -ceq $eventId) 'Fenced ROCK_RESULT was not parsed.'
    }
    Assert-RockThrows { ConvertFrom-FactoryRockResult (& $wrapRockText 'Some prose only.') $eventId } 'no ROCK_RESULT marker'
    Assert-RockThrows { ConvertFrom-FactoryRockResult (& $wrapRockText "ROCK_RESULT`n$valid`nROCK_RESULT`n$valid") $eventId } 'multiple ROCK_RESULT markers'
    Assert-RockThrows { ConvertFrom-FactoryRockResult (& $wrapRockText "ROCK_RESULT`n$valid`nExtra text") $eventId } 'trailing text'
    Assert-RockThrows { ConvertFrom-FactoryRockResult (& $wrapRockText ('ROCK_RESULT' + "`n" + '{"version": broken}')) $eventId } 'Invalid ROCK_RESULT JSON'
    Assert-RockThrows { ConvertFrom-FactoryRockResult (@{result="ROCK_RESULT`n$valid";is_error=$true} | ConvertTo-Json -Depth 15) $eventId } 'reported an error'
    $unknown = @{version=1;eventId=$eventId;summary='x';decisions=@();actions=@();extra='x'} | ConvertTo-Json -Depth 10
    Assert-RockThrows { ConvertFrom-FactoryRockResult (& $wrapRockText "Some prose.`nROCK_RESULT`n$unknown") $eventId } 'Unknown ROCK result field'
    Assert-RockThrows { ConvertFrom-FactoryRockResult $valid ('a' * 64) } 'match'
    $forbidden = @{version=1;eventId=$eventId;summary='x';decisions=@();actions=@(@{id='go';type='approve';text='approve'})} | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    Assert-RockThrows { ConvertFrom-FactoryRockResult $forbidden $eventId } 'Unsupported'
    $forged = @{version=1;eventId=$eventId;summary='x';decisions=@(@{actor='operator';text='yes'});actions=@()} | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    Assert-RockThrows { ConvertFrom-FactoryRockResult $forged $eventId } 'decision'

    $script:modelCalls = 0
    Invoke-FactoryRockEvent $rock $owner $eventPath { param($prompt, $request) $script:modelCalls++; $valid }
    Assert-Rock ((Read-FactoryJson $eventPath).status -eq 'completed') 'Memory-only cycle did not complete.'
    Invoke-FactoryRockEvent $rock $owner $eventPath { throw 'Completed cycle reran' }
    $memory = Read-FactoryRockMemory $rock '100'
    Assert-Rock ($script:modelCalls -eq 1 -and $memory.decisions.Count -eq 1 -and $memory.decisions[0].actor -eq 'rock:100') 'Decision attribution/deduplication failed.'
    Assert-Rock ($memory.summary -eq 'Current checkpoint') 'Checkpoint did not survive a fresh read.'
    $null = Update-FactoryRockMemory $rock '100' { param($row) $row.summary = 'Newer checkpoint' }
    Assert-Rock (Test-Path -LiteralPath "$((Get-FactoryRockPaths $rock '100').memory).previous.bak") 'Memory lost its preceding recovery revision.'

    $event = Read-FactoryJson $eventPath
    $dispatch = [pscustomobject]@{id='dispatch';type='dispatch';taskId='123';repository=$repository;title='Native direct task';brief='Implement within existing requirements';acceptanceCriteria=@('Pass focused tests')}
    Invoke-FactoryRockAction $rock $owner $event $dispatch
    Invoke-FactoryRockAction $rock $owner $event $dispatch
    $state = Read-FactoryJson $context.statePath
    Assert-Rock ($state.tasks.Count -eq 1 -and $state.tasks[0].rockId -eq '100' -and $state.tasks[0].status -eq 'queued') 'Direct intake did not queue exactly one task.'
    Assert-Rock ($state.tasks[0].brief -match 'Merge gate: ask operator before merging' -and -not $state.tasks[0].asanaMode) 'Direct intake dropped a configured merge gate or entered the Asana transport.'
    Assert-RockThrows { Invoke-FactoryRockAction $rock $watcher $event $dispatch } 'ownership'
    Assert-RockThrows { $dispatch.id='different'; Invoke-FactoryRockAction $rock $owner $event $dispatch } 'existing'
    $dispatch.id = 'dispatch'

    $worktree = Join-Path $testRoot 'retained-worker'; $null = New-Item -ItemType Directory -Path $worktree
    Update-RockFixtureState {
        param($state)
        $task = $state.tasks[0]; $task.status='running'; $task.attempts=1; $task.worktree=$worktree
    }
    # Each entry point pins its own event actor, whatever the caller's environment says.
    $env:CLAUDE_FACTORY_EVENT_ACTOR = 'operator'
    $null = & (Join-Path $PluginRoot 'scripts\asana-question.ps1') -Repository $repository -TaskId '123' -Question 'Which option?' -QuestionContext 'Existing requirements' -Options 'A or B'
    Assert-Rock (@(Read-FactoryEvents -ProjectData $context.projectData -TaskId '123' | Where-Object type -eq 'question.asked')[-1].actor -eq 'worker') 'A ROCK question was not attributed to the worker.'
    $questionToken = (Read-FactoryJson $context.statePath).tasks[0].asanaQuestion.storyGid
    Assert-Rock ($questionToken -like 'rock:*') 'Question creation did not use the local transport without a token.'
    $config.rocks.enabled=$false; Write-FactoryJsonAtomic $context.configPath $config
    Assert-RockThrows { & (Join-Path $PluginRoot 'scripts\asana-question.ps1') -Repository $repository -TaskId '123' -Question 'Another?' -QuestionContext 'Disabled direct transport' -Options 'A or B' } 'configuration is unavailable'
    $config.rocks.enabled=$true; Write-FactoryJsonAtomic $context.configPath $config
    $null = & (Join-Path $PluginRoot 'scripts\asana-question.ps1') -Repository $repository -TaskId '123' -Question 'Which option?' -QuestionContext 'Existing requirements' -Options 'A or B'
    Assert-Rock ((Read-FactoryJson $context.statePath).tasks[0].asanaQuestion.storyGid -ceq $questionToken) 'Repeated question changed its correlation ID.'
    Update-RockFixtureState { param($state) $state.tasks[0].status='blocked'; $state.tasks[0].workerResult = [pscustomobject]@{status='blocked'} }
    $state = Read-FactoryJson $context.statePath
    Sync-FactoryRockTaskEvents $context $config $state
    $events = @(Get-ChildItem (Get-FactoryRockPaths $rock '100').events -Filter '*.json' | ForEach-Object { Read-FactoryJson $_.FullName })
    $questionEvent = @($events | Where-Object { $_.payload.kind -eq 'Question' })[0]
    Assert-Rock ($null -ne $questionEvent) 'Question was not durably published.'
    $watcherEvents = @(Get-ChildItem (Get-FactoryRockPaths $rock '200').events -Filter '*.json' | ForEach-Object { Read-FactoryJson $_.FullName })
    Assert-Rock ($watcherEvents.Count -eq 1 -and -not $watcherEvents[0].payload.owner) 'Watched question granted owner authority.'
    $answer = [pscustomobject]@{id='answer';type='answer';taskId='123';repository=$repository;questionId=$questionToken;text='Use the documented option A.'}
    Update-RockFixtureState { param($state) $state.paused=$true }
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $questionEvent $answer } 'paused'
    Assert-Rock ((Read-FactoryJson $context.statePath).paused) 'ROCK silently unpaused Factory.'
    Update-RockFixtureState { param($state) $state.paused=$false; $state.tasks[0].asanaQuestion.requiresHuman=$true }
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $questionEvent $answer } 'operator decision'
    Update-RockFixtureState { param($state) $state.tasks[0].asanaQuestion.requiresHuman=$false }
    Update-RockFixtureState { param($state) $state.active=$false }
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $questionEvent $answer } 'inactive'
    Assert-Rock (-not (Read-FactoryJson $context.statePath).active) 'ROCK reactivated an inactive Factory.'
    $inactiveEdges = @(Get-FactoryRockAttentionEvents $context $config | Where-Object kind -eq 'rock-factory-inactive')
    Assert-Rock ($inactiveEdges.Count -eq 1 -and $inactiveEdges[0].humanDecision -and -not $inactiveEdges[0].aiActionable) 'Inactive Factory did not request an explicit human resume.'
    Update-RockFixtureState { param($state) $state.active=$true; $state.tasks[0].status='held' }
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $questionEvent $answer } 'held'
    Update-RockFixtureState { param($state) $state.tasks[0].status='blocked' }
    $answer.questionId = 'rock:stale'
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $questionEvent $answer } 'correlate'
    $answer.questionId = $questionToken
    Invoke-FactoryRockAction $rock $owner $questionEvent $answer
    Invoke-FactoryRockAction $rock $owner $questionEvent $answer
    $state = Read-FactoryJson $context.statePath
    Assert-Rock ($state.tasks[0].status -eq 'queued' -and $state.tasks[0].attempts -eq 2 -and $null -eq $state.tasks[0].asanaQuestion) 'Direct answer did not resume once.'
    Assert-Rock ($state.tasks[0].rockAnswer.actor -eq 'rock:100' -and -not $state.tasks[0].approval) 'ROCK impersonated the operator or granted approval.'
    $answered = @(Read-FactoryEvents -ProjectData $context.projectData -TaskId '123' | Where-Object type -eq 'question.answered')
    Assert-Rock ($answered.Count -eq 1 -and $answered[0].actor -eq 'orchestrator' -and $answered[0].data.questionId -ceq $questionToken) 'The ROCK answer was not one orchestrator event paired with its question.'
    Assert-Rock ((Get-Content (Join-Path $worktree 'FACTORY-DECISIONS.md') -Raw) -match 'documented option') 'Worker did not receive its answer.'
    Update-RockFixtureState { param($state) $state.tasks[0].status='running'; $state.tasks[0].workerResult=$null }
    $null = & (Join-Path $PluginRoot 'scripts\asana-question.ps1') -Repository $repository -TaskId '123' -Question 'Approve scope?' -QuestionContext 'Needs a human decision' -Options 'A or B' -RequiresHuman
    Update-RockFixtureState { param($state) $state.tasks[0].status='blocked'; $state.tasks[0].workerResult=[pscustomobject]@{status='blocked'} }
    $operatorOutput = @(& (Join-Path $PluginRoot 'factory.ps1') answer '123' --text 'Keep scope A.' -Repository $repository -NoReconcile 3>&1)
    $closeWarnings = @($operatorOutput | Where-Object { $_ -is [Management.Automation.WarningRecord] -and $_.Message -match 'question records were not closed' } | ForEach-Object Message)
    Assert-Rock ($closeWarnings.Count -eq 0) "The operator answer left its question records open: $($closeWarnings -join '; ')"
    Assert-Rock (-not @((Read-FactoryJson (Join-Path $context.projectData 'questions\records.json')).records | Where-Object { $_.taskId -ceq '123' -and $_.status -ceq 'open' }).Count) 'The operator answer left an open question record for the task.'
    $operatorState = Read-FactoryJson $context.statePath
    Assert-Rock ($operatorState.tasks[0].rockAnswer.actor -eq 'operator' -and $operatorState.tasks[0].attempts -eq 3 -and -not $operatorState.tasks[0].approval) 'Operator answer was not attributed correctly or approved publication.'
    $env:CLAUDE_FACTORY_EVENT_ACTOR = 'worker'
    Assert-Rock (@(Read-FactoryEvents -ProjectData $context.projectData -TaskId '123' | Where-Object type -eq 'question.answered')[-1].actor -eq 'operator') 'The CLI answer was not attributed to the operator.'
    Sync-FactoryRockTaskEvents $context $config $operatorState
    $revision = (Read-FactoryRockMemory $rock '100').revision
    Sync-FactoryRockTaskEvents $context $config $operatorState
    Assert-Rock ((Read-FactoryRockMemory $rock '100').revision -eq $revision) 'Routine polling rewrote an already-imported operator decision.'

    # A ROCK escalation may be answered in an operator-answer event whose
    # planner paraphrases the operator. Only the operator's exact text may
    # become the worker decision.
    Update-RockFixtureState { param($state) $state.tasks[0].status='running'; $state.tasks[0].workerResult=$null }
    $null = & (Join-Path $PluginRoot 'scripts\asana-question.ps1') -Repository $repository -TaskId '123' -Question 'Choose encryption scope?' -QuestionContext 'Requires the operator' -Options 'A or B' -RequiresHuman
    $fakeClaude = Join-Path $testRoot 'claude-fixture.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PluginRoot 'tests\FakeClaude.cs') -OutputAssembly $fakeClaude
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $fakeClaude
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = Join-Path $testRoot 'sessions.tsv'
    $env:CLAUDE_FACTORY_TEST_AGENT_CWD = $worktree
    [IO.File]::WriteAllText($env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE, "launch`trockidle123`t$worktree`tfactory-123`tblocked" + [Environment]::NewLine)
    $sessionStarted = [DateTime]::UtcNow.AddMinutes(-2).ToString('o')
    Update-RockFixtureState {
        param($state)
        $state.tasks[0].status='blocked'; $state.tasks[0].workerResult=[pscustomobject]@{status='blocked'}
        $state.tasks[0].backgroundSession=[pscustomobject]@{runtime='claude';id='rockidle123';sessionId='rockidle123-session';state='blocked';startedAt=$sessionStarted}
        Set-FactoryProperty $state.tasks[0] 'resultRecordedAt' (Get-FactoryUtcTimestamp)
    }
    $relayTask = (Read-FactoryJson $context.statePath).tasks[0]
    Sync-FactoryRockTaskEvents $context $config (Read-FactoryJson $context.statePath)
    $relaySource = @(Get-ChildItem (Get-FactoryRockPaths $rock '100').events -Filter '*.json' | ForEach-Object { Read-FactoryJson $_.FullName } | Where-Object { $_.payload.kind -eq 'Question' -and $_.payload.question.storyGid -ceq $relayTask.asanaQuestion.storyGid })[0]
    Assert-Rock ($null -ne $relaySource) 'Relay source question was not published.'
    $escalate = [pscustomobject]@{id='ask-relay';type='escalate';text='Choose the encryption scope.'}
    Invoke-FactoryRockAction $rock $owner $relaySource $escalate
    $relaySource.result = [pscustomobject]@{ actions = @($escalate) }
    $relaySource.receipts = @('ask-relay')
    Write-FactoryRockJson (Join-Path (Get-FactoryRockPaths $rock '100').events "$($relaySource.id).json") $relaySource
    $escalationId = "$($relaySource.id)/ask-relay"
    $operatorText = 'Option A (operator): count managed storage encryption as sufficient.'
    $null = Update-FactoryRockMemory $rock '100' {
        param($memory)
        $question = @($memory.questions | Where-Object { $_.id -ceq $escalationId })[0]
        $question.status = 'answered'; $question.answer = $operatorText
    }
    $relayPath = Add-FactoryRockEvent $rock '100' 'operator-answer/relay-fixture' @{kind='operator-answer';questionId=$escalationId;text=$operatorText;owner=$false}
    $relayEvent = Read-FactoryJson $relayPath
    $relayAnswer = [pscustomobject]@{id='answer-relay';type='answer';taskId='123';repository=$repository;questionId=[string]$relayTask.asanaQuestion.storyGid;text='The operator decided Option A for the current scope.'}
    $relayAnswer.taskId = '124'
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $relayEvent $relayAnswer } 'correlate'
    $relayAnswer.taskId = '123'; $relayAnswer.questionId = 'rock:other'
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $relayEvent $relayAnswer } 'correlate'
    $relayAnswer.questionId = [string]$relayTask.asanaQuestion.storyGid
    $relayEvent.payload.text = 'Option B, supplied by the planner.'
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $relayEvent $relayAnswer } 'correlate'
    $relayEvent.payload.text = $operatorText
    $relaySource.payload.attempts = [int]$relayTask.attempts - 1
    Write-FactoryRockJson (Join-Path (Get-FactoryRockPaths $rock '100').events "$($relaySource.id).json") $relaySource
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $relayEvent $relayAnswer } 'correlate'
    $relaySource.payload.attempts = [int]$relayTask.attempts
    Write-FactoryRockJson (Join-Path (Get-FactoryRockPaths $rock '100').events "$($relaySource.id).json") $relaySource
    $priorDecisions = [IO.File]::ReadAllText((Join-Path $worktree 'FACTORY-DECISIONS.md'))
    $env:CLAUDE_FACTORY_TEST_STOP_FAIL_ID = 'rockidle123'
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $relayEvent $relayAnswer } 'Failed to stop task session'
    $afterFailedStop = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-Rock ($afterFailedStop.status -eq 'blocked' -and $afterFailedStop.attempts -eq $relayTask.attempts -and
        [IO.File]::ReadAllText((Join-Path $worktree 'FACTORY-DECISIONS.md')) -ceq $priorDecisions) 'A failed stop queued or recorded the answer.'
    $env:CLAUDE_FACTORY_TEST_STOP_FAIL_ID = $oldStopFailId
    Update-RockFixtureState {
        param($state)
        $state.tasks[0].status = 'running'; $state.tasks[0].workerResult = $null
        Set-FactoryProperty $state.tasks[0] 'inSessionReply' ([pscustomobject]@{sessionId='rockidle123-session';attempt=$relayTask.attempts;authorization='operator'})
    }
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $relayEvent $relayAnswer } 'correlate'
    $afterStaleReply = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-Rock ($afterStaleReply.status -eq 'running' -and $afterStaleReply.attempts -eq $relayTask.attempts -and
        [IO.File]::ReadAllText((Join-Path $worktree 'FACTORY-DECISIONS.md')) -ceq $priorDecisions) 'A stale event delivered after the in-session answer.'
    Update-RockFixtureState {
        param($state)
        $state.tasks[0].status = 'blocked'; $state.tasks[0].workerResult = [pscustomobject]@{status='blocked'}
        $state.tasks[0].inSessionReply = $null
    }
    Invoke-FactoryRockAction $rock $owner $relayEvent $relayAnswer
    $relayState = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-Rock ($relayState.status -eq 'queued' -and $relayState.attempts -eq 4 -and $relayState.rockAnswer.actor -eq 'operator') 'Escalation answer did not queue one operator-attributed attempt.'
    $relayed = @(Read-FactoryEvents -ProjectData $context.projectData -TaskId '123' | Where-Object type -eq 'question.answered')[-1]
    Assert-Rock ($relayed.actor -eq 'operator' -and $relayed.data.questionId -ceq [string]$relayTask.asanaQuestion.storyGid) 'The relayed operator decision was not attributed to the operator.'
    Assert-Rock (([IO.File]::ReadAllText((Join-Path $worktree 'FACTORY-DECISIONS.md'))) -ceq $operatorText) 'Planner paraphrase replaced the operator decision.'
    Assert-Rock (([IO.File]::ReadAllText($env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE)) -match 'stop\trockidle123' -and $null -eq $relayState.backgroundSession) 'Idle blocked worker was not closed before queuing its answer.'
    Assert-RockThrows { Invoke-FactoryRockAction $rock $owner $relayEvent $relayAnswer } 'correlate'
    Assert-Rock ((Read-FactoryJson $context.statePath).tasks[0].attempts -eq $relayState.attempts) 'A repeated operator event queued a duplicate attempt.'
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $oldClaudeCommand
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $oldSessionRegistry
    $env:CLAUDE_FACTORY_TEST_AGENT_CWD = $oldAgentCwd
    $env:CLAUDE_FACTORY_TEST_STOP_FAIL_ID = $oldStopFailId

    # A worker's ROCK question and its coordinator escalation share one question record. The
    # operator answers through it and the same task resumes through the ROCK answer path.
    Update-RockFixtureState { param($state) $state.tasks[0].status='running'; $state.tasks[0].workerResult=$null; $state.tasks[0].backgroundSession=$null }
    foreach ($repeat in 1..2) {
        $null = & (Join-Path $PluginRoot 'scripts\asana-question.ps1') -Repository $repository -TaskId '123' -Question 'Pick the log level?' -QuestionContext 'Logging defaults' -Options 'A: info or B: debug' -ProposedAnswer 'info' -RequiresHuman
    }
    $askingTask = (Read-FactoryJson $context.statePath).tasks[0]
    $records = @(Get-FactoryQuestionRecordList -ProjectData $context.projectData | Where-Object taskId -eq '123')
    Assert-Rock ($records.Count -eq 1 -and $records[0].storyGid -ceq $askingTask.asanaQuestion.storyGid -and $records[0].source -eq 'worker' -and $records[0].attempt -eq $askingTask.attempts -and
        @($records[0].questions).Count -eq 1 -and $records[0].questions[0].proposedAnswer -eq 'info' -and $records[0].context -eq 'Logging defaults' -and -not $records[0].answerable -and $records[0].requiresHuman) 'The worker question did not reach one structured record.'
    Update-RockFixtureState { param($state) $state.tasks[0].status='blocked'; $state.tasks[0].workerResult=[pscustomobject]@{status='blocked'} }
    Sync-FactoryRockTaskEvents $context $config (Read-FactoryJson $context.statePath)
    $logSource = @(Get-ChildItem (Get-FactoryRockPaths $rock '100').events -Filter '*.json' | ForEach-Object { Read-FactoryJson $_.FullName } | Where-Object { $_.payload.kind -eq 'Question' -and $_.payload.question.storyGid -ceq $askingTask.asanaQuestion.storyGid })[0]
    # The coordinator applied two escalations with the same text; a third was never applied by it.
    $escalate = @('ask-log', 'ask-log-again') | ForEach-Object { [pscustomobject]@{ id = $_; type = 'escalate'; text = 'Confirm the log level with the operator.' } }
    $logSource.result = [pscustomobject]@{ version = 1; eventId = $logSource.id; summary = 'Escalate'; decisions = @(); actions = @($escalate) }
    $logSource.receipts = @('ask-log', 'ask-log-again')
    Write-FactoryRockJson -Path (Join-Path (Get-FactoryRockPaths $rock '100').events "$($logSource.id).json") -Value $logSource
    foreach ($action in @($escalate) + @([pscustomobject]@{ id = 'ask-unapplied'; type = 'escalate'; text = 'Also pick a log format.' })) { Invoke-FactoryRockAction $rock $owner $logSource $action }
    $record = @(Get-FactoryQuestionRecordList -ProjectData $context.projectData | Where-Object taskId -eq '123')
    Assert-Rock ($record.Count -eq 1 -and @($record[0].questions).Count -eq 3 -and $record[0].questions[1].text -eq 'ROCK coordinator: Confirm the log level with the operator.' -and
        $record[0].questions[1].proposedAnswer -like 'Option A*' -and $record[0].answerable) 'The coordinator escalation did not merge into the open record.'
    Assert-Rock ((@($record[0].questions[1].rockQuestionIds) -join ',') -ceq "$($logSource.id)/ask-log,$($logSource.id)/ask-log-again" -and $record[0].questions[1].rockQuestionId -ceq "$($logSource.id)/ask-log-again") 'The repeated escalation was not linked to its merged question.'
    $null = & (Join-Path $PluginRoot 'factory.ps1') question answer ([string]$record[0].id) --q1 yes --q2 'other:Use info everywhere.' --q3 yes -Repository $repository
    $resumed = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-Rock ($resumed.status -eq 'queued' -and $resumed.attempts -eq $askingTask.attempts + 1 -and $resumed.rockAnswer.actor -eq 'operator' -and -not $resumed.approval) 'The record answer did not resume the task as the operator.'
    Assert-Rock ((Get-Content (Join-Path $worktree 'FACTORY-DECISIONS.md') -Raw) -match 'Other: Use info everywhere\.') 'The worker did not receive the record answer.'
    Assert-Rock (@(Get-FactoryQuestionRecordList -ProjectData $context.projectData | Where-Object taskId -eq '123').Count -eq 0) 'The answered record stayed open.'
    $memoryQuestions = @((Read-FactoryRockMemory $rock '100').questions)
    $escalation = @($memoryQuestions | Where-Object { $_.id -cin @("$($logSource.id)/ask-log", "$($logSource.id)/ask-log-again") })
    Assert-Rock ($escalation.Count -eq 2 -and @($escalation | Where-Object { $_.status -ne 'answered' -or $_.answer -notmatch 'Use info everywhere' }).Count -eq 0) 'An answered escalation stayed open in ROCK memory.'
    Assert-Rock (@($memoryQuestions | Where-Object { $_.id -ceq "$($logSource.id)/ask-unapplied" -and $_.status -eq 'open' }).Count -eq 1) 'An escalation the coordinator never applied was closed.'
    $null = Update-FactoryRockMemory $rock '100' { param($memory) foreach ($open in @($memory.questions | Where-Object { $_.id -ceq "$($logSource.id)/ask-unapplied" })) { $open.status = 'answered'; $open.answer = 'Closed by the test.' } }
    Sync-FactoryRockTaskEvents $context $config (Read-FactoryJson $context.statePath)
    $decisions = @((Read-FactoryRockMemory $rock '100').decisions | Where-Object { [string](Get-FactoryNestedValue $_ 'actionId' '') -ceq "operator:question-record:$($record[0].id)" })
    Assert-Rock ($decisions.Count -eq 1 -and $decisions[0].actor -eq 'operator') "The operator decision was not recorded exactly once: $($decisions.Count)"
    $recordEvents = @(Read-FactoryEvents -ProjectData $context.projectData -TaskId '123' | Where-Object { [string]$_.type -like 'question-record.*' })
    Assert-Rock ((@($recordEvents | ForEach-Object { "$($_.type):$($_.actor)" }) -join ',') -match 'question-record\.asked:worker(,question-record\.updated:orchestrator){3},question-record\.answered:operator$') "Unexpected question record events: $(@($recordEvents.type) -join ',')"

    $replayPath = Add-FactoryRockEvent $rock '100' 'replay' $payload
    $replay = Read-FactoryJson $replayPath
    $replay.result = @{version=1;eventId=$replay.id;summary='After replay';decisions=@();actions=@($dispatch)}
    # Simulate a saved model result and a lost action receipt after native intake.
    $replay.result.actions[0].id = 'dispatch'
    $mutex = Enter-FactoryMutex $context.projectKey
    try { $state=Read-FactoryJson $context.statePath; $state.tasks[0].rockDispatchId="$($replay.id)/dispatch"; Write-FactoryJsonAtomic $context.statePath $state } finally { Exit-FactoryMutex $mutex }
    Write-FactoryJsonAtomic $replayPath $replay
    Invoke-FactoryRockEvent $rock $owner $replayPath { throw 'Saved result called model again' }
    Assert-Rock ((Read-FactoryJson $replayPath).status -eq 'completed' -and (Read-FactoryJson $context.statePath).tasks.Count -eq 1) 'Crash replay duplicated native intake.'

    $escalationPath = Add-FactoryRockEvent $rock '100' 'escalate' $payload
    Invoke-FactoryRockEvent $rock $owner $escalationPath {
        param($prompt,$request)
        @{version=1;eventId=$request.event.id;summary='Waiting for operator';decisions=@();actions=@(@{id='ask';type='escalate';text='Choose scope. A keeps it small; B expands it. Recommend A.'})} | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    }
    $attention = @(Get-FactoryRockAttentionEvents $context $config)
    Assert-Rock ($attention.Count -eq 1 -and $attention[0].humanDecision -and -not $attention[0].aiActionable) 'Escalation was not a durable human-only notification.'
    $null = & (Join-Path $PluginRoot 'factory.ps1') rock questions -Repository $repository
    $questionId = "$((Read-FactoryJson $escalationPath).id)/ask"
    $null = & (Join-Path $PluginRoot 'factory.ps1') rock answer '100' $questionId --text 'Keep the original scope.' -Repository $repository
    $null = & (Join-Path $PluginRoot 'factory.ps1') rock answer '100' $questionId --text 'Keep the original scope.' -Repository $repository
    $answered = Read-FactoryRockMemory $rock '100'
    Assert-Rock (@($answered.questions | Where-Object { $_.id -ceq $questionId -and $_.status -eq 'answered' }).Count -eq 1 -and @($answered.decisions | Where-Object { $_.actor -eq 'operator' -and $_.text -eq 'Keep the original scope.' }).Count -eq 1) 'Operator escalation answer was not stored once.'

    $noSourcePath = Add-FactoryRockEvent $rock '100' 'missing-sources' $payload
    Invoke-FactoryRockEvent $rock $owner $noSourcePath
    Assert-Rock ((Read-FactoryJson $noSourcePath).attempts -eq 0 -and (Read-FactoryRockMemory $rock '100').sourceRefreshRequired) 'Missing browser sources invoked the model.'
    Assert-Rock (@(Get-FactoryRockAttentionEvents $context $config | Where-Object kind -eq 'rock-source-refresh').Count -eq 1) 'Missing sources did not request a browser refresh.'
    $snapshotPath = Join-Path $testRoot 'browser-snapshot.txt'
    [IO.File]::WriteAllText($snapshotPath, 'Browser snapshot: binding goal, decisions, task requirements.')
    $null = & (Join-Path $PluginRoot 'factory.ps1') rock import '100' -File $snapshotPath -Repository $repository
    $null = & (Join-Path $PluginRoot 'factory.ps1') rock import '100' --file $snapshotPath -Repository $repository
    $imported = Read-FactoryRockMemory $rock '100'
    Assert-Rock (-not $imported.sourceRefreshRequired -and $imported.sources.Count -eq 1) 'Browser source import did not satisfy the refresh request.'
    Assert-Rock ((Read-FactoryJson $imported.sources[0]).content -ceq 'Browser snapshot: binding goal, decisions, task requirements.') 'Import changed source text.'
    Assert-Rock (Test-FactoryRockHasPendingWork $config) 'Scheduler can disarm while ROCK has pending work.'

    # Import after the runner's initial memory read but before it builds the request.
    $raceSource = Join-Path $testRoot 'race-source.json'
    Write-FactoryJsonAtomic $raceSource @{ content = 'New browser snapshot'; importedAt = Get-FactoryUtcTimestamp }
    $racePath = Add-FactoryRockEvent $rock '100' 'source-request-race' $payload
    $originalEvidenceWriter = (Get-Item Function:Write-FactoryRockCodeEvidence).ScriptBlock
    try {
        function Write-FactoryRockCodeEvidence {
            param($Orchestrator, $Event, [string]$Path)
            $null = Update-FactoryRockMemory $rock '100' {
                param($row)
                $row.sources = @($row.sources) + @($raceSource)
                $row.sourcesUpdatedAt = [DateTimeOffset]::UtcNow.AddSeconds(2).ToString('o')
            }
            return $null
        }
        Invoke-FactoryRockEvent $rock $owner $racePath {
            param($prompt, $request)
            Assert-Rock ($raceSource -cin @($request.memory.sources)) 'New source was absent from the model request.'
            Assert-Rock ([string]$request.event.sourcesUpdatedAt -ceq [string](Read-FactoryRockMemory $rock '100').sourcesUpdatedAt) 'Event stamp did not match the model request sources.'
            @{version=1;eventId=$request.event.id;summary='Race handled';decisions=@();actions=@()} | ConvertTo-Json -Depth 10
        }
    } finally { Set-Item Function:Write-FactoryRockCodeEvidence $originalEvidenceWriter }
    $raced = Read-FactoryJson $racePath
    Assert-Rock ($raced.status -eq 'completed' -and $raced.attempts -eq 1) 'Import during request construction did not complete in one model attempt.'

    $changedPath = Add-FactoryRockEvent $rock '100' 'source-after-plan' $payload
    $afterPlanSource = Join-Path $testRoot 'after-plan-source.json'
    Write-FactoryJsonAtomic $afterPlanSource @{ content = 'Browser snapshot imported during planning'; importedAt = Get-FactoryUtcTimestamp }
    $script:changedCalls = 0
    Invoke-FactoryRockEvent $rock $owner $changedPath {
        param($prompt, $request)
        $script:changedCalls++
        if ($script:changedCalls -eq 1) {
            $null = Update-FactoryRockMemory $rock '100' {
                param($row)
                $row.sources = @($row.sources) + @($afterPlanSource)
                $row.sourcesUpdatedAt = [DateTimeOffset]::UtcNow.AddSeconds(3).ToString('o')
            }
            return (@{version=1;eventId=$request.event.id;summary='Obsolete';decisions=@();actions=@(@{id='obsolete';type='report';text='Obsolete report'})} | ConvertTo-Json -Depth 10)
        }
        Assert-Rock ($afterPlanSource -cin @($request.memory.sources)) 'Replanned model request omitted the imported source.'
        return (@{version=1;eventId=$request.event.id;summary='Replanned';decisions=@();actions=@(@{id='current';type='report';text='Current report'})} | ConvertTo-Json -Depth 10)
    }
    $changed = Read-FactoryJson $changedPath
    Assert-Rock ($script:changedCalls -eq 2 -and $changed.status -eq 'completed' -and $changed.attempts -eq 2 -and $changed.result.summary -eq 'Replanned') 'Source change after planning did not replan and apply.'
    Assert-Rock (@($changed.receipts).Count -eq 1 -and $changed.receipts[0] -ceq 'current') 'An obsolete action was applied after source change.'
    Assert-Rock (-not @((Read-FactoryRockMemory $rock '100').questions | Where-Object { $_.id -ceq "$($changed.id)/runner-failed" }).Count) 'Source change asked the operator to repair the runner.'

    $retainedPath = Add-FactoryRockEvent $rock '100' 'stale-retained-result' $payload
    $retained = Read-FactoryJson $retainedPath
    $retained.attempts = 1
    $retained.sourcesUpdatedAt = '2020-01-01T00:00:00Z'
    $retained.result = @{version=1;eventId=$retained.id;summary='Stale result';decisions=@();actions=@(@{id='already';type='report';text='Do not replay'},@{id='obsolete';type='report';text='Do not apply'})}
    $retained.receipts = @('already')
    Write-FactoryRockJson $retainedPath $retained
    Invoke-FactoryRockEvent $rock $owner $retainedPath {
        param($prompt, $request)
        @{version=1;eventId=$request.event.id;summary='Fresh retained result';decisions=@();actions=@(@{id='already';type='report';text='Do not replay'},@{id='fresh';type='report';text='Apply once'})} | ConvertTo-Json -Depth 10
    }
    $retained = Read-FactoryJson $retainedPath
    Assert-Rock ($retained.status -eq 'completed' -and $retained.attempts -eq 2 -and @($retained.receipts).Count -eq 2 -and @($retained.receipts | Where-Object { $_ -ceq 'already' }).Count -eq 1) 'Replanning a retained result replayed a completed action.'

    $retryPath = Add-FactoryRockEvent $rock '100' 'stale-retry' $payload
    $retry = Read-FactoryJson $retryPath
    $retry.status = 'failed'; $retry.attempts = 2; $retry.applyAttempts = 3
    $retry.sourcesUpdatedAt = '2020-01-01T00:00:00Z'
    $retry.result = @{version=1;eventId=$retry.id;summary='Old';decisions=@();actions=@(@{id='already';type='report';text='Do not replay'},@{id='stale';type='report';text='Do not apply'})}
    $retry.receipts = @('already')
    Write-FactoryRockJson $retryPath $retry
    $null = & (Join-Path $PluginRoot 'scripts\rock-control.ps1') -Repository $repository -Action retry -EpicGid '100' -EventId $retry.id
    $retried = Read-FactoryJson $retryPath
    Assert-Rock ($retried.status -eq 'pending' -and $null -eq $retried.result -and $null -eq $retried.sourcesUpdatedAt -and @($retried.receipts).Count -eq 1 -and $retried.receipts[0] -ceq 'already') 'Retry retained a stale result or lost completed action receipts.'
    Invoke-FactoryRockEvent $rock $owner $retryPath {
        param($prompt, $request)
        @{version=1;eventId=$request.event.id;summary='Retry replanned';decisions=@();actions=@(@{id='already';type='report';text='Do not replay'},@{id='fresh';type='report';text='Fresh report'})} | ConvertTo-Json -Depth 10
    }
    $retried = Read-FactoryJson $retryPath
    Assert-Rock ($retried.status -eq 'completed' -and @($retried.receipts).Count -eq 2 -and @($retried.receipts | Where-Object { $_ -ceq 'already' }).Count -eq 1) 'Retry replayed a completed action.'

    $interruptedPath = Add-FactoryRockEvent $rock '100' 'interrupted-models' $payload
    $interrupted = Read-FactoryJson $interruptedPath; $interrupted.attempts=3; Write-FactoryJsonAtomic $interruptedPath $interrupted
    Invoke-FactoryRockEvent $rock $owner $interruptedPath { throw 'A fourth model invocation was allowed' }
    Assert-Rock ((Read-FactoryJson $interruptedPath).status -eq 'failed') 'Interrupted launches escaped the model-attempt limit.'

    $invalidPath = Add-FactoryRockEvent $rock '100' 'invalid-output' $payload
    for ($attempt=0;$attempt -lt 3;$attempt++) {
        $row = Read-FactoryJson $invalidPath; $row.retryAt=$null; Write-FactoryJsonAtomic $invalidPath $row
        Invoke-FactoryRockEvent $rock $owner $invalidPath { 'not JSON' } -WarningAction SilentlyContinue
    }
    Assert-Rock ((Read-FactoryJson $invalidPath).status -eq 'failed') 'Invalid output caused an unbounded model loop.'
    . (Join-Path $PluginRoot 'scripts\attention-state.ps1')
    $memoryPath = (Get-FactoryRockPaths $rock '100').memory
    $validMemory = Read-FactoryJson $memoryPath
    [IO.File]::WriteAllText($memoryPath, '{torn')
    Assert-RockThrows { Read-FactoryRockMemory $rock '100' } 'valid JSON'
    $attentionRecord = Sync-FactoryAttentionState -Context $context -Config $config -State (Read-FactoryJson $context.statePath)
    Assert-Rock (@($attentionRecord.events | Where-Object kind -eq 'rock-runtime-error').Count -eq 1) 'Corrupt ROCK state prevented durable error notification.'
    Assert-Rock ((Get-Content -LiteralPath $memoryPath -Raw) -eq '{torn') 'Corrupt memory was silently replaced.'
    Write-FactoryJsonAtomic $memoryPath $validMemory
    Reset-FactoryAsanaRun -Context $context -Fresh ([pscustomobject]@{gid='123';name='Explicit legacy re-Ready';notes='New legacy run'})
    $legacyAgain = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-Rock ($null -eq $legacyAgain.rockId -and $null -eq $legacyAgain.rockDispatchId -and $legacyAgain.asanaMode) 'Legacy rollback inherited direct transport ownership.'
    Assert-Rock ($legacyAgain.previousRuns[0].rockId -eq '100') 'Legacy rollback discarded the previous ROCK audit trail.'
    Write-Host 'Direct ROCK tests passed (memory, ownership, correlation, pause, native dispatch/answers, replay, escalation, bounded retries).' -ForegroundColor Green
} finally {
    $env:CLAUDE_FACTORY_HOME = $oldFactoryHome
    $env:CLAUDE_FACTORY_EVENT_ACTOR = $oldEventActor
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $oldClaudeCommand
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $oldSessionRegistry
    $env:CLAUDE_FACTORY_TEST_AGENT_CWD = $oldAgentCwd
    $env:CLAUDE_FACTORY_TEST_STOP_FAIL_ID = $oldStopFailId
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolved)) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
