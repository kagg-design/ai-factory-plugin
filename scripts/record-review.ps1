#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [Parameter(Mandatory = $true)][string]$ReviewPath,
    [ValidateSet("ai", "operator-direct")][string]$Mode = "ai",
    [string]$ReviewerSnapshot = '',
    [string]$ReviewerBase = '',
    [ValidateRange(0,1)][int]$Automatic = 0,
    # The resident scheduler opens the PR itself so that its activity shows it.
    [ValidateRange(0,1)][int]$DeferPr = 0
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "factory-common.ps1")
. (Join-Path $PSScriptRoot 'reviewer.ps1')
. (Join-Path $PSScriptRoot 'test-evidence.ps1')

function Test-ReviewPathInsideRoot {
    param([string]$Path, [string]$Root)

    $fullPath = [IO.Path]::GetFullPath($Path)
    $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    return $fullPath.StartsWith(
        $fullRoot + [IO.Path]::DirectorySeparatorChar,
        [StringComparison]::OrdinalIgnoreCase
    )
}

$context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository -Initialize) |
    ConvertFrom-Json -DateKind String
$resolvedReviewPath = [IO.Path]::GetFullPath($ReviewPath)
if (-not (Test-ReviewPathInsideRoot -Path $resolvedReviewPath -Root ([string]$context.sessionsPath))) {
    throw "Review input must be inside '$($context.sessionsPath)'."
}
if (-not (Test-Path -LiteralPath $resolvedReviewPath -PathType Leaf)) {
    throw "Review input does not exist: $resolvedReviewPath"
}

$reviewInput = Read-FactoryJson -Path $resolvedReviewPath
$verdict = ([string](Get-FactoryNestedValue -Target $reviewInput -Name "verdict" -Default "")).ToLowerInvariant()
$summary = ([string](Get-FactoryNestedValue -Target $reviewInput -Name "summary" -Default "")).Trim()
$reviewCommit = ([string](Get-FactoryNestedValue -Target $reviewInput -Name "commit" -Default "")).ToLowerInvariant()
$riskNotes = @((Get-FactoryNestedValue -Target $reviewInput -Name "riskNotes" -Default @()) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
$humanCallInput = Get-FactoryNestedValue -Target $reviewInput -Name "humanCall"
$humanCall = $null
if ($Mode -eq "operator-direct") {
    $verdict = "approved"
    $summary = "Independent AI code review was skipped by explicit operator request."
    $riskNotes = @("The operator approved the validated worker result directly; no independent AI code review was performed.")
    $humanCall = [pscustomobject][ordered]@{
        required = $true; reason = "The operator made this decision directly."; categories = @('uncertain')
        plan = "Publish the validated worker commit through the recorded integration plan."
        risks = @("No independent AI code review was performed.")
        rollback = "Revert the published task commits on each target branch."
    }
}
if ($verdict -notin @("approved", "changes-required", "blocked")) {
    throw "Review verdict must be approved, changes-required, or blocked."
}
if (-not $summary) { throw "Review summary is required." }
if ($reviewCommit -notmatch '^[0-9a-f]{40}$') { throw "Review commit must be a full 40-character Git SHA." }
if ($verdict -eq "approved" -and $Mode -ne "operator-direct") {
    $humanCall = ConvertTo-FactoryHumanCall $humanCallInput
}
# A legacy low-risk answer stays valid but was not evaluated against the
# current MY CALL list, so it never auto-GOs. Say so instead of waiting silently.
$reviewNotice = ''
if ($null -ne $humanCall -and -not $humanCall.required -and $null -eq $humanCall.PSObject.Properties['categories']) {
    $reviewNotice = 'Legacy low-risk humanCall without categories: this review will not auto-GO and waits for an operator GO. Return categories, plan, risks and rollback (empty for low risk) to qualify.'
    [Console]::Error.WriteLine("NOTICE: $reviewNotice")
}

$config = Read-FactoryJson -Path ([string]$context.configPath)
$configSnapshot = $config | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 -Compress
$mutex = $null
try {
    # Git checks (especially fetch) can outlast the state-lock timeout used by
    # the scheduler. Validate a snapshot first and lock only for the state write.
    $state = Read-FactoryJson -Path ([string]$context.statePath)
    $task = Get-FactoryTask -State $state -TaskId $TaskId
    if ($ReviewerSnapshot) {
        $selectedReviewer = Assert-FactoryReviewReady $context $config $state $task ([bool]$Automatic)
        if ($Mode -ne 'ai' -or $ReviewerBase -cnotmatch '^[0-9a-f]{40}$' -or
            (Get-FactoryReviewSnapshot $config $state $task) -cne $ReviewerSnapshot) {
            throw 'The review target changed during inference.'
        }
        # A model cannot provide commands for the later publication step.
        Set-FactoryProperty $reviewInput 'integrationTestCommands' @()
        Set-FactoryProperty $reviewInput 'releaseTestCommands' @()
    }
    $taskSnapshot = Get-FactoryReviewTaskSnapshot $task | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 -Compress
    if ([string]$task.status -notin @("awaiting-review", "held")) {
        throw "Task '$TaskId' is '$($task.status)', not available for review."
    }
    if (-not [string]$task.commit -or [string]$task.commit -ne $reviewCommit) {
        throw "Review commit '$reviewCommit' does not match task commit '$($task.commit)'."
    }
    if ($null -eq $task.workerResult -or [string]$task.workerResult.commit -ne $reviewCommit) {
        throw "Task '$TaskId' has no validated worker result for '$reviewCommit'."
    }
    if ($Mode -eq "operator-direct") {
        $existingReview = Get-FactoryNestedValue -Target $task -Name "review"
        $existingVerdict = [string](Get-FactoryNestedValue -Target $existingReview -Name "verdict" -Default "")
        $existingCommit = [string](Get-FactoryNestedValue -Target $existingReview -Name "commit" -Default "")
        if ($existingCommit -eq $reviewCommit -and $existingVerdict -in @("changes-required", "blocked")) {
            throw "Direct approval cannot override the existing '$existingVerdict' review for '$reviewCommit'. Resolve it through rework and review."
        }
        $evidence = Get-FactoryCheckEvidence -Task $task -Tests @(Get-FactoryNestedValue -Target $task.workerResult -Name "tests" -Default @())
        if ($evidence.securityFailed) {
            throw "Direct approval refuses a failed Factory security check. Commit the fix and run the check again in the clean worktree."
        }
        if ($evidence.failed -gt 0) {
            throw "Direct approval refuses a worker result with failed tests."
        }
        if ($evidence.passed -eq 0) {
            throw "Direct approval requires at least one passed worker check."
        }
    }
    if (
        $null -ne $task.backgroundSession -and
        [string]$task.backgroundSession.state -eq "working" -and
        -not (Test-FactoryTaskHasValidatedResult -Task $task)
    ) {
        throw "Task '$TaskId' still has a working background session."
    }
    $worktree = [IO.Path]::GetFullPath([string]$task.worktree)
    if (-not (Test-ReviewPathInsideRoot -Path $worktree -Root ([string]$context.worktreeRoot))) {
        throw "Worker worktree is outside '$($context.worktreeRoot)'."
    }
    if ([string]$task.branch -notlike "factory-worker/*") {
        throw "Task '$TaskId' uses unsafe worker branch '$($task.branch)'."
    }
    if (-not (Test-Path -LiteralPath $worktree -PathType Container)) {
        throw "Worker worktree is missing: $worktree"
    }
    $head = (& git -C $worktree rev-parse HEAD 2>$null).Trim()
    $branch = (& git -C $worktree branch --show-current 2>$null).Trim()
    $dirty = @(& git -C $worktree status --porcelain 2>$null)
    if ($head -ne $reviewCommit) { throw "Worker HEAD '$head' differs from review commit '$reviewCommit'." }
    if ($branch -ne [string]$task.branch) { throw "Worker branch '$branch' differs from recorded branch '$($task.branch)'." }
    if ($dirty.Count -gt 0) { throw "Worker worktree has uncommitted changes." }

    $now = Get-FactoryUtcTimestamp
    $integrationPlan = $null
    $series = $null
    $projectChecks = $null
    $testChanges = $null
    $mirrorCheck = $null
    if ($verdict -eq "approved") {
        $publicationMode = Get-FactoryPublicationMode -Config $config -Task $task
        $handoff = $publicationMode -in @('local','pr-only')
        $profile = Get-FactoryProjectProfile $config
        if ($handoff -and $config.productionBranch) { throw 'Local and PR-only tasks cannot promote to production.' }
        if ($publicationMode -ne 'direct' -and $Mode -eq 'operator-direct') {
            throw 'PR publication requires a formal review; operator-direct approval is unavailable.'
        }
        $publicationConfig = Get-FactoryNestedValue $config 'publication'
        if ($publicationMode -eq 'direct' -and -not [bool]$config.autoPushDevelopment) {
            throw "Native approval requires autoPushDevelopment to be enabled."
        }
        $remote = if ([string]$config.remote) { [string]$config.remote } else { "origin" }
        $developmentBranch = ([string]$config.developmentBranch).Trim()
        $productionBranch = ([string]$config.productionBranch).Trim()
        $developmentOnly = -not [bool]$productionBranch
        if (-not $developmentBranch) {
            throw "A development branch must be configured."
        }
        if ($publicationMode -eq 'direct' -and -not $developmentOnly -and -not [bool]$config.autoPromoteToProduction) {
            throw "Native production approval requires autoPromoteToProduction to be enabled."
        }
        if (-not $developmentOnly -and $developmentBranch.Equals($productionBranch, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Development and production branches must be different; leave productionBranch empty for development-only publication."
        }
        $reviewBranches = @($developmentBranch)
        if (-not $developmentOnly) { $reviewBranches += $productionBranch }
        & git -C ([string]$context.repositoryRoot) fetch $remote @reviewBranches 1> $null
        if ($LASTEXITCODE -ne 0) { throw "Failed to fetch '$remote' review bases." }
        $developmentBase = (& git -C ([string]$context.repositoryRoot) rev-parse "$remote/$developmentBranch").Trim()
        $productionBase = if ($developmentOnly) { "" } else { (& git -C ([string]$context.repositoryRoot) rev-parse "$remote/$productionBranch").Trim() }
        $series = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $reviewCommit -BaseRef "$remote/$developmentBranch"
        if ($ReviewerSnapshot -and $series.baseCommit -cne $ReviewerBase) { throw 'Reviewed base changed.' }
        if ($series.baseCommit -cne $developmentBase) {
            $retry = if ($Mode -eq "operator-direct") { "Run factory sync, then retry go --direct." } else { "Run sync and review again." }
            throw "Task series is based on '$($series.baseCommit)', while '$remote/$developmentBranch' is '$developmentBase'. $retry"
        }
        $reportedBase = [string](Get-FactoryNestedValue -Target $task.workerResult -Name 'baseCommit' -Default '')
        if ($reportedBase -and $reportedBase -cne $series.baseCommit) {
            throw "Worker result base differs from the reviewed task series."
        }
        $mirrorCheck = Assert-FactoryPublicSnapshot $context.repositoryRoot $developmentBase $reviewCommit
        if ($null -ne $humanCall -and -not $humanCall.required -and
            (Test-FactoryPluginRepository -RepositoryRoot ([string]$context.repositoryRoot) -BaseCommit $series.baseCommit)) {
            throw "Changes to the Factory plugin itself are MY CALL. Set humanCall.required=true with category factory-plugin, plan, risks and rollback."
        }

        if ($handoff) { $testChanges = Get-FactoryTestChanges $worktree "$($series.baseCommit)..$reviewCommit" }
        if ($profile) {
            $projectChecks = & (Join-Path $PSScriptRoot 'project-checks.ps1') -Repository $context.repositoryRoot -TaskId $TaskId -Scope review -ExpectedCommit $reviewCommit | ConvertFrom-Json -DateKind String
        }
        $savedCommands = Get-FactoryNestedValue -Target $state -Name "resolvedCommands"
        $integrationCommands = @()
        if ($profile -and $publicationMode -eq 'direct') {
            # A reviewer may not replace the operator's approved command list.
            $integrationCommands = @($config.integrationTestCommands)
            foreach ($command in $integrationCommands) { Assert-FactoryProjectCheck $command }
        } elseif ($publicationMode -eq 'direct') {
            $integrationCommands = @(Resolve-FactoryReviewCommands `
                -InputValue (Get-FactoryNestedValue -Target $reviewInput -Name "integrationTestCommands" -Default @()) `
                -ConfigValue (Get-FactoryNestedValue -Target $config -Name "integrationTestCommands" -Default @()) `
                -SavedValue (Get-FactoryNestedValue -Target $savedCommands -Name "integration" -Default @()) `
                -RepositoryRoot ([string]$context.repositoryRoot))
        }
        if ($publicationMode -eq 'direct' -and $integrationCommands.Count -eq 0) {
            if ($Mode -eq "operator-direct") {
                throw "Direct approval requires trusted integration test commands in private config or previously resolved review state."
            }
            throw "Approved review requires at least one integration test command."
        }
        $releaseCommands = @()
        if ($profile -and -not $developmentOnly -and $publicationMode -eq 'direct') {
            $releaseCommands = @($config.releaseTestCommands)
            if (-not $releaseCommands.Count) { $releaseCommands = @($integrationCommands) }
            foreach ($command in $releaseCommands) { Assert-FactoryProjectCheck $command }
        } elseif (-not $developmentOnly -and $publicationMode -eq 'direct') {
            $releaseCommands = @(Resolve-FactoryReviewCommands `
                -InputValue (Get-FactoryNestedValue -Target $reviewInput -Name "releaseTestCommands" -Default @()) `
                -ConfigValue (Get-FactoryNestedValue -Target $config -Name "releaseTestCommands" -Default @()) `
                -SavedValue (Get-FactoryNestedValue -Target $savedCommands -Name "release" -Default @()) `
                -RepositoryRoot ([string]$context.repositoryRoot))
            if ($releaseCommands.Count -eq 0) { $releaseCommands = @($integrationCommands) }
        }

        $developmentChecks = @()
        $developmentPostMergeChecks = @()
        $productionChecks = @()
        if ($publicationMode -in @('pr','pr-only')) {
            $developmentChecks = @((Get-FactoryNestedValue $publicationConfig 'developmentChecks' @()) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique)
            $developmentPostMergeChecks = @((Get-FactoryNestedValue $publicationConfig 'developmentPostMergeChecks' @()) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique)
            $productionChecks = @((Get-FactoryNestedValue $publicationConfig 'productionChecks' @()) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique)
        }

        $productionMode = if ($developmentOnly) { "development-only" } else { [string](Get-FactoryNestedValue -Target $config -Name "productionMode" -Default "merge-develop") }
        $allowsUnrelatedDevelopment = if ($developmentOnly) { $false } else { [bool]$config.allowUnrelatedDevelopCommitsToProduction }
        if (-not $developmentOnly) {
            if ($productionMode -notin @("merge-develop", "task-only")) {
                throw "Unsupported productionMode '$productionMode'."
            }
            if (($productionMode -eq "merge-develop") -ne $allowsUnrelatedDevelopment) {
                throw "productionMode '$productionMode' conflicts with allowUnrelatedDevelopCommitsToProduction=$allowsUnrelatedDevelopment. Use merge-develop/true or task-only/false."
            }
        }
        $integrationPlan = [pscustomobject][ordered]@{
            version = if ($handoff) { 3 } elseif ($publicationMode -eq 'pr') { 2 } else { 1 }
            taskId = $TaskId
            taskCommit = $reviewCommit
            taskCommits = @($series.commits)
            remote = $remote
            developmentBranch = $developmentBranch
            developmentBase = $developmentBase
            productionBranch = $productionBranch
            productionBase = $productionBase
            productionMode = $productionMode
            allowUnrelatedDevelopCommitsToProduction = $allowsUnrelatedDevelopment
            integrationTestCommands = @($integrationCommands)
            releaseTestCommands = @($releaseCommands)
            autoPushDevelopment = (-not $handoff -and ($publicationMode -eq 'pr' -or [bool]$config.autoPushDevelopment))
            autoPromoteToProduction = (-not $developmentOnly -and ($publicationMode -eq 'pr' -or [bool]$config.autoPromoteToProduction))
            publicationMode = $publicationMode
            developmentChecks = @($developmentChecks)
            productionChecks = @($productionChecks)
            createdAt = $now
            planHash = ""
        }
        if ($developmentPostMergeChecks.Count -gt 0 -and $productionBranch) {
            Set-FactoryProperty $integrationPlan 'developmentPostMergeChecks' @($developmentPostMergeChecks)
        }
        $integrationPlan.planHash = Get-FactoryIntegrationPlanHash -Plan $integrationPlan
    }

    $mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
    $state = Read-FactoryJson -Path ([string]$context.statePath)
    $task = Get-FactoryTask -State $state -TaskId $TaskId
    if ((Get-FactoryReviewTaskSnapshot $task | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 -Compress) -cne $taskSnapshot) {
        throw "Task '$TaskId' changed during review validation; retry the review."
    }
    if (((Read-FactoryJson -Path ([string]$context.configPath)) | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 -Compress) -cne $configSnapshot) {
        throw "Factory config changed during review validation; retry the review."
    }
    if ($ReviewerSnapshot) {
        $null = Assert-FactoryReviewReady $context $config $state $task ([bool]$Automatic)
        if ((Get-FactoryReviewSnapshot $config $state $task) -cne $ReviewerSnapshot -or
            (Read-FactoryReviewGit $worktree @('rev-parse','HEAD')) -cne $reviewCommit -or
            (Read-FactoryReviewGit $worktree @('branch','--show-current')) -cne $task.branch -or
            (Read-FactoryReviewGit $worktree @('status','--porcelain'))) { throw 'Review target changed before recording.' }
    }
    if ($null -ne $integrationPlan) {
        if ((Get-FactoryPublicationMode -Config $config -Task $task) -eq 'direct') {
            Set-FactoryProperty -Target $state.resolvedCommands -Name "integration" -Value @($integrationCommands)
        }
        if (-not $developmentOnly -and (Get-FactoryPublicationMode -Config $config -Task $task) -eq 'direct') {
            Set-FactoryProperty -Target $state.resolvedCommands -Name "release" -Value @($releaseCommands)
        }
    }

    Set-FactoryProperty -Target $task -Name "review" -Value ([pscustomobject]@{
        verdict = $verdict
        commit = $reviewCommit
        baseCommit = if ($null -ne $series) { [string]$series.baseCommit } elseif ($ReviewerSnapshot) { $ReviewerBase } else { '' }
        commits = if ($null -ne $series) { @($series.commits) } else { @() }
        summary = $summary
        riskNotes = @($riskNotes)
        humanCall = if ($verdict -eq "approved") { $humanCall } else { $null }
        reviewedAt = $now
        mode = $Mode
        integrationPlan = $integrationPlan
    })
    if ($projectChecks) { Set-FactoryProperty $task.review 'projectChecks' $projectChecks }
    if ($null -ne $testChanges) {
        Set-FactoryProperty $task.review 'changedTests' $testChanges.tests
        Set-FactoryProperty $task.review 'changedTestSupport' $testChanges.support
        Set-FactoryProperty $task.review 'changedCiConfig' $testChanges.ciConfig
    }
    if ($mirrorCheck) { Set-FactoryProperty $task.review 'publicMirrorCheck' $mirrorCheck }
    if ($ReviewerSnapshot) {
        Set-FactoryProperty $task.review 'runtime' $selectedReviewer.runtime
        Set-FactoryProperty $task.review 'model' $selectedReviewer.model
        Set-FactoryProperty $task.review 'automatic' ([bool]$Automatic)
    }
    $task.PSObject.Properties.Remove('reviewFailure')
    Set-FactoryProperty -Target $task -Name "approval" -Value $null
    Set-FactoryProperty -Target $task -Name "integration" -Value $null
    Set-FactoryProperty -Target $task -Name "production" -Value $null
    Set-FactoryProperty -Target $task -Name "cleanup" -Value $null
    Set-FactoryProperty -Target $task -Name "error" -Value $null
    $nextStatus = if ($verdict -eq 'approved' -and $publicationMode -eq 'local') { 'local-ready' } else { 'awaiting-review' }
    Set-FactoryProperty -Target $task -Name "status" -Value $nextStatus
    Set-FactoryProperty -Target $task -Name "updatedAt" -Value $now
    Set-FactoryProperty -Target $state -Name "updatedAt" -Value $now
    Write-FactoryJsonAtomic -Path ([string]$context.statePath) -Value $state
    Remove-Item -LiteralPath $resolvedReviewPath -Force

    $reviewOutput = [ordered]@{
        taskId = $TaskId
        status = [string]$task.status
        verdict = $verdict
        mode = $Mode
        commit = $reviewCommit
        summary = $summary
        riskNotes = @($riskNotes)
        humanCall = if ($verdict -eq "approved") { $humanCall } else { $null }
        planHash = if ($null -ne $integrationPlan) { [string]$integrationPlan.planHash } else { $null }
        integrationTestCommands = if ($null -ne $integrationPlan) { @($integrationPlan.integrationTestCommands) } else { @() }
        releaseTestCommands = if ($null -ne $integrationPlan) { @($integrationPlan.releaseTestCommands) } else { @() }
    }
    if ($reviewNotice) { $reviewOutput.notice = $reviewNotice }
    if ($mirrorCheck) { $reviewOutput.publicMirrorCheck = $mirrorCheck }
    if ($ReviewerSnapshot) { $reviewOutput.reviewer = $selectedReviewer }
} finally {
    Exit-FactoryMutex -Mutex $mutex
}
if ($verdict -eq 'approved' -and $publicationMode -in @('pr','pr-only') -and -not $DeferPr) {
    try {
        $opened = (& (Join-Path $PSScriptRoot 'open-task-pr.ps1') -Repository $context.repositoryRoot -TaskId $TaskId | Out-String).Trim()
        if (-not $opened) { throw 'PR opening returned no result.' }
        $reviewOutput.pr = $opened | ConvertFrom-Json -DateKind String
        if ($publicationMode -eq 'pr-only' -and [string]$reviewOutput.pr.status -eq 'open') { $reviewOutput.status = 'pr-checks' }
    } catch {
        # The review is durable. The scheduler retries opening the same PR.
        $reviewOutput.prError = $_.Exception.Message
    }
}
$reviewOutput | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30
