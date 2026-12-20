#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

# Answer contract of question records: Yes / No / Other with text and a note,
# delivered through answer-task.ps1 with operator attribution; malformed and
# stale answers are refused, answered records close and are never reopened.
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
. (Join-Path $PluginRoot 'scripts\factory-questions.ps1')

function Assert-QuestionAnswer {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "QUESTION ANSWER: $Message" }
}

function Get-QuestionAnswerRefusal {
    param([string]$RecordId, [string[]]$Tokens)
    try { $null = Invoke-FactoryQuestionAnswer -Context $context -RecordId $RecordId -Tokens $Tokens -ClaudeCommand 'unused-claude' -CodexCommand 'unused-codex' } catch { return $_.Exception.Message }
    return ''
}

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-question-answer-' + [Guid]::NewGuid().ToString('N'))
$previousHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
try {
    $repository = Join-Path $fixtureRoot 'repository'
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git init --quiet $repository
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $projectData = Split-Path -Parent ([string]$context.statePath)
    $worktree = Join-Path $fixtureRoot 'worktree'
    New-Item -ItemType Directory -Path $worktree -Force | Out-Null
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @(foreach ($id in @('blocked-task', 'stale-task', 'direct-task', 'nested-task')) {
            [pscustomobject]@{ id = $id; title = $id; brief = 'Pick a cache.'; status = 'blocked'; attempts = 1; worktree = $worktree; commit = $null
                workerResult = [pscustomobject]@{ status = 'blocked'; blockingReason = 'Needs a cache decision.' }; resultRecordedAt = '2026-12-19T10:00:00.0000000Z'
                backgroundSession = $null; asanaMode = $false; asanaQuestion = $null; answerHash = $null }
        })
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $questions = @(
        [pscustomobject]@{ text = 'Use Redis?'; proposedAnswer = 'Yes, Redis 7' }
        [pscustomobject]@{ text = 'Which TTL?'; proposedAnswer = '60 seconds' }
        [pscustomobject]@{ text = 'Purge on deploy?'; proposedAnswer = 'Yes' }
    )
    $published = Publish-FactoryQuestionRecord -Context $context -TaskId 'blocked-task' -Source orchestrator -QuestionContext 'Cache layer' -Questions $questions
    $recordId = [string]$published.recordId

    # Malformed answers are refused and leave the record open.
    foreach ($case in @(
        @{ tokens = @('--q1', 'yes', '--q2', 'no'); pattern = 'missing --q3' }
        @{ tokens = @('--q1', 'yes', '--q2', 'no', '--q3', 'yes', '--q4', 'no'); pattern = 'no question 4' }
        @{ tokens = @('--q1', 'maybe', '--q2', 'no', '--q3', 'yes'); pattern = 'yes, no or other' }
        @{ tokens = @('--q1', 'other', '--q2', 'no', '--q3', 'yes'); pattern = 'requires text' }
        @{ tokens = @('--q1', 'other:  ', '--q2', 'no', '--q3', 'yes'); pattern = 'requires text' }
        @{ tokens = @('--q1', 'yes', '--q1', 'no', '--q2', 'no', '--q3', 'yes'); pattern = 'answered twice' }
        @{ tokens = @('--q1', 'yes', '--q2', 'no', '--q3'); pattern = 'needs a value' }
        @{ tokens = @('--x', 'yes'); pattern = 'Unknown answer option' }
    )) {
        $refusal = Get-QuestionAnswerRefusal $recordId $case.tokens
        Assert-QuestionAnswer ($refusal -match $case.pattern) "Expected '$($case.pattern)' for $($case.tokens -join ' '), got '$refusal'."
    }
    # Hidden characters, as the console refuses them: a Unicode Tag, the word joiner, soft hyphen,
    # interlinear annotation, zero-width space, a private-use and a lone surrogate, plus line breaks.
    foreach ($hidden in @([char]::ConvertFromUtf32(0xE0041), [string][char]0x2060, [string][char]0x00AD, [string][char]0xFFF9,
            [string][char]0x200B, [string][char]0xE000, [string][char]0xD800, "`r", "`t")) {
        foreach ($tokens in @(@('--q1', "other:yes${hidden}no", '--q2', 'no', '--q3', 'yes'), @('--q1', 'yes', '--q2', 'no', '--q3', 'yes', '--note', "note${hidden}x"))) {
            $refusal = Get-QuestionAnswerRefusal $recordId $tokens
            Assert-QuestionAnswer ($refusal -match 'invisible or control character \(U\+[0-9A-F]{4,6}\)') "A hidden character was accepted in '$($tokens -join ' ')': '$refusal'."
        }
    }
    foreach ($hidden in @([char]::ConvertFromUtf32(0xE0041), [string][char]0x2060, [string][char]0x00AD, [string][char]0xFFF9)) {
        $refusal = ''
        try { Assert-FactoryQuestionText "Use Redis?$hidden" 'question text' } catch { $refusal = $_.Exception.Message }
        Assert-QuestionAnswer ($refusal -match 'invisible or control character') "Question text accepted a hidden character: '$refusal'."
    }
    $multiLine = ''
    try { Assert-FactoryQuestionText "Use Redis?`r`nSuggested default: 1`tok, Gr$([char]0xFC)$([char]0xDF)e $([char]::ConvertFromUtf32(0x1F600))" 'question text' } catch { $multiLine = $_.Exception.Message }
    Assert-QuestionAnswer (-not $multiLine) "Multi-line visible question text was refused: '$multiLine'."
    Assert-QuestionAnswer ((Get-QuestionAnswerRefusal 'qr-missing' @('--q1', 'yes')) -match 'Unknown question record') 'An unknown record was not refused.'
    $task = @((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq 'blocked-task')[0]
    Assert-QuestionAnswer ($task.status -eq 'blocked' -and $task.attempts -eq 1 -and -not (Test-Path (Join-Path $worktree 'FACTORY-DECISIONS.md'))) 'A refused answer reached the worker.'

    # A stale record: the task moved to another attempt.
    $stale = Publish-FactoryQuestionRecord -Context $context -TaskId 'stale-task' -Source orchestrator -Questions @($questions[0])
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { $state = Read-FactoryJson $context.statePath; $state.tasks[1].attempts = 2; Write-FactoryJsonAtomic $context.statePath $state } finally { Exit-FactoryMutex $mutex }
    Assert-QuestionAnswer ((Get-QuestionAnswerRefusal $stale.recordId @('--q1', 'yes')) -match 'Stale answer refused: .*attempt 1 to 2') 'An answer for a changed attempt was accepted.'

    # The native path itself refuses an answer for another attempt, closing the check-to-delivery window.
    $raced = ''
    try { $null = & (Join-Path $PluginRoot 'scripts\answer-task.ps1') -Repository $repository -TaskId 'blocked-task' -Text 'Late.' -ExpectedAttempt 0 -ClaudeCommand 'unused-claude' -CodexCommand 'unused-codex' } catch { $raced = $_.Exception.Message }
    Assert-QuestionAnswer ($raced -match 'moved from attempt 0 to 1' -and -not (Test-Path (Join-Path $worktree 'FACTORY-DECISIONS.md'))) "The native path accepted an answer for another attempt: $raced"

    # The answer resumes the same task through the native path, attributed to the operator.
    $env:CLAUDE_FACTORY_EVENT_ACTOR = 'worker'
    $answer = Invoke-FactoryQuestionAnswer -Context $context -RecordId $recordId -ClaudeCommand 'unused-claude' -CodexCommand 'unused-codex' -Tokens @(
        '--q1', 'YES', '--q2', 'other: 300 seconds', '--q3', 'no', '--note', 'Yes, except item 3: purge manually.')
    $env:CLAUDE_FACTORY_EVENT_ACTOR = $null
    $task = @((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq 'blocked-task')[0]
    Assert-QuestionAnswer ($answer.status -eq 'answered' -and $task.status -eq 'queued' -and $task.attempts -eq 2 -and $task.answerHash -ceq $answer.answerHash) 'The answer did not queue the same task once.'
    $decision = [IO.File]::ReadAllText((Join-Path $worktree 'FACTORY-DECISIONS.md'))
    foreach ($expected in @('1. Use Redis?', 'Answer: Yes, use the proposed answer.', 'Answer: Other: 300 seconds', 'Answer: No, do not use the proposed answer.', 'Overall note: Yes, except item 3: purge manually.')) {
        Assert-QuestionAnswer ($decision.Contains($expected)) "Rendered answer lacks '$expected': $decision"
    }
    $record = @((Read-FactoryQuestionStore $projectData).records | Where-Object id -ceq $recordId)[0]
    Assert-QuestionAnswer ($record.status -eq 'answered' -and $record.closeReason -eq 'answered' -and $record.answer.actor -eq 'operator' -and $record.answer.questions[1].text -eq '300 seconds') 'The record did not close with the answer.'
    $events = @(Read-FactoryEvents -ProjectData $projectData -TaskId 'blocked-task')
    $recordAnswered = @($events | Where-Object type -eq 'question-record.answered')
    $ledgerAnswered = @($events | Where-Object type -eq 'question.answered')
    Assert-QuestionAnswer ($recordAnswered.Count -eq 1 -and $recordAnswered[0].actor -eq 'operator' -and $recordAnswered[0].attempt -eq 1 -and $recordAnswered[0].data.answerHash -ceq $answer.answerHash) 'No operator question-record.answered event.'
    Assert-QuestionAnswer ($ledgerAnswered.Count -eq 1 -and $ledgerAnswered[0].actor -eq 'operator' -and $ledgerAnswered[0].data.via -eq 'answer') 'The native answer was not attributed to the operator.'
    Assert-QuestionAnswer (($events | ConvertTo-Json -Depth 10 -Compress) -notmatch '300 seconds|purge manually') 'Events copied answer text.'

    Assert-QuestionAnswer (@($events | Where-Object type -eq 'question-record.withdrawn').Count -eq 0) 'The record answer also withdrew its own record.'

    # Another route (factory answer, a ROCK answer) answers the task: its open record closes as answered elsewhere.
    $direct = Publish-FactoryQuestionRecord -Context $context -TaskId 'direct-task' -Source orchestrator -Questions @($questions[0])
    $null = & (Join-Path $PluginRoot 'scripts\answer-task.ps1') -Repository $repository -TaskId 'direct-task' -Text 'Use Redis.' -ClaudeCommand 'unused-claude' -CodexCommand 'unused-codex'
    $directRecord = @((Read-FactoryQuestionStore $projectData).records | Where-Object id -ceq $direct.recordId)[0]
    Assert-QuestionAnswer ($directRecord.status -eq 'withdrawn' -and $directRecord.closeReason -eq 'answered-elsewhere' -and $null -eq $directRecord.answer) "A record answered elsewhere stayed open: $($directRecord | ConvertTo-Json -Depth 5 -Compress)"
    $elsewhere = @(Read-FactoryEvents -ProjectData $projectData -TaskId 'direct-task' | Where-Object type -eq 'question-record.withdrawn')
    Assert-QuestionAnswer ($elsewhere.Count -eq 1 -and $elsewhere[0].attempt -eq 1 -and $elsewhere[0].data.closeReason -eq 'answered-elsewhere' -and $elsewhere[0].actor -ceq @(Read-FactoryEvents -ProjectData $projectData -TaskId 'direct-task' | Where-Object type -eq 'question.answered')[0].actor) "No answered-elsewhere withdrawal event for the asking attempt: $($elsewhere | ConvertTo-Json -Depth 5 -Compress)"

    Assert-QuestionAnswer (-not @(Get-FactoryQuestionRecordList -ProjectData $projectData | Where-Object id -ceq $direct.recordId).Count) 'The record answered elsewhere is still listed.'

    # The same close from a nested & chain, as factory.ps1 -> factory-cli.ps1 -> answer-task.ps1 runs it,
    # in a fresh pwsh -Command so it does not depend on how this test file was started.
    $nested = Publish-FactoryQuestionRecord -Context $context -TaskId 'nested-task' -Source orchestrator -Questions @($questions[0])
    $chain = Join-Path $fixtureRoot 'nested-answer.ps1'
    [IO.File]::WriteAllText($chain, @'
param([string]$PluginRoot, [string]$Repository)
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
$null = & (Join-Path $PluginRoot 'scripts\answer-task.ps1') -Repository $Repository -TaskId 'nested-task' -Text 'Use Redis.' -ClaudeCommand 'unused-claude' -CodexCommand 'unused-codex'
'@)
    $chainOutput = & pwsh -NoProfile -Command "& '$($chain.Replace("'", "''"))' -PluginRoot '$($PluginRoot.Replace("'", "''"))' -Repository '$($repository.Replace("'", "''"))'" 2>&1 3>&1
    Assert-QuestionAnswer ($LASTEXITCODE -eq 0) "The nested answer failed: $($chainOutput -join "`n")"
    Assert-QuestionAnswer (($chainOutput -join "`n") -notmatch 'not closed|not recognized') "The nested answer warned: $($chainOutput -join "`n")"
    $nestedRecord = @((Read-FactoryQuestionStore $projectData).records | Where-Object id -ceq $nested.recordId)[0]
    Assert-QuestionAnswer ($nestedRecord.status -eq 'withdrawn' -and $nestedRecord.closeReason -eq 'answered-elsewhere') "A record answered through a nested & chain stayed open: $($nestedRecord | ConvertTo-Json -Depth 5 -Compress)"
    Assert-QuestionAnswer (@((Read-FactoryQuestionStore $projectData).records | Where-Object { $_.taskId -ceq 'blocked-task' -and $_.status -ceq 'withdrawn' }).Count -eq 0) 'Closing one task touched the records of another.'

    # A closed record refuses a repeat, and republishing does not ask again.
    Assert-QuestionAnswer ((Get-QuestionAnswerRefusal $recordId @('--q1', 'yes', '--q2', 'yes', '--q3', 'yes')) -match 'is answered') 'A closed record accepted another answer.'
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { $state = Read-FactoryJson $context.statePath; $state.tasks[0].status = 'blocked'; Write-FactoryJsonAtomic $context.statePath $state } finally { Exit-FactoryMutex $mutex }
    # The worker asks the same questions in its next attempt: a new record proposes the operator's answers.
    $repeat = Publish-FactoryQuestionRecord -Context $context -TaskId 'blocked-task' -Source worker -Questions $questions
    $again = @((Read-FactoryQuestionStore $projectData).records | Where-Object id -ceq $repeat.recordId)[0]
    Assert-QuestionAnswer ($repeat.status -eq 'created' -and $repeat.recordId -cne $recordId -and $again.attempt -eq 2 -and @($again.questions | Where-Object { $_.answeredBefore -and $_.previousAnswer.recordId -ceq $recordId }).Count -eq 3) "The next attempt's question was not asked again: $($repeat | ConvertTo-Json -Compress)"
    Assert-QuestionAnswer ((@($again.questions.proposedAnswer) -join '|') -ceq 'Yes, Redis 7|300 seconds|No to the earlier proposal: Yes') "The operator's answers are not the proposals: $(@($again.questions.proposedAnswer) -join '|')"
    Assert-QuestionAnswer ((@((Read-FactoryQuestionStore $projectData).records | Where-Object id -ceq $recordId)[0]).status -eq 'answered') 'Asking again reopened the answered record.'

    Write-Host 'Question answer tests passed (native path, operator attribution, malformed and stale refusals, closed records, answered elsewhere).'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
    $fixturePath = [IO.Path]::GetFullPath($fixtureRoot)
    if ([IO.Path]::GetFileName($fixturePath).StartsWith('factory-question-answer-', [StringComparison]::Ordinal) -and (Test-Path -LiteralPath $fixturePath)) {
        Remove-Item -LiteralPath $fixturePath -Recurse -Force
    }
}
