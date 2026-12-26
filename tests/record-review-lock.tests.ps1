#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/reviewer.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')

function Assert-ReviewLock { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-review-lock-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$shimDir = Join-Path $fixture 'bin'
$marker = Join-Path $fixture 'git-paused.marker'
$savedHome = $env:CLAUDE_FACTORY_HOME
$review = $null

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
    return [pscustomobject]@{
        process = $process
        stdout = $process.StandardOutput.ReadToEndAsync()
        stderr = $process.StandardError.ReadToEndAsync()
    }
}

function Wait-ReviewFixture {
    param($Review, [string]$Failure, [switch]$UntilPaused)
    $process = $Review.process
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not $process.HasExited -and $clock.Elapsed.TotalSeconds -lt 60) {
        if ($UntilPaused -and [IO.File]::Exists($marker)) { return }
        [void]$process.WaitForExit(50)
    }

    $timedOut = -not $process.HasExited
    if ($timedOut) {
        $process.Kill($true)
        [void]$process.WaitForExit(5000)
    }
    # A descendant can hold a redirected pipe open even after the child exits.
    $drained = [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($Review.stdout, $Review.stderr), 5000)
    if (-not $UntilPaused -and -not $timedOut -and $drained) { return }

    $code = if ($process.HasExited) { $process.ExitCode } else { 'still running' }
    $stdout = if ($Review.stdout.IsCompletedSuccessfully) { $Review.stdout.Result } else { '<incomplete>' }
    $stderr = if ($Review.stderr.IsCompletedSuccessfully) { $Review.stderr.Result } else { '<incomplete>' }
    throw "$Failure Timed out: $timedOut. Exit code: $code. Stdout: $stdout Stderr: $stderr"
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
        # A completed result can precede the terminal session listing. Reconcile
        # skips already settled "done" rows, so use a lagging listing here.
        backgroundSession = [pscustomobject]@{
            runtime = 'claude'; id = 'review-bg'; sessionId = 'review-session'
            state = 'working'; lastSeenAt = $now
            blockedAt = $null; blockedReason = $null; blockedOnPermission = $null
        }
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

    # Pause fetch until the test has finished its concurrent state write.
    $shim = @'
@echo off
if /I "%3"=="fetch" (
  echo paused>"%FACTORY_REVIEW_TEST_MARKER%"
  pwsh -NoProfile -Command "$end = [DateTime]::UtcNow.AddSeconds(30); while ([IO.File]::Exists($env:FACTORY_REVIEW_TEST_MARKER)) { if ([DateTime]::UtcNow -gt $end) { exit 1 }; Start-Sleep -Milliseconds 50 }"
  if errorlevel 1 exit /b 1
  exit /b 0
)
'@ + "`r`n`"$realGit`" %*`r`n"
    [IO.File]::WriteAllText((Join-Path $shimDir 'git.cmd'), $shim)
    $listing = Join-Path $shimDir 'listing.exe'
    Build-FactoryTestExecutable -OutputAssembly $listing -TypeDefinition @'
using System;
class ReviewListing {
    public static int Main(string[] args) {
        if (args.Length != 3 || args[0] != "agents" || args[1] != "--json" || args[2] != "--all") return 1;
        Console.WriteLine(@"[{""id"":""review-bg"",""sessionId"":""review-session"",""state"":""working""}]");
        return 0;
    }
}
'@
    $review = Start-PausedReview $reviewPath
    Wait-ReviewFixture $review -UntilPaused -Failure 'The review fixture did not reach its paused Git command.'
    $probe = $null
    try {
        $probe = Enter-FactoryMutex -ProjectKey $context.projectKey -TimeoutMilliseconds 1000
    } finally { Exit-FactoryMutex $probe }
    $rows = @()
    $tick = & (Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1') `
        -Repository $repository -ProjectContext $context -ClaudeCommand $listing -ClaudeRowsOut ([ref]$rows) | ConvertFrom-Json
    Assert-ReviewLock ($rows.Count -eq 1 -and $rows[0].id -ceq 'review-bg' -and
        $rows[0].sessionId -ceq 'review-session' -and $rows[0].state -ceq 'working') 'Reconcile did not read the expected Claude session listing.'
    $observed = (Read-FactoryJson $context.statePath).tasks[0]
    $seen = $observed.backgroundSession.lastSeenAt
    Assert-ReviewLock ($tick.sessionsSeen -eq 1 -and $tick.changed -eq 0 -and $seen -cgt $now -and
        $null -eq $observed.review) 'Reconcile did not refresh the listed session during validation.'
    Remove-Item -LiteralPath $marker
    Wait-ReviewFixture $review -Failure 'The review fixture did not finish.'
    $stdout = $review.stdout.Result
    $stderr = $review.stderr.Result
    Assert-ReviewLock ($review.process.ExitCode -eq 0) "The review fixture failed: $stderr"
    $result = $stdout | ConvertFrom-Json -DateKind String
    Assert-ReviewLock ($result.verdict -eq 'approved' -and $result.planHash.Length -eq 64) 'The approved review plan was not recorded.'
    # The fixture's legacy low-risk humanCall is accepted, but never auto-GOs.
    Assert-ReviewLock ([string]$result.notice -match 'will not auto-GO' -and $stderr -match 'NOTICE: Legacy low-risk humanCall') "The legacy low-risk review did not print its auto-GO notice: $stderr"
    $recorded =(Read-FactoryJson $context.statePath).tasks[0]
    Assert-ReviewLock ($recorded.review.commit -ceq $commit -and
        $recorded.backgroundSession.lastSeenAt -ceq $seen) 'Recording the review lost the refreshed session observation.'

    # Configured reviewers also compare the task across inference.
    $observed.backgroundSession.state = 'done'
    $snapshot = Get-FactoryReviewSnapshot $config $state $observed
    $observed.backgroundSession.lastSeenAt = $now
    Assert-ReviewLock ((Get-FactoryReviewSnapshot $config $state $observed) -ceq $snapshot) 'A session observation invalidated the reviewer snapshot.'
    foreach ($field in 'id', 'sessionId', 'state') {
        $original = $observed.backgroundSession.$field
        $observed.backgroundSession.$field = 'changed'
        Assert-ReviewLock ((Get-FactoryReviewSnapshot $config $state $observed) -cne $snapshot) "A session $field change escaped the reviewer snapshot."
        $observed.backgroundSession.$field = $original
    }
    $observed.commit = 'f' * 40
    Assert-ReviewLock ((Get-FactoryReviewSnapshot $config $state $observed) -cne $snapshot) 'A commit change escaped the reviewer snapshot.'

    # A concurrent state change during fetch must invalidate the snapshot. The
    # review input remains available for a deliberate retry.
    Write-FactoryJsonAtomic $reviewPath $reviewInput
    $review.process.Dispose()
    $review = Start-PausedReview $reviewPath
    Wait-ReviewFixture $review -UntilPaused -Failure 'The second review did not reach the paused Git fetch.'
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey -TimeoutMilliseconds 1000
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks[0].backgroundSession.lastSeenAt = Get-FactoryUtcTimestamp
        $state.tasks[0].status = 'held'
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    Remove-Item -LiteralPath $marker
    Wait-ReviewFixture $review -Failure 'The stale review fixture did not finish.'
    $staleError = $review.stderr.Result
    Assert-ReviewLock ($review.process.ExitCode -ne 0 -and $staleError -match 'changed during review validation') 'A stale review overwrote a concurrent task change.'
    Assert-ReviewLock (Test-Path -LiteralPath $reviewPath) 'A rejected stale review removed its retry input.'
    Assert-ReviewLock ((Read-FactoryJson $context.statePath).tasks[0].status -eq 'held') 'A rejected stale review changed task status.'
    # Operator-direct approval applies the same evidence rules as readiness.
    # Keep fetch local without starting a Git transport shell.
    $bundle = Join-Path $fixture 'develop.bundle'
    & $realGit -C $repository bundle create $bundle refs/heads/develop
    Assert-ReviewLock ($LASTEXITCODE -eq 0) 'Could not bundle the fixture review base.'
    & $realGit -C $repository remote add origin $bundle
    $config.integrationTestCommands = @('git diff --check')
    Write-FactoryJsonAtomic $context.configPath $config
    $row = { param($Command, $Status) [pscustomobject]@{ command = $Command; status = $Status; summary = 'fixture' } }
    $native = & $row 'security-check.ps1' 'passed'
    $unit = & $row 'phpunit tests/SecurityTest.php' 'passed'
    $compound = & $row 'composer test && pwsh -File scripts/security-check.ps1 -TaskId x' 'failed'
    foreach ($case in @(
        @{ scan = 'failed'; at = $commit; tests = @($native, $unit); error = 'refuses a failed Factory security check' }
        @{ scan = 'failed'; at = 'c' * 40; tests = @($unit); error = 'refuses a failed Factory security check' }
        @{ scan = 'passed'; at = $commit; tests = @($unit, $compound); error = 'worker result with failed tests' }
        @{ scan = 'skipped'; at = $commit; tests = @($native); error = 'requires at least one passed worker check' }
        @{ scan = 'skipped'; at = $commit; tests = @($native, $unit); error = '' }
    )) {
        $mutex = Enter-FactoryMutex $context.projectKey
        try {
            $state = Read-FactoryJson $context.statePath
            $direct = $state.tasks[0]
            $direct.status = 'awaiting-review'; $direct.review = $null; $direct.approval = $null
            Set-FactoryProperty $direct 'attempts' 1
            Set-FactoryProperty $direct.workerResult 'tests' $case.tests
            Set-FactoryProperty $direct 'security' ([pscustomobject]@{ status = $case.scan; summary = 'fixture'; exitCode = 0; commit = $case.at; attempt = 1 })
            Write-FactoryJsonAtomic $context.statePath $state
        } finally { Exit-FactoryMutex $mutex }
        Write-FactoryJsonAtomic $reviewPath ([pscustomobject]@{ commit = $commit; verdict = 'approved'; summary = 'Direct fixture approval.' })
        $run = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/record-review.ps1'),
            '-Repository', $repository, '-TaskId', 'review-lock', '-ReviewPath', $reviewPath, '-Mode', 'operator-direct') -Environment @{ NO_COLOR = '1'; COLUMNS = '300' }
        $saved = (Read-FactoryJson $context.statePath).tasks[0].review
        if ($case.error) {
            Assert-ReviewLock ($run.exitCode -ne 0 -and $run.output.Contains($case.error) -and $null -eq $saved) "Direct approval ignored a $($case.scan) scan: $($run.output)"
        } else {
            Assert-ReviewLock ($run.exitCode -eq 0 -and $saved.mode -eq 'operator-direct' -and $saved.verdict -eq 'approved') "An optional skip blocked direct approval: $($run.output)"
        }
    }
    Write-Host 'record-review releases the state lock during fetch and rejects stale review state.'
} finally {
    if ($null -ne $review) {
        if (-not $review.process.HasExited) { $review.process.Kill($true) }
        $review.process.Dispose()
    }
    if ($null -eq $savedHome) { Remove-Item Env:CLAUDE_FACTORY_HOME -ErrorAction SilentlyContinue }
    else { $env:CLAUDE_FACTORY_HOME = $savedHome }
    $absolute = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-review-lock-'
    if ($absolute.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)) {
        Remove-Item -LiteralPath $absolute -Recurse -Force
    }
}
