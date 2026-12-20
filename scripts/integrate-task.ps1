#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [string]$ClaudeCommand = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "factory-common.ps1")
# Publication is the factory's native pipeline, whoever started it.
Set-FactoryEventActor -Actor factory
. (Join-Path $PSScriptRoot 'quality-gates.ps1')
if (-not $ClaudeCommand) {
    $ClaudeCommand = if ($env:CLAUDE_FACTORY_CLAUDE_COMMAND) { $env:CLAUDE_FACTORY_CLAUDE_COMMAND } else { "claude" }
}

function Invoke-PipelineGit {
    param([string]$WorkingDirectory, [string[]]$Arguments, [string]$Failure)

    $result = Invoke-FactoryNativeProcess -Command "git" -Arguments (@("-C", $WorkingDirectory) + @($Arguments))
    if ([int]$result.exitCode -ne 0) {
        $detail = ([string]$result.output -replace '[\r\n\t]+', ' ').Trim()
        $suffix = if ($detail) { ": $detail" } else { "" }
        throw "$Failure$suffix"
    }
    return ([string]$result.stdout).Trim()
}

function Test-PipelineAncestor {
    param([string]$RepositoryRoot, [string]$Ancestor, [string]$Descendant)

    $result = Invoke-FactoryNativeProcess -Command "git" -Arguments @("-C", $RepositoryRoot, "merge-base", "--is-ancestor", $Ancestor, $Descendant)
    return [int]$result.exitCode -eq 0
}

function Copy-PipelineIgnoredFiles {
    param($Config, [string]$RepositoryRoot, [string]$Destination)

    foreach ($relative in @($Config.copyIgnoredFiles)) {
        if (-not [string]$relative) { continue }
        $source = Join-Path $RepositoryRoot ([string]$relative)
        if (-not (Test-Path -LiteralPath $source)) { continue }
        $ignored = Invoke-FactoryNativeProcess -Command "git" -Arguments @("-C", $RepositoryRoot, "check-ignore", "-q", "--", [string]$relative)
        if ([int]$ignored.exitCode -ne 0) { continue }
        $target = Join-Path $Destination ([string]$relative)
        $parent = Split-Path -Parent $target
        if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $source -Destination $target -Recurse -Force
        if ((Split-Path -Leaf $target) -like '.env*') { Protect-FactoryEnvironmentFile -Config $Config -Path $target }
    }
}

function Reset-PipelineWorktree {
    param(
        [string]$RepositoryRoot,
        [string]$WorktreeRoot,
        [ValidateSet("integrator", "release")][string]$Scope,
        [string]$BaseCommit,
        $Config,
        [string]$LogDirectory = ''
    )

    $path = [IO.Path]::GetFullPath((Join-Path $WorktreeRoot "factory-$Scope"))
    $expectedRoot = [IO.Path]::GetFullPath($WorktreeRoot).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $path.StartsWith($expectedRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to prepare $Scope worktree outside '$WorktreeRoot'."
    }
    $registered = @(& git -C $RepositoryRoot worktree list --porcelain 2>$null | Where-Object { $_ -like "worktree *" } | ForEach-Object { [IO.Path]::GetFullPath($_.Substring(9)) })
    $isRegistered = @($registered | Where-Object { Test-FactorySamePath -Left $_ -Right $path }).Count -gt 0
    if ($isRegistered) {
        if (-not (Test-Path -LiteralPath $path -PathType Container)) {
            throw "Registered $Scope worktree is missing: $path"
        }
        $actualRoot = Invoke-PipelineGit -WorkingDirectory $path -Arguments @("rev-parse", "--show-toplevel") -Failure "Cannot inspect $Scope worktree"
        if (-not (Test-FactorySamePath -Left $actualRoot -Right $path)) {
            throw "Refusing to reset unexpected $Scope checkout '$actualRoot'."
        }
        $null = Invoke-PipelineGit -WorkingDirectory $path -Arguments @("reset", "--hard", $BaseCommit) -Failure "Could not reset $Scope worktree"
        $null = Invoke-PipelineGit -WorkingDirectory $path -Arguments @("clean", "-fd") -Failure "Could not clean $Scope worktree"
    } else {
        if (Test-Path -LiteralPath $path) {
            throw "Unregistered directory blocks the $Scope worktree path: $path"
        }
        $null = Invoke-PipelineGit -WorkingDirectory $RepositoryRoot -Arguments @("worktree", "add", "--detach", $path, $BaseCommit) -Failure "Could not create $Scope worktree"
    }
    Copy-PipelineIgnoredFiles -Config $Config -RepositoryRoot $RepositoryRoot -Destination $path
    $null = @(Sync-FactoryWorktreeDependencies -Config $config -Worktree $path -LogDirectory $LogDirectory)
    return $path
}

function New-PipelineMergeMessage {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [Parameter(Mandatory = $true)][string]$TaskCommit,
        [Parameter(Mandatory = $true)][string]$TargetBranch,
        [string]$Promoting = ""
    )

    $taskId = [string](Get-FactoryNestedValue -Target $Task -Name "id" -Default "")
    if (-not $taskId) { throw "Cannot build a pipeline merge message without a task id." }
    $title = @(
        [regex]::Split([string](Get-FactoryNestedValue -Target $Task -Name "title" -Default ""), '\r?\n') |
            ForEach-Object { ([string]$_).Trim() } |
            Where-Object { $_ }
    ) | Select-Object -First 1
    $source = Get-FactoryNestedValue -Target $Task -Name "source"
    $adapter = [string](Get-FactoryNestedValue -Target $source -Name "adapter" -Default "")
    $sourceId = [string](Get-FactoryNestedValue -Target $source -Name "id" -Default $taskId)
    $taskUrl = [string](Get-FactoryNestedValue -Target $source -Name "suppliedUrl" -Default "")
    if (-not $taskUrl) { $taskUrl = [string](Get-FactoryNestedValue -Target $Task -Name "url" -Default "") }
    $shortCommit = $TaskCommit.Substring(0, [Math]::Min(7, $TaskCommit.Length))

    $lines = New-Object Collections.Generic.List[string]
    $lines.Add("Merge task $taskId into $TargetBranch")
    $lines.Add("")
    if ($title) {
        $lines.Add([string]$title)
        $lines.Add("")
    }
    if ($Promoting) { $lines.Add("Promoting: $Promoting") }
    if ($adapter -eq "local") {
        $lines.Add("Source:  local / $sourceId")
    } elseif ($taskUrl -and -not $taskUrl.StartsWith("factory://", [StringComparison]::OrdinalIgnoreCase)) {
        $taskLabel = if ($Promoting) { "Task:      " } else { "Task:    " }
        $lines.Add("$taskLabel$taskUrl")
    }
    $commitLabel = if ($Promoting) { "Commit:    " } else { "Commit:  " }
    $lines.Add("$commitLabel$shortCommit")
    return $lines -join [Environment]::NewLine
}

function Invoke-PipelineMerge {
    param([string]$Worktree, [string]$Commit, [string]$Label, [string]$Message)

    $messagePath = Join-Path ([IO.Path]::GetTempPath()) "factory-merge-message-$([Guid]::NewGuid().ToString('N')).txt"
    try {
        [IO.File]::WriteAllText($messagePath, $Message + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
        $merge = Invoke-FactoryNativeProcess -Command "git" -Arguments @(
            "-c", "commit.gpgsign=false", "-C", $Worktree,
            "merge", "--no-ff", "--no-edit", "-F", $messagePath, $Commit
        )
        if ([int]$merge.exitCode -ne 0) {
            $conflicts = [string](Invoke-FactoryNativeProcess -Command "git" -Arguments @("-C", $Worktree, "diff", "--name-only", "--diff-filter=U")).stdout
            $null = Invoke-FactoryNativeProcess -Command "git" -Arguments @("-C", $Worktree, "merge", "--abort")
            $detail = if ($conflicts) { " conflict in $($conflicts -replace '[\r\n]+', ', ')." } else { " $([string]$merge.output)" }
            throw "$Label merge failed.$detail"
        }
    } finally {
        Remove-Item -LiteralPath $messagePath -Force -ErrorAction SilentlyContinue
    }
    return Invoke-PipelineGit -WorkingDirectory $Worktree -Arguments @("rev-parse", "HEAD") -Failure "Cannot resolve $Label merge commit"
}

function Start-PipelineCheckSet {
    param(
        [ValidateSet("integrator", "release")][string]$Scope,
        [string]$Worktree,
        [object[]]$Commands
    )

    $safeTaskId = ConvertTo-FactoryTaskArtifactName -TaskId $TaskId
    $inputPath = Join-Path ([string]$context.sessionsPath) "$safeTaskId.$Scope-checks.$([Guid]::NewGuid().ToString('N')).json"
    Write-FactoryJsonAtomic -Path $inputPath -Value ([pscustomobject][ordered]@{
        version = 1
        taskId = $TaskId
        scope = $Scope
        commands = @($Commands | ForEach-Object { [string]$_ })
    })

    $resolvedPowerShell = Get-Command pwsh -ErrorAction Stop
    $executable = if ([string]$resolvedPowerShell.Source) { [string]$resolvedPowerShell.Source } else { [string]$resolvedPowerShell.Path }
    $arguments = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "run-pipeline-check-set.ps1"),
        "-Repository", [string]$context.repositoryRoot,
        "-Scope", $Scope,
        "-WorkingDirectory", $Worktree,
        "-CommandsPath", $inputPath
    )
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $executable
    $startInfo.Arguments = (@($arguments | ForEach-Object { ConvertTo-FactoryWindowsArgument -Value ([string]$_) }) -join ' ')
    $startInfo.WorkingDirectory = [string]$context.repositoryRoot
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $utf8 = New-Object Text.UTF8Encoding($false)
    if ($null -ne $startInfo.PSObject.Properties["StandardOutputEncoding"]) { $startInfo.StandardOutputEncoding = $utf8 }
    if ($null -ne $startInfo.PSObject.Properties["StandardErrorEncoding"]) { $startInfo.StandardErrorEncoding = $utf8 }

    $process = New-Object Diagnostics.Process
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) { throw "Failed to start parallel $Scope checks." }
        return [pscustomobject]@{
            scope = $Scope
            inputPath = $inputPath
            process = $process
            stdoutTask = $process.StandardOutput.ReadToEndAsync()
            stderrTask = $process.StandardError.ReadToEndAsync()
        }
    } catch {
        $process.Dispose()
        Remove-Item -LiteralPath $inputPath -Force -ErrorAction SilentlyContinue
        throw
    }
}

function Complete-PipelineCheckSet {
    param([Parameter(Mandatory = $true)]$Handle)

    $Handle.process.WaitForExit()
    $stdout = ([string]$Handle.stdoutTask.Result).Trim()
    $stderr = ([string]$Handle.stderrTask.Result).Trim()
    if ([int]$Handle.process.ExitCode -ne 0) {
        $detail = @($stdout, $stderr) | Where-Object { $_ }
        throw "Parallel $($Handle.scope) check runner failed with code $($Handle.process.ExitCode): $($detail -join ' ')"
    }
    if (-not $stdout) { throw "Parallel $($Handle.scope) check runner returned no data." }
    try {
        return $stdout | ConvertFrom-Json -DateKind String
    } catch {
        throw "Parallel $($Handle.scope) check runner returned invalid JSON."
    }
}

function Close-PipelineCheckSet {
    param($Handle)

    if ($null -eq $Handle) { return }
    try {
        if (-not $Handle.process.HasExited) {
            $Handle.process.Kill()
            $Handle.process.WaitForExit()
        }
    } catch {
        # Best-effort child cleanup; the original pipeline error remains authoritative.
    } finally {
        $Handle.process.Dispose()
        Remove-Item -LiteralPath ([string]$Handle.inputPath) -Force -ErrorAction SilentlyContinue
    }
}

function Assert-PipelineApproval {
    param([string]$ExpectedStatus)

    $current = Get-FactoryTask (Read-FactoryJson $context.statePath) $TaskId
    if ($current.status -cne $ExpectedStatus -or $current.commit -cne $taskCommit -or
        [string](Get-FactoryNestedValue $current 'runId') -cne [string](Get-FactoryNestedValue $task 'runId') -or
        (Get-FactoryPublicationMode $config $current) -ne 'direct' -or (Get-FactoryNestedValue $current 'pr') -or
        $current.branch -cne $task.branch -or $current.worktree -cne $task.worktree -or
        (Get-FactoryNestedValue $current.workerResult 'commit') -cne $taskCommit -or
        ($current.approval | ConvertTo-Json -Depth 20 -Compress) -cne $approvalSnapshot -or
        (Get-FactoryPublicationReviewHash $current) -cne $reviewHash -or
        (Assert-FactoryIntegrationPlan $current.review.integrationPlan $TaskId $taskCommit) -cne $planHash) {
        throw 'Task run, review or approval changed before publication. Run review again.'
    }
    $head = Invoke-PipelineGit $current.worktree @('rev-parse','HEAD') 'Cannot verify final worker HEAD'
    $branch = Invoke-PipelineGit $current.worktree @('branch','--show-current') 'Cannot verify final worker branch'
    $dirty = Invoke-PipelineGit $current.worktree @('status','--porcelain') 'Cannot verify final worker checkout'
    if ($head -cne $taskCommit -or $branch -cne $task.branch -or $dirty) {
        throw 'Worker checkout changed before publication. Run review again.'
    }
}

function Get-PipelineTips {
    $null = Invoke-PipelineGit $repositoryRoot (@('fetch', $remote) + $pipelineBranches) 'Could not refresh pipeline branches'
    $development = Invoke-PipelineGit $repositoryRoot @('rev-parse',"refs/remotes/$remote/$developmentBranch") 'Cannot resolve development'
    $production = if ($developmentOnly) { '' } else {
        Invoke-PipelineGit $repositoryRoot @('rev-parse',"refs/remotes/$remote/$productionBranch") 'Cannot resolve production'
    }
    return [pscustomobject]@{ development = $development; production = $production }
}

function Confirm-PipelineAdvance {
    param([string]$Branch, [string]$Approved, [string]$Actual, [string]$Previous, [string]$Source)

    if ($Actual -ceq $Previous -and $Actual -ceq $Approved) { return }
    $advance = Get-FactoryPublicationAdvance $repositoryRoot $task $plan $Branch $Approved $Actual $Previous
    Set-FactoryProperty $advance 'attempt' $advanceRound
    if ($Actual -cne $Previous) { $advances.Add($advance) }
    if ($advance.overlappingPaths.Count) {
        # Explain an actual merge conflict as well as a shared path, without
        # staging an unapproved merge or relying on Git's translated messages.
        $probe = Invoke-FactoryNativeProcess git @('-C',$repositoryRoot,'merge-tree','--write-tree','--name-only','--no-messages','-z',$Actual,$Source) -TimeoutSeconds 30
        if ($probe.exitCode -eq 1) {
            $conflicts = @($probe.stdout.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries) | Select-Object -Skip 1)
            if ($conflicts.Count) { $advance.reason += ". conflict in $($conflicts -join ', ')" }
        }
    }
    if ($advance.reason) {
        throw "Remote branch tips moved after review. $Branch $($advance.reason). Run sync and review again before go."
    }
    if ($advanceRound -gt 3) {
        $advance.reason = 'limit of 3 clean base advances per GO exceeded'
        $target = if ($Branch -ceq $developmentBranch) { 'Development' } else { 'Production' }
        throw "$target moved while publication checks were running. $Branch $($advance.reason). Run sync and review again."
    }
    return $advance
}

function Set-PipelineAdvanceAudit {
    param($Audit)

    if ($null -eq $Audit -or -not $advances.Count) { return }
    Set-FactoryProperty $Audit 'baseAdvances' $advances.ToArray()
    Set-FactoryProperty $Audit 'approvedAt' (Get-FactoryNestedValue $approval 'approvedAt')
}

function Push-PipelineCandidate {
    param([string]$Worktree, [string]$Branch, [string]$Candidate, [string]$Base)

    if ((Invoke-PipelineGit $Worktree @('rev-parse','HEAD') 'Cannot verify the tested candidate') -cne $Candidate) {
        throw "Tested candidate changed before push to $Branch."
    }
    $run = Invoke-FactoryNativeProcess git @("-C", $Worktree, "push", "--porcelain", $remote, "HEAD:$Branch") -Environment @{ LC_ALL = 'C' }
    if ($run.exitCode -eq 0) { return }
    # Only a stale ref rejection can restart checks. Never retry auth, hooks,
    # transport errors or an ambiguous push that already published this SHA.
    # Git 2.56 reports a failed compare-and-swap as "incorrect old value provided".
    if ($run.stdout -match '(?m)^!\t[^\t]+\t\[(?:remote )?rejected\] \((?:fetch first|non-fast-forward|failed to update ref|incorrect old value provided)\)') {
        $fresh = Get-PipelineTips
        $tip = if ($Branch -ceq $developmentBranch) { $fresh.development } else { $fresh.production }
        if ($tip -cne $Base -and $tip -cne $Candidate -and -not (Test-PipelineAncestor $repositoryRoot $Candidate $tip)) {
            return $fresh
        }
    }
    throw "Push to $remote/$Branch was rejected. Inspect the remote and publication permissions."
}

function Get-PipelineSourceWait {
    param([string]$BaseCommit)

    $issue = Get-FactorySourcePublicationIssue $context $plan $BaseCommit
    if ($null -eq $issue) { return }
    if ($pipelineClaimed) {
        $audit = if ($integrationAudit) { $integrationAudit } else {
            [pscustomobject]@{ status = 'source-unpublished'; taskCommit = $taskCommit; baseCommit = $BaseCommit }
        }
        Set-PipelineAdvanceAudit $audit
        Update-PipelineTask -Status 'approved' -ErrorText $issue.reason -IntegrationValue $audit -ProductionValue $productionAudit `
            -ExpectedStatuses @('integrating') -ExpectedPlanHash $planHash
    }
    [ordered]@{ taskId = $TaskId; status = 'source-unpublished'; error = $issue.reason; next = $issue.command }
}

function Update-PipelineTask {
    param(
        [string]$Status,
        [string]$ErrorText,
        $IntegrationValue,
        $ProductionValue,
        $CleanupValue,
        [bool]$ClearApproval = $false,
        [string[]]$ExpectedStatuses = @(),
        [string]$ExpectedPlanHash = "",
        [switch]$PreserveRecordedCleanupFailure
    )

    $lock = $null
    try {
        $lock = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
        $currentState = Read-FactoryJson -Path ([string]$context.statePath)
        $currentTask = Get-FactoryTask -State $currentState -TaskId $TaskId
        if ([string]$currentTask.commit -ne $taskCommit) {
            throw "Task '$TaskId' commit changed while its native pipeline was running."
        }
        if ($ExpectedStatuses.Count -gt 0 -and [string]$currentTask.status -notin $ExpectedStatuses) {
            throw "Task '$TaskId' moved to '$($currentTask.status)' before the native pipeline could claim it."
        }
        if ($ExpectedPlanHash) {
            $currentApproval = Get-FactoryNestedValue -Target $currentTask -Name "approval"
            if ($null -eq $currentApproval -or [string]$currentApproval.planHash -ne $ExpectedPlanHash) {
                throw "Task '$TaskId' approval changed before the native pipeline could claim it."
            }
        }
        if ($Status) { Set-FactoryProperty -Target $currentTask -Name "status" -Value $Status }
        Set-FactoryProperty -Target $currentTask -Name "error" -Value $(if ($ErrorText) { $ErrorText } else { $null })
        if ($null -ne $IntegrationValue) { Set-FactoryProperty -Target $currentTask -Name "integration" -Value $IntegrationValue }
        if ($null -ne $ProductionValue) { Set-FactoryProperty -Target $currentTask -Name "production" -Value $ProductionValue }
        $recordedCleanup = Get-FactoryNestedValue -Target $currentTask -Name "cleanup"
        $hasRecordedCleanupFailure = (
            $PreserveRecordedCleanupFailure -and
            [string](Get-FactoryNestedValue -Target $recordedCleanup -Name "status" -Default "") -eq "failed" -and
            [string](Get-FactoryNestedValue -Target $recordedCleanup -Name "taskCommit" -Default "") -eq $taskCommit
        )
        if ($null -ne $CleanupValue -and -not $hasRecordedCleanupFailure) {
            Set-FactoryProperty -Target $currentTask -Name "cleanup" -Value $CleanupValue
        }
        if ($ClearApproval) { Set-FactoryProperty -Target $currentTask -Name "approval" -Value $null }
        $now = Get-FactoryUtcTimestamp
        Set-FactoryProperty -Target $currentTask -Name "updatedAt" -Value $now
        Set-FactoryProperty -Target $currentState -Name "updatedAt" -Value $now
        Write-FactoryJsonAtomic -Path ([string]$context.statePath) -Value $currentState
    } finally {
        Exit-FactoryMutex -Mutex $lock
    }
}

$context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository -Initialize) |
    ConvertFrom-Json -DateKind String
$config = Read-FactoryJson -Path ([string]$context.configPath)
. (Join-Path $PSScriptRoot "publication-ci.ps1")
# Pending CI is not a publication lock. A known failure is, and leaves queued
# approval intact while workers continue. This is outside the test/state locks.
$ci = Sync-FactoryPublicationCi -Context $context
if ($ci.blocked) {
    [ordered]@{ taskId = $TaskId; status = "ci-blocked"; next = "factory ci"
        error = $ci.error; blockingCommits = @($ci.blocking | ForEach-Object { $_.sha }) } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
    return
}
$initialState = Read-FactoryJson -Path ([string]$context.statePath)
$task = Get-FactoryTask -State $initialState -TaskId $TaskId
if ($null -ne (Get-FactoryNestedValue $task 'pr')) {
    throw "Task '$TaskId' has a pilot PR claim and cannot use direct branch publication."
}
$taskCommit = [string]$task.commit
$currentStage = "validation"
$developmentPublished = $false
$integrationAudit = $null
$productionAudit = $null
$cleanupAudit = $null
$script:LastCheckResults = @()
$advances = [Collections.Generic.List[object]]::new()
if ((Get-FactoryPublicationMode $config $task) -ne 'direct') { throw 'Direct integration requires a direct task.' }
$mayUpdateState = [string]$task.status -eq "approved"
$claimAttempted = $false
$pipelineClaimed = $false
$testLeaseToken = ""

try {
    if ([string]$task.status -ne "approved") { throw "Task '$TaskId' is '$($task.status)', not approved." }
    $review = Get-FactoryNestedValue -Target $task -Name "review"
    $approval = Get-FactoryNestedValue -Target $task -Name "approval"
    $plan = Get-FactoryNestedValue -Target $review -Name "integrationPlan"
    if (Test-FactoryTaskRequiresFreshReview -Task $task) {
        throw "Task '$TaskId' has a failed publication attempt. Run review again before go."
    }
    if ($null -eq $review -or [string]$review.verdict -ne "approved" -or [string]$review.commit -ne $taskCommit) {
        throw "Task '$TaskId' has no approved review for '$taskCommit'."
    }
    if ([int](Get-FactoryNestedValue $plan 'version' 1) -ne 1) { throw 'Direct integration requires a direct plan.' }
    $planHash = Assert-FactoryIntegrationPlan -Plan $plan -TaskId $TaskId -Commit $taskCommit
    if ($null -eq $approval -or [string]$approval.commit -ne $taskCommit -or [string]$approval.planHash -ne $planHash) {
        throw "Task '$TaskId' approval does not match its immutable review plan."
    }
    $approvalSnapshot = $approval | ConvertTo-Json -Depth 20 -Compress
    $reviewHash = Get-FactoryPublicationReviewHash $task
    if ($approval.PSObject.Properties['reviewHash'] -and $approval.reviewHash -cne $reviewHash) {
        throw "Task '$TaskId' review or reviewer changed after GO. Run review again."
    }
    $productionBranch = ([string]$plan.productionBranch).Trim()
    $ciRepository = Get-FactoryCiRepository -Context $context -Config $config -Remote ([string]$plan.remote)
    $developmentOnly = -not [bool]$productionBranch
    if (-not [bool]$plan.autoPushDevelopment) {
        throw "Task '$TaskId' plan does not authorize the development push."
    }
    if (-not $developmentOnly -and -not [bool]$plan.autoPromoteToProduction) {
        throw "Task '$TaskId' plan does not authorize the configured production push."
    }
    if (-not (Test-Path -LiteralPath ([string]$task.worktree) -PathType Container)) { throw "Worker worktree is missing." }
    $workerHead = Invoke-PipelineGit -WorkingDirectory ([string]$task.worktree) -Arguments @("rev-parse", "HEAD") -Failure "Cannot inspect worker HEAD"
    $workerBranch = Invoke-PipelineGit -WorkingDirectory ([string]$task.worktree) -Arguments @("branch", "--show-current") -Failure "Cannot inspect worker branch"
    $workerDirty = [string](Invoke-FactoryNativeProcess -Command "git" -Arguments @("-C", [string]$task.worktree, "status", "--porcelain")).stdout
    if ($workerHead -ne $taskCommit -or $workerBranch -ne [string]$task.branch -or $workerDirty) {
        throw "Worker checkout no longer matches the approved commit and branch."
    }
    if (-not (Test-FactoryMergeGate -Context $context -Config $config -Task $task)) {
        [ordered]@{ taskId = $TaskId; status = 'merge-gate'; commit = $taskCommit; next = "factory merge $TaskId --yes" } | ConvertTo-Json -EscapeHandling EscapeHtml
        return
    }
    # Leave the test lane free while the operator publishes Factory main.
    $sourceWait = Get-PipelineSourceWait
    if ($sourceWait) { $sourceWait | ConvertTo-Json -EscapeHandling EscapeHtml; return }
    $currentStage = 'security'
    $security = Invoke-FactorySecurityCheck -Config $config -Repository ([string]$context.repositoryRoot) -Worktree ([string]$task.worktree)
    Save-FactoryGateProperty -Context $context -Task $task -Name 'security' -Value $security
    if ($security.exitCode -ne 0) { $currentStage = 'security'; throw "Security: $($security.summary)" }
    $currentStage = 'validation'

    $leaseRun = Invoke-FactoryNativeProcess -Command "pwsh" -Arguments @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "test-lease.ps1"),
        "-Action", "acquire", "-Repository", [string]$context.repositoryRoot,
        "-TaskId", $TaskId, "-Phase", "integration", "-OwnerPid", [string]$PID
    )
    if ([int]$leaseRun.exitCode -ne 0) {
        throw "Could not acquire the publication test lease: $([string]$leaseRun.output)"
    }
    try {
        $lease = ([string]$leaseRun.stdout).Trim() | ConvertFrom-Json -DateKind String
        $testLeaseToken = [string]$lease.token
    } catch {
        throw "Test lease acquire returned invalid JSON."
    }
    if (-not $testLeaseToken) { throw "Test lease acquire returned no ownership token." }

    $currentStage = "integration"
    $claimAttempted = $true
    Update-PipelineTask `
        -Status "integrating" `
        -ErrorText "" `
        -IntegrationValue ([pscustomobject]@{
            status = "running"; taskCommit = $taskCommit; baseCommit = [string]$plan.developmentBase; startedAt = Get-FactoryUtcTimestamp
        }) `
        -ProductionValue $null `
        -ExpectedStatuses @("approved") `
        -ExpectedPlanHash $planHash
    $pipelineClaimed = $true

    $remote = [string]$plan.remote
    $developmentBranch = [string]$plan.developmentBranch
    $repositoryRoot = [string]$context.repositoryRoot
    $pipelineBranches = @($developmentBranch)
    if (-not $developmentOnly) { $pipelineBranches += $productionBranch }
    $advanceRound = 0
    $remoteDevelopment = [string]$plan.developmentBase
    $remoteProduction = [string]$plan.productionBase
    # A CI, merge-gate or source wait can resume the same GO on another tick.
    $prior = Get-FactoryNestedValue $task 'integration'
    if ((Get-FactoryNestedValue $prior 'approvedAt') -and $prior.approvedAt -ceq $approval.approvedAt) {
        foreach ($entry in @(Get-FactoryNestedValue $prior 'baseAdvances' @())) {
            if ($entry.taskCommit -cne $taskCommit -or $entry.planHash -cne $planHash) { throw 'Advance audit does not match approval.' }
            $advances.Add($entry)
            $advanceRound = [Math]::Max($advanceRound, [int]$entry.attempt)
            if ($entry.branch -ceq $developmentBranch) { $remoteDevelopment = $entry.actualBase }
            if ($entry.branch -ceq $productionBranch) { $remoteProduction = $entry.actualBase }
        }
    }
    $tips = Get-PipelineTips

    $dependencyLogDirectory = Join-Path $context.sessionsPath 'dependency-logs'
    $releaseAttempts = 0
    while ($true) {
        $script:LastCheckResults = @()
        $currentStage = if ($developmentPublished) { 'production' } else { 'integration' }
        Assert-PipelineApproval $(if ($developmentPublished) { 'production' } else { 'integrating' })
        if (-not $developmentPublished) {
            $sourceWait = Get-PipelineSourceWait $tips.development
            if ($sourceWait) { $sourceWait | ConvertTo-Json -EscapeHandling EscapeHtml; return }
        } elseif ($tips.development -cne $integrationMerge) {
            throw 'Development moved after its tested candidate was published; production was not pushed.'
        }
        if ((-not $developmentPublished -and $tips.development -cne $remoteDevelopment) -or $tips.production -cne $remoteProduction) {
            $advanceRound++
        }

        if (-not $developmentPublished) {
            $devAdvance = Confirm-PipelineAdvance $developmentBranch $plan.developmentBase $tips.development $remoteDevelopment $taskCommit
            $remoteDevelopment = $tips.development
            $integrator = Reset-PipelineWorktree $repositoryRoot $context.worktreeRoot integrator $remoteDevelopment $config $dependencyLogDirectory
            $integrationMessage = New-PipelineMergeMessage $task $taskCommit $developmentBranch
            $integrationMerge = Invoke-PipelineMerge $integrator $taskCommit Development $integrationMessage
            $integrationMirror = Assert-FactoryPublicSnapshot $repositoryRoot $remoteDevelopment $integrationMerge
            if ($devAdvance) { $devAdvance.approvalCarriedForward = $true }
            $null = @(Sync-FactoryWorktreeDependencies -Config $config -Worktree $integrator -LogDirectory $dependencyLogDirectory)
        } else {
            # A late production race cannot authorize a second development push.
            $integrator = Reset-PipelineWorktree $repositoryRoot $context.worktreeRoot integrator $integrationMerge $config $dependencyLogDirectory
        }
        if (-not $developmentOnly) {
            $currentStage = 'production'
            $productionSource = if ($plan.productionMode -eq 'task-only') { $taskCommit } else { $integrationMerge }
            $prodAdvance = Confirm-PipelineAdvance $productionBranch $plan.productionBase $tips.production $remoteProduction $productionSource
            $remoteProduction = $tips.production
            $release = Reset-PipelineWorktree $repositoryRoot $context.worktreeRoot release $remoteProduction $config $dependencyLogDirectory
            $promoting = if ($plan.productionMode -eq 'task-only') { "this task's commit only" } else { "$developmentBranch (may include commits from other tasks)" }
            $productionMessage = New-PipelineMergeMessage $task $taskCommit $productionBranch $promoting
            $releaseMerge = Invoke-PipelineMerge $release $productionSource Production $productionMessage
            $releaseMirror = Assert-FactoryPublicSnapshot $repositoryRoot $remoteProduction $releaseMerge
            if ($prodAdvance) { $prodAdvance.approvalCarriedForward = $true }
            $null = @(Sync-FactoryWorktreeDependencies -Config $config -Worktree $release -LogDirectory $dependencyLogDirectory)
            $releaseAttempts++
        }

        $integrationCheckHandle = $null
        $releaseCheckHandle = $null
        try {
            $integrationCheckHandle = Start-PipelineCheckSet -Scope integrator -Worktree $integrator -Commands @($plan.integrationTestCommands)
            if (-not $developmentOnly) {
                $releaseCheckHandle = Start-PipelineCheckSet -Scope release -Worktree $release -Commands @($plan.releaseTestCommands)
            }
            $currentStage = "integration"
            $integrationCheckSet = Complete-PipelineCheckSet -Handle $integrationCheckHandle
            if (-not $developmentOnly) {
                $currentStage = "production"
                $releaseCheckSet = Complete-PipelineCheckSet -Handle $releaseCheckHandle
            }
        } finally {
            Close-PipelineCheckSet -Handle $integrationCheckHandle
            Close-PipelineCheckSet -Handle $releaseCheckHandle
        }
        $integrationTests = @($integrationCheckSet.tests)
        $releaseTests = if ($developmentOnly) { @() } else { @($releaseCheckSet.tests) }
        if ($developmentPublished) {
            $integrationAudit.tests = @($integrationTests)
            $integrationAudit.validatedAt = Get-FactoryUtcTimestamp
        } else {
            $integrationAudit = [pscustomobject]@{
                status = "validated"
                taskCommit = $taskCommit
                baseCommit = $remoteDevelopment
                mergeCommit = $integrationMerge
                isolatedTestSetup = Get-FactoryNestedValue -Target $integrationCheckSet -Name "setup"
                tests = @($integrationTests)
                checksParallel = (-not $developmentOnly)
                validatedAt = Get-FactoryUtcTimestamp
            }
        }
        if ($integrationMirror) { Set-FactoryProperty $integrationAudit 'publicMirrorCheck' $integrationMirror }
        Set-PipelineAdvanceAudit $integrationAudit
        if (-not [bool]$integrationCheckSet.success) {
            $currentStage = "integration"
            $script:LastCheckResults = @($integrationTests)
            $failureMessage = [string]$integrationCheckSet.failure
            throw $failureMessage
        }
        if (-not $developmentOnly -and -not [bool]$releaseCheckSet.success) {
            $currentStage = "production"
            $script:LastCheckResults = @($releaseTests)
            $failureMessage = [string]$releaseCheckSet.failure
            throw $failureMessage
        }
        # Enforce the security gate again after native tests, immediately before
        # publication. Neither scan saves or relays raw scanner output.
        $currentStage = 'security'
        $security = Invoke-FactorySecurityCheck -Config $config -Repository ([string]$context.repositoryRoot) -Worktree ([string]$task.worktree)
        Save-FactoryGateProperty -Context $context -Task $task -Name 'security' -Value $security
        if ($security.exitCode -ne 0) { throw "Security: $($security.summary)" }
        $currentStage = 'integration'
        if (-not $developmentOnly) {
            $productionAudit = [pscustomobject]@{
                status = "validated"
                mode = [string]$plan.productionMode
                taskCommit = $taskCommit
                baseCommit = $remoteProduction
                sourceCommit = $productionSource
                mergeCommit = $releaseMerge
                isolatedTestSetup = Get-FactoryNestedValue -Target $releaseCheckSet -Name "setup"
                tests = @($releaseTests)
                checksParallel = $true
                validatedAt = Get-FactoryUtcTimestamp
            }
            if ($releaseMirror) { Set-FactoryProperty $productionAudit 'publicMirrorCheck' $releaseMirror }
        }

        if (-not $developmentPublished) {
            # Checks may have taken minutes. Refresh failure evidence, but never wait
            # for a workflow to finish. Preserve approval when a prior push has gone red.
            if (-not (Test-FactoryMergeGate -Context $context -Config $config -Task $task)) {
                Update-PipelineTask -Status 'approved' -ErrorText '' -IntegrationValue $integrationAudit -ProductionValue $productionAudit
                [ordered]@{ taskId = $TaskId; status = 'merge-gate'; next = "factory merge $TaskId --yes" } | ConvertTo-Json -EscapeHandling EscapeHtml
                return
            }
            $ci = Sync-FactoryPublicationCi -Context $context
            if ($ci.blocked) {
                Update-PipelineTask -Status "approved" -ErrorText "Publication waits for a CI failure decision: factory ci" -IntegrationValue $integrationAudit -ProductionValue $productionAudit
                [ordered]@{ taskId = $TaskId; status = "ci-blocked"; next = "factory ci"
                    error = $ci.error; blockingCommits = @($ci.blocking | ForEach-Object { $_.sha }) } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
                return
            }
            $currentStage = "integration"
            $script:LastCheckResults = @($integrationTests)
            $tips = Get-PipelineTips
            if ($tips.development -cne $remoteDevelopment -or $tips.production -cne $remoteProduction) { continue }
            Assert-PipelineApproval 'integrating'
            $sourceWait = Get-PipelineSourceWait $tips.development
            if ($sourceWait) { $sourceWait | ConvertTo-Json -EscapeHandling EscapeHtml; return }
            $race = Push-PipelineCandidate $integrator $developmentBranch $integrationMerge $remoteDevelopment
            if ($race) { $tips = $race; continue }
            $developmentPublished = $true
            Register-FactoryCiPublication -Context $context -Task $task -Slug $ciRepository -Branch $developmentBranch -Sha $integrationMerge
            $tips = Get-PipelineTips
            $publishedDevelopment = $tips.development
            if ($publishedDevelopment -ne $integrationMerge -or -not (Test-PipelineAncestor -RepositoryRoot $repositoryRoot -Ancestor $taskCommit -Descendant "$remote/$developmentBranch")) {
                throw "Published development does not match the tested integration candidate."
            }
            $integrationAudit.status = "published"
            $integrationAudit.mergeCommit = $publishedDevelopment
            Set-FactoryProperty -Target $integrationAudit -Name "publishedAt" -Value (Get-FactoryUtcTimestamp)
            Set-FactoryProperty -Target $integrationAudit -Name "summary" -Value "Approved commit was published to $remote/$developmentBranch after its integration checks passed."
            $sourceCheckout = Sync-FactorySourceCheckout $context $plan $publishedDevelopment
            if ($sourceCheckout) { Set-FactoryProperty $integrationAudit 'sourceCheckout' $sourceCheckout }
            if ($developmentOnly) { break }
            $currentStage = 'production'
            $productionAudit.status = 'ready-to-push'
            Update-PipelineTask -Status 'production' -ErrorText '' -IntegrationValue $integrationAudit -ProductionValue $productionAudit
            if ($tips.production -cne $remoteProduction) { continue }
        }

        $currentStage = 'production'
        $script:LastCheckResults = @($releaseTests)
        $ci = Sync-FactoryPublicationCi -Context $context
        if ($ci.blocked) { throw "Development was pushed; production is blocked by a known CI failure. Inspect: factory ci" }
        if (-not (Test-FactoryMergeGate -Context $context -Config $config -Task $task)) { throw 'Production waits for the recorded merge-gate confirmation.' }
        $tips = Get-PipelineTips
        if ($tips.development -cne $integrationMerge -or $tips.production -cne $remoteProduction) { continue }
        Assert-PipelineApproval 'production'
        $race = Push-PipelineCandidate $release $productionBranch $releaseMerge $remoteProduction
        if ($race) { $tips = $race; continue }
        Register-FactoryCiPublication -Context $context -Task $task -Slug $ciRepository -Branch $productionBranch -Sha $releaseMerge
        $null = Invoke-PipelineGit -WorkingDirectory $repositoryRoot -Arguments @("fetch", $remote, $productionBranch) -Failure "Could not verify production push"
        $publishedProduction = Invoke-PipelineGit -WorkingDirectory $repositoryRoot -Arguments @("rev-parse", "$remote/$productionBranch") -Failure "Cannot resolve published production"
        if ($publishedProduction -ne $releaseMerge -or -not (Test-PipelineAncestor -RepositoryRoot $repositoryRoot -Ancestor $taskCommit -Descendant "$remote/$productionBranch")) {
            throw "Published production does not match the tested release candidate."
        }
        $productionAudit.status = "published"
        $productionAudit.mergeCommit = $publishedProduction
        Set-FactoryProperty -Target $productionAudit -Name "attempts" -Value $releaseAttempts
        Set-FactoryProperty -Target $productionAudit -Name "publishedAt" -Value (Get-FactoryUtcTimestamp)
        Set-FactoryProperty -Target $productionAudit -Name "summary" -Value "Approved commit was published to $remote/$developmentBranch and $remote/$productionBranch after parallel candidate checks."
        break
    }

    $currentStage = "cleanup"
    $cleanupAudit = [pscustomobject]@{
        status = "running"
        taskCommit = $taskCommit
        startedAt = Get-FactoryUtcTimestamp
    }
    Update-PipelineTask -Status $(if ($developmentOnly) { "integrating" } else { "production" }) -ErrorText "" -IntegrationValue $integrationAudit -ProductionValue $productionAudit -CleanupValue $cleanupAudit
    $cleanupRun = Invoke-FactoryNativeProcess -Command "pwsh" -Arguments @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "cleanup-task.ps1"),
        "-Repository", $repositoryRoot, "-TaskId", $TaskId, "-ClaudeCommand", $ClaudeCommand,
        "-FinalizePublication"
    )
    if ([int]$cleanupRun.exitCode -ne 0) {
        $detail = ([string]$cleanupRun.output -replace '[\r\n\t]+', ' ').Trim()
        throw "Cleanup failed after publication was verified: $detail"
    }
    $cleanupText = ([string]$cleanupRun.stdout).Trim()
    if (-not $cleanupText) { throw "Cleanup returned no result after publication was verified." }
    try { $cleanup = $cleanupText | ConvertFrom-Json -DateKind String } catch { throw "Cleanup returned invalid JSON after publication was verified." }
    $cleanupStatus = [string](Get-FactoryNestedValue -Target $cleanup -Name "status" -Default "")
    if (-not $cleanupStatus) { throw "Cleanup result is missing required field 'status' after publication was verified." }
    [ordered]@{
        taskId = $TaskId
        status = $cleanupStatus
        commit = $taskCommit
        integration = $integrationAudit
        production = $productionAudit
        cleanup = $cleanup
    } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 40
} catch {
    $failure = $_.Exception.Message
    $failureAudit = [pscustomobject]@{
        status = "failed"
        taskCommit = $taskCommit
        stage = $currentStage
        tests = @($script:LastCheckResults)
        error = $failure
        failedAt = Get-FactoryUtcTimestamp
    }
    try {
        if ($mayUpdateState -and (-not $claimAttempted -or $pipelineClaimed)) {
            if ($currentStage -eq "cleanup") {
                # cleanup-task records the precise partial-artifact result
                # itself. Keep that audit instead of replacing it with the
                # pipeline wrapper error; fall back to this generic audit only
                # if cleanup died before it could write one.
                $failure = "Publication is verified; artifact cleanup needs retry: factory cleanup $TaskId. $failure"
                Update-PipelineTask -Status "cleaning" -ErrorText $failure -IntegrationValue $integrationAudit -ProductionValue $productionAudit -CleanupValue $failureAudit -ClearApproval $true -PreserveRecordedCleanupFailure
            } elseif ($currentStage -eq "production" -or ($developmentPublished -and $integrationAudit.status -eq 'published')) {
                if (-not $integrationAudit) { $integrationAudit = [pscustomobject]@{status='unpublished';taskCommit=$taskCommit;baseCommit=$remoteDevelopment} }
                Set-PipelineAdvanceAudit $integrationAudit
                Update-PipelineTask -Status $(if ($developmentPublished) { "blocked" } else { "awaiting-review" }) -ErrorText $failure -IntegrationValue $integrationAudit -ProductionValue $failureAudit -ClearApproval $true
            } else {
                Set-PipelineAdvanceAudit $failureAudit
                Update-PipelineTask -Status $(if ($currentStage -eq 'security') { 'failed' } elseif ($developmentPublished) { "blocked" } else { "awaiting-review" }) -ErrorText $failure -IntegrationValue $failureAudit -ProductionValue $null -ClearApproval $true
            }
        }
    } catch {
        $failure = "$failure State update also failed: $($_.Exception.Message)"
    }
    throw $failure
} finally {
    if ($testLeaseToken) {
        $releaseRun = Invoke-FactoryNativeProcess -Command "pwsh" -Arguments @(
            "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "test-lease.ps1"),
            "-Action", "release", "-Repository", [string]$context.repositoryRoot,
            "-Token", $testLeaseToken
        )
        if ([int]$releaseRun.exitCode -ne 0) {
            [Console]::Error.WriteLine("Test lease release failed for task '$TaskId': $([string]$releaseRun.output)")
        }
    }
}
