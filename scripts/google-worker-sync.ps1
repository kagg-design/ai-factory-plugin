#requires -Version 7.6
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot 'google-worker-tools.ps1')

function Test-FactoryGoogleSyncPaths {
    param($Worker, [string[]]$Paths)
    if (-not $Paths -or -not $Paths.Count) { return $false }
    foreach ($path in $Paths) {
        if ($path -cnotmatch '\.php$' -or -not (Test-GoogleWorkerPath $path) -or
            ($path -cnotin $Worker.files -and -not (Test-GoogleWorkerPhpPath $path $Worker.writeRoots))) {
            return $false
        }
    }
    return $true
}

function Test-FactoryGoogleAutoSyncEnabled {
    param($Config)
    $worker = Get-FactoryNestedValue $Config 'googleWorker'
    $enabled = Get-FactoryNestedValue $worker 'autoSyncStaleBranches'
    return $enabled -is [bool] -and $enabled -and
        (Get-FactoryRuntimeSelection $Config).worker -eq 'google' -and
        [bool](Get-FactoryNestedValue (Get-FactoryNestedValue $worker 'phpUnit') 'runner') -and
        [bool](Get-FactoryReviewerSelection $Config)
}

function Assert-FactoryGoogleSyncReservation {
    param($Task, $Config)
    $claim = Get-FactoryNestedValue $Task 'autoSync'
    if (-not (Test-FactoryGoogleAutoSyncEnabled $Config) -or -not $claim -or
        $claim.requestedAt -cne $Task.reworkRequestedAt -or $claim.commit -cne $Task.commit -or
        $claim.commit -cne $Task.workerResult.commit -or $claim.base -cne $Task.workerResult.baseCommit -or
        $claim.target -cnotmatch '^[a-f0-9]{40}$' -or $claim.base -ceq $claim.target -or
        $claim.model -cne $Config.workerModel -or $claim.ref -cne "refs/remotes/$($Config.remote)/$($Config.developmentBranch)" -or
        -not (Test-FactoryGoogleSyncPaths $Config.googleWorker $Task.workerResult.changedFiles) -or
        $Task.review -or $Task.approval -or $Task.startMode -ne 'auto' -or
        (Get-FactoryPublicationMode -Config $Config -Task $Task) -ne 'direct' -or
        ($Task.reviewer | ConvertTo-Json -Compress) -cne (Get-FactoryReviewerSelection $Config | ConvertTo-Json -Compress)) {
        throw 'Google worker: automatic sync reservation changed.'
    }
}

function Test-FactoryGoogleSyncReplay {
    param($Task, $Verification, $Base, $Anchor, $Commit)
    $session = $Task.backgroundSession
    return $session.runtime -eq 'google' -and [bool]$session.sessionId -and
        (Get-FactoryNestedValue $Verification 'autoSyncSession') -ceq $session.sessionId -and
        $Task.autoSync.commit -ceq $Task.commit -and $Task.autoSync.requestedAt -ceq $Task.reworkRequestedAt -and
        $Verification.previousRetainedCommit -ceq $Task.commit -and $Verification.baseCommit -ceq $Base -and
        $Verification.commit -ceq $Commit -and $Verification.retainedCommit -ceq $Commit -and
        $Anchor -ceq $Commit -and $Task.commit -cne $Commit
}

function Test-FactoryGoogleSyncCandidate {
    param($Task, $Config)
    if ($Task.status -notin @('awaiting-review','approved') -or
        (Get-FactoryPublicationMode -Config $Config -Task $Task) -ne 'direct' -or
        (Get-FactoryNestedValue $Task 'pr') -or (Get-FactoryNestedValue $Task 'holdReason') -or
        (Get-FactoryNestedValue $Task 'syncConflict') -or (Get-FactoryNestedValue $Task 'cleanup') -or
        -not (Test-FactoryTaskHasCurrentWorkerResult $Task) -or
        (Get-FactoryNestedValue $Task.workerResult 'status') -ne 'completed' -or
        (Get-FactoryNestedValue $Task.workerResult 'baseCommit') -cnotmatch '^[0-9a-f]{40}$' -or
        -not (Test-FactoryGoogleSyncPaths $Config.googleWorker (Get-FactoryNestedValue $Task.workerResult 'changedFiles')) -or
        (Get-FactoryNestedValue $Task.backgroundSession 'runtime') -ne 'google' -or
        $Task.backgroundSession.model -cne $Config.workerModel -or $Task.backgroundSession.state -ne 'done' -or
        (Get-FactoryNestedValue $Task 'reviewer' | ConvertTo-Json -Compress) -cne
            (Get-FactoryReviewerSelection $Config | ConvertTo-Json -Compress)) { return $false }
    $integration = Get-FactoryNestedValue $Task 'integration'
    if ($integration -and ($integration.status -ne 'failed' -or
        $Task.error -notmatch '^(Remote branch tips moved after review|Development moved while publication checks were running)\.')) { return $false }
    if ($Task.approval -and (Get-FactoryNestedValue $Task.approval 'commit') -cne $Task.commit) { return $false }
    if ($Task.review) {
        return $Task.review.commit -ceq $Task.commit -and $Task.review.verdict -eq 'approved' -and
            (Get-FactoryNestedValue $Task.review 'automatic') -is [bool] -and $Task.review.automatic -and
            (Get-FactoryNestedValue $Task.review 'mode') -ne 'operator-direct' -and
            $Task.review.baseCommit -ceq $Task.workerResult.baseCommit -and
            -not (Get-FactoryHumanCallReason $Task.review)
    }
    return $Task.status -eq 'awaiting-review' -and -not $Task.approval
}

function Add-FactoryGoogleSyncWork {
    param($Context, $Config, $State)
    if (-not $State.active -or $State.paused -or -not (Test-FactoryGoogleAutoSyncEnabled $Config)) { return }
    $candidates = @($State.tasks | Where-Object { Test-FactoryGoogleSyncCandidate $_ $Config })
    if (-not $candidates.Count) { return }
    # Reuse the tracking ref updated by launch, review and publication. Never
    # fetch on an idle timer. The worker fetches again under its verify lease.
    $ref = "refs/remotes/$($Config.remote)/$($Config.developmentBranch)"
    $tip = Invoke-FactoryNativeProcess git @('-C',$Context.repositoryRoot,'rev-parse','--verify',"$ref^{commit}") -TimeoutSeconds 10
    if ($tip.exitCode -or $tip.stdout -cnotmatch '^[0-9a-f]{40}$') { return }
    foreach ($candidate in $candidates) {
        $base = $candidate.workerResult.baseCommit
        if ($base -ceq $tip.stdout -or (Get-FactoryNestedValue (Get-FactoryNestedValue $candidate 'autoSync') 'target') -ceq $tip.stdout) { continue }
        $approvedPlan = Get-FactoryNestedValue $candidate.review 'integrationPlan'
        if ($approvedPlan -and -not (Test-FactoryTaskRequiresFreshReview $candidate)) {
            # Give the publisher first refusal on an existing GO. The scheduler
            # may still have the previous factory-common loaded during an upgrade.
            if ($candidate.status -eq 'approved') { continue }
            $known = Get-FactoryKnownReviewBase $Context.repositoryRoot $approvedPlan $candidate
            if (-not $known.PSObject.Properties['advance'] -or ($known.advance -and -not $known.stale)) { continue }
        }
        $root = $candidate.worktree
        if (-not $root -or -not (Test-FactoryPathInsideRoot $root $Context.worktreeRoot) -or
            -not (Test-Path -LiteralPath $root -PathType Container) -or (Get-Item -LiteralPath $root -Force).LinkType -or
            $candidate.branch -notlike 'factory-worker/*' -or (Get-FactoryGoogleSessionSnapshot $candidate.backgroundSession).processAlive) { continue }
        $git = { param($Arguments) Invoke-FactoryNativeProcess git (@('-C',$root)+$Arguments) -TimeoutSeconds 10 }
        $head = & $git @('rev-parse','HEAD')
        $branch = & $git @('branch','--show-current')
        $dirty = & $git @('status','--porcelain')
        if ($head.exitCode -or $head.stdout -cne $candidate.commit -or $branch.exitCode -or $branch.stdout -cne $candidate.branch -or
            $dirty.exitCode -or $dirty.stdout -or (& $git @('merge-base','--is-ancestor',$base,$tip.stdout)).exitCode -ne 0 -or
            (& $git @('merge-base','--is-ancestor',$candidate.commit,$tip.stdout)).exitCode -ne 1) { continue }

        $mutex = Enter-FactoryMutex -ProjectKey $Context.projectKey
        try {
            $fresh = Read-FactoryJson $Context.statePath
            $current = Read-FactoryJson $Context.configPath
            $task = Get-FactoryTask $fresh $candidate.id
            if ($fresh.paused -or -not $fresh.active -or (Test-Path -LiteralPath (Join-Path $Context.projectData 'scheduler.stop')) -or
                ($current | ConvertTo-Json -Depth 100 -Compress) -cne ($Config | ConvertTo-Json -Depth 100 -Compress) -or
                ($task | ConvertTo-Json -Depth 100 -Compress) -cne ($candidate | ConvertTo-Json -Depth 100 -Compress)) { continue }
            $now = Get-FactoryUtcTimestamp
            $claim = [ordered]@{
                commit=$task.commit; base=$base; target=$tip.stdout; ref=$ref; requestedAt=$now
                model=$task.backgroundSession.model; reviewed=[bool]$task.review; approved=[bool]$task.approval
            }
            Set-FactoryProperty $task 'autoSync' $claim
            foreach ($key in 'review','reviewFailure','approval','verificationSync','integration','backgroundSession','agentId','error','pendingInstructions') {
                Set-FactoryProperty $task $key $null
            }
            Set-FactoryProperty $task 'reworkCause' 'google-sync'
            Set-FactoryProperty $task 'reworkRequestedAt' $now
            Set-FactoryProperty $task 'status' 'queued'
            Set-FactoryProperty $task 'startMode' 'auto'
            Set-FactoryProperty $task 'updatedAt' $now
            Set-FactoryProperty $fresh 'updatedAt' $now
            Write-FactoryJsonAtomic $Context.statePath $fresh
            [pscustomobject]@{taskId=$task.id;commit=$task.commit;base=$base;target=$tip.stdout}
        } finally { Exit-FactoryMutex $mutex }
    }
}
