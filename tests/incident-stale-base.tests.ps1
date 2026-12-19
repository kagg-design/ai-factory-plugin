#requires -Version 7.6
param([Parameter(Mandatory)][string]$PluginRoot)

$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/factory-incidents.ps1')
function Assert-StaleBase([bool]$Condition,[string]$Message) { if(-not $Condition){throw $Message} }
$fixture=[IO.Directory]::CreateTempSubdirectory('factory-stale-base-').FullName
$priorHome=$env:CLAUDE_FACTORY_HOME
try {
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'runtime'
    $source=Join-Path $fixture 'source'
    $null=New-Item -ItemType Directory -Path "$source/scripts","$source/tests","$source/docs/tasks"
    function Invoke-SourceGit {
        $output=& git -C $source @args
        if($LASTEXITCODE){throw "Fixture Git failure: $args"}
        $output
    }
    Invoke-SourceGit init -q -b main
    Invoke-SourceGit config user.name Fixture
    Invoke-SourceGit config user.email fixture@example.invalid
    Invoke-SourceGit config commit.gpgsign false
    Invoke-SourceGit config core.autocrlf false
    Write-FactoryJsonAtomic "$source/MANIFEST.json" @{name='ai-factory-plugin'}
    [IO.File]::WriteAllText("$source/factory.ps1",'# Fixture')
    $baseline=((1..10 | ForEach-Object {"# stable $_"}) -join "`n")+"`n# broken`n"
    $fixed=$baseline.Replace('broken','repaired')
    $value="$source/scripts/value.ps1"
    [IO.File]::WriteAllText($value,$baseline)
    [IO.File]::WriteAllText("$source/tests/value.tests.ps1",@'
param($PluginRoot)
if(-not ([IO.File]::ReadAllText("$PluginRoot/scripts/value.ps1")).Contains('# repaired')){throw 'Missing fix'}
'@)
    [IO.File]::WriteAllText("$source/docs/tasks/TASK-value.md",'Repair the value.')
    Invoke-SourceGit add .
    Invoke-SourceGit commit -qm fixture
    $origins=foreach($name in 'one','two'){
        $repo=Join-Path $fixture $name
        git init -q $repo
        & "$PluginRoot/scripts/project-context.ps1" -Repository $repo -Initialize | ConvertFrom-Json -DateKind String
    }
    $homePath=$origins[0].runtimeHome
    function Set-FixtureBudget([int]$Limit) {
        Write-FactoryJsonAtomic "$fixture/policy.json" @{
            version=1;enabled=$true;sourceRepository=$source;autoInstall=$true;autoDispatch=$false
            codexCommand='unused';maxAttempts=$Limit;timeoutSeconds=60;validationScripts=@('tests/value.tests.ps1')
        }
        $null=Set-FactoryIncidentPolicy $origins[0] "$fixture/policy.json"
    }
    Set-FixtureBudget 2
    $report=[pscustomobject]@{version=1;component='runtime';errorCode='stale-base';summary='Value broken';observed='Broken.';expected='Repaired.';reproduction='Run fixture.';evidenceReferences=@();existingReport='docs/tasks/TASK-value.md'}
    $id=(Add-FactoryIncident $origins[0] $report).id
    Assert-StaleBase (Add-FactoryIncident $origins[1] $report).duplicate 'Second origin did not attach.'
    function Read-Attempt { Read-FactoryJson (Join-Path (Get-FactoryIncidentPaths $homePath).queue "$id.json") }
    function Approve-Attempt($Record,$Origin) {
        Write-FactoryJsonAtomic "$fixture/review.json" @{version=1;attemptId=$Record.attemptId;patchHash=$Record.result.patchHash;verdict='approved';summary='Fixture approved.';restartScope='none';restartReason=''}
        Submit-FactoryIncidentReview $Origin $id "$fixture/review.json"
    }
    function Invoke-Retry {
        Invoke-FactoryNativeProcess pwsh @('-NoProfile','-File',"$PluginRoot/scripts/incident-control.ps1",'-Repository',$source,'-Action','retry','-Id',$id) -TimeoutSeconds 60
    }
    $first=Invoke-FactoryIncidentRepair $homePath $id -RepairInvoker {
        param($request)
        [IO.File]::WriteAllText("$($request.worktree)/scripts/value.ps1",$fixed)
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Repaired.'}
    }
    Assert-StaleBase ($first.status -eq 'ready-for-review') "First validation failed: $($first.error)"
    $original=Read-Attempt
    $null=Approve-Attempt $original $origins[0]
    $prefix="# independent edit`n"
    [IO.File]::WriteAllText($value,$prefix+$baseline)
    Invoke-SourceGit commit -qam advance
    $advanced=Invoke-SourceGit rev-parse HEAD
    $null=Approve-Attempt $original $origins[1]
    $blocked=Read-Attempt
    Assert-StaleBase ($blocked.status -eq 'needs-human' -and $blocked.installation.stalePath -ceq 'scripts/value.ps1' -and
        (Invoke-SourceGit rev-parse HEAD) -ceq $advanced) "Combined bytes installed or misclassified: $($blocked.error)"

    Set-FixtureBudget 1
    Assert-StaleBase ((Invoke-Retry).exitCode -ne 0) 'Exhausted attempt budget accepted.'
    Set-FixtureBudget 2
    [IO.File]::WriteAllText($value,$baseline)
    Assert-StaleBase ((Invoke-Retry).exitCode -ne 0) 'Dirty main accepted.'
    [IO.File]::WriteAllText($value,$prefix+$baseline.Replace('broken','conflict'))
    Invoke-SourceGit commit -qam conflict
    $conflict=Invoke-Retry
    Assert-StaleBase ($conflict.exitCode -ne 0 -and $conflict.output -match 'conflicts with current') 'Overlapping edits accepted.'
    [IO.File]::WriteAllText($value,$prefix+$baseline)
    Invoke-SourceGit commit -qam 'Restore clean advance'
    $advanced=Invoke-SourceGit rev-parse HEAD
    $candidate="$($original.worktree)/scripts/value.ps1"
    [IO.File]::AppendAllText($candidate,"# altered`n")
    Assert-StaleBase ((Invoke-Retry).exitCode -ne 0) 'Altered candidate accepted.'
    [IO.File]::WriteAllText($candidate,$fixed)
    $retained=Read-Attempt
    Assert-StaleBase ($retained.attempts -eq 1 -and $retained.attemptId -ceq $original.attemptId -and
        $retained.status -eq 'needs-human') 'Refused retries consumed the remaining attempt.'
    $retry=Invoke-Retry
    Assert-StaleBase ($retry.exitCode -eq 0) "Retry failed: $($retry.output)"
    $queued=Read-Attempt
    $old=$queued.reviewHistory[0]
    Assert-StaleBase ($queued.status -eq 'queued' -and $queued.baseCommit -ceq $advanced -and
        $old.baseCommit -ceq $original.baseCommit -and $old.attemptId -ceq $original.attemptId -and
        $old.installation.status -eq 'failed' -and $old.installation.worktree -ceq $blocked.installation.worktree -and
        $old.reviews.Count -eq 2 -and $old.result.patchHash -ceq $original.result.patchHash -and
        (Test-Path -LiteralPath $old.result.patchPath) -and (Test-Path -LiteralPath $old.installation.worktree) -and
        -not $queued.PSObject.Properties['installation'] -and -not $queued.PSObject.Properties['reviewApprovedAt']) 'Failed attempt or approval isolation lost.'

    $replay=Invoke-FactoryIncidentRepair $homePath $id
    Assert-StaleBase ($replay.status -eq 'ready-for-review') "Rebuild failed: $($replay.error)"
    $new=Read-Attempt
    Assert-StaleBase ($new.attempts -eq 2 -and $new.attemptId -cne $original.attemptId -and
        $new.result.patchHash -cne $original.result.patchHash -and $new.result.validation[0].status -eq 'passed' -and
        $new.validationReceiptPath -cne $old.validationReceiptPath -and $new.reviews.Count -eq 0 -and
        $new.reviewRequest.origins.Count -eq 2 -and $new.reviewRequest.patchHash -ceq $new.result.patchHash -and
        [IO.File]::ReadAllText("$($new.worktree)/scripts/value.ps1") -ceq ($prefix+$fixed)) 'Replacement did not pass independent validation on the new base.'
    $refused=$false
    try { $null=Approve-Attempt $original $origins[0] } catch { $refused=$_.Exception.Message -match 'stale' }
    Assert-StaleBase $refused 'Original approval still valid.'
    $one=Approve-Attempt $new $origins[0]
    Assert-StaleBase (-not $one.installRequested -and (Invoke-SourceGit rev-parse HEAD) -ceq $advanced) 'One approval installed the replacement.'
    $null=Approve-Attempt $new $origins[1]
    $done=Read-Attempt
    Assert-StaleBase ($done.status -eq 'resolved' -and $done.result.installed -and $done.reviewHistory.Count -eq 1 -and
        (Invoke-SourceGit rev-parse HEAD) -ceq $done.result.installedCommit -and
        [IO.File]::ReadAllText($value) -ceq ($prefix+$fixed)) "Revalidated installation failed: $($done.error)"
    Write-Output 'Stale incident base recovered with a new validation and two fresh approvals.'
} finally {
    $env:CLAUDE_FACTORY_HOME=$priorHome
}
