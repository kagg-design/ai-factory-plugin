#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$PluginRoot)
$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/rock-actions.ps1')
function Assert-Migration {param([bool]$Value,[string]$Message)if(-not $Value){throw $Message}}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('factory-rock-migration-tests-'+[Guid]::NewGuid().ToString('N'))
$oldHome=$env:CLAUDE_FACTORY_HOME
try{
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'runtime'
    $repo=Join-Path $fixture 'repository';$null=New-Item -ItemType Directory -Path $repo -Force
    & git -C $repo init --quiet
    $ctx=& (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize|ConvertFrom-Json -DateKind String
    $reviewed=Join-Path $fixture 'config.json'
    Write-FactoryJsonAtomic $reviewed @{claudePath='must-not-run';timeoutMinutes=1;direct=@{enabled=$true;coordinatorId='migration';memoryDir=(Join-Path $fixture 'rocks')};orchestrators=@(
        @{name='alpha';epicGid='100';epicUrl='https://app.asana.com/0/0/100';repoPath=$repo;extraDirs=@();ownedTasks=@(@{taskId='501';repository=$repo});watchedTasks=@()},
        @{name='beta';epicGid='200';epicUrl='https://app.asana.com/0/0/200';repoPath=$repo;extraDirs=@();ownedTasks=@(@{taskId='601';repository=$repo;prerequisites=@(@{taskId='501';repository=$repo;stage='production'})});watchedTasks=@(@{taskId='501';repository=$repo})})}
    $null=& (Join-Path $PluginRoot 'scripts/rock-control.ps1') -Repository $repo -Action configure -File $reviewed
    $config=Read-FactoryJson $ctx.configPath;$config.nativeScheduler.enabled=$false;Write-FactoryJsonAtomic $ctx.configPath $config
    $rock=Get-FactoryRockConfiguration -Config $config
    $mutex=Enter-FactoryMutex $ctx.projectKey
    try{
        $state=Read-FactoryJson $ctx.statePath
        $state.tasks=@([pscustomobject]@{id='501';title='Existing Alpha work';status='done';commit=('a'*40);attempts=2;runId='existing-alpha';integration=@{status='published';taskCommit=('a'*40)};production=@{status='published';taskCommit=('a'*40)}},[pscustomobject]@{id='601';title='Existing Beta work';status='done';commit=('b'*40);attempts=1;runId='existing-beta';integration=@{status='published';taskCommit=('b'*40)}})
        Write-FactoryJsonAtomic $ctx.statePath $state
    }finally{Exit-FactoryMutex $mutex}
    $oldSnapshot=Join-Path $fixture 'old.txt';[IO.File]::WriteAllText($oldSnapshot,'Old pilot excerpt remains historical.')
    $null=& (Join-Path $PluginRoot 'scripts/rock-control.ps1') -Repository $repo -Action import -EpicGid '100' -File $oldSnapshot
    $null=Update-FactoryRockMemory $rock '100' {param($memory)$memory.questions=@([pscustomobject]@{id='human-hold';status='open';text='Existing human question';answer=$null})}
    $question=Add-FactoryRockEvent $rock '100' 'preserve-human-question' @{kind='Question';taskId='501';repository=$repo;owner=$true;question=@{requiresHuman=$true}}
    $snapshots=@()
    foreach($gid in @('100','200')){$path=Join-Path $fixture "$gid.txt";[IO.File]::WriteAllText($path,"Current EXISTING ROCK $gid requirements and settled decisions. Do not decompose again.");$snapshots+=@{rockId=$gid;files=@($path)}}
    $manifest=Join-Path $fixture 'migration.json'
    Write-FactoryJsonAtomic $manifest @{version=1;goals=$snapshots;completedTasks=@(@{taskId='501';repository=$repo;commit=('a'*40);completed=$true},@{taskId='601';repository=$repo;commit=('b'*40);completed=$true})}
    $cli=Invoke-FactoryNativeProcess pwsh @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PluginRoot 'factory.ps1'),'rock','migrate','-File',$manifest,'-Repository',$repo) -TimeoutSeconds 60
    Assert-Migration ($cli.exitCode -eq 0) $cli.output
    $result=$cli.stdout|ConvertFrom-Json -DateKind String
    Assert-Migration ($result.migrated -and $result.historicalEventsBaselined -ge 4 -and $result.workersLaunched -eq 0 -and $result.humanAnswersCreated -eq 0) 'Migration did not baseline the existing native history.'
    $migrationEvents=@()
    foreach($gid in @('100','200')){
        $memory=Read-FactoryRockMemory $rock $gid
        Assert-Migration ($memory.migration.currentSources.Count -eq 1 -and -not $memory.sourceRefreshRequired) 'Current source paths/freshness missing.'
        $readable=@(Get-FactoryRockReadableSources $rock $gid $memory)
        Assert-Migration ($readable.Count -eq 1 -and [IO.File]::ReadAllText($readable[0].readPath) -match 'Current EXISTING ROCK') 'Model cannot read the imported original source text.'
        $migrationEvents+=@(Get-ChildItem (Get-FactoryRockPaths $rock $gid).events -Filter '*.json'|ForEach-Object {Read-FactoryJson $_.FullName}|Where-Object {$_.status -eq 'pending' -and $_.payload.kind -eq 'source-migration'})
    }
    Assert-Migration ($migrationEvents.Count -eq 2) 'Historical migration created a model event for every completed task.'
    Assert-Migration ((Read-FactoryJson $question).status -eq 'pending' -and (Read-FactoryRockMemory $rock '100').questions[0].status -eq 'open') 'Migration answered or erased a human question.'
    Assert-Migration (@((Read-FactoryRockMemory $rock '100').sources).Count -eq 2) 'Old source snapshot was overwritten.'
    $longLine=('x'*6000)+'END-OF-ORIGINAL-LINE'
    $view=ConvertTo-FactoryRockReadableText $longLine
    Assert-Migration (($view -split "`n"|Sort-Object Length -Descending|Select-Object -First 1).Length -le 1500 -and $view.EndsWith('END-OF-ORIGINAL-LINE')) 'Native view silently truncated a long source line.'
    $again=Import-FactoryRockWorkingContext $rock $ctx $manifest
    Assert-Migration ($again.migrationId -ceq $result.migrationId -and $again.historicalEventsBaselined -eq 0) 'Identical migration generated another baseline/model run.'
    $final=Read-FactoryJson $ctx.statePath
    Assert-Migration (-not $final.active -and -not $final.paused -and $final.tasks[0].status -eq 'done' -and $final.tasks[0].commit -ceq ('a'*40)) 'Migration changed application state or requeued completed work.'
    Write-Output 'ROCK working context migration tests passed (existing history baseline, one event per goal, source preservation, human hold, idempotence, no worker/state changes).'
}finally{
    $env:CLAUDE_FACTORY_HOME=$oldHome
    $absolute=[IO.Path]::GetFullPath($fixture);$prefix=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\factory-rock-migration-tests-'
    if($absolute.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)){Remove-Item -LiteralPath $absolute -Recurse -Force}
}
