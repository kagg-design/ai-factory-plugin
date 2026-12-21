#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Repository,[ValidateSet('configure','report','list','status','run','retry','review','resolve','supersede','reject','acknowledge')][string]$Action='list',[string]$File='',[string]$Id='',[string]$Key='')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'factory-incidents.ps1')
$context=& (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository|ConvertFrom-Json -DateKind String
if ($Action -notin @('list','status','acknowledge') -and (Test-Path -LiteralPath $context.configPath)) {
    Assert-FactoryProviderAllowed (Read-FactoryJson $context.configPath) 'codex' 'incident handoff'
}
$incidentHome=Get-FactoryIncidentRuntimeHome $context
$paths=Get-FactoryIncidentPaths $incidentHome
if($Action -eq 'configure'){
    if(-not $File){throw 'Incident configure requires a reviewed policy file.'}
    Set-FactoryIncidentPolicy $context $File|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    return
}
if($Action -eq 'report'){
    if(-not $File){throw 'Incident report requires a structured evidence file.'}
    Add-FactoryIncident $context (Read-FactoryJson ([IO.Path]::GetFullPath($File)))|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    Start-FactoryIncidentService $incidentHome
    return
}
if($Action -eq 'acknowledge'){
    if(-not $Key){throw 'Use: factory incident acknowledge "ALERT_KEY"'}
    Confirm-FactoryIncidentNotification $incidentHome $Key|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    return
}
if($Id -and $Id -cnotmatch '^[a-f0-9]{64}$'){throw 'Incident ID must be an exact SHA-256 identity.'}
if($Action -eq 'review'){
    if(-not $Id -or -not $File){throw 'Use: factory incident review ID --file REVIEW_RECEIPT'}
    Submit-FactoryIncidentReview $context $Id $File|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    return
}
if($Action -eq 'reject'){
    if(-not $Id -or -not $File){throw 'Use: factory incident reject ID --file REJECTION_RECEIPT'}
    Reject-FactoryIncident $context $Id $File|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    return
}
if($Action -eq 'resolve'){
    if(-not $Id -or -not $File){throw 'Use: factory incident resolve ID --file INSTALLED_RECEIPT'}
    Resolve-FactoryIncident $context $Id $File|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    return
}
if($Action -eq 'supersede'){
    if(-not $Id -or -not $File){throw 'Use: factory incident supersede ID --file MIGRATION_RECEIPT'}
    Resolve-FactorySupersededIncident $context $Id $File|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    return
}
if($Action -eq 'retry'){
    if(-not $Id){throw 'Incident retry requires an exact ID.'}
    $policy=Get-FactoryIncidentPolicy $incidentHome
    if($null -eq $policy){throw 'Incident handoff is disabled.'}
    $checkoutRetry=$null
    $mutex=Enter-FactoryMutex $paths.mutex
    try{
        $path=Join-Path $paths.queue "$Id.json";$item=Read-FactoryJson $path
        if([int]$item.attempts -ge [int]$policy.maxAttempts){throw 'Incident retry budget exhausted.'}
        if($item.status -eq 'needs-human' -and (Test-FactoryIncidentCheckoutFailure $item)){
            $checkoutRetry=$item
        }else{
            if($item.status -eq 'needs-human' -and (Get-FactoryNestedValue (Get-FactoryNestedValue $item 'installation') 'stalePath')){
                Reset-FactoryIncidentForNewBase $item $policy
            }elseif($item.status -notin @('failed','interrupted')){
                throw 'Retry requires a failed or interrupted repair, an initial checkout failure or a stale base.'
            }
            $item.status='queued';Write-FactoryJsonAtomic $path $item
        }
    }finally{Exit-FactoryMutex $mutex}
    if($checkoutRetry){
        # Installation locks the installer before the queue. Never invert that order
        # or expose a ready-for-review record between the two acquisitions.
        Install-FactoryIncidentCandidate $incidentHome $Id -CheckoutRetry $checkoutRetry | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
        return
    }
    Start-FactoryIncidentService $incidentHome
    return
}
if($Action -eq 'run'){Invoke-FactoryIncidentRepair $incidentHome $Id|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20;return}
$policy=Get-FactoryIncidentPolicy $incidentHome
[pscustomobject]@{enabled=($null -ne $policy);autoPush=[bool](Get-FactoryNestedValue $policy 'autoPush' $false);policyPath=$paths.policy;incidents=@(Get-FactoryIncidents $incidentHome|Where-Object {-not $Id -or $_.id -ceq $Id})}|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 25
