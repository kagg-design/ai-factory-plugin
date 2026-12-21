#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$PluginRoot)
$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/factory-incidents.ps1')
. (Join-Path $PluginRoot 'scripts/attention-state.ps1')
function Assert-Incident {param([bool]$Value,[string]$Message) if(-not $Value){throw $Message}}
function Assert-IncidentThrows {param([scriptblock]$Code,[string]$Pattern) $message='';try{& $Code|Out-Null}catch{$message=$_.Exception.Message};Assert-Incident ($message -match $Pattern) "Expected $Pattern; got $message"}
function Invoke-IncidentCli {param([string[]]$Arguments) Invoke-FactoryNativeProcess pwsh (@('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PluginRoot 'factory.ps1'))+$Arguments) -TimeoutSeconds 60}
function New-IncidentFixtureRepo {param([string]$Path)
    $null=New-Item -ItemType Directory -Path $Path -Force
    & git -C $Path init --quiet
    if($LASTEXITCODE){throw 'Cannot initialize incident fixture.'}
}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('factory-incident-tests-'+[Guid]::NewGuid().ToString('N'))
$oldHome=$env:CLAUDE_FACTORY_HOME
try{
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'runtime'
    $source=Join-Path $fixture 'factory-source'
    New-IncidentFixtureRepo $source
    $null=New-Item -ItemType Directory -Path (Join-Path $source 'scripts'),(Join-Path $source 'tests'),(Join-Path $source 'docs/tasks') -Force
    Write-FactoryJsonAtomic (Join-Path $source 'MANIFEST.json') @{name='ai-factory-plugin'}
    [IO.File]::WriteAllText((Join-Path $source 'factory.ps1'),'# Factory source fixture')
    [IO.File]::WriteAllText((Join-Path $source 'start-factory.ps1'),'# Factory start fixture')
    [IO.File]::WriteAllText((Join-Path $source 'scripts/broken.ps1'),"function Get-IncidentFixtureValue { 'broken' }")
    $validation=@'
param([string]$PluginRoot)
$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/broken.ps1')
if((Get-IncidentFixtureValue) -cne 'fixed'){throw 'The defect still reproduces.'}
Write-Output 'Independent native regression passed.'
'@
    [IO.File]::WriteAllText((Join-Path $source 'tests/incident-fixture.tests.ps1'),$validation)
    [IO.File]::WriteAllText((Join-Path $source 'tests/incident-second.tests.ps1'),"param([string]`$PluginRoot)`nWrite-Output 'Second native validation passed.'")
    [IO.File]::WriteAllText((Join-Path $source 'tests/incident-hang.tests.ps1'),"param([string]`$PluginRoot)`nWrite-Output 'Bearer abcdef-SECRET password=hunter2'`nStart-Sleep -Seconds 20")
    # The first script waits for the third. Only a pool that reuses the second
    # slot can finish. Each worktree has its own rendezvous files.
    $parallelScripts = @('tests/rock-publication.tests.ps1','tests/worker-chat-attention-amend.tests.ps1','tests/powershell7-runtime.tests.ps1')
    $probe = @'
param($PluginRoot)
$ErrorActionPreference = 'Stop'
$signals = Join-Path $PluginRoot '.factory-incident-private'
$null = [IO.Directory]::CreateDirectory($signals)
function Wait-Signal($Name) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not [IO.File]::Exists((Join-Path $signals $Name))) {
        if ($clock.Elapsed.TotalSeconds -gt 15) { throw "Missing $Name" }
        Start-Sleep -Milliseconds 50
    }
}
if ($env:CLAUDE_FACTORY_HOME -ne (Join-Path $env:TEMP 'home')) { throw 'Incorrect test home' }
if (Test-Path "$PluginRoot/timeout") { Start-Sleep -Seconds 60 }
switch ($MyInvocation.MyCommand.Name) {
    'rock-publication.tests.ps1' {
        [IO.File]::WriteAllText("$signals/one",$env:TEMP)
        if (Test-Path "$PluginRoot/fail") { Wait-Signal two; Start-Sleep -Milliseconds 500 }
        else { Wait-Signal three }
        'first'
    }
    'worker-chat-attention-amend.tests.ps1' {
        Wait-Signal one
        if ([IO.File]::ReadAllText("$signals/one") -eq $env:TEMP) { throw 'Shared temp' }
        [IO.File]::WriteAllText("$signals/two",$env:TEMP)
        if (Test-Path "$PluginRoot/fail") { exit 17 }
        'second'
    }
    'powershell7-runtime.tests.ps1' {
        if (-not (Test-Path "$signals/two")) { throw 'Third test started before a slot opened.' }
        [IO.File]::WriteAllText("$signals/three",$env:TEMP)
        'third'
    }
}
'@
    foreach ($scriptName in $parallelScripts) { [IO.File]::WriteAllText((Join-Path $source $scriptName),$probe) }
    & git -C $source add .
    & git -C $source -c user.name=IncidentTest -c user.email=test@example.invalid -c commit.gpgsign=false commit --quiet -m fixture
    if($LASTEXITCODE){throw 'Cannot commit incident fixture.'}
    & git -C $source config diff.noprefix true
    $contexts=@()
    foreach($name in @('one','two')){
        $repo=Join-Path $fixture $name;New-IncidentFixtureRepo $repo
        $contexts+=& (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize|ConvertFrom-Json -DateKind String
    }
    $one=$contexts[0];$two=$contexts[1]
    $report=[pscustomobject]@{version=1;component='attention';errorCode='duplicate-completion-edges';summary='Repeated native edges';observed='The same native fingerprint is delivered repeatedly. Bearer abcdef-SECRET password=hunter2';expected='One edge per fingerprint.';reproduction='Run a stable scan twice and compare revisions.';evidenceReferences=@('task:123')}
    Assert-Incident (-not (Add-FactoryIncident $one $report).accepted) 'Disabled incident routing launched a repair.'
    $policyPath=Join-Path $fixture 'policy.json'
    Write-FactoryJsonAtomic $policyPath @{version=1;enabled=$true;autoDispatch=$false;sourceRepository=$source;codexCommand='must-never-run';maxAttempts=1;timeoutSeconds=60;validationScripts=@('tests/incident-fixture.tests.ps1')}
    $configured=Invoke-IncidentCli @('incident','configure','-File',$policyPath,'-Repository',$one.repositoryRoot)
    Assert-Incident ($configured.exitCode -eq 0) $configured.output
    $evidence=Join-Path $fixture 'evidence.json';Write-FactoryJsonAtomic $evidence $report
    $accepted=Invoke-IncidentCli @('incident','report','-File',$evidence,'-Repository',$one.repositoryRoot)
    Assert-Incident ($accepted.exitCode -eq 0) $accepted.output
    $first=$accepted.stdout|ConvertFrom-Json -DateKind String
    $duplicate=Add-FactoryIncident $two $report
    Assert-Incident ($first.accepted -and -not $first.duplicate -and $duplicate.duplicate -and $duplicate.id -ceq $first.id) 'Cross-factory reports did not deduplicate.'
    $items=@(Get-FactoryIncidents $one.runtimeHome)
    Assert-Incident ($items.Count -eq 1 -and $items[0].occurrences -eq 2 -and @($items[0].projects).Count -eq 2) 'Incident multiplicity or ownership is wrong.'
    Assert-Incident ($items[0].report.observed -notmatch 'abcdef-SECRET|hunter2') 'Credential values escaped report redaction.'
    Assert-Incident ((Get-Content $items[0].reportPath -Raw) -match 'Reproduction') 'Native defect specification was not saved in Factory docs/tasks.'
    # Legacy task state must not split the cross-project defect queue.
    $legacyOne=$one|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20|ConvertFrom-Json -DateKind String
    $legacyOne.runtimeSource='legacy-existing'
    $legacyOne.runtimeHome=Join-Path $fixture 'legacy-project-runtime'
    $legacyOne.recommendedRuntimeHome=$one.runtimeHome
    $fixtureHome=$env:CLAUDE_FACTORY_HOME
    try{
        $env:CLAUDE_FACTORY_HOME=$null
        $legacyPolicy=Set-FactoryIncidentPolicy $legacyOne $policyPath
        $legacyDuplicate=Add-FactoryIncident $legacyOne $report
        Assert-Incident ($legacyDuplicate.duplicate -and $legacyDuplicate.id -ceq $first.id) 'Legacy project state split the shared incident queue.'
        Assert-Incident (-not (Test-Path -LiteralPath $legacyOne.runtimeHome)) 'Incident routing created or migrated legacy task state.'
        $explicit=$legacyOne|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20|ConvertFrom-Json -DateKind String
        $explicit.runtimeSource='explicit'
        Assert-Incident ((Get-FactoryIncidentRuntimeHome $explicit) -ceq $explicit.runtimeHome) 'An explicit isolated runtime override was ignored.'
    }finally{$env:CLAUDE_FACTORY_HOME=$fixtureHome}
    $script:repairCalls=0
    $repair={param($request)
        $script:repairCalls++
        Assert-Incident ((Invoke-FactoryIncidentRepair $one.runtimeHome).busy) 'A second repair bypassed the running reservation.'
        $during=Add-FactoryIncident $one $report
        Assert-Incident $during.duplicate 'A repeated failure created another running job.'
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/broken.ps1'),"function Get-IncidentFixtureValue { 'fixed' }")
        [IO.File]::WriteAllText((Join-Path $request.worktree 'start-factory.ps1'),'# Fixed Factory start fixture')
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Fixed the fixture defect.';tests=@('Model claims are ignored by native validation.')}
    }
    $result=Invoke-FactoryIncidentRepair $one.runtimeHome $first.id -RepairInvoker $repair
    Assert-Incident ($result.status -eq 'ready-for-review' -and $script:repairCalls -eq 1) "Repair failed: $($result.error)"
    Assert-Incident (@($result.result.changedFiles) -ccontains 'start-factory.ps1') 'An allowed root launcher change did not reach review.'
    Assert-Incident ($result.result.validation.Count -eq 1 -and $result.result.validation[0].exitCode -eq 0 -and -not $result.result.installed) 'No independent native validation receipt.'
    $readyRecord=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $first.id)[0]
    Assert-Incident ($readyRecord.candidateProduced -and $readyRecord.validationProgress.stage -eq 'validation-passed' -and (Test-Path $readyRecord.validationReceiptPath)) 'Successful validation did not leave a per-script progress receipt.'
    Assert-Incident ((Get-Content (Join-Path $source 'scripts/broken.ps1') -Raw) -match "'broken'") 'Repair installed itself into the source checkout.'
    $patch=Get-Content $result.result.patchPath -Raw
    Assert-Incident ($patch -match "'fixed'" -and $patch -notmatch '\.factory-incident-(input|result|schema)') 'Candidate diff contains metadata or no repair.'
    Assert-Incident ($patch -match 'diff --git a/scripts/broken.ps1 b/scripts/broken.ps1') 'User diff.noprefix made the retained patch non-portable.'
    Assert-Incident ($patch -match 'diff --git a/start-factory.ps1 b/start-factory.ps1') 'The allowed root launcher was omitted from the candidate patch.'
    Assert-Incident ((Get-FileHash $result.result.patchPath -Algorithm SHA256).Hash.ToLowerInvariant() -ceq $result.result.patchHash) 'Patch receipt hash is wrong.'
    $events=@(Get-FactoryIncidentAttentionEvents $one)
    Assert-Incident ($events.Count -eq 1 -and $events[0].aiActionable) 'Repair result did not reach the originating factory attention.'
    Assert-Incident ((Invoke-FactoryIncidentRepair $one.runtimeHome -RepairInvoker $repair).empty -and $script:repairCalls -eq 1) 'No-change queue launched another Codex repair.'
    $repeat=Add-FactoryIncident $one $report
    Assert-Incident ($repeat.duplicate -and $repeat.status -eq 'ready-for-review') 'A completed handoff was automatically repeated.'
    $twoScriptPolicy=Read-FactoryJson $policyPath
    $twoScriptPolicy.validationScripts=@('tests/incident-fixture.tests.ps1','tests/incident-second.tests.ps1')
    $twoScriptPolicyPath=Join-Path $fixture 'two-script-policy.json';Write-FactoryJsonAtomic $twoScriptPolicyPath $twoScriptPolicy
    $null=Set-FactoryIncidentPolicy $one $twoScriptPolicyPath
    $report.errorCode='two-native-validation-scripts';$twoScript=Add-FactoryIncident $one $report
    $twoScriptResult=Invoke-FactoryIncidentRepair $one.runtimeHome $twoScript.id -RepairInvoker {param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/broken.ps1'),"function Get-IncidentFixtureValue { 'fixed' }")
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Fixed the fixture defect.';tests=@()}
    }
    Assert-Incident ($twoScriptResult.status -eq 'ready-for-review' -and $twoScriptResult.result.validation.Count -eq 2 -and @($twoScriptResult.result.validation|Where-Object status -ne 'passed').Count -eq 0) 'Validation did not advance through two native scripts.'
    Assert-Incident ((Test-Path $twoScriptResult.result.validation[1].outputPath) -and $twoScriptResult.result.validation[1].exitCode -eq 0) 'Second validation output or exit receipt is missing.'
    # Final rejection must retire only the reviewed candidate, without pretending
    # it was installed or discarding its worktree/native validation evidence.
    $developer=& (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $source -Initialize|ConvertFrom-Json -DateKind String
    $rejectionFile=Join-Path $fixture 'rejection.json'
    $rejectionReceipt=@{version=1;patchHash=$twoScriptResult.result.patchHash;reason='Operator declined this security-hook candidate. password=hidden'}
    Write-FactoryJsonAtomic $rejectionFile $rejectionReceipt
    $candidatePath=Join-Path (Get-FactoryIncidentPaths $one.runtimeHome).queue "$($twoScript.id).json"
    $beforeReject=[IO.File]::ReadAllText($candidatePath)
    Assert-IncidentThrows {Reject-FactoryIncident $one $twoScript.id $rejectionFile} 'Only the Factory development'
    Assert-IncidentThrows {Reject-FactoryIncident $developer '../wrong' $rejectionFile} 'exact incident ID'
    Assert-IncidentThrows {Reject-FactoryIncident $developer ('0'*64) $rejectionFile} 'not found'
    $wrongReceipt=Join-Path $fixture 'wrong-rejection.json'
    Write-FactoryJsonAtomic $wrongReceipt @{version=1;patchHash=('0'*64);reason='Wrong hash'}
    Assert-IncidentThrows {Reject-FactoryIncident $developer $twoScript.id $wrongReceipt} 'exact candidate patchHash'
    Write-FactoryJsonAtomic $wrongReceipt @{version=1;patchHash=$twoScriptResult.result.patchHash;reason=('x'*4001)}
    Assert-IncidentThrows {Reject-FactoryIncident $developer $twoScript.id $wrongReceipt} 'bounded input limit'
    Assert-Incident ([IO.File]::ReadAllText($candidatePath) -ceq $beforeReject) 'Rejected invalid input changed the queue.'
    foreach($forbiddenStatus in @('queued','running','interrupted','resolved')){
        $record=$beforeReject|ConvertFrom-Json -DateKind String;$record.status=$forbiddenStatus
        Write-FactoryJsonAtomic $candidatePath $record
        $snapshot=[IO.File]::ReadAllText($candidatePath)
        Assert-IncidentThrows {Reject-FactoryIncident $developer $twoScript.id $rejectionFile} 'Only a ready-for-review'
        Assert-Incident ([IO.File]::ReadAllText($candidatePath) -ceq $snapshot) "Reject changed $forbiddenStatus evidence."
    }
    $record=$beforeReject|ConvertFrom-Json -DateKind String;$record.sourceRepository=$one.repositoryRoot
    Write-FactoryJsonAtomic $candidatePath $record
    Assert-IncidentThrows {Reject-FactoryIncident $developer $twoScript.id $rejectionFile} 'source differs'
    [IO.File]::WriteAllText($candidatePath,$beforeReject)
    $reject=Invoke-IncidentCli @('incident','reject',$twoScript.id,'--file',$rejectionFile,'-Repository',$source)
    Assert-Incident ($reject.exitCode -eq 0 -and ($reject.stdout|ConvertFrom-Json).rejected) "Native reject failed: $($reject.output)"
    $rejected=Read-FactoryJson $candidatePath
    $savedRejection=[IO.File]::ReadAllText($candidatePath)
    Assert-Incident ($rejected.status -eq 'rejected' -and $rejected.rejection.previousStatus -eq 'ready-for-review' -and $rejected.rejection.actor -ceq "factory:$($developer.projectKey)" -and $rejected.rejection.rejectedAt -and $rejected.rejection.reason -match '\[redacted\]') 'Rejection lost attribution, reason or previous status.'
    Assert-Incident (-not $rejected.result.installed -and -not (Get-FactoryNestedValue $rejected 'completionNotice') -and ($rejected.result|ConvertTo-Json -Depth 15) -ceq (($beforeReject|ConvertFrom-Json -DateKind String).result|ConvertTo-Json -Depth 15)) 'Rejection changed the candidate or claimed installation.'
    Assert-Incident ((Test-Path $rejected.worktree) -and (Test-Path $rejected.validationReceiptPath) -and (Get-FileHash $rejected.result.patchPath -Algorithm SHA256).Hash.ToLowerInvariant() -ceq $rejected.result.patchHash) 'Rejection discarded candidate artifacts.'
    Assert-Incident ((Reject-FactoryIncident $developer $twoScript.id $rejectionFile).alreadyRejected -and [IO.File]::ReadAllText($candidatePath) -ceq $savedRejection) 'Repeated rejection is not idempotent.'
    Assert-Incident (@(Get-FactoryIncidentAttentionEvents $one|Where-Object {$_.identity.StartsWith($twoScript.id+'/')}).Count -eq 0) 'Rejected candidate still emits review or installed attention.'
    Assert-Incident ((Invoke-IncidentCli @('incident','retry',$twoScript.id,'-Repository',$source)).exitCode -ne 0) 'Rejected candidate was retryable.'
    & git -C $source -c user.name=IncidentTest -c user.email=test@example.invalid -c commit.gpgsign=false commit --allow-empty --quiet -m 'Advance after rejection'
    $repeatRejected=Add-FactoryIncident $two $report
    Assert-Incident ($repeatRejected.duplicate -and $repeatRejected.id -ceq $twoScript.id -and $repeatRejected.status -eq 'rejected') 'A later report revived a rejected candidate.'
    Assert-Incident ((Invoke-FactoryIncidentRepair $one.runtimeHome $twoScript.id -RepairInvoker {throw 'Rejected candidate redispatched.'}).empty) 'Rejected candidate was automatically repaired.'
    $parallelPolicy = Read-FactoryJson $policyPath
    $parallelPolicy.validationScripts = $parallelScripts
    $parallelPath = Join-Path $fixture 'parallel-policy.json'
    Write-FactoryJsonAtomic $parallelPath $parallelPolicy
    $null = Set-FactoryIncidentPolicy $one $parallelPath
    $report.errorCode = 'two-validation-slots'
    $parallelItem = Add-FactoryIncident $one $report
    $parallelResult = Invoke-FactoryIncidentRepair $one.runtimeHome $parallelItem.id -RepairInvoker {
        param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/broken.ps1'), '# fixed')
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Exercise parallel validation.'}
    }
    Assert-Incident ($parallelResult.status -eq 'ready-for-review') "Parallel repair failed: $($parallelResult.error)"
    $runs = $parallelResult.result.validation
    Assert-Incident (($runs.script -join ',') -ceq ($parallelScripts -join ',')) 'Completion order changed policy order.'
    Assert-Incident ($runs[2].startedAt -ge $runs[1].completedAt -and $runs[2].startedAt -lt $runs[0].completedAt) 'The pool did not reuse the free slot.'
    foreach ($i in 0..2) {
        $tail = (Read-FactoryJson $runs[$i].outputPath).stdoutTail
        Assert-Incident ($tail -ceq @('first','second','third')[$i]) 'Parallel output went to another script receipt.'
    }
    $parallelRecord = @(Get-FactoryIncidents $one.runtimeHome | Where-Object id -eq $parallelItem.id)[0]
    $progress = Read-FactoryJson $parallelRecord.validationReceiptPath
    Assert-Incident ($progress.stage -eq 'validation-passed' -and $progress.runningScripts.Count -eq 0 -and $progress.scripts.Count -eq 3) 'Incomplete parallel receipt.'

    foreach ($mode in 'fail','timeout') {
        $checkout = Join-Path $fixture $mode
        $null = New-Item -ItemType Directory -Path "$checkout/tests"
        foreach ($scriptName in $parallelScripts) { [IO.File]::WriteAllText((Join-Path $checkout $scriptName),$probe) }
        [IO.File]::WriteAllText("$checkout/$mode",'')
        if ($mode -eq 'timeout') { $parallelPolicy.timeoutSeconds = 2 }
        $pattern = if ($mode -eq 'fail') { 'validation failed.*exit code 17' } else { 'validation timed out.*process-exit' }
        Assert-IncidentThrows { Invoke-FactoryIncidentValidation -Installation -Worktree $checkout -JobDirectory $checkout -Policy $parallelPolicy } $pattern
        $stopped = Read-FactoryJson "$checkout/installation-validation.json"
        Assert-Incident ($stopped.scripts.Count -eq 2 -and $stopped.runningScripts.Count -eq 0 -and -not (Test-Path "$checkout/.factory-incident-private/three")) 'Validation launched more work after a failure or lost the active peer.'
        if ($mode -eq 'fail') {
            Assert-Incident ($stopped.stage -eq 'validation-failed' -and $stopped.scripts[1].exitCode -eq 17 -and $stopped.scripts[0].status -eq 'passed') 'A successful peer masked the failing script.'
        } else {
            Assert-Incident ($stopped.stage -eq 'validation-timeout' -and @($stopped.scripts | Where-Object status -eq 'timeout').Count -eq 2) 'Each child needs its own timeout.'
        }
    }
    $hangPolicy=Read-FactoryJson $policyPath
    $hangPolicy.validationScripts=@('tests/incident-hang.tests.ps1')
    $hangPolicyPath=Join-Path $fixture 'hang-policy.json';Write-FactoryJsonAtomic $hangPolicyPath $hangPolicy
    $null=Set-FactoryIncidentPolicy $one $hangPolicyPath
    $report.errorCode='hanging-native-validation-script';$hanging=Add-FactoryIncident $one $report
    $timeoutResult=Invoke-FactoryIncidentRepair $one.runtimeHome $hanging.id -RepairInvoker {param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/broken.ps1'),"function Get-IncidentFixtureValue { 'fixed' }")
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Fixed the fixture defect.';tests=@()}
    } -ValidationInvoker {param($request,$testScript)
        $running=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $hanging.id)[0]
        Assert-Incident ($running.candidateProduced -and $running.validationProgress.stage -eq 'validation-running' -and $running.validationProgress.script -eq $testScript) 'In-flight validation did not identify its active native script.'
        Invoke-FactoryNativeProcess pwsh @('-NoProfile','-File',(Join-Path $request.worktree $testScript),'-PluginRoot',$request.worktree) -WorkingDirectory $request.worktree -TimeoutSeconds 1 -KillProcessTreeOnTimeout -ReturnOnTimeout
    }
    $timeoutRecord=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $hanging.id)[0]
    Assert-Incident ($timeoutResult.status -eq 'failed' -and $timeoutResult.error -match 'incident-hang.tests.ps1.*process-exit' -and $timeoutRecord.candidateProduced -and (Test-Path $timeoutResult.worktree)) 'A hung native validation lost the script, stage or candidate.'
    Assert-Incident ($timeoutRecord.validationProgress.stage -eq 'validation-timeout' -and $timeoutRecord.validationProgress.scripts[0].status -eq 'timeout' -and $timeoutRecord.validationProgress.scripts[0].timeoutSeconds -eq 1 -and (Test-Path $timeoutRecord.validationReceiptPath)) 'A hung validation did not leave a durable timeout receipt.'
    $timeoutOutput=Get-Content $timeoutRecord.validationProgress.scripts[0].outputPath -Raw
    $timeoutQueue=Get-Content (Join-Path (Get-FactoryIncidentPaths $one.runtimeHome).queue "$($hanging.id).json") -Raw
    $boundaryOutput=Get-FactoryIncidentOutputExcerpt (('x'*2040)+'Bearer abcdef-SECRET password=hunter2')
    Assert-Incident ($timeoutOutput.Length -lt 5000 -and $timeoutOutput -notmatch 'abcdef-SECRET|hunter2' -and $timeoutQueue -notmatch 'abcdef-SECRET|hunter2' -and $boundaryOutput.Length -le 2048 -and $boundaryOutput -match '\[redacted\]' -and $boundaryOutput -notmatch 'abcdef-SECRET|hunter2') 'Validation output escaped its bounded private artifact into the shared queue.'
    $null=Set-FactoryIncidentPolicy $one $policyPath
    & git -C $source -c user.name=IncidentTest -c user.email=test@example.invalid -c commit.gpgsign=false commit --allow-empty --quiet -m 'Unrelated source advance'
    Assert-Incident (Add-FactoryIncident $one $report).duplicate 'An unrelated source commit launched another repair of the same open defect.'
    foreach($ctx in $contexts){$state=Read-FactoryJson $ctx.statePath;Assert-Incident (-not $state.active -and -not $state.paused -and @($state.tasks).Count -eq 0) 'Repair changed application Factory activity, pause or tasks.'}

    $report.errorCode='native-regression-fails';$new=Add-FactoryIncident $one $report
    $bad=Invoke-FactoryIncidentRepair $one.runtimeHome $new.id -RepairInvoker {param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/unrelated.ps1'),'# Does not fix the reproduced defect')
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Unsupported claim of success.';tests=@('all green')}
    }
    Assert-Incident ($bad.status -eq 'failed' -and $bad.error -match 'validation failed' -and (Test-Path $bad.worktree)) 'Model claim bypassed failing native regression or erased evidence.'
    $failedRecord=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $new.id)[0]
    Assert-Incident ($failedRecord.candidateProduced -and $failedRecord.validationProgress.stage -eq 'validation-failed' -and $failedRecord.validationProgress.scripts[0].exitCode -ne 0) 'A failing validation lost its native exit receipt.'
    $retry=Invoke-IncidentCli @('incident','retry',$new.id,'-Repository',$one.repositoryRoot)
    Assert-Incident ($retry.exitCode -ne 0) 'An exhausted attempt budget could be retried.'

    $report.errorCode='protected-controller-change';$new=Add-FactoryIncident $one $report
    $blocked=Invoke-FactoryIncidentRepair $one.runtimeHome $new.id -RepairInvoker {param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/factory-incidents.ps1'),'# Unauthorized self-controller change')
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Controller alteration.';tests=@()}
    }
    Assert-Incident ($blocked.status -eq 'failed' -and $blocked.error -match 'protected') 'A repair changed its own control path.'

    $report.errorCode='not-a-plugin-defect';$new=Add-FactoryIncident $one $report
    $diagnosed=Invoke-FactoryIncidentRepair $one.runtimeHome $new.id -RepairInvoker {param($request) Write-FactoryJsonAtomic $request.resultFile @{version=1;status='not-a-factory-defect';summary='Application defect; no Factory change.';tests=@()}}
    Assert-Incident ($diagnosed.status -eq 'not-a-factory-defect' -and -not $diagnosed.result.patchPath) 'Expected application failure became a Factory patch.'
    foreach($allowedPath in @('factory','agents/worker.md','start-factory.ps1')){
        Assert-Incident (Test-FactoryIncidentCandidatePath $allowedPath) "Allowed repair path was rejected: $allowedPath"
    }
    foreach($rejectedPath in @('agents/other.md','factory-other','Factory','start-factory.ps1.bak',
        'scripts/factory-incidents.ps1','scripts/incident-control.ps1','scripts/incident-runner.ps1',
        'resources/incident-result.schema.json','runtime/README.md','../runtime/state.json',
        'agents/../worker.md','agents\worker.md','start-factory.ps1:stream',"start-factory.ps1`nother",'.env.local')){
        Assert-Incident (-not (Test-FactoryIncidentCandidatePath $rejectedPath)) "Protected repair path was accepted: $rejectedPath"
    }
    & git -C $source apply $result.result.patchPath
    if($LASTEXITCODE){throw 'Cannot apply the independently reviewed fixture patch.'}
    & git -C $source add scripts/broken.ps1 start-factory.ps1
    & git -C $source -c user.name=IncidentTest -c user.email=test@example.invalid -c commit.gpgsign=false commit --quiet -m 'Install reviewed fixture repair'
    $installedCommit=(& git -C $source rev-parse HEAD).Trim()
    $resolution=Join-Path $fixture 'resolution.json';Write-FactoryJsonAtomic $resolution @{patchHash=$result.result.patchHash;installedCommit=$installedCommit;restartScope='orchestrator';restartReason='The running orchestrator loaded the changed attention hook.'}
    $missingRestart=Join-Path $fixture 'missing-restart.json';Write-FactoryJsonAtomic $missingRestart @{patchHash=$result.result.patchHash;installedCommit=$installedCommit}
    $invalidResolution=Join-Path $fixture 'invalid-resolution.json';Write-FactoryJsonAtomic $invalidResolution @{patchHash=$result.result.patchHash;installedCommit=$installedCommit;restartScope='all-processes';restartReason='Restart everything.'}
    Assert-IncidentThrows {Resolve-FactoryIncident $one $first.id $resolution} 'Only the Factory development'
    $developer=& (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $source -Initialize|ConvertFrom-Json -DateKind String
    Assert-IncidentThrows {Resolve-FactoryIncident $developer $first.id $missingRestart} 'Restart advice requires'
    Assert-IncidentThrows {Resolve-FactoryIncident $developer $first.id $invalidResolution} 'Restart advice requires'
    $legacyDeveloper=$developer|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20|ConvertFrom-Json -DateKind String
    $legacyDeveloper.runtimeSource='legacy-existing'
    $legacyDeveloper.runtimeHome=Join-Path $fixture 'legacy-factory-runtime'
    $legacyDeveloper.recommendedRuntimeHome=$one.runtimeHome
    try{
        $env:CLAUDE_FACTORY_HOME=$null
        Assert-Incident (@(Get-FactoryIncidentAttentionEvents $legacyOne|Where-Object {$_.identity.StartsWith($first.id+'/')}).Count -eq 1) 'Legacy factory attention missed a shared repair result.'
        $resolved=Resolve-FactoryIncident $legacyDeveloper $first.id $resolution
        Assert-Incident (-not (Test-Path -LiteralPath $legacyDeveloper.runtimeHome)) 'Resolution recreated the legacy Factory runtime.'
    }finally{$env:CLAUDE_FACTORY_HOME=$fixtureHome}
    Assert-Incident ($resolved.resolved -and (Resolve-FactoryIncident $developer $first.id $resolution).alreadyResolved) 'Installed repair resolution is not verified/idempotent.'
    Assert-Incident ((Resolve-FactoryIncident $developer $first.id $missingRestart).alreadyResolved) 'An older receipt could not confirm an already-resolved repair.'
    $installedEvents=@(Get-FactoryIncidentAttentionEvents $one|Where-Object { $_.kind -eq 'factory-incident-installed' -and $_.identity.StartsWith($first.id+'/') })
    Assert-Incident ($installedEvents.Count -eq 1 -and $installedEvents[0].identity -ceq "$($first.id)/$installedCommit" -and $installedEvents[0].humanDecision -and $installedEvents[0].reason.Contains('factory restart') -and $installedEvents[0].reason.Contains('Never run it inside the orchestrator')) 'Installed repair did not request one scoped operator restart.'
    # The legacy-home fixture resolves with the explicit home temporarily unset;
    # a normal origin scan delivers the retained completion edge afterward.
    foreach($origin in @($one,$two)){$null=Sync-FactoryAttentionState $origin (Read-FactoryJson $origin.statePath) (Read-FactoryJson $origin.configPath)}
    $originAttention=Read-FactoryJson $one.attentionPath
    $originNotice=@(Get-FactoryClaudeDeliverableEvents $originAttention|Where-Object key -eq (Get-FactoryAttentionEventKey $installedEvents[0]))
    Assert-Incident ($originNotice.Count -eq 1) 'Installed repair was not delivered to the originating orchestrator.'
    Assert-Incident (@(Get-FactoryClaudeDeliverableEvents (Read-FactoryJson $two.attentionPath)|Where-Object key -eq $originNotice[0].key).Count -eq 1) 'A second reporting factory missed the installed repair.'
    $noticeRevision=[long]$originAttention.revision
    $null=Sync-FactoryAttentionState $one (Read-FactoryJson $one.statePath) (Read-FactoryJson $one.configPath)
    Assert-Incident ((Read-FactoryJson $one.attentionPath).revision -eq $noticeRevision) 'A repeated attention scan duplicated an installed repair notice.'
    $report.errorCode='obsolete-after-runtime-migration';$obsolete=Add-FactoryIncident $one $report
    $supersession=Join-Path $fixture 'supersession.json'
    Write-FactoryJsonAtomic $supersession @{installedCommit=$installedCommit;reason='The installed runtime migration supersedes this unstarted candidate.';verificationScript='tests/incident-fixture.tests.ps1';restartScope='scheduler';restartReason='The running scheduler loaded the old runtime script.'}
    Assert-IncidentThrows {Resolve-FactorySupersededIncident $one $obsolete.id $supersession} 'Only the Factory development'
    $disabled=Read-FactoryJson $policyPath;$disabled.enabled=$false
    $disabledFile=Join-Path $fixture 'disabled-policy.json';Write-FactoryJsonAtomic $disabledFile $disabled
    $null=Set-FactoryIncidentPolicy $developer $disabledFile
    Assert-Incident (Invoke-FactoryIncidentRepair $one.runtimeHome).disabled 'Maintenance unexpectedly dispatched a queued repair.'
    $superseded=Resolve-FactorySupersededIncident $developer $obsolete.id $supersession
    Assert-Incident ($superseded.superseded -and (Resolve-FactorySupersededIncident $developer $obsolete.id $supersession).alreadyResolved) 'Verified supersession was not idempotent during maintenance.'
    $olderSupersession=Join-Path $fixture 'older-supersession.json'
    Write-FactoryJsonAtomic $olderSupersession @{installedCommit=$installedCommit;reason='Previously reviewed installation.';verificationScript='tests/incident-fixture.tests.ps1'}
    Assert-Incident ((Resolve-FactorySupersededIncident $developer $obsolete.id $olderSupersession).alreadyResolved) 'An older supersession receipt could not confirm a resolved incident.'
    $saved=@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -ceq $obsolete.id)[0]
    Assert-Incident ($saved.attempts -eq 0 -and $saved.resolution.previousStatus -eq 'queued' -and $saved.resolution.verificationExitCode -eq 0) 'Supersession erased history or pretended that a model repair ran.'
    $supersededNotice=@(Get-FactoryIncidentAttentionEvents $one|Where-Object { $_.kind -eq 'factory-incident-installed' -and $_.identity.StartsWith($obsolete.id+'/') })
    Assert-Incident ($supersededNotice.Count -eq 1 -and $supersededNotice[0].identity -ceq "$($obsolete.id)/$installedCommit" -and $supersededNotice[0].reason.Contains('factory scheduler restart') -and -not $supersededNotice[0].reason.Contains('factory restart')) 'Verified supersession did not recommend the scoped scheduler restart.'
    Assert-IncidentThrows {Read-FactoryIncidentRestartAdvice ([pscustomobject]@{})} 'Restart advice requires'
    Assert-Incident ((Get-FactoryIncidentRestartMessage ([pscustomobject]@{})) -match 'not recorded') 'An older completion notice silently declared that no restart is needed.'
    Assert-Incident ((Get-FactoryIncidentRestartMessage ([pscustomobject]@{restartScope='both';restartReason='Both long-running processes loaded old code.'})) -match 'factory restart.*factory scheduler restart') 'Combined restart advice omitted one process.'
    $null=Set-FactoryIncidentPolicy $developer $policyPath
    $report.errorCode='historical-resolved-without-notice';$historical=Add-FactoryIncident $one $report
    $historicalPath=Join-Path (Get-FactoryIncidentPaths $one.runtimeHome).queue "$($historical.id).json"
    $historicalRecord=Read-FactoryJson $historicalPath
    $historicalRecord.status='resolved'
    Set-FactoryProperty $historicalRecord 'resolution' ([pscustomobject]@{installedCommit=$installedCommit;resolvedAt=Get-FactoryUtcTimestamp})
    Write-FactoryJsonAtomic $historicalPath $historicalRecord
    Assert-Incident (@(Get-FactoryIncidentAttentionEvents $one|Where-Object { $_.kind -eq 'factory-incident-installed' -and $_.identity.StartsWith($historical.id+'/') }).Count -eq 0) 'A pre-existing resolved incident was replayed as a new operator notification.'
    # Exercise the actual probe and exec boundary without a model turn.
    . (Join-Path $PSScriptRoot 'test-executable.ps1')
    $fake=Join-Path $fixture 'incident-codex.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakeCodex.cs') -OutputAssembly $fake
    $business=Join-Path $fixture 'Business profile'
    $null=New-Item -ItemType Directory -Path $business
    $testPolicy=Read-FactoryJson $policyPath
    $testPolicy.codexCommand=$fake
    Set-FactoryProperty $testPolicy 'businessCodexHome' $business
    $testFile=Join-Path $fixture 'business-policy.json'
    $saved=@{}
    foreach($key in 'CODEX_HOME','CODEX_API_KEY','FACTORY_TEST_BUSINESS_HOME','CLAUDE_FACTORY_TEST_CODEX_LOG'){
        $saved[$key]=[Environment]::GetEnvironmentVariable($key)
    }
    try {
        $env:CODEX_HOME=$fixture
        $env:CODEX_API_KEY='fixture'
        $env:FACTORY_TEST_BUSINESS_HOME=$business
        $env:CLAUDE_FACTORY_TEST_CODEX_LOG=Join-Path $fixture 'repair.tsv'
        foreach($profile in $business,$fixture,(Join-Path $fixture 'missing')){
            $testPolicy.businessCodexHome=$profile
            Write-FactoryJsonAtomic $testFile $testPolicy
            $null=Set-FactoryIncidentPolicy $one $testFile
            $report.errorCode='business-'+[Guid]::NewGuid().ToString('N')
            $case=Add-FactoryIncident $one $report
            $attempt=Invoke-FactoryIncidentRepair $one.runtimeHome $case.id
            if($profile -eq $business){
                Assert-Incident ($attempt.status -eq 'needs-human' -and $attempt.result.summary -eq 'Verified Business repair environment.') "Wrong repair environment: $($attempt.error)"
            }else{
                Assert-Incident ($attempt.status -eq 'failed' -and $attempt.error -match 'Business') 'Unverified repair should fail closed.'
            }
        }
        Assert-Incident (@(Select-String -LiteralPath $env:CLAUDE_FACTORY_TEST_CODEX_LOG -Pattern '^exec\t').Count -eq 1) 'Unexpected Codex exec count.'
        Assert-Incident ($env:CODEX_HOME -eq $fixture -and $env:CODEX_API_KEY -eq 'fixture') 'Repair switched the parent account.'
    } finally {
        foreach($key in $saved.Keys){[Environment]::SetEnvironmentVariable($key,$saved[$key])}
        $null=Set-FactoryIncidentPolicy $one $policyPath
    }
    $report.errorCode='interrupted-runner';$new=Add-FactoryIncident $one $report
    $paths=Get-FactoryIncidentPaths $one.runtimeHome
    $mutex=Enter-FactoryMutex $paths.mutex
    try{$lost=Read-FactoryJson (Join-Path $paths.queue "$($new.id).json");$lost.status='running';$lost.attempts=1;$lost.attemptId='lost-attempt';$lost.runner=@{pid=0};Write-FactoryJsonAtomic (Join-Path $paths.queue "$($new.id).json") $lost}finally{Exit-FactoryMutex $mutex}
    Assert-Incident (Invoke-FactoryIncidentRepair $one.runtimeHome -RepairInvoker {throw 'An interrupted repair was repeated.'}).blocked 'A dead parent allowed an uncertain repair child to be duplicated.'
    Assert-Incident (@(Get-FactoryIncidents $one.runtimeHome|Where-Object id -eq $new.id)[0].status -eq 'interrupted') 'Interrupted repair evidence was discarded.'
    Write-Output 'Factory incident handoff tests passed (shared dedupe, one repair, native validation, protected paths, no install, receipts, no-change and bounded failures).'
}finally{
    $env:CLAUDE_FACTORY_HOME=$oldHome
    $absolute=[IO.Path]::GetFullPath($fixture);$prefix=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\factory-incident-tests-'
    if($absolute.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)){Remove-Item -LiteralPath $absolute -Recurse -Force}
}
