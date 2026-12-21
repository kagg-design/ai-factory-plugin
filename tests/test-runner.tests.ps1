#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')

function Assert-Runner([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

# Run the real entry point against a tiny synthetic tests directory. There
# are no special discovery switches that could change the production suite.
$root = [IO.Directory]::CreateTempSubdirectory('factory-runner-').FullName
$tests = [IO.Directory]::CreateDirectory((Join-Path $root 'tests')).FullName
$runner = Join-Path $tests 'run-tests.ps1'
Copy-Item -LiteralPath (Join-Path $PluginRoot 'tests/run-tests.ps1') -Destination $runner
$inheritedBin = [IO.Directory]::CreateDirectory((Join-Path $root 'inherited-cli')).FullName
[IO.File]::WriteAllText("$inheritedBin/claude.cmd",'@exit /b 99')
$poison = @{
    PATH = "$inheritedBin;$env:PATH"
    CLAUDE_FACTORY_CLAUDE_COMMAND = "$inheritedBin/claude.cmd"
    CLAUDE_FACTORY_HOME = (Join-Path $root 'parent-home')
    CLAUDECODE = '1'; CLAUDE_FACTORY_ORCHESTRATOR = '1'; CLAUDE_FACTORY_TASK_ID = 'parent'
    CLAUDE_FACTORY_EVENT_ACTOR = 'parent'; FACTORY_ASANA_TOKEN = 'fixture'
    CLAUDE_FACTORY_TEST_FOO = 'parent'; GIT_ALLOW_PROTOCOL = 'https'
    GIT_DIR = (Join-Path $root 'not-a-repository')
}

$probe = @'
param($PluginRoot, [ValidateSet('All','Orchestration','Worker','Publication')][string]$RuntimeGroup = 'All')
$ErrorActionPreference = 'Stop'
$name = [IO.Path]::GetFileName($PSCommandPath).Replace('.tests.ps1','')
if ($name -eq 'runtime' -and $RuntimeGroup -ne 'All') { $name = "runtime-$($RuntimeGroup.ToLowerInvariant())" }
$start = [DateTime]::UtcNow.Ticks
foreach ($key in 'CLAUDECODE','CLAUDE_FACTORY_ORCHESTRATOR','CLAUDE_FACTORY_TASK_ID','CLAUDE_FACTORY_EVENT_ACTOR',
    'FACTORY_ASANA_TOKEN','CLAUDE_FACTORY_TEST_FOO','CLAUDE_FACTORY_CLAUDE_COMMAND','GIT_ALLOW_PROTOCOL','GIT_DIR') {
    if (Test-Path "Env:$key") { throw "Inherited $key" }
}
if (Get-Command claude -ErrorAction SilentlyContinue) { throw 'Child can resolve an inherited Claude CLI.' }
$temp = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())
$own = $env:CLAUDE_FACTORY_HOME
if (-not [IO.Directory]::Exists($own) -or $temp -ne $env:TEMP -or $temp -ne $env:TMP -or $temp -ne $env:TMPDIR -or
    [IO.Path]::GetDirectoryName($own) -ne $temp) { throw 'Unexpected test home or temp directory.' }
foreach ($path in (Join-Path $temp 'sentinel'),(Join-Path $own 'sentinel')) {
    if (Test-Path $path) { throw 'Another test used this directory.' }
    [IO.File]::WriteAllText($path,$name)
}
if ($name -in 'a','b' -and (Test-Path "$PluginRoot/barrier")) {
    [IO.File]::WriteAllText("$PluginRoot/$name.ready",$name)
    $until = [DateTime]::UtcNow.AddSeconds(20)
    while (-not ((Test-Path "$PluginRoot/a.ready") -and (Test-Path "$PluginRoot/b.ready"))) {
        if ([DateTime]::UtcNow -gt $until) { throw 'Workers did not overlap.' }
        Start-Sleep -Milliseconds 50
    }
}
Start-Sleep -Milliseconds 120
@{pid=$PID;home=$own;temp=$temp;start=$start;end=[DateTime]::UtcNow.Ticks} |
    ConvertTo-Json | Set-Content -LiteralPath "$PluginRoot/$name.json"
Write-Output "stdout from $name"
if ($name -eq 'runtime-worker' -and (Test-Path "$PluginRoot/fail-worker")) { exit 19 }
if ($name -eq 'bad') { [Console]::Error.WriteLine('synthetic failure'); exit 7 }
'@
foreach ($name in 'a','b','c','bad','scheduler-tick-contention','worker-reply-origin-live') {
    [IO.File]::WriteAllText("$tests/$name.tests.ps1",$probe)
}
function Invoke-RunnerFixture([string]$Label, [string[]]$Options) {
    Invoke-FactoryNativeProcess pwsh (@('-NoProfile','-File',$runner,'-ResultsDirectory',(Join-Path $root $Label)) + $Options) -Environment $poison -TimeoutSeconds 90 -KillProcessTreeOnTimeout
}

$null = New-Item "$root/barrier" -ItemType File
$run = Invoke-RunnerFixture pool @('-Parallel','2')
$report = Read-FactoryJson "$root/pool/summary.json"
Assert-Runner ($run.exitCode -ne 0 -and $report.complete -and $report.peak -eq 2 -and $report.passed -eq 4 -and
    $report.failed -eq 1 -and $report.skipped -eq 1 -and $run.stdout -match 'Failed: bad.tests.ps1') "Bad failure or pool accounting: $($run.output)"
$failure = @($report.tests | Where-Object name -eq 'bad')[0]
$log = Get-Content -Raw -LiteralPath "$root/pool/bad.log"
Assert-Runner ($failure.exitCode -eq 7 -and $log -match 'stdout from bad' -and $log -match 'synthetic failure') 'Lost test exit code or log.'
Assert-Runner (-not (Test-Path "$root/worker-reply-origin-live.json") -and
    ($report.tests | Where-Object status -eq skipped).reason) 'Live test ran or skipped without a reason.'
$workers = @(foreach ($name in 'a','b','c','bad','scheduler-tick-contention') { Read-FactoryJson "$root/$name.json" })
foreach ($field in 'home','temp','pid') {
    Assert-Runner (@($workers.$field | Sort-Object -Unique).Count -eq 5) "Workers shared $field."
}
foreach ($tick in $workers.start) {
    $running = @($workers | Where-Object { $_.start -le $tick -and $_.end -gt $tick })
    Assert-Runner ($running.Count -le 2) 'More than two test processes overlapped.'
}
Assert-Runner ($workers[4].start -ge ($workers[0..3].end | Measure-Object -Maximum).Maximum) 'Exclusive test overlapped the pool.'
Assert-Runner (-not (Test-Path $poison.CLAUDE_FACTORY_HOME)) 'Runner wrote to the inherited Factory home.'

$serial = Invoke-RunnerFixture serial @('-Serial','-Only','tests/B.tests.ps1,a,b')
$selected = Read-FactoryJson "$root/serial/summary.json"
Assert-Runner ($serial.exitCode -eq 0 -and $selected.parallel -eq 1 -and $selected.peak -eq 1 -and
    ($selected.tests.name -join ',') -ceq 'b,a' -and
    (Read-FactoryJson "$root/a.json").start -ge (Read-FactoryJson "$root/b.json").end) "Bad serial subset: $($serial.output)"
$default = Invoke-RunnerFixture default @('-Only','c')
$limit = [Math]::Max(1,[Math]::Min(4,[Environment]::ProcessorCount - 1))
Assert-Runner ($default.exitCode -eq 0 -and (Read-FactoryJson "$root/default/summary.json").parallel -eq $limit) 'Wrong default concurrency.'
$invalid = Invoke-RunnerFixture invalid @('-Only','a,unknown')
Assert-Runner ($invalid.exitCode -ne 0 -and $invalid.output -match 'Unknown test') 'Unknown selection silently passed.'

[IO.File]::WriteAllText("$tests/runtime.tests.ps1",$probe)
[IO.File]::WriteAllText("$tests/rock-scheduler-compat.tests.ps1",$probe)
$groups = @(foreach ($group in 'runtime','a','b') {
    $job = Invoke-RunnerFixture $group @('-CiGroup',$group,'-Parallel','2')
    $part = Read-FactoryJson "$root/$group/summary.json"
    Assert-Runner ($part.complete -and $part.total -eq $part.tests.Count -and
        ($job.exitCode -ne 0) -eq ($part.failed -gt 0)) "Incorrect group result for $group."
    $part
})
$parts = @('runtime-orchestration','runtime-worker','runtime-publication')
$expected = @($report.tests.name) + $parts + @('rock-scheduler-compat','rock-scheduler-compat-inherited-pipe')
Assert-Runner ($groups[0].passed -eq 3 -and $groups[0].peak -eq 2 -and
    -not (Compare-Object $parts $groups[0].tests.name) -and
    -not (Compare-Object $expected @($groups.tests.name))) 'CI groups omitted or duplicated cases.'
$runtimeWorkers = @(foreach ($name in $parts) { Read-FactoryJson "$root/$name.json" })
foreach ($field in 'home','temp','pid') {
    Assert-Runner (@($runtimeWorkers.$field | Sort-Object -Unique).Count -eq 3) "Runtime groups shared $field."
}
$full = Invoke-RunnerFixture full @('-Serial','-Only','runtime')
$one = Read-FactoryJson "$root/full/summary.json"
Assert-Runner ($full.exitCode -eq 0 -and $one.total -eq 1 -and $one.tests[0].name -eq 'runtime' -and
    (Test-Path "$root/runtime.json")) 'Serial mode did not run the single-project runtime suite.'
$single = Invoke-RunnerFixture single @('-Only','runtime-worker')
$retry = Read-FactoryJson "$root/single/summary.json"
Assert-Runner ($single.exitCode -eq 0 -and $retry.total -eq 1 -and $retry.tests[0].name -eq 'runtime-worker' -and
    (Get-Content -Raw "$root/single/runtime-worker.log") -match 'stdout from runtime-worker') 'Could not replay one runtime group.'

$null = New-Item "$root/fail-worker" -ItemType File
$failedRun = Invoke-RunnerFixture failed @('-Parallel','3','-Only','tests/runtime.tests.ps1')
$failures = Read-FactoryJson "$root/failed/summary.json"
$failedGroup = @($failures.tests | Where-Object status -eq 'failed')[0]
Assert-Runner ($failedRun.exitCode -ne 0 -and $failures.complete -and $failures.failed -eq 1 -and
    $failures.passed -eq 2 -and $failedGroup.name -eq 'runtime-worker' -and $failedGroup.exitCode -eq 19 -and
    $failedGroup.log -eq 'runtime-worker.log') 'The runtime group failure was lost or attributed to a different group.'
Write-Output 'Bounded pool, isolation, logs, failures, skips, selectors and CI partition passed.'
