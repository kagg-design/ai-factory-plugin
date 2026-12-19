#requires -Version 7.6
param([Parameter(Mandatory)][string]$PluginRoot)

$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/factory-incidents.ps1')
. (Join-Path $PluginRoot 'scripts/publication-ci.ps1')
function Assert-Push([bool]$Condition,[string]$Message) { if(-not $Condition){throw $Message} }
function Invoke-FixtureGit([string]$Repo) {
    $out=& git -C $Repo @args
    if($LASTEXITCODE){throw "Fixture Git failure: $args"}
    $out
}
$fixture=[IO.Directory]::CreateTempSubdirectory('factory-push-').FullName
$source=Join-Path $fixture 'source'
$bare=Join-Path $fixture 'origin.git'
$previousHome=$env:CLAUDE_FACTORY_HOME
$gitEnvironment=@{}
try {
    # Never inherit a parent repository's index or administrative directory.
    foreach($key in 'GIT_DIR','GIT_WORK_TREE','GIT_COMMON_DIR','GIT_INDEX_FILE','GIT_OBJECT_DIRECTORY','GIT_ALTERNATE_OBJECT_DIRECTORIES'){
        if(Test-Path -LiteralPath "Env:$key"){
            $gitEnvironment[$key]=[Environment]::GetEnvironmentVariable($key)
            Remove-Item -LiteralPath "Env:$key"
        }
    }
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'runtime'
    $null=New-Item -ItemType Directory -Path "$source/scripts","$source/tests","$source/docs/tasks"
    Invoke-FixtureGit $source init -q -b main
    Invoke-FixtureGit $source config user.name Fixture
    Invoke-FixtureGit $source config user.email fixture@example.invalid
    Invoke-FixtureGit $source config commit.gpgsign false
    Invoke-FixtureGit $source config core.autocrlf false
    Write-FactoryJsonAtomic "$source/MANIFEST.json" @{name='ai-factory-plugin'}
    [IO.File]::WriteAllText("$source/factory.ps1",'# Fixture')
    [IO.File]::WriteAllText("$source/scripts/value.ps1",'# initial')
    [IO.File]::WriteAllText("$source/tests/value.tests.ps1",'param($PluginRoot) if((Get-Content "$PluginRoot/scripts/value.ps1") -notmatch "fixed"){throw "Missing repair"}')
    [IO.File]::WriteAllText("$source/docs/tasks/TASK-push.md",'Repair the fixture.')
    Invoke-FixtureGit $source add .
    Invoke-FixtureGit $source commit -qm initial
    Invoke-FixtureGit $fixture init --bare -q -b main $bare
    Invoke-FixtureGit $source remote add upstream $bare
    Invoke-FixtureGit $source push -q upstream refs/heads/main:refs/heads/main
    $initial=Invoke-FixtureGit $bare rev-parse main
    $context=& "$PluginRoot/scripts/project-context.ps1" -Repository $source -Initialize | ConvertFrom-Json -DateKind String
    $config=Read-FactoryJson $context.configPath
    $config.remote='upstream';$config.developmentBranch='main'
    Write-FactoryJsonAtomic $context.configPath $config
    $runtime=$context.runtimeHome
    $paths=Get-FactoryIncidentPaths $runtime
    $policyPath=Join-Path $fixture 'policy.json'
    $policy=[ordered]@{
        version=1;enabled=$true;sourceRepository=$source;autoInstall=$true;autoDispatch=$false
        timeoutSeconds=60;maxAttempts=1;codexCommand='unused';validationScripts=@('tests/value.tests.ps1')
    }
    function Set-PushPolicy {
        Write-FactoryJsonAtomic $policyPath $policy
        Set-FactoryIncidentPolicy $context $policyPath
    }
    function Invoke-PushRepair([string]$Name,[switch]$Manual) {
        $report=[pscustomobject]@{
            version=1;component='publication';errorCode=$Name;summary="Repair $Name";observed='Broken.'
            expected='Fixed.';reproduction='Run fixture.';evidenceReferences=@();existingReport='docs/tasks/TASK-push.md'
        }
        $id=(Add-FactoryIncident $context $report).id
        $candidate=Invoke-FactoryIncidentRepair $runtime $id -RepairInvoker {
            param($request)
            [IO.File]::WriteAllText("$($request.worktree)/scripts/value.ps1","# fixed $($request.incident.errorCode)")
            Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Fixed.'}
        }
        Assert-Push ($candidate.status -eq 'ready-for-review') "Candidate failed: $($candidate.error)"
        $path=Join-Path $paths.queue "$id.json"
        $record=Read-FactoryJson $path
        $receipt=Join-Path $fixture "$Name.json"
        if($Manual){
            Invoke-FixtureGit $source apply --index $record.result.patchPath
            Invoke-FixtureGit $source commit -qm "Manual $Name"
            Write-FactoryJsonAtomic $receipt @{patchHash=$record.result.patchHash;installedCommit=(Invoke-FixtureGit $source rev-parse HEAD);restartScope='none';restartReason=''}
            $null=Resolve-FactoryIncident $context $id $receipt
            Assert-Push (Resolve-FactoryIncident $context $id $receipt).alreadyResolved 'Manual resolution was not idempotent.'
        }else{
            Write-FactoryJsonAtomic $receipt @{version=1;attemptId=$record.attemptId;patchHash=$record.result.patchHash;verdict='approved';summary='Verified.';restartScope='none';restartReason=''}
            $null=Submit-FactoryIncidentReview $context $id $receipt
        }
        $done=Read-FactoryJson $path
        Assert-Push ($done.status -eq 'resolved' -and $done.result.installed -and
            $done.result.installedCommit -ceq (Invoke-FixtureGit $source rev-parse HEAD)) "Installation failed: $($done.error)"
        if($policy['autoPush']){
            $saved=Read-FactoryJson (Join-Path $paths.root "jobs/$id/$($record.attemptId)/installation-receipt.json")
            Assert-Push ($saved.pushStatus -ceq $done.result.pushStatus -and $saved.remote -ceq 'upstream' -and
                $saved.pushReason -ceq $done.result.pushReason) 'Receipt differs from the resolution.'
            if($saved.pushStatus -eq 'pushed'){
                Assert-Push ($saved.pushedCommit -ceq $done.result.installedCommit -and
                    $saved.pushedAt -ceq $done.result.pushedAt -and $saved.pushedAt) 'Missing verified push receipt.'
            }
        }
        return $done
    }
    function Assert-PushNotice([string]$Status) {
        $notice=Get-FactorySourcePublicationIssue $context $config
        Assert-Push ($notice.status -eq $Status -and $notice.reason.Contains('git push upstream refs/heads/main:refs/heads/main') -and
            $notice.command -notmatch 'push') 'Missing safe operator fallback.'
    }
    Assert-Push (-not (Set-PushPolicy).autoPush) 'Missing option must default to off.'
    $null=Invoke-PushRepair 'default-off'
    Assert-Push ((Invoke-FixtureGit $bare rev-parse main) -ceq $initial) 'Absent policy pushed a repair.'
    Assert-PushNotice 'ahead'
    foreach($invalid in 'false',1,$null){
        $policy.autoPush=$invalid
        $rejected=$false
        try { $null=Set-PushPolicy } catch { $rejected=$_.Exception.Message -match 'autoPush must be a boolean' }
        Assert-Push $rejected 'Non-boolean autoPush accepted.'
    }
    $policy.autoPush=$false
    $null=Set-PushPolicy
    $null=Invoke-PushRepair 'explicit-off'
    Assert-Push ((Invoke-FixtureGit $bare rev-parse main) -ceq $initial) 'Disabled policy pushed a repair.'
    Assert-PushNotice 'ahead'
    $policy.autoPush=$true
    Assert-Push (Set-PushPolicy).autoPush 'Explicit opt-in lost.'
    # Simulate the CI identity only. All traffic still uses the disposable bare remote.
    $published=& {
        function Get-FactoryCiRepository { 'fixtures/repair' }
        Invoke-PushRepair 'auto-success'
    }
    Assert-Push ($published.result.pushStatus -eq 'pushed' -and $published.result.pushedCommit -ceq (Invoke-FixtureGit $bare rev-parse main) -and
        -not (Get-FactorySourcePublicationIssue $context $config)) "Push or verification failed: $($published.result.pushReason)"
    $journal=Read-FactoryCiJournal $context
    Assert-Push ($journal.entries.Count -eq 1 -and $journal.entries[0].sha -ceq $published.result.pushedCommit -and
        $journal.entries[0].branch -ceq 'main' -and $journal.entries[0].status -eq 'pending') 'Verified repair was not registered with CI.'
    Write-Output 'Default-off policy, strict booleans, automatic push and CI registration passed.'
    # A fake Git timeout at the network boundary must never fail local resolution.
    $failure=& {
        $native=${function:Invoke-FactoryNativeProcess}
        $script:pushCalls=0
        function Invoke-FactoryNativeProcess {
            param($Command,$Arguments,$WorkingDirectory,$Environment,$TimeoutSeconds,
                [switch]$KillProcessTreeOnTimeout,[switch]$ReturnOnTimeout,$StandardInputText)
            if($Command -eq 'git' -and 'push' -cin $Arguments){
                $script:pushCalls++
                if($Environment.GIT_TERMINAL_PROMPT -cne '0' -or $Environment.GIT_SSH_COMMAND -notmatch 'BatchMode=yes' -or
                    $TimeoutSeconds -le 0 -or $TimeoutSeconds -gt 30 -or -not $KillProcessTreeOnTimeout -or -not $ReturnOnTimeout -or
                    ($Arguments[-3..-1] -join ' ') -cne 'push upstream refs/heads/main:refs/heads/main' -or
                    ($Arguments -match '^--(force|no-verify)')){throw 'Wrong push invocation.'}
                return [pscustomobject]@{timedOut=$true;exitCode=$null;output='private-auth-detail';stderr='private-auth-detail'}
            }
            & $native @PSBoundParameters
        }
        Invoke-PushRepair 'timeout'
    }
    Assert-Push ($script:pushCalls -eq 1 -and $failure.result.pushStatus -eq 'failed' -and
        $failure.result.pushReason -match 'timed out' -and ($failure | ConvertTo-Json -Depth 20) -notmatch 'private-auth-detail' -and
        (Invoke-FixtureGit $bare rev-parse main) -ceq $published.result.installedCommit) 'Timeout was retried, leaked output or changed the remote.'
    Assert-PushNotice 'ahead'
    & {
        function Get-FactoryCiRepository { 'fixtures/repair' }
        function Get-FactoryCiStatus { [pscustomobject]@{blocked=$true} }
        $blocked=Invoke-FactoryIncidentPush $context (Read-FactoryJson $policyPath) $failure $runtime
        Assert-Push ($blocked.pushStatus -eq 'skipped' -and $blocked.pushReason -match 'CI is blocked' -and
            (Invoke-FixtureGit $bare rev-parse main) -ceq $published.result.installedCommit) 'Blocked CI permitted a push.'
    }
    $catchUp=Invoke-PushRepair 'catch-up'
    Assert-Push ($catchUp.result.pushStatus -eq 'pushed' -and (Invoke-FixtureGit $bare rev-parse main) -ceq $catchUp.result.installedCommit -and
        (Invoke-FixtureGit $bare rev-parse 'main^') -ceq $failure.result.installedCommit) 'Later push did not cover both verified repairs.'
    $manual=Invoke-PushRepair 'manual' -Manual
    Assert-Push ($manual.result.pushStatus -eq 'pushed' -and (Invoke-FixtureGit $bare rev-parse main) -ceq $manual.result.installedCommit) 'Manual resolution did not publish.'
    Write-Output 'Bounded push timeout, catch-up and manual resolution passed.'

    $hooks=New-Item -ItemType Directory -Path (Join-Path $fixture 'reject-hooks')
    $hook=Join-Path $hooks.FullName 'pre-push'
    [IO.File]::WriteAllText($hook,"#!/bin/sh`necho private-hook-info >&2`nexit 1`n",[Text.UTF8Encoding]::new($false))
    if(-not $IsWindows){[IO.File]::SetUnixFileMode($hook,[IO.UnixFileMode]'UserRead,UserWrite,UserExecute')}
    Invoke-FixtureGit $source config core.hooksPath $hooks.FullName
    $rejected=Invoke-PushRepair 'hook-rejected' -Manual
    Assert-Push ($rejected.result.pushStatus -eq 'failed' -and $rejected.result.pushReason -match 'rejected' -and
        ($rejected | ConvertTo-Json -Depth 20) -notmatch 'private-hook-info' -and
        (Invoke-FixtureGit $bare rev-parse main) -ceq $manual.result.installedCommit) 'Push bypassed the hook or leaked its output.'
    Assert-PushNotice 'ahead'
    Invoke-FixtureGit $source config --unset core.hooksPath
    $mismatch=& {
        $native=${function:Invoke-FactoryNativeProcess}
        function Invoke-FactoryNativeProcess {
            param($Command,$Arguments,$WorkingDirectory,$Environment,$TimeoutSeconds,
                [switch]$KillProcessTreeOnTimeout,[switch]$ReturnOnTimeout,$StandardInputText)
            if($Command -eq 'git' -and 'ls-remote' -cin $Arguments){
                return [pscustomobject]@{exitCode=0;stdout="$initial$([char]9)refs/heads/main"}
            }
            & $native @PSBoundParameters
        }
        Invoke-PushRepair 'verify-mismatch' -Manual
    }
    $expectedRemote=Invoke-FixtureGit $bare rev-parse main
    Assert-Push ($expectedRemote -ceq $mismatch.result.installedCommit -and $mismatch.result.pushStatus -eq 'failed' -and
        $mismatch.result.pushReason -match 'differs' -and -not $mismatch.result.PSObject.Properties['pushedCommit']) 'Unverified push reported success.'
    Write-Output 'Pre-push hook rejection and remote verification mismatch passed.'

    & {
        $application=[pscustomobject]@{repositoryRoot=$fixture;pluginRoot=$source}
        $script:attempted=$false
        function Invoke-FactoryNativeProcess { $script:attempted=$true;throw 'Application must not run Git.' }
        $skip=Invoke-FactoryIncidentPush $application (Read-FactoryJson $policyPath) $manual $runtime
        Assert-Push ($skip.pushStatus -eq 'skipped' -and -not $skip.remote -and -not $script:attempted) 'Ordinary application reached publication.'
    }
    Invoke-FixtureGit $source commit --allow-empty -qm 'Independent operator change'
    $older=Invoke-FactoryIncidentPush $context (Read-FactoryJson $policyPath) $mismatch $runtime
    Assert-Push ($older.pushStatus -eq 'skipped' -and $older.pushReason -match 'at the installed commit') 'Older repair passed the HEAD check.'
    $mixed=Invoke-PushRepair 'unrecorded'
    Assert-Push ($mixed.result.pushStatus -eq 'skipped' -and $mixed.result.pushReason -match 'without a verified' -and
        (Invoke-FixtureGit $bare rev-parse main) -ceq $expectedRemote) 'An operator commit was published.'
    Assert-PushNotice 'ahead'
    # Publish the fixture history explicitly, then advance only the bare remote.
    Invoke-FixtureGit $source push -q upstream refs/heads/main:refs/heads/main
    $peer=Join-Path $fixture 'peer'
    Invoke-FixtureGit $fixture clone -q $bare $peer
    Invoke-FixtureGit $peer -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit --allow-empty -qm concurrent
    Invoke-FixtureGit $peer push -q origin refs/heads/main:refs/heads/main
    $concurrent=Invoke-FixtureGit $bare rev-parse main
    $split=Invoke-PushRepair 'diverged'
    Assert-Push ($split.result.pushStatus -eq 'skipped' -and $split.result.pushReason -match 'ancestor' -and
        (Invoke-FixtureGit $bare rev-parse main) -ceq $concurrent) 'Diverged remote was overwritten.'
    Assert-PushNotice 'diverged'
    [IO.File]::WriteAllText("$source/dirty.txt",'Untracked operator changes.')
    $dirty=Invoke-FactoryIncidentPush $context (Read-FactoryJson $policyPath) $split $runtime
    Assert-Push ($dirty.pushStatus -eq 'skipped' -and $dirty.pushReason -match 'must be clean') 'Dirty checkout passed publication checks.'
    Write-Output 'CI blocking, application isolation, checkout guards, mixed history and divergent history passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME=$previousHome
    foreach($key in $gitEnvironment.Keys){[Environment]::SetEnvironmentVariable($key,$gitEnvironment[$key])}
}
