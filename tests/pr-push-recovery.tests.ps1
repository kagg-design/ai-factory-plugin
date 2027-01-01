#requires -Version 7.6
param(
    [string]$PluginRoot = (Split-Path -Parent $PSScriptRoot),
    [ValidateSet('all', 'deadline', 'guards', 'claims')][string]$Group = 'all'
)
. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
$ErrorActionPreference = 'Stop'

function Assert-PushRecovery([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Invoke-PushGit([string]$Directory, [string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess $realGit (@('-C', $Directory) + $Arguments)
    if ($run.exitCode -ne 0) { throw "git $($Arguments -join ' '): $($run.output)" }
    return ([string]$run.stdout).Trim()
}
function Update-PushTask([scriptblock]$Change) {
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryStateJson -Path $context.statePath -WaitIfBusy
        & $Change (Get-FactoryTask $state $taskId) $state
        $state.updatedAt = Get-FactoryUtcTimestamp
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
}
function Get-PushTask { Get-FactoryTask (Read-FactoryStateJson -Path $context.statePath -WaitIfBusy) $taskId }
function Get-PushHead([string]$Bare = $pushBare) { Invoke-PushGit $Bare @('for-each-ref', '--format=%(objectname)', "refs/heads/$branch") }
function Set-PushHead([string]$Sha, [string]$Bare = $pushBare) {
    if ($Sha) { $null = Invoke-PushGit $Bare @('update-ref', "refs/heads/$branch", $Sha) }
    else { $null = Invoke-PushGit $Bare @('update-ref', '-d', "refs/heads/$branch") }
}
# Approve one exact commit. A previous commit is the head of the recorded PR.
function Set-PushReview([string]$Commit, [string]$Previous) {
    $null = Invoke-PushGit $worktree @('reset', '--hard', $Commit)
    Update-PushTask {
        param($task)
        $plan = [pscustomobject]@{
            version=2;taskId=$taskId;taskCommit=$Commit;remote='origin';developmentBranch='develop';developmentBase=$base
            productionBranch='';productionBase='';productionMode='development-only';allowUnrelatedDevelopCommitsToProduction=$false
            integrationTestCommands=@();releaseTestCommands=@();autoPushDevelopment=$true;autoPromoteToProduction=$false
            publicationMode='pr';developmentChecks=@();productionChecks=@();developmentPostMergeChecks=@();planHash=''
        }
        $plan.planHash = Get-FactoryIntegrationPlanHash $plan
        $task.status = 'awaiting-review'
        $task.commit = $Commit
        $task.workerResult = [pscustomobject]@{ commit = $Commit }
        $task.review = [pscustomobject]@{ verdict = 'approved'; commit = $Commit; integrationPlan = $plan }
        $task.pr = if ($Previous) { [pscustomobject]@{
            status='open';repository='example/pr-pilot';branch=$branch;base='develop';commit=$Previous
            number=17;url='https://github.com/example/pr-pilot/pull/17'
        } } else { $null }
    }
}
# Each group starts without a PR, a published branch or a separate fetch URL.
function Reset-PushFixture {
    [IO.File]::Delete($env:FACTORY_TEST_PR_GH_STATE)
    foreach ($bare in $pushBare, $fetchBare) { if (Get-PushHead $bare) { Set-PushHead '' $bare } }
    $null = Invoke-PushGit $repository @('remote', 'set-url', 'origin', $pushUrl)
    $env:FACTORY_TEST_PR_BARE_REMOTE = $pushBare
    $env:CLAUDE_FACTORY_TEST_PR_PUSH_TIMEOUT_SECONDS = $null
}
function Wait-PushLog {
    # Allow a full tick and any review, plus three minutes for dispatch,
    # child process startup and Git on a loaded Windows runner.
    param($Scheduler, [int]$ReviewSeconds = 0, [int]$TimeoutSeconds = [int]$Scheduler.intervalSeconds + $ReviewSeconds + 180)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath $env:FACTORY_TEST_PR_GIT_LOG) -or
        -not (@(Get-Content -LiteralPath $env:FACTORY_TEST_PR_GIT_LOG) -match '^push ')) {
        $remaining = $TimeoutSeconds * 1000 - $clock.ElapsedMilliseconds
        if ($remaining -le 0) {
            $logs = foreach ($path in $Scheduler.stdoutPath, $Scheduler.stderrPath) {
                try {
                    $tail = (Get-Content -LiteralPath $path -Tail 10 -ErrorAction Stop) -join "`n"
                    "$path`n$(Get-FactoryBoundedTextTail -Value $tail -MaximumLength 4096 -OmissionMarker '[... earlier log omitted ...]')"
                } catch { "$path (unavailable: $($_.Exception.Message))" }
            }
            throw "The push did not start within $TimeoutSeconds seconds.`n$($logs -join "`n")"
        }
        Start-Sleep -Milliseconds ([Math]::Min(100L, $remaining))
    }
}
# Run the opener and record the Git commands and API requests it made.
function Invoke-PushOpen([string]$Scenario = '', [int]$Deadline = 3, [int]$Automatic = 0) {
    foreach ($log in $env:FACTORY_TEST_PR_GIT_LOG, $env:FACTORY_TEST_PR_GH_LOG) { [IO.File]::WriteAllText($log, '') }
    if ($Scenario) { [IO.File]::WriteAllText($env:FACTORY_TEST_PR_PUSH_SCENARIO, $Scenario) }
    $env:CLAUDE_FACTORY_TEST_PR_PUSH_TIMEOUT_SECONDS = if ($Scenario -and $Deadline) { "$Deadline" } else { $null }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $failed = $false
    try { $output = & (Join-Path $PluginRoot 'scripts/open-task-pr.ps1') -Repository $repository -TaskId $taskId -Automatic $Automatic | Out-String }
    catch { $failed = $true; $output = $_.Exception.Message }
    $gitLog = @(Get-Content $env:FACTORY_TEST_PR_GIT_LOG)
    $requests = @(Get-Content $env:FACTORY_TEST_PR_GH_LOG)
    return [pscustomobject]@{
        failed = $failed; output = $output; seconds = $clock.Elapsed.TotalSeconds; pr = (Get-PushTask).pr
        pushes = @($gitLog -match '^push '); reads = @($gitLog -match "^ls-remote \S+ refs/heads/$branch$")
        requests = $requests; creates = @($requests -match ' POST ').Count
    }
}
function Assert-PushOpened($Run, [string]$Commit, [int]$Pushes, [int]$Reads, [int]$Creates, [string]$Case) {
    Assert-PushRecovery (-not $Run.failed -and $Run.pr.status -eq 'open' -and $Run.pr.number -eq 17 -and
        $Run.pr.commit -ceq $Commit -and -not $Run.pr.error -and (Get-PushHead) -ceq $Commit) "$Case did not open the PR: $($Run.output)"
    Assert-PushRecovery ($Run.pushes.Count -eq $Pushes -and $Run.reads.Count -eq $Reads -and $Run.creates -eq $Creates) `
        "$Case made $($Run.pushes.Count) pushes, $($Run.reads.Count) branch reads and $($Run.creates) PRs."
}
function Assert-PushFailed($Run, [string]$Pattern, [int]$Pushes, [int]$Reads, [string]$Case) {
    Assert-PushRecovery ($null -ne $Run.pr) "$Case did not claim the task: $($Run.output)"
    Assert-PushRecovery ($Run.failed -and $Run.pr.status -eq 'opening' -and $Run.pr.error -match $Pattern -and
        $Run.pr.error.Length -le 4096 -and $Run.creates -eq 0) "$Case did not keep a bounded failed claim: $($Run.pr | ConvertTo-Json) $($Run.output)"
    Assert-PushRecovery ($Run.pushes.Count -eq $Pushes -and $Run.reads.Count -eq $Reads) `
        "$Case made $($Run.pushes.Count) pushes and $($Run.reads.Count) branch reads."
}

function Assert-PushRetry($Claim, [int]$Delay, [string]$Case) {
    $wait = ([DateTimeOffset]::Parse([string]$Claim.retryAfter) - [DateTimeOffset]::UtcNow).TotalSeconds
    Assert-PushRecovery ($Claim.retryDelaySeconds -eq $Delay -and $wait -le $Delay -and $wait -gt $Delay - 60 -and
        $Claim.error.Contains($Claim.retryAfter)) "$Case has the wrong retry time: $($Claim | ConvertTo-Json)"
}
function Assert-NoPushProcess([string]$Message) {
    Assert-PushRecovery (-not @(Get-Process git -ErrorAction SilentlyContinue | Where-Object Path -eq (Join-Path $fixture 'git.exe'))) $Message
}

$realGit = (Get-Command git).Source
$fixture = [IO.Directory]::CreateTempSubdirectory('factory-push-recovery-').FullName
$savedEnvironment = @{}
$failure = $null
foreach ($name in 'CLAUDE_FACTORY_HOME', 'PATH', 'CLAUDE_FACTORY_TEST_REVIEW', 'CLAUDE_FACTORY_CLAUDE_COMMAND', 'CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE',
    'CLAUDE_FACTORY_TEST_PR_PUSH_TIMEOUT_SECONDS', 'FACTORY_TEST_PR_REAL_GIT', 'FACTORY_TEST_PR_BARE_REMOTE', 'FACTORY_TEST_PR_PUSH_REMOTE',
    'FACTORY_TEST_PR_PUSH_SCENARIO', 'FACTORY_TEST_PR_GIT_LOG', 'FACTORY_TEST_PR_GH_LOG', 'FACTORY_TEST_PR_GH_STATE',
    'FACTORY_TEST_PR_GH_RESPONSE', 'FACTORY_TEST_PR_GH_COUNT', 'FACTORY_TEST_PR_LIVE_REF') {
    $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
}
try {
    $repository = Join-Path $fixture 'repository'
    $pushBare = Join-Path $fixture 'push.git'
    $fetchBare = Join-Path $fixture 'fetch.git'
    $pushUrl = 'git@github.com:example/pr-pilot.git'
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'home'
    $null = Invoke-PushGit $fixture @('init', '-b', 'develop', $repository)
    $null = Invoke-PushGit $repository @('config', 'user.name', 'Push fixture')
    $null = Invoke-PushGit $repository @('config', 'user.email', 'push@example.test')
    $null = Invoke-PushGit $repository @('commit', '--allow-empty', '-m', 'base')
    $base = Invoke-PushGit $repository @('rev-parse', 'HEAD')
    foreach ($bare in $pushBare, $fetchBare) {
        $null = Invoke-PushGit $fixture @('init', '--bare', $bare)
        [IO.File]::WriteAllText((Join-Path $bare 'objects/info/alternates'), ((Join-Path $repository '.git/objects').Replace('\', '/') + "`n"))
        $null = Invoke-PushGit $bare @('update-ref', 'refs/heads/develop', $base)
    }
    $null = Invoke-PushGit $repository @('remote', 'add', 'origin', $pushUrl)
    $null = Invoke-PushGit $repository @('update-ref', 'refs/remotes/origin/develop', $base)

    Set-FactoryTestClaude $fixture
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakePrGh.cs') -OutputAssembly (Join-Path $fixture 'gh.exe')
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakePrGit.cs') -OutputAssembly (Join-Path $fixture 'git.exe')
    $env:PATH = "$fixture;$env:PATH"
    $env:FACTORY_TEST_PR_REAL_GIT = $realGit
    $env:FACTORY_TEST_PR_BARE_REMOTE = $pushBare
    $env:FACTORY_TEST_PR_PUSH_REMOTE = $pushBare
    $env:FACTORY_TEST_PR_PUSH_SCENARIO = Join-Path $fixture 'push-scenario'
    $env:FACTORY_TEST_PR_GIT_LOG = Join-Path $fixture 'git.log'
    $env:FACTORY_TEST_PR_GH_LOG = Join-Path $fixture 'gh.log'
    $env:FACTORY_TEST_PR_GH_STATE = Join-Path $fixture 'github-pr.json'
    $env:FACTORY_TEST_PR_GH_COUNT = Join-Path $fixture 'create-count'

    $contextRun = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'scripts/project-context.ps1'), '-Repository', $repository, '-Initialize')
    Assert-PushRecovery ($contextRun.exitCode -eq 0) $contextRun.output
    $context = $contextRun.stdout | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.developmentBranch = 'develop'
    $config.productionBranch = ''
    $config.publication.mode = 'pr'
    Write-FactoryJsonAtomic $context.configPath $config

    # FakePrGh accepts a new PR for this worker branch only.
    $taskId = 'pr-pilot-1'
    $branch = "factory-worker/$taskId"
    $env:FACTORY_TEST_PR_LIVE_REF = Join-Path $pushBare "refs/heads/$branch"
    $worktree = Join-Path $context.worktreeRoot $taskId
    $null = Invoke-PushGit $repository @('worktree', 'add', '-b', $branch, $worktree, 'develop')
    $commits = @(foreach ($name in 'first', 'second') {
        [IO.File]::WriteAllText((Join-Path $worktree "$name.txt"), "$name`n")
        $null = Invoke-PushGit $worktree @('add', '.')
        $null = Invoke-PushGit $worktree @('commit', '-m', $name)
        Invoke-PushGit $worktree @('rev-parse', 'HEAD')
    })
    $first, $forward = $commits
    $null = Invoke-PushGit $worktree @('commit', '--amend', '-m', 'rewritten')
    $rewritten = Invoke-PushGit $worktree @('rev-parse', 'HEAD')
    # The title and body stand for edits made by the operator on GitHub.
    $pull = @{
        number=17;html_url='https://github.com/example/pr-pilot/pull/17';state='open';title='Operator title';body='Operator notes'
        head=@{sha='@HEAD@';ref=$branch;repo=@{full_name='example/pr-pilot'}}
        base=@{ref='develop';repo=@{full_name='example/pr-pilot'}}
    } | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_GH_RESPONSE = $pull
    $now = Get-FactoryUtcTimestamp
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @([pscustomobject]@{
            id=$taskId;title='Push recovery';brief='';sourceNotes=@();status='awaiting-review';url=$null;error=$null;branch=$branch
            worktree=$worktree;commit=$first;publicationMode='pr';backgroundSession=$null;approval=$null;workerResult=$null;review=$null
            pr=$null;createdAt=$now;updatedAt=$now
        })
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }

    if ($Group -in 'all', 'deadline') {
        # A new branch. The first push ends before the ref changes, the next attempt
        # publishes it, and a completed PR needs neither a push nor another PR.
        Set-PushReview $first
        $run = Invoke-PushOpen 'stall'
        Assert-PushFailed $run 'timed out after 3 seconds; .* is missing, unchanged by this push\. .*factory pr pr-pilot-1' 1 2 'A new branch that stayed absent'
        Assert-PushRecovery ($run.seconds -lt 40) 'The timed-out push did not return in time.'
        Assert-NoPushProcess 'The timed-out push or its child process kept running.'
        Assert-PushRetry $run.pr 300 'The first timeout'

        # Until the retry time a tick only reads the branch. The operator can push at once.
        [IO.File]::WriteAllText($env:FACTORY_TEST_PR_GIT_LOG, '')
        $tick = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/factory-scheduler.ps1'),
            '-Action', 'tick', '-Repository', $repository) -TimeoutSeconds 90
        $gitLog = @(Get-Content $env:FACTORY_TEST_PR_GIT_LOG)
        Assert-PushRecovery ($tick.exitCode -eq 0 -and -not (Read-FactoryJson $context.statePath).scheduler.lastError -and
            -not ($gitLog -match '^push ') -and @($gitLog -match "refs/heads/$branch$").Count -eq 1 -and
            ((Get-PushTask).pr | ConvertTo-Json) -ceq ($run.pr | ConvertTo-Json)) "A tick did not wait for the retry time: $gitLog $($tick.output)"
        $inspect = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'inspect', $taskId, '-Repository', $repository)
        Assert-PushRecovery (($inspect.output -replace '\s+', ' ').Contains("Next PR push: not before $($run.pr.retryAfter).")) "Inspect hides the retry time: $($inspect.output)"
        $run = Invoke-PushOpen 'stall'
        Assert-PushFailed $run 'is missing, unchanged by this push' 1 2 'An operator retry'
        Assert-PushRetry $run.pr 600 'The second timeout'

        # The scheduler pushes again after the retry time, and success clears it.
        Update-PushTask { param($task) $task.pr.retryAfter = [DateTime]::UtcNow.AddSeconds(-1).ToString('o') }
        $run = Invoke-PushOpen -Automatic 1
        Assert-PushOpened $run $first 1 2 1 'The next automatic attempt'
        Assert-PushRecovery (-not (Get-FactoryNestedValue $run.pr 'retryAfter')) 'An open PR kept a retry time.'
        Assert-PushOpened (Invoke-PushOpen) $first 0 2 0 'A repeated open'

        # The remote accepted the commit but its answer came after the deadline.
        [IO.File]::Delete($env:FACTORY_TEST_PR_GH_STATE)
        Set-PushHead ''
        Set-PushReview $first
        Assert-PushOpened (Invoke-PushOpen 'accept') $first 1 2 1 'A confirmed new branch'
        # The operator replaces the posted description. The updates below must keep that text.
        [IO.File]::WriteAllText($env:FACTORY_TEST_PR_GH_STATE, $pull)
        foreach ($case in @(
            @{ name='fast-forward'; from=$first; commit=$forward; lease=$false },
            @{ name='rewrite'; from=$forward; commit=$rewritten; lease=$true }
        )) {
            Set-PushHead $case.from
            Set-PushReview $case.commit $case.from
            $run = Invoke-PushOpen 'stall'
            Assert-PushFailed $run "is at '$($case.from)', unchanged by this push" 1 2 "A $($case.name) that did not land"
            Assert-PushOpened (Invoke-PushOpen) $case.commit 1 2 0 "A retried $($case.name)"

            Set-PushHead $case.from
            Set-PushReview $case.commit $case.from
            $run = Invoke-PushOpen 'accept'
            Assert-PushOpened $run $case.commit 1 2 0 "A confirmed $($case.name)"
            $lease = $run.pushes[0] -ceq "push --force-with-lease=refs/heads/${branch}:$($case.from) origin $($case.commit):refs/heads/$branch"
            Assert-PushRecovery ($lease -eq $case.lease -and ($lease -or $run.pushes[0] -notmatch 'force') -and $run.pushes[0] -notmatch 'no-verify') `
                "A $($case.name) used the wrong push guard: $($run.pushes[0])"
        }
        Assert-PushRecovery ([IO.File]::ReadAllText($env:FACTORY_TEST_PR_GH_STATE) -ceq $pull -and
            -not ($run.requests -match ' (POST|PATCH|PUT|DELETE) ')) 'Recovery changed the existing PR.'
    }

    if ($Group -in 'all', 'guards') {
        Reset-PushFixture
        # Only the push uses the injected deadline, and its default is 300 seconds.
        Assert-PushRecovery ([IO.File]::ReadAllText((Join-Path $PluginRoot 'scripts/open-task-pr.ps1')) -match '(?m)^\$pushTimeoutSeconds = 300\r?$') 'The default push deadline changed.'
        Set-PushReview $first
        Assert-PushOpened (Invoke-PushOpen 'slow-read' -Deadline 0) $first 1 2 1 'A slow read before a push'
        # Only this case shortens the push deadline. It needs no push that could miss it.
        Assert-PushOpened (Invoke-PushOpen 'slow-read') $first 0 2 0 'A read slower than the push deadline'

        # A push hook rejection stays a failure and keeps the useful ends of its output.
        [IO.File]::Delete($env:FACTORY_TEST_PR_GH_STATE)
        Set-PushHead ''
        Set-PushReview $first
        # A finished push also ends the wait that earlier timeouts caused.
        Update-PushTask { param($task) $task.pr = [pscustomobject]@{
            status='opening';repository='example/pr-pilot';branch=$branch;base='develop';commit=$first;previousCommit='';number=$null;url=$null
            claimedAt=$now;error='PR push timed out';retryAfter=[DateTime]::UtcNow.AddHours(1).ToString('o');retryDelaySeconds=3600
        } }
        $run = Invoke-PushOpen 'reject' -Deadline 0
        Assert-PushFailed $run '(?s)^Git push failed with code 1: hook output line 0.*pre-push hook declined$' 1 1 'A rejected push'
        Assert-PushRecovery ($run.output.Length -le 4096 -and -not (Get-PushHead)) 'A rejected push returned unbounded output or moved the branch.'
        Assert-PushRecovery (-not $run.pr.retryAfter -and $run.pr.retryDelaySeconds -eq 0) 'A rejected push kept the retry time.'
        # A child of the finished push still holds the output streams.
        $run = Invoke-PushOpen 'reject-held' -Deadline 0
        Assert-PushFailed $run '^Git push failed with code 1 \(output is incomplete .*\): pre-push hook left a child$' 1 1 'A rejected push with a running child'
        Assert-NoPushProcess 'The child of a finished push kept running.'

        # The remote finishes after the check. The next tick reconciles it before the retry time.
        Update-PushTask { param($task) $task.pr.retryDelaySeconds = 2400 }
        $run = Invoke-PushOpen 'stall'
        Assert-PushFailed $run 'is missing, unchanged' 1 2 'A push that lands late'
        Assert-PushRetry $run.pr 3600 'A repeated timeout'
        Set-PushHead $first
        Assert-PushOpened (Invoke-PushOpen -Automatic 1) $first 0 3 1 'A later automatic attempt'

        # Another commit takes the branch during the push. Nobody overwrites it.
        foreach ($previous in '', $first) {
            Set-PushHead $previous
            Set-PushReview $forward $previous
            Assert-PushFailed (Invoke-PushOpen "accept $rewritten") "is at '$rewritten', not at reviewed commit" 1 2 'A competing update'
            Assert-PushFailed (Invoke-PushOpen) 'refusing to overwrite' 0 1 'An attempt after a competing update'
            Assert-PushRecovery ((Get-PushHead) -ceq $rewritten) 'A competing commit was overwritten.'
    }

    # The fetch URL names a mirror that does not follow the push URL.
    $null = Invoke-PushGit $repository @('remote', 'set-url', '--push', 'origin', $pushUrl)
    $null = Invoke-PushGit $repository @('remote', 'set-url', 'origin', $fetchBare)
    $env:FACTORY_TEST_PR_BARE_REMOTE = $fetchBare
    Set-PushHead $first
    Set-PushReview $forward $first
    Assert-PushFailed (Invoke-PushOpen) "is '$first' at the push URL but '' at the fetch URL" 0 2 'A recorded PR missing from the mirror'
    Set-PushHead $first $fetchBare
    Assert-PushOpened (Invoke-PushOpen 'accept') $forward 1 3 0 'A push confirmed at the push URL'
    Set-PushHead $first
    Set-PushReview $forward $first
    Assert-PushFailed (Invoke-PushOpen 'hide') '(?s)timed out after 3 seconds and .* could not be read.*factory pr pr-pilot-1' 1 3 'An unreadable push URL'
    Assert-PushOpened (Invoke-PushOpen) $forward 0 2 0 'A retry with a stale mirror'
    Set-PushHead $rewritten
    Set-PushReview $forward $first
    Assert-PushFailed (Invoke-PushOpen) "is '$rewritten', not the recorded PR head; refusing to overwrite" 0 1 'A push URL with another commit'
    # A mirror that already has the reviewed commit does not stand in for the push URL.
    Set-PushHead $first
    Set-PushHead $forward $fetchBare
    Set-PushReview $forward $first
    Assert-PushOpened (Invoke-PushOpen) $forward 1 3 0 'A mirror ahead of the push URL'
    }

    if ($Group -in 'all', 'claims') {
        Reset-PushFixture
        # A non-push Git entry must time out with evidence from both scheduler logs.
        $probe = @{ stdoutPath = Join-Path $fixture 'probe.out'; stderrPath = Join-Path $fixture 'probe.err' }
        [IO.File]::WriteAllText($probe.stdoutPath, 'fixture tick')
        [IO.File]::WriteAllText($probe.stderrPath, 'fixture failure')
        [IO.File]::WriteAllText($env:FACTORY_TEST_PR_GIT_LOG, 'ls-remote origin refs/heads/test')
        $timeout = ''
        try { Wait-PushLog $probe -TimeoutSeconds 0 } catch { $timeout = $_.Exception.Message }
        Assert-PushRecovery ($timeout.Contains('The push did not start') -and $timeout.Contains('fixture tick') -and
            $timeout.Contains('fixture failure')) "Push timeout lacked scheduler diagnostics: $timeout"
        [IO.File]::Delete($env:FACTORY_TEST_PR_GIT_LOG)
        [IO.File]::Delete($env:FACTORY_TEST_PR_GH_LOG)
        # The resident scheduler stays observable while its child waits for a push.
        $scheduler = @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/factory-scheduler.ps1'), '-Repository', $repository, '-Action')
        Set-PushReview $first
        # Check before startup so a scheduler write cannot mask a stale fixture revision.
        $beforeActivation = (Read-FactoryJson $context.statePath).updatedAt
        Update-PushTask { param($task, $state) $state.active = $true; $state.paused = $false }
        $activated = Read-FactoryJson $context.statePath
        Assert-PushRecovery ($activated.updatedAt -and $activated.updatedAt -cne $beforeActivation) `
            'Activating the push task did not invalidate the previous scheduler idle snapshot.'
        [IO.File]::WriteAllText($env:FACTORY_TEST_PR_PUSH_SCENARIO, 'wait')
        $config.reviewer.runtime = 'claude'
        $config.reviewer.model = 'fixture-model'
        Write-FactoryJsonAtomic $context.configPath $config
        $env:CLAUDE_FACTORY_TEST_REVIEW = @{ commit = $forward; verdict = 'approved'; summary = 'Fixture review.'; riskNotes = @()
            humanCall = @{ required = $false; reason = ''; categories = @(); plan = ''; risks = @(); rollback = '' } } | ConvertTo-Json -Compress
        try {
            $started = Invoke-FactoryNativeProcess pwsh ($scheduler + 'start') -TimeoutSeconds 60
            Assert-PushRecovery ($started.exitCode -eq 0) $started.output
            $schedulerStatus = ($started.stdout | ConvertFrom-Json -DateKind String).scheduler
            Wait-PushLog $schedulerStatus
            $beats = @(foreach ($sample in 1..2) {
                $status = Invoke-FactoryNativeProcess pwsh ($scheduler + 'status') -TimeoutSeconds 60
                $status.stdout | ConvertFrom-Json -DateKind String
                Start-Sleep -Milliseconds 1200
            })
            # A second opener leaves the live claim alone.
            $claim = (Get-PushTask).pr
            $second = & (Join-Path $PluginRoot 'scripts/open-task-pr.ps1') -Repository $repository -TaskId $taskId | ConvertFrom-Json -DateKind String
            $cli = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'pr', $taskId, '-Repository', $repository)
            Assert-PushRecovery ($second.status -eq 'opening' -and (Get-PushTask).pr.claimedAt -ceq $claim.claimedAt -and
                $cli.exitCode -eq 0 -and $cli.output -match 'already being opened') "A second opener took the live claim: $($cli.output)"
            Assert-PushRecovery ($beats[0].status -eq 'busy' -and $beats[0].activity -eq 'opening-pr' -and $beats[0].activityTaskId -eq $taskId -and
                $beats[1].activity -eq 'opening-pr' -and $beats[1].activityHeartbeatAt -gt $beats[0].activityHeartbeatAt) `
                "The scheduler activity was not visible: $($beats | ConvertTo-Json -Compress)"
            # The push ends while its child still holds the output streams.
            [IO.File]::WriteAllText("$($env:FACTORY_TEST_PR_PUSH_SCENARIO).release", '')
            $deadline = [DateTime]::UtcNow.AddSeconds(90)
            while ((Get-PushTask).pr.status -ne 'open' -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 250 }
            Assert-PushRecovery ((Get-PushTask).pr.status -eq 'open' -and @((Get-Content $env:FACTORY_TEST_PR_GIT_LOG) -match '^push ').Count -eq 1 -and
                @((Get-Content $env:FACTORY_TEST_PR_GH_LOG) -match ' POST ').Count -eq 1) 'The scheduled opener did not finish with one push and one PR.'
            Assert-NoPushProcess 'The child of the scheduled push kept running.'

            # An automatic review opens or updates the PR in the same tick, with the same activity.
            foreach ($file in "$($env:FACTORY_TEST_PR_PUSH_SCENARIO).release", $env:FACTORY_TEST_PR_GIT_LOG) { [IO.File]::Delete($file) }
            $null = Invoke-PushGit $worktree @('reset', '--hard', $forward)
            [IO.File]::WriteAllText($env:FACTORY_TEST_PR_PUSH_SCENARIO, 'wait')
            Update-PushTask {
                param($task, $state)
                $task.commit = $forward
                $task.workerResult = [pscustomobject]@{ commit = $forward; status = 'completed' }
                $task.review = $null
                Set-FactoryProperty $task 'reviewer' ([pscustomobject]@{ runtime = 'claude'; model = 'fixture-model' })
                $state.active = $true
            }
            # Include the reviewer process timeout from scripts/reviewer.ps1.
            Wait-PushLog $schedulerStatus -ReviewSeconds 180
            $status = (Invoke-FactoryNativeProcess pwsh ($scheduler + 'status') -TimeoutSeconds 60).stdout | ConvertFrom-Json -DateKind String
            Assert-PushRecovery ($status.activity -eq 'opening-pr' -and $status.activityTaskId -eq $taskId -and (Get-PushTask).review.automatic) `
                "A PR opened after an automatic review was not visible: $($status | ConvertTo-Json -Compress)"
            [IO.File]::WriteAllText("$($env:FACTORY_TEST_PR_PUSH_SCENARIO).release", '')
            $deadline = [DateTime]::UtcNow.AddSeconds(90)
            while ((Get-PushTask).pr.status -ne 'open' -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 250 }
            Assert-PushRecovery ((Get-PushTask).pr.status -eq 'open' -and (Get-PushHead) -ceq $forward -and
                @((Get-Content $env:FACTORY_TEST_PR_GIT_LOG) -match '^push ').Count -eq 1) 'The PR was not updated once after the automatic review.'
        } finally {
            # Each stop command waits 10 seconds, but the current tick can take longer.
            [IO.File]::WriteAllText("$($env:FACTORY_TEST_PR_PUSH_SCENARIO).release", '')
            $deadline = [DateTime]::UtcNow.AddSeconds(90)
            do { $stopped = Invoke-FactoryNativeProcess pwsh ($scheduler + 'stop') -TimeoutSeconds 60 }
            while (($stopped.exitCode -ne 0 -or $stopped.stdout -match '"stopping":\s*true') -and [DateTime]::UtcNow -lt $deadline)
        }
        Assert-PushRecovery ($stopped.exitCode -eq 0 -and $stopped.stdout -notmatch '"stopping":\s*true') "The scheduler did not stop: $($stopped.output)"


        # An opener that lost its claim during a push neither opens the PR nor
        # releases the claim of the process that took over.
        [IO.File]::Delete($env:FACTORY_TEST_PR_GH_STATE)
        [IO.File]::Delete($env:FACTORY_TEST_PR_GIT_LOG)
        Set-PushHead ''
        Set-PushReview $first
        $takeover = Start-ThreadJob -ArgumentList $PluginRoot, $context, $taskId, $env:FACTORY_TEST_PR_GIT_LOG {
            param($PluginRoot, $context, $taskId, $log)
            . (Join-Path $PluginRoot 'scripts/factory-common.ps1')
            $deadline = [DateTime]::UtcNow.AddSeconds(60)
            while (-not (Test-Path $log) -or -not ((Get-Content $log -Raw) -match '(?m)^push ')) {
                if ([DateTime]::UtcNow -ge $deadline) { throw 'The push did not start within 60 seconds.' }
                Start-Sleep -Milliseconds 50
            }
            $mutex = Enter-FactoryMutex $context.projectKey
            try {
                $state = Read-FactoryJson $context.statePath
                (Get-FactoryTask $state $taskId).pr.claimedAt = '2099-01-01T00:00:00.0000000Z'
                Write-FactoryJsonAtomic $context.statePath $state
            } finally { Exit-FactoryMutex $mutex }
        }
        $run = Invoke-PushOpen 'accept'
        $finished = Wait-Job $takeover -Timeout 60
        if (-not $finished) { Stop-Job $takeover }
        Assert-PushRecovery ($null -ne $finished) "The claim takeover did not finish: $($run.output)"
        $null = Receive-Job $takeover -Wait -AutoRemoveJob
        Assert-PushRecovery ($run.failed -and $run.output -match 'Another process took over' -and $run.creates -eq 0 -and
            $run.pr.status -eq 'opening' -and -not $run.pr.error -and $run.pr.claimedAt -like '2099-*') "A lost claim was used: $($run.output)"
    }
    Write-Output 'PR push deadline and remote ref recovery passed.'
} catch {
    # A cleanup error below must not replace the reason for the failure.
    $failure = $_
    throw
} finally {
    foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name]) }
    if ((Split-Path $fixture -Leaf) -like 'factory-push-recovery-*') {
        try { Remove-Item -LiteralPath $fixture -Recurse -Force }
        catch { if ($failure) { Write-Warning "Could not remove the fixture: $_" } else { throw } }
    }
}
