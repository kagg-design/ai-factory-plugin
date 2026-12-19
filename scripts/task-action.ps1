#requires -Version 7.6
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][ValidateSet("go", "hold", "reject", "rework", "retry", "release")][string]$Action,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [string]$Instructions = "",
    [ValidateSet("auto", "interactive")][string]$Mode = "auto",
    [switch]$CiFailureRework,
    [switch]$AutoGo,
    [ValidateRange(0, 1)][int]$AutomaticPermissionRecovery = 0,
    [string]$ClaudeCommand = "",
    [string]$CodexCommand = "",
    [string]$GoogleSnapshot = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "factory-common.ps1")
. (Join-Path $PSScriptRoot "codex-runtime.ps1")
if (-not $ClaudeCommand) {
    $ClaudeCommand = if ($env:CLAUDE_FACTORY_CLAUDE_COMMAND) { $env:CLAUDE_FACTORY_CLAUDE_COMMAND } else { "claude" }
}
$context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository -Initialize) |
    ConvertFrom-Json -DateKind String
$config = Read-FactoryJson -Path $context.configPath
$CodexCommand = Resolve-FactoryCodexCommand -Config $config -ExplicitCommand $CodexCommand

function Get-CleanRetainedWorkerHead {
    $worktree = [string]$task.worktree
    $null = Test-FactoryWorkerWorktree $context $TaskId $worktree ([string]$task.branch)
    $status = Invoke-FactoryNativeProcess git @('-C', $worktree, 'status', '--porcelain', '--untracked-files=normal', '--ignore-submodules=none') -TimeoutSeconds 10
    if ($status.exitCode -ne 0 -or $status.stdout) {
        throw "Task '$TaskId' requires a clean retained worker worktree."
    }
    $read = Invoke-FactoryNativeProcess git @('-C', $worktree, 'rev-parse', '--verify', 'HEAD') -TimeoutSeconds 10
    $head = $read.stdout.Trim()
    if ($read.exitCode -ne 0 -or $head -notmatch '^[0-9a-f]{40}$') { throw "Cannot verify worker HEAD for '$TaskId'." }
    # Unreported corrections may extend the validated series, never replace it.
    if ($task.commit -and $head -ne $task.commit) {
        if ($task.commit -notmatch '^[0-9a-f]{40}$') { throw "Invalid retained commit for '$TaskId'." }
        $series = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $head -BaseRef $task.commit
        if ($series.baseCommit -ne $task.commit) { throw "Worker HEAD does not retain commit '$($task.commit)'." }
    }
    return $head
}

function Assert-RetryWorktree {
    param([switch]$AllowCreation)

    $branch = [string](Get-FactoryNestedValue $task 'branch')
    $worktree = [string](Get-FactoryNestedValue $task 'worktree')
    $registered = Test-FactoryWorkerWorktree $context $TaskId $worktree $branch -AllowCreation:$AllowCreation
    if ($registered -or (Test-FactoryWorkerBranchExists $context.repositoryRoot $branch)) {
        $reason = Get-FactoryWorkerHistoryBlock $context $config $TaskId $branch -AllowLocalBase
        if ($reason) {
            # Keep the stopped session, result and pending delivery intact. Fail
            # the command after saving the reason so the CLI won't resume work.
            Set-FactoryProperty $task 'status' 'blocked'
            Set-FactoryProperty $task 'error' $reason
            if ($task.holdReason -eq $machineHoldReason) { Set-FactoryProperty $task 'holdReason' $null }
            Set-FactoryProperty $task 'updatedAt' $now
            Set-FactoryProperty $state 'updatedAt' $now
            Write-FactoryJsonAtomic $context.statePath $state
            throw $reason
        }
    }
}

$mutex = $null
try {
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    $state = Read-FactoryJson -Path $context.statePath
    $task = Get-FactoryTask -State $state -TaskId $TaskId
    if ($GoogleSnapshot) {
        if ($Action -ne 'retry' -and -not ($Action -eq 'go' -and $AutoGo)) { throw 'Unsupported Google action.' }
        . (Join-Path $PSScriptRoot 'google-attention.ps1')
        $requested = if ($Action -eq 'go') { 'auto-go' } else { 'retry' }
        Assert-FactoryGoogleWorkerAction $context $state $task $GoogleSnapshot $requested
    }
    $publicationMode = Get-FactoryPublicationMode -Config $config -Task $task
    if ([string]$task.status -eq "cleaning") {
        throw "Task '$TaskId' cleanup is in progress. Wait for it to finish or resume it with 'factory cleanup $TaskId' if its owner stopped."
    }
    $now = Get-FactoryUtcTimestamp
    $previewCleanup = $null

    switch ($Action) {
        "go" {
            if ($publicationMode -in @('local','pr-only')) { throw "$publicationMode tasks never authorize publication through go." }
            if ($publicationMode -eq 'pr') {
                $pr = Get-FactoryNestedValue $task 'pr'
                if ([string](Get-FactoryNestedValue $pr 'status') -ne 'open' -or [string](Get-FactoryNestedValue $pr 'commit') -cne [string]$task.commit) {
                    throw "Task '$TaskId' is waiting for its current worker PR. After an approved review, run 'factory pr $TaskId' to open or recover it."
                }
            } elseif ($null -ne (Get-FactoryNestedValue $task 'pr')) {
                throw "Task '$TaskId' has a PR record but is pinned to direct publication. Inspect it before go."
            }
            if ([string]$task.status -notin @("awaiting-review", "held")) {
                throw "Task '$TaskId' is '$($task.status)', not awaiting review."
            }
            if (Test-FactoryTaskRequiresFreshReview -Task $task) {
                throw "Task '$TaskId' has a failed publication attempt. Run review again before go."
            }
            if (-not [string]$task.commit -or $null -eq $task.workerResult) {
                throw "Task '$TaskId' has no validated worker commit."
            }
            if ([string]$task.workerResult.commit -ne [string]$task.commit) {
                throw "Validated worker result does not match task commit '$($task.commit)'."
            }
            $review = Get-FactoryNestedValue -Target $task -Name "review"
            if ($publicationMode -eq 'pr' -and [string](Get-FactoryNestedValue $review 'mode') -eq 'operator-direct') {
                throw "Task '$TaskId' PR publication requires a formal review."
            }
            if ($null -eq $review -or [string]$review.verdict -ne "approved") {
                throw "Task '$TaskId' has no approved formal review. Run review first."
            }
            if ([string]$review.commit -ne [string]$task.commit) {
                throw "Formal review does not match task commit '$($task.commit)'. Run review again."
            }
            if ($AutoGo) {
                $autoGoEnabled = [bool](Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $config -Name "orchestrator") -Name "autoGoApprovedReviews" -Default $false)
                if (-not $autoGoEnabled -or (Get-FactoryHumanCallReason -Review $review) -or
                    [string](Get-FactoryNestedValue -Target $review -Name "mode" -Default "ai") -eq "operator-direct") {
                    throw "Automatic go requires the configured auto-go policy and an approved review without My Call."
                }
            }
            $integrationPlan = Get-FactoryNestedValue -Target $review -Name "integrationPlan"
            if ($null -eq $integrationPlan) {
                throw "Task '$TaskId' review has no executable integration plan. Run review again."
            }
            if ([int](Get-FactoryNestedValue $integrationPlan 'version' 1) -eq 3) { throw 'A handoff plan cannot be approved for publication.' }
            $planHash = Assert-FactoryIntegrationPlan `
                -Plan $integrationPlan `
                -TaskId $TaskId `
                -Commit ([string]$task.commit)
            $knownBase = Get-FactoryKnownReviewBase -RepositoryRoot $context.repositoryRoot -Plan $integrationPlan -Task $task
            if ($knownBase.stale) {
                $detail = if ($knownBase.advance) { " $($knownBase.advance.reason)." } else { '' }
                throw "Task '$TaskId' reviewed base $($knownBase.reviewedBase) is behind $($knownBase.ref) at $($knownBase.currentBase).$detail Run sync and review again before go."
            }
            if (-not (Test-Path -LiteralPath ([string]$task.worktree))) {
                throw "Worker worktree is missing: $($task.worktree)"
            }

            $head = (& git -C $task.worktree rev-parse HEAD 2>$null).Trim()
            $dirty = @(& git -C $task.worktree status --porcelain 2>$null)
            if ($head -ne [string]$task.commit) {
                throw "Worker HEAD '$head' differs from reviewed commit '$($task.commit)'. Run review again."
            }
            if ($dirty.Count -gt 0) {
                throw "Worker worktree has uncommitted changes. Finish the worker session before approval."
            }

            $previewRun = Invoke-FactoryNativeProcess -Command "pwsh" -Arguments @(
                "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "factory-preview.ps1"),
                "-Action", "stop", "-Repository", [string]$context.repositoryRoot,
                "-RuntimeHome", [string]$context.runtimeHome, "-TaskId", $TaskId
            )
            if ([int]$previewRun.exitCode -ne 0) {
                throw "Approval could not stop the task browser preview: $($previewRun.output)"
            }
            $previewCleanup = [string]$previewRun.stdout | ConvertFrom-Json -DateKind String

            Set-FactoryProperty -Target $task -Name "approval" -Value ([pscustomobject]@{
                commit = [string]$task.commit
                planHash = $planHash
                approvedAt = $now
                mode = if ([string](Get-FactoryNestedValue -Target $review -Name "mode" -Default "ai") -eq "operator-direct") { "operator-direct" } else { "reviewed" }
                source = if ($AutoGo) { "auto-go" } else { "operator" }
            })
            if ($publicationMode -eq 'direct') { Set-FactoryProperty $task.approval 'reviewHash' (Get-FactoryPublicationReviewHash $task) }
            if (-not $AutoGo) { Set-FactoryProperty -Target $task -Name "mergeGate" -Value $null }
            Set-FactoryProperty -Target $task -Name "status" -Value "approved"
            Set-FactoryProperty -Target $state -Name "active" -Value $true
            Set-FactoryProperty -Target $state -Name "paused" -Value $false
        }
        "hold" {
            $heldFromStatus = [string]$task.status
            if ($heldFromStatus -notin @("queued", "awaiting-review", "approved", "awaiting-input")) {
                throw "Task '$TaskId' cannot be held from status '$($task.status)'."
            }
            Set-FactoryProperty -Target $task -Name "approval" -Value $null
            Set-FactoryProperty -Target $task -Name "status" -Value "held"
            Set-FactoryProperty -Target $task -Name "holdReason" -Value "held by operator"
            Set-FactoryProperty -Target $task -Name "heldFromStatus" -Value $heldFromStatus
        }
        "reject" {
            throw "Use reject-task.ps1. State-only rejection now requires its explicit -Keep switch."
        }
        "rework" {
            if ($publicationMode -eq 'pr' -and [string](Get-FactoryNestedValue (Get-FactoryNestedValue $task 'integration') 'status') -eq 'published') {
                throw "Task '$TaskId' is already merged into development; rework cannot rewrite that publication."
            }
            if ($CiFailureRework) {
                $pr = Get-FactoryNestedValue $task 'pr'
                $review = Get-FactoryNestedValue $task 'review'
                $approval = Get-FactoryNestedValue $task 'approval'
                if ($publicationMode -ne 'pr' -or [string]$task.status -ne 'approved' -or
                    [string](Get-FactoryNestedValue $pr 'status') -ne 'open' -or
                    [string](Get-FactoryNestedValue $pr 'commit') -cne [string]$task.commit -or
                    [string](Get-FactoryNestedValue $review 'verdict') -ne 'approved' -or
                    [string](Get-FactoryNestedValue $review 'commit') -cne [string]$task.commit -or
                    [string](Get-FactoryNestedValue $approval 'commit') -cne [string]$task.commit) {
                    throw "CI failure rework requires an approved task with an open PR for its reviewed commit."
                }
            }
            if (-not [string]$task.worktree -or -not (Test-Path -LiteralPath ([string]$task.worktree) -PathType Container)) {
                throw "Task '$TaskId' has no usable retained worktree."
            }
            $deliveryInstructions = $Instructions.Trim()
            if (-not $deliveryInstructions) {
                $existingReview = Get-FactoryNestedValue -Target $task -Name "review"
                $reviewSummary = [string](Get-FactoryNestedValue -Target $existingReview -Name "summary" -Default "")
                $reviewRisks = @((Get-FactoryNestedValue -Target $existingReview -Name "riskNotes" -Default @()) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
                $deliveryInstructions = @($reviewSummary, @($reviewRisks | ForEach-Object { "- $_" })) | Where-Object { $_ } | ForEach-Object { [string]$_ }
                $deliveryInstructions = ($deliveryInstructions -join [Environment]::NewLine).Trim()
            }
            if (-not $deliveryInstructions) {
                throw "Rework instructions are required when the recorded review contains no findings."
            }
            if (Test-FactoryTaskHasRecordedSession $task) {
                $sessionCleanup = Close-FactoryTaskWorkerSessions -Config $config `
                    -Session $task.backgroundSession `
                    -TaskId $TaskId `
                    -Worktree ([string]$task.worktree) `
                    -ClaudeCommand $ClaudeCommand `
                    -CodexCommand $CodexCommand `
                    -CodexDisposition "archive"
                if (@($sessionCleanup.stopFailures).Count -gt 0) {
                    $blockedIds = @($sessionCleanup.stopFailures | ForEach-Object { [string]$_.id }) -join ", "
                    throw "Failed to stop task session(s) $blockedIds; rework was not queued."
                }
            } else {
                # Release may already have cleared the identity. Never search
                # for sessions to stop by worktree alone in this case.
                if ($task.status -notin @('awaiting-review', 'blocked', 'failed', 'awaiting-input') -or
                    $task.approval -or (Get-FactoryNestedValue $task.integration 'status') -eq 'published' -or
                    (Get-FactoryNestedValue $task 'asanaQuestion') -or (Test-FactoryTaskLauncherActive $task)) {
                    throw "Task '$TaskId' cannot start sessionless rework from '$($task.status)'."
                }
                $null = Get-CleanRetainedWorkerHead
            }
            Set-FactoryProperty -Target $task -Name "approval" -Value $null
            Set-FactoryProperty -Target $task -Name "review" -Value $null
            Set-FactoryProperty -Target $task -Name "backgroundSession" -Value $null
            Set-FactoryProperty -Target $task -Name "agentId" -Value $null
            Set-FactoryProperty -Target $task -Name "status" -Value "queued"
            Set-FactoryProperty -Target $task -Name "reworkRequestedAt" -Value $now
            Set-FactoryProperty -Target $task -Name "reworkCause" -Value $(if ($CiFailureRework) { 'pr-ci-failure' } else { $null })
            Set-FactoryProperty -Target $task -Name "startMode" -Value $Mode
            Set-FactoryProperty -Target $task -Name "pendingInstructions" -Value $deliveryInstructions
            Set-FactoryProperty -Target $task -Name "error" -Value $null
            Set-FactoryProperty -Target $task -Name "holdReason" -Value $null
            Set-FactoryProperty -Target $task -Name "workerEventWarning" -Value $null
            Set-FactoryProperty -Target $state -Name "active" -Value $true
            Set-FactoryProperty -Target $state -Name "paused" -Value $false
            $Instructions = $deliveryInstructions
        }
        "retry" {
            if ($AutomaticPermissionRecovery) {
                $recovery = Get-FactoryNestedValue -Target $task -Name 'permissionPromptRecovery'
                if (-not [bool]$state.active -or [bool]$state.paused -or [string]$task.status -ne 'blocked' -or
                    [string](Get-FactoryNestedValue -Target $recovery -Name 'state' -Default '') -ne 'pending' -or
                    [int](Get-FactoryNestedValue -Target $recovery -Name 'attempts' -Default 0) -ne 0 -or
                    [string](Get-FactoryNestedValue -Target $recovery -Name 'sessionId' -Default '') -ne
                        [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name 'id' -Default '')) {
                    throw "Task '$TaskId' has no current automatic permission recovery to claim."
                }
            }
            $machineHoldReason = "background session stopped without a FACTORY_RESULT"
            $missingSessionLaunch = (
                [string]$task.status -in @("starting", "planning") -and
                -not (Test-FactoryTaskHasRecordedSession -Task $task)
            )
            $recordedLaunchFailure = (
                [string]$task.status -eq "failed" -and
                (
                    $null -ne (Get-FactoryNestedValue -Target $task -Name "launchFailedAt") -or
                    [string](Get-FactoryNestedValue -Target $task -Name "error" -Default "") -match "(?i)worker launch"
                )
            )
            $failedReworkDelivery = Test-FactoryRecoverableFailedReworkLaunch -Task $task
            if ($missingSessionLaunch) {
                $launchProcess = [pscustomobject]@{
                    pid = Get-FactoryNestedValue -Target $task -Name "launchProcessId" -Default 0
                    processStartTimeUtc = Get-FactoryNestedValue -Target $task -Name "launchProcessStartTimeUtc"
                }
                if (Test-FactoryRecordedProcess -ProcessRecord $launchProcess) {
                    throw "Task '$TaskId' still has an active launcher process. Wait for launch completion or the configured launch timeout before retrying."
                }
            }
            if ($failedReworkDelivery) {
                $launchProcess = [pscustomobject]@{
                    pid = Get-FactoryNestedValue -Target $task -Name "launchProcessId" -Default 0
                    processStartTimeUtc = Get-FactoryNestedValue -Target $task -Name "launchProcessStartTimeUtc"
                }
                if (Test-FactoryRecordedProcess -ProcessRecord $launchProcess) {
                    throw "Task '$TaskId' still has an active failed-rework launcher process."
                }
                Assert-RetryWorktree
                $retainedWorktree = [string]$task.worktree
                $retainedHead = (& git -C $retainedWorktree rev-parse HEAD 2>$null).Trim()
                $retainedDirty = @(& git -C $retainedWorktree status --porcelain 2>$null)
                if ($LASTEXITCODE -ne 0 -or $retainedHead -ne [string]$task.commit -or $retainedDirty.Count -gt 0) {
                    throw "Failed rework task '$TaskId' no longer has its exact clean retained commit and branch."
                }

                # This narrow transition preserves the validated task history
                # result and the undelivered rework instructions. It clears
                # only failed launch ownership/error state before redelivery.
                Set-FactoryProperty -Target $task -Name "backgroundSession" -Value $null
                Set-FactoryProperty -Target $task -Name "agentId" -Value $null
                Set-FactoryProperty -Target $task -Name "error" -Value $null
                Set-FactoryProperty -Target $task -Name "holdReason" -Value $null
                Set-FactoryProperty -Target $task -Name "launchStartedAt" -Value $null
                Set-FactoryProperty -Target $task -Name "launchCompletedAt" -Value $null
                Set-FactoryProperty -Target $task -Name "launchFailedAt" -Value $null
                Set-FactoryProperty -Target $task -Name "launchProcessId" -Value $null
                Set-FactoryProperty -Target $task -Name "launchProcessStartTimeUtc" -Value $null
                Set-FactoryProperty -Target $task -Name "status" -Value "queued"
                Set-FactoryProperty -Target $state -Name "active" -Value $true
                Set-FactoryProperty -Target $state -Name "paused" -Value $false
                break
            }
            $retryable = $missingSessionLaunch -or [string]$task.status -in @("blocked", "failed") -or (
                [string]$task.status -eq "held" -and [string]$task.holdReason -eq $machineHoldReason
            )
            if (-not $retryable) { throw "Task '$TaskId' is not in a retryable machine state." }
            # A failed Vertex attempt can have a terminal marker without a
            # deliverable. Only a manual retry may reuse its clean base branch.
            $googleRetry = -not $AutomaticPermissionRecovery -and -not $GoogleSnapshot -and
                $task.status -eq 'failed' -and -not $task.commit -and -not $task.approval -and -not $task.review -and
                (Get-FactoryNestedValue $task.backgroundSession 'runtime') -eq 'google' -and
                (Get-FactoryNestedValue $task.workerResult 'status') -eq 'failed' -and
                -not (Get-FactoryNestedValue $task.workerResult 'commit') -and
                $task.backgroundSession.state -in @('done','failed','stopped') -and
                (Get-FactoryRuntimeSelection $config).worker -eq 'google'
            if (-not $googleRetry -and ([string]$task.commit -or $null -ne $task.workerResult)) {
                throw "Task '$TaskId' has a validated result or commit and cannot be retried."
            }
            $oldBackgroundId = if ($null -ne $task.backgroundSession) { [string]$task.backgroundSession.id } else { "" }
            $oldBackgroundState = if ($null -ne $task.backgroundSession) { [string]$task.backgroundSession.state } else { "" }
            if ($oldBackgroundState -eq "working") {
                throw "Task '$TaskId' still has a working background session."
            }
            Assert-RetryWorktree -AllowCreation:(($missingSessionLaunch -or $recordedLaunchFailure) -and -not $googleRetry)
            if ($googleRetry) {
                . (Join-Path $PSScriptRoot 'google-worker.ps1')
                if ((Invoke-GoogleWorkerGit $task.worktree @('status','--porcelain')) -or
                    (Invoke-GoogleWorkerGit $task.worktree @('rev-parse','HEAD')) -cne
                    (Invoke-GoogleWorkerGit $task.worktree @('rev-parse',"$($config.remote)/$($config.developmentBranch)"))) {
                    throw 'Google retry requires the original clean worktree on the current development base.'
                }
                Set-FactoryProperty $task 'workerResult' $null
            }
            if ($oldBackgroundId -and $oldBackgroundState -notin @("stopped", "done", "failed")) {
                $sessionCleanup = Close-FactoryTaskWorkerSessions -Config $config `
                    -Session $task.backgroundSession `
                    -TaskId $TaskId `
                    -Worktree ([string]$task.worktree) `
                    -ClaudeCommand $ClaudeCommand `
                    -CodexCommand $CodexCommand `
                    -CodexDisposition "archive"
                if (@($sessionCleanup.stopFailures).Count -gt 0) {
                    throw "Failed to stop old worker session '$oldBackgroundId'."
                }
            }
            Set-FactoryProperty -Target $task -Name "backgroundSession" -Value $null
            Set-FactoryProperty -Target $task -Name "agentId" -Value $null
            Set-FactoryProperty -Target $task -Name "plan" -Value $null
            Set-FactoryProperty -Target $task -Name "approval" -Value $null
            Set-FactoryProperty -Target $task -Name "error" -Value $null
            Set-FactoryProperty -Target $task -Name "holdReason" -Value $null
            Set-FactoryProperty -Target $task -Name "launchStartedAt" -Value $null
            Set-FactoryProperty -Target $task -Name "launchCompletedAt" -Value $null
            Set-FactoryProperty -Target $task -Name "launchFailedAt" -Value $null
            Set-FactoryProperty -Target $task -Name "launchProcessId" -Value $null
            Set-FactoryProperty -Target $task -Name "launchProcessStartTimeUtc" -Value $null
            Set-FactoryProperty -Target $task -Name "status" -Value "queued"
            if ($AutomaticPermissionRecovery) {
                Set-FactoryProperty -Target $task -Name 'permissionPromptRecovery' -Value ([pscustomobject]@{
                    attempts = 1; state = 'relaunched'; sessionId = [string]$recovery.sessionId
                    pendingTool = [string]$recovery.pendingTool; detectedAt = [string]$recovery.detectedAt
                    relaunchedAt = $now
                })
            }
            Set-FactoryProperty -Target $state -Name "active" -Value $true
            Set-FactoryProperty -Target $state -Name "paused" -Value $false
        }
        "release" {
            if (
                [string]$task.status -eq "held" -and
                [string](Get-FactoryNestedValue -Target $task -Name "heldFromStatus" -Default "") -eq "queued" -and
                $null -eq $task.backgroundSession -and
                -not [string]$task.worktree -and
                -not [string]$task.commit
            ) {
                Set-FactoryProperty -Target $task -Name "status" -Value "queued"
                Set-FactoryProperty -Target $task -Name "holdReason" -Value $null
                Set-FactoryProperty -Target $task -Name "heldFromStatus" -Value $null
                Set-FactoryProperty -Target $state -Name "active" -Value $true
                break
            }
            if ([string]$task.status -in @("approved", "integrating", "production", "syncing", "done", "rejected", "local-ready", "pr-checks", "pr-ready", "pr-failed")) {
                throw "Task '$TaskId' is in operator-controlled state '$($task.status)' and cannot release its session."
            }
            if ($null -eq $task.backgroundSession -or -not [string]$task.backgroundSession.id) {
                throw "Task '$TaskId' has no recorded background session to release."
            }
            $recordedSession = $task.backgroundSession
            $sessionRuntime = [string](Get-FactoryNestedValue -Target $recordedSession -Name "runtime" -Default "claude")
            $liveSession = $null
            Assert-FactoryProviderAllowed $config $sessionRuntime 'worker release'
            if ($sessionRuntime -eq "google") {
                $liveSession = Get-FactoryGoogleSessionSnapshot $recordedSession
            } elseif ($sessionRuntime -eq "codex") {
                $liveSession = Get-FactoryCodexSessionSnapshot -Session $recordedSession
            } else {
                $rows = @(Get-FactoryClaudeAgentRows -ClaudeCommand $ClaudeCommand)
                $recordedId = [string](Get-FactoryNestedValue -Target $recordedSession -Name "id" -Default "")
                $recordedSessionId = [string](Get-FactoryNestedValue -Target $recordedSession -Name "sessionId" -Default "")
                $liveSession = @($rows | Where-Object {
                    ($recordedId -and [string](Get-FactoryNestedValue -Target $_ -Name "id" -Default "") -eq $recordedId) -or
                    ($recordedSessionId -and [string](Get-FactoryNestedValue -Target $_ -Name "sessionId" -Default "") -eq $recordedSessionId)
                } | Select-Object -First 1)
                $liveSession = if ($liveSession.Count -gt 0) { $liveSession[0] } else { $null }
            }
            $hasReworkDelivery = (Get-FactoryNestedValue $task 'reworkRequestedAt') -and (Get-FactoryNestedValue $task 'pendingInstructions')
            $retainedResult = Test-FactoryTaskHasValidatedResult $task
            $releaseError = $null
            $workerHead = $null
            if ($retainedResult -or $hasReworkDelivery) {
                try { $workerHead = Get-CleanRetainedWorkerHead }
                catch { $releaseError = $_.Exception.Message }
            }
            $reviewable = $workerHead -and $workerHead -eq $task.commit -and (Test-FactoryTaskHasCurrentWorkerResult $task)
            $liveState = [string](Get-FactoryNestedValue -Target $liveSession -Name "state" -Default (Get-FactoryNestedValue -Target $liveSession -Name "status" -Default ""))
            if (
                $null -ne $liveSession -and
                $liveState -notin @("stopped", "done", "failed") -and
                -not $reviewable
            ) {
                throw "Task '$TaskId' session is still reported as '$liveState'; use chat, answer, or rework instead of release."
            }
            $restoredStatus = if ($releaseError) {
                "blocked"
            } elseif ($reviewable) {
                "awaiting-review"
            } elseif ($hasReworkDelivery) {
                "queued"
            } elseif ($retainedResult) {
                $releaseError = "No current FACTORY_RESULT for worker HEAD '$workerHead'. Use factory rework $TaskId with instructions to continue."
                "blocked"
            } elseif ($null -ne (Get-FactoryNestedValue -Target $task -Name "plan")) {
                "awaiting-input"
            } else {
                "held"
            }
            Set-FactoryProperty -Target $task -Name "backgroundSession" -Value $null
            Set-FactoryProperty -Target $task -Name "agentId" -Value $null
            Set-FactoryProperty -Target $task -Name "status" -Value $restoredStatus
            Set-FactoryProperty -Target $task -Name "error" -Value $releaseError
            Set-FactoryProperty -Target $task -Name "holdReason" -Value $(if ($restoredStatus -eq "held") { "stale worker session released by operator" } else { $null })
            if ($restoredStatus -eq "queued") {
                Set-FactoryProperty -Target $state -Name "active" -Value $true
                Set-FactoryProperty -Target $state -Name "paused" -Value $false
            }
        }
    }

    Set-FactoryProperty -Target $task -Name "updatedAt" -Value $now
    Set-FactoryProperty -Target $state -Name "updatedAt" -Value $now
    Write-FactoryJsonAtomic -Path $context.statePath -Value $state

    [ordered]@{
        taskId = $TaskId
        action = $Action
        status = [string]$task.status
        approvedCommit = if ($null -ne $task.approval) { [string]$task.approval.commit } else { $null }
        approvedPlanHash = if ($null -ne $task.approval) { [string]$task.approval.planHash } else { $null }
        approvalMode = if ($null -ne $task.approval) { [string](Get-FactoryNestedValue -Target $task.approval -Name "mode" -Default "reviewed") } else { $null }
        approvalSource = if ($null -ne $task.approval) { [string](Get-FactoryNestedValue -Target $task.approval -Name "source" -Default "") } else { $null }
        backgroundId = if ($null -ne $task.backgroundSession) { [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name "id" -Default "") } else { $null }
        attachCommand = if ($null -ne $task.backgroundSession) { [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name "attachCommand" -Default "") } else { $null }
        instructions = $Instructions
        heldFromStatus = Get-FactoryNestedValue -Target $task -Name "heldFromStatus"
        stoppedPreview = if ($null -ne $previewCleanup) { [bool](Get-FactoryNestedValue -Target $previewCleanup -Name "stopped" -Default $false) } else { $false }
    } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
} finally {
    Exit-FactoryMutex -Mutex $mutex
}
