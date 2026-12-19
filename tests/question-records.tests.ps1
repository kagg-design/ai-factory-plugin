#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

# Question record store: deterministic IDs, merge into the open record,
# answered questions never asked again, and concurrent publishers.
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
. (Join-Path $PluginRoot 'scripts\factory-questions.ps1')

function Assert-QuestionRecords {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "QUESTION RECORDS: $Message" }
}

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-question-records-' + [Guid]::NewGuid().ToString('N'))
$previousHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
$jobs = @()
try {
    $repository = Join-Path $fixtureRoot 'repository'
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git init --quiet $repository
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $projectData = Split-Path -Parent ([string]$context.statePath)
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @(
            [pscustomobject]@{ id = 'local-task'; status = 'running'; attempts = 1; asanaMode = $false; asanaQuestion = $null }
            [pscustomobject]@{ id = 'asana-task'; status = 'blocked'; attempts = 1; asanaMode = $true; asanaQuestion = [pscustomobject]@{ storyGid = '42'; askedAt = '2026-12-01T00:00:00Z' } }
            foreach ($id in @('supersede-task', 'done-task', 'rejected-task', 'gone-task')) {
                [pscustomobject]@{ id = $id; status = 'running'; attempts = 1; asanaMode = $false; asanaQuestion = $null; backgroundSession = [pscustomobject]@{ id = 'session-1' } }
            }
        )
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }

    Assert-QuestionRecords ((Get-FactoryQuestionId 'local-task' 'Use Redis?') -ceq (Get-FactoryQuestionId 'local-task' '  use   REDIS ')) 'Normalized question text did not give a stable ID.'
    Assert-QuestionRecords ((Get-FactoryQuestionId 'local-task' 'Use Redis?') -cne (Get-FactoryQuestionId 'other-task' 'Use Redis?')) 'Question IDs are not scoped to their task.'

    $first = Publish-FactoryQuestionRecord -Context $context -TaskId 'local-task' -Source worker -QuestionContext 'Cache choice' -Actor worker -Questions @(
        [pscustomobject]@{ text = 'Use Redis?'; proposedAnswer = 'Yes, Redis' }
        [pscustomobject]@{ key = 'ttl'; text = 'Which TTL?'; proposedAnswer = '60 seconds' }
    )
    Assert-QuestionRecords ($first.status -eq 'created' -and $first.recordId -like 'qr-*' -and @($first.questionIds).Count -eq 2) "First publish did not create one record: $($first | ConvertTo-Json -Compress)"
    $record = @((Read-FactoryQuestionStore $projectData).records)[0]
    Assert-QuestionRecords ($record.taskId -eq 'local-task' -and $record.attempt -eq 1 -and $record.source -eq 'worker' -and $record.status -eq 'open' -and $record.context -eq 'Cache choice') 'Record fields are wrong.'
    Assert-QuestionRecords ((@($record.questions.number) -join ',') -eq '1,2' -and $record.questions[0].proposedAnswer -eq 'Yes, Redis') 'Questions are not numbered with their proposals.'

    # Republishing the same question merges: one record, updated proposal, no duplicate question.
    $merge = Publish-FactoryQuestionRecord -Context $context -TaskId 'local-task' -Source orchestrator -Questions @(
        [pscustomobject]@{ text = 'use redis'; proposedAnswer = 'No, use the file cache' }
        [pscustomobject]@{ key = 'TTL'; text = 'Which TTL, in seconds?'; proposedAnswer = '60 seconds' }
        [pscustomobject]@{ text = 'Purge on deploy?'; proposedAnswer = 'Yes' }
    )
    $store = Read-FactoryQuestionStore $projectData
    $record = @($store.records)[0]
    Assert-QuestionRecords ($merge.status -eq 'updated' -and $merge.recordId -ceq $first.recordId -and @($store.records).Count -eq 1) 'Republishing created another record.'
    Assert-QuestionRecords (@($record.questions).Count -eq 3 -and $record.questions[0].proposedAnswer -eq 'No, use the file cache' -and $record.questions[1].text -eq 'Which TTL, in seconds?' -and $record.questions[2].number -eq 3) "Merge did not update in place: $($record.questions | ConvertTo-Json -Compress)"
    $same = Publish-FactoryQuestionRecord -Context $context -TaskId 'local-task' -Source worker -Questions @([pscustomobject]@{ text = 'Purge on deploy?'; proposedAnswer = 'Yes' })
    Assert-QuestionRecords ($same.status -eq 'unchanged') 'An identical republish changed the record.'

    $events = @(Read-FactoryEvents -ProjectData $projectData | Where-Object { [string]$_.type -like 'question-record.*' })
    Assert-QuestionRecords ((@($events.type) -join ',') -eq 'question-record.asked,question-record.updated') "Unexpected record events: $(@($events.type) -join ',')"
    Assert-QuestionRecords ($events[0].actor -eq 'worker' -and $events[0].data.recordId -ceq $first.recordId -and @($events[1].data.questionIds).Count -eq 3) 'Record events lack actor or identifiers.'
    $eventText = $events | ConvertTo-Json -Depth 10 -Compress
    Assert-QuestionRecords ($eventText -notmatch 'Redis|file cache') 'Record events copied question text.'

    # An answered record is never reopened for its own native question and attempt.
    $record.status = 'answered'
    $record.answer = [pscustomobject]@{ answeredAt = '2026-12-19T11:00:00.0000000Z'; actor = 'operator'; note = ''; questions = @(
        [pscustomobject]@{ number = 1; id = $record.questions[0].id; choice = 'other'; text = 'Use Memcached' }
        [pscustomobject]@{ number = 2; id = $record.questions[1].id; choice = 'yes'; text = '' }
        [pscustomobject]@{ number = 3; id = $record.questions[2].id; choice = 'no'; text = '' }) }
    Write-FactoryJsonAtomic (Get-FactoryQuestionStorePath $projectData) $store
    $again = Publish-FactoryQuestionRecord -Context $context -TaskId 'local-task' -Source worker -Questions @([pscustomobject]@{ text = 'Use Redis?'; proposedAnswer = 'Yes' })
    Assert-QuestionRecords ($again.status -eq 'already-answered' -and @((Read-FactoryQuestionStore $projectData).records).Count -eq 1) 'An answered record was reopened.'
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { $state = Read-FactoryJson $context.statePath; $state.tasks[0].attempts = 2; Write-FactoryJsonAtomic $context.statePath $state } finally { Exit-FactoryMutex $mutex }
    # A later attempt that asks again gets a record, proposing the earlier answer and marking it answered before.
    $later = Publish-FactoryQuestionRecord -Context $context -TaskId 'local-task' -Source worker -Questions @(
        [pscustomobject]@{ text = 'Use Redis'; proposedAnswer = 'Yes' }
        [pscustomobject]@{ key = 'ttl'; text = 'Which TTL?'; proposedAnswer = '30 seconds' }
        [pscustomobject]@{ text = 'Purge on deploy?'; proposedAnswer = 'Yes' }
        [pscustomobject]@{ text = 'Log cache misses?'; proposedAnswer = 'No' }
    )
    $laterRecord = @((Read-FactoryQuestionStore $projectData).records | Where-Object id -ceq $later.recordId)[0]
    Assert-QuestionRecords ($later.status -eq 'created' -and $later.recordId -cne $first.recordId -and $laterRecord.attempt -eq 2 -and @($laterRecord.questions).Count -eq 4) "A later attempt did not ask again: $($later | ConvertTo-Json -Compress)"
    Assert-QuestionRecords ((@($laterRecord.questions.proposedAnswer) -join '|') -ceq 'Use Memcached|60 seconds|No to the earlier proposal: Yes|No') "Earlier answers are not the proposals: $(@($laterRecord.questions.proposedAnswer) -join '|')"
    Assert-QuestionRecords ($laterRecord.questions[0].answeredBefore -and $laterRecord.questions[0].previousAnswer.attempt -eq 1 -and $laterRecord.questions[0].previousAnswer.recordId -ceq $first.recordId -and
        $laterRecord.questions[0].previousAnswer.choice -eq 'other' -and $null -eq $laterRecord.questions[3].PSObject.Properties['answeredBefore']) 'Questions asked again are not marked as answered before.'

    foreach ($case in @(
        @{ task = 'asana-task'; questions = @([pscustomobject]@{ text = 'Q'; proposedAnswer = 'A' }); pattern = 'answered in Asana' }
        @{ task = 'local-task'; questions = @([pscustomobject]@{ text = 'Q' }); pattern = 'proposed answer is required' }
        @{ task = 'local-task'; questions = @([pscustomobject]@{ text = 'Token ghp_abcdefghijklmnopqrstuvwxyz123456?'; proposedAnswer = 'A' }); pattern = 'credential' }
    )) {
        $failure = ''
        try { $null = Publish-FactoryQuestionRecord -Context $context -TaskId $case.task -Source worker -Questions $case.questions } catch { $failure = $_.Exception.Message }
        Assert-QuestionRecords ($failure -match $case.pattern) "Expected refusal '$($case.pattern)', got '$failure'."
    }

    # Only the coordinator path links ROCK escalations, and over-long text is shortened, not dropped.
    $long = 'Why ' + ('x' * 2500) + '?'
    $linked = Publish-FactoryQuestionRecord -Context $context -TaskId 'local-task' -Source worker -Questions @([pscustomobject]@{ text = (Limit-FactoryQuestionText $long); proposedAnswer = 'Short'; rockId = '100'; rockQuestionId = ('a' * 64) + '/forged' })
    $linkedQuestion = @(@((Read-FactoryQuestionStore $projectData).records | Where-Object id -ceq $linked.recordId)[0].questions)[-1]
    Assert-QuestionRecords ($linked.status -eq 'updated' -and $linkedQuestion.text.Length -eq 2000 -and $linkedQuestion.text.EndsWith([string][char]0x2026) -and
        $null -eq $linkedQuestion.PSObject.Properties['rockQuestionId']) 'A long or ROCK-linked worker question was not stored safely.'

    # Like rock-common.ps1 under run-tests.ps1, a nested script may reuse the functions of an outer
    # script that loaded factory-common.ps1; publishing still needs the event log in its own scope.
    $nested = Join-Path $fixtureRoot 'nested-publisher.ps1'
    [IO.File]::WriteAllText($nested, @'
param($Root, $Context)
if ($null -eq (Get-Command Read-FactoryJson -ErrorAction SilentlyContinue)) { . (Join-Path $Root 'scripts\factory-common.ps1') }
. (Join-Path $Root 'scripts\factory-questions.ps1')
Publish-FactoryQuestionRecord -Context $Context -TaskId 'local-task' -Source orchestrator -Questions @([pscustomobject]@{ text = 'Nested scope?'; proposedAnswer = 'Yes' })
'@)
    $nestedResult = & $nested -Root $PluginRoot -Context $context
    Assert-QuestionRecords ($nestedResult.status -eq 'updated' -and @(Read-FactoryEvents -ProjectData $projectData | Where-Object { $_.type -eq 'question-record.updated' }).Count -eq 3) 'A publisher in a nested script scope lost its event.'

    # Concurrent publishers in separate processes neither lose nor corrupt records.
    $writers = 4
    $jobs = @(1..$writers | ForEach-Object {
        Start-Job -ArgumentList $PluginRoot, $context, $_ -ScriptBlock {
            param($Root, $Context, $Writer)
            $ErrorActionPreference = 'Stop'
            . (Join-Path $Root 'scripts\factory-common.ps1')
            . (Join-Path $Root 'scripts\factory-questions.ps1')
            foreach ($index in 1..5) {
                $null = Publish-FactoryQuestionRecord -Context $Context -TaskId 'local-task' -Source orchestrator -Questions @([pscustomobject]@{ text = "Writer ${Writer} question ${index}?"; proposedAnswer = "Proposal $index" })
            }
        }
    })
    $null = Wait-Job -Job $jobs -Timeout 180
    foreach ($job in $jobs) { Assert-QuestionRecords ($job.State -eq 'Completed') "Concurrent publisher ended as $($job.State): $(Receive-Job $job 2>&1)" }
    $concurrent = @((Read-FactoryQuestionStore $projectData).records | Where-Object id -ceq $later.recordId)[0]
    Assert-QuestionRecords (@($concurrent.questions).Count -eq 6 + $writers * 5) "Concurrent publishes lost questions: $(@($concurrent.questions).Count)."
    Assert-QuestionRecords ((@($concurrent.questions.number) -join ',') -eq ((1..(6 + $writers * 5)) -join ',')) 'Concurrent publishes duplicated question numbers.'
    Assert-QuestionRecords (@($concurrent.questions.id | Sort-Object -Unique).Count -eq @($concurrent.questions).Count) 'Concurrent publishes duplicated question IDs.'

    # A superseded record's withdrawal belongs to its own asking attempt and session, not the current ones.
    $old = Publish-FactoryQuestionRecord -Context $context -TaskId 'supersede-task' -Source worker -Actor worker -Questions @([pscustomobject]@{ text = 'First?'; proposedAnswer = 'A' })
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $item = @($state.tasks | Where-Object id -eq 'supersede-task')[0]; $item.attempts = 2; $item.backgroundSession = [pscustomobject]@{ id = 'session-2' }
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $new = Publish-FactoryQuestionRecord -Context $context -TaskId 'supersede-task' -Source worker -Actor worker -Questions @([pscustomobject]@{ text = 'Second?'; proposedAnswer = 'B' })
    $superseded = @(Read-FactoryEvents -ProjectData $projectData -TaskId 'supersede-task' | Where-Object type -eq 'question-record.withdrawn')
    Assert-QuestionRecords ($superseded.Count -eq 1 -and $superseded[0].attempt -eq 1 -and $superseded[0].sessionId -ceq 'session-1' -and
        $superseded[0].data.recordId -ceq $old.recordId -and $superseded[0].data.closeReason -eq 'superseded') "The superseded withdrawal is not the asking attempt's: $($superseded | ConvertTo-Json -Depth 5 -Compress)"

    # Records of a task that is done, rejected or removed close as withdrawn; other open records stay.
    $terminal = @{}
    foreach ($id in @('done-task', 'rejected-task', 'gone-task')) { $terminal[$id] = (Publish-FactoryQuestionRecord -Context $context -TaskId $id -Source worker -Questions @([pscustomobject]@{ text = "Ship ${id}?"; proposedAnswer = 'Yes' })).recordId }
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        @($state.tasks | Where-Object id -eq 'done-task')[0].status = 'done'
        @($state.tasks | Where-Object id -eq 'rejected-task')[0].status = 'rejected'
        $state.tasks = @($state.tasks | Where-Object id -ne 'gone-task')
        Write-FactoryJsonAtomic $context.statePath $state -RemovedTaskIds @('gone-task')
    } finally { Exit-FactoryMutex $mutex }
    $swept = @(Close-FactoryQuestionRecordsForState -Context $context)
    $byTask = @{}; foreach ($item in $swept) { $byTask[[string]$item.taskId] = [string]$item.closeReason }
    Assert-QuestionRecords ($swept.Count -eq 3 -and $byTask['done-task'] -eq 'task-done' -and $byTask['rejected-task'] -eq 'task-rejected' -and $byTask['gone-task'] -eq 'task-removed') "Terminal records did not close: $($byTask | ConvertTo-Json -Compress)"
    $openIds = @(Get-FactoryQuestionRecordList -ProjectData $projectData | ForEach-Object { [string]$_.id })
    Assert-QuestionRecords ($new.recordId -cin $openIds -and $later.recordId -cin $openIds -and -not @($terminal.Values | Where-Object { $_ -cin $openIds }).Count) 'The sweep closed the wrong records.'
    $sweepEvents = @(Read-FactoryEvents -ProjectData $projectData | Where-Object { $_.type -eq 'question-record.withdrawn' -and [string]$_.taskId -in @($terminal.Keys) })
    Assert-QuestionRecords ($sweepEvents.Count -eq 3 -and @($sweepEvents | Where-Object { $_.actor -ne 'factory' -or $_.attempt -ne 1 -or $_.sessionId -cne 'session-1' }).Count -eq 0) 'Sweep withdrawals lack the factory actor or the asking attempt.'
    Assert-QuestionRecords (@(Close-FactoryQuestionRecordsForState -Context $context).Count -eq 0) 'A repeated sweep closed records again.'

    # Records that still wait cost the sweep no lock: another process holds the project mutex and the sweep returns at once.
    $signal = @{ held = (Join-Path $fixtureRoot 'mutex-held'); mark = (Join-Path $fixtureRoot 'mutex-mark'); marked = (Join-Path $fixtureRoot 'mutex-marked'); release = (Join-Path $fixtureRoot 'mutex-release') }
    $holder = Start-Job -ArgumentList $PluginRoot, $context, $signal -ScriptBlock {
        param($Root, $Context, $Signal)
        $ErrorActionPreference = 'Stop'
        . (Join-Path $Root 'scripts\factory-common.ps1')
        function Wait-Signal([string]$Path) { $deadline = [DateTime]::UtcNow.AddSeconds(60); while (-not (Test-Path $Path) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 } }
        $lock = Enter-FactoryMutex -ProjectKey $Context.projectKey
        try {
            [IO.File]::WriteAllText($Signal.held, 'held'); Wait-Signal $Signal.mark
            # While it holds the lock, a waiting record's task finishes.
            $state = Read-FactoryJson $Context.statePath
            @($state.tasks | Where-Object id -eq 'supersede-task')[0].status = 'done'
            Write-FactoryJsonAtomic $Context.statePath $state
            [IO.File]::WriteAllText($Signal.marked, 'marked'); Wait-Signal $Signal.release
        } finally { Exit-FactoryMutex $lock }
    }
    $jobs = @($jobs) + @($holder)
    function Wait-QuestionSignal([string]$Path) { $deadline = [DateTime]::UtcNow.AddSeconds(60); while (-not (Test-Path $Path) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }; Assert-QuestionRecords (Test-Path $Path) "The mutex holder did not reach $(Split-Path -Leaf $Path): $(Receive-Job $holder 2>&1)" }
    Wait-QuestionSignal $signal.held
    try {
        $waiting = ''
        try { $waiting = @(Close-FactoryQuestionRecordsForState -Context $context -LockTimeoutMilliseconds 100).Count } catch { $waiting = $_.Exception.Message }
        Assert-QuestionRecords ($waiting -eq 0) "The sweep took the lock for records that still wait: '$waiting'"
        # Once a waiting record's task is done, the sweep does need the lock.
        [IO.File]::WriteAllText($signal.mark, 'mark'); Wait-QuestionSignal $signal.marked
        $locked = ''
        try { $null = Close-FactoryQuestionRecordsForState -Context $context -LockTimeoutMilliseconds 100 } catch { $locked = $_.Exception.Message }
        Assert-QuestionRecords ([bool]$locked) 'The sweep closed a record without taking the project lock.'
    } finally { [IO.File]::WriteAllText($signal.release, 'release') }
    $null = Wait-Job $holder -Timeout 60
    $afterRelease = @(Close-FactoryQuestionRecordsForState -Context $context)
    Assert-QuestionRecords ($afterRelease.Count -eq 1 -and $afterRelease[0].id -ceq $new.recordId -and $afterRelease[0].closeReason -eq 'task-done') "The done task's record did not close once the lock was free: $($afterRelease | ConvertTo-Json -Depth 5 -Compress)"
    $failure = ''
    try { $null = Publish-FactoryQuestionRecord -Context $context -TaskId 'done-task' -Source worker -Questions @([pscustomobject]@{ text = 'Again?'; proposedAnswer = 'No' }) } catch { $failure = $_.Exception.Message }
    Assert-QuestionRecords ($failure -match 'is done') "A done task accepted a question record: '$failure'"

    # A script run with & inherits these functions without the loader's script variables: limits and the schema still hold.
    $loader = Join-Path $fixtureRoot 'inherit-loader.ps1'; $inheritor = Join-Path $fixtureRoot 'inherit-child.ps1'
    [IO.File]::WriteAllText($loader, "param([string]`$PluginRoot, [string]`$ProjectData)`n`$ErrorActionPreference = 'Stop'`n. (Join-Path `$PluginRoot 'scripts\factory-common.ps1')`n. (Join-Path `$PluginRoot 'scripts\factory-questions.ps1')`n& (Join-Path `$PSScriptRoot 'inherit-child.ps1') -ProjectData `$ProjectData`n")
    [IO.File]::WriteAllText($inheritor, @'
param([string]$ProjectData)
$ErrorActionPreference = 'Stop'
$store = Read-FactoryQuestionStore -ProjectData $ProjectData
$long = ''
try { Assert-FactoryQuestionText ('x' * 2001) 'question text' } catch { $long = $_.Exception.Message }
$secret = ''
try { Assert-FactoryQuestionText ('token ghp_' + ('a' * 30)) 'question text' } catch { $secret = $_.Exception.Message }
"records=$(@($store.records).Count);long=$long;secret=$secret;cut=$((Limit-FactoryQuestionText ('y' * 2500)).Length)"
'@)
    $inherited = (& pwsh -NoProfile -Command "& '$($loader.Replace("'", "''"))' -PluginRoot '$($PluginRoot.Replace("'", "''"))' -ProjectData '$($projectData.Replace("'", "''"))'" 2>&1) -join "`n"
    Assert-QuestionRecords ($LASTEXITCODE -eq 0 -and $inherited -match 'records=[1-9]' -and $inherited -match 'long=.*exceeds 2000' -and $inherited -match 'secret=.*credential' -and $inherited -match 'cut=2000') "Inherited question functions lost their constants: $inherited"

    Write-Host 'Question record tests passed (stable IDs, merge, answered questions, refusals, concurrent publishers, superseded and terminal records).'
} finally {
    if ($jobs.Count) { $jobs | Remove-Job -Force }
    $env:CLAUDE_FACTORY_HOME = $previousHome
    $fixturePath = [IO.Path]::GetFullPath($fixtureRoot)
    if ([IO.Path]::GetFileName($fixturePath).StartsWith('factory-question-records-', [StringComparison]::Ordinal) -and (Test-Path -LiteralPath $fixturePath)) {
        Remove-Item -LiteralPath $fixturePath -Recurse -Force
    }
}
