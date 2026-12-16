#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')

function Assert-ReviewLock { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-review-lock-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$shimDir = Join-Path $fixture 'bin'
$marker = Join-Path $fixture 'git-paused.marker'
$savedHome = $env:CLAUDE_FACTORY_HOME
$reviewProcess = $null

function Start-PausedReview {
    param([string]$ReviewPath)
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = (Get-Command pwsh).Source
    foreach ($argument in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PluginRoot 'scripts/record-review.ps1'), '-Repository', $repository,
        '-TaskId', 'review-lock', '-ReviewPath', $ReviewPath)) {
        [void]$start.ArgumentList.Add($argument)
    }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.Environment['PATH'] = "$shimDir$([IO.Path]::PathSeparator)$($start.Environment['PATH'])"
    $start.Environment['CLAUDE_FACTORY_HOME'] = $env:CLAUDE_FACTORY_HOME
    $start.Environment['FACTORY_REVIEW_TEST_MARKER'] = $marker
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    Assert-ReviewLock $process.Start() 'Could not start the review fixture.'
    return $process
}

try {
    New-Item -ItemType Directory -Path $repository, $shimDir -Force | Out-Null
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
    $realGit = @(Get-Command git -CommandType Application)[0].Source
    & $realGit -C $repository init -b develop --quiet
    & $realGit -C $repository config user.name 'Review fixture'
    & $realGit -C $repository config user.email 'review@example.test'
    & $realGit -C $repository config commit.gpgsign false
    & $realGit -C $repository config core.hooksPath (Join-Path $fixture 'no-hooks')
    [IO.File]::WriteAllText((Join-Path $repository 'README.md'), "Fixture`n")
    & $realGit -C $repository add .
    & $realGit -C $repository commit -m initial --quiet
    Assert-ReviewLock ($LASTEXITCODE -eq 0) 'Could not create the fixture base commit.'
    # Seed the remote-tracking ref locally. The shim below makes fetch a
    # deterministic pause without contacting any remote.
    & $realGit -C $repository update-ref refs/remotes/origin/develop HEAD
    Assert-ReviewLock ($LASTEXITCODE -eq 0) 'Could not seed the fixture review base.'
    $context = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.productionBranch = ''
    $config.autoPushDevelopment = $true
    Write-FactoryJsonAtomic $context.configPath $config
    $worktree = Join-Path $context.worktreeRoot 'review-lock'
    & $realGit -C $repository worktree add -b factory-worker/review-lock $worktree --quiet
    Assert-ReviewLock ($LASTEXITCODE -eq 0) 'Could not create the fixture worker worktree.'
    [IO.File]::WriteAllText((Join-Path $worktree 'review.txt'), "Reviewed`n")
    & $realGit -C $worktree add .
    & $realGit -C $worktree commit -m reviewed --quiet
    Assert-ReviewLock ($LASTEXITCODE -eq 0) 'Could not create the fixture worker commit.'
    $commit = (& $realGit -C $worktree rev-parse HEAD).Trim()
    $now = Get-FactoryUtcTimestamp
    $task = [pscustomobject]@{
        id = 'review-lock'; title = 'Review lock fixture'; status = 'awaiting-review'
        branch = 'factory-worker/review-lock'; worktree = $worktree; commit = $commit
        workerResult = [pscustomobject]@{ status = 'completed'; commit = $commit }
        review = $null; approval = $null; updatedAt = $now
    }
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @($task)
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $reviewPath = Join-Path $context.sessionsPath 'review-lock.review.json'
    $reviewInput = [pscustomobject]@{
        commit = $commit; verdict = 'approved'; summary = 'Fixture review approves the change.'
        humanCall = [pscustomobject]@{ required = $false; reason = '' }
        integrationTestCommands = @('git diff --check')
    }
    Write-FactoryJsonAtomic $reviewPath $reviewInput

    # Project-context never fetches. The marker means the approved review is
    # paused in its local Git fetch, where the incident's lock was held.
    $shim = "@echo off`r`nif /I `"%3`"==`"fetch`" (`r`n  echo paused>`"%FACTORY_REVIEW_TEST_MARKER%`"`r`n  pwsh -NoProfile -Command `"Start-Sleep -Seconds 5`" >nul`r`n  exit /b 0`r`n)`r`n`"$realGit`" %*`r`n"
    [IO.File]::WriteAllText((Join-Path $shimDir 'git.cmd'), $shim)
    $reviewProcess = Start-PausedReview $reviewPath
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath $marker) -and [DateTime]::UtcNow -lt $deadline -and -not $reviewProcess.HasExited) {
        Start-Sleep -Milliseconds 50
    }
    Assert-ReviewLock (Test-Path -LiteralPath $marker) 'The review fixture did not reach its paused Git command.'
    $probe = $null
    try {
        $probe = Enter-FactoryMutex -ProjectKey $context.projectKey -TimeoutMilliseconds 1000
    } finally { Exit-FactoryMutex $probe }
    Assert-ReviewLock $reviewProcess.WaitForExit(15000) 'The review fixture did not finish.'
    $stdout = $reviewProcess.StandardOutput.ReadToEnd()
    $stderr = $reviewProcess.StandardError.ReadToEnd()
    Assert-ReviewLock ($reviewProcess.ExitCode -eq 0) "The review fixture failed: $stderr"
    $result = $stdout | ConvertFrom-Json -DateKind String
    Assert-ReviewLock ($result.verdict -eq 'approved' -and $result.planHash.Length -eq 64) 'The approved review plan was not recorded.'

    # A concurrent state change during fetch must invalidate the snapshot. The
    # review input remains available for a deliberate retry.
    Write-FactoryJsonAtomic $reviewPath $reviewInput
    Remove-Item -LiteralPath $marker
    $reviewProcess.Dispose()
    $reviewProcess = Start-PausedReview $reviewPath
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath $marker) -and [DateTime]::UtcNow -lt $deadline -and -not $reviewProcess.HasExited) {
        Start-Sleep -Milliseconds 50
    }
    Assert-ReviewLock (Test-Path -LiteralPath $marker) 'The second review did not reach the paused Git fetch.'
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey -TimeoutMilliseconds 1000
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks[0].status = 'held'
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    Assert-ReviewLock $reviewProcess.WaitForExit(15000) 'The stale review fixture did not finish.'
    $staleError = $reviewProcess.StandardError.ReadToEnd()
    Assert-ReviewLock ($reviewProcess.ExitCode -ne 0 -and $staleError -match 'changed during review validation') 'A stale review overwrote a concurrent task change.'
    Assert-ReviewLock (Test-Path -LiteralPath $reviewPath) 'A rejected stale review removed its retry input.'
    Assert-ReviewLock ((Read-FactoryJson $context.statePath).tasks[0].status -eq 'held') 'A rejected stale review changed task status.'
    Write-Host 'record-review releases the state lock during fetch and rejects stale review state.'
} finally {
    if ($null -ne $reviewProcess) {
        if (-not $reviewProcess.HasExited) { $reviewProcess.Kill() }
        $reviewProcess.Dispose()
    }
    if ($null -eq $savedHome) { Remove-Item Env:CLAUDE_FACTORY_HOME -ErrorAction SilentlyContinue }
    else { $env:CLAUDE_FACTORY_HOME = $savedHome }
    $absolute = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-review-lock-'
    if ($absolute.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)) {
        Remove-Item -LiteralPath $absolute -Recurse -Force
    }
}
