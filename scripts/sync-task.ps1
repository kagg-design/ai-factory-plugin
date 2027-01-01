#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [ValidateSet("prepare", "finalize")][string]$Action = "prepare",
    [string]$TestsPath = "",
    [string]$LeaseToken = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "factory-common.ps1")

function Get-SyncPrDescription {
    param($Task)
    # Prepare clears the worker result, so the text waits in the preparation record.
    $result = Get-FactoryNestedValue $Task 'workerResult'
    $source = if ($null -ne $result) { $result } else { Get-FactoryNestedValue $Task 'syncPreparation' }
    return Get-FactoryNestedValue $source 'prDescription'
}

function Get-ReworkSyncRecoveryMode {
    param($Task)

    if ([string]$Task.status -ne 'failed' -or
        -not [string](Get-FactoryNestedValue $Task 'reworkRequestedAt') -or
        [string](Get-FactoryNestedValue $Task 'error') -cne 'Worker commit series is invalid: Rework must append commits after the retained task history.') {
        return
    }
    $pr = Get-FactoryNestedValue $Task 'pr'
    if ($null -eq $pr -and [string](Get-FactoryNestedValue $Task 'reworkCause') -ne 'pr-ci-failure') { return 'conflict' }
    if ([string](Get-FactoryNestedValue $pr 'status') -eq 'open' -and
        [string](Get-FactoryNestedValue $pr 'commit') -ceq [string]$Task.commit) {
        return 'append'
    }
}

function Get-ReconciliationSyncRecoveryStatus {
    param($Task)

    $commit = [string]$Task.commit
    $pr = Get-FactoryNestedValue $Task 'pr'
    $session = Get-FactoryNestedValue $Task 'backgroundSession'
    $errorMessage = [string](Get-FactoryNestedValue $Task 'error')
    if ([string]$Task.status -ne 'failed' -or
        -not $errorMessage.StartsWith("Reconciliation failed for task '$($Task.id)': ", [StringComparison]::Ordinal) -or
        $commit -cnotmatch '^[a-f0-9]{40}$' -or
        -not (Test-FactoryTaskHasValidatedResult $Task) -or
        [string](Get-FactoryNestedValue $Task.workerResult 'status') -ne 'completed' -or
        [string](Get-FactoryNestedValue $session 'state') -notin @('stopped', 'done', 'failed') -or
        [string](Get-FactoryNestedValue $pr 'status') -ne 'open' -or
        [string](Get-FactoryNestedValue $pr 'commit') -cne $commit) { return }

    $review = Get-FactoryNestedValue $Task 'review'
    $approval = Get-FactoryNestedValue $Task 'approval'
    if ($null -eq $review -or $null -eq $approval) {
        # A retained result alone cannot supersede a pending worker change or hold.
        if (-not (Get-FactoryNestedValue $Task 'reworkRequestedAt') -and
            -not (Get-FactoryNestedValue $Task 'pendingInstructions') -and
            [string](Get-FactoryNestedValue $Task 'holdReason') -ne 'held by operator') {
            return 'awaiting-review'
        }
        return
    }
    if ([string](Get-FactoryNestedValue $review 'verdict') -eq 'approved' -and
        [string](Get-FactoryNestedValue $review 'mode') -ne 'operator-direct' -and
        [string](Get-FactoryNestedValue $review 'commit') -ceq $commit -and
        [string](Get-FactoryNestedValue $approval 'commit') -ceq $commit -and
        -not (Test-FactoryTaskRequiresFreshReview $Task)) {
        return 'approved'
    }
}

function Assert-SyncRecoveryCheckout {
    param([string]$Worktree, [string]$Commit, [string]$Branch, [string]$Git = 'git')

    $checkout = Invoke-FactoryNativeProcess $Git @(
        '-C', $Worktree, 'status', '--porcelain=v2', '--branch', '--no-ahead-behind', '--untracked-files=normal'
    ) -TimeoutSeconds 10
    $checkoutLines = @($checkout.stdout -split "`r?`n" | Where-Object { $_ -cnotmatch '^# branch\.(upstream|ab) ' })
    if ($checkout.exitCode -ne 0 -or $checkoutLines.Count -ne 2 -or
        $checkoutLines[0] -cne "# branch.oid $Commit" -or $checkoutLines[1] -cne "# branch.head $Branch") {
        throw "Worker checkout no longer matches the recorded commit and branch."
    }
}

function Get-SyncRetainedReplays {
    param($Task, $Series, [string]$Git)

    $replays = @{}
    $retainedCommit = [string]$Task.commit
    $result = Get-FactoryNestedValue $Task 'workerResult'
    if ($Series.commits -ccontains $retainedCommit -or $Series.baseCommit -ceq $retainedCommit -or
        -not (Test-FactoryTaskHasValidatedResult $Task) -or [string](Get-FactoryNestedValue $result 'status') -ne 'completed') {
        return $replays
    }
    $oldBase = [string](Get-FactoryNestedValue $result 'baseCommit' $Series.baseCommit)
    try {
        $oldSeries = Get-FactoryTaskCommitSeries -Worktree $Task.worktree -Commit $retainedCommit -BaseRef $oldBase
    } catch {
        return $replays
    }
    if ($oldSeries.baseCommit -ceq $Series.baseCommit) { return $replays }
    $ancestry = Invoke-FactoryNativeProcess $Git @('-C', $Task.worktree, 'merge-base', '--is-ancestor', $oldSeries.baseCommit, $Series.baseCommit) -TimeoutSeconds 10
    if ($ancestry.exitCode -ne 0) { return $replays }

    # A resolved conflict can change one commit without changing later replays.
    # Match in old-series order and require the complete replayed tree for each exemption.
    $oldIndex = 0
    foreach ($newCommit in $Series.commits) {
        if ($oldIndex -ge $oldSeries.commits.Count) { break }
        $tree = Invoke-FactoryNativeProcess $Git @('-C', $Task.worktree, 'rev-parse', "$newCommit^{tree}") -TimeoutSeconds 10
        if ($tree.exitCode -ne 0) { continue }
        for ($i = $oldIndex; $i -lt $oldSeries.commits.Count; $i++) {
            $oldCommit = $oldSeries.commits[$i]
            $mergeTree = @('-C', $Task.worktree, 'merge-tree', '--write-tree', '--no-messages', '--merge-base', "$oldCommit^")
            $parents = @("$newCommit^", $oldCommit)
            $replay = Invoke-FactoryNativeProcess $Git ($mergeTree + $parents) -TimeoutSeconds 20
            $matches = $replay.exitCode -eq 0 -and $replay.stdout -ceq $tree.stdout
            if ($replay.exitCode -eq 1) {
                # A conflict resolved by taking one side is also reproducible.
                foreach ($side in @('-Xtheirs', '-Xours')) {
                    $replay = Invoke-FactoryNativeProcess $Git ($mergeTree + $side + $parents) -TimeoutSeconds 20
                    $matches = $replay.exitCode -eq 0 -and $replay.stdout -ceq $tree.stdout
                    if ($matches) { break }
                }
            }
            if ($matches) {
                $replays[$newCommit] = $oldCommit
                $oldIndex = $i + 1
                break
            }
        }
    }
    return $replays
}

function Get-ReplayedCommitSizes {
    param($Worktree, $OldSeries, $NewSeries, $Sizes, [string]$ResetTo)

    $retainedCount = [Array]::IndexOf($OldSeries.commits, $ResetTo) + 1
    $retained = $NewSeries.baseCommit
    $sizeByCommit = @{}
    foreach ($size in $Sizes) { $sizeByCommit[$size.commit] = $size }
    $oldIndex = 0
    $newParent = $NewSeries.baseCommit
    $remapped = @(foreach ($newCommit in $NewSeries.commits) {
        if ($OldSeries.commits.Count -ne $NewSeries.commits.Count) {
            # Git may drop commits that are already upstream. Match surviving
            # commits in order by their replayed trees before carrying sizes.
            $newTree = (& $controlGit -C $Worktree rev-parse "$newCommit^{tree}").Trim()
            while ($oldIndex -lt $OldSeries.commits.Count) {
                $candidate = $OldSeries.commits[$oldIndex]
                $replay = Invoke-FactoryNativeProcess -Command $controlGit -Arguments @(
                    '-C', $Worktree, 'merge-tree', '--write-tree', '--merge-base', "$candidate^", $newParent, $candidate
                ) -TimeoutSeconds 20
                if ($replay.exitCode -eq 0 -and $replay.stdout.Trim() -ceq $newTree) { break }
                $oldIndex++
            }
        }
        if ($oldIndex -ge $OldSeries.commits.Count) { throw "Cannot match synchronized commit '$newCommit' to a replayed commit." }
        $size = $sizeByCommit[$OldSeries.commits[$oldIndex]]
        if ($null -ne $size) {
            $copy = $size.PSObject.Copy()
            $copy.commit = $newCommit
            $copy
        }
        if ($oldIndex -lt $retainedCount) { $retained = $newCommit }
        $oldIndex++
        $newParent = $newCommit
    })
    return [pscustomobject]@{ sizes = $remapped; retainedCommit = $retained }
}

$context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository -Initialize) |
    ConvertFrom-Json -DateKind String
$config = Read-FactoryJson -Path $context.configPath
$sizePolicy = Get-FactoryCommitSizePolicy $config
$mutex = $null
$operationMutex = Enter-FactoryMutex `
    -ProjectKey "$($context.projectKey)-sync-$(ConvertTo-FactoryTaskArtifactName -TaskId $TaskId)"

try {
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson -Path $context.statePath
        $task = Get-FactoryTask -State $state -TaskId $TaskId
        if ($null -ne (Get-FactoryNestedValue $task 'pr') -and (Get-FactoryPublicationMode -Config $config -Task $task) -notin @('pr','pr-only')) {
            throw "Task '$TaskId' has a PR record but is pinned to direct publication."
        }
        if ([string](Get-FactoryNestedValue (Get-FactoryNestedValue $task 'integration') 'status') -eq 'published') {
            throw "Task '$TaskId' is already merged into development and cannot be synced."
        }
        if ($Action -eq "prepare" -and (Resume-FactoryTaskFromInSessionReply -Context $context -Task $task -LookupSession)) {
            Write-FactoryJsonAtomic -Path $context.statePath -Value $state
        }
    } finally {
        Exit-FactoryMutex -Mutex $mutex
        $mutex = $null
    }
    $initialStatus = [string]$task.status
    $initialAttempt = [int](Get-FactoryNestedValue -Target $task -Name "attempts" -Default 0)
    $workerVerification = $Action -eq "prepare" -and [string]$task.status -in @("starting", "planning", "running")
    $repositoryRoot = [IO.Path]::GetFullPath([string]$context.repositoryRoot)
    $worktree = if ([string]$task.worktree) {
        [IO.Path]::GetFullPath([string]$task.worktree)
    } else {
        $null
    }
    $branch = [string]$task.branch
    $commit = [string]$task.commit
    $recordedCommit = $commit

    if (-not $LeaseToken) {
        throw "Sync requires the exclusive test lease token. Acquire phase 'verify' or 'review' first."
    }
    if (-not (Test-Path -LiteralPath ([string]$context.testLeasePath) -PathType Leaf)) {
        throw "Sync test lease does not exist."
    }
    $leaseState = Read-FactoryJson -Path ([string]$context.testLeasePath)
    $leaseHolder = Get-FactoryNestedValue -Target $leaseState -Name "holder"
    if (
        $null -eq $leaseHolder -or
        [string](Get-FactoryNestedValue -Target $leaseHolder -Name "token" -Default "") -ne $LeaseToken -or
        [string](Get-FactoryNestedValue -Target $leaseHolder -Name "taskId" -Default "") -ne $TaskId -or
        [string](Get-FactoryNestedValue -Target $leaseHolder -Name "phase" -Default "") -notin @("verify", "review")
    ) {
        throw "Sync test lease token does not own this task's verify/review lane."
    }

    # Regression hook: simulate a long Git/dependency phase after the global
    # state mutex has been released. The production path has no delay.
    $testSyncDelay = 0
    if ([int]::TryParse([string]$env:CLAUDE_FACTORY_TEST_SYNC_DELAY_MILLISECONDS, [ref]$testSyncDelay) -and $testSyncDelay -gt 0) {
        if ([string]$env:CLAUDE_FACTORY_TEST_SYNC_DELAY_MARKER) {
            [IO.File]::WriteAllText(
                [string]$env:CLAUDE_FACTORY_TEST_SYNC_DELAY_MARKER,
                (Get-FactoryUtcTimestamp),
                (New-Object Text.UTF8Encoding($false))
            )
        }
        Start-Sleep -Milliseconds $testSyncDelay
    }

    $null = Test-FactoryWorkerWorktree $context $TaskId $worktree $branch
    if (
        $null -ne $task.backgroundSession -and
        [string]$task.backgroundSession.state -eq "working" -and
        -not $workerVerification
    ) {
        throw "Task '$TaskId' still has a working background session."
    }

    $head = (& git -C $worktree rev-parse HEAD 2>$null).Trim()
    $dirty = @(& git -C $worktree status --porcelain 2>$null)
    if ($dirty.Count -gt 0) {
        throw "Worker worktree has uncommitted changes. Sync requires a clean worktree."
    }
    if ($workerVerification) {
        $commit = $head
    } elseif (-not $commit) {
        throw "Task '$TaskId' has no validated commit to synchronize."
    }

    if ($Action -eq "finalize") {
        $reworkRecoveryMode = Get-ReworkSyncRecoveryMode $task
        $recoveryStatus = Get-ReconciliationSyncRecoveryStatus $task
        if ([string]$task.status -notin @("syncing", "awaiting-review", "held") -and -not $reworkRecoveryMode -and -not $recoveryStatus) {
            throw "Task '$TaskId' is '$($task.status)'; finalize requires syncing, awaiting-review, held, or an eligible sync recovery."
        }
        if ($recoveryStatus -and $head -cne $commit) {
            throw "Worker HEAD '$head' differs from recorded commit '$commit'. Cannot recover the reconciliation failure."
        }
        if (-not $TestsPath) {
            throw "Finalize field 'TestsPath' requires a test-results JSON file."
        }
        $resolvedTestsPath = [IO.Path]::GetFullPath($TestsPath)
        if (-not (Test-FactoryPathInsideRoot -Path $resolvedTestsPath -Root ([string]$context.sessionsPath))) {
            throw "Test-results path must be inside '$($context.sessionsPath)'."
        }
        if (-not (Test-Path -LiteralPath $resolvedTestsPath -PathType Leaf)) {
            throw "Test-results file does not exist: $resolvedTestsPath"
        }

        $testReport = Read-FactoryJson -Path $resolvedTestsPath
        $tests = @(Get-FactoryNestedValue -Target $testReport -Name "tests" -Default @())
        if ($tests.Count -eq 0) {
            throw "Sync test report '$resolvedTestsPath' field 'tests' must contain at least one check."
        }
        if (Get-FactoryProjectProfile $config) {
            $checks = & (Join-Path $PSScriptRoot 'project-checks.ps1') -Repository $context.repositoryRoot -TaskId $TaskId -Scope sync -ExpectedCommit $head | ConvertFrom-Json -DateKind String
            $tests += @($checks.tests)
        }
        for ($testIndex = 0; $testIndex -lt $tests.Count; $testIndex++) {
            $test = $tests[$testIndex]
            $testCommand = [string](Get-FactoryNestedValue -Target $test -Name "command" -Default "")
            $testSummary = [string](Get-FactoryNestedValue -Target $test -Name "summary" -Default "")
            $testStatus = [string](Get-FactoryNestedValue -Target $test -Name "status" -Default "")
            if (-not $testCommand -or -not $testSummary) {
                throw "Sync test report '$resolvedTestsPath' fields 'tests[$testIndex].command' and 'tests[$testIndex].summary' are required."
            }
            if ($testStatus -notin @("passed", "failed", "skipped")) {
                throw "Sync test report '$resolvedTestsPath' field 'tests[$testIndex].status' has invalid value '$testStatus'."
            }
            if ($testStatus -eq "failed") {
                throw "Sync check failed: $testCommand - $testSummary"
            }
        }
        # Only a scan of the new HEAD counts. The recorded commit is still the old one.
        $evidence = Get-FactoryCheckEvidence -Task $task -Tests $tests -Commit $head
        if ($evidence.securityFailed) { throw "Sync check failed: the last Factory security check failed or did not clear an earlier failure. Run it again on the new HEAD in the clean worktree." }
        if ($evidence.passed -eq 0) {
            throw "Sync test report '$resolvedTestsPath' field 'tests' requires at least one passed check."
        }

        if ($recoveryStatus) {
            $recoveryBase = [string](Get-FactoryNestedValue $task.workerResult 'baseCommit')
            if (-not $recoveryBase) {
                $recoveryBase = (Get-FactoryTaskCommitSeries $worktree $head "$($config.remote)/$($config.developmentBranch)").baseCommit
            }
            $mirrorCheck = Assert-FactoryPublicSnapshot $repositoryRoot $recoveryBase $head
            if ($recoveryStatus -eq 'approved') {
                $plan = Get-FactoryNestedValue $task.review 'integrationPlan'
                $planHash = Assert-FactoryIntegrationPlan -Plan $plan -TaskId $TaskId -Commit $commit
                if ([string](Get-FactoryNestedValue $task.approval 'planHash') -cne $planHash) {
                    throw "Task '$TaskId' approval does not match its immutable review plan."
                }
            }
            $snapshot = $task | ConvertTo-Json -Depth 100 -Compress
            $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
            try {
                $currentState = Read-FactoryJson -Path $context.statePath
                $currentTask = Get-FactoryTask -State $currentState -TaskId $TaskId
                if (($currentTask | ConvertTo-Json -Depth 100 -Compress) -cne $snapshot) {
                    throw "Task '$TaskId' changed during reconciliation recovery."
                }
                Assert-SyncRecoveryCheckout -Worktree $worktree -Commit $commit -Branch $branch
                if ($mirrorCheck) { Set-FactoryProperty $currentTask.workerResult 'publicMirrorCheck' $mirrorCheck }
                $now = Get-FactoryUtcTimestamp
                if ($recoveryStatus -eq 'awaiting-review') {
                    Set-FactoryProperty $currentTask 'review' $null
                    Set-FactoryProperty $currentTask 'approval' $null
                }
                Set-FactoryProperty $currentTask 'status' $recoveryStatus
                Set-FactoryProperty $currentTask 'error' $null
                Set-FactoryProperty $currentTask 'updatedAt' $now
                Set-FactoryProperty $currentState 'updatedAt' $now
                Write-FactoryJsonAtomic -Path $context.statePath -Value $currentState
            } finally {
                Exit-FactoryMutex -Mutex $mutex
                $mutex = $null
            }
            Remove-Item -LiteralPath $resolvedTestsPath -Force
            [ordered]@{ taskId = $TaskId; status = $recoveryStatus; commit = $commit; worktree = $worktree } |
                ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
            exit 0
        }

        # All task, worktree, and lease validation is complete before the
        # control plane bypasses the worker PATH shim.
        $controlGit = Resolve-FactorySyncGit
        $remote = if ([string]$config.remote) { [string]$config.remote } else { "origin" }
        $development = if ([string]$config.developmentBranch) { [string]$config.developmentBranch } else { "develop" }
        $baseRef = "$remote/$development"
        & $controlGit -C $repositoryRoot fetch $remote $development 1> $null
        if ($LASTEXITCODE -ne 0) { throw "Failed to fetch '$baseRef' while finalizing sync." }
        $baseCommit = (& $controlGit -C $repositoryRoot rev-parse "$baseRef^{commit}" 2>$null).Trim()
        if (-not $baseCommit) { throw "Configured development branch does not exist: $baseRef" }
        & $controlGit -C $worktree merge-base --is-ancestor $baseCommit $head
        if ($LASTEXITCODE -ne 0) {
            throw "Sync candidate '$head' does not contain current development base '$baseCommit'."
        }
        $series = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $head -BaseRef $baseRef
        if ($series.baseCommit -cne $baseCommit) { throw "Sync candidate is not based on current '$baseRef'." }
        $mirrorCheck = Assert-FactoryPublicSnapshot $repositoryRoot $baseCommit $head
        if ($reworkRecoveryMode -eq 'append' -and -not (Test-FactoryReworkRetainsHistory -Task $task -Series $series)) {
            throw 'Rework recovery requires the retained task series followed by at least one appended commit.'
        }
        $changedFiles = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $head -BaseCommit $series.baseCommit)
        $resolvedToBase = @()
        if ($reworkRecoveryMode -eq 'conflict') {
            if (-not (Test-FactoryReworkBaseConflict -Worktree $worktree -RetainedCommit $commit -BaseCommit $baseCommit)) {
                throw 'Rework conflict recovery requires a retained task series that conflicts with current development.'
            }
            $resolvedToBase = @(Assert-FactoryReworkConflictFiles -Task $task -Series $series -DerivedFiles $changedFiles -Config $config)
        }
        $notes = [string](Get-FactoryNestedValue -Target $testReport -Name "notes" -Default "")
        $retainedReplays = if ($reworkRecoveryMode) { @{} } else { Get-SyncRetainedReplays -Task $task -Series $series -Git $controlGit }
        $sizeResult = Get-FactoryCommitSizeResult -Task $task -Series $series -Policy $sizePolicy -Report $testReport -RetainedReplays $retainedReplays
        if ($sizeResult.violations.Count -gt 0) { throw (Format-FactoryCommitSizeCorrection $sizeResult $sizePolicy) }
        $commitSizes = $sizeResult.sizes
        $result = [pscustomobject]@{
            status = "completed"
            taskId = $TaskId
            branch = $branch
            commit = $head
            baseCommit = $series.baseCommit
            commits = @($series.commits)
            commitSizes = $commitSizes
            commitNotes = @($commitSizes | Where-Object { Get-FactoryNestedValue $_ 'oversizeReason' } | Select-Object commit, oversizeReason)
            worktree = $worktree
            changedFiles = $changedFiles
            tests = $tests
            notes = if ($notes) {
                $notes
            } else {
                "Rebased onto the configured development branch and revalidated."
            }
            blockingReason = ""
        }
        if ($resolvedToBase.Count) { Set-FactoryProperty $result 'conflictsResolvedToBase' $resolvedToBase }
        if ($mirrorCheck) { Set-FactoryProperty $result 'publicMirrorCheck' $mirrorCheck }
        # A plain rebase keeps the described behavior. A rebuilt or extended series needs its own text.
        $prDescription = Get-FactoryNestedValue $testReport 'prDescription' $(if (-not $reworkRecoveryMode) { Get-SyncPrDescription $task })
        if ($prDescription) { Set-FactoryProperty $result 'prDescription' $prDescription }
        $now = Get-FactoryUtcTimestamp
        $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
        try {
            $currentState = Read-FactoryJson -Path $context.statePath
            $currentTask = Get-FactoryTask -State $currentState -TaskId $TaskId
            if (
                [string]$currentTask.status -ne $initialStatus -or
                [string]$currentTask.branch -ne $branch -or
                -not (Test-FactorySamePath -Left ([string]$currentTask.worktree) -Right $worktree) -or
                [string]$currentTask.commit -ne $commit -or
                ($reworkRecoveryMode -and (
                    (Get-ReworkSyncRecoveryMode $currentTask) -cne $reworkRecoveryMode -or
                    [int](Get-FactoryNestedValue $currentTask 'attempts' -Default 0) -ne $initialAttempt -or
                    [string](Get-FactoryNestedValue $currentTask 'reworkRequestedAt') -cne [string]$task.reworkRequestedAt
                )) -or
                ($reworkRecoveryMode -eq 'conflict' -and (
                    [string](Get-FactoryNestedValue $currentTask.backgroundSession 'state') -eq 'working' -or
                    ($resolvedToBase.Count -and ($currentTask.syncConflict | ConvertTo-Json -Depth 100 -Compress) -cne ($task.syncConflict | ConvertTo-Json -Depth 100 -Compress)) -or
                    ($currentTask.workerResult | ConvertTo-Json -Depth 100 -Compress) -cne ($task.workerResult | ConvertTo-Json -Depth 100 -Compress)
                ))
            ) {
                throw "Task '$TaskId' changed while sync validation was running; refusing to overwrite newer factory state."
            }
            if ($reworkRecoveryMode -eq 'conflict') {
                Assert-SyncRecoveryCheckout -Worktree $worktree -Commit $head -Branch $branch -Git $controlGit
                $latestBase = Invoke-FactoryNativeProcess $controlGit @('-C', $repositoryRoot, 'rev-parse', "$baseRef^{commit}") -TimeoutSeconds 10
                if ($latestBase.exitCode -ne 0 -or $latestBase.stdout -cne $baseCommit) {
                    throw "Development branch '$baseRef' changed while validating the replacement."
                }
            }
            Set-FactoryProperty -Target $currentTask -Name "commit" -Value $head
            Set-FactoryProperty -Target $currentTask -Name "workerResult" -Value $result
            Set-FactoryProperty -Target $currentTask -Name 'retainedCommitSizes' -Value $commitSizes
            Set-FactoryProperty -Target $currentTask -Name "status" -Value "awaiting-review"
            Set-FactoryProperty -Target $currentTask -Name "review" -Value $null
            Set-FactoryProperty -Target $currentTask -Name "approval" -Value $null
            Set-FactoryProperty -Target $currentTask -Name "syncPreparation" -Value $null
            Set-FactoryProperty -Target $currentTask -Name 'syncConflict' -Value $null
            Set-FactoryProperty -Target $currentTask -Name "pendingInstructions" -Value $null
            Set-FactoryProperty -Target $currentTask -Name "error" -Value $null
            if ($reworkRecoveryMode) {
                Set-FactoryProperty -Target $currentTask -Name 'reworkRequestedAt' -Value $null
                Set-FactoryProperty -Target $currentTask -Name 'reworkCause' -Value $null
            }
            Set-FactoryProperty -Target $currentTask -Name "resultRecordedAt" -Value $now
            Set-FactoryProperty -Target $currentTask -Name "updatedAt" -Value $now
            Set-FactoryProperty -Target $currentState -Name "updatedAt" -Value $now
            Write-FactoryJsonAtomic -Path $context.statePath -Value $currentState
        } finally {
            Exit-FactoryMutex -Mutex $mutex
            $mutex = $null
        }
        Remove-Item -LiteralPath $resolvedTestsPath -Force

        [ordered]@{
            taskId = $TaskId
            status = "awaiting-review"
            commit = $head
            worktree = $worktree
            changedFiles = $changedFiles
            tests = $tests
            adoptedResolvedHead = ($head -ne $commit)
        } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
        exit 0
    }

    if ($head -ne $commit) {
        throw "Worker HEAD '$head' differs from recorded commit '$commit'. Use sync finalize with a test report to adopt a manually resolved task series."
    }

    if (-not $workerVerification -and [string]$task.status -notin @("awaiting-review", "held", "syncing", "local-ready", "pr-checks", "pr-ready", "pr-failed")) {
        throw "Task '$TaskId' is '$($task.status)'; sync requires awaiting-review, held, or syncing."
    }
    if (
        -not $workerVerification -and [string]$task.status -ne "syncing" -and
        ($null -eq $task.workerResult -or [string]$task.workerResult.commit -ne $commit)
    ) {
        throw "Task '$TaskId' has no worker result matching '$commit'."
    }

    # Resolve the verified control-plane executable only after the caller has
    # proven the task, worktree, branch, cleanliness, and exclusive test lease.
    # Direct worker `git rebase` remains denied by codex-git-proxy.ps1.
    $controlGit = Resolve-FactorySyncGit
    $remote = if ([string]$config.remote) { [string]$config.remote } else { "origin" }
    $development = if ([string]$config.developmentBranch) {
        [string]$config.developmentBranch
    } else {
        "develop"
    }
    $baseRef = "$remote/$development"
    & $controlGit -C $repositoryRoot fetch $remote $development 1> $null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to fetch '$baseRef'."
    }
    $baseCommit = (& $controlGit -C $repositoryRoot rev-parse "$baseRef^{commit}" 2>$null).Trim()
    if (-not $baseCommit) {
        throw "Configured development branch does not exist: $baseRef"
    }

    $autoSync = $workerVerification -and (Get-FactoryNestedValue $task 'reworkCause') -eq 'google-sync'
    if ($autoSync) {
        . (Join-Path $PSScriptRoot 'google-worker-sync.ps1')
        Assert-FactoryGoogleSyncReservation $task $config
        if ($task.status -ne 'running' -or $task.backgroundSession.runtime -ne 'google' -or
            $leaseHolder.phase -ne 'verify' -or $head -cne $recordedCommit -or
            $state.paused -or -not $state.active -or
            -not (Get-FactoryGoogleSessionSnapshot $task.backgroundSession).processAlive) {
            throw 'Automatic sync requires a live reservation on the retained branch.'
        }
        & $controlGit -C $worktree merge-base --is-ancestor $task.autoSync.target $baseCommit
        if ($LASTEXITCODE) { throw 'Development history diverged after the automatic sync request.' }
    }

    & $controlGit -C $worktree merge-base --is-ancestor $baseCommit $commit
    if ($LASTEXITCODE -eq 0) {
        $series = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $commit -BaseRef $baseRef
        if ($series.baseCommit -cne $baseCommit) { throw "Task series is not based on current '$baseRef'." }
        $null = @(Sync-FactoryWorktreeDependencies -Config $config -Worktree $worktree -Task $task -AllowTaskOwnedSession -BaseRef $baseCommit -RepositoryRoot $repositoryRoot -LogDirectory (Join-Path $context.sessionsPath 'dependency-logs'))
        $preparation = Get-FactoryNestedValue -Target $task -Name "syncPreparation"
        $alreadyPrepared = (
            [string]$task.status -eq "syncing" -and
            [string](Get-FactoryNestedValue -Target $preparation -Name "baseCommit" -Default "") -eq $baseCommit
        )
        [ordered]@{
            taskId = $TaskId
            status = [string]$task.status
            alreadyCurrent = $true
            alreadyPrepared = $alreadyPrepared
            commit = $commit
            baseRef = $baseRef
            baseCommit = $baseCommit
            worktree = $worktree
            previousTests = @((Get-FactoryNestedValue -Target $preparation -Name "previousTests" -Default @()))
        } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
        exit 0
    }

    $series = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $commit -BaseRef $baseRef
    if ($autoSync -and $series.baseCommit -cne $task.autoSync.base) { throw 'Automatic sync base changed.' }
    $sizeResult = Get-FactoryCommitSizeResult -Task $task -Series $series -Policy $sizePolicy
    $sizes = $sizeResult.sizes
    if (-not $workerVerification) {
        # Older accepted results may predate the size records. Backfill only
        # missing rows before replaying their commits.
        $measuredCommits = @($sizes | ForEach-Object commit)
        $missing = @($series.commits | Where-Object { $_ -cnotin $measuredCommits })
        $sizes += @(Get-FactoryTaskCommitSizes -Worktree $worktree -Commits $missing -Policy $sizePolicy)
    }
    $oldCommit = $commit
    $oldParent = [string]$series.baseCommit
    $existingPreparation = Get-FactoryNestedValue -Target $task -Name "syncPreparation"
    $previousTests = if ($workerVerification) {
        @()
    } elseif ($null -ne $task.workerResult) {
        @($task.workerResult.tests)
    } else {
        @((Get-FactoryNestedValue -Target $existingPreparation -Name "previousTests" -Default @()))
    }

    $previousErrorActionPreference = $ErrorActionPreference
    try {
        # Git writes normal rebase progress to stderr. The native exit code
        # remains decisive when collecting that diagnostic text.
        $ErrorActionPreference = "Continue"
        $rebaseOutput = @(& $controlGit -c core.longpaths=true -C $worktree rebase --onto $baseRef $oldParent $branch 2>&1 | ForEach-Object { [string]$_ })
        $rebaseExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    $googleMerge = $null
    $mergeEnabled = Get-FactoryNestedValue (Get-FactoryNestedValue $config 'googleWorker') 'autoResolvePhpConflicts'
    if ($rebaseExitCode -ne 0 -and $workerVerification -and $mergeEnabled -is [bool] -and $mergeEnabled -and
        (Get-FactoryNestedValue (Get-FactoryNestedValue $task 'backgroundSession') 'runtime') -eq 'google') {
        try {
            . (Join-Path $PSScriptRoot 'google-worker.ps1')
            . (Join-Path $PSScriptRoot 'google-worker-merge.ps1')
            $googleMerge = Invoke-GoogleWorkerConflict $context $task $config $controlGit $baseRef $baseCommit $oldCommit $LeaseToken
            if ($googleMerge) { $rebaseExitCode = 0 }
        } catch {
            # Keep raw source, model diagnostics and Git errors out of the
            # response. Follow the normal abort and conflict recording path.
            $googleMerge = $null
        }
    }
    if ($rebaseExitCode -ne 0) {
        $conflicts = @(& $controlGit -C $worktree diff --name-only --diff-filter=U 2>$null)
        & $controlGit -c core.longpaths=true -C $worktree rebase --abort 1> $null 2> $null
        $aborted = $LASTEXITCODE -eq 0
        $recovery = ''
        $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
        try {
            $currentState = Read-FactoryJson -Path $context.statePath
            $currentTask = Get-FactoryTask -State $currentState -TaskId $TaskId
            $sameTask = [int](Get-FactoryNestedValue -Target $currentTask -Name 'attempts' -Default 0) -eq $initialAttempt -and
                [string](Get-FactoryNestedValue $currentTask 'reworkRequestedAt') -ceq [string](Get-FactoryNestedValue $task 'reworkRequestedAt') -and
                [string]$currentTask.commit -eq $recordedCommit -and
                [string]$currentTask.branch -eq $branch -and
                (Test-FactorySamePath -Left ([string]$currentTask.worktree) -Right $worktree)
            # A stale session poll can time out a resumed worker while Git runs
            # outside the state lock. Recheck that exact session before recording.
            if ($sameTask -and $workerVerification -and $aborted -and $conflicts.Count -gt 0 -and
                $currentTask.status -eq 'blocked' -and $currentTask.reworkRequestedAt -and
                (Get-FactoryNestedValue (Get-FactoryNestedValue $currentTask 'inSessionWaiting') 'kind') -eq 'blocked-timeout' -and
                (Get-FactoryNestedValue $currentTask.backgroundSession 'id') -ceq (Get-FactoryNestedValue $task.backgroundSession 'id') -and
                (Get-FactoryNestedValue $currentTask.backgroundSession 'sessionId') -ceq (Get-FactoryNestedValue $task.backgroundSession 'sessionId')) {
                $null = Resume-FactoryTaskFromInSessionReply -Context $context -Task $currentTask -LookupSession
            }
            if ($sameTask -and (($workerVerification -and [string]$currentTask.status -in @('starting', 'planning', 'running')) -or
                (-not $workerVerification -and [string]$currentTask.status -eq $initialStatus))) {
                $failedAt = Get-FactoryUtcTimestamp
                Set-FactoryProperty -Target $currentTask -Name 'syncConflict' -Value ([pscustomobject]@{
                    baseRef = $baseRef; baseCommit = $baseCommit; retainedCommit = $recordedCommit
                    unrecordedHead = if ($workerVerification -and $aborted -and $oldCommit -cne $recordedCommit) { $oldCommit }
                    conflicts = @($conflicts); failedAt = $failedAt
                })
                Set-FactoryProperty -Target $currentTask -Name 'updatedAt' -Value $failedAt
                Set-FactoryProperty -Target $currentState -Name 'updatedAt' -Value $failedAt
                Write-FactoryJsonAtomic -Path $context.statePath -Value $currentState
                if ($aborted -and $null -ne (Get-FactoryWorkerSyncConflict $currentTask $config)) {
                    $recovery = " From the clean worker worktree, save the original series ending at $oldCommit. Run 'git reset --hard $baseCommit' by itself, then cherry-pick the task commits in order, resolve conflicts, and verify the replacement in this rework."
                }
            }
        } finally { Exit-FactoryMutex -Mutex $mutex }
        $details = if ($conflicts.Count -gt 0) {
            " Conflicts: $($conflicts -join ', ')."
        } else {
            " Output: $($rebaseOutput -join ' ')"
        }
        # PowerShell may wrap the exception between --hard and the SHA. Keep
        # the exception useful to callers and the native command on one line.
        if ($recovery) { [Console]::Error.WriteLine("FactorySyncRecovery=git reset --hard $baseCommit") }
        throw "Could not synchronize task '$TaskId' with '$baseRef'.$details$recovery"
    }

    try {
        $newCommit = (& $controlGit -C $worktree rev-parse HEAD).Trim()
        $newSeries = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $newCommit -BaseRef $baseRef
        if ($newSeries.baseCommit -cne $baseCommit) { throw "Synchronized task series is not based on current '$baseRef'." }
        if ($autoSync -and $newSeries.commits.Count -ne $series.commits.Count) {
            throw 'Automatic sync requires all retained commits to survive replay.'
        }
        $replayedSizes = Get-ReplayedCommitSizes -Worktree $worktree -OldSeries $series -NewSeries $newSeries -Sizes $sizes -ResetTo $sizeResult.resetTo
        $null = @(Sync-FactoryWorktreeDependencies -Config $config -Worktree $worktree -Task $task -AllowTaskOwnedSession -BaseRef $baseCommit -RepositoryRoot $repositoryRoot -LogDirectory (Join-Path $context.sessionsPath 'dependency-logs'))
    } catch {
        & $controlGit -c core.longpaths=true -C $worktree reset --hard $oldCommit 1> $null 2> $null
        throw
    }
    $changedFiles = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $newCommit -BaseCommit $newSeries.baseCommit)
    $now = Get-FactoryUtcTimestamp
    if ($workerVerification) {
        $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
        try {
            $currentState = Read-FactoryJson -Path $context.statePath
            $currentTask = Get-FactoryTask -State $currentState -TaskId $TaskId
            if (
                [string]$currentTask.status -notin @("starting", "planning", "running") -or
                [int](Get-FactoryNestedValue -Target $currentTask -Name "attempts" -Default 0) -ne $initialAttempt -or
                [string]$currentTask.branch -ne $branch -or
                -not (Test-FactorySamePath -Left ([string]$currentTask.worktree) -Right $worktree)
            ) {
                throw "Task '$TaskId' changed while worker sync was running; refusing to overwrite newer factory state."
            }
            Set-FactoryProperty -Target $currentTask -Name "verificationSync" -Value ([pscustomobject][ordered]@{
                commit = $newCommit
                baseRef = $baseRef
                baseCommit = $baseCommit
                preparedAt = $now
                previousRetainedCommit = $recordedCommit
                autoSyncSession = if ($autoSync) { $task.backgroundSession.sessionId }
                retainedCommit = $replayedSizes.retainedCommit
                commitSizes = $replayedSizes.sizes
                googleMerge = $googleMerge
            })
            Set-FactoryProperty -Target $currentTask -Name "updatedAt" -Value $now
            Set-FactoryProperty -Target $currentState -Name "updatedAt" -Value $now
            Write-FactoryJsonAtomic -Path $context.statePath -Value $currentState
        } finally {
            Exit-FactoryMutex -Mutex $mutex
            $mutex = $null
        }
        [ordered]@{
            taskId = $TaskId
            status = [string]$task.status
            verificationPrepared = $true
            googleMerge = $googleMerge
            alreadyCurrent = $false
            alreadyPrepared = $false
            oldCommit = $oldCommit
            commit = $newCommit
            baseRef = $baseRef
            baseCommit = $baseCommit
            worktree = $worktree
            changedFiles = $changedFiles
            previousTests = @()
        } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
        exit 0
    }
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $currentState = Read-FactoryJson -Path $context.statePath
        $currentTask = Get-FactoryTask -State $currentState -TaskId $TaskId
        if (
            [string]$currentTask.status -ne $initialStatus -or
            [string]$currentTask.branch -ne $branch -or
            -not (Test-FactorySamePath -Left ([string]$currentTask.worktree) -Right $worktree) -or
            [string]$currentTask.commit -ne $oldCommit
        ) {
            throw "Task '$TaskId' changed while sync was running; refusing to overwrite newer factory state."
        }
        Set-FactoryProperty -Target $currentTask -Name "commit" -Value $newCommit
        Set-FactoryProperty -Target $currentTask -Name 'retainedCommitSizes' -Value $replayedSizes.sizes
        Set-FactoryProperty -Target $currentTask -Name "review" -Value $null
        Set-FactoryProperty -Target $currentTask -Name "approval" -Value $null
        Set-FactoryProperty -Target $currentTask -Name "syncPreparation" -Value ([pscustomobject][ordered]@{
            commit = $newCommit
            baseRef = $baseRef
            baseCommit = $baseCommit
            previousTests = @($previousTests)
            prDescription = Get-SyncPrDescription $currentTask
            preparedAt = $now
        })
        Set-FactoryProperty -Target $currentTask -Name "workerResult" -Value $null
        Set-FactoryProperty -Target $currentTask -Name 'syncConflict' -Value $null
        Set-FactoryProperty -Target $currentTask -Name "status" -Value "syncing"
        Set-FactoryProperty -Target $currentTask -Name "pendingInstructions" -Value "Re-run appropriate checks after synchronization with $baseRef, then finalize sync validation."
        Set-FactoryProperty -Target $currentTask -Name "error" -Value $null
        Set-FactoryProperty -Target $currentTask -Name "updatedAt" -Value $now
        Set-FactoryProperty -Target $currentState -Name "updatedAt" -Value $now
        Write-FactoryJsonAtomic -Path $context.statePath -Value $currentState
    } finally {
        Exit-FactoryMutex -Mutex $mutex
        $mutex = $null
    }

    [ordered]@{
        taskId = $TaskId
        status = "syncing"
        alreadyCurrent = $false
        alreadyPrepared = $false
        oldCommit = $oldCommit
        commit = $newCommit
        baseRef = $baseRef
        baseCommit = $baseCommit
        worktree = $worktree
        changedFiles = $changedFiles
        previousTests = $previousTests
    } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
} catch {
    # Keep worker diagnostics useful without forwarding Git or model output.
    if ($Action -eq 'prepare' -and $_.InvocationInfo.ScriptName -eq $PSCommandPath) {
        [Console]::Error.WriteLine("FactorySyncLine=$($_.InvocationInfo.ScriptLineNumber)")
    }
    throw
} finally {
    Exit-FactoryMutex -Mutex $mutex
    Exit-FactoryMutex -Mutex $operationMutex
}
