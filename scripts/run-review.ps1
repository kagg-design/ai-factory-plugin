#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Repository,
    [Parameter(Mandatory)][string]$TaskId,
    [ValidateRange(0,1)][int]$Automatic = 0,
    [ValidateRange(0,1)][int]$DeferPr = 0,
    [string]$ClaudeCommand = 'claude',
    [string]$CodexCommand = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
. (Join-Path $PSScriptRoot 'reviewer.ps1')
$context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository -Initialize | ConvertFrom-Json -DateKind String
$lockKey = "$($context.projectKey)-review-$(Get-FactoryTextSha256 $TaskId)"
$owner = Enter-FactoryMutex -ProjectKey $lockKey -TimeoutMilliseconds 100
try {
    $config = Read-FactoryJson $context.configPath
    $state = Read-FactoryJson $context.statePath
    $task = Get-FactoryTask $state $TaskId
    $snapshot = Get-FactoryReviewSnapshot $config $state $task
    $failure = 'Reviewer configuration or worker state changed. Check the reviewer and task before retrying.'
    $file = Join-Path $context.sessionsPath "review-$([Guid]::NewGuid().ToString('N')).json"
    try {
        $selected = Assert-FactoryReviewReady $context $config $state $task ([bool]$Automatic)
        $failure = 'Cannot assemble a complete, clean text diff. Check the base, worktree and file types.'
        $evidence = Get-FactoryReviewEvidence $context $config $task
        $currentConfig = Read-FactoryJson $context.configPath
        if ((Get-FactoryReviewSnapshot $currentConfig $state $task) -cne $snapshot) {
            throw 'The review configuration changed during evidence collection.'
        }
        if ($selected.runtime -eq 'claude') {
            try { $null = Get-FactoryClaudeExecutable $ClaudeCommand } catch { $failure = $_.Exception.Message; throw }
        }
        $failure = "The selected reviewer ($($selected.runtime)/$($selected.model)) failed. Check its credentials, access and availability."
        $text = Invoke-FactoryReviewerModel $config $selected $evidence.payload $ClaudeCommand $CodexCommand
        $failure = 'The reviewer did not return a valid decision for the checked commit.'
        $decision = ConvertFrom-FactoryReviewerDecision $text $task.commit $evidence.diffCheckPassed
        Write-FactoryJsonAtomic $file $decision
        $failure = 'Native review validation failed. Check the commit, base, publication policy and trusted test commands.'
        $result = & (Join-Path $PSScriptRoot 'record-review.ps1') -Repository $context.repositoryRoot -TaskId $TaskId -ReviewPath $file -ReviewerSnapshot $snapshot -ReviewerBase $evidence.baseCommit -Automatic $Automatic -DeferPr $DeferPr | ConvertFrom-Json -DateKind String
        $result | ConvertTo-Json -Depth 30 -EscapeHandling EscapeHtml
    } catch {
        # A provider failure is not a verdict. Do not retry every tick, route
        # the evidence elsewhere or let a stale request overwrite new work.
        if (-not $Automatic) { throw $failure }
        $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
        try {
            $fresh = Read-FactoryJson $context.statePath
            $current = Get-FactoryTask $fresh $TaskId
            if ($fresh.active -and -not $fresh.paused -and (Test-FactoryPendingReview $current) -and
                -not (Test-Path -LiteralPath (Join-Path $context.projectData 'scheduler.stop')) -and
                (Get-FactoryReviewSnapshot (Read-FactoryJson $context.configPath) $fresh $current) -ceq $snapshot) {
                $now = Get-FactoryUtcTimestamp
                Set-FactoryProperty $current 'reviewFailure' ([pscustomobject]@{ commit = $current.commit; message = $failure; at = $now })
                Set-FactoryProperty $current 'updatedAt' $now
                Set-FactoryProperty $fresh 'updatedAt' $now
                Write-FactoryJsonAtomic $context.statePath $fresh
            }
        } finally { Exit-FactoryMutex $mutex }
        @{taskId = $TaskId; commit = $task.commit; verdict = 'not-recorded'; error = $failure} | ConvertTo-Json
    } finally {
        if (Test-Path -LiteralPath $file -PathType Leaf) { Remove-Item -LiteralPath $file -Force }
    }
} finally { Exit-FactoryMutex $owner }
