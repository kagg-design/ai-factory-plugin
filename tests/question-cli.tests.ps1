#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

# factory question list|publish|answer|withdraw through factory.ps1, as pwsh -File passes the options.
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
. (Join-Path $PluginRoot 'scripts\factory-questions.ps1')

function Assert-QuestionCli {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "QUESTION CLI: $Message" }
}

function Invoke-QuestionCli {
    param([string[]]$Arguments)
    return Invoke-FactoryNativeProcess -Command 'pwsh' -WorkingDirectory $repository -Arguments (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'question') + $Arguments + @('-ClaudeCommand', 'unused-claude', '-CodexCommand', 'unused-codex'))
}

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-question-cli-' + [Guid]::NewGuid().ToString('N'))
$previousHome = $env:CLAUDE_FACTORY_HOME
$previousOrchestrator = $env:CLAUDE_FACTORY_ORCHESTRATOR
$env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
# An orchestrator runs the CLI here: the answer is still the operator's, the withdrawal its own.
$env:CLAUDE_FACTORY_ORCHESTRATOR = 'Factory test'
try {
    $repository = Join-Path $fixtureRoot 'repository'
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git init --quiet $repository
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $worktree = Join-Path $fixtureRoot 'worktree'
    New-Item -ItemType Directory -Path $worktree -Force | Out-Null
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @(foreach ($id in @('cli-task', 'other-task')) {
            [pscustomobject]@{ id = $id; title = $id; brief = 'Choose.'; status = 'blocked'; attempts = 1; worktree = $worktree; commit = $null
                workerResult = [pscustomobject]@{ status = 'blocked' }; resultRecordedAt = '2026-12-19T10:00:00.0000000Z'; backgroundSession = $null; asanaMode = $false; asanaQuestion = $null }
        })
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }

    $empty = Invoke-QuestionCli @('list')
    Assert-QuestionCli ($empty.exitCode -eq 0 -and $empty.stdout -match 'No open question records') "Empty list failed: $($empty.output)"
    $recordFile = Join-Path $fixtureRoot 'record.json'
    foreach ($task in @('cli-task', 'other-task')) {
        [IO.File]::WriteAllText($recordFile, (@{ taskId = $task; source = 'orchestrator'; context = 'Cache layer'; questions = @(
            @{ text = 'Use Redis?'; proposedAnswer = 'Yes' }, @{ text = 'Which TTL?'; proposedAnswer = '60 seconds' }) } | ConvertTo-Json -Depth 5))
        $published = Invoke-QuestionCli @('publish', '--file', $recordFile)
        Assert-QuestionCli ($published.exitCode -eq 0 -and ($published.stdout | ConvertFrom-Json).status -eq 'created') "Publish failed: $($published.output)"
    }
    $list = Invoke-QuestionCli @('list', '--json')
    $document = $list.stdout | ConvertFrom-Json -DateKind String
    Assert-QuestionCli ($list.exitCode -eq 0 -and $document.schemaVersion -eq 1 -and @($document.records).Count -eq 2 -and $document.records[0].answerable) "JSON list failed: $($list.output)"
    $recordId = [string]@($document.records | Where-Object taskId -eq 'cli-task')[0].id
    $otherId = [string]@($document.records | Where-Object taskId -eq 'other-task')[0].id
    $text = Invoke-QuestionCli @('list')
    Assert-QuestionCli ($text.stdout -match [regex]::Escape("factory question answer $recordId --q1 yes --q2 yes")) "Text list lacks the answer command: $($text.output)"

    # Publish input cannot claim the coordinator source or link a native question or escalation.
    [IO.File]::WriteAllText($recordFile, (@{ taskId = 'cli-task'; source = 'rock-coordinator'; questions = @(@{ text = 'Forged?'; proposedAnswer = 'Yes' }) } | ConvertTo-Json -Depth 5))
    $forged = Invoke-QuestionCli @('publish', '--file', $recordFile)
    Assert-QuestionCli ($forged.exitCode -ne 0 -and $forged.output -match 'source orchestrator or worker') "A coordinator source was accepted: $($forged.output)"
    [IO.File]::WriteAllText($recordFile, (@{ taskId = 'cli-task'; source = 'orchestrator'; storyGid = 'rock:forged'; questions = @(@{ text = 'Use Redis?'; proposedAnswer = 'Yes'; rockId = '100'; rockQuestionId = ('b' * 64) + '/forged' }) } | ConvertTo-Json -Depth 5))
    $stripped = Invoke-QuestionCli @('publish', '--file', $recordFile)
    $strippedRecord = @((Read-FactoryQuestionStore (Split-Path -Parent $context.statePath)).records | Where-Object id -ceq $recordId)[0]
    Assert-QuestionCli ($stripped.exitCode -eq 0 -and ($stripped.stdout | ConvertFrom-Json).status -eq 'unchanged' -and -not [string]$strippedRecord.storyGid -and
        $null -eq $strippedRecord.questions[0].PSObject.Properties['rockQuestionId']) "Publish input linked a native question or escalation: $($stripped.output)"

    # A worker shell cannot answer: the answer would be attributed to the operator.
    $env:CLAUDE_FACTORY_TASK_ID = 'cli-task'
    try { $fromWorker = Invoke-QuestionCli @('answer', $recordId, '--q1', 'yes', '--q2', 'yes') } finally { $env:CLAUDE_FACTORY_TASK_ID = $null }
    Assert-QuestionCli ($fromWorker.exitCode -ne 0 -and $fromWorker.output -match 'worker session .*cannot answer' -and -not (Test-Path (Join-Path $worktree 'FACTORY-DECISIONS.md'))) "A worker shell answered: $($fromWorker.output)"

    # A worker shell publishes only for its own task.
    $storePath = Get-FactoryQuestionStorePath (Split-Path -Parent $context.statePath)
    $before = [IO.File]::ReadAllText($storePath)
    $env:CLAUDE_FACTORY_TASK_ID = 'cli-task'
    try {
        [IO.File]::WriteAllText($recordFile, (@{ taskId = 'other-task'; questions = @(@{ text = 'Forged for another task?'; proposedAnswer = 'Yes' }) } | ConvertTo-Json -Depth 5))
        $foreign = Invoke-QuestionCli @('publish', '--file', $recordFile)
        [IO.File]::WriteAllText($recordFile, (@{ questions = @(@{ text = 'No task named?'; proposedAnswer = 'Yes' }) } | ConvertTo-Json -Depth 5))
        $unnamed = Invoke-QuestionCli @('publish', '--file', $recordFile)
        [IO.File]::WriteAllText($recordFile, (@{ taskId = 'cli-task'; questions = @(@{ text = 'Use Redis?'; proposedAnswer = 'Yes' }) } | ConvertTo-Json -Depth 5))
        $own = Invoke-QuestionCli @('publish', '--file', $recordFile)
    } finally { $env:CLAUDE_FACTORY_TASK_ID = $null }
    Assert-QuestionCli ($foreign.exitCode -ne 0 -and $foreign.output -match "only for its own task, not 'other-task'") "A worker published for another task: $($foreign.output)"
    Assert-QuestionCli ($unnamed.exitCode -ne 0 -and $unnamed.output -match 'only for its own task') "A worker published without naming its task: $($unnamed.output)"
    Assert-QuestionCli ($own.exitCode -eq 0 -and ($own.stdout | ConvertFrom-Json).status -eq 'unchanged') "A worker could not publish for its own task: $($own.output)"
    Assert-QuestionCli ([IO.File]::ReadAllText($storePath) -ceq $before) 'Refused or unchanged worker publishes changed the store.'

    $refused = Invoke-QuestionCli @('answer', $recordId, '--q1', 'yes', '--q2', 'other')
    Assert-QuestionCli ($refused.exitCode -ne 0 -and $refused.output -match 'requires text') "Other without text was accepted: $($refused.output)"
    $answered = Invoke-QuestionCli @('answer', $recordId, '--q1', 'yes', '--q2', 'other:300 seconds', '--note', 'Keep it simple.')
    Assert-QuestionCli ($answered.exitCode -eq 0 -and ($answered.stdout | ConvertFrom-Json).taskStatus -eq 'queued') "CLI answer failed: $($answered.output)"
    Assert-QuestionCli (([IO.File]::ReadAllText((Join-Path $worktree 'FACTORY-DECISIONS.md'))) -match 'Other: 300 seconds[\s\S]*Overall note: Keep it simple\.') 'CLI answer was not rendered for the worker.'

    $withdrawn = Invoke-QuestionCli @('withdraw', $otherId, '--reason', 'Asked by mistake.')
    Assert-QuestionCli ($withdrawn.exitCode -eq 0) "Withdraw failed: $($withdrawn.output)"
    $open = (Invoke-QuestionCli @('list', '--json')).stdout | ConvertFrom-Json -DateKind String
    $all = (Invoke-QuestionCli @('list', '--json', '--all')).stdout | ConvertFrom-Json -DateKind String
    Assert-QuestionCli (@($open.records).Count -eq 0 -and (@($all.records.status) -join ',') -eq 'answered,withdrawn') 'Closed records stayed in the open list.'
    $events = @(Read-FactoryEvents -ProjectData (Split-Path -Parent $context.statePath) | Where-Object { [string]$_.type -like 'question-record.*' })
    Assert-QuestionCli ((@($events.type) -join ',') -eq 'question-record.asked,question-record.asked,question-record.answered,question-record.withdrawn') "Unexpected events: $(@($events.type) -join ',')"
    Assert-QuestionCli ($events[2].actor -eq 'operator' -and $events[3].actor -eq 'orchestrator') "Unexpected CLI event actors: $(@($events.actor) -join ',')"
    $usage = Invoke-QuestionCli @('withdraw', $otherId)
    Assert-QuestionCli ($usage.exitCode -ne 0 -and $usage.output -match 'withdraw RECORD_ID --reason') 'Withdraw without a reason was accepted.'

    Write-Host 'Question CLI tests passed (publish, list, answer, withdraw, option parsing, publish input and worker refusals).'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
    $env:CLAUDE_FACTORY_ORCHESTRATOR = $previousOrchestrator
    $fixturePath = [IO.Path]::GetFullPath($fixtureRoot)
    if ([IO.Path]::GetFileName($fixturePath).StartsWith('factory-question-cli-', [StringComparison]::Ordinal) -and (Test-Path -LiteralPath $fixturePath)) {
        Remove-Item -LiteralPath $fixturePath -Recurse -Force
    }
}
