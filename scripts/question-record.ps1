#requires -Version 7.6
# PowerShell entry point for question records: docs/dev/FACTORY-QUESTION-RECORDS.md.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [ValidateSet('list', 'publish', 'answer', 'withdraw')][string]$Action = 'list',
    [string]$RecordId = '',
    # publish: a JSON document { taskId, source, context, questions: [{ key, text, proposedAnswer }] }
    [string]$File = '',
    [string]$TaskId = '', [string]$Source = '', [string]$QuestionContext = '', [string]$QuestionsJson = '',
    # answer: --qN yes|no|other:TEXT and --note TEXT tokens
    [string[]]$Answer = @(),
    [string]$Reason = '',
    [switch]$All, [switch]$Json,
    [string]$ClaudeCommand = '', [string]$CodexCommand = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
. (Join-Path $PSScriptRoot 'factory-questions.ps1')

if ($Action -eq 'list') {
    # Read-only: resolve paths without initializing the project.
    $context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository | ConvertFrom-FactoryProjectContextOutput
    $records = @(Get-FactoryQuestionRecordList -ProjectData ([string]$context.projectData) -All:$All)
    if ($Json) {
        [ordered]@{ schemaVersion = 1; projectId = [string]$context.projectKey; generatedAt = Get-FactoryUtcTimestamp; records = $records } |
            ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
        return
    }
    if (-not $records.Count) { Write-Output $(if ($All) { 'No question records.' } else { 'No open question records.' }); return }
    foreach ($record in $records) {
        Write-Output "$($record.id)  task $($record.taskId)  attempt $($record.attempt)  $($record.source)  $($record.status)"
        if ([string]$record.context) { Write-Output "  Context: $($record.context)" }
        foreach ($question in @($record.questions)) {
            Write-Output "  $($question.number). $($question.text)"
            Write-Output "     Proposed: $($question.proposedAnswer)$(if ($question.PSObject.Properties['answeredBefore']) { " (answered before in attempt $($question.previousAnswer.attempt))" })"
        }
        if ($record.answerable) {
            Write-Output "  factory question answer $($record.id) $(@($record.questions | ForEach-Object { "--q$($_.number) yes" }) -join ' ') [--note `"...`"]"
        } elseif ([string]$record.status -ceq 'open') { Write-Output "  Not answerable: $($record.blocker)" }
    }
    return
}
$context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository -Initialize | ConvertFrom-FactoryProjectContextOutput
if ($Action -eq 'publish') {
    $document = if ($File) {
        if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw "Question record file not found: $File" }
        Read-FactoryJson -Path ([IO.Path]::GetFullPath($File))
    } else { [pscustomobject]@{ taskId = $TaskId; source = $Source; context = $QuestionContext; questions = $(if ($QuestionsJson) { $QuestionsJson | ConvertFrom-Json -DateKind String } else { @() }) } }
    # External input never names the native question or a ROCK escalation, and its source is
    # orchestrator or, from a worker shell, worker: coordinator records come only from ROCK.
    $source = if ($env:CLAUDE_FACTORY_TASK_ID) { 'worker' } else { [string](Get-FactoryNestedValue $document 'source' '') }
    if (-not $source) { $source = 'orchestrator' }
    if ($source -cnotin @('orchestrator', 'worker')) { throw "factory question publish takes source orchestrator or worker, not '$source'." }
    $taskId = [string](Get-FactoryNestedValue $document 'taskId' '')
    # A worker publishes questions only for its own task.
    if ($env:CLAUDE_FACTORY_TASK_ID -and $taskId -cne [string]$env:CLAUDE_FACTORY_TASK_ID) {
        throw "A worker session (task $($env:CLAUDE_FACTORY_TASK_ID)) publishes question records only for its own task, not '$taskId'."
    }
    $questions = @(@((Get-FactoryNestedValue $document 'questions' @())) | ForEach-Object {
        [pscustomobject]@{ key = [string](Get-FactoryNestedValue $_ 'key' ''); text = [string](Get-FactoryNestedValue $_ 'text' ''); proposedAnswer = [string](Get-FactoryNestedValue $_ 'proposedAnswer' '') }
    })
    $result = Publish-FactoryQuestionRecord -Context $context -TaskId $taskId -Source $source `
        -QuestionContext ([string](Get-FactoryNestedValue $document 'context' '')) -Questions $questions
} elseif ($Action -eq 'answer') {
    if (-not $RecordId) { throw 'Use: factory question answer RECORD_ID --q1 yes|no|other:TEXT [--note TEXT]' }
    $result = Invoke-FactoryQuestionAnswer -Context $context -RecordId $RecordId -Tokens $Answer -ClaudeCommand $ClaudeCommand -CodexCommand $CodexCommand
} else {
    if (-not $RecordId -or -not $Reason.Trim()) { throw 'Use: factory question withdraw RECORD_ID --reason TEXT' }
    $record = Close-FactoryQuestionRecord -Context $context -RecordId $RecordId -Reason $Reason
    $result = [pscustomobject]@{ recordId = $RecordId; status = [string]$record.status }
}
$result | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
