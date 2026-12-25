#requires -Version 7.6
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][string]$TaskId,
    # The scheduler sets this to wait between pushes that timed out.
    [ValidateRange(0, 1)][int]$Automatic = 0
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
. (Join-Path $PSScriptRoot 'test-evidence.ps1')
. (Join-Path $PSScriptRoot 'pr-description.ps1')

function Invoke-TaskPrGit {
    param([string]$Directory, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess -Command git -Arguments (@('-C', $Directory) + $Arguments) -TimeoutSeconds 30 -KillProcessTreeOnTimeout
    if ($run.exitCode -ne 0) { throw "Git failed: $($run.output)" }
    return ([string]$run.stdout).Trim()
}

function Invoke-TaskPrPush {
    # Returns false when the deadline passed. The remote can have accepted the
    # commit by then, so the caller reads the ref before it reports a failure.
    param([string]$Directory, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess -Command git -Arguments (@('-C', $Directory, 'push') + $Arguments) `
        -TimeoutSeconds $pushTimeoutSeconds -KillProcessTreeOnTimeout -ReturnOnTimeout
    if ($run.timedOut) { return $false }
    if ($run.exitCode -ne 0) {
        $detail = if ($run.output) { $run.output } else { 'Git returned no diagnostic output.' }
        $capture = if ($run.outputCaptureIncomplete) { ' (output is incomplete because a child process kept it open)' }
        throw "Git push failed with code $($run.exitCode)${capture}: $detail"
    }
    return $true
}

function Get-TaskPrRemoteSha {
    param([string]$Directory, [string]$Remote, [string]$Branch)
    $line = Invoke-TaskPrGit -Directory $Directory -Arguments @('ls-remote', '--heads', $Remote, "refs/heads/$Branch")
    if (-not $line) { return '' }
    if ($line -notmatch '^([a-f0-9]{40})\s+refs/heads/.+$') { throw "Unexpected remote ref for '$Branch'." }
    return [string]$Matches[1]
}

function Get-TaskPrPulls {
    param([string]$RepositoryRoot, [string]$Slug, [string]$Owner, [string]$Branch)
    $head = [Uri]::EscapeDataString("${Owner}:$Branch")
    $endpoint = "repos/$Slug/pulls?state=open&head=$head&per_page=100"
    $run = Invoke-FactoryNativeProcess -Command gh -Arguments @('api', '--hostname', 'github.com', '--method', 'GET', $endpoint) `
        -WorkingDirectory $RepositoryRoot -TimeoutSeconds 30
    if ($run.exitCode -ne 0) { throw "GitHub PR lookup failed: $($run.output)" }
    $pulls = @($run.stdout | ConvertFrom-Json -DateKind String)
    return @($pulls)
}

function Send-TaskPrRequest {
    param([string]$RepositoryRoot, [string]$Method, [string]$Endpoint, $Payload)
    # A JSON file keeps line breaks and Unicode intact and has no command-line length limit.
    $path = Join-Path ([string]$context.sessionsPath) ("pr-request-" + [Guid]::NewGuid().ToString('N') + '.json')
    try {
        [IO.File]::WriteAllText($path, ($Payload | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        return Invoke-FactoryNativeProcess -Command gh -Arguments @('api', '--hostname', 'github.com', '--method', $Method, $Endpoint, '--input', $path) `
            -WorkingDirectory $RepositoryRoot -TimeoutSeconds 30
    } finally { [IO.File]::Delete($path) }
}

function Test-TaskPrMayCloseIssue {
    param($Config, [string]$RepositoryRoot, [string]$Slug, [string]$Base)
    # GitHub closes an issue only from the default branch. Without the opt-in, or
    # without a clear answer from GitHub, the PR gets a plain link.
    $allowed = Get-FactoryNestedValue (Get-FactoryNestedValue $Config 'publication') 'closeIssueOnMerge' $false
    if ($allowed -isnot [bool] -or -not $allowed) { return $false }
    try {
        $run = Invoke-FactoryNativeProcess -Command gh -Arguments @('api', '--hostname', 'github.com', '--method', 'GET', "repos/$Slug") `
            -WorkingDirectory $RepositoryRoot -TimeoutSeconds 30
        if ($run.exitCode -ne 0) { return $false }
        $repository = $run.stdout | ConvertFrom-Json -DateKind String
        return [string]$repository.full_name -eq $Slug -and [string]$repository.default_branch -ceq $Base
    } catch { return $false }
}

function Update-TaskPrDescription {
    param([string]$RepositoryRoot, [string]$Slug, [int]$Number, [string]$Body)
    # Read immediately before writing. GitHub has no conditional update.
    $endpoint = "repos/$Slug/pulls/$Number"
    $run = Invoke-FactoryNativeProcess -Command gh -Arguments @('api', '--hostname', 'github.com', '--method', 'GET', $endpoint) `
        -WorkingDirectory $RepositoryRoot -TimeoutSeconds 30
    if ($run.exitCode -ne 0) { throw "GitHub PR description read failed: $($run.output)" }
    $published = [string](Get-FactoryNestedValue ($run.stdout | ConvertFrom-Json -DateKind String) 'body')
    if (-not (Test-FactoryPrDescriptionUnedited $published $TaskId)) { return 'edited' }
    if ((Get-FactoryPrBodyHash $published) -ceq (Get-FactoryPrBodyHash $Body)) { return 'current' }
    $run = Send-TaskPrRequest $RepositoryRoot PATCH $endpoint ([ordered]@{ body = $Body })
    if ($run.exitCode -ne 0) { throw "GitHub PR description update failed: $($run.output)" }
    return 'current'
}

function Assert-TaskPrIdentity {
    param($Task, [string]$Commit, [string]$Branch, [string]$Base)
    if ([string]$Task.status -ne 'awaiting-review') { throw "Task '$TaskId' is '$($Task.status)', not awaiting review." }
    if ([string]$Task.commit -cne $Commit -or [string]$Task.branch -cne $Branch) {
        throw "Task '$TaskId' commit or branch changed while preparing its PR."
    }
    $result = Get-FactoryNestedValue $Task 'workerResult'
    $review = Get-FactoryNestedValue $Task 'review'
    $plan = Get-FactoryNestedValue $review 'integrationPlan'
    $delivery = Get-FactoryPublicationMode -Config $null -Task $Task
    $expectedVersion = if ($delivery -eq 'pr-only') { 3 } else { 2 }
    if ($delivery -notin @('pr','pr-only') -or (Get-FactoryNestedValue $plan 'publicationMode') -cne $delivery -or
        [int](Get-FactoryNestedValue $plan 'version' 0) -ne $expectedVersion) {
        throw "Task '$TaskId' is not pinned to PR publication."
    }
    $null = Assert-FactoryIntegrationPlan -Plan $plan -TaskId $TaskId -Commit $Commit
    if ([string](Get-FactoryNestedValue $result 'commit') -cne $Commit -or
        [string](Get-FactoryNestedValue $review 'verdict') -ne 'approved' -or
        [string](Get-FactoryNestedValue $review 'commit') -cne $Commit -or
        [string](Get-FactoryNestedValue $plan 'developmentBranch') -cne $Base -or
        (Test-FactoryTaskRequiresFreshReview -Task $Task)) {
        throw "Task '$TaskId' needs a current approved review for its exact worker commit before opening a PR."
    }
    if ($null -ne (Get-FactoryNestedValue $Task 'approval')) {
        throw "Task '$TaskId' is already approved for direct publication."
    }
    if (Test-FactoryTaskHasActiveSession -Task $Task) { throw "Task '$TaskId' worker session is still active." }
}

function Update-TaskPrClaim {
    # Renew the claim around a long push. A push that takes the full deadline
    # would otherwise leave too little time before other openers may recover it.
    param($Context, [string]$ClaimedAt, [string]$Commit, [string]$Branch, [string]$Base)
    $mutex = Enter-FactoryMutex -ProjectKey $Context.projectKey
    try {
        $state = Read-FactoryJson -Path ([string]$Context.statePath)
        $task = Get-FactoryTask -State $state -TaskId $TaskId
        Assert-TaskPrIdentity -Task $task -Commit $Commit -Branch $Branch -Base $Base
        $claim = Get-FactoryNestedValue $task 'pr'
        if (-not (Test-TaskPrClaim -Claim $claim -ClaimedAt $ClaimedAt -Commit $Commit)) {
            throw "Another process took over opening the PR for task '$TaskId'."
        }
        $now = Get-FactoryUtcTimestamp
        Set-FactoryProperty -Target $claim -Name 'claimedAt' -Value $now
        Set-FactoryProperty -Target $task -Name 'updatedAt' -Value $now
        Write-FactoryJsonAtomic -Path ([string]$Context.statePath) -Value $state
        return $now
    } finally { Exit-FactoryMutex -Mutex $mutex }
}

function Test-TaskPrClaim {
    param($Claim, [string]$ClaimedAt, [string]$Commit)
    return $null -ne $Claim -and [string]$Claim.status -eq 'opening' -and
        [string]$Claim.commit -ceq $Commit -and [string]$Claim.claimedAt -ceq $ClaimedAt
}

function Test-TaskPrPushDeferred {
    param($Claim, [string]$Commit)
    if ([string](Get-FactoryNestedValue $Claim 'status') -ne 'opening' -or
        [string](Get-FactoryNestedValue $Claim 'commit') -cne $Commit -or
        -not [string](Get-FactoryNestedValue $Claim 'error')) { return $false }
    $retryAfter = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $Claim 'retryAfter')
    return $retryAfter.success -and $retryAfter.value -gt [DateTime]::UtcNow
}

# Large packs and pre-push hooks need more time than reads and API requests.
$pushTimeoutSeconds = 300
$testPushTimeout = 0
if ([int]::TryParse([string]$env:CLAUDE_FACTORY_TEST_PR_PUSH_TIMEOUT_SECONDS, [ref]$testPushTimeout) -and
    $testPushTimeout -gt 0 -and $testPushTimeout -lt $pushTimeoutSeconds) { $pushTimeoutSeconds = $testPushTimeout }

$context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository -Initialize) |
    ConvertFrom-Json -DateKind String
$config = Read-FactoryJson -Path ([string]$context.configPath)
$repositoryRoot = [string]$context.repositoryRoot
$state = Read-FactoryJson -Path ([string]$context.statePath)
$task = Get-FactoryTask -State $state -TaskId $TaskId
$commit = [string]$task.commit
$branch = [string]$task.branch
$base = [string]$config.developmentBranch
$remote = if ([string]$config.remote) { [string]$config.remote } else { 'origin' }
if ($branch -notlike 'factory-worker/*' -or -not $base) {
    throw "Task '$TaskId' has no safe factory worker branch or configured development branch."
}
if ((Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $repositoryRoot, 'check-ref-format', '--branch', $branch)).exitCode -ne 0) {
    throw "Task '$TaskId' has an invalid worker branch."
}
if ($commit -notmatch '^[a-f0-9]{40}$') { throw "Task '$TaskId' has no full worker commit SHA." }
Assert-TaskPrIdentity -Task $task -Commit $commit -Branch $branch -Base $base
$worktree = [string]$task.worktree
if (-not $worktree -or -not (Test-Path -LiteralPath $worktree -PathType Container) -or
    -not (Test-FactoryPathInsideRoot -Path $worktree -Root ([string]$context.worktreeRoot))) {
    throw "Task '$TaskId' has no safe retained worker worktree."
}
if ((Invoke-TaskPrGit $worktree @('rev-parse', 'HEAD')) -cne $commit -or
    (Invoke-TaskPrGit $worktree @('branch', '--show-current')) -cne $branch -or
    (Invoke-TaskPrGit $worktree @('status', '--porcelain'))) {
    throw "Task '$TaskId' worker worktree no longer matches its clean reviewed commit and branch."
}
$reviewPlan = Get-FactoryNestedValue (Get-FactoryNestedValue $task 'review') 'integrationPlan'
if ([string](Get-FactoryNestedValue $reviewPlan 'remote') -cne $remote) { throw 'Reviewed remote differs from current configuration.' }
$remoteBase = Get-TaskPrRemoteSha -Directory $repositoryRoot -Remote $remote -Branch $base
if ($remoteBase -cne [string](Get-FactoryNestedValue $reviewPlan 'developmentBase')) {
    throw "Development branch moved after review. Run factory sync $TaskId and review again."
}
$remoteUrl = Invoke-TaskPrGit -Directory $repositoryRoot -Arguments @('remote', 'get-url', '--push', $remote)
if ($remoteUrl -notmatch '^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?$') {
    throw "PR pilot requires a GitHub publication remote; '$remote' is not one."
}
$slug = [string]$Matches[1]
$owner = ($slug -split '/')[0]
$fetchUrl = Invoke-TaskPrGit -Directory $repositoryRoot -Arguments @('remote', 'get-url', $remote)
# A separate fetch URL can lag behind the repository that receives the push.
$refSource = if ($fetchUrl -ceq $remoteUrl) { $remote } else { $remoteUrl }
$existing = Get-FactoryNestedValue $task 'pr'
if ($null -ne $existing -and ([string]$existing.branch -cne $branch -or
    [string]$existing.base -cne $base -or [string]$existing.repository -cne $slug)) {
    throw "Task '$TaskId' has a PR record for another commit or branch. Inspect it before retrying."
}
# A push that keeps timing out must not occupy every scheduler tick. A branch
# that reached the reviewed commit in the meantime needs no push.
if ($Automatic -and (Test-TaskPrPushDeferred $existing $commit) -and
    (Get-TaskPrRemoteSha -Directory $repositoryRoot -Remote $refSource -Branch $branch) -cne $commit) {
    [ordered]@{
        taskId = $TaskId; status = 'deferred'; message = 'PR push waits for its retry time.'
        repository = $slug; branch = $branch; base = $base; commit = $commit; retryAfter = [string]$existing.retryAfter
    } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 8
    return
}

# Claim the task before any remote write. A rework updates the same worker PR.
$mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
try {
    $state = Read-FactoryJson -Path ([string]$context.statePath)
    $task = Get-FactoryTask -State $state -TaskId $TaskId
    Assert-TaskPrIdentity -Task $task -Commit $commit -Branch $branch -Base $base
    $current = Get-FactoryNestedValue $task 'pr'
    if ($null -ne $current -and ([string]$current.branch -cne $branch -or
        [string]$current.base -cne $base -or [string]$current.repository -cne $slug)) {
        throw "Task '$TaskId' PR identity changed."
    }
    # A recent error-free claim belongs to another opener. Failed or expired
    # claims can be recovered without competing with that actor's remote write.
    $claimTime = [DateTimeOffset]::MinValue
    if ($null -ne $current -and [string]$current.status -eq 'opening' -and
        [string]$current.commit -ceq $commit -and -not [string]$current.error -and
        [DateTimeOffset]::TryParse([string]$current.claimedAt, [ref]$claimTime) -and
        $claimTime -gt [DateTimeOffset]::UtcNow.AddMinutes(-10)) {
        [ordered]@{
            taskId = $TaskId; status = 'opening'; message = 'PR already being opened.'
            repository = $slug; branch = $branch; base = $base; commit = $commit
        } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 8
        return
    }
    $claimedAt = Get-FactoryUtcTimestamp
    $existing = $current
    $recordedNumber = [int](Get-FactoryNestedValue $existing 'number' 0)
    $recoveringClaim = [string](Get-FactoryNestedValue $existing 'status') -eq 'opening'
    $previousCommit = if ($recoveringClaim) {
        [string](Get-FactoryNestedValue $existing 'previousCommit')
    } else { [string](Get-FactoryNestedValue $existing 'commit') }
    $retrySource = if ($recoveringClaim -and [string]$existing.commit -ceq $commit) { $existing } else { $null }
    Set-FactoryProperty -Target $task -Name 'pr' -Value ([pscustomobject]@{
        status = 'opening'; repository = $slug; branch = $branch; base = $base; commit = $commit
        previousCommit = if ($recoveringClaim) {
            [string](Get-FactoryNestedValue $existing 'previousCommit' (Get-FactoryNestedValue $existing 'commit'))
        } else { $previousCommit }
        number = if ($null -ne $current) { Get-FactoryNestedValue $current 'number' } else { $null }
        url = if ($null -ne $current) { Get-FactoryNestedValue $current 'url' } else { $null }
        claimedAt = $claimedAt; error = ''
        retryAfter = [string](Get-FactoryNestedValue $retrySource 'retryAfter')
        retryDelaySeconds = [int](Get-FactoryNestedValue $retrySource 'retryDelaySeconds' 0)
    })
    Set-FactoryProperty -Target $task -Name 'updatedAt' -Value (Get-FactoryUtcTimestamp)
    Write-FactoryJsonAtomic -Path ([string]$context.statePath) -Value $state
} finally { Exit-FactoryMutex -Mutex $mutex }

$pushStarted = $false
$retryAfter = ''
$retryDelaySeconds = 0
try {
    # Build the text first: a problem here must not leave a pushed branch behind.
    $description = New-FactoryPrDescription $task $slug $repositoryRoot (Test-TaskPrMayCloseIssue $config $repositoryRoot $slug $base)
    $descriptionState = ''
    $pushArguments = $null
    $publishedHead = Get-TaskPrRemoteSha -Directory $repositoryRoot -Remote $refSource -Branch $branch
    if ($publishedHead -cne $commit) {
        if ($publishedHead -and ($recordedNumber -lt 1 -or $publishedHead -cne $previousCommit)) {
            throw "Remote worker branch '$branch' is '$publishedHead', not the recorded PR head; refusing to overwrite it."
        }
        if (-not $publishedHead -and $recordedNumber -gt 0) {
            throw "Recorded PR #$($existing.number) has no remote worker branch; refusing to recreate it."
        }
        if ($refSource -cne $remote) {
            $fetchedHead = Get-TaskPrRemoteSha -Directory $repositoryRoot -Remote $remote -Branch $branch
            if ($fetchedHead -cnotin @($commit, $publishedHead)) {
                throw "Worker branch '$branch' is '$publishedHead' at the push URL but '$fetchedHead' at the fetch URL; refusing to overwrite it."
            }
        }
    }
    if ($publishedHead -and $publishedHead -cne $commit) {
        $priorPulls = @(Get-TaskPrPulls -RepositoryRoot $repositoryRoot -Slug $slug -Owner $owner -Branch $branch)
        if ($priorPulls.Count -ne 1 -or [int]$priorPulls[0].number -ne $recordedNumber -or
            [string]$priorPulls[0].head.sha -cne $publishedHead -or [string]$priorPulls[0].base.ref -cne $base) {
            throw "Recorded PR #$($existing.number) is no longer open at '$publishedHead'; refusing to rewrite its branch."
        }
        $fastForward = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $worktree, 'merge-base', '--is-ancestor', $publishedHead, $commit) -TimeoutSeconds 20
        if ($fastForward.exitCode -eq 0) {
            $pushArguments = @($remote, "${commit}:refs/heads/$branch")
        } elseif ($fastForward.exitCode -eq 1) {
            $pushArguments = @("--force-with-lease=refs/heads/${branch}:$publishedHead", $remote, "${commit}:refs/heads/$branch")
        } else {
            throw "Could not verify whether PR #$($existing.number) can be updated by fast-forward."
        }
    }
    if (-not $publishedHead) {
        $pushArguments = @($remote, "${commit}:refs/heads/$branch")
    }
    $pushed = $true
    if ($pushArguments) {
        $claimedAt = Update-TaskPrClaim $context $claimedAt $commit $branch $base
        $pushStarted = $true
        $pushed = Invoke-TaskPrPush -Directory $worktree -Arguments $pushArguments
    }
    # Wait 5, 10, 20, 40 and then 60 minutes between pushes that time out.
    $nextDelaySeconds = [Math]::Min(3600, [Math]::Max(300, 2 * [int](Get-FactoryNestedValue $retrySource 'retryDelaySeconds' 0)))
    $nextRetry = [DateTime]::UtcNow.AddSeconds($nextDelaySeconds).ToString('o')
    $retryText = "Factory will check it again, and will not repeat the push before $nextRetry; to retry now, run 'factory pr $TaskId'."
    try { $observedHead = Get-TaskPrRemoteSha -Directory $repositoryRoot -Remote $refSource -Branch $branch }
    catch {
        if ($pushed) { throw }
        $retryAfter = $nextRetry
        $retryDelaySeconds = $nextDelaySeconds
        throw "PR push timed out after $pushTimeoutSeconds seconds and worker branch '$branch' could not be read. $retryText $($_.Exception.Message)"
    }
    if ($observedHead -cne $commit) {
        if ($pushed) { throw "Remote worker branch '$branch' did not read back at reviewed commit '$commit'." }
        $found = if ($observedHead) { "is at '$observedHead'" } else { 'is missing' }
        if ($observedHead -ceq $publishedHead) {
            $retryAfter = $nextRetry
            $retryDelaySeconds = $nextDelaySeconds
            throw "PR push timed out after $pushTimeoutSeconds seconds; remote worker branch '$branch' $found, unchanged by this push. $retryText"
        }
        throw "PR push timed out after $pushTimeoutSeconds seconds; remote worker branch '$branch' $found, not at reviewed commit '$commit'. Factory will not overwrite it. Inspect the branch before retrying."
    }
    # The review or the claim can change during the push.
    if ($pushArguments) { $claimedAt = Update-TaskPrClaim $context $claimedAt $commit $branch $base }

    $pulls = @(Get-TaskPrPulls -RepositoryRoot $repositoryRoot -Slug $slug -Owner $owner -Branch $branch)
    if ($pulls.Count -gt 1) { throw "More than one open PR uses worker branch '$branch'." }
    if ($pulls.Count -eq 0) {
        if ($recordedNumber -gt 0) {
            throw "Recorded PR #$($existing.number) is no longer open; refusing to create a replacement."
        }
        $create = Send-TaskPrRequest $repositoryRoot POST "repos/$slug/pulls" ([ordered]@{
            title = $description.title; head = $branch; base = $base; body = $description.body
        })
        if ($create.exitCode -ne 0) { throw "GitHub PR creation failed: $($create.output)" }
        $descriptionState = 'current'
        $pulls = @(Get-TaskPrPulls -RepositoryRoot $repositoryRoot -Slug $slug -Owner $owner -Branch $branch)
    }
    # The Git ref can be current before the pulls listing reflects the push.
    $retryDelays = @(250, 500, 1000)
    for ($retry = 0; ; $retry++) {
        if ($pulls.Count -ne 1) { throw "GitHub did not return exactly one open PR for '$branch'." }
        $pull = $pulls[0]
        $matchesIdentity = [string]$pull.head.repo.full_name -ceq $slug -and
            [string]$pull.base.ref -ceq $base -and [string]$pull.base.repo.full_name -ceq $slug -and
            [string]$pull.state -eq 'open' -and [int]$pull.number -gt 0 -and
            [string]$pull.html_url -ceq "https://github.com/$slug/pull/$($pull.number)" -and
            ($retry -eq 0 -or [int]$pull.number -eq $recordedNumber)
        if ($matchesIdentity -and [string]$pull.head.sha -ceq $commit) { break }
        if (-not $matchesIdentity -or [int]$pull.number -ne $recordedNumber -or
            -not $previousCommit -or [string]$pull.head.sha -cne $previousCommit -or $retry -ge $retryDelays.Count) {
            throw "Existing PR does not match the exact worker commit, repository and development base."
        }
        Start-Sleep -Milliseconds $retryDelays[$retry]
        $pulls = @(Get-TaskPrPulls -RepositoryRoot $repositoryRoot -Slug $slug -Owner $owner -Branch $branch)
    }
    if ($retry -gt 0 -and (Get-TaskPrRemoteSha -Directory $repositoryRoot -Remote $refSource -Branch $branch) -cne $commit) {
        throw "Remote worker branch '$branch' did not read back at reviewed commit '$commit'."
    }
    if (-not $descriptionState) { $descriptionState = Update-TaskPrDescription $repositoryRoot $slug ([int]$pull.number) $description.body }

    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson -Path ([string]$context.statePath)
        $task = Get-FactoryTask -State $state -TaskId $TaskId
        Assert-TaskPrIdentity -Task $task -Commit $commit -Branch $branch -Base $base
        $claim = Get-FactoryNestedValue $task 'pr'
        if (-not (Test-TaskPrClaim -Claim $claim -ClaimedAt $claimedAt -Commit $commit) -or [string]$claim.repository -cne $slug) {
            throw "Task '$TaskId' PR claim changed after GitHub creation."
        }
        Set-FactoryProperty -Target $task -Name 'pr' -Value ([pscustomobject]@{
            status = 'open'; repository = $slug; branch = $branch; base = $base; commit = $commit
            number = [int]$pull.number; url = [string]$pull.html_url
            claimedAt = [string]$claim.claimedAt; openedAt = Get-FactoryUtcTimestamp; error = ''
            description = $descriptionState; template = $description.template
        })
        if ((Get-FactoryPublicationMode $null $task) -eq 'pr-only') { $task.status = 'pr-checks' }
        Set-FactoryProperty -Target $task -Name 'updatedAt' -Value (Get-FactoryUtcTimestamp)
        Write-FactoryJsonAtomic -Path ([string]$context.statePath) -Value $state
    } finally { Exit-FactoryMutex -Mutex $mutex }
    [ordered]@{
        taskId = $TaskId; status = 'open'; number = [int]$pull.number; url = [string]$pull.html_url
        repository = $slug; branch = $branch; base = $base; commit = $commit
        description = $descriptionState; template = $description.template
    } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 8
} catch {
    # Hook output can be long. Keep its start and end in state and in the result.
    $errorText = Get-FactoryBoundedAttentionReason (Remove-FactoryAnsiSequences $_.Exception.Message)
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson -Path ([string]$context.statePath)
        $task = Get-FactoryTask -State $state -TaskId $TaskId
        $claim = Get-FactoryNestedValue $task 'pr'
        # An error releases the claim, so record it only on this process's own claim.
        if (Test-TaskPrClaim -Claim $claim -ClaimedAt $claimedAt -Commit $commit) {
            Set-FactoryProperty -Target $claim -Name 'error' -Value $errorText
            # An attempt without a push keeps the retry time of the last timeout.
            if ($pushStarted) {
                Set-FactoryProperty -Target $claim -Name 'retryAfter' -Value $retryAfter
                Set-FactoryProperty -Target $claim -Name 'retryDelaySeconds' -Value $retryDelaySeconds
            }
            Set-FactoryProperty -Target $task -Name 'updatedAt' -Value (Get-FactoryUtcTimestamp)
            Write-FactoryJsonAtomic -Path ([string]$context.statePath) -Value $state
        }
    } finally { Exit-FactoryMutex -Mutex $mutex }
    throw $errorText
}
