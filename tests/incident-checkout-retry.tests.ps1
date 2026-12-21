#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/factory-incidents.ps1')

function Assert-Checkout([bool]$Condition,[string]$Message) {
    if(-not $Condition){throw $Message}
}
function Invoke-SourceGit {
    $out=& git -C $source @args
    if($LASTEXITCODE){throw "Fixture Git failure: $args"}
    $out
}
function Set-FixturePolicy([int]$Limit=2,[bool]$AutoInstall=$true) {
    Write-FactoryJsonAtomic "$fixture/policy.json" @{
        version=1;enabled=$true;sourceRepository=$source;maxAttempts=$Limit;timeoutSeconds=60
        autoDispatch=$false;autoInstall=$AutoInstall;autoPush=$false;notifyInCodex=$false
        validationScripts=@('tests/value.tests.ps1')
    }
    $null=Set-FactoryIncidentPolicy $origins[0] "$fixture/policy.json"
}
function Invoke-CheckoutRetry {
    & "$PluginRoot/scripts/incident-control.ps1" -Repository $source -Action retry -Id $id
}
function Assert-Refused([string]$Reason,[scriptblock]$Change) {
    $record=Read-FactoryJson $path
    try {
        if($Change){
            & $Change $record
            Write-FactoryJsonAtomic $path $record
        }
        $before=[IO.File]::ReadAllText($path)
        $failure=''
        try { $null=Invoke-CheckoutRetry } catch { $failure=$_.Exception.Message }
        Assert-Checkout ($failure -match $Reason) "Expected refusal '$Reason', got '$failure'."
        Assert-Checkout ($before -ceq [IO.File]::ReadAllText($path)) 'Refused retry changed the incident.'
    } finally {
        if($Change){Write-FactoryJsonAtomic $path $blocked}
    }
}

$fixture=[IO.Directory]::CreateTempSubdirectory('retry-git-').FullName
$savedHome=$env:CLAUDE_FACTORY_HOME
try {
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'home'
    $source=Join-Path $fixture 'source'
    $null=New-Item -ItemType Directory -Path "$source/scripts","$source/tests","$source/docs/tasks"
    Invoke-SourceGit init -q -b main
    Invoke-SourceGit config user.name Fixture
    Invoke-SourceGit config user.email fixture@example.invalid
    Invoke-SourceGit config commit.gpgsign false
    Invoke-SourceGit config core.autocrlf false
    Write-FactoryJsonAtomic "$source/MANIFEST.json" @{name='ai-factory-plugin'}
    [IO.File]::WriteAllText("$source/factory.ps1",'# Fixture')
    $value="$source/scripts/value.ps1"
    [IO.File]::WriteAllText($value,'# broken')
    $cases=@('dirty','wrong-branch','late')
    foreach($name in $cases){[IO.File]::WriteAllText("$source/docs/tasks/TASK-$name.md","Fix $name")}
    [IO.File]::WriteAllText("$source/tests/value.tests.ps1",@'
param($PluginRoot)
if(-not ([IO.File]::ReadAllText("$PluginRoot/scripts/value.ps1")).StartsWith('# fixed')){throw 'Missing fix'}
$fixture=Split-Path -Parent $env:CLAUDE_FACTORY_HOME
if(Test-Path -LiteralPath "$fixture/dirty-during-validation"){
    [IO.File]::WriteAllText("$fixture/source/untracked.txt",'late')
}
'@)
    Invoke-SourceGit add .
    Invoke-SourceGit commit -qm fixture
    $origins=foreach($name in 'one','two'){
        git init -q "$fixture/$name"
        & "$PluginRoot/scripts/project-context.ps1" -Repository "$fixture/$name" -Initialize | ConvertFrom-Json -DateKind String
    }
    Set-FixturePolicy
    $paths=Get-FactoryIncidentPaths $env:CLAUDE_FACTORY_HOME
    foreach($case in $cases){
        $report=[pscustomobject]@{
            version=1;component='runtime';errorCode="checkout-$case";summary="Fix $case";observed='Broken.'
            expected='Fixed.';reproduction='Run fixture.';evidenceReferences=@();existingReport="docs/tasks/TASK-$case.md"
        }
        $id=(Add-FactoryIncident $origins[0] $report).id
        Assert-Checkout (Add-FactoryIncident $origins[1] $report).duplicate 'Second origin did not attach.'
        $path=Join-Path $paths.queue "$id.json"
        $attempt=Invoke-FactoryIncidentRepair $env:CLAUDE_FACTORY_HOME $id -RepairInvoker {
            param($request)
            [IO.File]::WriteAllText("$($request.worktree)/scripts/value.ps1","# fixed $case")
            Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Repaired.'}
        }
        Assert-Checkout ($attempt.status -eq 'ready-for-review') "Validation failed: $($attempt.error)"
        $original=Read-FactoryJson $path
        Write-FactoryJsonAtomic "$fixture/review.json" @{
            version=1;attemptId=$original.attemptId;patchHash=$original.result.patchHash;verdict='approved'
            summary='Fixture approved.';restartScope='none';restartReason=''
        }
        $null=Submit-FactoryIncidentReview $origins[0] $id "$fixture/review.json"
        switch($case){
            'dirty' { [IO.File]::WriteAllText("$source/untracked.txt",'dirty') }
            'wrong-branch' { Invoke-SourceGit switch -qc feature }
            'late' { [IO.File]::WriteAllText("$fixture/dirty-during-validation",'once') }
        }
        $null=Submit-FactoryIncidentReview $origins[1] $id "$fixture/review.json"
        $blocked=Read-FactoryJson $path
        Assert-Checkout ($blocked.status -eq 'needs-human' -and $blocked.installation.error -match 'clean Factory main') "Unexpected refusal: $($blocked.error)"
        if($case -eq 'late'){
            Assert-Checkout ($blocked.installation.worktree -and (Test-Path $blocked.installation.worktree)) 'Expected an integration worktree.'
            Remove-Item -LiteralPath "$source/untracked.txt"
            Assert-Refused 'Retry requires'
            Assert-Checkout ((Invoke-SourceGit rev-parse HEAD) -ceq $original.baseCommit) 'Late failure moved main.'
            continue
        }
        Assert-Checkout ($blocked.installation.failureStage -ceq 'initial-checkout' -and -not $blocked.installation.worktree) 'Initial check was not identified.'
        if($case -eq 'dirty'){
            # Exercise the pre-existing receipt format, with no stage or stalePath.
            $blocked.installation.PSObject.Properties.Remove('failureStage')
            Write-FactoryJsonAtomic $path $blocked
        }
        Assert-Refused 'clean Factory main'
        if($case -eq 'wrong-branch'){
            Invoke-SourceGit switch -q main
        }else{
            Remove-Item -LiteralPath "$source/untracked.txt"
            Set-FixturePolicy 1
            Assert-Refused 'budget'
            Set-FixturePolicy 2 $false
            Assert-Refused 'installation is disabled'
            Set-FixturePolicy
            Assert-Refused 'Retry requires' {param($r) $r.error='Operator decision required'}
            Assert-Refused 'Retry requires' {param($r) $r.installation.PSObject.Properties.Remove('worktree')}
            Assert-Refused 'validated attempt' {param($r) $r.installation.attemptId='0'*32}
            Assert-Refused 'validated attempt' {param($r) $r.installation.patchHash='0'*64}
            Assert-Refused 'validated attempt' {param($r) $r.reviewRequest.attemptId='0'*32}
            Assert-Refused 'validated attempt' {param($r) $r.result.installed=$true}
            Assert-Refused 'validated attempt' {param($r) $r.result.validation[0].status='failed'}
            Assert-Refused 'approval' {param($r) $r.reviews[1].verdict='needs-human'}
            Assert-Refused 'approval' {param($r) $r.reviews[1].patchHash='0'*64}
            Assert-Refused 'approval' {param($r) $r.reviews[0].repository=$source}
            Assert-Refused 'approval' {param($r) $r.reviews=@($r.reviews[0])}
            $patch=$original.result.patchPath
            $bytes=[IO.File]::ReadAllBytes($patch)
            [IO.File]::AppendAllText($patch,' altered')
            Assert-Refused 'validation receipt'
            [IO.File]::WriteAllBytes($patch,$bytes)
            $candidate="$($original.worktree)/scripts/value.ps1"
            [IO.File]::AppendAllText($candidate,' altered')
            Assert-Refused 'immutable patch'
            [IO.File]::WriteAllText($candidate,"# fixed $case")
            [IO.File]::WriteAllText($value,'# conflict')
            Invoke-SourceGit commit -qam conflict
            Assert-Refused 'conflicts with current'
            [IO.File]::WriteAllText($value,'# broken')
            Invoke-SourceGit commit -qam restore
        }
        $retry=Invoke-CheckoutRetry | ConvertFrom-Json -DateKind String
        $done=Read-FactoryJson $path
        Assert-Checkout ($retry.installed -and $done.status -eq 'resolved' -and
            $done.attempts -eq 1 -and $done.attemptId -ceq $original.attemptId -and
            $done.result.patchHash -ceq $original.result.patchHash -and $done.reviews.Count -eq 2 -and
            $done.reviewApprovedAt -ceq $blocked.reviewApprovedAt -and $done.installationHistory.Count -eq 1 -and
            $done.installationHistory[0].failedAt -ceq $blocked.installation.failedAt -and
            $done.result.installedCommit -ceq (Invoke-SourceGit rev-parse HEAD) -and
            [IO.File]::ReadAllText($value) -ceq "# fixed $case") "Checkout retry did not install $case. $($done.error)"
        Assert-Refused 'Retry requires'
    }
    Write-Output 'Reviewed checkout retries passed for legacy dirty main and wrong branch. Later failures stayed blocked.'
} finally { $env:CLAUDE_FACTORY_HOME=$savedHome }
