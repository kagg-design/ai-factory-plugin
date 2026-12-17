#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][string]$TaskId,
    [string]$Reason = "",
    [switch]$Keep,
    [switch]$Yes,
    [string]$ClaudeCommand = "",
    [string]$CodexCommand = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "factory-common.ps1")
. (Join-Path $PSScriptRoot "codex-runtime.ps1")
. (Join-Path $PSScriptRoot "completed-archive.ps1")
. (Join-Path $PSScriptRoot "remote-branch-cleanup.ps1")

function Test-FactoryPathInsideRoot {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Root
    )

    $fullPath = [IO.Path]::GetFullPath($Path).TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )
    $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )
    return $fullPath.StartsWith(
        $fullRoot + [IO.Path]::DirectorySeparatorChar,
        [StringComparison]::OrdinalIgnoreCase
    )
}

function Get-FactoryRegisteredWorktreePaths {
    param([Parameter(Mandatory = $true)][string]$RepositoryRoot)

    $paths = @()
    $lines = @(& git -C $RepositoryRoot worktree list --porcelain)
    if ($LASTEXITCODE -ne 0) { throw "Cannot verify registered worktrees in '$RepositoryRoot'." }
    foreach ($line in $lines) {
        if ($line -like "worktree *") {
            $paths += [IO.Path]::GetFullPath($line.Substring(9))
        }
    }
    if (-not $paths.Count) { throw "Git returned no worktrees for '$RepositoryRoot'." }
    return @($paths)
}

function Assert-FactoryMissingLegacyWorktree {
    param($Context, [string]$Worktree, [string]$Branch)

    $outside = "Worker path '$Worktree' is outside '$($Context.worktreeRoot)'."
    $guidance = "Inspect the path and branch '$Branch' manually and back up any work before retrying, or use -Keep to retain the task."
    # A renamed project leaves a sibling project key in the same container.
    $candidate = $Worktree.TrimEnd('\', '/')
    $legacyRoot = [IO.Path]::GetDirectoryName($candidate)
    $container = [IO.Path]::GetDirectoryName($legacyRoot)
    if (-not $container -or -not (Test-FactorySamePath $container $Context.worktreeContainer) -or -not $Branch) {
        throw "$outside $guidance"
    }
    try {
        $null = [IO.File]::GetAttributes($candidate)
        throw "$outside The path still exists. $guidance"
    } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
        # Access errors and other ambiguous failures must not count as absence.
    }
    foreach ($path in @(Get-FactoryRegisteredWorktreePaths $Context.repositoryRoot)) {
        if (Test-FactorySamePath $path $candidate) { throw "$outside Git still lists this worktree. $guidance" }
    }
    & git -C $Context.repositoryRoot check-ref-format "refs/heads/$Branch"
    if ($LASTEXITCODE -ne 0) { throw "$outside Invalid branch name. $guidance" }
    & git -C $Context.repositoryRoot show-ref --exists "refs/heads/$Branch" 2>$null
    # --exists distinguishes a missing ref (2) from a lookup failure (1).
    if ($LASTEXITCODE -eq 0) { throw "$outside The local branch still exists. $guidance" }
    if ($LASTEXITCODE -ne 2) { throw "$outside Could not verify the local branch. $guidance" }
}

function Remove-FactoryReparsePointsInTree {
    param([Parameter(Mandatory = $true)][string]$Path)

    $root = [IO.Path]::GetFullPath($Path)
    $removed = New-Object System.Collections.Generic.List[string]
    $pending = New-Object System.Collections.Generic.Stack[string]
    $pending.Push($root)
    while ($pending.Count -gt 0) {
        $directory = $pending.Pop()
        foreach ($item in @(Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop)) {
            $itemPath = [IO.Path]::GetFullPath($item.FullName)
            if (-not (Test-FactoryPathInsideRoot -Path $itemPath -Root $root)) {
                throw "Refusing to inspect reject entry outside worker root: $itemPath"
            }
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                if ($item.PSIsContainer) {
                    [IO.Directory]::Delete($itemPath, $false)
                } else {
                    [IO.File]::Delete($itemPath)
                }
                $removed.Add($itemPath)
            } elseif ($item.PSIsContainer) {
                $pending.Push($itemPath)
            }
        }
    }
    return @($removed)
}

function Remove-FactoryLongPathDirectory {
    param([Parameter(Mandatory = $true)][string]$Path)

    $fullPath = [IO.Path]::GetFullPath($Path)
    if (-not (Test-Path -LiteralPath $fullPath)) { return }
    try {
        Remove-Item -LiteralPath $fullPath -Recurse -Force -ErrorAction Stop
    } catch {
        $extendedPath = if ($fullPath.StartsWith("\\")) {
            "\\?\UNC\" + $fullPath.Substring(2)
        } else {
            "\\?\" + $fullPath
        }
        [IO.Directory]::Delete($extendedPath, $true)
    }
    if (Test-Path -LiteralPath $fullPath) {
        throw "Failed to remove residual worker directory '$fullPath'."
    }
}

function Assert-FactoryClosedPrForReject {
    param($Task, [string]$RepositoryRoot, [string]$TaskId)

    $claim = Get-FactoryNestedValue $Task 'pr'
    $slug = [string](Get-FactoryNestedValue $claim 'repository')
    $branch = [string](Get-FactoryNestedValue $claim 'branch')
    $base = [string](Get-FactoryNestedValue $claim 'base')
    $commit = [string](Get-FactoryNestedValue $claim 'commit')
    $number = 0
    if ([string](Get-FactoryNestedValue $claim 'status') -ne 'open' -or
        $slug -cnotmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' -or
        -not [int]::TryParse([string](Get-FactoryNestedValue $claim 'number'), [ref]$number) -or $number -lt 1 -or
        $branch -cne [string]$Task.branch -or $branch -notlike 'factory-worker/*' -or
        -not $base -or $commit -cnotmatch '^[a-f0-9]{40}$' -or
        [string](Get-FactoryNestedValue $claim 'url') -cne "https://github.com/$slug/pull/$number") {
        throw "Task '$TaskId' has a pilot PR claim whose identity cannot be verified for rejection."
    }

    $run = Invoke-FactoryNativeProcess -Command gh -Arguments @(
        'api', '--hostname', 'github.com', '--method', 'GET', "repos/$slug/pulls/$number"
    ) -WorkingDirectory $RepositoryRoot -TimeoutSeconds 30
    if ($run.exitCode -ne 0 -or -not [string]$run.stdout) {
        throw "Task '$TaskId' PR #$number could not be checked on GitHub; rejection refused. $($run.output)"
    }
    $pull = [string]$run.stdout | ConvertFrom-Json -DateKind String
    $merged = Get-FactoryNestedValue $pull 'merged'
    if ([int](Get-FactoryNestedValue $pull 'number' 0) -ne $number -or
        [string](Get-FactoryNestedValue $pull 'html_url') -cne "https://github.com/$slug/pull/$number" -or
        [string](Get-FactoryNestedValue (Get-FactoryNestedValue $pull 'head') 'sha') -cne $commit -or
        [string](Get-FactoryNestedValue (Get-FactoryNestedValue $pull 'head') 'ref') -cne $branch -or
        [string](Get-FactoryNestedValue (Get-FactoryNestedValue (Get-FactoryNestedValue $pull 'head') 'repo') 'full_name') -cne $slug -or
        [string](Get-FactoryNestedValue (Get-FactoryNestedValue $pull 'base') 'ref') -cne $base -or
        [string](Get-FactoryNestedValue (Get-FactoryNestedValue (Get-FactoryNestedValue $pull 'base') 'repo') 'full_name') -cne $slug -or
        [string](Get-FactoryNestedValue $pull 'state') -ne 'closed' -or
        $null -eq $merged -or [bool]$merged -or
        [string](Get-FactoryNestedValue $pull 'merged_at')) {
        throw "Task '$TaskId' PR #$number is not confirmed closed and unmerged at its recorded identity; rejection refused."
    }
}

if (-not $ClaudeCommand) {
    $ClaudeCommand = if ($env:CLAUDE_FACTORY_CLAUDE_COMMAND) {
        $env:CLAUDE_FACTORY_CLAUDE_COMMAND
    } else {
        "claude"
    }
}

$context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository -Initialize) |
    ConvertFrom-Json -DateKind String
$config = Read-FactoryJson -Path ([string]$context.configPath)
$CodexCommand = Resolve-FactoryCodexCommand -Config $config -ExplicitCommand $CodexCommand
$mutex = $null

try {
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    $state = Read-FactoryJson -Path $context.statePath
    $task = Get-FactoryTask -State $state -TaskId $TaskId
    if ([string]$task.status -eq "cleaning") {
        throw "Task '$TaskId' cleanup is in progress and cannot be rejected concurrently."
    }
    if ([string]$task.status -eq "done") {
        throw "Completed task '$TaskId' is history. It cannot be rejected."
    }
    if (Test-FactoryTaskLauncherActive -Task $task) {
        throw "Task '$TaskId' still has an active launcher preparing its worktree. Wait for it to exit before rejecting the task."
    }

    $now = Get-FactoryUtcTimestamp
    if ($Keep) {
        $retainPublishedBranch = $null -ne (Get-FactoryNestedValue $task 'pr')
        if ($retainPublishedBranch) {
            Assert-FactoryClosedPrForReject -Task $task -RepositoryRoot ([string]$context.repositoryRoot) -TaskId $TaskId
        }
        Set-FactoryProperty -Target $task -Name "approval" -Value $null
        Set-FactoryProperty -Target $task -Name "status" -Value "rejected"
        Set-FactoryProperty -Target $task -Name "rejectionReason" -Value $Reason
        Set-FactoryProperty -Target $task -Name "rejectedAt" -Value $now
        Set-FactoryProperty -Target $task -Name "updatedAt" -Value $now
        Set-FactoryProperty -Target $state -Name "updatedAt" -Value $now
        $archiveRow = New-FactoryCompletedArchiveRow -Task $task -Outcome rejected
        $null = Add-FactoryCompletedArchiveRows -Context $context -Rows @($archiveRow)
        Write-FactoryJsonAtomic -Path $context.statePath -Value $state
        [ordered]@{
            taskId = $TaskId
            action = "keep"
            status = "rejected"
            reason = $Reason
            artifactsPreserved = $true
        } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
        exit 0
    }

    $retainPublishedBranch = $null -ne (Get-FactoryNestedValue $task 'pr')
    if ($retainPublishedBranch) {
        Assert-FactoryClosedPrForReject -Task $task -RepositoryRoot ([string]$context.repositoryRoot) -TaskId $TaskId
    }

    $safeTaskId = ConvertTo-FactoryTaskArtifactName -TaskId $TaskId

    $repositoryRoot = [IO.Path]::GetFullPath([string]$context.repositoryRoot)
    $worktreeRoot = [IO.Path]::GetFullPath([string]$context.worktreeRoot)
    $worktree = if ([string]$task.worktree) {
        [IO.Path]::GetFullPath([string]$task.worktree)
    } else {
        $null
    }
    $branch = [string]$task.branch
    if ($branch -and $branch -notlike "factory-worker/*") {
        throw "Task '$TaskId' uses unsafe branch '$branch'."
    }
    $legacyWorktree = $null
    if ($worktree -and -not (Test-FactoryPathInsideRoot -Path $worktree -Root $worktreeRoot)) {
        Assert-FactoryMissingLegacyWorktree -Context $context -Worktree $worktree -Branch $branch
        # Keep the old path for display only, even if it reappears during discard.
        $legacyWorktree = $worktree
        $worktree = $null
        $branch = $null
    }
    $isRegistered = Test-FactoryWorkerWorktree $context $TaskId $worktree $branch -ForRemoval -AllowResidue

    $sessionFiles = @(
        Get-ChildItem -LiteralPath ([string]$context.sessionsPath) -File -Force -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name -eq "$safeTaskId.json" -or
                $_.Name.StartsWith("$safeTaskId-a", [StringComparison]::OrdinalIgnoreCase) -or
                $_.Name -eq "$safeTaskId.sync-tests.json"
            }
    )
    $sessionDirectories = @(
        Get-ChildItem -LiteralPath ([string]$context.sessionsPath) -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name.StartsWith("$safeTaskId-a", [StringComparison]::OrdinalIgnoreCase) -and
                $_.Name.EndsWith("-codex-bin", [StringComparison]::OrdinalIgnoreCase)
            }
    )
    $eventDirectory = Join-Path ([string]$context.eventsPath) $safeTaskId
    $sessionId = if ($null -ne $task.backgroundSession) {
        [string]$task.backgroundSession.id
    } else {
        ""
    }
    $sessionState = if ($null -ne $task.backgroundSession) {
        [string]$task.backgroundSession.state
    } else {
        ""
    }
    $testDatabaseName = if ($null -ne $task.PSObject.Properties["testDatabase"]) {
        [string]$task.testDatabase
    } else { "" }
    $branchExists = Test-FactoryWorkerBranchExists $repositoryRoot $branch
    $confirmationRequired = [bool](
        $legacyWorktree -or
        ($worktree -and (Test-Path -LiteralPath $worktree)) -or
        $branchExists -or
        $sessionId -or
        $sessionFiles.Count -gt 0 -or
        $sessionDirectories.Count -gt 0 -or
        (Test-Path -LiteralPath $eventDirectory) -or
        [string]$task.commit -or
        $testDatabaseName
    )

    $preview = [ordered]@{
        taskId = $TaskId
        title = [string]$task.title
        status = [string]$task.status
        reason = $Reason
        confirmationRequired = $confirmationRequired
        willStopSession = [bool]($sessionId -and $sessionState -notin @("stopped", "done", "failed"))
        sessionId = if ($sessionId) { $sessionId } else { $null }
        worktree = $worktree
        branch = if ($branch) { $branch } else { $null }
        retainedPublishedBranch = [bool]($retainPublishedBranch -and $branchExists)
        commit = if ([string]$task.commit) { [string]$task.commit } else { $null }
        testDatabase = if ($testDatabaseName) { $testDatabaseName } else { $null }
        metadataFiles = @($sessionFiles | ForEach-Object { $_.FullName })
        metadataDirectories = @($sessionDirectories | ForEach-Object { $_.FullName })
        eventDirectory = if (Test-Path -LiteralPath $eventDirectory) { $eventDirectory } else { $null }
        result = if ($legacyWorktree) {
            "Legacy worktree '$legacyWorktree' is missing. No worktree or branch will be removed. Discarding the task from factory state cannot be undone."
        } elseif ($retainPublishedBranch) {
            "Task will be removed from active factory state. Its local published worker branch will be retained. Remote branch cleanup will check closed PRs and exact branch tips. This cannot be undone by the factory."
        } else {
            "Task will be removed from active factory state. This cannot be undone by the factory."
        }
    }
    if ($legacyWorktree) { $preview.legacyWorktree = $legacyWorktree }
    if ($confirmationRequired -and -not $Yes) {
        $preview | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
        exit 0
    }

    $previewRun = Invoke-FactoryNativeProcess -Command "pwsh" -Arguments @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "factory-preview.ps1"),
        "-Action", "stop", "-Repository", $repositoryRoot, "-RuntimeHome", [string]$context.runtimeHome,
        "-TaskId", $TaskId
    )
    if ([int]$previewRun.exitCode -ne 0) {
        throw "Task rejection could not stop its browser preview: $($previewRun.output)"
    }
    $previewCleanup = [string]$previewRun.stdout | ConvertFrom-Json -DateKind String

    $sessionCleanup = Close-FactoryTaskWorkerSessions -Config $config `
        -Session $task.backgroundSession `
        -ClaudeCommand $ClaudeCommand `
        -CodexCommand $CodexCommand `
        -TaskId $TaskId `
        -Worktree $(if ($worktree) { $worktree } else { "" }) `
        -CodexDisposition "delete"
    if (@($sessionCleanup.stopFailures).Count -gt 0) {
        $blockedIds = @($sessionCleanup.stopFailures | ForEach-Object { [string]$_.id }) -join ", "
        throw "Failed to stop task session(s) $blockedIds. No artifacts were removed."
    }
    $stoppedSession = @($sessionCleanup.stoppedAgentSessions).Count -gt 0

    # Do not forget a task until its isolated database is gone. The forced drop
    # runs only after every matching worker process has been stopped.
    $testDatabaseCleanup = Remove-FactoryTestDatabase `
        -Config $config `
        -RepositoryRoot $repositoryRoot `
        -Scope "worker" `
        -TaskId $TaskId `
        -DatabaseName $testDatabaseName

    $removedReparsePoints = @()
    $removedWorktree = $false
    if ($worktree -and (Test-FactoryWorkerDirectory $context $worktree)) {
        $removedReparsePoints = @(Remove-FactoryReparsePointsInTree -Path $worktree)
        if ($isRegistered) {
            & git -c core.longpaths=true -C $repositoryRoot worktree remove --force $worktree
            $removeExitCode = $LASTEXITCODE
            $stillRegistered = Test-FactoryRegisteredWorktree $repositoryRoot $worktree
            if ($removeExitCode -ne 0 -and $stillRegistered) {
                throw "Git failed to unregister worker worktree '$worktree'."
            }
        }
        if (Test-Path -LiteralPath $worktree) {
            Remove-FactoryLongPathDirectory -Path $worktree
        }
        $removedWorktree = $true
    } elseif ($isRegistered) {
        & git -C $repositoryRoot worktree prune
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to prune stale worktree metadata for '$worktree'."
        }
        $removedWorktree = $true
    }

    $deletedBranch = $false
    if ($branch -and $branchExists -and -not $retainPublishedBranch) {
        & git -C $repositoryRoot branch -D $branch 1> $null
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to delete local worker branch '$branch'."
        }
        $deletedBranch = $true
    }
    $remoteBranches = @()
    if (-not $legacyWorktree) {
        & git -C $repositoryRoot worktree prune
        if ($LASTEXITCODE -ne 0) { throw "Failed to prune worktree metadata." }
        $remote = if ([string]$config.remote) { [string]$config.remote } else { 'origin' }
        $remoteBranches = @(Invoke-FactoryRemoteBranchCleanup -RepositoryRoot $repositoryRoot `
            -Remote $remote -Task $task -Outcome rejected)
    }

    foreach ($sessionFile in $sessionFiles) {
        Remove-Item -LiteralPath $sessionFile.FullName -Force
    }
    foreach ($sessionDirectory in $sessionDirectories) {
        Remove-Item -LiteralPath $sessionDirectory.FullName -Recurse -Force
    }
    if (Test-Path -LiteralPath $eventDirectory) {
        Remove-Item -LiteralPath $eventDirectory -Recurse -Force
    }

    $remainingTasks = @($state.tasks | Where-Object { [string]$_.id -ne $TaskId })
    Set-FactoryProperty -Target $state -Name "tasks" -Value $remainingTasks
    Set-FactoryProperty -Target $state -Name "updatedAt" -Value $now
    $archiveRow = New-FactoryCompletedArchiveRow -Task $task -Outcome rejected
    $null = Add-FactoryCompletedArchiveRows -Context $context -Rows @($archiveRow)
    Write-FactoryJsonAtomic -Path $context.statePath -Value $state -RemovedTaskIds @([string]$task.id)

    [ordered]@{
        taskId = $TaskId
        action = "discard"
        reason = $Reason
        removedFromState = $true
        stoppedSession = $stoppedSession
        stoppedAgentSessions = @($sessionCleanup.stoppedAgentSessions)
        removedAgentSessions = @($sessionCleanup.removedAgentSessions)
        agentSessionWarning = if (@($sessionCleanup.warnings).Count -gt 0) { @($sessionCleanup.warnings) -join "; " } else { $null }
        removedWorktree = $removedWorktree
        deletedBranch = $deletedBranch
        remoteBranches = @($remoteBranches)
        retainedPublishedBranch = [bool]($retainPublishedBranch -and $branchExists)
        removedMetadataFiles = @($sessionFiles | ForEach-Object { $_.FullName })
        removedMetadataDirectories = @($sessionDirectories | ForEach-Object { $_.FullName })
        removedEventDirectory = -not (Test-Path -LiteralPath $eventDirectory)
        removedReparsePoints = @($removedReparsePoints)
        testDatabase = if ($testDatabaseName) { $testDatabaseName } else { $null }
        removedTestDatabase = [bool]$testDatabaseCleanup.removed
        removedTestDatabases = @($testDatabaseCleanup.removedNames)
        stoppedPreview = [bool](Get-FactoryNestedValue -Target $previewCleanup -Name "stopped" -Default $false)
    } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10
} finally {
    Exit-FactoryMutex -Mutex $mutex
}
