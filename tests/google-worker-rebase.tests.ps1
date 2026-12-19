#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/google-worker-merge.helpers.ps1" -PluginRoot $PluginRoot

$directory = Join-Path ([IO.Path]::GetTempPath()) ('factory-google-merge-' + [Guid]::NewGuid().ToString('N'))
$repo = Join-Path $directory 'repo'
$null = New-Item -ItemType Directory -Path "$repo/src" -Force
$git = Resolve-FactorySyncGit
function Invoke-FixtureGit {
    $out = & $git -C $repo @args 2>&1
    if ($LASTEXITCODE) { throw "Git fixture failure $out" }
    return $out
}
function Add-FixtureVersion($source, $message) {
    [IO.File]::WriteAllText("$repo/src/Inventory.php",$source)
    Invoke-FixtureGit add -- src/Inventory.php
    $null = Invoke-FixtureGit -c commit.gpgsign=false commit -q -m $message
    return Invoke-FixtureGit rev-parse HEAD
}

$null = Invoke-FixtureGit init -q -b develop
Invoke-FixtureGit config user.name Fixture
Invoke-FixtureGit config user.email fixture@example.invalid
Invoke-FixtureGit config core.autocrlf false
$common = Add-FixtureVersion $ancestor 'original'
$target = Add-FixtureVersion $dev 'add left'
Invoke-FixtureGit update-ref refs/remotes/origin/develop $target
$null = Invoke-FixtureGit switch -q -c factory-worker/fixture $common
$original = Add-FixtureVersion $taskVersion 'add right'
[IO.File]::WriteAllText("$repo/test.txt","another commit")
Invoke-FixtureGit add -- test.txt
$null = Invoke-FixtureGit -c commit.gpgsign=false commit -qm 'add test'
$head = Invoke-FixtureGit rev-parse HEAD

$context = @{
    worktreeRoot=$directory
    statePath="$directory/ledger.json";testLeasePath="$directory/lease.json";configPath="$directory/config.json"
}
$cfg = Read-FactoryJson "$PluginRoot/config.default.json"
$cfg.workerAgent='google'
$cfg.orchestrator.runtime='google'
$cfg.allowedProviders=@('google')
$cfg.googleCloud.projectId='fixture-project'
# An omitted authMode must use the same validated default as the live worker.
$cfg.googleCloud.PSObject.Properties.Remove('authMode')
$cfg.workerModel='gemini-fixture'
$cfg.googleWorker.phpUnit.runner='vendor/bin/pest'
$cfg.googleWorker.writeRoots=@('src')
Set-FactoryProperty $cfg 'activeRuntimes' @{worker='google';orchestrator='google'}
$cfg = $cfg|ConvertTo-Json -Depth 20|ConvertFrom-Json
$task=[pscustomobject]@{
    id='sample';status='running';worktree=$repo;branch='factory-worker/fixture';attempts=2;commit=$original
    backgroundSession=[pscustomobject]@{
        runtime='google';model='gemini-fixture';sessionId='session';state='working';name='fixture';id='session'
        processId=$PID;processStartTimeUtc=(Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    }
}
$ledger=@{paused=$false;tasks=@($task)}
$ledger | ConvertTo-Json -Depth 6 | Set-Content $context.statePath
@{holder=@{token='test-lease';phase='verify';taskId=$task.id}} | ConvertTo-Json | Set-Content $context.testLeasePath
$params = @{
    Context=$context;Task=$task;Config=$cfg;Git=$git;BaseRef='origin/develop'
    BaseCommit=$target;OldCommit=$head;LeaseToken='test-lease'
}
$null = & $git -C $repo rebase --onto $target $common 2>&1
if ($LASTEXITCODE -eq 0) { throw 'Fixture did not produce a conflict.' }
try {
    $callsBefore=$script:modelCalls
    if (Invoke-GoogleWorkerConflict @params) { throw 'Resolution enabled by default.' }
    $cfg.googleWorker.autoResolvePhpConflicts=$true
    $cfg | ConvertTo-Json -Depth 20 | Set-Content $context.configPath
    foreach ($other in 'claude','codex') {
        $task.backgroundSession.runtime=$other
        if (Invoke-GoogleWorkerConflict @params) { throw 'A different provider invoked Google.' }
    }
    $task.backgroundSession.runtime='google'
    $task.status='awaiting-review'
    if (Invoke-GoogleWorkerConflict @params) { throw 'A closed worker resolved a conflict.' }
    $task.status='running'
    if (Get-GoogleMergeStages $git $repo @('other')) { throw 'Read-only conflict was eligible.' }
    $params.LeaseToken='old'
    try { $null = Invoke-GoogleWorkerConflict @params; throw 'Stale lease accepted.' }
    catch { if ($_.Exception.Message -notmatch 'reservation changed') { throw } }
    if ($script:modelCalls -ne $callsBefore) { throw 'Model called before eligibility checks.' }
    $params.LeaseToken='test-lease'
    $different = $cfg | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $different.googleCloud.location = 'us-central1'
    $different | ConvertTo-Json -Depth 20 | Set-Content $context.configPath
    try { $null = Invoke-GoogleWorkerConflict @params; throw 'Changed endpoint accepted.' }
    catch { if ($_.Exception.Message -notmatch 'reservation changed') { throw } }
    finally { $cfg | ConvertTo-Json -Depth 20 | Set-Content $context.configPath }
    if ($script:modelCalls -ne $callsBefore) { throw 'Changed endpoint reached the model.' }
    $script:answerText='{"order":"manual"}'
    if (Invoke-GoogleWorkerConflict @params) { throw 'Manual decision changed the checkout.' }
    if (-not (Invoke-FixtureGit ls-files -u)) { throw 'Missing original conflict.' }
    & {
        # An operator may pause the factory after the model receives the three versions.
        function Invoke-FactoryGoogleModel {
            $ledger.paused=$true
            $ledger | ConvertTo-Json -Depth 6 | Set-Content $context.statePath
            return [pscustomobject]@{parts=@([pscustomobject]@{text='{"order":"developmentFirst"}'})}
        }
        $before = (Get-FileHash "$repo/src/Inventory.php").Hash
        try { $null = Invoke-GoogleWorkerConflict @params; throw 'Paused worker accepted a reply.' }
        catch { if ($_.Exception.Message -notmatch 'reservation changed') { throw } }
        if ($before -ne (Get-FileHash "$repo/src/Inventory.php").Hash -or -not (Invoke-FixtureGit ls-files -u)) {
            throw 'Rejected reply changed the worktree or index.'
        }
        $ledger.paused=$false
        $ledger | ConvertTo-Json -Depth 6 | Set-Content $context.statePath
    }
    $script:answerText='{"order":"developmentFirst"}'
    $resolved=Invoke-GoogleWorkerConflict @params
    if ($resolved.order -ne 'developmentFirst' -or $resolved.path -ne 'src/Inventory.php' -or
        (Invoke-FixtureGit rev-parse 'HEAD~2') -ne $target -or (Invoke-FixtureGit status --porcelain) -or
        (Invoke-FixtureGit rev-parse 'HEAD:test.txt') -ne (Invoke-FixtureGit rev-parse "$($head):test.txt") -or
        [IO.File]::ReadAllText("$repo/src/Inventory.php") -cne ($prefix+$left+$right+$ending)) {
        throw 'Two-commit replay lost content or history.'
    }
} finally {
    if (Test-Path -LiteralPath "$repo/.git/rebase-merge") { $null = Invoke-FixtureGit rebase --abort }
}
Write-Host 'Google worker real Git conflict, scope, lease, refusal and two-commit replay passed.'
