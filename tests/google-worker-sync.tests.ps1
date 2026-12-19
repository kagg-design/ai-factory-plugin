#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. "$PluginRoot/scripts/factory-common.ps1"
. "$PluginRoot/scripts/google-worker-sync.ps1"
. "$PluginRoot/scripts/google-worker.ps1"

$key='google-sync-'+[Guid]::NewGuid().ToString('N')
$dir=Join-Path ([IO.Path]::GetTempPath()) $key
$root=Join-Path $dir 'worker-1'
$null=New-Item $root -ItemType Directory -Force
$data=Join-Path $dir "projects/$key"
$null=New-Item $data -ItemType Directory -Force
$ctx=[pscustomobject]@{
    repositoryRoot=$root;projectData=$data;worktreeRoot=$dir;projectKey=$key
    statePath="$data/state.json";configPath="$data/config.json"
}
function Invoke-SyncTestGit {
    $out=& git -C $root @args 2>&1
    if ($LASTEXITCODE) {throw "Git fixture failure $out"}
    $out
}
function Add-SyncTestFile($name,$value) {
    $value | Set-Content "$root/$name.php"
    $null=Invoke-SyncTestGit add -- "$name.php"
    $null=Invoke-SyncTestGit -c commit.gpgsign=false commit -qm $name
    Invoke-SyncTestGit rev-parse HEAD
}
$null=Invoke-SyncTestGit init -q -b develop
Invoke-SyncTestGit config user.name Fixture
Invoke-SyncTestGit config user.email fixture@example.invalid
Invoke-SyncTestGit config core.autocrlf false
$base=Add-SyncTestFile 'Inventory' 'base'
$tip=Add-SyncTestFile 'Discount' 'development'
Invoke-SyncTestGit update-ref refs/remotes/origin/develop $tip
$null=Invoke-SyncTestGit switch -q -c factory-worker/fixture $base
$workerTip=Add-SyncTestFile 'Price' 'worker'

$cfg=Read-FactoryJson "$PluginRoot/config.default.json"
$cfg.workerAgent='google'
$cfg.workerModel='gemini-test'
$cfg.allowedProviders=@('google')
$cfg.googleCloud.projectId='fixture-project'
$cfg.googleWorker.phpUnit.runner='vendor/bin/pest'
$cfg.googleWorker.files=@('Price.php')
$cfg.googleWorker.writeRoots=@('app')
$cfg.reviewer.model='gemini-review'
$cfg.reviewer.runtime='google'
$cfg.remote='origin'
$cfg.developmentBranch='develop'
if (Test-FactoryGoogleAutoSyncEnabled $cfg) {throw 'Sync enabled by default.'}
$cfg.googleWorker.autoSyncStaleBranches=$true
Write-FactoryJsonAtomic $ctx.configPath $cfg
$cfg=Read-FactoryJson $ctx.configPath
$task=[ordered]@{
    id='sample';status='awaiting-review';worktree=$root;branch='factory-worker/fixture'
    commit=$workerTip;workerResult=@{commit=$workerTip;baseCommit=$base;status='completed';changedFiles=@('Price.php')}
    publicationMode='direct';attempts=1;approval=$null;reviewer=Get-FactoryReviewerSelection $cfg
    review=@{automatic=$true;commit=$workerTip;baseCommit=$base;verdict='approved';humanCall=@{required=$false;reason=''}}
    backgroundSession=@{runtime='google';model=$cfg.workerModel;state='done';processId=0;processStartTimeUtc='';id='old';sessionId='old';name='fixture'}
}
$sample=@{active=$true;paused=$false;tasks=@($task)}
function New-SyncSample {
    $sample | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String
}
function Set-SyncSample($value) {
    $mutex = Enter-FactoryMutex $ctx.projectKey
    try { Write-FactoryJsonAtomic $ctx.statePath $value }
    finally { Exit-FactoryMutex $mutex }
}
function Assert-SyncIgnored($s) {
    Set-SyncSample $s
    $before=(Get-FileHash $ctx.statePath).Hash
    if ((Add-FactoryGoogleSyncWork $ctx $cfg $s) -or $before -cne (Get-FileHash $ctx.statePath).Hash) {
        throw 'Unexpected automatic sync or mutation.'
    }
}
$previousHome=$env:CLAUDE_FACTORY_HOME
try {
    $env:CLAUDE_FACTORY_HOME=$dir
    foreach ($skip in @(
        {$s.paused=$true}, {$s.active=$false}, {$job.status='held'}, {$job.status='running'},
        {$job.publicationMode='pr'}, {$job.review.humanCall.required=$true},
        {$job.review.verdict='changes-requested'}, {$job.review.automatic=$false},
        {$job.review.automatic='false'}, {$job.approval=[pscustomobject]@{commit=$base}},
        {Set-FactoryProperty $job.review 'mode' 'operator-direct'},
        {$job.backgroundSession.runtime='claude'}, {$job.backgroundSession.runtime='codex'},
        {$job.backgroundSession.state='working'}, {$job.reviewer.model='other'},
        {$job.workerResult.commit=$base}, {$job.commit=$base}, {$job.branch='factory-worker/other'},
        {$job.workerResult.changedFiles=@('Other.php')}, {$job.workerResult.changedFiles=@('app/doc.txt')},
        {$job.workerResult.changedFiles=@('app/Item.php','../Other.php')}, {$job.workerResult.changedFiles=@()},
        {$job.workerResult.baseCommit=$tip}, {$job.worktree=$dir}
    )) {
        $s=New-SyncSample
        $job=$s.tasks[0]
        & $skip
        Assert-SyncIgnored $s
    }
    'dirty'| Set-Content "$root/Price.php"
    Assert-SyncIgnored (New-SyncSample)
    'worker'| Set-Content "$root/Price.php"

    # Native publication can use this clean development advance. Do not
    # rebase a reviewed task or discard the operator's existing approval.
    $clean=New-SyncSample
    $reviewed=$clean.tasks[0]
    $plan=[pscustomobject]@{
        version=1;taskId=$reviewed.id;taskCommit=$workerTip;remote='origin'
        developmentBranch='develop';developmentBase=$base;productionBranch='';productionBase=''
        productionMode='development-only';autoPushDevelopment=$true;integrationTestCommands=@('git diff --check')
    }
    Set-FactoryProperty $plan 'planHash' (Get-FactoryIntegrationPlanHash $plan)
    Set-FactoryProperty $reviewed.review 'integrationPlan' $plan
    Assert-SyncIgnored $clean
    $reviewed.status='approved'
    $reviewed.approval=[pscustomobject]@{commit=$workerTip;planHash=$plan.planHash;source='operator'}
    Assert-SyncIgnored $clean

    # A concurrent hold after candidate discovery must win.
    $snapshot=New-SyncSample
    $held=New-SyncSample
    $held.tasks[0].status='held'
    Set-SyncSample $held
    if ((Add-FactoryGoogleSyncWork $ctx $cfg $snapshot) -or (Read-FactoryJson $ctx.statePath).tasks[0].status -ne 'held') {
        throw 'Concurrent hold was lost.'
    }
    foreach ($mode in 'before-review','reviewed','approved') {
        $s=New-SyncSample
        $job=$s.tasks[0]
        if ($mode -eq 'before-review') { $job.review=$null }
        if ($mode -eq 'approved') { $job.status='approved'; $job.approval=[pscustomobject]@{commit=$workerTip} }
        Set-SyncSample $s
        $queued=@(Add-FactoryGoogleSyncWork $ctx $cfg $s)
        $after=Read-FactoryJson $ctx.statePath
        $q=$after.tasks[0]
        if ($queued.Count -ne 1 -or $queued[0].target -cne $tip -or $q.status -ne 'queued' -or
            $q.commit -cne $workerTip -or $q.workerResult.commit -cne $workerTip -or $q.autoSync.base -cne $base -or
            $q.backgroundSession -or $q.approval -or $q.review -or $q.reworkCause -cne 'google-sync' -or
            (Test-FactoryTaskHasCurrentWorkerResult $q) -or (Test-FactoryPendingReview $q)) {throw "Invalid claim $mode"}
        Assert-FactoryGoogleSyncReservation $q $cfg
        Assert-SyncIgnored $after
        if (Add-FactoryGoogleSyncWork $ctx $cfg $s) {throw 'Stale scheduler snapshot duplicated the claim.'}
        $cfg.googleWorker.autoSyncStaleBranches=$false
        try { Assert-FactoryGoogleSyncReservation $q $cfg; throw 'Disabled sync was accepted.' }
        catch { if ($_.Exception.Message -notmatch 'reservation changed') {throw} }
        $cfg.googleWorker.autoSyncStaleBranches=$true
    }
    # The factory may accept the new tip without an extra commit only for the
    # replay prepared by this worker session. Exercise a clean Git replay too.
    $q.backgroundSession=[pscustomobject]@{runtime='google';sessionId='verification'}
    $null=Invoke-SyncTestGit rebase --onto $tip $base
    $newTip=Invoke-SyncTestGit rev-parse HEAD
    if ((Invoke-SyncTestGit rev-parse HEAD^) -cne $tip -or
        (Invoke-SyncTestGit rev-parse 'HEAD:Price.php') -cne (Invoke-SyncTestGit rev-parse "$($workerTip):Price.php")) {
        throw 'Clean replay changed the task file or added a commit.'
    }
    $receipt=[pscustomobject]@{
        autoSyncSession='verification';commit=$newTip;baseCommit=$tip
        retainedCommit=$newTip;previousRetainedCommit=$workerTip
    }
    if (-not (Test-FactoryGoogleSyncReplay $q $receipt $tip $newTip $newTip)) { throw 'Valid replay rejected.' }
    foreach ($keyName in 'autoSyncSession','commit','baseCommit','previousRetainedCommit','retainedCommit') {
        $stale=$receipt.PSObject.Copy()
        $stale.$keyName='stale'
        if (Test-FactoryGoogleSyncReplay $q $stale $tip $newTip $newTip) { throw "Accepted stale $keyName." }
    }
    if ((Test-FactoryGoogleSyncReplay $q $null $tip $newTip $newTip) -or
        (Test-FactoryGoogleSyncReplay $q $receipt $tip $workerTip $newTip)) { throw 'Accepted missing or stale replay.' }
} finally { $env:CLAUDE_FACTORY_HOME=$previousHome }
Write-Host 'Google automatic sync claims, review gating, concurrent hold and duplicate tick passed.'
