#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [Parameter(Mandatory = $true)][string]$Question,
    [Parameter(Mandatory = $true)][string]$QuestionContext,
    [Parameter(Mandatory = $true)][string]$Options,
    [ValidateSet('A', 'B')][string]$Default = 'A',
    [switch]$RequiresHuman,
    # Direct ROCK only: the answer the worker recommends, and a stable key for the question record.
    [string]$ProposedAnswer = '',
    [string]$QuestionKey = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
. (Join-Path $PSScriptRoot 'asana-common.ps1')
# Only a worker asks; its ROCK service and launcher children pin their own actor.
Set-FactoryEventActor -Actor worker -ScriptOnly
if ($TaskId -notmatch '^\d+$') { throw 'Asana question requires a numeric task GID.' }
$context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository | ConvertFrom-Json -DateKind String
$config = Read-FactoryJson -Path $context.configPath
$state = Read-FactoryJson -Path $context.statePath
$task = Get-FactoryTask -State $state -TaskId $TaskId
if (-not [bool](Get-FactoryNestedValue -Target $task -Name 'asanaMode' -Default $false) -and -not [string](Get-FactoryNestedValue $task 'rockId')) {
    throw "Task '$TaskId' is not in Asana mode."
}
if ([string]$task.status -notin @('running', 'awaiting-input', 'planning')) {
    throw "Task '$TaskId' cannot ask an Asana question from '$($task.status)'."
}
. (Join-Path $PSScriptRoot 'rock-common.ps1')
$rock = Get-FactoryRockConfiguration -Config $config
$owner = if ($null -ne $rock) { Get-FactoryRockOwner $rock $TaskId ([string]$context.repositoryRoot) } else { $null }
if ($null -eq $owner -and [string](Get-FactoryNestedValue $task 'rockId')) { throw 'Direct ROCK configuration is unavailable for this task; restore its binding before continuing.' }
if ($null -ne $owner) {
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
    try {
        $state = Read-FactoryJson -Path $context.statePath
        $task = Get-FactoryTask -State $state -TaskId $TaskId
        if ([string]$task.status -notin @('running', 'awaiting-input', 'planning')) { throw 'Task changed while preparing its ROCK question.' }
        $pending = Get-FactoryNestedValue $task 'asanaQuestion'
        $alreadySaved = $false
        $questionText = "$Question`nContext: $QuestionContext`nOptions: $Options`nSuggested default: $Default"
        if ($null -ne $pending) {
            if ([string](Get-FactoryNestedValue $pending 'channel') -eq 'rock' -and [int]$pending.attempt -eq [int]$task.attempts -and [string]$pending.text -ceq $questionText -and [bool]$pending.requiresHuman -eq [bool]$RequiresHuman) {
                $alreadySaved = $true
            } else { throw 'A different question is already pending for this task.' }
        } else {
            $questionRecord = [pscustomobject]@{ channel = 'rock'; rockId = [string]$owner.epicGid; storyGid = "rock:$([Guid]::NewGuid().ToString('N'))"; attempt = [int]$task.attempts; askedAt = Get-FactoryUtcTimestamp; text = $questionText; requiresHuman = [bool]$RequiresHuman; fallbackStartedAt = $null }
            Set-FactoryProperty $task 'asanaQuestion' $questionRecord
            Set-FactoryProperty $task 'rockId' ([string]$owner.epicGid)
            Set-FactoryProperty $task 'asanaMode' $false
            Write-FactoryJsonAtomic -Path $context.statePath -Value $state
        }
    } finally { Exit-FactoryMutex -Mutex $mutex }
    # The operator inbox keeps the question as a structured record; ROCK delivery does not depend on it.
    try {
        . (Join-Path $PSScriptRoot 'factory-questions.ps1')
        $proposal = if ($ProposedAnswer.Trim()) { $ProposedAnswer.Trim() } else { "Option $Default, the default if no answer. Options: $Options" }
        $null = Publish-FactoryQuestionRecord -Context $context -TaskId $TaskId -Source worker -Actor worker `
            -QuestionContext (Limit-FactoryQuestionText $QuestionContext) -Questions @([pscustomobject]@{
                key = (Limit-FactoryQuestionText $QuestionKey); text = (Limit-FactoryQuestionText $Question); proposedAnswer = (Limit-FactoryQuestionText $proposal) })
    } catch { Write-Warning "The ROCK question is saved, but its question record was not: $($_.Exception.Message)" }
    if ($alreadySaved) {
        Write-Output 'The same ROCK question is already saved. Emit a blocked FACTORY_RESULT and stop.'
        return
    }
    # The scheduler republishes this from task state if this process is interrupted.
    Sync-FactoryRockTaskEvents -Context $context -Config $config -State $state
    Start-FactoryRockService -Context $context -Config $config
    Write-Output 'Question saved in ROCK memory. Emit a blocked FACTORY_RESULT and stop; Factory delivers the answer directly.'
    return
}
$remote = Get-FactoryAsanaTask -Config $config -Gid $TaskId
if ((Get-FactoryAsanaField -Task $remote -Gid ([string]$config.asana.fields.factory)) -ne [string]$config.asana.fields.taken) {
    throw "Asana task '$TaskId' is not Taken."
}
$message = "QUESTION (factory):`n1. $Question`n   Context: $QuestionContext`n   Options: $Options`n   Default if no answer: $Default"
$story = Add-FactoryAsanaComment -Config $config -Gid $TaskId -Text $message
Set-FactoryAsanaField -Config $config -Gid $TaskId -Field ([string]$config.asana.fields.factory) -Value ([string]$config.asana.fields.question)
Write-FactoryAsanaTransition -Context $context -Gid $TaskId -From 'Taken' -To 'Question' -WorkerId $TaskId

$mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
try {
    $state = Read-FactoryJson -Path $context.statePath
    $task = Get-FactoryTask -State $state -TaskId $TaskId
    Set-FactoryProperty -Target $task -Name 'asanaState' -Value 'Question'
    Set-FactoryProperty -Target $task -Name 'asanaQuestion' -Value ([pscustomobject][ordered]@{
        storyGid = [string]$story.gid
        askedAt = if ($story.created_at) { (ConvertTo-FactoryUtcDateTime -Value $story.created_at).ToString('o') } else { Get-FactoryUtcTimestamp }
        text = $message
        fallbackStartedAt = $null
    })
    Set-FactoryProperty -Target $task -Name 'updatedAt' -Value (Get-FactoryUtcTimestamp)
    Write-FactoryJsonAtomic -Path $context.statePath -Value $state
} finally { Exit-FactoryMutex -Mutex $mutex }

try { Start-FactoryRockCycle -Config $config -Reason 'Question' -Gid $TaskId }
catch { Write-Warning "Question was posted, but rock wake-up failed: $($_.Exception.Message)" }
Write-Output "Question posted for $TaskId. Emit a blocked FACTORY_RESULT and stop until Asana returns to Taken."
