#requires -Version 7.6
# Structured operator question records of one factory. Schema and CLI:
# docs/dev/FACTORY-QUESTION-RECORDS.md. Requires factory-common.ps1.

# Scripts invoked with & can inherit these functions without the loader's
# script variables, so limits and the schema version are constants inside
# the functions: schema 1, at most 20 questions, 2000 characters a text.

function Get-FactoryQuestionStorePath {
    param([Parameter(Mandatory = $true)][string]$ProjectData)
    return Join-Path (Join-Path ([IO.Path]::GetFullPath($ProjectData)) 'questions') 'records.json'
}

function Read-FactoryQuestionStore {
    <# The whole store. Takes no lock: writers replace the file atomically. A missing store is empty. #>
    param([Parameter(Mandatory = $true)][string]$ProjectData)

    $path = Get-FactoryQuestionStorePath -ProjectData $ProjectData
    if (-not [IO.File]::Exists($path)) { return [pscustomobject]@{ schemaVersion = 1; records = @() } }
    $store = Read-FactoryJson -Path $path
    $version = Get-FactoryNestedValue $store 'schemaVersion'
    if ($null -eq $version -or [int]$version -ne 1 -or $null -eq $store.PSObject.Properties['records']) {
        throw "Question record store '$path' has an unsupported schema; it was not changed."
    }
    $store.records = @($store.records | Where-Object { $null -ne $_ })
    return $store
}

function ConvertTo-FactoryQuestionKey {
    <# Normalized key: lower case, single spaces, no trailing punctuation. #>
    param([AllowEmptyString()][string]$Text)
    return (($Text.ToLowerInvariant() -replace '\s+', ' ').Trim()).TrimEnd('?', '.', '!', ':', ';', ' ')
}

function Get-FactoryQuestionId {
    param([Parameter(Mandatory = $true)][string]$TaskId, [Parameter(Mandatory = $true)][string]$Key)
    return 'q-' + (Get-FactoryTextSha256 -Value "$TaskId`n$(ConvertTo-FactoryQuestionKey $Key)").Substring(0, 16)
}

function Get-FactoryQuestionRecordId {
    <# One record per task, native question (storyGid, or none) and attempt. #>
    param([Parameter(Mandatory = $true)][string]$TaskId, [AllowEmptyString()][string]$StoryGid, [int]$Attempt)
    return 'qr-' + (Get-FactoryTextSha256 -Value "$TaskId`n$StoryGid`n$Attempt").Substring(0, 16)
}

function Get-FactoryHiddenTextCharacter {
    <#
    The first character a reader would not see, as 'U+XXXX', or ''. Refused:
    controls (Cc), format characters (Cf: zero-width, bidirectional, soft
    hyphen, word joiner, Unicode Tags U+E0000-E007F, interlinear annotation),
    line and paragraph separators (Zl, Zp), private use (Co), unassigned (Cn)
    and lone surrogates (Cs): the classes the console answer endpoint refuses
    (console/server/answers.js). Multi-line text may keep tab, CR and LF.
    #>
    param([AllowEmptyString()][string]$Text, [switch]$AllowLineBreaks)

    $refused = @([Globalization.UnicodeCategory]::Control, [Globalization.UnicodeCategory]::Format,
        [Globalization.UnicodeCategory]::LineSeparator, [Globalization.UnicodeCategory]::ParagraphSeparator,
        [Globalization.UnicodeCategory]::PrivateUse, [Globalization.UnicodeCategory]::OtherNotAssigned,
        [Globalization.UnicodeCategory]::Surrogate)
    for ($index = 0; $index -lt $Text.Length; $index++) {
        $character = $Text[$index]
        if ($AllowLineBreaks -and $character -in @("`t", "`r", "`n")) { continue }
        $code = [int]$character
        # A surrogate pair is one code point; a lone surrogate keeps its own category.
        if ([char]::IsHighSurrogate($character) -and $index + 1 -lt $Text.Length -and [char]::IsLowSurrogate($Text[$index + 1])) {
            $code = [char]::ConvertToUtf32($character, $Text[$index + 1]); $index++
        }
        if ([Globalization.CharUnicodeInfo]::GetUnicodeCategory($code) -in $refused) { return 'U+{0:X4}' -f $code }
    }
    return ''
}

function Assert-FactoryQuestionText {
    param([AllowEmptyString()][string]$Text, [string]$Name, [switch]$Optional, [switch]$SingleLine)

    if (-not $Text.Trim()) { if ($Optional) { return }; throw "Question record $Name is required." }
    if ($Text.Length -gt 2000) { throw "Question record $Name exceeds 2000 characters." }
    # Hidden characters can carry instructions that a worker reads but the operator does not see.
    $hidden = Get-FactoryHiddenTextCharacter -Text $Text -AllowLineBreaks:(-not $SingleLine)
    if ($hidden) { throw "Question record $Name contains an invisible or control character ($hidden); use plain text$(if ($SingleLine) { ' on one line' })." }
    # Records are read by the console and kept on disk: refuse obvious credentials.
    if ($Text -match '(?i)(-----BEGIN [A-Z ]*PRIVATE KEY|\bgh[pousr]_[A-Za-z0-9]{20,}|\bgithub_pat_[A-Za-z0-9_]{20,}|\bsk-[A-Za-z0-9_-]{20,}|\bxox[abprs]-[A-Za-z0-9-]{10,}|\bAKIA[0-9A-Z]{16}\b|\b[0-9]/[0-9]{10,}:[0-9a-f]{20,})') { throw "Question record $Name looks like it contains a credential; remove it before publishing." }
}

function Write-FactoryQuestionEvents {
    <# Question record events, through the event log API. Never throws. #>
    param([Parameter(Mandatory = $true)][string]$ProjectData, $Task, [string]$Actor, [object[]]$Items = @())

    if (@($Items).Count -eq 0) { return }
    $projectId = Split-Path -Leaf ([IO.Path]::GetFullPath($ProjectData))
    $events = foreach ($item in @($Items)) {
        # An item may name its own task: a record's events belong to its asking attempt.
        $eventTask = if ($null -ne $item.PSObject.Properties['task'] -and $null -ne $item.task) { $item.task } else { $Task }
        New-FactoryEventRecord $projectId $eventTask $item.type $Actor (Get-FactoryEventSessionInfo -Task $eventTask) -Data $item.data
    }
    # The project mutex is held: wait only briefly for the log, as a ledger commit does, then skip with a warning.
    $null = Write-FactoryEvents -ProjectData $ProjectData -Events @($events) -LockTimeoutMilliseconds 200
}

function Get-FactoryQuestionEventData {
    param($Record, [string[]]$QuestionIds = @())
    return [ordered]@{
        recordId = [string]$Record.id; source = [string]$Record.source; storyGid = [string]$Record.storyGid
        questionIds = @($QuestionIds)
    }
}

function Get-FactoryQuestionRecordEventTask {
    <# The record's asking attempt and worker session, for its events. A record without sessionId takes the live task's session while it is still on that attempt. #>
    param([Parameter(Mandatory = $true)]$Record, $Task = $null)

    $sessionId = [string](Get-FactoryNestedValue $Record 'sessionId' '')
    if (-not $sessionId -and $null -ne $Task -and [int](Get-FactoryNestedValue $Task 'attempts' 0) -eq [int]$Record.attempt) {
        $sessionId = [string](Get-FactoryNestedValue (Get-FactoryEventSessionInfo -Task $Task) 'sessionId' '')
    }
    $session = if ($sessionId) { [pscustomobject]@{ id = $sessionId; sessionId = $sessionId } } else { $null }
    return [pscustomobject]@{ id = [string]$Record.taskId; attempts = [int]$Record.attempt; backgroundSession = $session }
}

function Close-FactoryQuestionRecordsLocked {
    <#
    Withdraws every open record for which $Reason, called with the record and
    its live task (or $null), returns a close reason; -TaskId limits it to one
    task's records. $Reason must not be a GetNewClosure() block: a dynamic
    module does not see functions dot-sourced into a script run with &. The
    caller holds the project mutex. Returns the withdrawn records.
    #>
    param([Parameter(Mandatory = $true)][string]$ProjectData, [Parameter(Mandatory = $true)]$State, [Parameter(Mandatory = $true)][scriptblock]$Reason, [Parameter(Mandatory = $true)][string]$Actor, [string]$TaskId = '')

    if (-not [IO.File]::Exists((Get-FactoryQuestionStorePath -ProjectData $ProjectData))) { return @() }
    $store = Read-FactoryQuestionStore -ProjectData $ProjectData
    $now = Get-FactoryUtcTimestamp
    $items = [Collections.Generic.List[object]]::new()
    $closed = @(foreach ($record in @($store.records | Where-Object { [string]$_.status -ceq 'open' -and (-not $TaskId -or [string]$_.taskId -ceq $TaskId) })) {
        $task = @($State.tasks | Where-Object { [string]$_.id -ceq [string]$record.taskId }) | Select-Object -First 1
        $why = [string](& $Reason $record $task)
        if (-not $why) { continue }
        $record.status = 'withdrawn'; $record.updatedAt = $now
        Set-FactoryProperty $record 'closedAt' $now; Set-FactoryProperty $record 'closeReason' $why
        $data = Get-FactoryQuestionEventData $record @($record.questions.id)
        $data.closeReason = $why
        $items.Add([pscustomobject]@{ type = 'question-record.withdrawn'; task = (Get-FactoryQuestionRecordEventTask $record $task); data = $data })
        $record
    })
    if (-not $closed.Count) { return @() }
    Write-FactoryJsonAtomic -Path (Get-FactoryQuestionStorePath -ProjectData $ProjectData) -Value $store
    Write-FactoryQuestionEvents -ProjectData $ProjectData -Actor $Actor -Items $items.ToArray()
    return $closed
}

function Close-FactoryQuestionRecordsAnsweredElsewhere {
    <#
    For answer-task.ps1 after its ledger write, with the project mutex held:
    the task moved past the attempt of its open records, so another route
    answered them. They close as withdrawn, answered-elsewhere.
    #>
    param([Parameter(Mandatory = $true)][string]$ProjectData, [Parameter(Mandatory = $true)]$State, [Parameter(Mandatory = $true)][string]$TaskId, [string]$Actor = '')

    if (-not $Actor) { $Actor = Get-FactoryEventActor }
    return Close-FactoryQuestionRecordsLocked -ProjectData $ProjectData -State $State -Actor $Actor -TaskId $TaskId -Reason {
        param($Record, $Task)
        if ($null -ne $Task -and [int]$Record.attempt -lt [int](Get-FactoryNestedValue $Task 'attempts' 0)) { 'answered-elsewhere' }
    }
}

function Get-FactoryQuestionTaskCloseReason {
    <# task-removed (also a discarded task), task-done or task-rejected for a record whose task left the queue, otherwise ''. #>
    param($Task)
    if ($null -eq $Task) { return 'task-removed' }
    if ([string]$Task.status -ceq 'done') { return 'task-done' }
    if ([string]$Task.status -ceq 'rejected') { return 'task-rejected' }
    return ''
}

function Close-FactoryQuestionRecordsForState {
    <#
    Withdraws open records whose task is done, rejected or gone from the ledger.
    It reads the store and state.json without the lock first, and takes the
    lock only when some open record's task has left the queue: a waiting
    question, the normal case, costs a scheduler tick no lock.
    #>
    param([Parameter(Mandatory = $true)]$Context, [int]$LockTimeoutMilliseconds = 30000)

    $projectData = Split-Path -Parent ([string]$Context.statePath)
    if (-not [IO.File]::Exists((Get-FactoryQuestionStorePath -ProjectData $projectData))) { return @() }
    $open = @((Read-FactoryQuestionStore -ProjectData $projectData).records | Where-Object { [string]$_.status -ceq 'open' })
    if (-not $open.Count -or -not [IO.File]::Exists([string]$Context.statePath)) { return @() }
    $tasks = @((Read-FactoryJson -Path ([string]$Context.statePath)).tasks)
    $closable = @($open | Where-Object { $taskId = [string]$_.taskId; Get-FactoryQuestionTaskCloseReason (@($tasks | Where-Object { [string]$_.id -ceq $taskId }) | Select-Object -First 1) })
    if (-not $closable.Count) { return @() }
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$Context.projectKey) -TimeoutMilliseconds $LockTimeoutMilliseconds
    try {
        # Decided again under the lock: the task may have moved since the unlocked read.
        $state = Read-FactoryJson -Path ([string]$Context.statePath)
        return Close-FactoryQuestionRecordsLocked -ProjectData $projectData -State $state -Actor factory -Reason {
            param($Record, $Task)
            Get-FactoryQuestionTaskCloseReason $Task
        }
    } finally { Exit-FactoryMutex -Mutex $mutex }
}

function Limit-FactoryQuestionText {
    <# Shortens text to the record limit, marking the cut, so a long question still gets its record. #>
    param([AllowEmptyString()][string]$Text)
    $Text = $Text.Trim()
    if ($Text.Length -le 2000) { return $Text }
    return $Text.Substring(0, 2000 - 1) + [char]0x2026
}

function Get-FactoryQuestionPreviousAnswers {
    <# Question ID -> the latest structured answer to it in another answered record of the task. #>
    param([Parameter(Mandatory = $true)]$Store, [Parameter(Mandatory = $true)][string]$TaskId, [string]$RecordId = '')

    $previous = @{}
    $answeredRecords = @($Store.records | Where-Object { [string]$_.taskId -ceq $TaskId -and [string]$_.status -ceq 'answered' -and [string]$_.id -cne $RecordId })
    foreach ($record in @($answeredRecords | Sort-Object { [string](Get-FactoryNestedValue $_ 'closedAt' $_.updatedAt) })) {
        $answer = Get-FactoryNestedValue $record 'answer'
        foreach ($question in @($record.questions)) {
            $given = @((Get-FactoryNestedValue $answer 'questions' @()) | Where-Object { [string]$_.id -ceq [string]$question.id }) | Select-Object -First 1
            $previous[[string]$question.id] = [pscustomobject][ordered]@{
                recordId = [string]$record.id; attempt = [int]$record.attempt; answeredAt = [string](Get-FactoryNestedValue $answer 'answeredAt' '')
                choice = [string](Get-FactoryNestedValue $given 'choice' ''); text = [string](Get-FactoryNestedValue $given 'text' ''); proposedAnswer = [string]$question.proposedAnswer
            }
        }
    }
    return $previous
}

function Set-FactoryQuestionPreviousAnswer {
    <# A question answered in an earlier record is asked again with that answer as its proposal. #>
    param([Parameter(Mandatory = $true)]$Question, [Parameter(Mandatory = $true)]$Previous)

    $proposal = switch ($Previous.choice) {
        'yes' { $Previous.proposedAnswer }
        'no' { "No to the earlier proposal: $($Previous.proposedAnswer)" }
        'other' { $Previous.text }
        default { '' }
    }
    if ([string]$proposal.Trim()) { $Question.proposedAnswer = Limit-FactoryQuestionText $proposal }
    $Question | Add-Member -NotePropertyName answeredBefore -NotePropertyValue $true -Force
    $Question | Add-Member -NotePropertyName previousAnswer -NotePropertyValue ([pscustomobject][ordered]@{
        recordId = $Previous.recordId; attempt = $Previous.attempt; answeredAt = $Previous.answeredAt; choice = $Previous.choice; text = $Previous.text }) -Force
}

function New-FactoryQuestionEntry {
    param([int]$Number, $Question)
    $entry = [ordered]@{ number = $Number; id = $Question.id; text = $Question.text; proposedAnswer = $Question.proposedAnswer }
    if ($null -ne $Question.PSObject.Properties['answeredBefore']) { $entry.answeredBefore = $true; $entry.previousAnswer = $Question.previousAnswer }
    # A ROCK coordinator escalation names its question in ROCK memory, closed with the answer.
    if ($Question.rockQuestionId) { $entry.rockId = $Question.rockId; $entry.rockQuestionId = $Question.rockQuestionId; $entry.rockQuestionIds = @($Question.rockQuestionId) }
    return [pscustomobject]$entry
}

function Publish-FactoryQuestionRecord {
    <#
    Publishes questions for one task under the project mutex. An open record of
    the same task, native question and attempt is updated in place; a record
    already answered for them is never reopened. A question answered in an
    earlier record of the task is asked again, proposing that answer. Returns
    { status = created|updated|unchanged|already-answered, recordId, questionIds }.
    #>
    param(
        [Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)][string]$TaskId,
        [Parameter(Mandatory = $true)][string]$Source, [AllowEmptyString()][string]$QuestionContext = '',
        [Parameter(Mandatory = $true)][object[]]$Questions, [string]$StoryGid = '', [string]$Actor = ''
    )

    if ($Source -cnotin @('worker', 'orchestrator', 'rock-coordinator')) { throw "Question source must be one of: worker, orchestrator, rock-coordinator." }
    Assert-FactoryQuestionText $QuestionContext 'context' -Optional
    if (@($Questions).Count -lt 1 -or @($Questions).Count -gt 20) { throw "A question record needs 1-20 questions." }
    $incoming = [ordered]@{}
    foreach ($question in @($Questions)) {
        $text = [string](Get-FactoryNestedValue $question 'text' '')
        $proposed = [string](Get-FactoryNestedValue $question 'proposedAnswer' '')
        $key = [string](Get-FactoryNestedValue $question 'key' '')
        Assert-FactoryQuestionText $text 'question text'
        Assert-FactoryQuestionText $proposed 'proposed answer'
        Assert-FactoryQuestionText $key 'question key' -Optional
        $id = Get-FactoryQuestionId -TaskId $TaskId -Key $(if ($key.Trim()) { $key } else { $text })
        # Only the coordinator path links a question to its ROCK escalation.
        $escalation = $Source -ceq 'rock-coordinator'
        $incoming[$id] = [pscustomobject]@{ id = $id; text = $text.Trim(); proposedAnswer = $proposed.Trim()
            rockId = $(if ($escalation) { [string](Get-FactoryNestedValue $question 'rockId' '') } else { '' })
            rockQuestionId = $(if ($escalation) { [string](Get-FactoryNestedValue $question 'rockQuestionId' '') } else { '' }) }
    }
    if (-not $Actor) { $Actor = Get-FactoryEventActor }
    $projectData = Split-Path -Parent ([string]$Context.statePath)
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$Context.projectKey)
    try {
        $state = Read-FactoryJson -Path ([string]$Context.statePath)
        $task = Get-FactoryTask -State $state -TaskId $TaskId
        if ([string]$task.status -cin @('done', 'rejected')) { throw "Task $TaskId is $($task.status); no question record was created." }
        $pending = Get-FactoryNestedValue $task 'asanaQuestion'
        if ($null -ne $pending -and [string](Get-FactoryNestedValue $pending 'channel' 'asana') -cne 'rock') { throw 'Asana-channel questions are answered in Asana; no question record was created.' }
        if (-not $StoryGid -and $null -ne $pending) { $StoryGid = [string]$pending.storyGid }
        elseif ($StoryGid -and ($null -eq $pending -or [string]$pending.storyGid -cne $StoryGid)) { throw "Task $TaskId no longer waits on question $StoryGid." }
        $attempt = [int](Get-FactoryNestedValue $task 'attempts' 0)
        # The console shows whether only the operator may answer; answer-task.ps1 still enforces it.
        $requiresHuman = $null -ne $pending -and [bool](Get-FactoryNestedValue $pending 'requiresHuman' $false)
        $recordId = Get-FactoryQuestionRecordId -TaskId $TaskId -StoryGid $StoryGid -Attempt $attempt
        $store = Read-FactoryQuestionStore -ProjectData $projectData
        $now = Get-FactoryUtcTimestamp
        $previous = Get-FactoryQuestionPreviousAnswers -Store $store -TaskId $TaskId -RecordId $recordId
        foreach ($question in $incoming.Values) { if ($previous.ContainsKey($question.id)) { Set-FactoryQuestionPreviousAnswer $question $previous[$question.id] } }
        $existing = @($store.records | Where-Object { [string]$_.id -ceq $recordId }) | Select-Object -First 1
        $events = [Collections.Generic.List[object]]::new()
        if ($null -ne $existing -and [string]$existing.status -ceq 'answered') {
            return [pscustomobject]@{ status = 'already-answered'; recordId = $recordId; questionIds = @() }
        }
        if ($null -ne $existing -and [string]$existing.status -ceq 'open') {
            $changed = [Collections.Generic.List[string]]::new()
            foreach ($question in $incoming.Values) {
                $current = @($existing.questions | Where-Object { [string]$_.id -ceq $question.id }) | Select-Object -First 1
                if ($null -eq $current) {
                    $number = 1 + [int](@($existing.questions | ForEach-Object { [int]$_.number }) | Measure-Object -Maximum).Maximum
                    $existing.questions = @($existing.questions) + @(New-FactoryQuestionEntry $number $question)
                    $changed.Add($question.id)
                    continue
                }
                $escalations = @(Get-FactoryNestedValue $current 'rockQuestionIds' @(@(Get-FactoryNestedValue $current 'rockQuestionId' '') | Where-Object { $_ }))
                if ($question.rockQuestionId -and $question.rockQuestionId -cnotin $escalations) {
                    # Another escalation with the same text: the answer closes every one of them.
                    Set-FactoryProperty $current 'rockId' $question.rockId; Set-FactoryProperty $current 'rockQuestionId' $question.rockQuestionId
                    Set-FactoryProperty $current 'rockQuestionIds' @($escalations + @($question.rockQuestionId))
                    if (-not $changed.Contains($question.id)) { $changed.Add($question.id) }
                }
                if ([string]$current.text -cne $question.text -or [string]$current.proposedAnswer -cne $question.proposedAnswer) {
                    $current.text = $question.text; $current.proposedAnswer = $question.proposedAnswer
                    if (-not $changed.Contains($question.id)) { $changed.Add($question.id) }
                }
            }
            $contextChanged = ($QuestionContext.Trim() -and [string]$existing.context -cne $QuestionContext.Trim()) -or
                [bool](Get-FactoryNestedValue $existing 'requiresHuman' $false) -ne $requiresHuman
            if ($changed.Count -eq 0 -and -not $contextChanged) {
                return [pscustomobject]@{ status = 'unchanged'; recordId = $recordId; questionIds = @($existing.questions.id) }
            }
            if ($QuestionContext.Trim()) { $existing.context = $QuestionContext.Trim() }
            Set-FactoryProperty $existing 'requiresHuman' $requiresHuman
            $existing.updatedAt = $now
            $events.Add([pscustomobject]@{ type = 'question-record.updated'; data = (Get-FactoryQuestionEventData $existing $changed.ToArray()) })
            $result = [pscustomobject]@{ status = 'updated'; recordId = $recordId; questionIds = @($existing.questions.id) }
            $record = $existing
        } else {
            $fresh = @($incoming.Values)
            foreach ($older in @($store.records | Where-Object { [string]$_.taskId -ceq $TaskId -and [string]$_.status -ceq 'open' -and [string]$_.id -cne $recordId })) {
                # A new attempt or native question supersedes what the task waited on before.
                $older.status = 'withdrawn'; $older.updatedAt = $now
                Set-FactoryProperty $older 'closedAt' $now; Set-FactoryProperty $older 'closeReason' 'superseded'
                $data = Get-FactoryQuestionEventData $older @($older.questions.id)
                $data.closeReason = 'superseded'
                $events.Add([pscustomobject]@{ type = 'question-record.withdrawn'; task = (Get-FactoryQuestionRecordEventTask $older $task); data = $data })
            }
            $number = 0
            $record = [pscustomobject][ordered]@{
                id = $recordId; projectId = [string]$Context.projectKey; taskId = $TaskId; storyGid = $StoryGid
                attempt = $attempt; sessionId = [string](Get-FactoryNestedValue (Get-FactoryEventSessionInfo -Task $task) 'sessionId' ''); source = $Source; requiresHuman = $requiresHuman
                context = $QuestionContext.Trim(); createdAt = $now; updatedAt = $now; status = 'open'
                questions = @($fresh | ForEach-Object { $number++; New-FactoryQuestionEntry $number $_ })
                answer = $null; closedAt = $null; closeReason = $null
            }
            if ($null -ne $existing) { $store.records = @($store.records | Where-Object { [string]$_.id -cne $recordId }) }
            $store.records = @($store.records) + @($record)
            $events.Add([pscustomobject]@{ type = 'question-record.asked'; data = (Get-FactoryQuestionEventData $record @($record.questions.id)) })
            $result = [pscustomobject]@{ status = 'created'; recordId = $recordId; questionIds = @($record.questions.id) }
        }
        Write-FactoryJsonAtomic -Path (Get-FactoryQuestionStorePath -ProjectData $projectData) -Value $store
        Write-FactoryQuestionEvents -ProjectData $projectData -Task $task -Actor $Actor -Items $events.ToArray()
        return $result
    } finally { Exit-FactoryMutex -Mutex $mutex }
}

function ConvertFrom-FactoryQuestionAnswerTokens {
    <# Parses --qN yes|no|other:TEXT and an optional --note TEXT into { answers = @{ N = { choice, text } }; note }. #>
    param([string[]]$Tokens = @())

    $answers = @{}
    $note = ''
    for ($index = 0; $index -lt $Tokens.Count; $index++) {
        $name = [string]$Tokens[$index]
        if ($index + 1 -ge $Tokens.Count) { throw "Option '$name' needs a value." }
        $value = [string]$Tokens[++$index]
        if ($name -ceq '--note') {
            if ($note) { throw 'Give --note once.' }
            $note = $value.Trim()
            Assert-FactoryQuestionText $note 'note' -Optional -SingleLine
            continue
        }
        if ($name -notmatch '^--q([1-9][0-9]?)$') { throw "Unknown answer option '$name'. Use --qN yes|no|other:TEXT and --note TEXT." }
        $number = [int]$Matches[1]
        if ($answers.ContainsKey($number)) { throw "Question $number is answered twice." }
        if ($value -match '^(?i)(yes|no)$') { $answers[$number] = [pscustomobject]@{ choice = $value.ToLowerInvariant(); text = '' }; continue }
        if ($value -notmatch '^(?i)other(:(?<text>.*))?$') { throw "Answer to question $number must be yes, no or other:TEXT." }
        $text = ([string]$Matches['text']).Trim()
        if (-not $text) { throw "Other for question $number requires text: --q$number other:`"...`"." }
        Assert-FactoryQuestionText $text "answer to question $number" -SingleLine
        $answers[$number] = [pscustomobject]@{ choice = 'other'; text = $text }
    }
    return [pscustomobject]@{ answers = $answers; note = $note }
}

function Get-FactoryQuestionRecordBlocker {
    <# Why the record cannot be answered now, or '' when the worker waits on exactly this question and attempt. #>
    param([Parameter(Mandatory = $true)]$Record, [Parameter(Mandatory = $true)]$State)

    if ([string]$Record.status -cne 'open') { return "Question record $($Record.id) is $($Record.status)." }
    $tasks = @($State.tasks | Where-Object { [string]$_.id -ceq [string]$Record.taskId })
    if ($tasks.Count -ne 1) { return "Task $($Record.taskId) no longer exists." }
    $task = $tasks[0]
    $attempt = [int](Get-FactoryNestedValue $task 'attempts' 0)
    if ($attempt -ne [int]$Record.attempt) { return "Task $($Record.taskId) moved from attempt $($Record.attempt) to $attempt." }
    if ([bool](Get-FactoryNestedValue $task 'asanaMode' $false)) { return 'Asana-mode questions are answered in Asana.' }
    if ([string](Get-FactoryNestedValue $task 'commit' '')) { return "Task $($Record.taskId) already has a commit." }
    if ([string](Get-FactoryNestedValue (Get-FactoryNestedValue $task 'workerResult') 'status' '') -cne 'blocked' -or
        [string]$task.status -notin @('blocked', 'held', 'awaiting-input')) { return "The worker of task $($Record.taskId) is not blocked." }
    $pending = Get-FactoryNestedValue $task 'asanaQuestion'
    if ([string]$Record.storyGid) {
        if ($null -eq $pending -or [string](Get-FactoryNestedValue $pending 'channel' '') -cne 'rock' -or
            [string]$pending.storyGid -cne [string]$Record.storyGid -or [int](Get-FactoryNestedValue $pending 'attempt' 0) -ne $attempt) {
            return "The worker is no longer blocked on question $($Record.storyGid)."
        }
    } elseif ($null -ne $pending) { return 'The task waits on another question.' }
    elseif ($null -eq (Get-FactoryEventOpenQuestion -Task $task)) { return 'The blocked result was already answered.' }
    return ''
}

function Format-FactoryQuestionAnswerText {
    param([Parameter(Mandatory = $true)]$Record, [Parameter(Mandatory = $true)]$Parsed)

    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("Operator answers to Factory question record $($Record.id) (task $($Record.taskId), attempt $($Record.attempt)).")
    if ([string]$Record.context) { $lines.Add("Context: $($Record.context)") }
    foreach ($question in @($Record.questions | Sort-Object { [int]$_.number })) {
        $answer = $Parsed.answers[[int]$question.number]
        $lines.Add(''); $lines.Add("$($question.number). $($question.text)"); $lines.Add("   Proposed answer: $($question.proposedAnswer)")
        if ($null -ne $question.PSObject.Properties['answeredBefore']) { $lines.Add("   Asked again: answered before in attempt $($question.previousAnswer.attempt); the proposal is that answer.") }
        $lines.Add('   Answer: ' + $(switch ($answer.choice) { 'yes' { 'Yes, use the proposed answer.' } 'no' { 'No, do not use the proposed answer.' } default { "Other: $($answer.text)" } }))
    }
    if ($Parsed.note) { $lines.Add(''); $lines.Add("Overall note: $($Parsed.note)") }
    return ($lines -join "`n")
}

function Invoke-FactoryQuestionAnswer {
    <#
    Validates an operator answer against an open record and delivers it through
    answer-task.ps1, the native answer path, with operator attribution. The
    native path rechecks the attempt under the project mutex, so of concurrent
    answers to one attempt only the first reaches the worker. The record closes
    only after the native path accepted the answer.
    #>
    param(
        [Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)][string]$RecordId,
        [string[]]$Tokens = @(), [string]$ClaudeCommand = '', [string]$CodexCommand = ''
    )

    # The answer is attributed to the operator: a worker shell must not answer its own question.
    if ($env:CLAUDE_FACTORY_TASK_ID) { throw "A worker session (task $($env:CLAUDE_FACTORY_TASK_ID)) cannot answer question records; the operator answers them." }
    $parsed = ConvertFrom-FactoryQuestionAnswerTokens -Tokens $Tokens
    $projectData = Split-Path -Parent ([string]$Context.statePath)
    $record = @((Read-FactoryQuestionStore -ProjectData $projectData).records | Where-Object { [string]$_.id -ceq $RecordId }) | Select-Object -First 1
    if ($null -eq $record) { throw "Unknown question record '$RecordId'." }
    $numbers = @($record.questions | ForEach-Object { [int]$_.number })
    $unknown = @($parsed.answers.Keys | Where-Object { $_ -notin $numbers })
    if ($unknown.Count) { throw "Question record $RecordId has no question $($unknown -join ', ')." }
    $missing = @($numbers | Where-Object { -not $parsed.answers.ContainsKey($_) })
    if ($missing.Count) { throw "Answer every question of record ${RecordId}: missing $(@($missing | ForEach-Object { "--q$_" }) -join ', ')." }
    $state = Read-FactoryJson -Path ([string]$Context.statePath)
    $blocker = Get-FactoryQuestionRecordBlocker -Record $record -State $state
    if ($blocker) { throw "Stale answer refused: $blocker" }
    $task = Get-FactoryTask -State $state -TaskId ([string]$record.taskId)
    $text = Format-FactoryQuestionAnswerText -Record $record -Parsed $parsed
    $arguments = @{ Repository = [string]$Context.repositoryRoot; TaskId = [string]$record.taskId; Text = $text; ExpectedAttempt = [int]$record.attempt; FromQuestionRecord = $true }
    if ($ClaudeCommand) { $arguments.ClaudeCommand = $ClaudeCommand }
    if ($CodexCommand) { $arguments.CodexCommand = $CodexCommand }
    if ([string]$record.storyGid) {
        $arguments.FromRock = $true; $arguments.RockOperator = $true
        $arguments.RockId = [string](Get-FactoryNestedValue $task.asanaQuestion 'rockId' '')
        $arguments.RockQuestionId = [string]$record.storyGid; $arguments.RockActionId = "operator:question-record:$RecordId"
    }
    $script = Join-Path $PSScriptRoot 'answer-task.ps1'
    # The project mutex must not be held here: answer-task.ps1 and its children take it.
    $output = Invoke-FactoryWithEventActor -Actor operator -Launch { & $script @arguments }
    $native = $null
    try { $native = (@($output) -join "`n") | ConvertFrom-Json -DateKind String } catch {}
    $answerHash = [string](Get-FactoryNestedValue $native 'answerHash' '')
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$Context.projectKey)
    try {
        $store = Read-FactoryQuestionStore -ProjectData $projectData
        $record = @($store.records | Where-Object { [string]$_.id -ceq $RecordId }) | Select-Object -First 1
        $now = Get-FactoryUtcTimestamp
        $record.status = 'answered'; $record.updatedAt = $now; $record.closedAt = $now; $record.closeReason = 'answered'
        $record.answer = [pscustomobject][ordered]@{
            answeredAt = $now; actor = 'operator'; note = $parsed.note; answerHash = $answerHash
            questions = @($record.questions | Sort-Object { [int]$_.number } | ForEach-Object {
                $answer = $parsed.answers[[int]$_.number]
                [pscustomobject]@{ number = [int]$_.number; id = [string]$_.id; choice = $answer.choice; text = $answer.text }
            })
        }
        Write-FactoryJsonAtomic -Path (Get-FactoryQuestionStorePath -ProjectData $projectData) -Value $store
        $data = Get-FactoryQuestionEventData $record @($record.questions.id)
        $data.answerHash = $answerHash
        # The event belongs to the asking attempt and the worker session that asked.
        Write-FactoryQuestionEvents -ProjectData $projectData -Actor operator -Items @([pscustomobject]@{ type = 'question-record.answered'; task = (Get-FactoryQuestionRecordEventTask $record $task); data = $data })
        $taskStatus = [string](Get-FactoryTask -State (Read-FactoryJson -Path ([string]$Context.statePath)) -TaskId ([string]$record.taskId)).status
    } finally { Exit-FactoryMutex -Mutex $mutex }
    $escalated = @($record.questions | Where-Object { [string](Get-FactoryNestedValue $_ 'rockQuestionId' '') })
    if ($escalated.Count) {
        try { Close-FactoryQuestionRockEscalations -Context $Context -Record $record -Questions $escalated -Text $text -PendingRockId ([string]$arguments.RockId) -ActionId ([string]$arguments.RockActionId) }
        catch { Write-Warning "The worker was answered, but the ROCK escalation stays open: $($_.Exception.Message)" }
    }
    return [pscustomobject]@{ recordId = $RecordId; taskId = [string]$record.taskId; status = 'answered'; taskStatus = $taskStatus; answerHash = $answerHash }
}

function Close-FactoryQuestionRockEscalations {
    <#
    Marks the coordinator's escalations the answer covered as answered in ROCK
    memory and records the operator decision once, under the answer's ROCK
    action ID, which Sync-FactoryRockTaskEvents also checks. The worker already
    has the answer, so no ROCK answer event is added.
    #>
    param($Context, $Record, [object[]]$Questions, [string]$Text, [string]$PendingRockId, [string]$ActionId)

    if (-not $PendingRockId -or -not $ActionId) { return }
    . (Join-Path $PSScriptRoot 'rock-common.ps1')
    $rock = Get-FactoryRockConfiguration -Config (Read-FactoryJson -Path ([string]$Context.configPath))
    if ($null -eq $rock) { return }
    $verified = [Collections.Generic.List[string]]::new()
    foreach ($question in $Questions) {
        if ([string]$question.rockId -cne $PendingRockId) { continue }
        $ids = @(@(Get-FactoryNestedValue $question 'rockQuestionIds' @()) + @([string]$question.rockQuestionId) | Where-Object { $_ } | Select-Object -Unique)
        foreach ($escalationId in $ids) {
            # Only an escalation by the owning ROCK of this record's own worker question, the checks Resolve-FactoryRockAnswerCorrelation makes.
            if ([string]$escalationId -cnotmatch '^(?<source>[0-9a-f]{64})/(?<action>[A-Za-z0-9_-]{1,64})$') { continue }
            $sourceId = $Matches.source; $actionKey = $Matches.action
            $sourcePath = Join-Path (Get-FactoryRockPaths $rock $PendingRockId).events "$sourceId.json"
            $source = if (Test-Path -LiteralPath $sourcePath -PathType Leaf) { Read-FactoryJson -Path $sourcePath } else { $null }
            if ($null -eq $source) { continue }
            $escalations = @((Get-FactoryNestedValue (Get-FactoryNestedValue $source 'result') 'actions' @()) | Where-Object { [string]$_.id -ceq $actionKey -and [string]$_.type -ceq 'escalate' })
            $payload = Get-FactoryNestedValue $source 'payload'
            if ([string]$source.id -cne $sourceId -or [string]$source.rockId -cne $PendingRockId -or $escalations.Count -ne 1 -or $actionKey -cnotin @($source.receipts) -or
                [string](Get-FactoryNestedValue $payload 'kind' '') -cne 'Question' -or -not [bool](Get-FactoryNestedValue $payload 'owner' $false) -or
                [string]$payload.taskId -cne [string]$Record.taskId -or -not (Test-FactorySamePath -Left ([string]$payload.repository) -Right ([string]$Context.repositoryRoot)) -or
                [string](Get-FactoryNestedValue $payload.question 'storyGid' '') -cne [string]$Record.storyGid) { continue }
            $verified.Add([string]$escalationId)
        }
    }
    if (-not $verified.Count) { return }
    $null = Update-FactoryRockMemory $rock $PendingRockId {
        param($memory)
        foreach ($open in @($memory.questions | Where-Object { [string]$_.id -cin $verified -and [string]$_.status -ceq 'open' })) { $open.status = 'answered'; $open.answer = $Text }
        if (-not @($memory.decisions | Where-Object { [string](Get-FactoryNestedValue $_ 'actionId' '') -ceq $ActionId }).Count) {
            $memory.decisions = @($memory.decisions) + @([pscustomobject]@{ actor = 'operator'; actionId = $ActionId; questionId = [string]$Record.storyGid; escalationIds = @($verified); text = $Text; createdAt = Get-FactoryUtcTimestamp })
        }
    }
}

function Close-FactoryQuestionRecord {
    <# Withdraws an open record without answering it; nothing reaches the worker. #>
    param([Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)][string]$RecordId, [Parameter(Mandatory = $true)][string]$Reason, [string]$Actor = '')

    Assert-FactoryQuestionText $Reason 'withdrawal reason'
    if (-not $Actor) { $Actor = Get-FactoryEventActor }
    $projectData = Split-Path -Parent ([string]$Context.statePath)
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$Context.projectKey)
    try {
        $store = Read-FactoryQuestionStore -ProjectData $projectData
        $record = @($store.records | Where-Object { [string]$_.id -ceq $RecordId }) | Select-Object -First 1
        if ($null -eq $record) { throw "Unknown question record '$RecordId'." }
        if ([string]$record.status -cne 'open') { throw "Question record $RecordId is $($record.status)." }
        $now = Get-FactoryUtcTimestamp
        $record.status = 'withdrawn'; $record.updatedAt = $now; $record.closedAt = $now; $record.closeReason = $Reason.Trim()
        Write-FactoryJsonAtomic -Path (Get-FactoryQuestionStorePath -ProjectData $projectData) -Value $store
        $task = @((Read-FactoryJson -Path ([string]$Context.statePath)).tasks | Where-Object { [string]$_.id -ceq [string]$record.taskId }) | Select-Object -First 1
        Write-FactoryQuestionEvents -ProjectData $projectData -Actor $Actor -Items @([pscustomobject]@{ type = 'question-record.withdrawn'; task = (Get-FactoryQuestionRecordEventTask $record $task); data = (Get-FactoryQuestionEventData $record @($record.questions.id)) })
        return $record
    } finally { Exit-FactoryMutex -Mutex $mutex }
}

function Get-FactoryQuestionRecordList {
    <# Read-only: open records, or all with -All, each with answerable and blocker from the current ledger. Takes no lock. #>
    param([Parameter(Mandatory = $true)][string]$ProjectData, [switch]$All)

    $statePath = Join-Path $ProjectData 'state.json'
    $state = if ([IO.File]::Exists($statePath)) { Read-FactoryJson -Path $statePath } else { [pscustomobject]@{ tasks = @() } }
    $records = @((Read-FactoryQuestionStore -ProjectData $ProjectData).records | Where-Object { $All -or [string]$_.status -ceq 'open' })
    return @($records | Sort-Object { [string]$_.createdAt } | ForEach-Object {
        $blocker = if ([string]$_.status -ceq 'open') { Get-FactoryQuestionRecordBlocker -Record $_ -State $state } else { "Question record $($_.id) is $($_.status)." }
        $_ | Add-Member -NotePropertyName answerable -NotePropertyValue (-not $blocker) -Force -PassThru |
            Add-Member -NotePropertyName blocker -NotePropertyValue $blocker -Force -PassThru
    })
}
