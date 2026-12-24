#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/factory-incidents.ps1')

function Assert-Recovery([bool]$Condition,[string]$Message){
    if(-not $Condition){throw $Message}
}
function Invoke-FixtureGit {
    $out=& git -C $source @args
    if($LASTEXITCODE){throw "Fixture Git failure: $args"}
    $out
}
function New-FixtureIncident([string]$Name){
    (Add-FactoryIncident $origin ([pscustomobject]@{
        version=1;component='runtime';errorCode="controller-$Name";summary="Fix $Name"
        observed='Broken.';expected='Fixed.';reproduction='Run fixture.';evidenceReferences=@()
        existingReport="docs/tasks/TASK-$Name.md"
    })).id
}
function Start-Controller([string[]]$Arguments){
    $info=[Diagnostics.ProcessStartInfo]::new((Get-FactoryPowerShellCommand))
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardError=$true
    $info.RedirectStandardOutput=$true
    foreach($arg in @('-NoProfile','-File')+$Arguments){$info.ArgumentList.Add($arg)}
    $process=[Diagnostics.Process]::Start($info)
    $children.Add($process)
    return $process
}
function Wait-Fixture([scriptblock]$Ready,[string]$Label,$Child){
    $until=[DateTime]::UtcNow.AddSeconds(70)
    while(-not (& $Ready)){
        if($Child -and $Child.HasExited){throw "Controller exited before $Label. $($Child.StandardError.ReadToEnd()) $($Child.StandardOutput.ReadToEnd())"}
        if([DateTime]::UtcNow -gt $until){throw "Timed out waiting for $Label"}
        Start-Sleep -Milliseconds 100
    }
}
function Set-Signal([string]$Name){[IO.File]::WriteAllText("$fixture/$Name",'ready')}
function Start-Supersede {
    Write-FactoryJsonAtomic "$fixture/supersede.json" @{
        installedCommit=(Invoke-FixtureGit rev-parse HEAD);reason='Already addressed.'
        verificationScript='tests/supersede.tests.ps1';restartScope='none';restartReason=''
    }
    $controller=Start-Controller @($control,'-Action','supersede','-Id',$obsolete,'-Repository',$source,'-File',"$fixture/supersede.json")
    Wait-Fixture {Test-Path "$fixture/verifying"} 'supersede verification' $controller
    return $controller
}
function Complete-StaleSupersede($Controller,[string]$Reason){
    Set-Signal verified
    Assert-Recovery ($Controller.WaitForExit(30000)) 'Supersede did not exit.'
    $message=$Controller.StandardError.ReadToEnd()
    Assert-Recovery ($Controller.ExitCode -ne 0 -and $message -match $Reason) "Unexpected supersede result. $message"
    Remove-Item -LiteralPath "$fixture/verifying","$fixture/verified"
}
function Invoke-FixtureRetry {
    & $control -Action retry -Repository $source -Id $id | ConvertFrom-Json -DateKind String
}
function Assert-Refused([string]$Pattern,[scriptblock]$Change){
    $before=[IO.File]::ReadAllText($path)
    try {
        if($Change){
            $record=Read-FactoryJson $path
            & $Change $record
            Write-FactoryJsonAtomic $path $record
        }
        $stored=[IO.File]::ReadAllText($path)
        $failure=''
        try{$null=Invoke-FixtureRetry}catch{$failure=$_.Exception.Message}
        Assert-Recovery ($failure -match $Pattern) "Expected '$Pattern', got '$failure'."
        Assert-Recovery ($stored -ceq [IO.File]::ReadAllText($path)) 'Refused retry replaced evidence.'
    } finally {if($Change){[IO.File]::WriteAllText($path,$before)}}
}

$fixture=[IO.Directory]::CreateTempSubdirectory('icr-').FullName
$children=[Collections.Generic.List[Diagnostics.Process]]::new()
$savedHome=$env:CLAUDE_FACTORY_HOME
try {
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'home'
    $control=Join-Path $PluginRoot 'scripts/incident-control.ps1'
    $source=Join-Path $fixture 'source'
    $null=New-Item -ItemType Directory -Path "$source/scripts","$source/tests","$source/docs/tasks"
    Invoke-FixtureGit init -q -b main
    Invoke-FixtureGit config user.name Fixture
    Invoke-FixtureGit config user.email fixture@example.invalid
    Invoke-FixtureGit config commit.gpgsign false
    Invoke-FixtureGit config core.autocrlf false
    Write-FactoryJsonAtomic "$source/MANIFEST.json" @{name='ai-factory-plugin'}
    [IO.File]::WriteAllText("$source/factory.ps1",'# Fixture')
    [IO.File]::WriteAllText("$source/scripts/value.ps1",'# broken')
    [IO.File]::WriteAllText("$source/.gitignore",'ignored.tmp')
    foreach($name in 'repair','obsolete','fail'){[IO.File]::WriteAllText("$source/docs/tasks/TASK-$name.md","Fix $name")}
    $scriptText=@'
param($PluginRoot)
$root=Split-Path -Parent $env:CLAUDE_FACTORY_HOME
function Signal($name){[IO.File]::WriteAllText("$root/$name",'ready')}
function Wait-Signal($name){
    $until=[DateTime]::UtcNow.AddSeconds(140)
    while(-not (Test-Path "$root/$name")){
        if([DateTime]::UtcNow -gt $until){throw "No signal $name"}
        Start-Sleep -Milliseconds 100
    }
}
$install=(Split-Path -Leaf $PluginRoot) -like 'i-*'
switch($MyInvocation.MyCommand.Name){
    'supersede.tests.ps1' { Signal verifying; Wait-Signal verified }
    'first.tests.ps1' {
        if(Test-Path "$root/fail"){exit 7}
        if(-not $install){Signal first; Wait-Signal continue}
    }
    'second.tests.ps1' {
        if($install){
            [IO.File]::AppendAllText("$root/installs",'x')
            Signal installing
            Wait-Signal finish
        }else{Signal second; Wait-Signal complete}
    }
}
'@
    foreach($name in 'first','second','supersede'){[IO.File]::WriteAllText("$source/tests/$name.tests.ps1",$scriptText)}
    Invoke-FixtureGit add .
    Invoke-FixtureGit commit -qm fixture
    git init -q "$fixture/origin"
    $origin=& "$PluginRoot/scripts/project-context.ps1" -Repository "$fixture/origin" -Initialize | ConvertFrom-Json -DateKind String
    Write-FactoryJsonAtomic "$fixture/policy.json" @{
        version=1;enabled=$true;sourceRepository=$source;maxAttempts=1;timeoutSeconds=180
        autoDispatch=$false;autoInstall=$true;autoPush=$false;notifyInCodex=$false
        validationScripts=@('tests/first.tests.ps1','tests/second.tests.ps1')
    }
    $null=Set-FactoryIncidentPolicy $origin "$fixture/policy.json"
    $paths=Get-FactoryIncidentPaths $env:CLAUDE_FACTORY_HOME
    $obsolete=New-FixtureIncident obsolete
    $oldPath=Join-Path $paths.queue "$obsolete.json"
    $id=New-FixtureIncident repair
    $path=Join-Path $paths.queue "$id.json"
    [IO.File]::WriteAllText("$fixture/repair.ps1",@'
param($PluginRoot,$Id)
$ErrorActionPreference='Stop'
. "$PluginRoot/scripts/factory-incidents.ps1"
$repair=Invoke-FactoryIncidentRepair $env:CLAUDE_FACTORY_HOME $Id -RepairInvoker {
    param($request)
    [IO.File]::WriteAllText("$($request.worktree)/scripts/value.ps1",'# fixed')
    Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Repaired.'}
}
if($repair.status -ne 'ready-for-review'){throw "No candidate: $($repair.error)"}
'@)
    $worker=Start-Controller @("$fixture/repair.ps1",$PluginRoot,$id)
    Wait-Fixture {Test-Path "$fixture/first"} 'first validation' $worker
    $original=Read-FactoryJson $path
    $job=Split-Path -Parent $original.validationReceiptPath
    $snapshot=Read-FactoryJson "$job/candidate.json"
    $supersede=Start-Supersede
    Set-Signal continue
    Wait-Fixture {Test-Path "$fixture/second"} 'progress while supersede waits' $worker
    $inFlight=Read-FactoryJson $path
    $receipt=Read-FactoryJson $original.validationReceiptPath
    Assert-Recovery ($inFlight.status -eq 'running' -and -not $inFlight.result -and $inFlight.attempts -eq 1 -and
        $inFlight.validationProgress.scripts[0].status -eq 'passed' -and $receipt.scripts[0].status -eq 'passed' -and
        $receipt.runningScripts[0].script -eq $inFlight.validationProgress.runningScripts[0].script) 'Validation progress did not reach both records.'

    # Force a real 30-second admission timeout after the final script exits.
    function Invoke-BlockedQueue {
        $gate=Enter-FactoryIncidentMutex $paths -TimeoutMilliseconds 2000
        try {
            Set-Signal complete
            $events=Join-Path $paths.root "$($paths.mutex)-locks.jsonl"
            Wait-Fixture { (Test-Path $events) -and (Select-String -Quiet -LiteralPath $events -Pattern '"event":"timeout"') } 'queue timeout' $worker
            $event=Get-Content $events | ConvertFrom-Json -DateKind String | Where-Object event -eq timeout | Select-Object -Last 1
            Assert-Recovery ($event.owner.pid -eq $PID -and $event.owner.caller -eq 'Invoke-BlockedQueue' -and
                $event.caller -eq 'Save-FactoryIncidentValidationProgress') 'Queue timeout lost the actual owner or operation.'
            $pending=Read-FactoryJson $path
            Assert-Recovery (-not $pending.result -and $pending.status -eq 'running' -and
                (Read-FactoryJson $pending.validationReceiptPath).scripts.Count -eq 2) 'Blocked publication exposed an unverified candidate.'
        } finally {Exit-FactoryMutex $gate}
    }
    Invoke-BlockedQueue
    Assert-Recovery ($worker.WaitForExit(30000)) 'Repair controller did not finish.'
    if($worker.ExitCode){throw $worker.StandardError.ReadToEnd()}
    $ready=Read-FactoryJson $path
    Assert-Recovery (-not $supersede.HasExited -and $ready.status -eq 'ready-for-review' -and $ready.attempts -eq 1 -and
        $ready.attemptId -ceq $original.attemptId -and $ready.result.patchHash -ceq $snapshot.patchHash -and
        $ready.result.validation.Count -eq 2 -and $ready.validationProgress.scripts.Count -eq 2) 'Timeout lost the final attempt or published another patch.'
    $obsoleteItem=Read-FactoryJson $oldPath
    $obsoleteItem.status='needs-human'
    $obsoleteItem.error='Concurrent update'
    Write-FactoryJsonAtomic $oldPath $obsoleteItem
    Complete-StaleSupersede $supersede 'changed during verification'
    Assert-Recovery ((Read-FactoryJson $oldPath).error -eq 'Concurrent update') 'Supersede overwrote a concurrent decision.'

    # Terminate only the fixture review parent. The second test remains alive.
    Write-FactoryJsonAtomic "$fixture/review.json" @{
        version=1;attemptId=$ready.attemptId;patchHash=$ready.result.patchHash;verdict='approved'
        summary='Fixture reviewed.';restartScope='none';restartReason=''
    }
    $review=Start-Controller @($control,'-Action','review','-Id',$id,'-Repository',$origin.repositoryRoot,'-File',"$fixture/review.json")
    Wait-Fixture {Test-Path "$fixture/installing"} 'installation validation' $review
    $owner=Read-FactoryJson (Join-Path $paths.root "$($paths.mutex)-install-owner.json")
    Assert-Recovery ($owner.pid -eq $review.Id -and $owner.caller -eq 'Install-FactoryIncidentCandidate') 'Wrong installer diagnostics.'
    $running=Read-FactoryJson $path
    $tree=$running.installation.worktree
    $progressPath=Join-Path $job 'installation-validation.json'
    $progress=Read-FactoryJson $progressPath
    Assert-Recovery ($running.installation.runner.pid -eq $review.Id -and $progress.scripts[0].status -eq 'passed' -and
        $progress.runningScripts[0].scriptIndex -eq 2) 'Expected a partly validated installation.'
    Assert-Refused 'still active'
    Invoke-FactoryIncidentReconcile $env:CLAUDE_FACTORY_HOME
    Assert-Recovery ((Read-FactoryJson $path).installation.status -eq 'running') 'Reconcile interrupted a live installer.'
    $review.Kill()
    Assert-Recovery ($review.WaitForExit(10000)) 'Fixture review did not exit.'
    Invoke-FactoryIncidentReconcile $env:CLAUDE_FACTORY_HOME
    $blocked=Read-FactoryJson $path
    Assert-Recovery ($blocked.status -eq 'needs-human' -and $blocked.installation.status -eq 'interrupted' -and
        $blocked.installation.stage -eq 'validation' -and $blocked.installation.worktree -ceq $tree -and
        $blocked.error -match 'incident retry') 'Reconcile lost the interrupted install.'
    $childRecord=Read-FactoryJson "$job/installation-validation-2-process.json"
    Assert-Recovery (Test-FactoryRecordedProcess $childRecord) 'Expected validation to outlive its parent.'
    Assert-Refused 'still active'
    Set-Signal finish
    Wait-Fixture {-not (Test-FactoryRecordedProcess $childRecord)} 'validation child exit'
    Assert-Refused 'approval' {param($r) $r.reviews[0].verdict='needs-human'}
    Assert-Refused 'validated attempt' {param($r) $r.installation.patchHash='0'*64}
    Assert-Refused 'worktree, base or policy' {param($r) $r.installation.worktree=$source}
    Assert-Refused 'worktree, base or policy' {param($r) $r.installation.sourceHead='0'*40}
    $policyBytes=[IO.File]::ReadAllBytes($paths.policy)
    $policy=Read-FactoryJson $paths.policy
    $policy.timeoutSeconds++
    Write-FactoryJsonAtomic $paths.policy $policy
    Assert-Refused 'worktree, base or policy'
    [IO.File]::WriteAllBytes($paths.policy,$policyBytes)
    $bytes=[IO.File]::ReadAllBytes($snapshot.patchPath)
    [IO.File]::AppendAllText($snapshot.patchPath,'altered')
    Assert-Refused 'validation receipt'
    [IO.File]::WriteAllBytes($snapshot.patchPath,$bytes)
    Invoke-FixtureGit worktree lock $tree
    try {Assert-Refused 'Unrecognized installation worktree'} finally {Invoke-FixtureGit worktree unlock $tree}
    $file=Join-Path $tree 'scripts/value.ps1'
    [IO.File]::WriteAllText($file,'# keep local changes')
    Assert-Refused 'modified'
    Assert-Recovery ([IO.File]::ReadAllText($file) -ceq '# keep local changes') 'Retry overwrote local work.'
    [IO.File]::WriteAllText($file,'# fixed')
    foreach($extra in 'untracked.txt','ignored.tmp'){
        [IO.File]::WriteAllText("$tree/$extra",'mine')
        Assert-Refused 'unexpected files'
        Remove-Item -LiteralPath "$tree/$extra"
    }
    $savedReceipt=[IO.File]::ReadAllText($progressPath)
    $retry=Invoke-FixtureRetry
    $done=Read-FactoryJson $path
    Assert-Recovery ($retry.installed -and $done.status -eq 'resolved' -and $done.attempts -eq 1 -and
        $done.attemptId -ceq $ready.attemptId -and $done.result.patchHash -ceq $snapshot.patchHash -and
        $done.reviewApprovedAt -ceq $running.reviewApprovedAt -and $done.installationHistory.Count -eq 1 -and
        $done.installationHistory[0].installationId -ceq $running.installation.installationId -and
        $done.installationHistory[0].status -eq 'interrupted' -and $done.result.installedCommit -ceq (Invoke-FixtureGit rev-parse HEAD) -and
        [IO.File]::ReadAllText("$source/scripts/value.ps1") -ceq '# fixed') "Recovery failed. $($done.error)"
    $rerun=Read-FactoryJson (Join-Path $done.installation.jobDirectory 'installation-validation.json')
    Assert-Recovery ($rerun.scripts.Count -eq 2 -and $rerun.scripts[1].status -eq 'passed' -and
        [IO.File]::ReadAllText("$fixture/installs") -ceq 'xx' -and [IO.File]::ReadAllText($progressPath) -ceq $savedReceipt) 'Incomplete validation was skipped or old evidence lost.'

    $supersede=Start-Supersede
    Invoke-FixtureGit commit --allow-empty -qm advance
    Complete-StaleSupersede $supersede 'advanced during verification'
    Assert-Recovery ((Read-FactoryJson $oldPath).status -eq 'needs-human') 'Supersede accepted a stale HEAD.'
    Set-Signal fail
    $failId=New-FixtureIncident fail
    $failed=Invoke-FactoryIncidentRepair $env:CLAUDE_FACTORY_HOME $failId -RepairInvoker {
        param($request)
        [IO.File]::WriteAllText("$($request.worktree)/scripts/value.ps1",'# another change')
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Unverified.'}
    }
    $record=Read-FactoryJson (Join-Path $paths.queue "$failId.json")
    Assert-Recovery ($failed.status -eq 'failed' -and -not $record.result -and -not (Get-FactoryNestedValue $record 'reviewRequest') -and
        $record.validationProgress.scripts[0].exitCode -eq 7) 'An actual failed test became eligible for review.'
    Write-Output 'Queue timeout, stale verification and interrupted installation recovery passed.'
} finally {
    foreach($name in 'verified','continue','complete','finish'){Set-Signal $name}
    foreach($child in $children){
        if(-not $child.HasExited -and -not $child.WaitForExit(5000)){$child.Kill($true)}
        $child.Dispose()
    }
    $env:CLAUDE_FACTORY_HOME=$savedHome
}
