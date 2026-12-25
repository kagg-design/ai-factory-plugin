#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
$ErrorActionPreference = 'Stop'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-pr-pilot-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$remote = Join-Path $fixture 'remote.git'
$previousHome = $env:CLAUDE_FACTORY_HOME
$previousPath = $env:PATH
$previousGitTrace = $env:GIT_TRACE2_EVENT
$previousState = $env:FACTORY_TEST_PR_GH_STATE
$previousResponse = $env:FACTORY_TEST_PR_GH_RESPONSE
$previousFirstListResponse = $env:FACTORY_TEST_PR_GH_FIRST_LIST_RESPONSE
$previousCount = $env:FACTORY_TEST_PR_GH_COUNT
$previousPromotionResponse = $env:FACTORY_TEST_PR_PROMOTION_RESPONSE
$previousPromotionState = $env:FACTORY_TEST_PR_PROMOTION_STATE
$previousMergedResponse = $env:FACTORY_TEST_PR_GH_MERGED_RESPONSE
$previousCheckRuns = $env:FACTORY_TEST_PR_CHECK_RUNS
$previousStatuses = $env:FACTORY_TEST_PR_STATUSES
$previousStatusesSha = $env:FACTORY_TEST_PR_STATUSES_SHA
$previousPrChecks = $env:FACTORY_TEST_PR_CHECKS
$previousCheckCount = $env:FACTORY_TEST_PR_CHECK_COUNT
$previousPeerChecks = $env:FACTORY_TEST_PR_PEER_CHECKS
$previousPeerResponse = $env:FACTORY_TEST_PR_PEER_RESPONSE
$previousPeerMergedResponse = $env:FACTORY_TEST_PR_PEER_MERGED_RESPONSE
$previousPeerState = $env:FACTORY_TEST_PR_PEER_STATE
$previousMasterBase = $env:FACTORY_TEST_PR_MASTER_BASE
$previousMasterHead = $env:FACTORY_TEST_PR_MASTER_HEAD
$previousMasterBaseStatuses = $env:FACTORY_TEST_PR_MASTER_BASE_STATUSES
$previousMasterHeadStatuses = $env:FACTORY_TEST_PR_MASTER_HEAD_STATUSES
$previousMasterBaseWorkflows = $env:FACTORY_TEST_PR_MASTER_BASE_WORKFLOWS
$previousMasterHeadWorkflows = $env:FACTORY_TEST_PR_MASTER_HEAD_WORKFLOWS
$previousMergeRepository = $env:FACTORY_TEST_PR_MERGE_REPOSITORY
$previousMergeRemote = $env:FACTORY_TEST_PR_MERGE_REMOTE
$previousMergeCommit = $env:FACTORY_TEST_PR_MERGE_COMMIT
$previousHead = $env:FACTORY_TEST_PR_HEAD
$previousRealGit = $env:FACTORY_TEST_PR_REAL_GIT
$previousBareRemote = $env:FACTORY_TEST_PR_BARE_REMOTE
$previousClaudeCommand = $env:CLAUDE_FACTORY_CLAUDE_COMMAND
$previousSessionRegistry = $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE
function Assert-PrPilot { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
# Keep first calls, refusals and deadline checks in child processes. Subsequent
# successful observations can use script scope while reading the same real refs.
function Test-PrPilotRetry {
    $retry = & (Join-Path $PluginRoot 'scripts/open-task-pr.ps1') -Repository $repository -TaskId $taskId | ConvertFrom-Json -DateKind String
    Assert-PrPilot ($retry.status -eq 'open' -and $retry.number -eq $opened.number -and $retry.commit -ceq $commit) 'Retry lost the reviewed PR identity.'
}
function Invoke-PrPilotCheck {
    # The integration script pins its own actor for its child processes.
    Invoke-FactoryWithoutEventActor {
        & (Join-Path $PluginRoot 'scripts/integrate-pr-task.ps1') -Repository $repository -TaskId $taskId | ConvertFrom-Json -DateKind String
    }
}
function Invoke-PrPilotGit { param([string]$Directory, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess -Command git -Arguments (@('-C', $Directory) + $Arguments)
    if ($run.exitCode -ne 0) { throw $run.output }
    return ([string]$run.stdout).Trim()
}
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    Set-FactoryTestClaude $fixture
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
    $null = Invoke-PrPilotGit $repository @('init', '-b', 'develop')
    $null = Invoke-PrPilotGit $repository @('config', 'user.name', 'PR fixture')
    $null = Invoke-PrPilotGit $repository @('config', 'user.email', 'pr@example.test')
    [IO.File]::WriteAllText((Join-Path $repository 'README.md'), "PR pilot fixture`n")
    $null = Invoke-PrPilotGit $repository @('add', '.')
    $null = Invoke-PrPilotGit $repository @('commit', '-m', 'initial')
    $null = Invoke-PrPilotGit $fixture @('init', '--bare', $remote)
    $null = Invoke-PrPilotGit $repository @('remote', 'add', 'origin', $remote)
    $null = Invoke-PrPilotGit $repository @('push', 'origin', 'develop')
    $contextRun = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'scripts/project-context.ps1'), '-Repository', $repository, '-Initialize')
    Assert-PrPilot ($contextRun.exitCode -eq 0) $contextRun.output
    $context = $contextRun.stdout | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.productionBranch = ''
    $config.integrationTestCommands = @('git diff --check')
    $config.publication.mode = 'pr'
    $config.publication.developmentChecks = @()
    Write-FactoryJsonAtomic $context.configPath $config

    $taskId = 'pr-pilot-1'
    $branch = "factory-worker/$taskId"
    $worktree = Join-Path $context.worktreeRoot $taskId
    $null = Invoke-PrPilotGit $repository @('worktree', 'add', '-b', $branch, $worktree, 'develop')
    [IO.File]::WriteAllText((Join-Path $worktree 'change.txt'), "Pilot change`n")
    $null = Invoke-PrPilotGit $worktree @('add', '.')
    $null = Invoke-PrPilotGit $worktree @('commit', '-m', 'pilot change')
    [IO.File]::WriteAllText((Join-Path $worktree 'followup-change.txt'), "Another logical change`n")
    $null = Invoke-PrPilotGit $worktree @('add', 'followup-change.txt')
    $null = Invoke-PrPilotGit $worktree @('commit', '-m', 'pilot followup change')
    $commit = Invoke-PrPilotGit $worktree @('rev-parse', 'HEAD')
    $base = Invoke-PrPilotGit $repository @('rev-parse', 'develop')
    # The remote worker ref already exists in this fixture; the production
    # command uses the same ref and pushes it itself when it is absent.
    $null = Invoke-PrPilotGit $worktree @('push', $remote, "${commit}:refs/heads/$branch")
    $null = Invoke-PrPilotGit $repository @('remote', 'set-url', '--push', 'origin', 'git@github.com:example/pr-pilot.git')
    $now = Get-FactoryUtcTimestamp
    $task = [pscustomobject]@{
        id = $taskId; title = 'PR pilot task'; brief = ''; sourceNotes = @(); status = 'awaiting-review'; url = $null
        branch = $branch; worktree = $worktree; commit = $commit; approval = $null; publicationMode = 'pr'
        backgroundSession = $null; workerResult = [pscustomobject]@{ commit = $commit }
        review = $null
        createdAt = $now; updatedAt = $now
    }
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @($state.tasks) + @($task)
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }

    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakePrGh.cs') -OutputAssembly (Join-Path $fixture 'gh.exe')
    # PR opening reads the worker branch at the GitHub-shaped push URL. This Git
    # answers from the local bare remote, so the test never contacts GitHub.
    $gitShim = Join-Path $fixture 'git-shim'
    $null = New-Item -ItemType Directory -Path $gitShim
    $env:FACTORY_TEST_PR_REAL_GIT = (Get-Command git).Source
    $env:FACTORY_TEST_PR_BARE_REMOTE = $remote
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakePrGit.cs') -OutputAssembly (Join-Path $gitShim 'git.exe')
    $env:PATH = "$gitShim;$fixture;$previousPath"
    $env:FACTORY_TEST_PR_GH_STATE = Join-Path $fixture 'github-pr.json'
    $env:FACTORY_TEST_PR_GH_COUNT = Join-Path $fixture 'create-count.txt'
    $env:FACTORY_TEST_PR_GH_FIRST_LIST_RESPONSE = $null
    $env:FACTORY_TEST_PR_GH_RESPONSE = (@{
        number = 17; html_url = 'https://github.com/example/pr-pilot/pull/17'; state = 'open'
        merged = $false; merge_commit_sha = $null; mergeable = $false; mergeable_state = 'unknown'; draft = $false
        head = @{ sha = $commit; ref = $branch; repo = @{ full_name = 'example/pr-pilot' } }
        base = @{ ref = 'develop'; repo = @{ full_name = 'example/pr-pilot' } }
    } | ConvertTo-Json -Compress -Depth 8)
    $reviewPath = Join-Path $context.sessionsPath 'pr-pilot-review.json'
    $lowRiskCall = [pscustomobject]@{
        required = $false; reason = ''; categories = @(); plan = ''; risks = @(); rollback = ''
    }
    Write-FactoryJsonAtomic $reviewPath ([pscustomobject]@{
        commit=$commit;verdict='approved';summary='Reviewed exact worker change.';riskNotes=@()
        humanCall=$lowRiskCall
    })
    $recordedReview = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'scripts/record-review.ps1'), '-Repository', $repository, '-TaskId', $taskId,
        '-ReviewPath', $reviewPath) -TimeoutSeconds 120
    Assert-PrPilot ($recordedReview.exitCode -eq 0) "Automatic PR opening after review failed: $($recordedReview.output)"
    $reviewResult = $recordedReview.stdout | ConvertFrom-Json -DateKind String
    Assert-PrPilot ($reviewResult.pr.number -eq 17 -and (Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId).review.integrationPlan.version -eq 2) 'Review did not pin PR mode and open the PR.'
    Assert-PrPilot (@((Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId).review.integrationPlan.taskCommits).Count -eq 2) 'PR review did not pin both task commits.'
    $reviewedTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId
    $policyVersion = Get-FactoryHumanCallField $reviewedTask.review.humanCall 'policyVersion' $null
    $categories = Get-FactoryHumanCallField $reviewedTask.review.humanCall 'categories' $null
    Assert-PrPilot ($policyVersion -eq (Get-FactoryMyCallPolicy).version -and $categories -is [array] -and
        $categories.Count -eq 0) 'PR review did not record the current low-risk classification.'
    Assert-PrPilot (@($reviewedTask.review.integrationPlan.integrationTestCommands).Count -eq 0 -and
        @($reviewedTask.review.integrationPlan.releaseTestCommands).Count -eq 0) 'PR mode retained local integration or release suites.'
    $openArguments = @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/open-task-pr.ps1'),
        '-Repository', $repository, '-TaskId', $taskId)
    $first = Invoke-FactoryNativeProcess -Command pwsh -Arguments $openArguments
    Assert-PrPilot ($first.exitCode -eq 0) "First PR open failed: $($first.output)"
    $opened = $first.stdout | ConvertFrom-Json -DateKind String
    Assert-PrPilot ($opened.number -eq 17 -and $opened.commit -eq $commit) 'PR identity was not returned.'
    $saved = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId
    Assert-PrPilot ($saved.pr.status -eq 'open' -and $saved.pr.number -eq 17 -and $saved.pr.commit -eq $commit) 'PR identity was not saved.'
    $config.orchestrator.autoGoApprovedReviews = $true
    Assert-PrPilot (@(Get-FactoryOperatorActionEvents -State (Read-FactoryJson $context.statePath) -Config $config |
        Where-Object { $_.taskId -eq $taskId -and $_.kind -eq 'auto-go' }).Count -eq 1) 'PR mode did not follow the configured auto-GO policy.'
    Test-PrPilotRetry
    Assert-PrPilot ((Get-Content $env:FACTORY_TEST_PR_GH_COUNT -Raw).Trim() -eq '1') 'Retry created another PR.'
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $interrupted = Get-FactoryTask -State $state -TaskId $taskId
        $interrupted.pr.status = 'opening'
        $interrupted.pr.number = $null
        $interrupted.pr.url = $null
        $interrupted.pr.claimedAt = Get-FactoryUtcTimestamp
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $competingReviewPath = Join-Path $context.sessionsPath 'pr-pilot-competing-review.json'
    Write-FactoryJsonAtomic $competingReviewPath ([pscustomobject]@{
        commit=$commit;verdict='approved';summary='Reviewed exact worker change.';riskNotes=@()
        humanCall=$lowRiskCall
    })
    $competingGitTrace = Join-Path $fixture 'competing-git-trace.json'
    $env:GIT_TRACE2_EVENT = $competingGitTrace
    $competing = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'scripts/record-review.ps1'), '-Repository', $repository, '-TaskId', $taskId,
        '-ReviewPath', $competingReviewPath) -TimeoutSeconds 120
    if ($null -eq $previousGitTrace) { Remove-Item Env:GIT_TRACE2_EVENT -ErrorAction SilentlyContinue }
    else { $env:GIT_TRACE2_EVENT = $previousGitTrace }
    $competingResult = $competing.stdout | ConvertFrom-Json -DateKind String
    $claimedTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId
    Assert-PrPilot (Test-Path -LiteralPath $competingGitTrace) 'Git did not write the competing review trace.'
    $pushStarts = @(Get-Content -LiteralPath $competingGitTrace | ConvertFrom-Json -DateKind String |
        Where-Object { $_.event -eq 'start' -and @($_.argv) -ccontains 'push' })
    Assert-PrPilot ($competing.exitCode -eq 0 -and -not (Get-FactoryNestedValue $competingResult 'prError') -and
        $competingResult.pr.status -eq 'opening' -and
        $claimedTask.pr.status -eq 'opening' -and $claimedTask.pr.number -eq $null -and
        $pushStarts.Count -eq 0 -and
        (Get-Content $env:FACTORY_TEST_PR_GH_COUNT -Raw).Trim() -eq '1') `
        "Recording a review ignored another PR opener's fresh claim: $($competing.output)"
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        (Get-FactoryTask -State $state -TaskId $taskId).pr.claimedAt = [DateTime]::UtcNow.AddMinutes(-11).ToString('o')
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    Test-PrPilotRetry
    $recoveredTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId
    Assert-PrPilot ($recoveredTask.pr.status -eq 'open' -and
        [DateTimeOffset]::Parse([string]$recoveredTask.pr.claimedAt) -gt [DateTimeOffset]::UtcNow.AddMinutes(-2) -and
        (Get-Content $env:FACTORY_TEST_PR_GH_COUNT -Raw).Trim() -eq '1') 'Interrupted PR creation was not recovered idempotently.'
    $cli = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'factory.ps1'), 'pr', $taskId, '-Repository', $repository)
    Assert-PrPilot ($cli.exitCode -eq 0 -and $cli.output -match 'https://github.com/example/pr-pilot/pull/17') 'Factory PR CLI did not expose the saved PR.'
    $inspect = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'factory.ps1'), 'inspect', $taskId, '-Repository', $repository)
    Assert-PrPilot ($inspect.exitCode -eq 0 -and $inspect.output -match 'https://github.com/example/pr-pilot/pull/17' -and
        $inspect.output -match 'go') 'Inspect did not display the PR approval action.'
    Assert-PrPilot ((Invoke-PrPilotGit $remote @('rev-parse', 'refs/heads/develop')) -eq $base) 'Pilot changed the development branch.'
    $null = Invoke-PrPilotGit $repository @('push', '--force', $remote, "${base}:refs/heads/$branch")
    $moved = Invoke-FactoryNativeProcess -Command pwsh -Arguments $openArguments
    Assert-PrPilot ($moved.exitCode -ne 0 -and $moved.output -match 'refusing to overwrite') 'A moved remote PR branch was overwritten.'
    Assert-PrPilot ((Invoke-PrPilotGit $remote @('rev-parse', "refs/heads/$branch")) -eq $base) 'Moved remote worker branch was changed by retry.'
    # Restore the fixture's worker ref, approve the reviewed SHA, and verify
    # the PR pipeline waits for GitHub's PR checks before any merge.
    $null = Invoke-PrPilotGit $repository @('push', '--force', $remote, "${commit}:refs/heads/$branch")
    Test-PrPilotRetry
    $goArguments = @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/task-action.ps1'),
        '-Repository', $repository, '-Action', 'go', '-TaskId', $taskId)
    $tickArguments = @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/factory-scheduler.ps1'),
        '-Action', 'tick', '-Repository', $repository)

    # Simulate the finalized sync and a force-push whose PR listing still shows the old SHA.
    $oldCommit = $commit
    $null = Invoke-PrPilotGit $worktree @('commit', '--amend', '-m', 'synced pilot followup change')
    $commit = Invoke-PrPilotGit $worktree @('rev-parse', 'HEAD')
    $null = Invoke-PrPilotGit $worktree @('push', "--force-with-lease=refs/heads/${branch}:$oldCommit", $remote, "${commit}:refs/heads/$branch")
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $syncedTask = Get-FactoryTask -State $state -TaskId $taskId
        $syncedTask.commit = $commit
        $syncedTask.workerResult.commit = $commit
        $syncedTask.review = $null
        $state.active = $false
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    Write-FactoryJsonAtomic $reviewPath ([pscustomobject]@{
        commit=$commit;verdict='approved';summary='Reviewed the synced worker change.';riskNotes=@()
        humanCall=$lowRiskCall
    })
    $syncReview = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'scripts/record-review.ps1'), '-Repository', $repository, '-TaskId', $taskId,
        '-ReviewPath', $reviewPath) -TimeoutSeconds 120
    Assert-PrPilot ($syncReview.exitCode -eq 0) "Could not record the sync review: $($syncReview.output)"
    $failedClaimState = Read-FactoryJson $context.statePath
    $failedClaim = Get-FactoryTask -State $failedClaimState -TaskId $taskId
    Assert-PrPilot (-not $failedClaimState.active -and (Test-FactoryTaskHasCurrentApprovedReview $failedClaim) -and
        $failedClaim.pr.status -eq 'opening' -and $failedClaim.pr.previousCommit -eq $oldCommit -and
        $failedClaim.pr.error -match 'does not match the exact worker commit') "Stale PR listing did not leave a failed claim: $($syncReview.output)"
    $waitingGo = Invoke-FactoryNativeProcess -Command pwsh -Arguments $goArguments
    Assert-PrPilot ($waitingGo.exitCode -ne 0 -and $waitingGo.output.Contains("factory pr $taskId")) `
        "Go did not refuse the unresolved claim with the targeted recovery command: $($waitingGo.output)"

    $currentPull = $env:FACTORY_TEST_PR_GH_RESPONSE | ConvertFrom-Json -DateKind String
    $env:FACTORY_TEST_PR_GH_FIRST_LIST_RESPONSE = $env:FACTORY_TEST_PR_GH_RESPONSE
    $currentPull.head.sha = $commit
    $env:FACTORY_TEST_PR_GH_RESPONSE = $currentPull | ConvertTo-Json -Compress -Depth 8
    Write-FactoryJsonAtomic $env:FACTORY_TEST_PR_GH_STATE $currentPull
    $firstListReadPath = "$($env:FACTORY_TEST_PR_GH_STATE).first-list-read"
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.paused = $true
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $pausedTick = Invoke-FactoryNativeProcess -Command pwsh -Arguments $tickArguments -TimeoutSeconds 120
    $pausedState = Read-FactoryJson $context.statePath
    Assert-PrPilot ($pausedTick.exitCode -eq 0 -and $pausedState.paused -and
        (Get-FactoryTask -State $pausedState -TaskId $taskId).pr.error -eq $failedClaim.pr.error -and
        -not (Test-Path -LiteralPath $firstListReadPath)) 'A paused tick attempted PR recovery.'
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.paused = $false
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $recoveryTick = Invoke-FactoryNativeProcess -Command pwsh -Arguments $tickArguments -TimeoutSeconds 120
    $recoveryState = Read-FactoryJson $context.statePath
    $reviewedTask = Get-FactoryTask -State $recoveryState -TaskId $taskId
    Assert-PrPilot ($recoveryTick.exitCode -eq 0 -and -not $recoveryState.active -and $reviewedTask.status -eq 'awaiting-review' -and
        $reviewedTask.pr.status -eq 'open' -and $reviewedTask.pr.number -eq 17 -and $reviewedTask.pr.commit -eq $commit -and
        $reviewedTask.review.integrationPlan.planHash -eq $failedClaim.review.integrationPlan.planHash -and $null -eq $reviewedTask.approval -and
        (Test-Path -LiteralPath $firstListReadPath) -and
        (Get-Content $env:FACTORY_TEST_PR_GH_COUNT -Raw).Trim() -eq '1') `
        "An idle tick did not recover the failed PR claim for the existing review: $($recoveryTick.output)"
    $env:FACTORY_TEST_PR_GH_FIRST_LIST_RESPONSE = $null

    $go = Invoke-FactoryNativeProcess -Command pwsh -Arguments $goArguments
    Assert-PrPilot ($go.exitCode -eq 0) "PR approval failed: $($go.output)"
    $pipelineArguments = @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/integrate-pr-task.ps1'),
        '-Repository', $repository, '-TaskId', $taskId)
    $schedulerTick = Invoke-FactoryNativeProcess -Command pwsh -Arguments $tickArguments -TimeoutSeconds 120
    Assert-PrPilot ($schedulerTick.exitCode -eq 0) "Scheduler did not dispatch PR publication: $($schedulerTick.output)"
    $waiting = Invoke-FactoryNativeProcess -Command pwsh -Arguments $pipelineArguments
    Assert-PrPilot ($waiting.exitCode -eq 0 -and ($waiting.stdout | ConvertFrom-Json -DateKind String).status -eq 'pr-waiting') "PR did not wait for CI: $($waiting.output)"
    Assert-PrPilot ((Invoke-PrPilotGit $remote @('rev-parse', 'refs/heads/develop')) -eq $base) 'Pending CI published development.'

    # PR opening has finished; keep subsequent fixture pushes on the local bare
    # remote so terminal cleanup cannot contact the GitHub-shaped test URL.
    $null = Invoke-PrPilotGit $repository @('remote', 'set-url', '--push', 'origin', $remote)
    $env:PATH = "$fixture;$previousPath"

    # A ready second PR may merge while the older PR still waits for CI.
    $peerId = 'pr-pilot-peer'
    $peerBranch = "factory-worker/$peerId"
    $peerWorktree = Join-Path $context.worktreeRoot $peerId
    $null = Invoke-PrPilotGit $repository @('worktree', 'add', '-b', $peerBranch, $peerWorktree, 'develop')
    [IO.File]::WriteAllText((Join-Path $peerWorktree 'peer.txt'), "Peer change`n")
    $null = Invoke-PrPilotGit $peerWorktree @('add', '.')
    $null = Invoke-PrPilotGit $peerWorktree @('commit', '-m', 'peer change')
    $peerCommit = Invoke-PrPilotGit $peerWorktree @('rev-parse', 'HEAD')
    $null = Invoke-PrPilotGit $peerWorktree @('push', $remote, "${peerCommit}:refs/heads/$peerBranch")
    $null = Invoke-PrPilotGit $repository @('checkout', 'develop')
    $null = Invoke-PrPilotGit $repository @('merge', '--no-ff', '--no-edit', $peerBranch)
    $peerMerge = Invoke-PrPilotGit $repository @('rev-parse', 'HEAD')
    $null = Invoke-PrPilotGit $repository @('reset', '--hard', $base)
    $peerPlan = $reviewedTask.review.integrationPlan | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String
    $peerPlan.taskId = $peerId; $peerPlan.taskCommit = $peerCommit
    Set-FactoryProperty $peerPlan 'taskCommits' @($peerCommit)
    $peerPlan.planHash = Get-FactoryIntegrationPlanHash $peerPlan
    $peerTask = [pscustomobject]@{
        id=$peerId;title='Peer PR task';brief='';sourceNotes=@();status='approved';url=$null;branch=$peerBranch;worktree=$peerWorktree
        commit=$peerCommit;publicationMode='pr';backgroundSession=$null;workerResult=[pscustomobject]@{commit=$peerCommit}
        review=[pscustomobject]@{verdict='approved';commit=$peerCommit;integrationPlan=$peerPlan}
        approval=[pscustomobject]@{commit=$peerCommit;planHash=$peerPlan.planHash}
        pr=[pscustomobject]@{status='open';repository='example/pr-pilot';branch=$peerBranch;base='develop';commit=$peerCommit;number=20;url='https://github.com/example/pr-pilot/pull/20'}
        integration=$null;production=$null;createdAt=(Get-FactoryUtcTimestamp);updatedAt=(Get-FactoryUtcTimestamp)
    }
    $mutex = Enter-FactoryMutex $context.projectKey
    try { $state = Read-FactoryJson $context.statePath; $state.tasks = @($state.tasks) + @($peerTask); Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }
    $env:FACTORY_TEST_PR_PEER_RESPONSE = @{
        number=20;html_url='https://github.com/example/pr-pilot/pull/20';state='open';merged=$false
        merge_commit_sha=$null;mergeable=$true;mergeable_state='clean';draft=$false
        head=@{sha=$peerCommit;ref=$peerBranch;repo=@{full_name='example/pr-pilot'}}
        base=@{ref='develop';repo=@{full_name='example/pr-pilot'}}
    } | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_PEER_CHECKS = @(@{name='CI';bucket='pass';state='SUCCESS';event='pull_request';workflow='CI';link='https://github.com/example/pr-pilot/actions/runs/20'}) | ConvertTo-Json -AsArray -Compress -Depth 8
    $mergedPeer = $env:FACTORY_TEST_PR_PEER_RESPONSE | ConvertFrom-Json -DateKind String
    $mergedPeer.state = 'closed'; $mergedPeer.merged = $true; $mergedPeer.merge_commit_sha = $peerMerge
    $env:FACTORY_TEST_PR_PEER_MERGED_RESPONSE = $mergedPeer | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_PEER_STATE = Join-Path $fixture 'github-peer-first.json'
    $env:FACTORY_TEST_PR_MERGE_REPOSITORY = $repository
    $env:FACTORY_TEST_PR_MERGE_REMOTE = $remote
    $env:FACTORY_TEST_PR_MERGE_COMMIT = $peerMerge
    $env:FACTORY_TEST_PR_HEAD = $peerCommit
    $env:FACTORY_TEST_PR_CHECK_COUNT = Join-Path $fixture 'pr-check-count.txt'
    $peerTick = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'scripts/factory-scheduler.ps1'), '-Action', 'tick', '-Repository', $repository) -TimeoutSeconds 120
    $peerTickResult = $peerTick.stdout | ConvertFrom-Json -DateKind String
    Assert-PrPilot ($peerTick.exitCode -eq 0 -and @($peerTickResult.errors).Count -eq 0 -and
        [int](Get-Content -LiteralPath $env:FACTORY_TEST_PR_CHECK_COUNT) -eq 3) "Scheduler did not observe the waiting PR and merge the ready PR: $($peerTick.output)"
    Assert-PrPilot ((Invoke-PrPilotGit $remote @('rev-parse', 'refs/heads/develop')) -eq $peerMerge -and
        (Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $peerId).status -eq 'done' -and
        (Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId).status -eq 'approved') 'Ready peer PR did not publish while the older PR waited.'
    # Restore the isolated fixture's base so the original task can exercise
    # the remaining PR and master checks without a separate fixture.
    $null = Invoke-PrPilotGit $repository @('push', '--force', $remote, "${base}:refs/heads/develop")

    $env:FACTORY_TEST_PR_CHECKS = @(@{name='PHP Tests';bucket='pending';state='IN_PROGRESS';event='pull_request';workflow='CI';link='https://github.com/example/pr-pilot/actions/runs/1'}) | ConvertTo-Json -AsArray -Compress -Depth 8
    $pendingCi = Invoke-PrPilotCheck
    Assert-PrPilot ($pendingCi.status -eq 'pr-waiting') "Running PR check did not hold publication: $($pendingCi.status)"
    Assert-PrPilot ((Invoke-PrPilotGit $remote @('rev-parse', 'refs/heads/develop')) -eq $base) 'Running CI published development.'

    # A neutral check may mean no assessment was made. At least one PR CI check
    # must actually pass before Factory may merge the PR.
    $env:FACTORY_TEST_PR_CHECKS = @(@{name='CI';bucket='skipping';state='NEUTRAL';event='pull_request';workflow='CI';link='https://github.com/example/pr-pilot/actions/runs/1'}) | ConvertTo-Json -AsArray -Compress -Depth 8
    $neutral = Invoke-PrPilotCheck
    Assert-PrPilot ($neutral.status -eq 'blocked') "Neutral CI did not block publication: $($neutral.status)"
    Assert-PrPilot ((Invoke-PrPilotGit $remote @('rev-parse', 'refs/heads/develop')) -eq $base) 'Neutral CI published development.'
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $neutralTask = Get-FactoryTask -State $state -TaskId $taskId
        $neutralTask.status = 'approved'
        $neutralTask.error = $null
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }

    $env:FACTORY_TEST_PR_CHECKS = @(
        @{name='PHP Tests';bucket='pass';state='SUCCESS';event='pull_request';workflow='CI';link='https://github.com/example/pr-pilot/actions/runs/1'},
        @{name='Frontend Type Check';bucket='fail';state='FAILURE';event='pull_request';workflow='CI';link='https://github.com/example/pr-pilot/actions/runs/2'}
    ) | ConvertTo-Json -AsArray -Compress -Depth 8
    $failedCi = Invoke-PrPilotCheck
    Assert-PrPilot ($failedCi.status -eq 'blocked') "Failed PR check did not block publication: $($failedCi.status)"
    Assert-PrPilot ((Invoke-PrPilotGit $remote @('rev-parse', 'refs/heads/develop')) -eq $base) 'Failed PR check published development.'
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $failedTask = Get-FactoryTask -State $state -TaskId $taskId
        $failedTask.status = 'approved'
        $failedTask.error = $null
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }

    # With a retained worker session, a failed PR check must queue the narrow
    # CI rework that permits a same-commit result after an unrelated failure.
    $approvedBeforeCiRework = (Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId) |
        ConvertTo-Json -Depth 100 | ConvertFrom-Json -DateKind String
    [IO.File]::WriteAllText($env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE,
        "launch`tpr-ci-worker`t$worktree`tpr-ci-worker`tstopped`n")
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        (Get-FactoryTask -State $state -TaskId $taskId).backgroundSession = [pscustomobject]@{
            runtime = 'claude'; id = 'pr-ci-worker'; sessionId = 'pr-ci-session'; state = 'stopped'; name = 'pr-ci-worker'
        }
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    try {
        $automaticCiRework = Invoke-PrPilotCheck
        $reworkTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId
        Assert-PrPilot ($automaticCiRework.status -eq 'rework' -and
            $reworkTask.status -eq 'queued' -and $reworkTask.reworkCause -eq 'pr-ci-failure' -and
            $null -eq $reworkTask.review -and $null -eq $reworkTask.approval) 'Failed PR check did not queue review-gated CI rework.'
    } finally {
        [IO.File]::Delete($env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE)
    }
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @($state.tasks | ForEach-Object { if ([string]$_.id -eq $taskId) { $approvedBeforeCiRework } else { $_ } })
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }

    # Passing PR CI cannot bypass the repository's configured security gate.
    $openPull = $env:FACTORY_TEST_PR_GH_RESPONSE | ConvertFrom-Json -DateKind String
    $openPull.mergeable = $true
    $openPull.mergeable_state = 'clean'
    [IO.File]::WriteAllText($env:FACTORY_TEST_PR_GH_STATE, ($openPull | ConvertTo-Json -Compress -Depth 12), (New-Object Text.UTF8Encoding($false)))
    $env:FACTORY_TEST_PR_CHECKS = @(
        @{name='CI';bucket='pass';state='SUCCESS';event='pull_request';workflow='CI';link='https://github.com/example/pr-pilot/actions/runs/1'},
        @{name='Example Security Review';bucket='skipping';state='NEUTRAL';event='pull_request';workflow='Security';link='https://github.com/example/pr-pilot/actions/runs/2'}
    ) | ConvertTo-Json -AsArray -Compress -Depth 8
    $env:FACTORY_TEST_PR_CHECK_RUNS = @{ total_count=1;check_runs=@(@{name='CI';status='completed';conclusion='success';started_at='2026-01-01T00:00:00Z';id=1}) } | ConvertTo-Json -Compress -Depth 8
    Set-FactoryProperty $config 'repo' 'pr-pilot'
    Set-FactoryProperty $config 'repos' ([pscustomobject]@{ 'pr-pilot' = [pscustomobject]@{ securityCommand = "Write-Output 'raw scanner details'; Write-Output 'Security: vulnerable dependency'; exit 1" } })
    Write-FactoryJsonAtomic $context.configPath $config
    $securityBlocked = Invoke-PrPilotCheck
    Assert-PrPilot ($securityBlocked.status -eq 'blocked') "Failed security gate did not block publication: $($securityBlocked.status)"
    $securityTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId
    Assert-PrPilot ($securityTask.security.status -eq 'failed' -and $securityTask.security.summary -match 'vulnerable dependency' -and
        $securityTask.security.summary -notmatch 'raw scanner details') 'PR security evidence was not recorded safely.'
    Assert-PrPilot ((Invoke-PrPilotGit $remote @('rev-parse', 'refs/heads/develop')) -eq $base) 'Failed security gate published development.'
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $securityTask = Get-FactoryTask -State $state -TaskId $taskId
        $securityTask.status = 'approved'
        $securityTask.error = $null
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $config.repos.'pr-pilot'.securityCommand = "Write-Output 'Summary: clean'; exit 0"
    Write-FactoryJsonAtomic $context.configPath $config

    # Supply a green check and a merge response. The fake API advances the
    # bare remote only when Factory calls PUT with the exact reviewed SHA.
    $null = Invoke-PrPilotGit $repository @('merge', '--no-ff', '--no-edit', $branch)
    $mergeCommit = Invoke-PrPilotGit $repository @('rev-parse', 'HEAD')
    $env:FACTORY_TEST_PR_MERGE_REPOSITORY = $repository
    $env:FACTORY_TEST_PR_MERGE_REMOTE = $remote
    $env:FACTORY_TEST_PR_MERGE_COMMIT = $mergeCommit
    $env:FACTORY_TEST_PR_HEAD = $commit
    $mergedPull = $env:FACTORY_TEST_PR_GH_RESPONSE | ConvertFrom-Json -DateKind String
    $mergedPull.state = 'closed'
    $mergedPull.merged = $true
    $mergedPull.merge_commit_sha = $mergeCommit
    $env:FACTORY_TEST_PR_GH_MERGED_RESPONSE = $mergedPull | ConvertTo-Json -Compress -Depth 12
    $completed = Invoke-FactoryNativeProcess -Command pwsh -Arguments $pipelineArguments -TimeoutSeconds 120
    Assert-PrPilot ($completed.exitCode -eq 0) "Merged PR was not finalized: $($completed.output)"
    $finalTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $taskId
    Assert-PrPilot ($finalTask.status -eq 'done' -and $finalTask.integration.status -eq 'published' -and
        $finalTask.integration.mergeCommit -eq $mergeCommit) 'Factory did not confirm the exact merged PR and finish cleanup.'

    # A second task exercises the production promotion PR. It starts from the
    # exact verified develop merge, waits for its own CI, then finishes only
    # after master contains the recorded production merge.
    $config = Read-FactoryJson $context.configPath
    $config.productionBranch = 'master'
    $config.productionMode = 'merge-develop'
    $config.allowUnrelatedDevelopCommitsToProduction = $true
    $config.publication.productionChecks = @()
    Write-FactoryJsonAtomic $context.configPath $config
    $null = Invoke-PrPilotGit $repository @('branch', 'master', $base)
    $null = Invoke-PrPilotGit $repository @('push', $remote, 'master:refs/heads/master')
    $task2Id = 'pr-pilot-2'
    $branch2 = "factory-worker/$task2Id"
    $worktree2 = Join-Path $context.worktreeRoot $task2Id
    $developmentBase2 = Invoke-PrPilotGit $repository @('rev-parse', 'develop')
    $null = Invoke-PrPilotGit $repository @('worktree', 'add', '-b', $branch2, $worktree2, 'develop')
    [IO.File]::WriteAllText((Join-Path $worktree2 'second.txt'), "Second change`n")
    $null = Invoke-PrPilotGit $worktree2 @('add', '.')
    $null = Invoke-PrPilotGit $worktree2 @('commit', '-m', 'second change')
    $commit2 = Invoke-PrPilotGit $worktree2 @('rev-parse', 'HEAD')
    $null = Invoke-PrPilotGit $repository @('merge', '--no-ff', '--no-edit', $branch2)
    $developmentMerge2 = Invoke-PrPilotGit $repository @('rev-parse', 'HEAD')
    $null = Invoke-PrPilotGit $repository @('push', $remote, 'HEAD:refs/heads/develop')
    $plan2 = [pscustomobject]@{
        version=2;taskId=$task2Id;taskCommit=$commit2;remote='origin';developmentBranch='develop';developmentBase=$developmentBase2
        productionBranch='master';productionBase=$base;productionMode='merge-develop';allowUnrelatedDevelopCommitsToProduction=$true
        integrationTestCommands=@();releaseTestCommands=@();autoPushDevelopment=$true;autoPromoteToProduction=$true
        createdAt=(Get-FactoryUtcTimestamp);publicationMode='pr';developmentChecks=@('CI');productionChecks=@()
        developmentPostMergeChecks=@('deploy/pipeline/Deploy to Stage');planHash=''
    }
    $plan2.planHash = Get-FactoryIntegrationPlanHash $plan2
    $task2 = [pscustomobject]@{
        id=$task2Id;title='PR promotion task';brief='';sourceNotes=@();status='production';url=$null;branch=$branch2;worktree=$worktree2
        commit=$commit2;publicationMode='pr';backgroundSession=$null;workerResult=[pscustomobject]@{commit=$commit2}
        review=[pscustomobject]@{verdict='approved';commit=$commit2;integrationPlan=$plan2}
        approval=[pscustomobject]@{commit=$commit2;planHash=$plan2.planHash}
        pr=[pscustomobject]@{status='open';repository='example/pr-pilot';branch=$branch2;base='develop';commit=$commit2;number=19;url='https://github.com/example/pr-pilot/pull/19'}
        integration=[pscustomobject]@{status='published';taskCommit=$commit2;mergeCommit=$developmentMerge2;publishedAt=(Get-FactoryUtcTimestamp)}
        production=$null;createdAt=(Get-FactoryUtcTimestamp);updatedAt=(Get-FactoryUtcTimestamp)
    }
    $mutex = Enter-FactoryMutex $context.projectKey
    try { $state = Read-FactoryJson $context.statePath; $state.tasks = @($state.tasks) + @($task2); Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }
    $null = Invoke-PrPilotGit $repository @('remote', 'set-url', '--push', 'origin', $remote)
    $promotionBranch = 'factory-promote/pr-pilot-2'
    $env:FACTORY_TEST_PR_PROMOTION_STATE = Join-Path $fixture 'github-promotion.json'
    $env:FACTORY_TEST_PR_PROMOTION_RESPONSE = (@{
        number=18;html_url='https://github.com/example/pr-pilot/pull/18';state='open';merged=$false
        merge_commit_sha=$null;mergeable=$false;mergeable_state='unknown';draft=$false
        head=@{sha=$developmentMerge2;ref=$promotionBranch;repo=@{full_name='example/pr-pilot'}}
        base=@{ref='master';repo=@{full_name='example/pr-pilot'}}
    } | ConvertTo-Json -Compress -Depth 12)
    $promotionArgs = @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/integrate-pr-task.ps1'),
        '-Repository', $repository, '-TaskId', $task2Id)
    $env:FACTORY_TEST_PR_STATUSES_SHA = $developmentMerge2
    $env:FACTORY_TEST_PR_STATUSES = '[]'
    $missingStage = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($missingStage.exitCode -eq 0 -and ($missingStage.stdout | ConvertFrom-Json -DateKind String).status -eq 'pr-waiting') "Missing Stage status did not hold promotion: $($missingStage.output)"
    Assert-PrPilot ($null -eq (Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task2Id).production -and
        -not (Invoke-PrPilotGit $repository @('ls-remote', '--heads', $remote, "refs/heads/$promotionBranch"))) 'Promotion branch was pushed before Stage reported a result.'
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        (Get-FactoryTask -State $state -TaskId $task2Id).integration.publishedAt = [DateTime]::UtcNow.AddMinutes(-11).ToString('o')
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $missingStageTimeout = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($missingStageTimeout.exitCode -eq 0 -and ($missingStageTimeout.stdout | ConvertFrom-Json -DateKind String).status -eq 'blocked') "Missing Stage status did not time out: $($missingStageTimeout.output)"
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $stageTask = Get-FactoryTask -State $state -TaskId $task2Id
        $stageTask.status = 'production'; $stageTask.error = $null
        $stageTask.integration.publishedAt = Get-FactoryUtcTimestamp
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $env:FACTORY_TEST_PR_STATUSES = @(@{context='deploy/pipeline/Deploy to Stage';state='pending';created_at='2026-01-01T00:00:00Z';id=1}) | ConvertTo-Json -AsArray -Compress -Depth 8
    $pendingStage = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($pendingStage.exitCode -eq 0 -and ($pendingStage.stdout | ConvertFrom-Json -DateKind String).status -eq 'pr-waiting' -and
        $null -eq (Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task2Id).production) "Pending Stage status opened promotion: $($pendingStage.output)"
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        (Get-FactoryTask -State $state -TaskId $task2Id).integration.publishedAt = [DateTime]::UtcNow.AddMinutes(-61).ToString('o')
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $pendingStageTimeout = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($pendingStageTimeout.exitCode -eq 0 -and ($pendingStageTimeout.stdout | ConvertFrom-Json -DateKind String).status -eq 'blocked') "Pending Stage status did not time out: $($pendingStageTimeout.output)"
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $stageTask = Get-FactoryTask -State $state -TaskId $task2Id
        $stageTask.status = 'production'; $stageTask.error = $null
        $stageTask.integration.publishedAt = Get-FactoryUtcTimestamp
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $env:FACTORY_TEST_PR_STATUSES = @(@{context='deploy/pipeline/Deploy to Stage';state='failure';target_url='https://deploy.example/failed-stage';created_at='2026-01-01T00:00:01Z';id=2}) | ConvertTo-Json -AsArray -Compress -Depth 8
    $failedStage = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($failedStage.exitCode -eq 0 -and ($failedStage.stdout | ConvertFrom-Json -DateKind String).status -eq 'blocked' -and
        $null -eq (Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task2Id).production) "Failed Stage status opened promotion: $($failedStage.output)"
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $stageTask = Get-FactoryTask -State $state -TaskId $task2Id
        $stageTask.status = 'production'; $stageTask.error = $null
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $env:FACTORY_TEST_PR_STATUSES = @(@{context='deploy/pipeline/Deploy to Stage';state='success';created_at='2026-01-01T00:00:02Z';id=3}) | ConvertTo-Json -AsArray -Compress -Depth 8
    $promotionWaiting = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($promotionWaiting.exitCode -eq 0 -and ($promotionWaiting.stdout | ConvertFrom-Json -DateKind String).status -eq 'pr-waiting') "Promotion PR did not wait for CI: $($promotionWaiting.output)"
    $verifiedTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task2Id
    Assert-PrPilot ($verifiedTask.production.prNumber -eq 18 -and $verifiedTask.integration.postMergeVerification.sha -eq $developmentMerge2) 'Stage success was not recorded before promotion.'
    $env:FACTORY_TEST_PR_STATUSES = '[]'
    $env:FACTORY_TEST_PR_STATUSES_SHA = ''
    $null = Invoke-PrPilotGit $repository @('checkout', 'master')
    $null = Invoke-PrPilotGit $repository @('merge', '--no-ff', '--no-edit', $developmentMerge2)
    $productionMerge = Invoke-PrPilotGit $repository @('rev-parse', 'HEAD')
    $null = Invoke-PrPilotGit $repository @('push', $remote, 'HEAD:refs/heads/master')
    $promotionPull = $env:FACTORY_TEST_PR_PROMOTION_RESPONSE | ConvertFrom-Json -DateKind String
    $promotionPull.state = 'closed'; $promotionPull.merged = $true; $promotionPull.merge_commit_sha = $productionMerge
    [IO.File]::WriteAllText($env:FACTORY_TEST_PR_PROMOTION_STATE, ($promotionPull | ConvertTo-Json -Compress -Depth 12), (New-Object Text.UTF8Encoding($false)))
    $env:FACTORY_TEST_PR_MASTER_BASE = $base
    $env:FACTORY_TEST_PR_MASTER_HEAD = $productionMerge
    $env:FACTORY_TEST_PR_MASTER_BASE_STATUSES = @{total_count=1;statuses=@(@{context='deploy/pipeline/Deploy to Prod';state='success';target_url='https://deploy.example/previous';updated_at='2026-01-01T00:00:00Z';id=1})} | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_MASTER_BASE_WORKFLOWS = @{total_count=2;workflow_runs=@(
        @{name='Tag the release';workflow_id=42;status='completed';conclusion='success';head_sha=$base;head_branch='master';event='push';html_url='https://github.com/example/pr-pilot/actions/runs/1';id=1},
        @{name='Example CI';workflow_id=43;status='completed';conclusion='skipped';head_sha=$base;head_branch='master';event='push';html_url='https://github.com/example/pr-pilot/actions/runs/11';id=11}
    )} | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_MASTER_HEAD_STATUSES = @{total_count=0;statuses=@()} | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_MASTER_HEAD_WORKFLOWS = @{total_count=2;workflow_runs=@(
        @{name='Tag the release';workflow_id=42;status='completed';conclusion='success';head_sha=$productionMerge;head_branch='master';event='push';html_url='https://github.com/example/pr-pilot/actions/runs/2';id=2},
        @{name='Example CI';workflow_id=43;status='completed';conclusion='skipped';head_sha=$productionMerge;head_branch='master';event='push';html_url='https://github.com/example/pr-pilot/actions/runs/12';id=12}
    )} | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_CHECKS = @(@{name='CI';bucket='pass';state='SUCCESS';event='pull_request';workflow='CI';link='https://github.com/example/pr-pilot/actions/runs/3'}) | ConvertTo-Json -AsArray -Compress -Depth 8
    $promotionCompleted = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($promotionCompleted.exitCode -eq 0 -and ($promotionCompleted.stdout | ConvertFrom-Json -DateKind String).status -eq 'pr-waiting') "Merged promotion did not wait for master checks: $($promotionCompleted.output)"
    $waitingTask2 = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task2Id
    Assert-PrPilot ($waitingTask2.status -eq 'production' -and $waitingTask2.production.status -eq 'verifying' -and
        (Test-Path -LiteralPath $worktree2)) 'Factory completed or cleaned up before master checks appeared.'

    # Master verification is read-only and does not reserve the next merge.
    # A task reviewed on the current bases may publish develop on this tick.
    $followupId = 'pr-pilot-followup'
    $followupBranch = "factory-worker/$followupId"
    $followupWorktree = Join-Path $context.worktreeRoot $followupId
    $null = Invoke-PrPilotGit $repository @('worktree', 'add', '-b', $followupBranch, $followupWorktree, 'develop')
    [IO.File]::WriteAllText((Join-Path $followupWorktree 'followup.txt'), "Followup change`n")
    $null = Invoke-PrPilotGit $followupWorktree @('add', '.')
    $null = Invoke-PrPilotGit $followupWorktree @('commit', '-m', 'followup change')
    $followupCommit = Invoke-PrPilotGit $followupWorktree @('rev-parse', 'HEAD')
    $null = Invoke-PrPilotGit $followupWorktree @('push', $remote, "${followupCommit}:refs/heads/$followupBranch")
    $null = Invoke-PrPilotGit $repository @('checkout', 'develop')
    $null = Invoke-PrPilotGit $repository @('merge', '--no-ff', '--no-edit', $followupBranch)
    $followupMerge = Invoke-PrPilotGit $repository @('rev-parse', 'HEAD')
    $followupPlan = $plan2 | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String
    $followupPlan.taskId = $followupId; $followupPlan.taskCommit = $followupCommit
    Set-FactoryProperty $followupPlan 'taskCommits' @($followupCommit)
    $followupPlan.developmentBase = $developmentMerge2; $followupPlan.productionBase = $productionMerge
    $followupPlan.planHash = Get-FactoryIntegrationPlanHash $followupPlan
    $followupTask = [pscustomobject]@{
        id=$followupId;title='Followup PR task';brief='';sourceNotes=@();status='approved';url=$null;branch=$followupBranch;worktree=$followupWorktree
        commit=$followupCommit;publicationMode='pr';backgroundSession=$null;workerResult=[pscustomobject]@{commit=$followupCommit}
        review=[pscustomobject]@{verdict='approved';commit=$followupCommit;integrationPlan=$followupPlan}
        approval=[pscustomobject]@{commit=$followupCommit;planHash=$followupPlan.planHash}
        pr=[pscustomobject]@{status='open';repository='example/pr-pilot';branch=$followupBranch;base='develop';commit=$followupCommit;number=20;url='https://github.com/example/pr-pilot/pull/20'}
        integration=$null;production=$null;createdAt=(Get-FactoryUtcTimestamp);updatedAt=(Get-FactoryUtcTimestamp)
    }
    $mutex = Enter-FactoryMutex $context.projectKey
    try { $state = Read-FactoryJson $context.statePath; $state.tasks = @($state.tasks) + @($followupTask); Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }
    $env:FACTORY_TEST_PR_PEER_RESPONSE = @{
        number=20;html_url='https://github.com/example/pr-pilot/pull/20';state='open';merged=$false
        merge_commit_sha=$null;mergeable=$true;mergeable_state='clean';draft=$false
        head=@{sha=$followupCommit;ref=$followupBranch;repo=@{full_name='example/pr-pilot'}}
        base=@{ref='develop';repo=@{full_name='example/pr-pilot'}}
    } | ConvertTo-Json -Compress -Depth 8
    $mergedFollowup = $env:FACTORY_TEST_PR_PEER_RESPONSE | ConvertFrom-Json -DateKind String
    $mergedFollowup.state = 'closed'; $mergedFollowup.merged = $true; $mergedFollowup.merge_commit_sha = $followupMerge
    $env:FACTORY_TEST_PR_PEER_MERGED_RESPONSE = $mergedFollowup | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_PEER_STATE = Join-Path $fixture 'github-peer.json'
    $env:FACTORY_TEST_PR_MERGE_REPOSITORY = $repository
    $env:FACTORY_TEST_PR_MERGE_REMOTE = $remote
    $env:FACTORY_TEST_PR_MERGE_COMMIT = $followupMerge
    $env:FACTORY_TEST_PR_HEAD = $followupCommit
    $followupTick = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'scripts/factory-scheduler.ps1'), '-Action', 'tick', '-Repository', $repository) -TimeoutSeconds 120
    $followupResult = $followupTick.stdout | ConvertFrom-Json -DateKind String
    Assert-PrPilot ($followupTick.exitCode -eq 0 -and @($followupResult.errors).Count -eq 0 -and
        (Invoke-PrPilotGit $remote @('rev-parse', 'refs/heads/develop')) -eq $followupMerge -and
        (Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task2Id).production.status -eq 'verifying') "Waiting for master checks held the next merge: $($followupTick.output)"
    $mutex = Enter-FactoryMutex $context.projectKey
    try { $state = Read-FactoryJson $context.statePath; (Get-FactoryTask -State $state -TaskId $followupId).status = 'held'; Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }
    $null = Invoke-PrPilotGit $repository @('worktree', 'remove', '--force', $followupWorktree)

    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $lateTask = Get-FactoryTask -State $state -TaskId $task2Id
        $lateTask.production.verification.startedAt = [DateTime]::UtcNow.AddMinutes(-11).ToString('o')
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $missingTimeout = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($missingTimeout.exitCode -eq 0 -and ($missingTimeout.stdout | ConvertFrom-Json -DateKind String).status -eq 'blocked') "Missing master status did not time out: $($missingTimeout.output)"
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $retryTask = Get-FactoryTask -State $state -TaskId $task2Id
        $retryTask.status = 'production'; $retryTask.error = $null
        $retryTask.production.verification.startedAt = Get-FactoryUtcTimestamp
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }

    $env:FACTORY_TEST_PR_MASTER_HEAD_STATUSES = @{total_count=1;statuses=@(@{context='deploy/pipeline/Deploy to Prod';state='failure';target_url='https://deploy.example/failed';updated_at='2026-01-01T00:00:00Z';id=2})} | ConvertTo-Json -Compress -Depth 8
    $failedMaster = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($failedMaster.exitCode -eq 0 -and ($failedMaster.stdout | ConvertFrom-Json -DateKind String).status -eq 'blocked') "Failed deployment master status did not block completion: $($failedMaster.output)"
    $blockedTask2 = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task2Id
    Assert-PrPilot ($blockedTask2.status -eq 'blocked' -and (Test-Path -LiteralPath $worktree2)) 'Failed master status cleaned up the worker task.'

    # A repaired external pipeline can complete the same merged SHA. Resetting
    # the blocked fixture simulates an operator retry after inspecting the failure.
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $retryTask = Get-FactoryTask -State $state -TaskId $task2Id
        $retryTask.status = 'production'; $retryTask.error = $null
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $env:FACTORY_TEST_PR_MASTER_HEAD_STATUSES = @{total_count=1;statuses=@(@{context='deploy/pipeline/Deploy to Prod';state='success';target_url='https://deploy.example/success';updated_at='2026-01-01T00:00:01Z';id=3})} | ConvertTo-Json -Compress -Depth 8
    $env:FACTORY_TEST_PR_MASTER_HEAD_WORKFLOWS = @{total_count=2;workflow_runs=@(
        @{name='Tag the release';workflow_id=42;status='completed';conclusion='failure';head_sha=$productionMerge;head_branch='master';event='push';html_url='https://github.com/example/pr-pilot/actions/runs/2';id=2},
        @{name='Example CI';workflow_id=43;status='completed';conclusion='skipped';head_sha=$productionMerge;head_branch='master';event='push';html_url='https://github.com/example/pr-pilot/actions/runs/12';id=12}
    )} | ConvertTo-Json -Compress -Depth 8
    $failedAction = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($failedAction.exitCode -eq 0 -and ($failedAction.stdout | ConvertFrom-Json -DateKind String).status -eq 'blocked') "Failed GitHub Action on master did not block completion: $($failedAction.output)"
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $retryTask = Get-FactoryTask -State $state -TaskId $task2Id
        $retryTask.status = 'production'; $retryTask.error = $null
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $env:FACTORY_TEST_PR_MASTER_HEAD_WORKFLOWS = @{total_count=2;workflow_runs=@(
        @{name='Tag the release';workflow_id=42;status='completed';conclusion='success';head_sha=$productionMerge;head_branch='master';event='push';html_url='https://github.com/example/pr-pilot/actions/runs/2';id=3},
        @{name='Example CI';workflow_id=43;status='completed';conclusion='skipped';head_sha=$productionMerge;head_branch='master';event='push';html_url='https://github.com/example/pr-pilot/actions/runs/12';id=12}
    )} | ConvertTo-Json -Compress -Depth 8
    $promotionVerified = Invoke-FactoryNativeProcess -Command pwsh -Arguments $promotionArgs -TimeoutSeconds 120
    Assert-PrPilot ($promotionVerified.exitCode -eq 0) "Merged promotion was not finalized after master checks passed: $($promotionVerified.output)"
    $finalTask2 = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task2Id
    Assert-PrPilot ($finalTask2.status -eq 'done' -and $finalTask2.production.status -eq 'published' -and
        $finalTask2.production.mergeCommit -eq $productionMerge -and $finalTask2.production.verification.passedAt) 'Factory did not finish confirmed master verification.'

    # A production hotfix after review must be noticed before development is
    # merged, while the task can still be synced and reviewed again.
    $staleTaskId = 'pr-pilot-stale'
    $staleBranch = "factory-worker/$staleTaskId"
    $staleWorktree = Join-Path $context.worktreeRoot $staleTaskId
    $staleDevelopmentBase = Invoke-PrPilotGit $repository @('rev-parse', 'develop')
    $null = Invoke-PrPilotGit $repository @('worktree', 'add', '-b', $staleBranch, $staleWorktree, 'develop')
    [IO.File]::WriteAllText((Join-Path $staleWorktree 'stale.txt'), "Stale production base`n")
    $null = Invoke-PrPilotGit $staleWorktree @('add', '.')
    $null = Invoke-PrPilotGit $staleWorktree @('commit', '-m', 'stale base fixture')
    $staleCommit = Invoke-PrPilotGit $staleWorktree @('rev-parse', 'HEAD')
    $stalePlan = $plan2 | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String
    $stalePlan.taskId = $staleTaskId
    $stalePlan.taskCommit = $staleCommit
    Set-FactoryProperty $stalePlan 'taskCommits' @($staleCommit)
    $stalePlan.developmentBase = $staleDevelopmentBase
    $stalePlan.planHash = Get-FactoryIntegrationPlanHash $stalePlan
    $staleTask = [pscustomobject]@{
        id=$staleTaskId;title='Stale production fixture';brief='';sourceNotes=@();status='approved';url=$null
        branch=$staleBranch;worktree=$staleWorktree;commit=$staleCommit;publicationMode='pr'
        backgroundSession=$null;workerResult=[pscustomobject]@{commit=$staleCommit}
        review=[pscustomobject]@{verdict='approved';commit=$staleCommit;integrationPlan=$stalePlan}
        approval=[pscustomobject]@{commit=$staleCommit;planHash=$stalePlan.planHash}
        pr=[pscustomobject]@{status='open';repository='example/pr-pilot';branch=$staleBranch;base='develop';commit=$staleCommit;number=17;url='https://github.com/example/pr-pilot/pull/17'}
        integration=$null;production=$null;createdAt=(Get-FactoryUtcTimestamp);updatedAt=(Get-FactoryUtcTimestamp)
    }
    $mutex = Enter-FactoryMutex $context.projectKey
    try { $state = Read-FactoryJson $context.statePath; $state.tasks = @($state.tasks) + @($staleTask); Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }
    $stalePull = [pscustomobject]@{
        number=17;html_url='https://github.com/example/pr-pilot/pull/17';state='open';merged=$false
        merge_commit_sha=$null;mergeable=$true;mergeable_state='clean';draft=$false
        head=[pscustomobject]@{sha=$staleCommit;ref=$staleBranch;repo=[pscustomobject]@{full_name='example/pr-pilot'}}
        base=[pscustomobject]@{ref='develop';repo=[pscustomobject]@{full_name='example/pr-pilot'}}
    }
    [IO.File]::WriteAllText($env:FACTORY_TEST_PR_GH_STATE, ($stalePull | ConvertTo-Json -Compress -Depth 12), (New-Object Text.UTF8Encoding($false)))
    $staleRun = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
        (Join-Path $PluginRoot 'scripts/integrate-pr-task.ps1'), '-Repository', $repository, '-TaskId', $staleTaskId)
    Assert-PrPilot ($staleRun.exitCode -eq 0 -and ($staleRun.stdout | ConvertFrom-Json -DateKind String).status -eq 'pr-stale') "Stale production base did not stop development merge: $($staleRun.output)"
    $heldTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $staleTaskId
    Assert-PrPilot ($heldTask.status -eq 'held' -and $null -eq $heldTask.approval -and
        (Invoke-PrPilotGit $remote @('rev-parse', 'refs/heads/develop')) -eq $staleDevelopmentBase) 'Stale production base published development or retained approval.'
    Write-Output 'PR opening, approval, CI wait, develop and master merge readback, and cleanup passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
    $env:PATH = $previousPath
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $previousClaudeCommand
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $previousSessionRegistry
    $env:GIT_TRACE2_EVENT = $previousGitTrace
    $env:FACTORY_TEST_PR_GH_STATE = $previousState
    $env:FACTORY_TEST_PR_GH_RESPONSE = $previousResponse
    $env:FACTORY_TEST_PR_GH_FIRST_LIST_RESPONSE = $previousFirstListResponse
    $env:FACTORY_TEST_PR_GH_COUNT = $previousCount
    $env:FACTORY_TEST_PR_PROMOTION_RESPONSE = $previousPromotionResponse
    $env:FACTORY_TEST_PR_PROMOTION_STATE = $previousPromotionState
    $env:FACTORY_TEST_PR_GH_MERGED_RESPONSE = $previousMergedResponse
    $env:FACTORY_TEST_PR_CHECK_RUNS = $previousCheckRuns
    $env:FACTORY_TEST_PR_STATUSES = $previousStatuses
    $env:FACTORY_TEST_PR_STATUSES_SHA = $previousStatusesSha
    $env:FACTORY_TEST_PR_CHECKS = $previousPrChecks
    $env:FACTORY_TEST_PR_CHECK_COUNT = $previousCheckCount
    $env:FACTORY_TEST_PR_PEER_CHECKS = $previousPeerChecks
    $env:FACTORY_TEST_PR_PEER_RESPONSE = $previousPeerResponse
    $env:FACTORY_TEST_PR_PEER_MERGED_RESPONSE = $previousPeerMergedResponse
    $env:FACTORY_TEST_PR_PEER_STATE = $previousPeerState
    $env:FACTORY_TEST_PR_MASTER_BASE = $previousMasterBase
    $env:FACTORY_TEST_PR_MASTER_HEAD = $previousMasterHead
    $env:FACTORY_TEST_PR_MASTER_BASE_STATUSES = $previousMasterBaseStatuses
    $env:FACTORY_TEST_PR_MASTER_HEAD_STATUSES = $previousMasterHeadStatuses
    $env:FACTORY_TEST_PR_MASTER_BASE_WORKFLOWS = $previousMasterBaseWorkflows
    $env:FACTORY_TEST_PR_MASTER_HEAD_WORKFLOWS = $previousMasterHeadWorkflows
    $env:FACTORY_TEST_PR_MERGE_REPOSITORY = $previousMergeRepository
    $env:FACTORY_TEST_PR_MERGE_REMOTE = $previousMergeRemote
    $env:FACTORY_TEST_PR_MERGE_COMMIT = $previousMergeCommit
    $env:FACTORY_TEST_PR_HEAD = $previousHead
    $env:FACTORY_TEST_PR_REAL_GIT = $previousRealGit
    $env:FACTORY_TEST_PR_BARE_REMOTE = $previousBareRemote
    $resolvedFixture = [IO.Path]::GetFullPath($fixture)
    $resolvedTemp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $resolvedFixture.StartsWith($resolvedTemp + 'factory-pr-pilot-', [StringComparison]::OrdinalIgnoreCase)) {
        throw "Unsafe fixture cleanup path: $resolvedFixture"
    }
    if (Test-Path -LiteralPath $resolvedFixture) { Remove-Item -LiteralPath $resolvedFixture -Recurse -Force }
}
