#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$PluginRoot)

$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/factory-incidents.ps1')
function Assert-ReportInstall {param([bool]$Condition,[string]$Message) if(-not $Condition){throw $Message}}

$fixture=Join-Path ([IO.Path]::GetTempPath()) ('factory-ignored-report-'+[Guid]::NewGuid().ToString('N'))
$priorHome=$env:CLAUDE_FACTORY_HOME
try{
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'runtime'
    $source=Join-Path $fixture 'source'
    $origin=Join-Path $fixture 'origin'
    New-Item -ItemType Directory -Path $source,$origin -Force | Out-Null
    & git -C $source init -b main --quiet
    & git -C $source config user.name HumanFixture
    & git -C $source config user.email human@example.invalid
    & git -C $source config commit.gpgsign false
    New-Item -ItemType Directory -Path (Join-Path $source 'scripts'),(Join-Path $source 'tests'),(Join-Path $source 'docs/tasks'),(Join-Path $source 'maintenance') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $source '.gitignore'),"/docs/tasks/TASK-*.md`n/scripts/ignored.ps1`n")
    [IO.File]::WriteAllText((Join-Path $source 'MANIFEST.json'),'{"name":"ai-factory-plugin"}')
    [IO.File]::WriteAllText((Join-Path $source 'factory.ps1'),'# Fixture')
    [IO.File]::WriteAllText((Join-Path $source 'scripts/value.ps1'),"function Get-FixtureValue { 'broken' }")
    [IO.File]::WriteAllText((Join-Path $source 'tests/value.tests.ps1'),"param([string]`$PluginRoot)`n. (Join-Path `$PluginRoot 'scripts/value.ps1')`nif((Get-FixtureValue) -cne 'fixed'){throw 'Regression failed.'}")
    [IO.File]::WriteAllText((Join-Path $source 'maintenance/public-files.txt'),".gitignore`nMANIFEST.json`nfactory.ps1`nscripts/value.ps1`nscripts/other.ps1`nscripts/manual.ps1`ntests/value.tests.ps1`n")
    [IO.File]::WriteAllText((Join-Path $source 'maintenance/public_snapshot.py'),@'
from pathlib import Path
import subprocess
import sys

if sys.argv[1:] != ["--ref", "HEAD", "--check-only"]:
    sys.exit("Local validation must check paths and text at HEAD without requiring Gitleaks.")
root = Path(__file__).resolve().parents[1]
allowed = set((root / "maintenance/public-files.txt").read_text().splitlines())
tracked = subprocess.check_output(
    ["git", "ls-tree", "-r", "--name-only", "HEAD"], cwd=root, text=True
).splitlines()
unknown = [path for path in tracked if not path.startswith(("maintenance/", "docs/tasks/")) and path not in allowed]
if unknown:
    sys.exit(f"Public file list needs review ({len(unknown)} unclassified).")
'@)
    & git -C $source add .
    & git -C $source commit --quiet -m fixture
    Assert-ReportInstall ($LASTEXITCODE -eq 0) 'Could not initialize source fixture.'
    $reportPath=Join-Path $source 'docs/tasks/TASK-original.md'
    $unrelatedPath=Join-Path $source 'docs/tasks/TASK-unrelated.md'
    $original="Original operator report`nFull incident evidence`n"
    [IO.File]::WriteAllText($reportPath,$original)
    [IO.File]::WriteAllText($unrelatedPath,'Unrelated ignored report')
    & git -C $origin init --quiet
    $context=& (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $origin -Initialize | ConvertFrom-Json -DateKind String
    $policyPath=Join-Path $fixture 'policy.json'
    Write-FactoryJsonAtomic $policyPath @{version=1;enabled=$true;autoDispatch=$false;autoInstall=$true;sourceRepository=$source;codexCommand='unused';maxAttempts=1;timeoutSeconds=60;validationScripts=@('tests/value.tests.ps1')}
    $null=Set-FactoryIncidentPolicy $context $policyPath
    $report=[pscustomobject]@{version=1;component='publication';errorCode='ignored-report-install';summary='Fixture requires an ignored report';observed='Original report blocks installation.';expected='Candidate installs with original preserved.';reproduction='Run this fixture.';evidenceReferences=@();existingReport='docs/tasks/TASK-original.md'}
    $incident=Add-FactoryIncident $context $report
    $repair=Invoke-FactoryIncidentRepair $context.runtimeHome $incident.id -RepairInvoker {
        param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/value.ps1'),"function Get-FixtureValue { 'fixed' }")
        New-Item -ItemType Directory -Path (Join-Path $request.worktree 'docs/tasks') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $request.worktree 'docs/tasks/TASK-original.md'),'Candidate report')
        & git -C $request.worktree add -f -- docs/tasks/TASK-original.md
        if($LASTEXITCODE){throw 'Could not stage candidate report.'}
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Fixture repaired.'}
    }
    Assert-ReportInstall ($repair.status -eq 'ready-for-review') "Candidate failed: $($repair.error)"
    $receipt=Join-Path $fixture 'review.json'
    $record=@(Get-FactoryIncidents $context.runtimeHome|Where-Object id -eq $incident.id)[0]
    Write-FactoryJsonAtomic $receipt @{version=1;attemptId=$record.attemptId;patchHash=$record.result.patchHash;verdict='approved';summary='Fixture candidate approved.';restartScope='none';restartReason=''}
    $null=Submit-FactoryIncidentReview $context $incident.id $receipt
    $installed=@(Get-FactoryIncidents $context.runtimeHome|Where-Object id -eq $incident.id)[0]
    Assert-ReportInstall ($installed.status -eq 'resolved' -and $installed.result.installed) "Ignored report prevented installation: $($installed.error)"
    $backup=Join-Path (Get-FactoryIncidentPaths $context.runtimeHome).root "jobs/$($incident.id)/$($record.attemptId)/originating-report.original.md"
    $installValidation=Read-FactoryJson (Join-Path (Split-Path -Parent $backup) 'installation-validation.json')
    Assert-ReportInstall ($installValidation.stage -eq 'validation-passed' -and $installValidation.scripts[0].script -eq 'tests/value.tests.ps1') 'Installation did not rerun native validation.'
    Assert-ReportInstall ((Get-Content -LiteralPath $backup -Raw) -ceq $original) 'Original report was not preserved in incident evidence.'
    Assert-ReportInstall ((Get-Content -LiteralPath $reportPath -Raw) -ceq 'Candidate report') 'Reviewed report did not replace the original.'
    Assert-ReportInstall ((Get-Content -LiteralPath $unrelatedPath -Raw) -ceq 'Unrelated ignored report') 'Unrelated ignored report was changed.'
    & git -C $source ls-files --error-unmatch -- docs/tasks/TASK-original.md | Out-Null
    Assert-ReportInstall ($LASTEXITCODE -eq 0) 'Reviewed report was not tracked in the installation commit.'

    $report.errorCode='unrelated-ignored-candidate'
    $second=Add-FactoryIncident $context $report
    $secondRepair=Invoke-FactoryIncidentRepair $context.runtimeHome $second.id -RepairInvoker {
        param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/other.ps1'),'# Another candidate')
        New-Item -ItemType Directory -Path (Join-Path $request.worktree 'docs/tasks') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $request.worktree 'docs/tasks/TASK-unrelated.md'),'Candidate must not replace this report')
        & git -C $request.worktree add -f -- docs/tasks/TASK-unrelated.md
        if($LASTEXITCODE){throw 'Could not stage unrelated candidate report.'}
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Second candidate.'}
    }
    Assert-ReportInstall ($secondRepair.status -eq 'ready-for-review') "Second candidate failed: $($secondRepair.error)"
    $secondRecord=@(Get-FactoryIncidents $context.runtimeHome|Where-Object id -eq $second.id)[0]
    Assert-ReportInstall ($secondRecord.result.changedFiles -cnotcontains 'docs/tasks/TASK-unrelated.md') 'An unrelated ignored defect report entered the reviewed patch.'
    Assert-ReportInstall (-not ([IO.File]::ReadAllText($secondRecord.result.patchPath)).Contains('TASK-unrelated.md')) 'The reviewed patch contains an unrelated ignored defect report.'
    Write-FactoryJsonAtomic $receipt @{version=1;attemptId=$secondRecord.attemptId;patchHash=$secondRecord.result.patchHash;verdict='approved';summary='Second fixture candidate approved.';restartScope='none';restartReason=''}
    $null=Submit-FactoryIncidentReview $context $second.id $receipt
    $installedSecond=@(Get-FactoryIncidents $context.runtimeHome|Where-Object id -eq $second.id)[0]
    Assert-ReportInstall ($installedSecond.status -eq 'resolved') "The code-only candidate did not install: $($installedSecond.error)"
    Assert-ReportInstall ((Get-Content -LiteralPath $unrelatedPath -Raw) -ceq 'Unrelated ignored report') 'Installation changed an unrelated report.'

    $report.errorCode='other-ignored-candidate'
    $third=Add-FactoryIncident $context $report
    $thirdRepair=Invoke-FactoryIncidentRepair $context.runtimeHome $third.id -RepairInvoker {
        param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/other2.ps1'),'# Reviewed code')
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/ignored.ps1'),'# Ignored candidate code')
        & git -C $request.worktree add -f -- scripts/ignored.ps1
        if($LASTEXITCODE){throw 'Could not stage ignored candidate code.'}
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Third candidate.'}
    }
    Assert-ReportInstall ($thirdRepair.status -eq 'ready-for-review') "Third candidate failed: $($thirdRepair.error)"
    $thirdRecord=@(Get-FactoryIncidents $context.runtimeHome|Where-Object id -eq $third.id)[0]
    Write-FactoryJsonAtomic $receipt @{version=1;attemptId=$thirdRecord.attemptId;patchHash=$thirdRecord.result.patchHash;verdict='approved';summary='Third fixture candidate approved.';restartScope='none';restartReason=''}
    $null=Submit-FactoryIncidentReview $context $third.id $receipt
    $blocked=@(Get-FactoryIncidents $context.runtimeHome|Where-Object id -eq $third.id)[0]
    Assert-ReportInstall ($blocked.status -eq 'needs-human' -and $blocked.error.Contains('gitignored path: scripts/ignored.ps1')) 'The installation guard did not name the ignored candidate path.'

    $existingReport=$report.existingReport
    $report.existingReport=''
    $report.errorCode='public-snapshot-unclassified'
    $mirror=Add-FactoryIncident $context $report
    $mirrorRepair=Invoke-FactoryIncidentRepair $context.runtimeHome $mirror.id -RepairInvoker {
        param($request)
        [IO.File]::WriteAllText((Join-Path $request.worktree 'scripts/unlisted.ps1'),'# Not reviewed for the public mirror')
        Write-FactoryJsonAtomic $request.resultFile @{version=1;status='candidate';summary='Snapshot fixture candidate.'}
    }
    Assert-ReportInstall ($mirrorRepair.status -eq 'ready-for-review') "Mirror candidate failed: $($mirrorRepair.error)"
    $mirrorRecord=@(Get-FactoryIncidents $context.runtimeHome|Where-Object id -eq $mirror.id)[0]
    Write-FactoryJsonAtomic $receipt @{version=1;attemptId=$mirrorRecord.attemptId;patchHash=$mirrorRecord.result.patchHash;verdict='approved';summary='Mirror fixture candidate approved.';restartScope='none';restartReason=''}
    $null=Submit-FactoryIncidentReview $context $mirror.id $receipt
    $blockedMirror=@(Get-FactoryIncidents $context.runtimeHome|Where-Object id -eq $mirror.id)[0]
    Assert-ReportInstall ($blockedMirror.status -eq 'needs-human' -and $blockedMirror.error.Contains('Public mirror snapshot validation failed') -and
        $blockedMirror.error.Contains('1 unclassified') -and -not (Test-Path -LiteralPath (Join-Path $source 'scripts/unlisted.ps1'))) 'Public mirror check did not stop the installation before Factory main changed.'
    $report.existingReport=$existingReport

    # A legacy reviewed patch can still contain an extra ignored task report.
    # Manual resolution must record its omission without accepting missing code.
    $expandedValue=[IO.File]::ReadAllText((Join-Path $source 'scripts/value.ps1'))+"`n"+((1..12|ForEach-Object {"# Stable fixture line $_"}) -join "`n")+"`n"
    [IO.File]::WriteAllText((Join-Path $source 'scripts/value.ps1'),$expandedValue)
    & git -C $source add -- scripts/value.ps1
    & git -C $source commit --quiet -m 'Prepare separated candidate context'
    Assert-ReportInstall ($LASTEXITCODE -eq 0) 'Could not prepare a separated candidate context.'
    $report.errorCode='legacy-ignored-report-candidate'
    $legacy=Add-FactoryIncident $context $report
    $legacyWorktree=Join-Path $fixture 'legacy-worktree'
    & git -C $source worktree add --detach $legacyWorktree HEAD | Out-Null
    Assert-ReportInstall ($LASTEXITCODE -eq 0) 'Could not create legacy candidate worktree.'
    $extraReport='docs/tasks/TASK-extra.md'
    $valuePath=Join-Path $legacyWorktree 'scripts/value.ps1'
    $baseValue=[IO.File]::ReadAllText($valuePath)
    [IO.File]::WriteAllText($valuePath,$baseValue+"`nfunction Get-CandidateMarker { 'included' }`n")
    [IO.File]::WriteAllText((Join-Path $legacyWorktree 'scripts/manual.ps1'),'# Reviewed manual code')
    [IO.File]::WriteAllText((Join-Path $legacyWorktree $extraReport),'Ignored extra report')
    & git -C $legacyWorktree add -f -- scripts/manual.ps1 scripts/value.ps1 $extraReport
    Assert-ReportInstall ($LASTEXITCODE -eq 0) 'Could not stage legacy candidate fixture.'
    $legacyFiles=@('docs/tasks/TASK-extra.md','scripts/manual.ps1','scripts/value.ps1')
    $legacyDiff=Invoke-FactoryNativeProcess git (@('-c','diff.noprefix=false','-C',$legacyWorktree,'diff','--src-prefix=a/','--dst-prefix=b/','--binary','HEAD','--')+$legacyFiles)
    Assert-ReportInstall (-not $legacyDiff.exitCode -and $legacyDiff.stdout.Contains('TASK-extra.md')) 'Legacy candidate patch is incomplete.'
    $legacyPatch=Join-Path $fixture 'legacy-candidate.patch'
    [IO.File]::WriteAllText($legacyPatch,$legacyDiff.stdout+"`n",(New-Object Text.UTF8Encoding($false)))
    $legacyHash=(Get-FileHash -LiteralPath $legacyPatch -Algorithm SHA256).Hash.ToLowerInvariant()
    $legacyPath=Join-Path (Get-FactoryIncidentPaths $context.runtimeHome).queue "$($legacy.id).json"
    $legacyRecord=Read-FactoryJson $legacyPath
    $legacyRecord.status='needs-human';$legacyRecord.attemptId=[Guid]::NewGuid().ToString('N')
    $legacyRecord.worktree=$legacyWorktree
    $legacyRecord.result=[pscustomobject]@{patchPath=$legacyPatch;patchHash=$legacyHash;patchFormat='git-standard-prefix-v1';changedFiles=$legacyFiles;installed=$false}
    $legacyRecord.reviewApprovedAt=Get-FactoryUtcTimestamp
    $legacyRecord.reviews=@([pscustomobject]@{projectKey=$context.projectKey;attemptId=$legacyRecord.attemptId;patchHash=$legacyHash;verdict='approved'})
    $legacyRecord.installation=[pscustomobject]@{status='failed';attemptId=$legacyRecord.attemptId;patchHash=$legacyHash}
    Write-FactoryJsonAtomic $legacyPath $legacyRecord
    [IO.File]::WriteAllText((Join-Path $source 'scripts/value.ps1'),"# Later main change`n"+$baseValue)
    & git -C $source add -- scripts/value.ps1
    & git -C $source commit --quiet -m 'Unrelated change after candidate base'
    Assert-ReportInstall ($LASTEXITCODE -eq 0) 'Could not commit later main change.'
    & git -C $source apply --exclude=$extraReport $legacyPatch
    Assert-ReportInstall ($LASTEXITCODE -eq 0) 'Could not rebase the code-only legacy candidate.'
    & git -C $source add -- scripts/manual.ps1 scripts/value.ps1
    & git -C $source commit --quiet -m 'Install code without extra report'
    Assert-ReportInstall ($LASTEXITCODE -eq 0) 'Could not commit code-only legacy candidate.'
    $installedCommit=(& git -C $source rev-parse HEAD).Trim()
    $developer=& (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $source -Initialize | ConvertFrom-Json -DateKind String
    $legacyReceipt=Join-Path $fixture 'legacy-receipt.json'
    Write-FactoryJsonAtomic $legacyReceipt @{patchHash=$legacyHash;installedCommit=$installedCommit;restartScope='none';restartReason='';omittedIgnoredPaths=@('scripts/manual.ps1')}
    $rejected=$false
    try{$null=Resolve-FactoryIncident $developer $legacy.id $legacyReceipt}catch{$rejected=$_.Exception.Message.Contains('cannot omit reviewed candidate path')}
    Assert-ReportInstall $rejected 'Resolution accepted omitted reviewed code.'
    Write-FactoryJsonAtomic $legacyReceipt @{patchHash=$legacyHash;installedCommit=$installedCommit;restartScope='none';restartReason='';omittedIgnoredPaths=@($extraReport);rebasedPaths=@('scripts/manual.ps1')}
    $rejected=$false
    try{$null=Resolve-FactoryIncident $developer $legacy.id $legacyReceipt}catch{$rejected=$_.Exception.Message.Contains('unchanged since the candidate base')}
    Assert-ReportInstall $rejected 'Resolution accepted a rebased path without a later main change.'
    Write-FactoryJsonAtomic $legacyReceipt @{patchHash=$legacyHash;installedCommit=$installedCommit;restartScope='none';restartReason='';omittedIgnoredPaths=@($extraReport);rebasedPaths=@('scripts/value.ps1')}
    $resolved=Resolve-FactoryIncident $developer $legacy.id $legacyReceipt
    $savedLegacy=Read-FactoryJson $legacyPath
    Assert-ReportInstall ($resolved.resolved -and $savedLegacy.status -eq 'resolved' -and $savedLegacy.result.omittedIgnoredPaths[0] -ceq $extraReport -and $savedLegacy.result.rebasedPaths[0] -ceq 'scripts/value.ps1') 'Code-only installation did not record the omitted report and rebased code.'

    # A needs-human review can close a hand-merged candidate only with a
    # named merged path and a native regression against the installed commit.
    $report.errorCode='manual-merge-candidate'
    $manual=Add-FactoryIncident $context $report
    $manualPath=Join-Path (Get-FactoryIncidentPaths $context.runtimeHome).queue "$($manual.id).json"
    $manualRecord=Read-FactoryJson $manualPath
    $manualRecord.status='needs-human';$manualRecord.attemptId=[Guid]::NewGuid().ToString('N')
    $manualRecord.baseCommit=$legacyRecord.baseCommit
    $manualRecord.worktree=$legacyWorktree
    $manualRecord.result=[pscustomobject]@{patchPath=$legacyPatch;patchHash=$legacyHash;patchFormat='git-standard-prefix-v1';changedFiles=$legacyFiles;installed=$false}
    Set-FactoryProperty $manualRecord 'reviews' @([pscustomobject]@{projectKey=$context.projectKey;attemptId=$manualRecord.attemptId;patchHash=$legacyHash;verdict='needs-human';summary='Requires a manual merge.'})
    Write-FactoryJsonAtomic $manualPath $manualRecord
    [IO.File]::AppendAllText((Join-Path $source 'scripts/value.ps1'),"`n# Preserved newer code after manual merge`n")
    & git -C $source add -- scripts/value.ps1
    & git -C $source commit --quiet -m 'Preserve newer code in manual merge'
    Assert-ReportInstall ($LASTEXITCODE -eq 0) 'Could not commit the manual merge fixture.'
    $manualCommit=(& git -C $source rev-parse HEAD).Trim()
    Write-FactoryJsonAtomic $legacyReceipt @{patchHash=$legacyHash;installedCommit=$manualCommit;restartScope='none';restartReason='';omittedIgnoredPaths=@($extraReport);rebasedPaths=@('scripts/value.ps1');mergedPaths=@('scripts/value.ps1');verificationScript='tests/value.tests.ps1'}
    $rejected=$false
    try{$null=Resolve-FactoryIncident $developer $manual.id $legacyReceipt}catch{$rejected=$_.Exception.Message.Contains('require manualMerge true')}
    Assert-ReportInstall $rejected 'A needs-human candidate resolved without explicit manualMerge.'
    Write-FactoryJsonAtomic $legacyReceipt @{patchHash=$legacyHash;installedCommit=$manualCommit;restartScope='none';restartReason='';omittedIgnoredPaths=@($extraReport);rebasedPaths=@('scripts/value.ps1');mergedPaths=@('scripts/value.ps1');verificationScript='tests/value.tests.ps1';manualMerge=$true}
    $manualResolved=Resolve-FactoryIncident $developer $manual.id $legacyReceipt
    $savedManual=Read-FactoryJson $manualPath
    Assert-ReportInstall ($manualResolved.resolved -and $savedManual.status -eq 'resolved' -and $savedManual.result.manualMerge -and
        $savedManual.result.mergedPaths[0] -ceq 'scripts/value.ps1' -and $savedManual.result.verificationScript -ceq 'tests/value.tests.ps1') 'Manual merge was not verified and recorded.'
    Write-Output 'Ignored incident report installation tests passed.'
}finally{
    $env:CLAUDE_FACTORY_HOME=$priorHome
}
