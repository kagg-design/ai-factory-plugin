#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$PluginRoot)
$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/factory-incidents.ps1')
. (Join-Path $PluginRoot 'scripts/attention-state.ps1')
function Assert-Loop {param([bool]$Value,[string]$Message) if(-not $Value){throw $Message}}
function Assert-LoopThrows {param([scriptblock]$Code,[string]$Pattern) $message='';try{& $Code|Out-Null}catch{$message=$_.Exception.Message};Assert-Loop ($message -match $Pattern) "Expected $Pattern; got $message"}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('factory-incident-loop-'+[Guid]::NewGuid().ToString('N'))
$oldHome=$env:CLAUDE_FACTORY_HOME
try{
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'runtime'
    $source=Join-Path $fixture 'source';$null=New-Item -ItemType Directory -Path $source -Force
    & git -C $source init --quiet
    & git -C $source branch -m main
    & git -C $source config user.name HumanFixture
    & git -C $source config user.email human@example.invalid
    $null=New-Item -ItemType Directory -Path (Join-Path $source 'scripts'),(Join-Path $source 'tests'),(Join-Path $source 'docs/tasks') -Force
    Write-FactoryJsonAtomic (Join-Path $source 'MANIFEST.json') @{name='ai-factory-plugin'}
    [IO.File]::WriteAllText((Join-Path $source 'factory.ps1'),'# Fixture')
    [IO.File]::WriteAllText((Join-Path $source 'start-factory.ps1'),'# Original launcher')
    [IO.File]::WriteAllText((Join-Path $source 'scripts/value.ps1'),"function Get-FixtureValue { 'broken' }")
    [IO.File]::WriteAllText((Join-Path $source 'tests/value.tests.ps1'),"param([string]`$PluginRoot)`n. (Join-Path `$PluginRoot 'scripts/value.ps1')`nif((Get-FixtureValue) -cne 'fixed'){throw 'Regression failed.'}")
    [IO.File]::WriteAllText((Join-Path $source 'docs/tasks/TASK-loop.md'),'Repair the fixture value.')
    & git -C $source add .
    & git -C $source -c commit.gpgsign=false commit --quiet -m fixture
    Assert-Loop ($LASTEXITCODE -eq 0) 'Could not initialize source fixture.'
    $origins=@()
    foreach($name in @('one','two','stranger')){
        $repo=Join-Path $fixture $name;$null=New-Item -ItemType Directory -Path $repo -Force
        & git -C $repo init --quiet
        $origins+=& (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize|ConvertFrom-Json -DateKind String
    }
    $one=$origins[0];$two=$origins[1];$stranger=$origins[2]
    $policyPath=Join-Path $fixture 'policy.json'
    Write-FactoryJsonAtomic $policyPath @{version=1;enabled=$true;autoDispatch=$false;autoInstall=$true;sourceRepository=$source;codexCommand='unused';maxAttempts=2;timeoutSeconds=60;validationScripts=@('tests/value.tests.ps1')}
    $null=Set-FactoryIncidentPolicy $one $policyPath
    # Same checkout, independent task state and review identities, one owner.
    $peerHome=Join-Path $fixture 'other runtime'
    try {
        $env:CLAUDE_FACTORY_HOME=$peerHome
        $peer=& (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $one.repositoryRoot -Initialize|ConvertFrom-Json -DateKind String
    } finally { $env:CLAUDE_FACTORY_HOME=$one.runtimeHome }
    Assert-Loop ($peer.projectKey -eq $one.projectKey -and $peer.statePath -ne $one.statePath) 'Peer task state is not isolated.'
    $link=Join-Path $fixture 'link.json'
    Write-FactoryJsonAtomic $link @{version=1;sharedRuntimeHome=$one.runtimeHome}
    $route=Set-FactoryIncidentPolicy $peer $link
    Assert-Loop ($route.policyPath -eq (Get-FactoryIncidentPaths $one.runtimeHome).policy) 'Wrong shared policy.'
    Assert-LoopThrows {Set-FactoryIncidentPolicy $peer $policyPath} 'owning runtime'
    Assert-LoopThrows {Set-FactoryIncidentPolicy $one $link} 'different runtime'
    $report=[pscustomobject]@{version=1;component='attention';errorCode='event-loop-fixture';summary='Fixture remains broken';observed='Value is broken.';expected='Value is fixed.';reproduction='Run the native regression.';evidenceReferences=@();existingReport='docs/tasks/TASK-loop.md'}
    $incident=Add-FactoryIncident $one $report
    Assert-Loop (Add-FactoryIncident $two $report).duplicate 'Second origin did not attach.'
    Assert-Loop (Add-FactoryIncident $peer $report).duplicate 'Linked report did not deduplicate.'
    $snapshot=@(Get-FactoryIncidents $one.runtimeHome)[0]
    Assert-Loop (@($snapshot.projects).Count -eq 3 -and -not (Test-Path (Get-FactoryIncidentPaths $peerHome).queue)) 'Reports split the queue or lost an origin.'
    $peerConfig=Read-FactoryJson $peer.configPath
    $peerConfig.allowedProviders=@('claude')
    Write-FactoryJsonAtomic $peer.configPath $peerConfig
    Assert-Loop (-not (Test-FactoryIncidentCodexAllowed $one.runtimeHome $snapshot)) 'Dispatch ignored a linked origin provider restriction.'
    $peerConfig.allowedProviders=@('codex','claude')
    Write-FactoryJsonAtomic $peer.configPath $peerConfig
    $repair={param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/value.ps1'),"function Get-FixtureValue { 'fixed' }")
        [IO.File]::WriteAllText((Join-Path $request.worktree 'start-factory.ps1'),'# Repaired launcher')
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Value repaired.'}
    }
    $first=Invoke-FactoryIncidentRepair $one.runtimeHome $incident.id -RepairInvoker $repair
    Assert-Loop ($first.status -eq 'ready-for-review') "First candidate failed: $($first.error)"
    Assert-Loop (@($first.result.changedFiles) -ccontains 'start-factory.ps1') 'Launcher change did not reach independent review.'
    $record=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $incident.id)[0]
    Assert-Loop ($record.reviewRequest.attemptId -ceq $record.attemptId -and @($record.reviewRequest.origins).Count -eq 3) 'Durable review request is incomplete.'
    Assert-Loop (@((Read-FactoryJson $peer.attentionPath).events|Where-Object kind -eq 'factory-incident-review').Count -eq 1) 'No immediate review in linked runtime.'
    Assert-Loop (@(Get-FactoryIncidentAttentionEvents $one|Where-Object kind -eq 'factory-incident-review').Count -eq 1) 'Origin did not receive a review edge.'
    $receiptPath=Join-Path $fixture 'review.json'
    Write-FactoryJsonAtomic $receiptPath @{version=1;attemptId=$record.attemptId;patchHash=$record.result.patchHash;verdict='changes-required';summary='Cover the delayed completion path.';restartScope='none';restartReason=''}
    Assert-LoopThrows {Submit-FactoryIncidentReview $stranger $incident.id $receiptPath} 'Only a reporting'
    $negative=Submit-FactoryIncidentReview $one $incident.id $receiptPath
    Assert-Loop ($negative.status -eq 'queued' -and $negative.reworkRequested) 'Negative review did not queue bounded rework.'
    $second=Invoke-FactoryIncidentRepair $one.runtimeHome $incident.id -RepairInvoker $repair
    Assert-Loop ($second.status -eq 'ready-for-review' -and $second.result.patchHash -ceq $first.result.patchHash) 'Rework did not produce a candidate.'
    Assert-LoopThrows {Submit-FactoryIncidentReview $one $incident.id $receiptPath} 'stale'
    $current=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $incident.id)[0]
    Assert-Loop (@($current.reviewHistory).Count -eq 1 -and @($current.reworkFeedback).Count -eq 1 -and $current.attemptId -cne $record.attemptId) 'Rework lost history or reused an attempt identity.'
    Write-FactoryJsonAtomic $receiptPath @{version=1;attemptId=$current.attemptId;patchHash=$current.result.patchHash;verdict='approved';summary='Regression matches the reported failure.';restartScope='none';restartReason=''}
    $approved=Submit-FactoryIncidentReview $one $incident.id $receiptPath
    Assert-Loop ($approved.status -eq 'ready-for-review' -and -not $approved.installRequested) 'One origin approval installed before consensus.'
    Assert-Loop (Submit-FactoryIncidentReview $one $incident.id $receiptPath).alreadyReviewed 'Identical review is not idempotent.'
    Assert-Loop (@(Get-FactoryIncidentAttentionEvents $peer|Where-Object kind -eq 'factory-incident-review').Count -eq 1) 'Owner approval counted for an independent peer.'
    $peerApproval=Submit-FactoryIncidentReview $peer $incident.id $receiptPath
    Assert-Loop ($peerApproval.status -eq 'ready-for-review' -and -not $peerApproval.installRequested) 'Peer lost its independent approval.'
    Write-FactoryJsonAtomic $receiptPath @{version=1;attemptId=$current.attemptId;patchHash=$current.result.patchHash;verdict='approved';summary='Second origin confirms behavior.';restartScope='scheduler';restartReason='Scheduler loaded the old hook.'}
    $cli=Invoke-FactoryNativeProcess pwsh @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PluginRoot 'factory.ps1'),'incident','review',$incident.id,'--file',$receiptPath,'-Repository',$two.repositoryRoot) -TimeoutSeconds 120
    Assert-Loop ($cli.exitCode -eq 0) "Review CLI failed: $($cli.output)"
    $installed=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $incident.id)[0]
    Assert-Loop ($installed.status -eq 'resolved' -and $installed.result.installed -and $installed.completionNotice.restartScope -eq 'scheduler') "Approved candidate did not install: $($installed.error)"
    Assert-Loop ((Get-Content (Join-Path $source 'scripts/value.ps1') -Raw) -match "'fixed'") 'Factory main was not updated.'
    Assert-Loop ((Get-Content (Join-Path $source 'start-factory.ps1') -Raw) -match 'Repaired launcher') 'Approved launcher change was not installed.'
    $message=& git -C $source log -1 --format=%B
    Assert-Loop (@($message|Where-Object {$_ -ceq 'Co-authored-by: Codex <noreply@openai.com>'}).Count -eq 1) 'Installation commit attribution is missing or duplicated.'
    Assert-Loop (@(Get-FactoryIncidentAttentionEvents $two|Where-Object kind -eq 'factory-incident-installed').Count -eq 1) 'Origin missed installed/restart notice.'
    $alerts=@(Get-FactoryIncidentCodexAlerts $one.runtimeHome|Where-Object id -eq $incident.id)
    Assert-Loop ($alerts.Count -eq 1 -and $alerts[0].kind -eq 'restart' -and $alerts[0].key -match '/restart$') 'Restart alert was not selected exactly once.'
    $report.errorCode='bounded-rework-fixture'
    $bounded=Add-FactoryIncident $one $report
    $round=0
    for($i=0;$i -lt 2;$i++){
        $round++
        $result=Invoke-FactoryIncidentRepair $one.runtimeHome $bounded.id -RepairInvoker {
            param($request)
            [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/other.ps1'),"# review round $round")
            Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Candidate for bounded review.'}
        }
        Assert-Loop ($result.status -eq 'ready-for-review') "Bounded repair failed: $($result.error)"
        $current=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $bounded.id)[0]
        Write-FactoryJsonAtomic $receiptPath @{version=1;attemptId=$current.attemptId;patchHash=$current.result.patchHash;verdict='changes-required';summary='Still fails the originating behavior.';restartScope='none';restartReason=''}
        $null=Submit-FactoryIncidentReview $one $bounded.id $receiptPath
    }
    $exhausted=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $bounded.id)[0]
    Assert-Loop ($exhausted.status -eq 'needs-human' -and @($exhausted.reviewHistory).Count -eq 2) 'Repeated negative review did not stop at the attempt budget.'
    Assert-Loop (@(Get-FactoryIncidentCodexAlerts $one.runtimeHome|Where-Object {$_.id -eq $bounded.id -and $_.kind -eq 'critical'}).Count -eq 1) 'Exhausted rework did not produce one critical alert.'
    Assert-Loop ((Publish-FactoryIncidentCodexNotifications $one.runtimeHome).disabled) 'Codex alerts ignored disabled policy.'
    $reviewEdge=[pscustomobject]@{kind='factory-incident-review';key='review-fixture';revision=1}
    $retryState=[pscustomobject]@{activeKeys=@('review-fixture');events=@($reviewEdge);reviewRetry=[pscustomobject]@{key=(Get-FactoryTextSha256 'review-fixture');count=3;retryAfter=[DateTime]::UtcNow.AddSeconds(-1).ToString('o')}}
    Assert-Loop (@(Get-FactoryIncidentReviewRetryEvents $retryState).Count -eq 1) 'Unanswered review did not become eligible for bounded redelivery.'
    $report.errorCode='unanswered-origin-review'
    $report.PSObject.Properties.Remove('existingReport')
    $unanswered=Add-FactoryIncident $one $report
    $unansweredResult=Invoke-FactoryIncidentRepair $one.runtimeHome $unanswered.id -RepairInvoker {
        param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/unanswered.ps1'),'# Review delivery fixture')
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Awaiting origin review.'}
    }
    Assert-Loop ($unansweredResult.status -eq 'ready-for-review') "Unanswered review fixture failed: $($unansweredResult.error)"
    $unansweredRecord=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $unanswered.id)[0]
    $identity="$($unanswered.id)/$($unansweredRecord.attemptId)/$($unansweredRecord.result.patchHash)/$($one.projectKey)"
    Assert-Loop (Set-FactoryIncidentReviewDeliveryNeedsHuman $one $identity) 'Three unanswered Codex turns did not escalate the pending review.'
    Assert-Loop (-not (Set-FactoryIncidentReviewDeliveryNeedsHuman $one $identity)) 'Review delivery escalation was not idempotent.'
    Assert-Loop (@(Get-FactoryIncidentCodexAlerts $one.runtimeHome|Where-Object {$_.id -eq $unanswered.id -and $_.kind -eq 'critical'}).Count -eq 1) 'Unanswered review did not produce a critical alert.'
    $notifyPolicy=Read-FactoryJson $policyPath;$notifyPolicy|Add-Member -NotePropertyName notifyInCodex -NotePropertyValue $true
    Write-FactoryJsonAtomic $policyPath $notifyPolicy
    $null=Set-FactoryIncidentPolicy $one $policyPath
    $notificationState=Read-FactoryJson (Get-FactoryIncidentPaths $one.runtimeHome).notifications
    Assert-Loop (@($notificationState.deliveredKeys|Where-Object {$_ -ceq $alerts[0].key}).Count -eq 1) 'Enabling Codex notices replayed an old restart.'
    Assert-Loop (@($notificationState.deliveredKeys|Where-Object {$_ -match "$($bounded.id)/"}).Count -eq 0) 'Enabling Codex notices suppressed an unresolved critical incident.'
    Write-Output 'Factory incident event loop tests passed.'
}finally{$env:CLAUDE_FACTORY_HOME=$oldHome}
