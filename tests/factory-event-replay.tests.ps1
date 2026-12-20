#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

# Drives full task runs through the real scripts (CLI, scheduler tick, worker
# launch, worker Stop hook, reconcile, review, GO, integrate) and replays the
# event log against the ledger after every step. Every step runs with a
# misleading inherited actor: each entry point must pin its own.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')

function Assert-Replay { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "EVENT REPLAY: $Message" } }

function Assert-ReplayMatchesLedger {
    param([string]$Step)
    $replayed = Get-FactoryReplayedTaskStatuses -Events @(Read-FactoryEvents -ProjectData $context.projectData)
    $expected = @((Read-FactoryJson -Path $context.statePath).tasks | ForEach-Object { "$($_.id)=$($_.status)" }) -join ';'
    $actual = @($replayed.Keys | ForEach-Object { "$_=$($replayed[$_])" }) -join ';'
    Assert-Replay ($expected -ceq $actual) "Replayed task states differ from the ledger after $Step. Ledger: $expected. Replay: $actual."
    $script:steps++
}

function Invoke-ReplayStep {
    <# Runs one real script in a child process under an inherited actor, then replays. #>
    param([string]$Script, [string[]]$Arguments = @(), [string]$InheritedActor, [switch]$Orchestrator, [string]$StandardInput = '', [string]$ExpectFailure = '')
    $environment = @{ CLAUDE_FACTORY_EVENT_ACTOR = $InheritedActor; CLAUDE_FACTORY_ORCHESTRATOR = $(if ($Orchestrator) { '1' } else { '' }) }
    $path = if ($Script -eq 'factory.ps1') { Join-Path $PluginRoot $Script } else { Join-Path $PluginRoot "scripts\$Script" }
    $parameters = @{ Command = 'pwsh'; Arguments = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $path) + $Arguments); Environment = $environment; TimeoutSeconds = 300 }
    if ($StandardInput) { $parameters.StandardInputText = $StandardInput }
    $run = Invoke-FactoryNativeProcess @parameters
    if ($ExpectFailure) { Assert-Replay ([int]$run.exitCode -ne 0 -and $run.output -match $ExpectFailure) "$Script did not stop at '$ExpectFailure': $($run.output)" }
    else { Assert-Replay ([int]$run.exitCode -eq 0) "$Script $($Arguments -join ' ') failed: $($run.output)" }
    Assert-ReplayMatchesLedger "$Script $($Arguments | Select-Object -First 3)"
    return $run
}

function Get-ReplayTask { param([string]$Id) return Get-FactoryTask -State (Read-FactoryJson -Path $context.statePath) -TaskId $Id }
function Invoke-ReplayGit { param([string]$Directory, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess -Command git -Arguments (@('-C', $Directory) + $Arguments)
    Assert-Replay ($run.exitCode -eq 0) "git $($Arguments -join ' ') failed: $($run.output)"
    return ([string]$run.stdout).Trim()
}

function Send-ReplayWorkerStop {
    <# The worker session's Stop hook reports a marker; the session pins actor worker via --settings. #>
    param([string]$Id, [string]$Marker, $Payload)
    $task = Get-ReplayTask $Id
    $hook = @{ cwd = [string]$task.worktree; session_id = [string]$task.backgroundSession.sessionId; hook_event_name = 'Stop'
        last_assistant_message = "$Marker`n" + ($Payload | ConvertTo-Json -Depth 10 -Compress) } | ConvertTo-Json -Compress
    $null = Invoke-ReplayStep 'capture-worker-stop.ps1' -InheritedActor 'worker' -StandardInput $hook
}

function Complete-ReplayWorker {
    param([string]$Id, [string]$File)
    $task = Get-ReplayTask $Id
    [IO.File]::WriteAllText((Join-Path $task.worktree $File), "Replay fixture $Id`n")
    $null = Invoke-ReplayGit $task.worktree @('add', '.')
    $null = Invoke-ReplayGit $task.worktree @('commit', '-m', "fix: $Id")
    $sha = Invoke-ReplayGit $task.worktree @('rev-parse', 'HEAD')
    Send-ReplayWorkerStop $Id 'FACTORY_RESULT' @{ taskId = $Id; status = 'completed'; branch = [string]$task.branch; worktree = [string]$task.worktree; commit = $sha
        tests = @(@{ command = 'git diff --check'; status = 'passed'; summary = 'Clean.' }); notes = 'Replay fixture.'; blockingReason = '' }
    # The scheduler's reconcile accepts the result once the session is done.
    $env:CLAUDE_FACTORY_TEST_AGENT_STATUS = 'done'
    try { $null = Invoke-ReplayStep 'reconcile-worker-sessions.ps1' @('-Repository', $repository, '-ClaudeCommand', $fakeClaude) -InheritedActor 'factory' }
    finally { $env:CLAUDE_FACTORY_TEST_AGENT_STATUS = $null }
    Assert-Replay ([string](Get-ReplayTask $Id).status -eq 'awaiting-review') "Task $Id did not reach review: $((Get-ReplayTask $Id).status) $((Get-ReplayTask $Id).error)"
    return $sha
}

function Submit-ReplayReview {
    param([string]$Id, [string]$Commit)
    $reviewPath = Join-Path $context.sessionsPath "$(ConvertTo-FactoryTaskArtifactName -TaskId $Id).review.json"
    Write-FactoryJsonAtomic $reviewPath ([pscustomobject]@{ commit = $Commit; verdict = 'approved'; summary = 'Replay review.'; riskNotes = @()
        humanCall = [pscustomobject]@{ required = $false; reason = ''; categories = @(); plan = ''; risks = @(); rollback = '' }; integrationTestCommands = @('git diff --check'); releaseTestCommands = @() })
    $null = Invoke-ReplayStep 'record-review.ps1' @('-Repository', $repository, '-TaskId', $Id, '-ReviewPath', $reviewPath) -InheritedActor 'worker'
}

# A short root keeps worker worktree paths within Git's Windows path limit.
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('fer-' + [Guid]::NewGuid().ToString('N').Substring(0, 10))

function New-ReplayProject {
    <# One factory per project. The fake Claude gives every launch one session ID, so each run gets its own. #>
    param([string]$Name)
    $script:repository = Join-Path $fixtureRoot $Name
    $remote = Join-Path $fixtureRoot "$Name-remote.git"
    $null = Invoke-ReplayGit $fixtureRoot @('init', '-b', 'develop', $repository)
    foreach ($setting in @(@('user.name', 'Replay fixture'), @('user.email', 'replay@example.invalid'), @('commit.gpgsign', 'false'), @('core.hooksPath', (Join-Path $fixtureRoot 'no-hooks')))) {
        $null = Invoke-ReplayGit $repository (@('config') + $setting)
    }
    [IO.File]::WriteAllText((Join-Path $repository 'README.md'), "Replay fixture`n")
    $null = Invoke-ReplayGit $repository @('add', '.')
    $null = Invoke-ReplayGit $repository @('commit', '-m', 'initial')
    $null = Invoke-ReplayGit $fixtureRoot @('init', '--bare', $remote)
    $null = Invoke-ReplayGit $repository @('remote', 'add', 'origin', $remote)
    $null = Invoke-ReplayGit $repository @('push', '-u', 'origin', 'develop')
    $script:context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.productionBranch = ''; $config.integrationTestCommands = @('git diff --check'); $config.autoPushDevelopment = $true
    $config.nativeScheduler.enabled = $false; $config.testLease.heartbeatSeconds = 1
    $config.orchestrator.autoGoApprovedReviews = $true
    Write-FactoryJsonAtomic $context.configPath $config
}
$savedEnvironment = @{}
foreach ($name in @('CLAUDE_FACTORY_HOME', 'CLAUDE_FACTORY_EVENT_ACTOR', 'CLAUDE_FACTORY_TASK_ID', 'CLAUDE_FACTORY_ORCHESTRATOR', 'CLAUDE_FACTORY_EVENT_LOG_MAX_BYTES',
        'CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE', 'CLAUDE_FACTORY_TEST_ARGV_FILE', 'CLAUDE_FACTORY_TEST_AGENT_STATUS', 'CLAUDE_FACTORY_TEST_SILENT', 'CLAUDE_FACTORY_HOOK_DEBUG')) {
    $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process'); [Environment]::SetEnvironmentVariable($name, $null, 'Process')
}
$script:steps = 0
try {
    New-Item -ItemType Directory -Path $fixtureRoot -Force | Out-Null
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
    # Small segments make the runs cross several rotations.
    $env:CLAUDE_FACTORY_EVENT_LOG_MAX_BYTES = '2048'
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = Join-Path $fixtureRoot 'sessions.tsv'
    $env:CLAUDE_FACTORY_TEST_ARGV_FILE = Join-Path $fixtureRoot 'claude-argv.txt'
    $env:CLAUDE_FACTORY_TEST_SILENT = '1'
    $env:CLAUDE_FACTORY_HOOK_DEBUG = '1'
    $fakeClaude = Join-Path $fixtureRoot 'claude-fake.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakeClaude.cs') -OutputAssembly $fakeClaude
    New-ReplayProject 'a'

    # Task A: queue, hold by the orchestrator, release by the operator, start
    # from a scheduler tick, a blocked worker question, the operator's answer,
    # a second attempt, review, manual GO and integration.
    $queued = Invoke-ReplayStep 'enqueue-task.ps1' @('-Repository', $repository, '-LocalText', 'Replay task A: change one file.', '-StartMode', 'auto', '-NoResume') -InheritedActor 'operator'
    $idA = [string]($queued.stdout | ConvertFrom-Json -DateKind String).taskId
    $null = Invoke-ReplayStep 'factory.ps1' @('hold', $idA, '-Repository', $repository, '-NoReconcile') -InheritedActor 'worker' -Orchestrator
    $null = Invoke-ReplayStep 'task-action.ps1' @('-Repository', $repository, '-Action', 'release', '-TaskId', $idA) -InheritedActor 'operator'
    $null = Invoke-ReplayStep 'factory-scheduler.ps1' @('-Action', 'tick', '-Repository', $repository, '-ClaudeCommand', $fakeClaude) -InheritedActor 'operator'
    Assert-Replay ([string](Get-ReplayTask $idA).status -eq 'running') "The scheduler tick did not start task A: $((Get-ReplayTask $idA).status) $((Get-ReplayTask $idA).error)"
    $argv = @([IO.File]::ReadAllLines($env:CLAUDE_FACTORY_TEST_ARGV_FILE))
    $settings = $argv[[Array]::IndexOf($argv, '--settings') + 1] | ConvertFrom-Json
    Assert-Replay ([string]$settings.env.CLAUDE_FACTORY_EVENT_ACTOR -eq 'worker') 'The Claude worker launch did not pin the worker actor.'
    $null = Invoke-ReplayStep 'reconcile-worker-sessions.ps1' @('-Repository', $repository, '-ClaudeCommand', $fakeClaude) -InheritedActor 'factory'
    Send-ReplayWorkerStop $idA 'FACTORY_RESULT' @{ taskId = $idA; status = 'blocked'; branch = ''; worktree = ''; commit = ''; tests = @(); notes = ''
        blockingReason = 'QUESTION (factory): which file should change?' }
    $null = Invoke-ReplayStep 'reconcile-worker-sessions.ps1' @('-Repository', $repository, '-ClaudeCommand', $fakeClaude) -InheritedActor 'factory'
    Assert-Replay ([string](Get-ReplayTask $idA).status -eq 'blocked') "The blocked result did not block task A: $((Get-ReplayTask $idA).status) $((Get-ReplayTask $idA).error)"
    # The operator's /factory answer runs answer-task.ps1 from the operator shell.
    $null = Invoke-ReplayStep 'answer-task.ps1' @('-Repository', $repository, '-TaskId', $idA, '-Text', 'SECRET-ANSWER-TEXT: change change-a.txt.', '-Mode', 'auto', '-ClaudeCommand', $fakeClaude) -InheritedActor 'operator'
    $null = Invoke-ReplayStep 'start-worker-session.ps1' @('-Repository', $repository, '-TaskId', $idA, '-Mode', 'auto', '-ClaudeCommand', $fakeClaude) -InheritedActor 'factory'
    $commitA = Complete-ReplayWorker $idA 'change-a.txt'
    Submit-ReplayReview $idA $commitA
    $null = Invoke-ReplayStep 'factory.ps1' @('go', $idA, '-Repository', $repository, '-ClaudeCommand', $fakeClaude) -InheritedActor 'orchestrator' -ExpectFailure 'Native scheduler is disabled'
    $null = Invoke-ReplayStep 'integrate-task.ps1' @('-Repository', $repository, '-TaskId', $idA, '-ClaudeCommand', $fakeClaude) -InheritedActor 'worker'
    Assert-Replay ([string](Get-ReplayTask $idA).status -eq 'done') "Task A was not integrated: $((Get-ReplayTask $idA).status) $((Get-ReplayTask $idA).error)"

    # Task B, in a second factory: automatic GO by the orchestrator, then integration.
    $projectA = $context; $repositoryA = $repository
    New-ReplayProject 'b'
    $queued = Invoke-ReplayStep 'enqueue-task.ps1' @('-Repository', $repository, '-LocalText', 'Replay task B: change another file.', '-StartMode', 'auto', '-NoResume') -InheritedActor 'operator'
    $idB = [string]($queued.stdout | ConvertFrom-Json -DateKind String).taskId
    $null = Invoke-ReplayStep 'start-worker-session.ps1' @('-Repository', $repository, '-TaskId', $idB, '-Mode', 'auto', '-ClaudeCommand', $fakeClaude) -InheritedActor 'factory'
    $commitB = Complete-ReplayWorker $idB 'change-b.txt'
    Submit-ReplayReview $idB $commitB
    $null = Invoke-ReplayStep 'factory.ps1' @('go', $idB, '--auto-go', '-Repository', $repository, '-ClaudeCommand', $fakeClaude) -InheritedActor 'worker' -Orchestrator -ExpectFailure 'Native scheduler is disabled'
    $null = Invoke-ReplayStep 'integrate-task.ps1' @('-Repository', $repository, '-TaskId', $idB, '-ClaudeCommand', $fakeClaude) -InheritedActor 'factory'
    Assert-Replay ([string](Get-ReplayTask $idB).status -eq 'done') "Task B was not integrated: $((Get-ReplayTask $idB).status) $((Get-ReplayTask $idB).error)"

    # Cleanup cleared the live approval; the low-risk auto-GO task still raises
    # exactly one production report, and the manual GO task none. The local
    # fixtures are given a ticket because only Asana and GitHub sources report.
    $doneB = Get-ReplayTask $idB
    Assert-Replay ($null -eq $doneB.approval -and [string]$doneB.completedApproval.source -ceq 'auto-go' -and [string]$doneB.completedApproval.commit -ceq $commitB) 'Cleanup did not keep the auto-GO approval source and commit.'
    foreach ($project in @(@($projectA, $idA), @($context, $idB))) {
        $mutex = Enter-FactoryMutex -ProjectKey $project[0].projectKey
        try {
            $ticketState = Read-FactoryJson $project[0].statePath
            $ticketTask = Get-FactoryTask -State $ticketState -TaskId $project[1]
            $ticketUrl = "https://app.asana.com/0/0/$($project[1])"
            Set-FactoryProperty $ticketTask 'url' $ticketUrl
            Set-FactoryProperty $ticketTask 'source' ([pscustomobject]@{ adapter = 'asana'; id = [string]$project[1]; url = $ticketUrl })
            Write-FactoryJsonAtomic $project[0].statePath $ticketState
        } finally { Exit-FactoryMutex $mutex }
    }
    $reportsA = @((Invoke-ReplayStep 'source-completion.ps1' @('-Repository', $repositoryA, '-Action', 'reports') -InheritedActor 'orchestrator' -Orchestrator).stdout | ConvertFrom-Json -DateKind String)
    Assert-Replay ($reportsA.Count -eq 0) "A manual GO task raised a low-risk production report: $($reportsA | ConvertTo-Json -Depth 5 -Compress)"
    $reportsB = @((Invoke-ReplayStep 'source-completion.ps1' @('-Repository', $repository, '-Action', 'reports') -InheritedActor 'orchestrator' -Orchestrator).stdout | ConvertFrom-Json -DateKind String)
    $edgesB = @(Get-FactoryOperatorActionEvents -State (Read-FactoryJson $context.statePath) -Config (Read-FactoryJson $context.configPath) | Where-Object kind -eq 'production-report')
    Assert-Replay ($reportsB.Count -eq 1 -and [string]$reportsB[0].taskId -ceq $idB -and [string]$reportsB[0].commit -ceq $commitB -and
        $edgesB.Count -eq 1 -and [string]$edgesB[0].identity -ceq [string]$reportsB[0].fingerprint) "The auto-GO task did not raise exactly one production report: $($reportsB | ConvertTo-Json -Depth 5 -Compress)"
    $receiptPath = Join-Path $fixtureRoot 'production-report-receipt.json'
    Write-FactoryJsonAtomic $receiptPath ([pscustomobject]@{ fingerprint = $reportsB[0].fingerprint; url = $reportsB[0].ticket; observedText = $reportsB[0].text })
    foreach ($expected in @('confirmed', 'alreadyConfirmed')) {
        $receipt = (Invoke-ReplayStep 'source-completion.ps1' @('-Repository', $repository, '-Action', 'report', '-TaskId', $idB, '-File', $receiptPath) -InheritedActor 'orchestrator' -Orchestrator).stdout | ConvertFrom-Json -DateKind String
        Assert-Replay ([bool]$receipt.$expected) "The production report receipt was not $expected."
    }
    $remainingB = @((Invoke-ReplayStep 'source-completion.ps1' @('-Repository', $repository, '-Action', 'reports') -InheritedActor 'orchestrator' -Orchestrator).stdout | ConvertFrom-Json -DateKind String)
    Assert-Replay ($remainingB.Count -eq 0 -and -not @(Get-FactoryOperatorActionEvents -State (Read-FactoryJson $context.statePath) -Config (Read-FactoryJson $context.configPath) | Where-Object kind -eq 'production-report').Count) 'A confirmed production report stayed pending.'

    foreach ($project in @($projectA, $context)) {
        $projectEvents = @(Read-FactoryEvents -ProjectData $project.projectData)
        foreach ($event in $projectEvents) {
            Assert-Replay ([int]$event.schemaVersion -eq 1 -and [Guid]::TryParse([string]$event.eventId, [ref][Guid]::Empty)) "Event lacks schema version or GUID: $($event | ConvertTo-Json -Compress)"
            Assert-Replay ([string]$event.ts -match 'Z$' -and $null -ne [DateTime]::Parse([string]$event.ts)) "Event timestamp is not UTC ISO-8601: $($event.ts)"
            Assert-Replay ([string]$event.projectId -ceq [string]$project.projectKey -and [string]$event.taskId -and ($event.attempt -is [long] -or $event.attempt -is [int])) 'Event identity fields are incomplete.'
        }
        $numbers = @($projectEvents | ForEach-Object { [long]$_.seq })
        Assert-Replay (($numbers -join ',') -eq ((1..$numbers.Count) -join ',') -and $numbers[-1] -eq [long](Read-FactoryJson $project.statePath).eventSequence) 'Sequence numbers have a gap or differ from the ledger counter.'
    }
    $events = @(Read-FactoryEvents -ProjectData $projectA.projectData)
    $logPaths = Get-FactoryEventLogPaths -ProjectData $projectA.projectData
    Assert-Replay (@(Get-FactoryEventLogSegments -Paths $logPaths).Count -ge 2) 'The run did not cross a rotated segment.'

    $main = @($events | Where-Object taskId -eq $idA)
    $line = @($main | ForEach-Object { "$($_.type)@$($_.actor)" }) -join ','
    foreach ($expected in @('task.queued@operator', 'task.held@orchestrator', 'task.queued@operator', 'task.starting@factory', 'worker-session.started@factory',
            'question.asked@worker', 'task.blocked@factory', 'question.answered@operator', 'go@operator', 'task.approved@operator', 'task.integrating@factory', 'task.done@factory')) {
        Assert-Replay ($line.Contains($expected)) "Task A lacks $expected. Events: $line"
    }
    foreach ($forbidden in @('@worker', '@orchestrator')) {
        $wrong = @($main | Where-Object { "@$($_.actor)" -eq $forbidden -and $_.type -notin @('question.asked', 'task.blocked', 'task.awaiting-review', 'task.held', 'worker-session.ended') })
        Assert-Replay ($wrong.Count -eq 0) "Task A events were attributed to $forbidden by an inherited actor: $(@($wrong | ForEach-Object type) -join ',')"
    }
    $asked = @($main | Where-Object type -eq 'question.asked'); $answered = @($main | Where-Object type -eq 'question.answered')
    Assert-Replay ($asked.Count -eq 1 -and $answered.Count -eq 1 -and $asked[0].data.questionId -ceq $answered[0].data.questionId) 'Task A question was not asked and answered once each.'
    Assert-Replay (@($main | Where-Object type -eq 'worker-session.started').Count -eq 2 -and @($main | Where-Object type -eq 'worker-session.ended').Count -eq 2) 'Task A sessions did not start and end twice.'
    $autoGo = @(Read-FactoryEvents -ProjectData $context.projectData -TaskId $idB | Where-Object type -eq 'go')
    Assert-Replay ($autoGo.Count -eq 1 -and [string]$autoGo[0].data.mode -eq 'automatic' -and [string]$autoGo[0].actor -eq 'orchestrator') 'Automatic GO was not recorded once for the orchestrator.'
    $raw = (@(Get-FactoryEventLogSegments -Paths $logPaths | ForEach-Object { [IO.File]::ReadAllText($_.path) }) + @([IO.File]::ReadAllText($logPaths.active))) -join ''
    foreach ($secret in @('SECRET-ANSWER-TEXT', 'Replay task A', 'QUESTION (factory)', 'transcript')) { Assert-Replay (-not $raw.Contains($secret)) "Event log contains task content: $secret" }

    # A failed log write never fails or stalls a real transition.
    $exclusive = [IO.FileStream]::new([string]$logPaths.active, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $started = [DateTime]::UtcNow
    $lastSequence = [long](Read-FactoryJson $projectA.statePath).eventSequence
    try { $run = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts\enqueue-task.ps1'), '-Repository', $repositoryA, '-LocalText', 'Replay task C.', '-NoResume') }
    finally { $exclusive.Dispose() }
    Assert-Replay ($run.exitCode -eq 0 -and ([DateTime]::UtcNow - $started).TotalSeconds -lt 30) "An unwritable event log failed or stalled the transition: $($run.output)"
    Assert-Replay ([IO.File]::ReadAllText((Join-Path $projectA.projectData 'scheduler.stderr.log')) -match 'event-log-write-failed') 'The skipped event was not reported.'
    $after = @(Read-FactoryEvents -ProjectData $projectA.projectData | ForEach-Object { [long]$_.seq })
    Assert-Replay ($after[-1] -eq $lastSequence -and [long](Read-FactoryJson $projectA.statePath).eventSequence -eq $lastSequence + 1) 'The lost event did not leave a detectable sequence gap.'

    Write-Host "Factory event replay tests passed ($script:steps real script steps replayed; actors, questions, sessions, manual and automatic GO, sequence, non-fatal log failure)."
} finally {
    foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process') }
    $fixturePath = [IO.Path]::GetFullPath($fixtureRoot)
    if ([IO.Path]::GetFileName($fixturePath).StartsWith('fer-', [StringComparison]::Ordinal) -and (Test-Path -LiteralPath $fixturePath)) {
        Remove-Item -LiteralPath $fixturePath -Recurse -Force -ErrorAction SilentlyContinue
    }
}
