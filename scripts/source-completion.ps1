#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$Repository,
    [ValidateSet('list','confirm','reports','report','asana-reports')][string]$Action='list',
    [string]$TaskId='', [string]$File='',
    [ValidateSet('on','off')][string]$Mode
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
$context=& (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository | ConvertFrom-Json -DateKind String
$config=Read-FactoryJson $context.configPath
if ($Action -eq 'asana-reports') {
    $declined = @()
    if ($Mode) {
        . (Join-Path $PSScriptRoot 'attention-state.ps1')
        $mutex = Enter-FactoryMutex $context.projectKey
        try {
            $config = Read-FactoryJson $context.configPath
            $state = Read-FactoryJson $context.statePath
            $enabled = $Mode -eq 'on'
            $wasEnabled = Test-FactoryAsanaProductionReportsEnabled $config
            # Disable before sweeping. When turning back on, retire releases
            # from the disabled period before exposing any new reports.
            if (-not $enabled -and $wasEnabled) {
                Set-FactoryProperty $config.asana 'postProductionReports' $false
                Write-FactoryJsonAtomic $context.configPath $config
            }
            if (-not $enabled -or -not $wasEnabled) {
                $declined = @(Close-FactoryAsanaProductionReports $state $config)
                if ($declined.Count) { Write-FactoryJsonAtomic $context.statePath $state }
            }
            if ($enabled -and -not $wasEnabled) {
                Set-FactoryProperty $config.asana 'postProductionReports' $true
                Write-FactoryJsonAtomic $context.configPath $config
            }
        } finally { Exit-FactoryMutex $mutex }
        $null = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    }
    [pscustomobject]@{
        projectKey = $context.projectKey
        enabled = Test-FactoryAsanaProductionReportsEnabled $config
        declined = $declined
    } | ConvertTo-Json -Depth 4
    return
}
if($Action -eq 'list'){
    $state=Read-FactoryJson $context.statePath
    if([bool]$state.paused){return}
    @($state.tasks | ForEach-Object { Get-FactoryPendingSourceCompletion $_ $config } | Where-Object {$null -ne $_}) | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    return
}
if($Action -eq 'reports'){
    $state=Read-FactoryJson $context.statePath
    if([bool]$state.paused){return}
    ConvertTo-Json -InputObject @($state.tasks | ForEach-Object { Get-FactoryPendingProductionReport $_ $config } | Where-Object {$null -ne $_}) -EscapeHandling EscapeHtml -Depth 10
    return
}
if($Action -eq 'report'){
    if(-not $TaskId -or -not $File){throw 'Use: factory source report TASK_ID --file TICKET_RECEIPT'}
    $receipt=Read-FactoryJson ([IO.Path]::GetFullPath($File))
    $mutex=Enter-FactoryMutex ([string]$context.projectKey)
    try{
        $config=Read-FactoryJson $context.configPath
        $state=Read-FactoryJson $context.statePath
        if([bool]$state.paused){throw 'Factory is paused; the production report is deferred.'}
        $task=Get-FactoryTask -State $state -TaskId $TaskId
        $fingerprint=[string](Get-FactoryNestedValue $receipt 'fingerprint')
        $previous=Get-FactoryNestedValue $task 'productionReport'
        if($null -ne $previous -and [string]$previous.fingerprint -ceq $fingerprint){
            if((Get-FactoryNestedValue $previous 'status') -eq 'declined'){throw 'This production report was declined by the operator.'}
            @{taskId=$TaskId;alreadyConfirmed=$true}|ConvertTo-Json -EscapeHandling EscapeHtml;return
        }
        $pending=Get-FactoryPendingProductionReport $task $config
        if($null -eq $pending -or $fingerprint -cne [string]$pending.fingerprint){throw 'The production report is absent or its task, commit or publication evidence changed.'}
        $url=([string](Get-FactoryNestedValue $receipt 'url')).Trim().TrimEnd('/')
        if(-not $url.Equals($pending.ticket.TrimEnd('/'),[StringComparison]::OrdinalIgnoreCase)){throw 'The receipt names a different ticket.'}
        $text=[string](Get-FactoryNestedValue $receipt 'observedText')
        if(-not $text.Contains($pending.marker) -or $text.Length -gt 16000){throw 'The receipt requires the freshly observed ticket comment containing the report marker.'}
        Set-FactoryProperty $task 'productionReport' ([pscustomobject]@{fingerprint=$pending.fingerprint;marker=$pending.marker;ticket=$pending.ticket;reportedAt=Get-FactoryUtcTimestamp;report=$pending})
        Write-FactoryJsonAtomic $context.statePath $state
        @{taskId=$TaskId;confirmed=$true}|ConvertTo-Json -EscapeHandling EscapeHtml
    }finally{Exit-FactoryMutex $mutex}
    return
}
if(-not $TaskId -or -not $File){throw 'Use: factory source confirm TASK_ID --file BROWSER_RECEIPT'}
$receipt=Read-FactoryJson ([IO.Path]::GetFullPath($File))
$mutex=Enter-FactoryMutex ([string]$context.projectKey)
try{
    $state=Read-FactoryJson $context.statePath
    if([bool]$state.paused){throw 'Factory is paused; source completion is deferred.'}
    $task=Get-FactoryTask -State $state -TaskId $TaskId
    $previous=Get-FactoryNestedValue $task 'sourceCompletion'
    if([string]$task.status -eq 'done' -and $null -ne $previous -and [string]$previous.fingerprint -ceq [string](Get-FactoryNestedValue $receipt 'fingerprint') -and [string]$previous.commit -ceq [string]$task.commit -and [int]$previous.attempts -eq [int]$task.attempts -and [string]$previous.runId -ceq [string](Get-FactoryNestedValue $task 'runId')){
        @{taskId=$TaskId;alreadyConfirmed=$true}|ConvertTo-Json -EscapeHandling EscapeHtml;return
    }
    $pending=Get-FactoryPendingSourceCompletion $task $config
    if($null -eq $pending -or [string](Get-FactoryNestedValue $receipt 'fingerprint') -cne [string]$pending.fingerprint){throw 'Source completion is absent or its task/run/commit evidence changed.'}
    $observed=Resolve-FactoryAsanaTaskUrl -Url ([string](Get-FactoryNestedValue $receipt 'url'))
    if([string]$observed.taskId -cne $TaskId){throw 'Observed Asana task differs from the native source.'}
    $completed=Get-FactoryNestedValue $receipt 'completed'
    $text=[string](Get-FactoryNestedValue $receipt 'observedText')
    if($completed -isnot [bool] -or -not $completed -or -not $text.Trim() -or $text.Length -gt 16000){throw 'Receipt requires freshly observed completed=true and browser evidence.'}
    Set-FactoryProperty $task 'sourceCompletion' ([pscustomobject]@{adapter='asana';taskId=$TaskId;fingerprint=$pending.fingerprint;commit=$pending.commit;attempts=$pending.attempts;runId=$pending.runId;url=[string]$observed.canonicalUrl;observedText=$text;completedAt=Get-FactoryUtcTimestamp;actor="factory:$($context.projectKey)"})
    Set-FactoryProperty $task 'asanaSyncedState' 'Done'
    Write-FactoryJsonAtomic $context.statePath $state
    @{taskId=$TaskId;confirmed=$true}|ConvertTo-Json -EscapeHandling EscapeHtml
}finally{Exit-FactoryMutex $mutex}
