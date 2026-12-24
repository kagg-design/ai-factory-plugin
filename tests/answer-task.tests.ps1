#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')

function Assert-AnswerTask {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-answer-task-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixtureRoot 'repository'
$previousFactoryHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
$answerScript = Join-Path $PluginRoot 'scripts\answer-task.ps1'

function Invoke-AnswerFixture {
    param([string]$TaskId, [string[]]$ExtraArguments = @())
    return Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments (@(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $answerScript,
        '-Repository', $repository, '-TaskId', $TaskId, '-Text', 'Use the documented option.',
        '-Mode', 'auto', '-ClaudeCommand', 'unused-claude', '-CodexCommand', 'unused-codex'
    ) + $ExtraArguments)
}

function Invoke-AnswerCli {
    param([string[]]$Arguments)
    return Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments (@(
        '-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1')
    ) + $Arguments + @(
        '-Repository', $repository, '-NoReconcile', '-ClaudeCommand', 'unused-claude', '-CodexCommand', 'unused-codex'
    ))
}

function New-AnswerFixtureTask {
    param([string]$Id, [string]$Status, [string]$ResultStatus)
    $worktree = Join-Path $fixtureRoot $Id
    New-Item -ItemType Directory -Path $worktree -Force | Out-Null
    return [pscustomobject]@{
        id = $Id
        title = $Id
        brief = 'Choose the documented option.'
        status = $Status
        attempts = 1
        worktree = $worktree
        commit = $null
        workerResult = if ($ResultStatus) { [pscustomobject]@{ status = $ResultStatus } } else { $null }
        backgroundSession = $null
        asanaMode = $false
        asanaQuestion = $null
        answerHash = $null
    }
}

try {
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git init --quiet $repository
    Assert-AnswerTask ($LASTEXITCODE -eq 0) 'Could not initialize the answer fixture repository.'
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String

    $blocked = New-AnswerFixtureTask 'blocked-local' 'blocked' 'blocked'
    $held = New-AnswerFixtureTask 'held-local' 'held' 'blocked'
    $awaiting = New-AnswerFixtureTask 'awaiting-local' 'awaiting-input' 'blocked'
    $successful = New-AnswerFixtureTask 'successful-result' 'blocked' 'completed'
    $committed = New-AnswerFixtureTask 'committed-result' 'blocked' 'blocked'
    $committed.commit = '0123456789abcdef0123456789abcdef01234567'
    $asana = New-AnswerFixtureTask 'asana-question' 'blocked' 'blocked'
    $asana.asanaMode = $true
    $asana.asanaQuestion = [pscustomobject]@{ channel = 'asana' }

    $plan = New-AnswerFixtureTask 'plan' 'awaiting-input'
    $plan.PSObject.Properties.Remove('asanaQuestion')
    Set-FactoryProperty $plan 'startMode' 'interactive'
    Set-FactoryProperty $plan 'plan' @{ questions = @('Which option?') }
    $manual = New-AnswerFixtureTask 'manual' 'held'
    Set-FactoryProperty $manual 'holdReason' 'held by operator'
    $missing = New-AnswerFixtureTask 'missing' 'held'
    $missing.worktree = $null
    $completed = New-AnswerFixtureTask 'completed' 'awaiting-input' 'completed'
    $running = New-AnswerFixtureTask 'running' 'running'

    $finishedQuestion = New-AnswerFixtureTask 'finished-rock-question' 'blocked' 'blocked'
    $finishedQuestion.backgroundSession = [pscustomobject]@{ id = 'idle-worker'; state = 'blocked'; startedAt = '2026-11-11T13:59:00Z' }
    Set-FactoryProperty $finishedQuestion 'resultRecordedAt' '2026-11-11T13:59:17Z'
    $finishedQuestion.asanaQuestion = [pscustomobject]@{ channel = 'rock'; attempt = 1; storyGid = 'rock:question' }
    Assert-AnswerTask (-not (Test-FactoryTaskHasActiveSession -Task $finishedQuestion)) 'A captured blocked result still counts its idle worker as active.'
    $finishedQuestion.backgroundSession.state = 'working'
    Assert-AnswerTask (Test-FactoryTaskHasActiveSession -Task $finishedQuestion) 'A working worker was treated as finished.'
    $finishedQuestion.backgroundSession.state = 'blocked'
    $finishedQuestion.asanaQuestion.attempt = 2
    Assert-AnswerTask (Test-FactoryTaskHasActiveSession -Task $finishedQuestion) 'A result from another attempt released the worker.'

    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @($blocked, $held, $awaiting, $successful, $committed, $asana, $plan, $manual, $missing, $completed, $running)
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }

    $status = Invoke-AnswerCli @('status')
    Assert-AnswerTask ($status.exitCode -eq 0 -and $status.stdout.Contains('factory answer plan --text "..."') -and
        $status.stdout.Contains('factory answer manual --text "Continue"')) "Missing CLI answer suggestions: $($status.output)"
    foreach ($id in @('plan', 'manual')) {
        $text = if ($id -eq 'manual') { 'Continue' } else { 'Use option "A" & keep the plan.' }
        foreach ($delivery in 1..2) {
            $result = Invoke-AnswerCli @('answer', $id, '--text', $text)
            Assert-AnswerTask ($result.exitCode -eq 0) "CLI answer $delivery for $id failed: $($result.output)"
            $task = Get-FactoryTask (Read-FactoryJson $context.statePath) $id
            Assert-AnswerTask ($task.status -eq 'queued' -and $task.attempts -eq 2 -and $task.attemptPrepared -and
                $task.startMode -eq 'auto') "CLI answer $delivery for $id did not leave exactly one prepared attempt."
            Assert-AnswerTask ([IO.File]::ReadAllText((Join-Path $task.worktree 'FACTORY-DECISIONS.md')) -ceq $text -and
                [regex]::Matches($task.brief, 'FACTORY_DECISIONS_START').Count -eq 1) "CLI answer for $id lost text or duplicated the pointer."
        }
    }
    foreach ($id in @('missing', 'completed', 'running')) {
        Assert-AnswerTask (-not $status.stdout.Contains("factory answer $id ")) "Status recommended an unusable answer for $id."
        $refused = Invoke-AnswerCli @('answer', $id, '--text', 'Continue')
        Assert-AnswerTask ($refused.exitCode -ne 0 -and $refused.output.Contains("factory inspect $id")) "Expected an actionable refusal for $id, got: $($refused.output)"
        Assert-AnswerTask ((Get-FactoryTask (Read-FactoryJson $context.statePath) $id).attempts -eq 1 -and
            -not (Test-Path -LiteralPath (Join-Path $fixtureRoot "$id/FACTORY-DECISIONS.md"))) "Refused answer changed $id."
    }

    $answered = Invoke-AnswerFixture 'blocked-local'
    Assert-AnswerTask ($answered.exitCode -eq 0) "Blocked local task could not be answered: $($answered.output)"
    $answer = $answered.stdout | ConvertFrom-Json -DateKind String
    $task = @((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq 'blocked-local')[0]
    Assert-AnswerTask ($answer.status -eq 'queued' -and $task.status -eq 'queued' -and $task.attempts -eq 2 -and $task.attemptPrepared) 'Blocked result did not queue exactly one prepared attempt.'
    Assert-AnswerTask (([IO.File]::ReadAllText((Join-Path $blocked.worktree 'FACTORY-DECISIONS.md'))) -ceq 'Use the documented option.') 'The answer was not recorded in the retained worktree.'
    Assert-AnswerTask ($task.brief -match 'FACTORY_DECISIONS_START') 'The worker brief did not point to the decisions file.'

    $repeated = Invoke-AnswerFixture 'blocked-local'
    Assert-AnswerTask ($repeated.exitCode -eq 0) "Repeated answer failed: $($repeated.output)"
    $repeatOutput = $repeated.stdout | ConvertFrom-Json -DateKind String
    $task = @((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq 'blocked-local')[0]
    Assert-AnswerTask ($repeatOutput.idempotent -and $task.attempts -eq 2) 'Repeated answer prepared another attempt.'

    foreach ($id in @('held-local', 'awaiting-local')) {
        $resumed = Invoke-AnswerFixture $id
        Assert-AnswerTask ($resumed.exitCode -eq 0) "$id could not be answered: $($resumed.output)"
        $resumedTask = @((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq $id)[0]
        Assert-AnswerTask ($resumedTask.status -eq 'queued' -and $resumedTask.attempts -eq 2) "$id did not queue exactly one attempt."
    }

    foreach ($id in @('successful-result', 'committed-result')) {
        $refused = Invoke-AnswerFixture $id
        Assert-AnswerTask ($refused.exitCode -ne 0 -and $refused.output -match 'already has a validated result or commit') "$id bypassed the validated-result guard."
        Assert-AnswerTask (-not (Test-Path (Join-Path (Join-Path $fixtureRoot $id) 'FACTORY-DECISIONS.md'))) "$id wrote a decision despite refusal."
    }

    $directAsana = Invoke-AnswerFixture 'asana-question'
    Assert-AnswerTask ($directAsana.exitCode -ne 0 -and $directAsana.output -match 'Use factory answer') 'Direct answering bypassed the pending Asana question.'
    $asanaSync = Invoke-AnswerFixture 'asana-question' @('-FromAsanaSync')
    Assert-AnswerTask ($asanaSync.exitCode -eq 0) "Asana sync could not resume its blocked result: $($asanaSync.output)"
    Assert-AnswerTask (@((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq 'asana-question')[0].status -eq 'queued') 'Asana sync did not queue the task.'

    Write-Host 'Answer-task tests passed (blocked local result, idempotence, validated results, and Asana question routing).'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousFactoryHome
    $fixturePath = [IO.Path]::GetFullPath($fixtureRoot)
    $tempPath = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)
    if ([IO.Path]::GetDirectoryName($fixturePath) -cne $tempPath -or
        -not [IO.Path]::GetFileName($fixturePath).StartsWith('factory-answer-task-', [StringComparison]::Ordinal)) {
        throw "Refusing to remove an unexpected fixture path: $fixturePath"
    }
    if (Test-Path -LiteralPath $fixturePath) {
        Remove-Item -LiteralPath $fixturePath -Recurse -Force
    }
}
