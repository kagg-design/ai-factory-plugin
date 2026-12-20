#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

# The console inbox end to end: a question record of a fixture factory is
# answered through POST /api/factories/:projectId/questions/:recordId/answer,
# which runs factory question answer and answer-task.ps1; the record closes
# and the blocked task resumes. Node: console/test/inbox-e2e.js.
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
. (Join-Path $PluginRoot 'scripts\factory-questions.ps1')
. (Join-Path $PluginRoot 'scripts\console-control.ps1')

function Assert-ConsoleInbox {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "CONSOLE INBOX: $Message" }
}

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-console-inbox-' + [Guid]::NewGuid().ToString('N'))
$saved = @{}
foreach ($name in @('CLAUDE_FACTORY_HOME', 'CLAUDE_FACTORY_ORCHESTRATOR', 'CLAUDE_FACTORY_CONSOLE_PWSH')) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
$env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
$env:CLAUDE_FACTORY_ORCHESTRATOR = $null
$env:CLAUDE_FACTORY_CONSOLE_PWSH = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })
try {
    $repository = Join-Path $fixtureRoot 'repository'
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git init --quiet $repository
    $context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $worktree = Join-Path $fixtureRoot 'worktree'
    New-Item -ItemType Directory -Path $worktree -Force | Out-Null
    # factory status names the repository from the orchestrator session record.
    Write-FactoryJsonAtomic (Join-Path (Split-Path -Parent $context.statePath) 'orchestrator-session.json') ([pscustomobject]@{ repositoryRoot = [string]$context.repositoryRoot })
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @([pscustomobject]@{ id = 'inbox-task'; title = 'Inbox task'; brief = 'Choose.'; status = 'blocked'; attempts = 1; worktree = $worktree; commit = $null
            workerResult = [pscustomobject]@{ status = 'blocked' }; resultRecordedAt = '2026-12-19T10:00:00.0000000Z'; backgroundSession = $null; asanaMode = $false; asanaQuestion = $null
            createdAt = '2026-12-19T09:00:00.0000000Z'; updatedAt = '2026-12-19T10:00:00.0000000Z' })
        foreach ($id in @('reject-dash', 'reject-en-dash')) {
            $state.tasks += [pscustomobject]@{ id = $id; title = 'Reject me'; brief = 'Reject.'; status = 'held'; attempts = 0; worktree = $null; commit = $null
                backgroundSession = $null; asanaMode = $false; createdAt = '2026-12-19T09:00:00.0000000Z'; updatedAt = '2026-12-19T09:00:00.0000000Z' }
        }
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $published = Publish-FactoryQuestionRecord -Context $context -TaskId 'inbox-task' -Source orchestrator -QuestionContext 'Cache layer' -Actor orchestrator -Questions @(
        [pscustomobject]@{ text = 'Use Redis?'; proposedAnswer = 'Yes' }, [pscustomobject]@{ text = 'Which TTL?'; proposedAnswer = '60 seconds' })
    Assert-ConsoleInbox ($published.status -eq 'created') "the record was not published: $($published | ConvertTo-Json -Compress)"

    $node = Get-FactoryConsoleNode
    $output = & $node (Join-Path $PluginRoot 'console\test\inbox-e2e.js') $PluginRoot ([string]$context.projectKey) ([string]$published.recordId) 2>&1
    $summary = @($output | Where-Object { "$_" -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json -ErrorAction SilentlyContinue
    Assert-ConsoleInbox ($LASTEXITCODE -eq 0 -and $summary.ok) "the endpoint answer failed:`n$($output -join "`n")"

    $record = @((Read-FactoryQuestionStore (Split-Path -Parent $context.statePath)).records | Where-Object id -ceq $published.recordId)[0]
    Assert-ConsoleInbox ($record.status -ceq 'answered' -and $record.closeReason -ceq 'answered' -and $record.answer.actor -ceq 'operator') 'the record did not close as answered by the operator'
    Assert-ConsoleInbox ($record.answer.answerHash -and $record.answer.answerHash -ceq $summary.answerHash) 'answer-task.ps1 recorded no answer hash'
    $decisions = [IO.File]::ReadAllText((Join-Path $worktree 'FACTORY-DECISIONS.md'))
    Assert-ConsoleInbox ($decisions -match 'Other: 300 seconds; -Yes' -and $decisions.Contains('Overall note: -Repository:C:\elsewhere "quoted" & done')) "answer-task.ps1 did not deliver the answer verbatim:`n$decisions"
    $task = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId 'inbox-task'
    Assert-ConsoleInbox ($task.status -ceq 'queued' -and $summary.taskStatus -ceq 'queued') "the task did not resume: $($task.status)"
    $events = @(Read-FactoryEvents -ProjectData (Split-Path -Parent $context.statePath) | Where-Object { [string]$_.type -like 'question*' })
    Assert-ConsoleInbox (@($events | Where-Object { $_.type -ceq 'question-record.answered' -and $_.actor -ceq 'operator' }).Count -eq 1) "unexpected events: $(@($events.type) -join ',')"

    # A reject reason that starts with a dash, sent as the console sends it (sources.js
    # decideTask: one leading space), reaches reject-task.ps1 as the reason.
    $pwsh = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })
    foreach ($case in @(@('reject-dash', '-Yes'), @('reject-en-dash', "$([char]0x2013)Repository:C:\elsewhere"))) {
        $output = & $pwsh -NoLogo -NoProfile -NonInteractive -File (Join-Path $PluginRoot 'factory.ps1') reject "-Target:$($case[0])" -Keep " $($case[1])" "-Repository:$repository" 2>&1
        Assert-ConsoleInbox ($LASTEXITCODE -eq 0) "reject with reason '$($case[1])' failed:`n$($output -join "`n")"
        $rejected = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $case[0]
        Assert-ConsoleInbox ($rejected.status -ceq 'rejected' -and $rejected.rejectionReason -ceq $case[1]) "the reason did not arrive verbatim: '$($rejected.rejectionReason)'"
    }

    Write-Host 'Console inbox tests passed (endpoint answer through factory question answer and answer-task.ps1, record closed, task resumed, reject reasons that start with a dash).'
} finally {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    Remove-Item -LiteralPath $fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
}
