#requires -Version 7.6
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][string]$TaskId
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')

function Invoke-TaskPrGit {
    param([string]$Directory, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess -Command git -Arguments (@('-C', $Directory) + $Arguments) -TimeoutSeconds 30
    if ($run.exitCode -ne 0) { throw "Git failed: $($run.output)" }
    return ([string]$run.stdout).Trim()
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
$existing = Get-FactoryNestedValue $task 'pr'
if ($null -ne $existing -and ([string]$existing.branch -cne $branch -or
    [string]$existing.base -cne $base -or [string]$existing.repository -cne $slug)) {
    throw "Task '$TaskId' has a PR record for another commit or branch. Inspect it before retrying."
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
    Set-FactoryProperty -Target $task -Name 'pr' -Value ([pscustomobject]@{
        status = 'opening'; repository = $slug; branch = $branch; base = $base; commit = $commit
        previousCommit = if ($recoveringClaim) {
            [string](Get-FactoryNestedValue $existing 'previousCommit' (Get-FactoryNestedValue $existing 'commit'))
        } else { $previousCommit }
        number = if ($null -ne $current) { Get-FactoryNestedValue $current 'number' } else { $null }
        url = if ($null -ne $current) { Get-FactoryNestedValue $current 'url' } else { $null }
        claimedAt = $claimedAt; error = ''
    })
    Set-FactoryProperty -Target $task -Name 'updatedAt' -Value (Get-FactoryUtcTimestamp)
    Write-FactoryJsonAtomic -Path ([string]$context.statePath) -Value $state
} finally { Exit-FactoryMutex -Mutex $mutex }

try {
    $publishedHead = Get-TaskPrRemoteSha -Directory $repositoryRoot -Remote $remote -Branch $branch
    if ($publishedHead -and $publishedHead -cne $commit) {
        if ($recordedNumber -lt 1 -or $publishedHead -cne $previousCommit) {
            throw "Remote worker branch '$branch' is '$publishedHead', not the recorded PR head; refusing to overwrite it."
        }
        $priorPulls = @(Get-TaskPrPulls -RepositoryRoot $repositoryRoot -Slug $slug -Owner $owner -Branch $branch)
        if ($priorPulls.Count -ne 1 -or [int]$priorPulls[0].number -ne $recordedNumber -or
            [string]$priorPulls[0].head.sha -cne $publishedHead -or [string]$priorPulls[0].base.ref -cne $base) {
            throw "Recorded PR #$($existing.number) is no longer open at '$publishedHead'; refusing to rewrite its branch."
        }
        $fastForward = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $worktree, 'merge-base', '--is-ancestor', $publishedHead, $commit) -TimeoutSeconds 20
        if ($fastForward.exitCode -eq 0) {
            $null = Invoke-TaskPrGit -Directory $worktree -Arguments @('push', $remote, "${commit}:refs/heads/$branch")
        } elseif ($fastForward.exitCode -eq 1) {
            $null = Invoke-TaskPrGit -Directory $worktree -Arguments @('push', "--force-with-lease=refs/heads/${branch}:$publishedHead", $remote, "${commit}:refs/heads/$branch")
        } else {
            throw "Could not verify whether PR #$($existing.number) can be updated by fast-forward."
        }
    }
    if (-not $publishedHead) {
        if ($recordedNumber -gt 0) {
            throw "Recorded PR #$($existing.number) has no remote worker branch; refusing to recreate it."
        }
        $null = Invoke-TaskPrGit -Directory $worktree -Arguments @('push', $remote, "${commit}:refs/heads/$branch")
    }
    if ((Get-TaskPrRemoteSha -Directory $repositoryRoot -Remote $remote -Branch $branch) -cne $commit) {
        throw "Remote worker branch '$branch' did not read back at reviewed commit '$commit'."
    }

    $pulls = @(Get-TaskPrPulls -RepositoryRoot $repositoryRoot -Slug $slug -Owner $owner -Branch $branch)
    if ($pulls.Count -gt 1) { throw "More than one open PR uses worker branch '$branch'." }
    if ($pulls.Count -eq 0) {
        if ($recordedNumber -gt 0) {
            throw "Recorded PR #$($existing.number) is no longer open; refusing to create a replacement."
        }
        $title = if ([string]$task.title) { [string]$task.title } else { "Factory task $TaskId" }
        $body = "Factory task: $TaskId`nWorker commit: $commit`nSource: $([string](Get-FactoryNestedValue $task 'url' ''))"
        $create = Invoke-FactoryNativeProcess -Command gh -Arguments @(
            'api', '--hostname', 'github.com', '--method', 'POST', "repos/$slug/pulls",
            '-f', "title=$title", '-f', "head=$branch", '-f', "base=$base", '-f', "body=$body"
        ) -WorkingDirectory $repositoryRoot -TimeoutSeconds 30
        if ($create.exitCode -ne 0) { throw "GitHub PR creation failed: $($create.output)" }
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
    if ($retry -gt 0 -and (Get-TaskPrRemoteSha -Directory $repositoryRoot -Remote $remote -Branch $branch) -cne $commit) {
        throw "Remote worker branch '$branch' did not read back at reviewed commit '$commit'."
    }

    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson -Path ([string]$context.statePath)
        $task = Get-FactoryTask -State $state -TaskId $TaskId
        Assert-TaskPrIdentity -Task $task -Commit $commit -Branch $branch -Base $base
        $claim = Get-FactoryNestedValue $task 'pr'
        if ($null -eq $claim -or [string]$claim.commit -cne $commit -or [string]$claim.repository -cne $slug) {
            throw "Task '$TaskId' PR claim changed after GitHub creation."
        }
        Set-FactoryProperty -Target $task -Name 'pr' -Value ([pscustomobject]@{
            status = 'open'; repository = $slug; branch = $branch; base = $base; commit = $commit
            number = [int]$pull.number; url = [string]$pull.html_url
            claimedAt = [string]$claim.claimedAt; openedAt = Get-FactoryUtcTimestamp; error = ''
        })
        if ((Get-FactoryPublicationMode $null $task) -eq 'pr-only') { $task.status = 'pr-checks' }
        Set-FactoryProperty -Target $task -Name 'updatedAt' -Value (Get-FactoryUtcTimestamp)
        Write-FactoryJsonAtomic -Path ([string]$context.statePath) -Value $state
    } finally { Exit-FactoryMutex -Mutex $mutex }
    [ordered]@{
        taskId = $TaskId; status = 'open'; number = [int]$pull.number; url = [string]$pull.html_url
        repository = $slug; branch = $branch; base = $base; commit = $commit
    } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 8
} catch {
    $errorText = $_.Exception.Message
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson -Path ([string]$context.statePath)
        $task = Get-FactoryTask -State $state -TaskId $TaskId
        $claim = Get-FactoryNestedValue $task 'pr'
        if ($null -ne $claim -and [string]$claim.status -eq 'opening' -and [string]$claim.commit -ceq $commit) {
            Set-FactoryProperty -Target $claim -Name 'error' -Value $errorText
            Set-FactoryProperty -Target $task -Name 'updatedAt' -Value (Get-FactoryUtcTimestamp)
            Write-FactoryJsonAtomic -Path ([string]$context.statePath) -Value $state
        }
    } finally { Exit-FactoryMutex -Mutex $mutex }
    throw $errorText
}
