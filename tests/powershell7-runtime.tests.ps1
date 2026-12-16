#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot=(Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/rock-actions.ps1')
function Assert-Pwsh7 {param([bool]$Value,[string]$Message) if(-not $Value){throw $Message}}
function Assert-Pwsh7Throws {param([scriptblock]$Code,[string]$Pattern) $message='';try{& $Code|Out-Null}catch{$message=$_.Exception.Message};Assert-Pwsh7 ($message -match $Pattern) "Expected $Pattern; got $message"}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('factory-pwsh7-runtime-'+[Guid]::NewGuid().ToString('N'))
$savedHome=$env:CLAUDE_FACTORY_HOME
try{
    $null=New-Item -ItemType Directory -Path $fixture
    $env:CLAUDE_FACTORY_HOME=Join-Path $fixture 'runtime'
    Assert-Pwsh7 ((Split-Path -Leaf (Get-FactoryPowerShellCommand)) -eq 'pwsh.exe') 'Factory did not resolve the current PowerShell 7 host.'
    $child=Invoke-FactoryNativeProcess pwsh @('-NoProfile','-Command','$PSVersionTable.PSVersion.Major') -TimeoutSeconds 30
    Assert-Pwsh7 ($child.exitCode -eq 0 -and $child.stdout.Trim() -eq '7') 'A native child used another PowerShell generation.'
    $timeoutScript=Join-Path $fixture 'isolated-timeout.ps1'
    $pidFile=Join-Path $fixture 'isolated-child.json'
    [IO.File]::WriteAllText($timeoutScript,@'
param([string]$Record)
$info=[Diagnostics.ProcessStartInfo]::new()
$info.FileName=Join-Path $PSHOME 'pwsh.exe'
$info.UseShellExecute=$false;$info.CreateNoWindow=$true
$info.ArgumentList.Add('-NoProfile');$info.ArgumentList.Add('-Command');$info.ArgumentList.Add('Start-Sleep -Seconds 60')
$child=[Diagnostics.Process]::Start($info)
[IO.File]::WriteAllText($Record,(@{pid=$child.Id;started=$child.StartTime.ToUniversalTime().ToString('o')}|ConvertTo-Json))
Start-Sleep -Seconds 60
'@)
    $timedChild=$null
    try{
        Assert-Pwsh7Throws {Invoke-FactoryNativeProcess pwsh @('-NoProfile','-File',$timeoutScript,'-Record',$pidFile) -TimeoutSeconds 3 -KillProcessTreeOnTimeout} 'timed out'
        Assert-Pwsh7 (Test-Path -LiteralPath $pidFile) 'Timeout fixture did not launch its isolated child.'
        $timedChild=Read-FactoryJson $pidFile
        $alive=$false
        for($attempt=0;$attempt -lt 20;$attempt++){
            $observed=Get-Process -Id $timedChild.pid -ErrorAction SilentlyContinue
            $alive=$null -ne $observed -and $observed.StartTime.ToUniversalTime().ToString('o') -ceq $timedChild.started
            if(-not $alive){break};Start-Sleep -Milliseconds 50
        }
        Assert-Pwsh7 (-not $alive) 'An isolated repair timeout left a child process running.'
    }finally{
        if($null -eq $timedChild -and (Test-Path -LiteralPath $pidFile)){$timedChild=Read-FactoryJson $pidFile}
        if($null -ne $timedChild){$observed=Get-Process -Id $timedChild.pid -ErrorAction SilentlyContinue;if($null -ne $observed -and $observed.StartTime.ToUniversalTime().ToString('o') -ceq $timedChild.started){$observed.Kill($true)}}
    }
    $captureScript=Join-Path $fixture 'inherited-output.ps1'
    $capturePidFile=Join-Path $fixture 'inherited-output-child.json'
    [IO.File]::WriteAllText($captureScript,@'
param([string]$Record)
$info=[Diagnostics.ProcessStartInfo]::new()
$info.FileName=Join-Path $PSHOME 'pwsh.exe'
$info.UseShellExecute=$false;$info.CreateNoWindow=$true
$info.ArgumentList.Add('-NoProfile');$info.ArgumentList.Add('-Command');$info.ArgumentList.Add('Start-Sleep -Seconds 30')
$child=[Diagnostics.Process]::Start($info)
[IO.File]::WriteAllText($Record,(@{pid=$child.Id;started=$child.StartTime.ToUniversalTime().ToString('o')}|ConvertTo-Json))
Write-Output 'Parent validation finished.'
'@)
    $captureChild=$null
    try {
        $watch=[Diagnostics.Stopwatch]::StartNew()
        $captured=Invoke-FactoryNativeProcess pwsh @('-NoProfile','-File',$captureScript,'-Record',$capturePidFile) -TimeoutSeconds 30 -KillProcessTreeOnTimeout -ReturnOnTimeout
        Assert-Pwsh7 ($captured.exitCode -eq 0 -and -not $captured.timedOut -and $captured.outputCaptureIncomplete -and $watch.Elapsed.TotalSeconds -lt 10) 'A finished validation waited for an inherited output handle until the command deadline.'
    } finally {
        if(Test-Path -LiteralPath $capturePidFile){$captureChild=Read-FactoryJson $capturePidFile}
        if($null -ne $captureChild){$observed=Get-Process -Id $captureChild.pid -ErrorAction SilentlyContinue;if($null -ne $observed -and $observed.StartTime.ToUniversalTime().ToString('o') -ceq $captureChild.started){$observed.Kill($true)}}
    }
    $stdinScript=Join-Path $fixture 'open-parent-stdin.ps1'
    [IO.File]::WriteAllText($stdinScript,@'
param([string]$Root)
. (Join-Path $Root 'scripts/factory-common.ps1')
$run=Invoke-FactoryNativeProcess pwsh @('-NoProfile','-Command','[Console]::Write([Console]::In.ReadToEnd().Length)') -TimeoutSeconds 5 -KillProcessTreeOnTimeout
if($run.exitCode -ne 0 -or $run.stdout -ne '0'){exit 1}
Write-Output 'stdin closed'
'@)
    $start=[Diagnostics.ProcessStartInfo]::new()
    $start.FileName=Get-FactoryPowerShellCommand
    $start.ArgumentList.Add('-NoProfile');$start.ArgumentList.Add('-File');$start.ArgumentList.Add($stdinScript);$start.ArgumentList.Add($PluginRoot)
    $start.UseShellExecute=$false;$start.CreateNoWindow=$true
    $start.RedirectStandardInput=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
    $outer=[Diagnostics.Process]::new();$outer.StartInfo=$start
    try {
        $watch=[Diagnostics.Stopwatch]::StartNew()
        $null=$outer.Start()
        # Keep the outer input open as the incident service does.
        $outerOut=$outer.StandardOutput.ReadToEndAsync();$outerErr=$outer.StandardError.ReadToEndAsync()
        $finished=$outer.WaitForExit(10000)
        if(-not $finished){$outer.Kill($true)}
        Assert-Pwsh7 ($finished -and $outer.ExitCode -eq 0 -and $outerOut.Result -match 'stdin closed' -and $watch.Elapsed.TotalSeconds -lt 5) 'A native validation inherited an open service stdin and hung while reading it.'
    } finally { $outer.Dispose() }
    foreach($file in @((Read-FactoryJson (Join-Path $PluginRoot 'MANIFEST.json')).files|Where-Object {$_ -match '\.ps1$' -and $_ -notmatch '^tests/'})){
        $path=Join-Path $PluginRoot $file
        $text=[IO.File]::ReadAllText($path)
        Assert-Pwsh7 ($text -match '(?m)^#requires -Version 7\.6') "A production entrypoint lacks its runtime gate: $file"
        $tokens=$null;$errors=$null;$ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$errors)
        Assert-Pwsh7 (-not $errors) "Invalid PowerShell 7 source: $file"
        foreach($command in $ast.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst]},$true)){
            Assert-Pwsh7 ($command.GetCommandName() -notin @('powershell','powershell.exe')) "A production command still launches the legacy host: $file"
            foreach($element in @($command.CommandElements|Where-Object {$_ -is [Management.Automation.Language.StringConstantExpressionAst]})){
                Assert-Pwsh7 ($element.Value -notin @('powershell','powershell.exe') -and $element.Value -notlike '*WindowsPowerShell\v1.0*') "A production launcher still names the legacy executable: $file"
            }
        }
    }
    $jsonFile=Join-Path $fixture 'roundtrip.json'
    $stamp='2026-10-24T13:41:51.8523645Z'
    Write-FactoryJsonAtomic $jsonFile @{createdAt=$stamp;offset='2026-10-24T16:41:51.8523645+03:00';text="Run's <task> & Σ \u0027";items=@('one')}
    $roundtrip=Read-FactoryJson $jsonFile
    Assert-Pwsh7 ($roundtrip.createdAt -is [string] -and $roundtrip.createdAt -ceq $stamp -and $roundtrip.offset -ceq '2026-10-24T16:41:51.8523645+03:00') 'State dates changed type, offset or precision.'
    Assert-Pwsh7 ($roundtrip.text -ceq "Run's <task> & Σ \u0027" -and @($roundtrip.items).Count -eq 1) 'State strings or single-element arrays changed meaning.'
    $golden=[ordered]@{text="Run's <task> & Σ \u0027";createdAt=$stamp}|ConvertTo-Json -EscapeHandling EscapeHtml -Compress
    $expected='{"text":"Run\u0027s \u003ctask\u003e \u0026 Σ \\u0027","createdAt":"2026-10-24T13:41:51.8523645Z"}'
    Assert-Pwsh7 ($golden -ceq $expected) 'New canonical JSON changed the established escaped-string representation.'
    $sha='a'*40
    $plan=[pscustomobject]@{version=1;taskId='local:runtime';taskCommit=$sha;remote='origin';developmentBranch='develop';developmentBase=('b'*40);productionBranch='';productionBase='';productionMode='development-only';allowUnrelatedDevelopCommitsToProduction=$false;integrationTestCommands=@("Write-Output 'checked'");releaseTestCommands=@();autoPushDevelopment=$true;autoPromoteToProduction=$false;createdAt=$stamp}
    $nativeHash=Get-FactoryIntegrationPlanHash $plan
    $plan|Add-Member -NotePropertyName planHash -NotePropertyValue $nativeHash
    Write-FactoryJsonAtomic $jsonFile $plan
    $stored=Read-FactoryJson $jsonFile
    Assert-Pwsh7 ((Assert-FactoryIntegrationPlan $stored $plan.taskId $sha) -ceq $stored.planHash) 'Stored canonical approval identity changed.'
    $stored.planHash=Get-FactoryIntegrationPlanHash $stored -LegacyPowerShell7
    Assert-Pwsh7 ($stored.planHash -cne $nativeHash) 'Legacy escaping fixture did not exercise a different stored hash.'
    Assert-Pwsh7 ((Assert-FactoryIntegrationPlan $stored $plan.taskId $sha) -ceq $stored.planHash) 'Stored legacy approval identity changed during verification.'
    $stored.integrationTestCommands=@('unreviewed replacement')
    Assert-Pwsh7Throws {Assert-FactoryIntegrationPlan $stored $plan.taskId $sha} 'hash is invalid'
    $repo=Join-Path $fixture 'repository';$null=New-Item -ItemType Directory -Path $repo
    git -C $repo init --quiet
    if($LASTEXITCODE){throw 'Cannot initialize runtime fixture.'}
    $ctx=& (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize|ConvertFrom-Json -DateKind String
    $upstream=[pscustomobject]@{id='701';title="Run's <task> & Σ \u0027";status='done';commit=$sha;runId='one';attempts=1;integration=@{status='published';taskCommit=$sha};production=@{status='published';taskCommit=$sha}}
    $downstream=[pscustomobject]@{id='702';title='Downstream';status='done';commit=('c'*40);runId='one';attempts=1}
    $mutex=Enter-FactoryMutex $ctx.projectKey
    try{$state=Read-FactoryJson $ctx.statePath;$state.tasks=@($upstream,$downstream);Write-FactoryJsonAtomic $ctx.statePath $state}finally{Exit-FactoryMutex $mutex}
    $hidden=Join-Path $fixture 'hidden-ancestor';$null=New-Item -ItemType Directory -Path $hidden
    [IO.File]::SetAttributes($hidden,[IO.FileAttributes]::Directory -bor [IO.FileAttributes]::Hidden)
    $configurationFile=Join-Path $fixture 'rocks.json'
    Write-FactoryJsonAtomic $configurationFile @{claudePath='must-never-run';timeoutMinutes=1;direct=@{enabled=$true;coordinatorId='runtime-fixture';memoryDir=(Join-Path $hidden 'rocks')};orchestrators=@(@{name='alpha';epicGid='700';epicUrl='https://app.asana.com/0/0/700';repoPath=$repo;ownedTasks=@(@{taskId='701';repository=$repo},@{taskId='702';repository=$repo;prerequisites=@(@{taskId='701';repository=$repo;stage='production'})});watchedTasks=@();extraDirs=@()})}
    $rock=Get-FactoryRockConfiguration -ConfigPath $configurationFile
    Assert-Pwsh7 ($null -ne $rock) 'Hidden ancestor was mistaken for an absent or unsafe directory.'
    Sync-FactoryRockCoordinatorInputs $rock
    $paths=Get-FactoryRockPaths $rock '700'
    $first=@(Get-ChildItem $paths.events -File -Filter '*.json'|ForEach-Object {Read-FactoryJson $_.FullName})
    Assert-Pwsh7 ($first.Count -eq 1 -and $first[0].payload.prerequisites.ready) 'A satisfied prerequisite did not create exactly one event.'
    Sync-FactoryRockCoordinatorInputs $rock
    Assert-Pwsh7 (@(Get-ChildItem $paths.events -File -Filter '*.json').Count -eq 1) 'Stable prerequisites generated a duplicate event.'
    $mutex=Enter-FactoryMutex $ctx.projectKey
    try{$state=Read-FactoryJson $ctx.statePath;$state.tasks[0].runId='two';Write-FactoryJsonAtomic $ctx.statePath $state}finally{Exit-FactoryMutex $mutex}
    Sync-FactoryRockCoordinatorInputs $rock
    Assert-Pwsh7 (@(Get-ChildItem $paths.events -File -Filter '*.json').Count -eq 2) 'A genuine prerequisite run change was suppressed.'
    Assert-Pwsh7 (-not (Read-FactoryJson $ctx.statePath).active -and -not (Read-FactoryJson $ctx.statePath).paused) 'Runtime validation changed Factory activity or pause.'
    Write-Output 'PowerShell 7 runtime migration regressions passed (child host, source audit, state dates, legacy plans, hidden ancestors and dependency identity).'
}finally{
    $env:CLAUDE_FACTORY_HOME=$savedHome
    $absolute=[IO.Path]::GetFullPath($fixture);$prefix=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\factory-pwsh7-runtime-'
    if($absolute.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)){Remove-Item -LiteralPath $absolute -Recurse -Force}
}
