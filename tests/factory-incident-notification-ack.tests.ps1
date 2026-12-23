#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$PluginRoot)
$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/factory-incidents.ps1')
function Assert-Notice {param([bool]$Condition,[string]$Message) if(-not $Condition){throw $Message}}

function New-NoticeReplyTurn {
    param([string]$Id,[string]$Text)
    [pscustomobject]@{id=$Id;items=@([pscustomobject]@{id="message-$Id";type='userMessage';content=@([pscustomobject]@{type='text';text=$Text})})}
}

# Verify the final message independently of temporary native question controls.
$formDirectory=Join-Path ([IO.Path]::GetTempPath()) ('factory-notice-form-'+[Guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $formDirectory
try{
    $renderer=Join-Path $PluginRoot 'scripts/new-factory-notice-form.ps1'
    $ref=& $renderer -BatchId 'abcdef123456' -Directory $formDirectory
    Assert-Notice ($ref -ceq (& $renderer -BatchId 'abcdef123456' -Directory $formDirectory)) 'Rendering the same notice was not idempotent.'
    $path=($ref.Replace('visualize','').Replace('','')|ConvertFrom-Json).path
    $html=[IO.File]::ReadAllText($path)
    Assert-Notice ($html.Contains('Уведомления Factory #abcdef123456 — ') -and $html.Contains('sendFollowUpMessage') -and -not $html.Contains('__BATCH__') -and ([regex]::Matches($html,'<button ').Count -eq 3)) 'The persistent form failed to bind its three controls to the exact batch.'
    $state=[pscustomobject]@{openQuestions=@();acknowledgements=@()}
    $native=[pscustomobject]@{id='native';type='agentMessage';questions=@([pscustomobject]@{title='Продолжать работу по этим уведомлениям?';options=@('Да','Нет','По форме')})}
    $original=[pscustomobject]@{id='first';items=@($native)}
    $other=[pscustomobject]@{id='second';items=@([pscustomobject]@{id='final';type='agentMessage';text=$ref})}
    Register-FactoryIncidentNotificationQuestion $state $original @('old-key')
    $wrong=$false
    try{Register-FactoryIncidentNotificationQuestion $state $other @('wrong-key') '000000000000'}catch{$wrong=$true}
    Assert-Notice $wrong 'An unrelated form was registered.'
    Register-FactoryIncidentNotificationQuestion $state $other @('new-key','another-key') 'abcdef123456'
    $noise=New-NoticeReplyTurn 'noise' 'Да, но только потом'
    $late=New-NoticeReplyTurn 'late' 'Да'
    $unknown=New-NoticeReplyTurn 'unknown' 'Уведомления Factory #000000000000 — Нет'
    Assert-Notice ((Sync-FactoryIncidentNotificationReplies $state @($original,$other,$noise,$late,$unknown)) -eq 0) 'An ambiguous or stale text reply was accepted.'
    $mention=New-NoticeReplyTurn 'mention' 'Да'
    $mention.items[0].content[0].type='mention'
    Assert-Notice ((Sync-FactoryIncidentNotificationReplies $state @($original,$other,$mention)) -eq 0) 'A non-text item acknowledged a notification.'
    $manual=New-NoticeReplyTurn 'manual' ' да. '
    Assert-Notice ((Sync-FactoryIncidentNotificationReplies $state @($original,$other,$manual)) -eq 2 -and $state.acknowledgements[0].source -ceq 'chat-text' -and $state.openQuestions[0].itemId -ceq 'native') 'A plain reply was not limited to the immediately preceding notification.'
    $state=[pscustomobject]@{openQuestions=@();acknowledgements=@()}
    $other.items=@($native,$other.items[0])
    Register-FactoryIncidentNotificationQuestion $state $other @('one') 'abcdef123456'
    $tagged=New-NoticeReplyTurn 'answer' 'Уведомления Factory #abcdef123456 — По форме'
    Assert-Notice ((Sync-FactoryIncidentNotificationReplies $state @($other,$noise,$tagged,$tagged)) -eq 1 -and $state.acknowledgements[0].source -ceq 'chat-form' -and $state.acknowledgements[0].answer -ceq 'По форме') 'A persistent form did not identify its original batch exactly once.'
    $identity=ConvertTo-Json -InputObject @('request_user_input_async','native',0) -Compress
    $json=ConvertTo-Json -InputObject @(@{questionItemId=$identity;answer='Нет'}) -Compress
    $click=(New-NoticeReplyTurn 'click' "<send_user_message_question_reply>$json</send_user_message_question_reply>").items[0]
    Register-FactoryIncidentNotificationQuestion $state $original @('same-turn')
    $original.items=@($click,$native)
    Assert-Notice ((Sync-FactoryIncidentNotificationReplies $state @($original)) -eq 0) 'A reply from before the question was accepted.'
    $original.items=@($native,$click)
    Assert-Notice ((Sync-FactoryIncidentNotificationReplies $state @($original)) -eq 1 -and $state.acknowledgements[-1].answer -ceq 'Нет') 'An immediate same-turn click was lost.'
    $plain=[pscustomobject]@{id='plain';items=@([pscustomobject]@{id='plain-final';type='agentMessage';text='Продолжать работу по этим уведомлениям? Ответьте «Да», «Нет» или «По форме».'})}
    Register-FactoryIncidentNotificationQuestion $state $plain @('fallback-only') '123456789abc'
    Assert-Notice ((Sync-FactoryIncidentNotificationReplies $state @($plain,$manual)) -eq 1 -and $state.acknowledgements[-1].key -ceq 'fallback-only') 'A missing renderer made an explicit text question impossible to answer.'
}finally{
    $formPath=Join-Path $formDirectory 'factory-notice-abcdef123456.html'
    if(Test-Path -LiteralPath $formPath){Remove-Item -LiteralPath $formPath}
    [IO.Directory]::Delete($formDirectory)
}

$machineProbe=[pscustomobject]@{drives=@(
    [pscustomobject]@{name='C:\';availableBytes=4GB;totalBytes=100GB},
    [pscustomobject]@{name='D:\';availableBytes=20GB;totalBytes=100GB}
);rebootRequired=$true}
$machineDay=[DateTime]::SpecifyKind([DateTime]::Parse('2026-11-09'),[DateTimeKind]::Utc)
$machineAlerts=@(Get-FactoryOperatorMachineAlerts 'C:\factory' $machineDay $machineProbe)
Assert-Notice ($machineAlerts.Count -eq 2 -and @($machineAlerts|Where-Object {$_.message -like '*C:\*'}).Count -eq 1 -and @($machineAlerts|Where-Object {$_.message -like '*D:\*'}).Count -eq 0) 'Machine alerts did not filter healthy disks.'
Assert-Notice (@($machineAlerts|Where-Object {$_.message -like '*Windows Update*'}).Count -eq 1) 'Windows restart requirement was not reported.'
Assert-Notice (@(Get-FactoryOperatorMachineAlerts 'C:\factory' $machineDay ([pscustomobject]@{drives=@();rebootRequired=$false})).Count -eq 0) 'Healthy machine created an operator alert.'
Assert-Notice ((@(Get-FactoryOperatorMachineAlerts 'C:\factory' $machineDay.AddDays(1) $machineProbe)[0].key) -cne $machineAlerts[0].key) 'A critical machine alert was suppressed across days.'

$projectFixture=Join-Path ([IO.Path]::GetTempPath()) ('factory-operator-project-'+[Guid]::NewGuid().ToString('N'))
try{
    $projectState=Join-Path $projectFixture 'projects/example/state.json'
    $state=[pscustomobject]@{active=$true;paused=$false;scheduler=[pscustomobject]@{status='running';pid=[int]::MaxValue;processStartTimeUtc='2026-11-09T00:00:00Z'};tasks=@()}
    $null=New-Item -ItemType Directory -Path (Split-Path -Parent $projectState) -Force
    [IO.File]::WriteAllText($projectState,($state|ConvertTo-Json -Depth 10))
    # A dot-named maintenance copy, such as a record being removed, never alerts.
    $hiddenState=Join-Path $projectFixture 'projects/.removing-example-20261201-000000-000/state.json'
    $null=New-Item -ItemType Directory -Path (Split-Path -Parent $hiddenState) -Force
    [IO.File]::WriteAllText($hiddenState,($state|ConvertTo-Json -Depth 10))
    $projectAlerts=@(Get-FactoryOperatorProjectAlerts $projectFixture)
    Assert-Notice ($projectAlerts.Count -eq 1 -and $projectAlerts[0].message -like 'Factory example:*') 'A dead scheduler recorded as running did not alert the operator, or a dot-named copy did.'
    $state.paused=$true;[IO.File]::WriteAllText($projectState,($state|ConvertTo-Json -Depth 10))
    Assert-Notice (@(Get-FactoryOperatorProjectAlerts $projectFixture).Count -eq 0) 'An intentionally paused Factory raised a scheduler alert.'
    $state.paused=$false;$state.scheduler.pid=$PID;$state.scheduler.processStartTimeUtc=(Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    [IO.File]::WriteAllText($projectState,($state|ConvertTo-Json -Depth 10))
    Assert-Notice (@(Get-FactoryOperatorProjectAlerts $projectFixture).Count -eq 0) 'A live scheduler raised a stopped-process alert.'
}finally{
    $absolute=[IO.Path]::GetFullPath($projectFixture)
    $prefix=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\factory-operator-project-'
    if($absolute.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)){Remove-Item -LiteralPath $absolute -Recurse -Force}
}

# Keep the protocol test deterministic; only incident state and CLI parsing use real files.
$script:requests=@{};$script:nextRequest=0;$script:chatCount=0;$script:chatExists=$false
$script:threadId='';$script:turns=@();$script:sentPrompts=@();$script:chatNames=@();$script:failNextRead=$false
$script:resumeCount=0;$script:resumeHasWriter=$false
$script:wrongThread=$false;$script:failReadAfterSend=$false
function Resolve-FactoryCodexCommand {param($ExplicitCommand) 'fake-codex'}
function Start-FactoryCodexSharedServer {param($CodexCommand,$RuntimeHome,[switch]$AllowExistingCommand) $script:allowedExistingCommand=[bool]$AllowExistingCommand;[pscustomobject]@{endpoint='fake';codexCommand='existing-codex'} }
function Start-FactoryCodexAppServerClient {param($CodexCommand,$WorkingDirectory,$Endpoint) $script:clientCodexCommand=$CodexCommand;[pscustomobject]@{} }
function Initialize-FactoryCodexAppServerClient {param($Client)}
function Stop-FactoryCodexAppServerClient {param($Client)}
function Get-FactoryCodexAppProjectId {param($Client,$RepositoryRoot) ''}
function Send-FactoryCodexAppServerRequest {
    param($Client,[string]$Method,$Params)
    $script:nextRequest++
    $id=[string]$script:nextRequest
    $script:requests[$id]=[pscustomobject]@{method=$Method;params=$Params}
    $id
}
function Receive-FactoryCodexAppServerResponse {
    param($Client,[string]$RequestId,$TimeoutSeconds)
    $request=$script:requests[$RequestId]
    switch($request.method){
        'thread/read' {
            if($script:failNextRead){$script:failNextRead=$false;throw 'Temporary transport failure.'}
            if(-not $script:chatExists -or $request.params.threadId -cne $script:threadId){throw 'Thread was deleted.'}
            if($script:wrongThread){return [pscustomobject]@{thread=[pscustomobject]@{id='another-chat';turns=@()}}}
            $history=@()
            if($request.params.includeTurns){$history=$script:turns}
            return [pscustomobject]@{thread=[pscustomobject]@{id=$script:threadId;turns=$history}}
        }
        'thread/resume' {
            $script:resumeCount++
            if($script:resumeHasWriter){throw 'thread already has an active writer'}
            return [pscustomobject]@{thread=[pscustomobject]@{id=$script:threadId}}
        }
        'thread/start' {
            $script:chatCount++;$script:chatExists=$true;$script:threadId="chat-$($script:chatCount)";$script:turns=@()
            return [pscustomobject]@{thread=[pscustomobject]@{id=$script:threadId}}
        }
        'thread/name/set' {$script:chatNames+= $request.params.name;return [pscustomobject]@{}}
        'turn/start' {
            if($script:failReadAfterSend){$script:failNextRead=$true}
            $turnId="turn-$($script:sentPrompts.Count+1)"
            $prompt=[string]$request.params.input[0].text
            $script:sentPrompts+= $prompt
            if($prompt -cnotmatch '-BatchId ([a-f0-9]{12}) '){throw 'Missing notification batch ID.'}
            $reference=& $renderer -BatchId $Matches[1] -Directory $fixture
            $script:turns+= [pscustomobject]@{id=$turnId;status='completed';items=@(
                [pscustomobject]@{type='userMessage';content=@([pscustomobject]@{text=$prompt})},
                [pscustomobject]@{id="call-$turnId";type='agentMessage';questions=@([pscustomobject]@{title='Продолжать работу по этим уведомлениям?';options=@('Да','Нет','По форме')})},
                [pscustomobject]@{id="final-$turnId";type='agentMessage';text="Ответьте в чате.`n`n$reference"}
            )}
            return [pscustomobject]@{turn=[pscustomobject]@{id=$turnId}}
        }
        default {throw "Unexpected app-server method: $($request.method)"}
    }
}

$fixture=Join-Path ([IO.Path]::GetTempPath()) ('factory-notice-ack-'+[Guid]::NewGuid().ToString('N'))
$priorHome=$env:CLAUDE_FACTORY_HOME
try{
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'runtime'
    $source=Join-Path $fixture 'source';$null=New-Item -ItemType Directory -Path $source -Force
    & git -C $source init --quiet
    [IO.File]::WriteAllText((Join-Path $source 'factory.ps1'),'# Fixture')
    $null=New-Item -ItemType Directory -Path (Join-Path $source 'tests') -Force
    [IO.File]::WriteAllText((Join-Path $source 'tests/fixture.tests.ps1'),'# Fixture')
    Write-FactoryJsonAtomic (Join-Path $source 'MANIFEST.json') @{name='ai-factory-plugin'}
    $paths=Get-FactoryIncidentPaths $env:CLAUDE_FACTORY_HOME
    Write-FactoryJsonAtomic $paths.policy @{version=1;enabled=$true;autoDispatch=$false;autoInstall=$false;notifyInCodex=$true;sourceRepository=$source;codexCommand='codex';maxAttempts=1;timeoutSeconds=60;validationScripts=@('tests/fixture.tests.ps1')}
    $id='a'*64;$attempt='b'*32;$key="$id/$attempt/needs-human"
    Write-FactoryJsonAtomic (Join-Path $paths.queue "$id.json") @{version=1;id=$id;status='needs-human';attemptId=$attempt;error='Operator action required.'}
    $initial=& (Join-Path $PluginRoot 'scripts/incident-queue-status.ps1') -Repository $source|ConvertFrom-Json -DateKind String
    Assert-Notice ($initial.notifications.unacknowledgedCount -eq 1 -and $initial.notifications.pendingCount -eq 1) 'Unsent alert was not visible in status.'
    $first=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($script:allowedExistingCommand -and $script:clientCodexCommand -ceq 'existing-codex') 'Notification client did not use the healthy shared server executable.'
    Assert-Notice ($first.sent -eq 1 -and $script:chatCount -eq 1 -and $script:sentPrompts.Count -eq 1) 'First alert did not create exactly one chat and turn.'
    Assert-Notice ($script:sentPrompts[0].Contains($key) -and $script:sentPrompts[0].Contains('request_user_input_async') -and $script:sentPrompts[0].Contains('это не реплика пользователя') -and -not $script:sentPrompts[0].Contains('factory incident acknowledge')) 'Codex prompt omitted the service origin or in-chat choices.'
    Assert-Notice ($script:sentPrompts[0] -cmatch 'new-factory-notice-form\.ps1 -BatchId [a-f0-9]{12}' -and $script:sentPrompts[0].Contains('в конце итогового ответа')) 'Prompt omitted the durable form or its placement.'
    Assert-Notice ($script:chatNames[0] -ceq 'Оператор фабрик и машины — требуется действие') 'Replacement chat used the old Factory-only title.'
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    Assert-Notice (@($saved.deliveredKeys).Count -eq 1 -and @($saved.openQuestions).Count -eq 1 -and @($saved.acknowledgements).Count -eq 0) 'Completed turn was confused with operator acknowledgement or omitted its question identity.'
    Assert-Notice (-not $saved.pendingBatchId -and $saved.openQuestions[0].batchId -cmatch '^[a-f0-9]{12}$' -and $script:sentPrompts[0].Contains($saved.openQuestions[0].batchId)) 'Final form and native question were not bound to the same delivery.'
    $status=& (Join-Path $PluginRoot 'scripts/incident-queue-status.ps1') -Repository $source|ConvertFrom-Json -DateKind String
    Assert-Notice ($status.notifications.unacknowledgedCount -eq 1 -and $status.notifications.pendingCount -eq 0 -and $status.notifications.unacknowledgedAlerts[0].sent) 'Sent alert disappeared from unacknowledged status.'
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($script:chatCount -eq 1 -and $script:sentPrompts.Count -eq 1) 'Unchanged scheduler tick duplicated the alert.'
    Assert-Notice (@(Get-FactoryIncidentDueAlerts $env:CLAUDE_FACTORY_HOME $saved ([DateTime]::UtcNow.AddHours(5))).Count -eq 0) 'Reminder occurred before six hours.'
    Assert-Notice (@(Get-FactoryIncidentDueAlerts $env:CLAUDE_FACTORY_HOME $saved ([DateTime]::UtcNow.AddHours(7))).Count -eq 1) 'Unacknowledged alert did not become due.'
    $saved.sentAlerts[0].lastSentAt=[DateTime]::UtcNow.AddHours(-7).ToString('o')
    Write-FactoryJsonAtomic $paths.notifications $saved
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($script:chatCount -eq 1 -and $script:sentPrompts.Count -eq 2) 'Reminder did not reuse the service chat.'
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    $saved.chatCheckedAt=[DateTime]::UtcNow.AddMinutes(-6).ToString('o')
    Write-FactoryJsonAtomic $paths.notifications $saved
    $beforeResume=$script:resumeCount
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($script:resumeCount -eq $beforeResume -and $script:sentPrompts.Count -eq 2) 'Read-only chat health check tried to acquire an active writer.'

    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    $beforeRecovery=$script:resumeCount
    $saved.sentAlerts=@();$saved.pendingTurnId='recovered-turn';$saved.pendingKeys=@($key)
    Write-FactoryJsonAtomic $paths.notifications $saved
    $script:turns+= [pscustomobject]@{id='recovered-turn';status='inProgress';items=@()}
    $working=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($working.inProgress -and $script:resumeCount -eq $beforeRecovery -and $script:sentPrompts.Count -eq 2) 'Pending delivery acquired another writer.'
    $script:turns[-1]=[pscustomobject]@{id='recovered-turn';status='completed';items=@([pscustomobject]@{id='call-recovered';type='agentMessage';questions=@([pscustomobject]@{title='Продолжать работу по этим уведомлениям Factory?';options=@('Да','Нет','По форме')})})}
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($script:sentPrompts.Count -eq 2 -and @(Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME).Count -eq 1) 'Restart recovery duplicated a completed pending turn.'
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($beforeRecovery -eq $script:resumeCount) 'Recovering a pending send resumed the chat before checking the receipt.'
    Assert-Notice (-not $saved.pendingTurnId -and $saved.sentAlerts[0].key -ceq $key) 'Restart recovery did not persist sent evidence.'

    $saved.chatCheckedAt=[DateTime]::UtcNow.AddMinutes(-6).ToString('o')
    Write-FactoryJsonAtomic $paths.notifications $saved
    $script:chatExists=$false
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($script:chatCount -eq 2 -and $script:sentPrompts.Count -eq 3 -and @($script:chatNames).Count -eq 2) 'Deleted chat was not replaced after the bounded health check.'
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    Assert-Notice (@($saved.openQuestions).Count -eq 1 -and $saved.openQuestions[0].itemId -ceq 'call-turn-3') 'Deleted chat retained an obsolete question or failed to offer a new choice.'

    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    $saved.chatCheckedAt=[DateTime]::UtcNow.AddMinutes(-6).ToString('o')
    Write-FactoryJsonAtomic $paths.notifications $saved
    $script:failNextRead=$true
    $temporary=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($temporary.error -and $script:chatCount -eq 2 -and $script:sentPrompts.Count -eq 3) 'Transient read failure created a duplicate service chat.'

    $script:wrongThread=$true
    $wrongChat=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME -ForceRetry
    $script:wrongThread=$false
    Assert-Notice ($wrongChat.error -match 'chat lookup' -and $script:chatCount -eq 2 -and $script:sentPrompts.Count -eq 3) 'A read of the wrong chat created a replacement or concealed the failed step.'

    $before=Read-FactoryJson (Join-Path $paths.queue "$id.json")
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    $questionId=[string]$saved.openQuestions[-1].itemId
    $spoofId=ConvertTo-Json -InputObject @('request_user_input_async','call-other',0) -Compress
    $spoof=ConvertTo-Json -InputObject @(@{questionItemId=$spoofId;question='Продолжать работу по этим уведомлениям Factory?';answer='Да'}) -Compress -Depth 5
    $script:turns+= [pscustomobject]@{id='spoof-reply';status='completed';items=@([pscustomobject]@{type='userMessage';content=@([pscustomobject]@{text="<send_user_message_question_reply>`n$spoof`n</send_user_message_question_reply>"})})}
    $saved.chatCheckedAt=[DateTime]::UtcNow.AddMinutes(-1).ToString('o')
    Write-FactoryJsonAtomic $paths.notifications $saved
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME -ForceRetry
    Assert-Notice (@(Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME).Count -eq 1) 'Spoofed question identity was accepted.'
    $replyId=ConvertTo-Json -InputObject @('request_user_input_async',$questionId,0) -Compress
    $reply=ConvertTo-Json -InputObject @(@{questionItemId=$replyId;question='Продолжать работу по этим уведомлениям Factory?';answer='Нет'}) -Compress -Depth 5
    $script:turns+= [pscustomobject]@{id='operator-reply';status='completed';items=@([pscustomobject]@{type='userMessage';content=@([pscustomobject]@{text="<send_user_message_question_reply>`n$reply`n</send_user_message_question_reply>"})})}
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    $saved.chatCheckedAt=[DateTime]::UtcNow.AddMinutes(-1).ToString('o')
    Write-FactoryJsonAtomic $paths.notifications $saved
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME -ForceRetry
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    Assert-Notice (@($saved.acknowledgements).Count -eq 1 -and $saved.acknowledgements[0].answer -ceq 'Нет' -and $saved.acknowledgements[0].questionItemId -ceq $questionId -and @($saved.openQuestions).Count -eq 0) 'Clicked chat choice was not recorded exactly once.'
    $again=& (Join-Path $PluginRoot 'factory.ps1') incident acknowledge $key -Repository $source|ConvertFrom-Json -DateKind String
    Assert-Notice ($again.alreadyAcknowledged -and $again.acknowledgedAt -ceq $saved.acknowledgements[0].acknowledgedAt) 'Exact-key acknowledgement was not durable and idempotent.'
    $after=Read-FactoryJson (Join-Path $paths.queue "$id.json")
    Assert-Notice ($before.status -ceq $after.status -and $before.attemptId -ceq $after.attemptId) 'Notice acknowledgement changed incident control state.'
    $status=& (Join-Path $PluginRoot 'scripts/incident-queue-status.ps1') -Repository $source|ConvertFrom-Json -DateKind String
    Assert-Notice ($status.notifications.unacknowledgedCount -eq 0 -and $status.notifications.acknowledgedCount -eq 1 -and $status.notifications.acknowledgements[0].key -ceq $key) 'Acknowledgement was not visible as an auditable receipt in status.'
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($script:sentPrompts.Count -eq 3) 'Acknowledged alert was reminded again.'

    $restartId='c'*64;$commit='d'*40;$restartKey="$restartId/$commit/restart"
    Write-FactoryJsonAtomic (Join-Path $paths.queue "$restartId.json") @{version=1;id=$restartId;status='resolved';completionNotice=@{restartScope='scheduler';restartReason='Loaded old code';installedCommit=$commit}}
    $legacy=Upgrade-FactoryIncidentNotificationState ([pscustomobject]@{version=1;deliveredKeys=@($restartKey)}) ([DateTime]::UtcNow)
    Assert-Notice (@(Get-FactoryIncidentUnacknowledgedAlerts $env:CLAUDE_FACTORY_HOME $legacy|Where-Object key -ceq $restartKey).Count -eq 1) 'Legacy delivered restart key was mistaken for an acknowledgement.'
    Assert-Notice (@(Get-FactoryIncidentDueAlerts $env:CLAUDE_FACTORY_HOME $legacy|Where-Object key -ceq $restartKey).Count -eq 1) 'Upgrade failed to offer a clickable choice for a text-only legacy notice.'
    Assert-Notice (@(Get-FactoryIncidentDueAlerts $env:CLAUDE_FACTORY_HOME $legacy ([DateTime]::UtcNow.AddHours(7))|Where-Object key -ceq $restartKey).Count -eq 1) 'Legacy restart notice never became eligible for a reminder.'
    Set-FactoryIncidentNotificationSent $legacy @($restartKey) ([DateTime]::UtcNow)
    Assert-Notice (@(Get-FactoryIncidentDueAlerts $env:CLAUDE_FACTORY_HOME $legacy ([DateTime]::UtcNow.AddHours(7))|Where-Object key -ceq $restartKey).Count -eq 0) 'Restart reminder repeated after seven hours.'
    Assert-Notice (@(Get-FactoryIncidentDueAlerts $env:CLAUDE_FACTORY_HOME $legacy ([DateTime]::UtcNow.AddHours(25))|Where-Object key -ceq $restartKey).Count -eq 1) 'Unacknowledged restart notice never became eligible after one day.'
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($script:sentPrompts.Count -eq 4 -and $script:sentPrompts[3].Contains($restartKey) -and $script:chatCount -eq 2) 'Restart notice was not sent in the persistent chat.'
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    $restartQuestion=[string]$saved.openQuestions[-1].itemId
    $restartReplyId=ConvertTo-Json -InputObject @('request_user_input_async',$restartQuestion,0) -Compress
    $restartReply=ConvertTo-Json -InputObject @(@{questionItemId=$restartReplyId;question='Продолжать работу по этим уведомлениям Factory?';answer='По форме'}) -Compress -Depth 5
    $script:turns+= [pscustomobject]@{id='restart-reply';status='completed';items=@([pscustomobject]@{type='userMessage';content=@([pscustomobject]@{text="<send_user_message_question_reply>`n$restartReply`n</send_user_message_question_reply>"})})}
    $saved.chatCheckedAt=[DateTime]::UtcNow.AddMinutes(-1).ToString('o')
    Write-FactoryJsonAtomic $paths.notifications $saved
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    Assert-Notice (@($saved.acknowledgements|Where-Object {$_.key -ceq $restartKey -and $_.answer -ceq 'По форме'}).Count -eq 1 -and (Read-FactoryJson (Join-Path $paths.queue "$restartId.json")).status -ceq 'resolved') 'Restart chat choice changed incident state or was not recorded.'
    $fallbackId='e'*64;$fallbackKey="$fallbackId/$attempt/failed"
    Write-FactoryJsonAtomic (Join-Path $paths.queue "$fallbackId.json") @{version=1;id=$fallbackId;status='failed';attemptId=$attempt;error='Fallback test.'}
    $fallback=& (Join-Path $PluginRoot 'factory.ps1') incident acknowledge $fallbackKey -Repository $source|ConvertFrom-Json -DateKind String
    Assert-Notice ($fallback.key -ceq $fallbackKey -and -not $fallback.alreadyAcknowledged -and @((Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME).acknowledgements|Where-Object {$_.key -ceq $fallbackKey -and $_.source -ceq 'explicit-cli'}).Count -eq 1) 'CLI fallback stopped recording explicit acknowledgement.'

    $bridgeId='f'*64;$bridgeKey="$bridgeId/$attempt/needs-human"
    Write-FactoryJsonAtomic (Join-Path $paths.queue "$bridgeId.json") @{version=1;id=$bridgeId;status='needs-human';attemptId=$attempt;error='Desktop bridge test.'}
    $script:resumeHasWriter=$true
    $bridgePending=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($bridgePending.desktopDeliveryRequired -and $bridgePending.pending -eq 1 -and $bridgePending.batchToken -cmatch '^[a-f0-9]{32}$' -and $script:sentPrompts.Count -eq 4) 'Active desktop writer caused a failed or duplicate direct notification.'
    $beforeBridge=$script:resumeCount
    $script:turns+= [pscustomobject]@{id='attachment';status='completed';items=@(
        [pscustomobject]@{type='userMessage';content=@(
            [pscustomobject]@{type='localImage';path='example.png'},
            [pscustomobject]@{type='mention';name='Example'},
            [pscustomobject]@{type='text';text='Unrelated user message'}
        )},
        [pscustomobject]@{type='functionCallOutput';output='ordinary tool output'}
    )}
    $readStart=$script:nextRequest
    $againPending=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($againPending.desktopDeliveryRequired -and $againPending.batchToken -ceq $bridgePending.batchToken) 'An attachment disrupted the outstanding desktop notice.'
    Assert-Notice ($script:resumeCount -eq $beforeBridge) 'An unchanged desktop handoff reopened the chat.'
    $reads=@($script:requests.GetEnumerator()|Where-Object {[int]$_.Key -gt $readStart -and $_.Value.method -eq 'thread/read' -and $_.Value.params.includeTurns})
    Assert-Notice ($reads.Count -eq 1) 'Desktop reconciliation read the transcript more than once.'
    # The same batch can retry after Desktop goes away. An explicit retry should
    # preserve the token if Desktop still owns the chat.
    $afterRetry=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME -ForceRetry
    Assert-Notice ($afterRetry.batchToken -ceq $bridgePending.batchToken -and $script:resumeCount -eq ($beforeBridge+1)) 'Forced retry lost the original batch or did not try the writer.'
    $beforeBridge=$script:resumeCount
    $bridgePrompt="<codex_delegate><input>Factory notification batch.`nFACTORY_BATCH_TOKEN=$($bridgePending.batchToken)</input></codex_delegate>"
    $script:turns+= [pscustomobject]@{id='desktop-turn';status='completed';items=@(
        [pscustomobject]@{type='functionCallOutput';namespace='codex_app';name='send_message_to_thread';output=$bridgePrompt},
        [pscustomobject]@{id='call-desktop';type='agentMessage';questions=@([pscustomobject]@{title='Продолжать работу по этим уведомлениям Factory?';options=@('Да','Нет','По форме')})},
        [pscustomobject]@{id='desktop-final';type='agentMessage';questions=$null;text='Жду вашего выбора.'}
    )}
    $bridgeBound=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($script:resumeCount -eq $beforeBridge) 'A delivered desktop notice reopened its parent before reconciliation.'
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($bridgeBound.pending -eq 0 -and @($saved.openQuestions|Where-Object {$_.itemId -ceq 'call-desktop'}).Count -eq 1 -and $script:sentPrompts.Count -eq 4) 'Desktop-delivered question was not bound to the exact pending key.'
    $bridgeReplyId=ConvertTo-Json -InputObject @('request_user_input_async','call-desktop',0) -Compress
    $bridgeReply=ConvertTo-Json -InputObject @(@{questionItemId=$bridgeReplyId;question='Продолжать работу по этим уведомлениям Factory?';answer='Да'}) -Compress -Depth 5
    $script:turns+= [pscustomobject]@{id='desktop-reply';status='completed';items=@([pscustomobject]@{type='userMessage';content=@([pscustomobject]@{text="<send_user_message_question_reply>`n$bridgeReply`n</send_user_message_question_reply>"})})}
    $saved.chatCheckedAt=[DateTime]::UtcNow.AddMinutes(-1).ToString('o')
    Write-FactoryJsonAtomic $paths.notifications $saved
    $null=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice (@((Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME).acknowledgements|Where-Object {$_.key -ceq $bridgeKey -and $_.answer -ceq 'Да'}).Count -eq 1) 'Desktop-delivered choice was not acknowledged automatically.'
    $recoverId='1'*64
    Write-FactoryJsonAtomic (Join-Path $paths.queue "$recoverId.json") @{version=1;id=$recoverId;status='needs-human';attemptId=$attempt;error='Desktop released the writer.'}
    $later=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($later.desktopDeliveryRequired -and $later.batchToken -cne $bridgePending.batchToken) 'A new alert did not receive a new batch.'
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    $saved.desktopBatch.retryDirectAt=[DateTime]::UtcNow.AddMinutes(-1).ToString('o')
    Write-FactoryJsonAtomic $paths.notifications $saved
    $script:resumeHasWriter=$false
    $script:failReadAfterSend=$true
    $afterRelease=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME
    $script:failReadAfterSend=$false
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($afterRelease.error -match 'direct delivery' -and $script:sentPrompts.Count -eq 5 -and $saved.pendingTurnId -and -not $saved.desktopBatch) 'A direct turn accepted after Desktop released the writer did not take over delivery.'
    $beforeRecovery=$script:resumeCount
    $resynced=Publish-FactoryIncidentCodexNotifications $env:CLAUDE_FACTORY_HOME -ForceRetry
    $saved=Get-FactoryIncidentNotificationState $env:CLAUDE_FACTORY_HOME
    Assert-Notice ($resynced.pending -eq 0 -and $script:sentPrompts.Count -eq 5 -and $script:resumeCount -eq $beforeRecovery) 'Recovery after writer release duplicated the notification.'
    Assert-Notice (-not $saved.pendingTurnId -and $saved.openQuestions.Count -eq 1) 'Recovery lost the direct question.'
    Write-Output 'Factory critical notification acknowledgement tests passed.'
}finally{
    $env:CLAUDE_FACTORY_HOME=$priorHome
    $absolute=[IO.Path]::GetFullPath($fixture)
    $prefix=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\factory-notice-ack-'
    if($absolute.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)){Remove-Item -LiteralPath $absolute -Recurse -Force}
}
