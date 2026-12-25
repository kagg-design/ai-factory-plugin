#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')
function Assert-Hook([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Invoke-HookGit([string]$Directory, [string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess git (@('-C',$Directory) + $Arguments)
    if ($run.exitCode) { throw $run.output }
    return $run.stdout.Trim()
}
function Invoke-HookScript([string]$Script, [string[]]$Arguments, [switch]$Refuse) {
    $run = Invoke-FactoryNativeProcess pwsh (@('-NoProfile','-File',(Join-Path $PluginRoot $Script)) + $Arguments + @('-Repository',$repo)) -TimeoutSeconds 60
    if ([bool]$run.exitCode -ne [bool]$Refuse) { throw "$Script $Arguments returned $($run.exitCode): $($run.output)" }
    return $(if ($Refuse) { $run.output } else { $run.stdout })
}
function Get-InstallCalls { if (Test-Path "$temp/calls") { @(Get-Content "$temp/calls") } else { @() } }
function Save-HookTask($Task) {
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @($state.tasks | Where-Object id -cne $Task.id) + $Task
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
}
function Push-LockChange([string]$Lock) {
    [IO.File]::AppendAllText("$repo/$Lock", "`n")
    $null = Invoke-HookGit $repo @('commit','--no-verify','-am',"Change $Lock")
    $null = Invoke-HookGit $repo @('push','--no-verify',$remote,'main')
}

$previous = @{}
foreach ($key in 'CLAUDE_FACTORY_HOME','PATH','FACTORY_HOOK_FIXTURE','GIT_ALLOW_PROTOCOL','GIT_SSH_COMMAND','GIT_SSH_VARIANT','CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE') {
    $previous[$key] = [Environment]::GetEnvironmentVariable($key)
}
$temp = [IO.Directory]::CreateTempSubdirectory('factory-hook-deps-').FullName
try {
    $repo = Join-Path $temp 'plugin'
    $remote = Join-Path $temp 'remote.git'
    $bin = [IO.Directory]::CreateDirectory("$temp/bin").FullName
    $env:FACTORY_HOOK_FIXTURE = $temp.Replace('\','/')
    $env:CLAUDE_FACTORY_HOME = Join-Path $temp 'private'
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = Join-Path $temp 'worker.tsv'
    $env:PATH = "$bin;$($previous.PATH)"
    # The push URL names GitHub. This transport delivers it to the local bare remote.
    $env:GIT_ALLOW_PROTOCOL = 'file:ssh'
    $env:GIT_SSH_VARIANT = 'simple'
    $env:GIT_SSH_COMMAND = "sh '$env:FACTORY_HOOK_FIXTURE/ssh.sh'"
    [IO.File]::WriteAllText("$temp/ssh.sh", "exec git receive-pack `"`$FACTORY_HOOK_FIXTURE/remote.git`"`n")

    # Fake package managers. run-s and phpcs exist only where one of them ran.
    # An installation does not receive the fixture variable, so they use their own location.
    [IO.File]::WriteAllText("$temp/run-s", "#!/bin/sh`necho `"`$PWD `$*`" >> `"`$FACTORY_HOOK_FIXTURE/hooks`"`n")
    [IO.File]::WriteAllText("$bin/npm.cmd", (@('@echo off','if "%1"=="prefix" (echo %~dp0prefix& exit /b 0)','echo npm %*^|%CD%>>"%~dp0..\calls"',
        'if exist "%~dp0..\fail-npm" (echo npm ERR! registry offline& exit /b 7)',
        'if not exist node_modules\.bin mkdir node_modules\.bin',
        'copy /y "%~dp0..\run-s" node_modules\.bin\run-s >nul') -join "`r`n"))
    [IO.File]::WriteAllText("$bin/composer.cmd", (@('@echo off','echo composer %*^|%CD%>>"%~dp0..\calls"',
        'if not exist .vendor\bin mkdir .vendor\bin .vendor\composer','echo.>.vendor\bin\phpcs',
        'echo {"packages":[]}>.vendor\composer\installed.json') -join "`r`n"))
    Build-FactoryTestExecutable -OutputAssembly "$bin/gh.exe" -TypeDefinition @'
using System;
using System.IO;
public static class HookGitHub {
    public static int Main(string[] args) {
        string root = Environment.GetEnvironmentVariable("FACTORY_HOOK_FIXTURE");
        string cmd = String.Join(" ",args), opened = Path.Combine(root,"opened");
        if (cmd.StartsWith("pr checks ")) Console.WriteLine("[]");
        else if (cmd.Contains("/pulls?")) Console.WriteLine(File.Exists(opened) ? "["+File.ReadAllText(opened)+"]" : "[]");
        else if (cmd.Contains("POST repos/example/demo/pulls")) { File.Copy(Path.Combine(root,"pull"),opened); Console.WriteLine("{}"); }
        else return 2;
        return 0;
    }
}
'@
    $fakeClaude = Join-Path $temp 'claude.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakeClaude.cs') -OutputAssembly $fakeClaude

    $null = Invoke-HookGit $temp @('init','-q','-b','main',$repo)
    $null = Invoke-HookGit $temp @('init','-q','--bare',$remote)
    foreach ($pair in @(@('user.name','Hook test'), @('user.email','hook@example.test'), @('core.hooksPath','.githooks'), @('core.autocrlf','false'))) {
        $null = Invoke-HookGit $repo (@('config') + $pair)
    }
    $null = [IO.Directory]::CreateDirectory("$repo/.githooks")
    $hook = "#!/bin/sh`nset -e`nnode_modules/.bin/run-s {0}`ntest -f .vendor/bin/phpcs`ntest ! -f `"`$FACTORY_HOOK_FIXTURE/fail-hook`"`n"
    foreach ($entry in @{
        'example.php'='<?php /* Plugin Name: Example */'; '.gitignore'="/node_modules/`n/.vendor/`n/.npmrc`n"
        'composer.json'='{"config":{"vendor-dir":".vendor"},"require-dev":{"a/phpcs":"1"},"scripts":{"test":"exit 1"}}'
        'composer.lock'='{"packages":[{"name":"a/phpcs","version":"1"}]}'
        'package.json'='{"devDependencies":{"npm-run-all":"4"},"scripts":{"test":"exit 1"}}'; 'package-lock.json'='{"packages":{}}'
        '.githooks/pre-commit'=$hook -f 'commit'; '.githooks/pre-push'=$hook -f 'push'
    }.GetEnumerator()) { [IO.File]::WriteAllText("$repo/$($entry.Key)", $entry.Value) }
    $null = Invoke-HookGit $repo @('add','.')
    $null = Invoke-HookGit $repo @('update-index','--chmod=+x','.githooks/pre-commit','.githooks/pre-push')
    $null = Invoke-HookGit $repo @('commit','--no-verify','-m','Initial')
    $null = Invoke-HookGit $repo @('remote','add','origin',$remote)
    $null = Invoke-HookGit $repo @('push','--no-verify','origin','main')
    $null = Invoke-HookGit $repo @('remote','set-url','origin','https://github.com/example/demo.git')
    # The primary checkout has its own packages. No worker may touch them.
    $sentry = Join-Path ([IO.Directory]::CreateDirectory("$repo/node_modules").FullName) 'keep.txt'
    [IO.File]::WriteAllText($sentry, 'primary')

    $null = Invoke-HookScript factory.ps1 @('init','--mode','pr-only','--ci-only','--install','--yes')
    $context = Invoke-HookScript scripts/project-context.ps1 @('-Initialize') | ConvertFrom-Json -DateKind String
    # Each worker receives a copy of the private npm settings.
    [IO.File]::WriteAllText("$repo/.npmrc", 'fund=false')
    $settings = Read-FactoryJson $context.configPath
    $settings.copyIgnoredFiles = @('.npmrc')
    Write-FactoryJsonAtomic $context.configPath $settings
    $null = Invoke-HookGit $repo @('remote','set-url','origin',$remote)
    $null = Invoke-HookGit $repo @('remote','set-url','--push','origin','git@github.com:example/demo.git')

    # Doctor tells how to pass a variable on and reports a protected one.
    foreach ($case in @(@(@(), $true, 'add its name to installEnvironment'), @(@('FACTORY_HOOK_ABSENT'), $true, 'FACTORY_HOOK_ABSENT \(not set here\)'), @(@('PATH'), $false, "controls 'PATH'"))) {
        $settings.installEnvironment = $case[0]
        Write-FactoryJsonAtomic $context.configPath $settings
        $report = Invoke-HookScript scripts/factory-doctor.ps1 @('-ClaudeCommand',$fakeClaude,'-CodexCommand',$fakeClaude) | ConvertFrom-Json -DateKind String
        $check = @($report.checks | Where-Object name -ceq 'installEnvironment')[0]
        Assert-Hook ($check.passed -eq $case[1] -and $check.detail -match $case[2]) "Unexpected doctor result: $($check | ConvertTo-Json)"
    }
    $settings.installEnvironment = @()
    Write-FactoryJsonAtomic $context.configPath $settings

    # Creation: every worktree receives its own installation.
    $tasks = @(foreach ($name in 'one','two') {
        [IO.File]::WriteAllText("$temp/$name.md", "Task $name")
        $before = @((Read-FactoryJson $context.statePath).tasks | ForEach-Object id)
        $null = Invoke-HookScript scripts/enqueue-task.ps1 @('-LocalFile',"$temp/$name.md",'-NoResume','-StartMode','auto')
        $task = @((Read-FactoryJson $context.statePath).tasks | Where-Object { $_.id -cnotin $before })[0]
        $null = Invoke-HookScript scripts/start-worker-session.ps1 @('-TaskId',$task.id,'-ClaudeCommand',$fakeClaude)
        Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
    })
    $one, $two = $tasks
    $expected = @(foreach ($task in $tasks) {
        'composer install --no-interaction --no-progress --no-scripts --no-plugins|' + $task.worktree
        "npm ci --ignore-scripts|$($task.worktree)"
    })
    Assert-Hook ((@(Get-InstallCalls) -join "`n") -eq ($expected -join "`n")) "Unexpected installs at creation: $(Get-InstallCalls)"
    foreach ($directory in 'node_modules','.vendor') {
        Assert-Hook (-not ((Get-Item -LiteralPath (Join-Path $one.worktree $directory) -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) "$directory is shared."
    }
    $prompt = Get-Content -LiteralPath (Join-Path $context.sessionsPath "$(ConvertTo-FactoryTaskArtifactName $one.id)-a1-prompt.txt") -Raw
    Assert-Hook ($prompt -match '"dependencies":\s*"auto"' -and $prompt -match '"verificationMode":\s*"ci"') 'The worker lost the installation policy.'

    # The commit hook uses the prepared packages. Sync reinstalls only what changed, only here.
    [IO.File]::WriteAllText((Join-Path $one.worktree 'change.txt'), 'change')
    $null = Invoke-HookGit $one.worktree @('add','.')
    $null = Invoke-HookGit $one.worktree @('commit','-m','Worker change')
    Write-FactoryJsonAtomic $context.testLeasePath ([pscustomobject]@{holder=[pscustomobject]@{token='hook-lease';phase='verify';taskId=$one.id}})
    $syncArgs = @('-TaskId',$one.id,'-Action','prepare','-LeaseToken','hook-lease')
    $count = @(Get-InstallCalls).Count
    Push-LockChange 'package-lock.json'
    $null = Invoke-HookScript scripts/sync-task.ps1 $syncArgs
    $null = Invoke-HookScript scripts/sync-task.ps1 $syncArgs
    $calls = @(Get-InstallCalls)
    Assert-Hook ($calls.Count -eq $count + 1 -and $calls[-1] -eq "npm ci --ignore-scripts|$($one.worktree)") "Unexpected installs after sync: $calls"

    # A failed install restores the commit, names the command and can be retried.
    $head = Invoke-HookGit $one.worktree @('rev-parse','HEAD')
    [IO.File]::WriteAllText("$temp/fail-npm", '')
    Push-LockChange 'package-lock.json'
    $failure = Invoke-HookScript scripts/sync-task.ps1 $syncArgs -Refuse
    Assert-Hook ($failure -match 'npm ci' -and $failure -match 'registry offline') $failure
    Assert-Hook ((Invoke-HookGit $one.worktree @('rev-parse','HEAD')) -ceq $head) 'A failed installation kept the rebased commit.'
    [IO.File]::Delete("$temp/fail-npm")
    $null = Invoke-HookScript scripts/sync-task.ps1 $syncArgs

    # Sync does not install with settings that the worker changed in or removed from its copy.
    $copy = Join-Path $one.worktree '.npmrc'
    $stamp = Join-Path $one.worktree 'node_modules/.factory-package-lock.sha256'
    $count = @(Get-InstallCalls).Count
    foreach ($content in 'https-proxy=http://example.test', '') {
        if ($content) { [IO.File]::WriteAllText($copy, $content) } else { [IO.File]::Delete($copy) }
        [IO.File]::Delete($stamp)
        $failure = Invoke-HookScript scripts/sync-task.ps1 $syncArgs -Refuse
        Assert-Hook ($failure -match '\.npmrc is not the same' -and @(Get-InstallCalls).Count -eq $count) "Sync installed with changed npm settings: $failure"
    }
    # A link would let the worker change the settings of the main checkout as well.
    $null = New-Item -ItemType HardLink -Path $copy -Target "$repo/.npmrc"
    [IO.File]::WriteAllText($copy, 'strict-ssl=false')
    $failure = Invoke-HookScript scripts/sync-task.ps1 $syncArgs -Refuse
    Assert-Hook ($failure -match 'is a link \(HardLink\)' -and @(Get-InstallCalls).Count -eq $count) "Sync installed with linked npm settings: $failure"
    [IO.File]::Delete($copy)
    foreach ($path in $copy, "$repo/.npmrc") { [IO.File]::WriteAllText($path, 'fund=false') }
    $null = Invoke-HookScript scripts/sync-task.ps1 $syncArgs
    Assert-Hook (@(Get-InstallCalls).Count -eq $count + 1) 'Sync did not install after the copy was restored.'

    # The default installs without the scripts of the task. After the operator turns scripts on,
    # sync refuses those that the task added, although the base changed the lock.
    $package = [IO.File]::ReadAllText((Join-Path $one.worktree 'package.json'))
    [IO.File]::WriteAllText((Join-Path $one.worktree 'package.json'), $package.Replace('"scripts":{', '"scripts":{"prepare":"x",'))
    $null = Invoke-HookGit $one.worktree @('commit','--no-verify','-am','Worker script')
    Push-LockChange 'package-lock.json'
    $null = Invoke-HookScript scripts/sync-task.ps1 $syncArgs
    Assert-Hook (@(Get-InstallCalls)[-1] -eq "npm ci --ignore-scripts|$($one.worktree)") 'Sync did not install without scripts.'
    $settings = Read-FactoryJson $context.configPath
    Assert-Hook ($settings.projectProfile.installScripts -eq $false) 'Setup did not save the script default.'
    $settings.projectProfile.installScripts = $true
    Write-FactoryJsonAtomic $context.configPath $settings
    $head = Invoke-HookGit $one.worktree @('rev-parse','HEAD')
    Push-LockChange 'package-lock.json'
    $count = @(Get-InstallCalls).Count
    $failure = Invoke-HookScript scripts/sync-task.ps1 $syncArgs -Refuse
    Assert-Hook ($failure -match "script 'prepare'" -and @(Get-InstallCalls).Count -eq $count -and
        (Invoke-HookGit $one.worktree @('rev-parse','HEAD')) -ceq $head) "Sync accepted an install script of the task: $failure"
    [IO.File]::WriteAllText((Join-Path $one.worktree 'package.json'), $package)
    $null = Invoke-HookGit $one.worktree @('commit','--no-verify','-am','Remove the worker script')
    $null = Invoke-HookScript scripts/sync-task.ps1 $syncArgs
    $expected = "composer install --no-interaction --no-progress|$($one.worktree)", "npm ci|$($one.worktree)"
    Assert-Hook ((@(Get-InstallCalls | Select-Object -Skip $count) -join ',') -eq ($expected -join ',')) 'Sync did not install with scripts after the task script was removed.'

    # Publication runs the real pre-push hook in the worktree.
    $task = Get-FactoryTask (Read-FactoryJson $context.statePath) $one.id
    $task.commit = Invoke-HookGit $task.worktree @('rev-parse','HEAD')
    $task.workerResult = [pscustomobject]@{commit=$task.commit;status='completed';tests=@()}
    $task.status = 'awaiting-review'
    $task.backgroundSession = $null
    Save-HookTask $task
    [IO.File]::WriteAllText("$temp/pull", (@{number=7;html_url='https://github.com/example/demo/pull/7';state='open';merge_commit_sha=$null
        head=@{sha=$task.commit;ref=$task.branch;repo=@{full_name='example/demo'}};base=@{ref='main';repo=@{full_name='example/demo'}}} | ConvertTo-Json -Depth 6 -Compress))
    $reviewPath = Join-Path $context.sessionsPath 'review.json'
    Write-FactoryJsonAtomic $reviewPath ([pscustomobject]@{commit=$task.commit;verdict='approved';summary='Reviewed.';riskNotes=@();humanCall=@{required=$false;reason=''}})
    [IO.File]::WriteAllText("$temp/fail-hook", '')
    $decision = Invoke-HookScript scripts/record-review.ps1 @('-TaskId',$task.id,'-ReviewPath',$reviewPath) | ConvertFrom-Json
    Assert-Hook ($decision.status -eq 'awaiting-review' -and $decision.prError -match 'failed to push') "A failing hook was not reported: $($decision | ConvertTo-Json)"
    $ref = "refs/heads/$($task.branch)"
    Assert-Hook (-not (Invoke-HookGit $remote @('for-each-ref',$ref)) -and -not (Test-Path "$temp/opened")) 'A failing hook did not stop publication.'
    [IO.File]::Delete("$temp/fail-hook")
    $null = Invoke-HookScript scripts/open-task-pr.ps1 @('-TaskId',$task.id)
    Assert-Hook ((Invoke-HookGit $remote @('rev-parse',$ref)) -ceq $task.commit) 'The passing hook did not publish the reviewed commit.'
    $hooks = @(Get-Content "$temp/hooks")
    $folder = Split-Path $task.worktree -Leaf
    Assert-Hook ($hooks.Count -eq 3 -and @($hooks -match [regex]::Escape($folder)).Count -eq 3 -and
        (@($hooks | ForEach-Object { $_.Split(' ')[-1] }) -join ',') -ceq 'commit,push,push') "Unexpected hook runs: $hooks"
    $task = Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
    Assert-Hook ($task.status -eq 'pr-checks' -and $task.review.projectChecks.tests[-1].status -eq 'skipped') 'The local suite was not deferred.'

    # A repeated launch does not copy through a link that the worker left.
    $task = Get-FactoryTask (Read-FactoryJson $context.statePath) $two.id
    $task.status = 'queued'
    $task.backgroundSession = $null
    Save-HookTask $task
    [IO.File]::Delete((Join-Path $two.worktree '.npmrc'))
    $null = New-Item -ItemType HardLink -Path (Join-Path $two.worktree '.npmrc') -Target $sentry
    $failure = Invoke-HookScript scripts/start-worker-session.ps1 @('-TaskId',$two.id,'-ClaudeCommand',$fakeClaude) -Refuse
    Assert-Hook ($failure -match 'is a link \(HardLink\)' -and [IO.File]::ReadAllText($sentry) -ceq 'primary') "The launch copied through a link: $failure"

    # Discarding a worker removes a link that somebody added, never its target.
    [IO.Directory]::Delete((Join-Path $two.worktree 'node_modules'), $true)
    $null = New-Item -ItemType Junction -Path (Join-Path $two.worktree 'node_modules') -Target "$repo/node_modules"
    $null = Invoke-HookScript scripts/reject-task.ps1 @('-TaskId',$two.id,'-Yes','-ClaudeCommand',$fakeClaude)
    Assert-Hook (-not (Test-Path $two.worktree) -and (Test-Path (Join-Path $one.worktree 'node_modules/.bin/run-s'))) 'Cleanup kept the worktree or damaged its sibling.'
    Assert-Hook ((@(Get-ChildItem "$repo/node_modules" -Force).Name -join ',') -ceq 'keep.txt' -and -not (Test-Path "$repo/.vendor")) 'A worker changed the primary checkout.'
    Write-Output 'Worktree hook dependency checks passed.'
} finally {
    foreach ($key in $previous.Keys) { [Environment]::SetEnvironmentVariable($key, $previous[$key]) }
    Get-ChildItem -LiteralPath $temp -Recurse -Force -Attributes ReparsePoint | ForEach-Object { [IO.Directory]::Delete($_.FullName, $false) }
    Remove-Item -LiteralPath $temp -Recurse -Force
}
