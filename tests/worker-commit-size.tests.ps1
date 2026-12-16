#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')

function Assert-CommitSize($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Invoke-FixtureGit([string]$Path, [string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess git (@('-C', $Path) + $Arguments)
    if ($run.exitCode -ne 0) { throw $run.output }
    return $run.stdout
}

function Send-SizeResult($Result) {
    $hook = @{
        cwd = $worktree; session_id = $task.backgroundSession.sessionId; hook_event_name = 'Stop'
        last_assistant_message = "FACTORY_RESULT`n" + ($Result | ConvertTo-Json -Depth 10 -Compress)
    } | ConvertTo-Json -Compress
    return $hook | & (Get-FactoryPowerShellCommand) -NoProfile -File (Join-Path $PluginRoot 'scripts/capture-worker-stop.ps1')
}

function Invoke-ResetGuard([string]$Command) {
    $hook = @{ cwd = $worktree; tool_name = 'Bash'; tool_input = @{ command = $Command } } | ConvertTo-Json -Compress
    $response = $hook | & (Get-FactoryPowerShellCommand) -NoProfile -File (Join-Path $PluginRoot 'scripts/worker-git-guard.ps1') 2>&1
    return [pscustomobject]@{ exitCode = $LASTEXITCODE; message = $response -join "`n" }
}

function Start-FixtureRework($Task) {
    $Task.status = 'running'
    Set-FactoryProperty $Task 'reworkRequestedAt' (Get-FactoryUtcTimestamp)
    $state.tasks = @($Task)
    Save-FixtureState
}

function Save-FixtureState {
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex -Mutex $mutex }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('commit-size-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
$oldHome = $env:CLAUDE_FACTORY_HOME
$oldDebug = $env:CLAUDE_FACTORY_HOOK_DEBUG
$oldTaskId = $env:CLAUDE_FACTORY_TASK_ID
$oldRealGit = $env:CLAUDE_FACTORY_REAL_GIT
$oldWorktree = $env:CLAUDE_FACTORY_WORKTREE
try {
    $repo = Join-Path $root 'repo'
    $null = New-Item -ItemType Directory -Path $repo -Force
    $env:CLAUDE_FACTORY_HOME = Join-Path $root 'private'
    $env:CLAUDE_FACTORY_HOOK_DEBUG = '1'
    $env:CLAUDE_FACTORY_TASK_ID = 'size'
    $null = Invoke-FixtureGit $repo @('init', '-b', 'develop')
    $null = Invoke-FixtureGit $repo @('config', 'user.name', 'Fixture')
    $null = Invoke-FixtureGit $repo @('config', 'user.email', 'fixture@example.invalid')
    $null = Invoke-FixtureGit $repo @('config', 'commit.gpgsign', 'false')
    $null = Invoke-FixtureGit $repo @('commit', '--allow-empty', '-m', 'base')
    $base = Invoke-FixtureGit $repo @('rev-parse', 'HEAD')
    $null = Invoke-FixtureGit $repo @('update-ref', 'refs/remotes/origin/develop', $base)
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize | ConvertFrom-FactoryProjectContextOutput
    $config = Read-FactoryJson $context.configPath
    Set-FactoryProperty $config 'commitSize' ([pscustomobject]@{ excludeGlobs = @('generated/*') })
    Write-FactoryJsonAtomic $context.configPath $config
    $branch = 'factory-worker/size'
    $worktree = Join-Path $context.worktreeRoot 'size'
    $null = Invoke-FixtureGit $repo @('worktree', 'add', '-b', $branch, $worktree, $base)
    $sessionId = [guid]::NewGuid().ToString()
    $task = [pscustomobject]@{
        id = 'size'; title = 'Commit size fixture'; status = 'running'; startMode = 'auto'; attempts = 1
        branch = $branch; worktree = $worktree; commit = $null; workerResult = $null; resultRecordedAt = $null
        backgroundSession = [pscustomobject]@{ runtime = 'claude'; id = 'fixture-worker'; sessionId = $sessionId; state = 'working' }
    }
    $state = Read-FactoryJson $context.statePath
    $state.tasks = @($task)
    Save-FixtureState
    Set-Content -LiteralPath (Join-Path $worktree 'oversized.txt') -Value (1..301)
    $null = Invoke-FixtureGit $worktree @('add', 'oversized.txt')
    $null = Invoke-FixtureGit $worktree @('commit', '-m', 'Oversized change')
    $oversized = Invoke-FixtureGit $worktree @('rev-parse', 'HEAD')
    $result = @{
        taskId = 'size'; status = 'completed'; branch = $branch; worktree = $worktree; commit = $oversized
        tests = @(@{ command = 'git diff --check'; status = 'passed'; summary = 'Clean.' })
    }
    $correction = Send-SizeResult $result | ConvertFrom-Json
    $saved = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-CommitSize ($LASTEXITCODE -eq 0 -and $correction.decision -eq 'block' -and
        $correction.reason.Contains("$oversized (301 measured lines)") -and
        $correction.reason.Contains("git reset $base")) 'The Claude Stop hook did not return the exact correction to the worker.'
    Assert-CommitSize ($saved.status -eq 'running' -and -not $saved.commit -and -not $saved.resultRecordedAt) 'The oversized result was retained or stopped working.'

    foreach ($invalid in @('too short', ('x' * 501))) {
        $result.commitNotes = @(@{ commit = $oversized; oversizeReason = $invalid })
        Assert-CommitSize ((Send-SizeResult $result | ConvertFrom-Json).decision -eq 'block') 'An invalid exception satisfied the size gate.'
    }
    $reason = 'The fixture and its rollback must be applied as one migration.'
    $result.commitNotes = @(@{ commit = $oversized; oversizeReason = $reason })
    $null = Send-SizeResult $result
    $saved = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-CommitSize ($saved.status -eq 'awaiting-review' -and $saved.commit -eq $oversized -and
        $saved.workerResult.commitSizes[0].oversizeReason -ceq $reason) 'A valid exception was not accepted and recorded.'
    $inspect = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/factory-cli.ps1'), 'inspect', 'size', '-Repository', $repo, '-NoReconcile')
    Assert-CommitSize ($inspect.exitCode -eq 0 -and $inspect.stdout -match 'measured=301.*aboveTarget=True.*aboveLimit=True' -and
        $inspect.stdout.Contains("oversizeReason: $reason")) 'Inspect omitted the measurement, flags, or reason.'

    Start-FixtureRework $saved
    Set-Content -LiteralPath (Join-Path $worktree 'slice-a.txt') -Value (1..300)
    Set-Content -LiteralPath (Join-Path $worktree 'slice-b.txt') -Value 'one line'
    Set-Content -LiteralPath (Join-Path $worktree 'package-lock.json') -Value (1..5000)
    $null = New-Item -Path (Join-Path $worktree 'generated') -ItemType Directory
    Set-Content -LiteralPath (Join-Path $worktree 'generated/output.txt') -Value (1..500)
    [IO.File]::WriteAllBytes((Join-Path $worktree 'binary.dat'), [byte[]]@(0, 255, 0))
    $null = Invoke-FixtureGit $worktree @('add', '.')
    $null = Invoke-FixtureGit $worktree @('commit', '-m', 'Unaccepted rework')
    $oversizedRework = Invoke-FixtureGit $worktree @('rev-parse', 'HEAD')
    Set-Content -LiteralPath (Join-Path $worktree 'followup.txt') -Value 'small follow-up'
    $null = Invoke-FixtureGit $worktree @('add', 'followup.txt')
    $null = Invoke-FixtureGit $worktree @('commit', '-m', 'Small follow-up after oversized commit')
    $result.commit = Invoke-FixtureGit $worktree @('rev-parse', 'HEAD')
    $result.Remove('commitNotes')
    $correction = Send-SizeResult $result | ConvertFrom-Json
    Assert-CommitSize ($correction.reason.Contains("$oversizedRework (301 measured lines)") -and
        $correction.reason.Contains("git reset $oversized") -and -not $correction.reason.Contains("$oversized (301")) 'The rework correction counted retained commits or picked the wrong reset boundary.'
    $guard = Invoke-ResetGuard "git reset $base"
    Assert-CommitSize ($guard.exitCode -eq 2 -and $guard.message -match 'retained task boundary') "The Claude guard did not deny the retained-history reset: $($guard.message)"
    Assert-CommitSize ((Invoke-ResetGuard 'git rebase HEAD^').message -match 'permissionDecision.*deny') 'The Claude guard allowed rebase.'
    $guard = Invoke-ResetGuard "git reset --soft $oversized"
    Assert-CommitSize ($guard.exitCode -eq 0) "The Claude guard rejected a safe soft reset: $($guard.message)"
    $guard = Invoke-ResetGuard "git reset $oversized"
    Assert-CommitSize ($guard.exitCode -eq 0) "The Claude guard rejected a safe mixed reset: $($guard.message)"

    $env:CLAUDE_FACTORY_REAL_GIT = (Get-Command git -CommandType Application | Select-Object -First 1).Source
    $env:CLAUDE_FACTORY_WORKTREE = $worktree
    $proxy = Join-Path $PluginRoot 'scripts/codex-git-proxy.ps1'
    $denied = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', $proxy, 'reset', '--soft', $base) -WorkingDirectory $worktree
    Assert-CommitSize ($denied.exitCode -eq 2 -and $denied.stderr -match 'retained task boundary') 'The Codex guard did not deny the retained-history reset.'
    $denied = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', $proxy, 'rebase', $base) -WorkingDirectory $worktree
    Assert-CommitSize ($denied.exitCode -eq 2 -and $denied.stderr -match "blocked 'rebase'") 'The Codex guard allowed rebase.'
    $reset = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', $proxy, 'reset', '--soft', $oversized) -WorkingDirectory $worktree
    Assert-CommitSize ($reset.exitCode -eq 0 -and (Invoke-FixtureGit $worktree @('diff', '--cached', '--name-only')) -match 'slice-a') "Soft reset did not preserve staged changes. $($reset.output)"
    $reset = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', $proxy, 'reset', $oversized) -WorkingDirectory $worktree
    Assert-CommitSize ($reset.exitCode -eq 0 -and -not (Invoke-FixtureGit $worktree @('diff', '--cached', '--name-only'))) "Mixed reset did not unstage the split. $($reset.output)"
    $null = Invoke-FixtureGit $worktree @('add', 'slice-a.txt', 'package-lock.json', 'generated/output.txt', 'binary.dat')
    $null = Invoke-FixtureGit $worktree @('commit', '-m', 'First slice and excluded files')
    $null = Invoke-FixtureGit $worktree @('add', 'slice-b.txt', 'followup.txt')
    $null = Invoke-FixtureGit $worktree @('commit', '-m', 'Second slice')
    $result.commit = Invoke-FixtureGit $worktree @('rev-parse', 'HEAD')
    $null = Send-SizeResult $result
    $saved = (Read-FactoryJson $context.statePath).tasks[0]
    $sizes = @($saved.workerResult.commitSizes)
    Assert-CommitSize ($saved.status -eq 'awaiting-review' -and $sizes.Count -eq 3 -and $sizes[0].oversizeReason -ceq $reason -and
        $sizes[1].changed -eq 5800 -and $sizes[1].measured -eq 300 -and $sizes[1].binaryFiles -eq 1 -and -not $sizes[1].aboveLimit) 'The split result did not pass with retained, lock, generated, and binary files.'

    Start-FixtureRework $saved
    Set-FactoryProperty $config.commitSize 'enforce' $false
    Set-FactoryProperty $config.commitSize 'limit' 275
    Set-FactoryProperty $config.commitSize 'target' 200
    Write-FactoryJsonAtomic $context.configPath $config
    Set-Content -LiteralPath (Join-Path $worktree 'advisory.txt') -Value (1..276)
    $null = Invoke-FixtureGit $worktree @('add', 'advisory.txt')
    $null = Invoke-FixtureGit $worktree @('commit', '-m', 'Advisory change')
    $result.commit = Invoke-FixtureGit $worktree @('rev-parse', 'HEAD')
    $null = Send-SizeResult $result
    $null = & (Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1') -Repository $repo -ProjectContext $context -WorkerStopTaskId 'size'
    $saved = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-CommitSize ($saved.status -eq 'awaiting-review' -and $saved.workerResult.commitSizes[-1].aboveLimit -and
        $saved.workerResult.commitSizes[-1].aboveTarget -and -not $saved.workerResult.commitSizes[-1].oversizeReason) 'Advisory mode did not accept and mark the oversized commit.'

    $config.commitSize.enforce = $true
    Write-FactoryJsonAtomic $context.configPath $config
    $threadId = [guid]::NewGuid().ToString()
    $initialTranscript = Join-Path $root 'initial.jsonl'
    $saved.backgroundSession = [pscustomobject]@{
        runtime = 'codex'; id = 'codex-fixture'; sessionId = $threadId; state = 'working'
        name = 'Codex fixture'; transcriptPath = $initialTranscript
    }
    Start-FixtureRework $saved
    $promptPath = Join-Path $context.sessionsPath 'size.prompt.txt'
    Set-Content -LiteralPath $promptPath -Value 'Fixture prompt'
    Write-FactoryJsonAtomic (Join-Path $context.sessionsPath 'size.json') @{ promptPath = $promptPath }
    Set-Content -LiteralPath (Join-Path $worktree 'codex.txt') -Value (1..276)
    $null = Invoke-FixtureGit $worktree @('add', 'codex.txt')
    $null = Invoke-FixtureGit $worktree @('commit', '-m', 'Codex change needs a reason')
    $result.commit = Invoke-FixtureGit $worktree @('rev-parse', 'HEAD')
    $initial = "FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 10 -Compress)
    $terminal = @{ type = 'turn.completed' } | ConvertTo-Json -Compress
    $message = @{ type = 'item.completed'; item = @{ type = 'agent_message'; text = $initial } } | ConvertTo-Json -Compress
    Set-Content -LiteralPath $initialTranscript -Value @($message, $terminal)
    $result.commitNotes = @(@{ commit = $result.commit; oversizeReason = $reason })
    Set-Content -LiteralPath (Join-Path $root 'corrected.txt') -Value ('FACTORY_RESULT' + "`n" + ($result | ConvertTo-Json -Depth 10 -Compress))
    $fakeCodex = Join-Path $root 'codex-fixture.exe'
    Build-FactoryTestExecutable -OutputAssembly $fakeCodex -TypeDefinition @'
using System;
using System.IO;

public static class CorrectionFixture {
    public static int Main(string[] args) {
        string root = AppDomain.CurrentDomain.BaseDirectory;
        File.WriteAllLines(Path.Combine(root, "resume-args.txt"), args);
        File.WriteAllText(Path.Combine(root, "resume-prompt.txt"), Console.In.ReadToEnd());
        int output = Array.IndexOf(args, "--output-last-message");
        if (output < 0 || Array.IndexOf(args, "resume") < 0) return 1;
        File.Copy(Path.Combine(root, "corrected.txt"), args[output + 1]);
        Console.WriteLine("{\"type\":\"turn.completed\"}");
        return 0;
    }
}
'@
    $reconcile = Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1'
    $null = & $reconcile -Repository $repo -ProjectContext $context -CodexCommand $fakeCodex
    $saved = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-CommitSize ($saved.status -eq 'running' -and $saved.commitSizeCorrection.delivery -eq 'resumed' -and
        $saved.backgroundSession.sessionId -eq $threadId -and $saved.commit -ne $result.commit) "Codex did not resume the rejected result in its original session. $($saved.error)"
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt 10 -and -not (Test-Path -LiteralPath $saved.backgroundSession.lastMessagePath)) {
        Start-Sleep -Milliseconds 100
    }
    Assert-CommitSize ((Get-Content -LiteralPath (Join-Path $root 'resume-args.txt')) -contains $threadId) 'The native Codex resume command did not receive the original thread ID.'
    Assert-CommitSize ((Get-Content -LiteralPath (Join-Path $root 'resume-prompt.txt') -Raw).Contains("$($result.commit) (276 measured lines)")) 'The resumed Codex worker did not receive the correction prompt.'
    $null = & $reconcile -Repository $repo -ProjectContext $context -CodexCommand $fakeCodex
    $saved = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-CommitSize ($saved.status -eq 'awaiting-review' -and $saved.commit -eq $result.commit -and
        $saved.workerResult.commitSizes[-1].oversizeReason -ceq $reason) 'Codex did not accept the corrected result.'

    'Worker commit size gate checks passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $oldHome
    $env:CLAUDE_FACTORY_HOOK_DEBUG = $oldDebug
    $env:CLAUDE_FACTORY_TASK_ID = $oldTaskId
    $env:CLAUDE_FACTORY_REAL_GIT = $oldRealGit
    $env:CLAUDE_FACTORY_WORKTREE = $oldWorktree
    $target = [IO.Path]::GetFullPath($root)
    if ($target.StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $target)) {
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}
