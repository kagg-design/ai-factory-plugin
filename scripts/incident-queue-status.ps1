#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Repository,[string]$Id='')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'factory-incidents.ps1')

if($Id -and $Id -cnotmatch '^[a-f0-9]{64}$'){throw 'Incident ID must be an exact SHA-256 identity.'}
$context=& (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository|ConvertFrom-Json -DateKind String
$homePath=Get-FactoryIncidentRuntimeHome $context
$paths=Get-FactoryIncidentPaths $homePath
$policy=$null
$policyCheck='absent'
$policyError=''
if(Test-Path -LiteralPath $paths.policy){
    $policy=Read-FactoryJson $paths.policy
    try {
        $null=Get-FactoryIncidentPolicy $homePath -IncludeDisabled
        $policyCheck='valid'
    } catch {
        $policyCheck='invalid'
        # Status stays available while a checkout is temporarily unavailable.
        # Only known fixed messages cross the private runtime boundary.
        $policyError=if($_.Exception.Message -eq 'Repair source must be a canonical Git checkout.'){
            'Repair source must be a canonical Git checkout.'
        } else { 'Incident policy failed validation.' }
    }
}
$all=@(Get-FactoryIncidents $homePath)
$notifications=Get-FactoryIncidentNotificationState $homePath
$unacknowledged=@(Get-FactoryIncidentUnacknowledgedAlerts $homePath $notifications|Where-Object {-not $Id -or $_.id -ceq $Id})
$due=@(Get-FactoryIncidentDueAlerts $homePath $notifications|Where-Object {-not $Id -or $_.id -ceq $Id})
$sentRecords=@(Get-FactoryNestedValue $notifications 'sentAlerts' @())
$openQuestions=@(Get-FactoryNestedValue $notifications 'openQuestions' @())
$receipts=@(Get-FactoryNestedValue $notifications 'acknowledgements' @()|Where-Object {-not $Id -or ([string]$_.key).StartsWith($Id+'/',[StringComparison]::Ordinal)})
$alertStatus=@($unacknowledged|ForEach-Object {
    $alert=$_
    $record=@($sentRecords|Where-Object {$_.key -ceq $alert.key}|Select-Object -Last 1)
    [pscustomobject]@{key=$alert.key;id=$alert.id;kind=$alert.kind;sent=([bool]($record.Count -or $alert.key -cin @($notifications.deliveredKeys)));lastSentAt=$(if($record.Count){[string]$record[0].lastSentAt}else{''});reminderDue=($alert.key -cin @($due|ForEach-Object {$_.key}));awaitingChatChoice=([bool]@($openQuestions|Where-Object {$alert.key -cin @($_.keys)}).Count);acknowledgeCommand="factory incident acknowledge `"$($alert.key)`""}
})
$queued=@($all|Where-Object status -eq 'queued'|Sort-Object createdAt,id)
$uncertain=@($all|Where-Object { $_.status -eq 'interrupted' -or ($_.status -eq 'running' -and -not (Test-FactoryRecordedProcess $_.runner)) })
$serviceState='absent'
$lastError=''
if(Test-Path -LiteralPath $paths.service){
    $saved=Read-FactoryJson $paths.service
    $serviceState=if(Test-FactoryRecordedProcess $saved){'running'}else{'dead'}
    if($serviceState -eq 'dead'){
        $errorPath=Join-Path $paths.root 'service.stderr.log'
        if(Test-Path -LiteralPath $errorPath -PathType Leaf){
            try {
                $lastLine=@(Get-Content -LiteralPath $errorPath -Tail 20 -ErrorAction Stop|Where-Object {$_ -and $_.Trim()}|Select-Object -Last 1)
                if($lastLine.Count){
                    $lastError=if($lastLine[0].Trim() -ceq 'Repair source must be a canonical Git checkout.'){
                        'Repair source must be a canonical Git checkout.'
                    }else{'Runner exited with an error; inspect its retained private log.'}
                }
            } catch {
                $lastError='Runner log is temporarily unavailable.'
            }
        }
    }
}
$recoveryCommand=$null
if($queued.Count -and $serviceState -ne 'running' -and -not $uncertain.Count -and
    (-not $Id -or @($queued|Where-Object id -CEQ $Id).Count)){
    $target=if($Id){$Id}else{$queued[0].id}
    $recoveryCommand="factory incident run $target"
}
[pscustomobject]@{
    enabled=($null -ne $policy -and [bool]$policy.enabled)
    autoPush=($policyCheck -eq 'valid' -and [bool](Get-FactoryNestedValue $policy 'autoPush' $false))
    policyPath=$paths.policy
    repairAccount=if($null -ne $policy -and $policy.PSObject.Properties['businessCodexHome']){'business'}else{'inherited'}
    policyCheck=$policyCheck
    policyError=$policyError
    incidents=@($all|Where-Object {-not $Id -or $_.id -ceq $Id})
    notifications=[pscustomobject]@{enabled=[bool](Get-FactoryNestedValue $policy 'notifyInCodex' $false);threadId=[string](Get-FactoryNestedValue $notifications 'threadId' '');pendingCount=$due.Count;unacknowledgedCount=$unacknowledged.Count;unacknowledgedAlerts=$alertStatus;desktopBatchToken=[string](Get-FactoryNestedValue (Get-FactoryNestedValue $notifications 'desktopBatch') 'token' '');desktopBatchCount=@(Get-FactoryNestedValue (Get-FactoryNestedValue $notifications 'desktopBatch') 'keys' @()).Count;acknowledgedCount=$receipts.Count;acknowledgements=$receipts;retryAfter=[string](Get-FactoryNestedValue $notifications 'retryAfter' '');lastError=[string](Get-FactoryNestedValue $notifications 'lastError' '')}
    service=[pscustomobject]@{state=$serviceState;queuedCount=$queued.Count;lastError=$lastError;recoveryCommand=$recoveryCommand;blockedReason=$(if($uncertain.Count){'Interrupted repair requires explicit inspection/retry.'}else{''})}
}|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 25
