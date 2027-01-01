#requires -Version 7.6
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [string]$ClaudeCommand = "",
    [string]$CodexCommand = "",
    [Parameter(DontShow = $true)][string]$WorkerStopTaskId = "",
    [Parameter(DontShow = $true)]$ProjectContext = $null,
    [Parameter(DontShow = $true)][ref]$ClaudeRowsOut
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "factory-common.ps1")
. (Join-Path $PSScriptRoot "codex-runtime.ps1")
. (Join-Path $PSScriptRoot "worker-event.ps1")
. (Join-Path $PSScriptRoot 'quality-gates.ps1')
. (Join-Path $PSScriptRoot 'worker-mcp.ps1')
. (Join-Path $PSScriptRoot 'session-backfill.ps1')

if (-not $ClaudeCommand) {
    $ClaudeCommand = if ($env:CLAUDE_FACTORY_CLAUDE_COMMAND) {
        $env:CLAUDE_FACTORY_CLAUDE_COMMAND
    } else {
        "claude"
    }
}

if ($null -ne $ProjectContext) {
    if (-not (Test-FactorySamePath -Left ([string]$ProjectContext.repositoryRoot) -Right $Repository)) {
        throw "Project context does not match the reconciliation repository."
    }
    $context = $ProjectContext
} else {
    $context = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository -Initialize |
        ConvertFrom-FactoryProjectContextOutput
}
$config = Read-FactoryJson -Path $context.configPath
. (Join-Path $PSScriptRoot "publication-ci.ps1")
# Reconciliation is a fresh child invocation even in an already-running
# scheduler. Observe pushes without waiting for CI or touching the test lane.
if (-not $WorkerStopTaskId) { $null = Sync-FactoryPublicationCi -Context $context }
$commitSizePolicy = Get-FactoryCommitSizePolicy $config
$blockedSessionTimeoutMinutes = [Math]::Max(
    1,
    [int](Get-FactoryNestedValue -Target $config -Name "blockedSessionTimeoutMinutes" -Default 30)
)
$permissionPromptRecoverySeconds = 120
$workerLaunchTimeoutSeconds = [Math]::Max(
    1,
    [int](Get-FactoryNestedValue -Target $config -Name "workerLaunchTimeoutSeconds" -Default 300)
)

function Get-FactoryBlockedSessionReason {
    param($SessionRow)

    foreach ($name in @(
        "blockedReason", "waitingFor", "permissionDecisionReason", "pendingToolCall",
        "toolCall", "currentTool", "error", "lastAssistantMessage"
    )) {
        $value = Get-FactoryNestedValue -Target $SessionRow -Name $name
        if ($null -eq $value) { continue }
        $text = if ($value -is [string]) { [string]$value } else { $value | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10 -Compress }
        if ($text) { return "$name`: $text" }
    }
    return "The runtime reports a blocked worker session; attach to inspect the pending tool call."
}

function Get-FactoryPendingPermissionTool {
    param($SessionRow)
    foreach ($field in @('pendingToolCall', 'toolCall', 'currentTool')) {
        $call = Get-FactoryNestedValue -Target $SessionRow -Name $field
        if ($null -eq $call) { continue }
        $name = if ($call -is [string]) {
            $match = [regex]::Match($call, '^[A-Za-z][A-Za-z0-9_.-]*')
            if ($match.Success) { $match.Value } else { '' }
        } else {
            foreach ($property in @('name', 'toolName', 'tool')) {
                $candidate = [string](Get-FactoryNestedValue -Target $call -Name $property -Default '')
                if ($candidate) { $candidate; break }
            }
        }
        $name = [regex]::Replace([string]$name, '\s+', ' ').Trim()
        if ($name) { return $name.Substring(0, [Math]::Min(120, $name.Length)) }
    }
    return 'unknown tool (Claude did not report the pending call)'
}

function Get-ReconcileClaudeListing {
    try {
        return [pscustomobject]@{ rows = @(Get-FactoryClaudeAgentRows -ClaudeCommand $ClaudeCommand); available = $true }
    } catch {
        return [pscustomobject]@{ rows = @(); available = $false }
    }
}

$agentRows = @()
$claudeListing = $null
# Avoid querying an unrelated runtime for a Codex-only queue. Prefetch outside
# the state lock when Claude sessions are present; recheck the fresh locked
# state below so a concurrently added Claude session is still reconciled.
$initialState = Read-FactoryJson -Path $context.statePath
$hasClaudeSessions = @($initialState.tasks | Where-Object {
    (Test-FactoryTaskHasRecordedSession -Task $_) -and
    [string](Get-FactoryNestedValue -Target $_.backgroundSession -Name "runtime" -Default "claude") -eq "claude"
}).Count -gt 0
if ($hasClaudeSessions -and -not $WorkerStopTaskId -and (Test-FactoryProviderAllowed $config 'claude')) {
    $claudeListing = Get-ReconcileClaudeListing
    $agentRows = @($claudeListing.rows)
}

$mutex = $null
$changes = New-Object System.Collections.Generic.List[object]
$metadataChanged = $false
$codexSessionsSeen = 0
$googleSessionsSeen = 0
$stalledWorkers = New-Object Collections.Generic.List[object]
$codexCorrections = [Collections.Generic.List[object]]::new()
$snapshotChecks = @{}
$settledTaskStates = @("local-ready", "pr-checks", "pr-ready", "pr-failed", "awaiting-review", "approved", "integrating", "production", "cleaning", "held", "rejected", "blocked", "failed", "done")
function Add-ReconcileTransition($Task, [string]$Before) {
    if ($Task.status -eq $Before) { return }
    Set-FactoryProperty $Task 'updatedAt' (Get-FactoryUtcTimestamp)
    $changes.Add([pscustomobject]@{taskId=$Task.id; from=$Before; to=$Task.status})
}

# Run in the caller's scope so session counts, transitions and deferred
# actions belong to this reconciliation, including when a second pass runs.
$reconcilePass = {
    param([bool]$snapshotPass)
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    $state = Read-FactoryJson -Path $context.statePath

    foreach ($task in @($state.tasks)) {
        $before = [string]$task.status
        $taskId = [string]$task.id
        if ($WorkerStopTaskId -and $taskId -cne $WorkerStopTaskId) { continue }
        if ($snapshotPass -and (-not $snapshotChecks.ContainsKey($taskId) -or
            $snapshotChecks[$taskId].status -cne $before -or
            $snapshotChecks[$taskId].session -cne [string](Get-FactoryNestedValue (Get-FactoryNestedValue $task 'backgroundSession') 'sessionId'))) { continue }
        $invalidateReview = $false
        try {
        $taskCommit = [string](Get-FactoryNestedValue -Target $task -Name 'commit' -Default '')
        $workerResult = Get-FactoryNestedValue -Target $task -Name 'workerResult'
        $hasCompletedResult = $taskCommit -match '^[a-fA-F0-9]{40}$' -and
            (Test-FactoryTaskHasValidatedResult -Task $task) -and
            [string](Get-FactoryNestedValue -Target $workerResult -Name 'status' -Default '') -eq 'completed'
        if ($before -eq 'failed' -and $hasCompletedResult -and
            [string](Get-FactoryNestedValue -Target $task -Name 'error' -Default '') -match
                '^stalled, no activity since \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z$') {
            $review = Get-FactoryNestedValue -Target $task -Name 'review'
            $reworkRequestedAt = [string](Get-FactoryNestedValue -Target $task -Name 'reworkRequestedAt' -Default '')
            $resultRecordedAt = [string](Get-FactoryNestedValue -Target $task -Name 'resultRecordedAt' -Default '')
            $reworkTime = ConvertFrom-FactoryRoundtripTimestamp -Value $reworkRequestedAt
            $resultTime = ConvertFrom-FactoryRoundtripTimestamp -Value $resultRecordedAt
            $reworkIsPending = [bool][string](Get-FactoryNestedValue -Target $task -Name 'pendingInstructions' -Default '') -or
                ($reworkRequestedAt -and (
                    -not $reworkTime.success -or -not $resultTime.success -or
                    $reworkTime.value -gt $resultTime.value
                ))
            if (-not $reworkIsPending -and
                [string](Get-FactoryNestedValue -Target $review -Name 'verdict' -Default '') -eq 'approved' -and
                [string](Get-FactoryNestedValue -Target $review -Name 'commit' -Default '') -eq $taskCommit) {
                Set-FactoryProperty -Target $task -Name 'status' -Value 'awaiting-review'
                Set-FactoryProperty -Target $task -Name 'error' -Value $null
                Set-FactoryProperty -Target $task -Name 'updatedAt' -Value (Get-FactoryUtcTimestamp)
                $changes.Add([pscustomobject]@{ taskId = $taskId; from = 'failed'; to = 'awaiting-review'; reason = 'Recovered approved review wait from worker stall' })
                continue
            }
        }
        $recordedSessionState = [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name "state" -Default "")
        $conflictRecoveryCheckVersion = 'same-rework-conflicts-v7'
        $conflictRecoveryFailure = [string](Get-FactoryNestedValue -Target $task -Name 'error')
        $previousConflictCheck = Get-FactoryNestedValue -Target $task -Name 'conflictRecoveryCheckedAt'
        $recoverFailedConflictResult = $before -eq 'failed' -and
            [string](Get-FactoryNestedValue -Target $task -Name 'reworkCause') -ne 'pr-ci-failure' -and
            $conflictRecoveryFailure -in @(
                'Worker commit series is invalid: Rework must append commits after the retained task history.',
                'Worker commit series is invalid: Conflict recovery dropped a task-changed file.'
            ) -and
            ($null -eq $previousConflictCheck -or
                [string](Get-FactoryNestedValue -Target $task -Name 'conflictRecoveryCheckVersion') -cne $conflictRecoveryCheckVersion) -and
            [string](Get-FactoryNestedValue -Target $task -Name 'reworkRequestedAt') -and
            [string](Get-FactoryNestedValue -Target $task -Name 'resultRecordedAt')
        # Once a terminal worker has already moved its task into a settled
        # state, its final event has been consumed. Retained session metadata is
        # useful for inspection, but reopening its transcript cannot produce a
        # valid transition and used to force a state rewrite on every status.
        $pendingSnapshot = Get-FactoryNestedValue $task.backgroundSession 'pendingPublicSnapshot'
        if ($recordedSessionState -in @("stopped", "done", "failed") -and $before -in $settledTaskStates -and
            $before -ne "blocked" -and -not $recoverFailedConflictResult -and $pendingSnapshot -cne $before) { continue }
        if (-not (Test-FactoryTaskHasRecordedSession -Task $task)) {
            if ($before -in @("starting", "planning")) {
                $launchStartedAt = Get-FactoryNestedValue -Target $task -Name "launchStartedAt"
                $parsedLaunchStartedAt = ConvertFrom-FactoryRoundtripTimestamp -Value $launchStartedAt
                if (-not [bool]$parsedLaunchStartedAt.success) {
                    $fallbackStartedAt = ConvertFrom-FactoryRoundtripTimestamp -Value (Get-FactoryNestedValue -Target $task -Name "updatedAt")
                    $normalizedStartedAt = if ([bool]$fallbackStartedAt.success) {
                        ConvertTo-FactoryRoundtripTimestamp -Value $fallbackStartedAt.value
                    } else {
                        Get-FactoryUtcTimestamp
                    }
                    Set-FactoryProperty -Target $task -Name "launchStartedAt" -Value $normalizedStartedAt
                    $metadataChanged = $true
                }
                $stall = Get-FactoryLaunchStallInfo `
                    -Task $task `
                    -TimeoutSeconds $workerLaunchTimeoutSeconds
                if ([bool]$stall.stalled) {
                    $failure = "Worker launch did not record a background session within $workerLaunchTimeoutSeconds second(s); the launcher process may have exited or been terminated."
                    $timestamp = Get-FactoryUtcTimestamp
                    Set-FactoryProperty -Target $task -Name "status" -Value "failed"
                    Set-FactoryProperty -Target $task -Name "error" -Value $failure
                    Set-FactoryProperty -Target $task -Name "launchFailedAt" -Value $timestamp
                    # The deadline fails the launch, but does not stop a process
                    # that may still be writing to the worktree during reject.
                    if (-not (Test-FactoryTaskLauncherActive -Task $task)) {
                        Set-FactoryProperty -Target $task -Name "launchProcessId" -Value $null
                        Set-FactoryProperty -Target $task -Name "launchProcessStartTimeUtc" -Value $null
                    }
                    Set-FactoryProperty -Target $task -Name "updatedAt" -Value $timestamp
                    $changes.Add([pscustomobject]@{
                        taskId = $taskId
                        from = $before
                        to = "failed"
                        reason = $failure
                    })
                }
            }
            continue
        }

        if ($null -ne (Get-FactoryNestedValue -Target $task -Name "launchProcessId")) {
            Set-FactoryProperty -Target $task -Name "launchProcessId" -Value $null
            Set-FactoryProperty -Target $task -Name "launchProcessStartTimeUtc" -Value $null
            if ($null -eq (Get-FactoryNestedValue -Target $task -Name "launchCompletedAt")) {
                Set-FactoryProperty -Target $task -Name "launchCompletedAt" -Value (Get-FactoryUtcTimestamp)
            }
            $metadataChanged = $true
        }
        $safeTaskId = ConvertTo-FactoryTaskArtifactName -TaskId $taskId
        $sessionRuntime = if ($null -ne $task.backgroundSession.PSObject.Properties["runtime"] -and [string]$task.backgroundSession.runtime) {
            [string]$task.backgroundSession.runtime
        } else { "claude" }
        # Identity match wins over the name+cwd fallback, in two passes. A relaunched task
        # leaves the previous session listed under the SAME name and worktree, so a single
        # first-match loop can bind a live worker's task to the dead attempt's row and then
        # "reconcile" a working session into held.
        $sessionRow = $null
        $sessionLookupAvailable = -not $WorkerStopTaskId
        $sessionMarkedMissing = $false
        $expectedBackgroundId = [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name "id" -Default "")
        $expectedSessionId = [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name "sessionId" -Default "")
        $expectedName = [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name "name" -Default "")
        $waitingForTool = Test-FactoryToolInterruptionWait $task
        if ($sessionRuntime -eq 'google') {
            $sessionRow = Get-FactoryGoogleSessionSnapshot $task.backgroundSession
            if (-not $snapshotPass) { $googleSessionsSeen++ }
        } elseif (-not (Test-FactoryProviderAllowed $config $sessionRuntime)) {
            # A tightened policy must not contact a historical provider.
            continue
        } elseif ($sessionRuntime -eq "codex") {
            $sessionRow = Get-FactoryCodexSessionSnapshot -Session $task.backgroundSession
            if ([string]$sessionRow.nameWarning -ne [string](Get-FactoryNestedValue $task.backgroundSession 'nameWarning' '')) {
                Set-FactoryProperty $task.backgroundSession 'nameWarning' ([string]$sessionRow.nameWarning)
                $metadataChanged = $true
            }
            if (-not $snapshotPass) { $codexSessionsSeen++ }
        } elseif (-not $WorkerStopTaskId) {
            if ($null -eq $claudeListing) {
                $claudeListing = Get-ReconcileClaudeListing
                $agentRows = @($claudeListing.rows)
            }
            $sessionLookupAvailable = [bool]$claudeListing.available
            foreach ($pass in @("backgroundId", "sessionId", "shape")) {
                foreach ($candidateSessionRow in @($agentRows)) {
                $rowId = if ($null -ne $candidateSessionRow.PSObject.Properties["id"]) { [string]$candidateSessionRow.id } else { "" }
                $rowSessionId = if ($null -ne $candidateSessionRow.PSObject.Properties["sessionId"]) { [string]$candidateSessionRow.sessionId } else { "" }
                $rowName = if ($null -ne $candidateSessionRow.PSObject.Properties["name"]) { [string]$candidateSessionRow.name } else { "" }
                $rowCwd = if ($null -ne $candidateSessionRow.PSObject.Properties["cwd"]) { [string]$candidateSessionRow.cwd } else { "" }
                $expectedCwd = [string]$task.worktree

                $matchesSession = if ($pass -eq "backgroundId") {
                    $rowId -and $rowId -eq $expectedBackgroundId
                } elseif ($pass -eq "sessionId") {
                    $rowSessionId -and $expectedSessionId -and $rowSessionId -eq $expectedSessionId
                } else {
                    $rowName -and $expectedName -and $rowName -eq $expectedName -and
                    $rowCwd -and $expectedCwd -and
                    $rowCwd.TrimEnd("\").Equals($expectedCwd.TrimEnd("\"), [StringComparison]::OrdinalIgnoreCase)
                }
                    if ($matchesSession) {
                        $sessionRow = $candidateSessionRow
                        break
                    }
                }
                if ($null -ne $sessionRow) {
                    break
                }
            }
        }
        if ($null -eq $sessionRow -and $sessionLookupAvailable) {
            if ($recordedSessionState -notin @("stopped", "done", "failed")) {
                $missingAt = Get-FactoryUtcTimestamp
                Set-FactoryProperty -Target $task.backgroundSession -Name "state" -Value "stopped"
                Set-FactoryProperty -Target $task.backgroundSession -Name "stoppedAt" -Value $missingAt
                Set-FactoryProperty -Target $task.backgroundSession -Name "missingAt" -Value $missingAt
                $metadataChanged = $true
                $sessionMarkedMissing = $true
            }
        }

        $permissionPrompt = $sessionRuntime -eq 'claude' -and
            [string](Get-FactoryNestedValue -Target $sessionRow -Name 'waitingFor' -Default '') -match '(?i)\bpermission prompt\b'
        $trackBlockedActivity = $false
        if ($null -ne $sessionRow) {
            $metadataChanged = $true
            $rowState = if ($null -ne $sessionRow.PSObject.Properties["state"] -and [string]$sessionRow.state) {
                [string]$sessionRow.state
            } elseif ($null -ne $sessionRow.PSObject.Properties["status"] -and [string]$sessionRow.status) {
                [string]$sessionRow.status
            } else {
                [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name "state" -Default "")
            }
            Set-FactoryProperty -Target $task.backgroundSession -Name "state" -Value $rowState
            Set-FactoryProperty -Target $task.backgroundSession -Name "lastSeenAt" -Value (Get-FactoryUtcTimestamp)
            if ($rowState -eq "blocked" -and $before -in @("starting", "planning", "running")) {
                $trackBlockedActivity = $sessionRuntime -eq 'claude' -and -not $permissionPrompt
                $blockedAt = Get-FactoryNestedValue -Target $task.backgroundSession -Name "blockedAt"
                if ($null -eq $blockedAt) {
                    $candidateBlockedAt = Get-FactoryNestedValue -Target $sessionRow -Name "blockedAt"
                    if ($null -eq $candidateBlockedAt) { $candidateBlockedAt = Get-FactoryNestedValue -Target $sessionRow -Name "updatedAt" }
                    # Task metadata can predate the first observed Claude wait by an entire turn.
                    if ($null -eq $candidateBlockedAt -and -not $trackBlockedActivity) {
                        $candidateBlockedAt = Get-FactoryNestedValue -Target $task -Name "updatedAt"
                    }
                    $parsedCandidate = ConvertFrom-FactoryRoundtripTimestamp -Value $candidateBlockedAt
                    $blockedAt = if ([bool]$parsedCandidate.success) {
                        ConvertTo-FactoryRoundtripTimestamp -Value $parsedCandidate.value
                    } else {
                        Get-FactoryUtcTimestamp
                    }
                    Set-FactoryProperty -Target $task.backgroundSession -Name "blockedAt" -Value $blockedAt
                }
                Set-FactoryProperty -Target $task.backgroundSession -Name "blockedReason" -Value (Get-FactoryBlockedSessionReason -SessionRow $sessionRow)
                Set-FactoryProperty -Target $task.backgroundSession -Name 'blockedOnPermission' -Value $permissionPrompt
            } elseif ($rowState -ne "blocked") {
                Set-FactoryProperty -Target $task.backgroundSession -Name "blockedAt" -Value $null
                Set-FactoryProperty -Target $task.backgroundSession -Name "blockedReason" -Value $null
                Set-FactoryProperty -Target $task.backgroundSession -Name 'blockedOnPermission' -Value $null
            }
            # Only adopt a UUID from a row that IS this background session (or when nothing is
            # recorded yet). A name+cwd match can land on a previous attempt's row, and writing
            # its UUID here would permanently pin the task to the dead session.
            $storedSessionId = $expectedSessionId
            $rowMatchesBackgroundId = (
                $null -ne $sessionRow.PSObject.Properties["id"] -and
                [string]$sessionRow.id -eq $expectedBackgroundId
            )
            $rowMatchesStoredSessionId = (
                $storedSessionId -and
                $null -ne $sessionRow.PSObject.Properties["sessionId"] -and
                [string]$sessionRow.sessionId -eq $storedSessionId
            )
            $rowIsAuthoritative = $rowMatchesBackgroundId -or $rowMatchesStoredSessionId
            if (
                $null -ne $sessionRow.PSObject.Properties["sessionId"] -and [string]$sessionRow.sessionId -and
                $rowMatchesBackgroundId -and
                # A reused background ID cannot rebind a waiting conversation.
                (($before -ne 'blocked' -and -not $waitingForTool) -or -not $storedSessionId -or $rowMatchesStoredSessionId)
            ) {
                Set-FactoryProperty -Target $task.backgroundSession -Name "sessionId" -Value ([string]$sessionRow.sessionId)
            }
            if ($rowIsAuthoritative -and $null -ne $sessionRow.PSObject.Properties["name"] -and [string]$sessionRow.name) {
                Set-FactoryProperty -Target $task.backgroundSession -Name "name" -Value ([string]$sessionRow.name)
            }
            if ($sessionRuntime -eq "codex") {
                Set-FactoryProperty -Target $task.backgroundSession -Name "transcriptPath" -Value ([string]$sessionRow.transcriptPath)
                if ([string]$sessionRow.sessionId) {
                    $resumeScript = Join-Path ([string]$context.pluginRoot) "scripts\resume-codex-worker.ps1"
                    $codexAttach = "pwsh -NoProfile -ExecutionPolicy Bypass -File `"$resumeScript`" -Repository `"$([string]$context.repositoryRoot)`" -TaskId `"$taskId`""
                    Set-FactoryProperty -Target $task.backgroundSession -Name "attachCommand" -Value $codexAttach
                    Set-FactoryProperty -Target $task.backgroundSession -Name "nativeResumeCommand" -Value "codex resume -C `"$([string]$task.worktree)`" $([string]$sessionRow.sessionId)"
                }
                if ([string]$sessionRow.error -and [string]$sessionRow.state -eq "failed") {
                    Set-FactoryProperty -Target $task -Name "error" -Value ([string]$sessionRow.error)
                }
                $lastCapturedHash = if ($null -ne $task.backgroundSession.PSObject.Properties["lastCapturedMessageHash"]) {
                    [string]$task.backgroundSession.lastCapturedMessageHash
                } else { "" }
                if (
                    [string]$sessionRow.sessionId -and [string]$sessionRow.lastAssistantMessage -and
                    [string]$sessionRow.messageHash -ne $lastCapturedHash
                ) {
                    $null = Publish-FactoryWorkerEvent `
                        -Context $context `
                        -Task $task `
                        -SessionId ([string]$sessionRow.sessionId) `
                        -Worktree ([string]$task.worktree) `
                        -Message ([string]$sessionRow.lastAssistantMessage) `
                        -TranscriptPath ([string]$sessionRow.transcriptPath) `
                        -EventName "CodexExecStop"
                    Set-FactoryProperty -Target $task.backgroundSession -Name "lastCapturedMessageHash" -Value ([string]$sessionRow.messageHash)
                }
            }
        }

        $eventDirectory = Join-Path $context.eventsPath $safeTaskId
        $latestPath = Join-Path $eventDirectory "latest.json"
        $resultPath = Join-Path $eventDirectory "latest-result.json"
        $planPath = Join-Path $eventDirectory "latest-plan.json"
        $latestEvent = if (Test-Path -LiteralPath $latestPath) {
            Read-FactoryJson -Path $latestPath
        } else {
            $null
        }
        # A Codex snapshot can discover and persist the thread UUID during this
        # same pass, so event matching must read the updated session object.
        $expectedEventSessionId = [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name "sessionId" -Default "")
        $latestEventIsCurrent = (
            $null -ne $latestEvent -and
            $expectedEventSessionId -and
            $null -ne $latestEvent.PSObject.Properties["sessionId"] -and
            [string]$latestEvent.sessionId -eq $expectedEventSessionId
        )
        # A previous Stop must not replace the more recent interruption on
        # the next poll. New plan/result events still follow normal handling.
        if ($latestEventIsCurrent -and $waitingForTool -and $latestEvent.kind -in @('plan', 'invalid-marker') -and
            -not (Test-FactoryEventTimeAfter $latestEvent.capturedAt $task.inSessionWaiting.capturedAt)) {
            $latestEventIsCurrent = $false
        }
        $invalidMarkerIsCurrent = (
            $latestEventIsCurrent -and
            [string](Get-FactoryNestedValue -Target $latestEvent -Name "kind" -Default "") -eq "invalid-marker"
        )
        if ($latestEventIsCurrent) {
            Set-FactoryProperty -Target $task.backgroundSession -Name "transcriptPath" -Value ([string]$latestEvent.transcriptPath)
            Set-FactoryProperty -Target $task.backgroundSession -Name "lastAssistantMessage" -Value ([string]$latestEvent.lastAssistantMessage)
        }
        if ($sessionRuntime -eq 'claude' -and -not $WorkerStopTaskId -and $sessionLookupAvailable) {
            $promptRow = if ($null -ne $sessionRow -and $rowIsAuthoritative) { $sessionRow }
            if (Update-FactoryWorkerPromptStall $task $promptRow $latestEventIsCurrent $permissionPrompt $workerLaunchTimeoutSeconds) {
                $metadataChanged = $true
            }
        }
        $toolInterruptionAt = $null
        if (-not $WorkerStopTaskId -and ($before -in @('starting', 'planning', 'running') -or
            ($before -eq 'awaiting-review' -and -not $hasCompletedResult)) -and
            [string](Get-FactoryNestedValue $task.backgroundSession 'state') -in @('working', 'blocked')) {
            $activityRow = if ($sessionRuntime -ne 'claude' -or ($null -ne $sessionRow -and $rowIsAuthoritative)) { $sessionRow }
            $activity = Get-FactoryWorkerActivity -Task $task -SessionRow $activityRow -RepositoryRoot $context.repositoryRoot `
                -Event $(if ($latestEventIsCurrent) { $latestEvent } else { $null }) -ToolInterruptionAt ([ref]$toolInterruptionAt)
            if ($toolInterruptionAt -and ($before -eq 'awaiting-review' -or -not $expectedEventSessionId -or
                (Test-FactoryTaskHasCurrentWorkerResult $task))) { $toolInterruptionAt = $null }
            if ($trackBlockedActivity) {
                # Agent View can stay blocked across tool calls. Advance the wait
                # to real activity, never to the time of this poll.
                $waitStart = ConvertFrom-FactoryRoundtripTimestamp $blockedAt
                if ($null -ne $activity -and $waitStart.success -and $activity -gt $waitStart.value) {
                    Set-FactoryProperty $task.backgroundSession 'blockedAt' (ConvertTo-FactoryRoundtripTimestamp $activity)
                }
            } elseif ($null -eq $activity) { $activity = [DateTime]::UtcNow }
            if ($null -ne $activity) {
                $savedActivity = ConvertFrom-FactoryRoundtripTimestamp -Value (Get-FactoryNestedValue $task.backgroundSession 'lastActivityAt')
                if (-not $savedActivity.success -or $savedActivity.value -ne $activity) {
                    Set-FactoryProperty -Target $task.backgroundSession -Name 'lastActivityAt' -Value ($activity.ToUniversalTime().ToString('o'))
                    $metadataChanged = $true
                }
                $hours = [Math]::Max(0.01, [double](Get-FactoryNestedValue $config 'stallHours' 2))
                if (-not $toolInterruptionAt -and ([DateTime]::UtcNow - $activity.ToUniversalTime()).TotalHours -ge $hours) {
                    $reason = "stalled, no activity since $($activity.ToUniversalTime().ToString('o'))"
                    $promptStall = Get-FactoryNestedValue $task.backgroundSession 'promptStall'
                    # Factory stops this session below, so nobody can attach to it.
                    if ($promptStall) { $reason += ". $($promptStall.reason -replace ' Inspect it with claude attach \S+')" }
                    Set-FactoryProperty -Target $task -Name 'status' -Value 'failed'
                    Set-FactoryProperty -Target $task -Name 'error' -Value $reason
                    Set-FactoryProperty -Target $task -Name 'updatedAt' -Value (Get-FactoryUtcTimestamp)
                    $changes.Add([pscustomobject]@{ taskId = $taskId; from = $before; to = 'failed'; reason = $reason })
                    $stalledWorkers.Add($task)
                    continue
                }
            }
        }

        $planEvent = if (Test-Path -LiteralPath $planPath) {
            Read-FactoryJson -Path $planPath
        } else {
            $null
        }
        $planIsCurrent = (
            $null -ne $planEvent -and
            $expectedEventSessionId -and
            $null -ne $planEvent.PSObject.Properties["sessionId"] -and
            [string]$planEvent.sessionId -eq $expectedEventSessionId
        )
        $planRecordedAt = Get-FactoryNestedValue -Target $task -Name "planRecordedAt" -Default $null
        if ($planIsCurrent -and $planRecordedAt) {
            $planIsCurrent = (ConvertTo-FactoryUtcDateTime -Value $planEvent.capturedAt) -gt
                (ConvertTo-FactoryUtcDateTime -Value $planRecordedAt)
        }
        $reworkRequestedAt = Get-FactoryNestedValue -Target $task -Name "reworkRequestedAt" -Default $null
        if ($planIsCurrent -and $reworkRequestedAt) {
            $planIsCurrent = (ConvertTo-FactoryUtcDateTime -Value $planEvent.capturedAt) -gt
                (ConvertTo-FactoryUtcDateTime -Value $reworkRequestedAt)
        }
        if (
            $planIsCurrent -and
            [string]$task.startMode -eq "interactive" -and
            [string]$task.status -in @("starting", "planning", "running")
        ) {
            if ([string]$planEvent.payload.taskId -ne $taskId) {
                Set-FactoryProperty -Target $task -Name "status" -Value "failed"
                Set-FactoryProperty -Target $task -Name "error" -Value "FACTORY_PLAN taskId did not match '$taskId'."
            } else {
                Set-FactoryProperty -Target $task -Name "plan" -Value $planEvent.payload
                Set-FactoryProperty -Target $task -Name "status" -Value "awaiting-input"
                Set-FactoryProperty -Target $task -Name "error" -Value $null
            }
            Set-FactoryProperty -Target $task -Name "planRecordedAt" -Value (ConvertTo-FactoryRoundtripTimestamp -Value $planEvent.capturedAt)
        }

        $resultEvent = if (Test-Path -LiteralPath $resultPath) {
            Read-FactoryJson -Path $resultPath
        } else {
            $null
        }
        $resultIsForSession = (
            $null -ne $resultEvent -and
            $expectedEventSessionId -and
            $null -ne $resultEvent.PSObject.Properties["sessionId"] -and
            [string]$resultEvent.sessionId -eq $expectedEventSessionId
        )
        if ($resultIsForSession -and $reworkRequestedAt) {
            $resultIsForSession = (ConvertTo-FactoryUtcDateTime -Value $resultEvent.capturedAt) -gt
                (ConvertTo-FactoryUtcDateTime -Value $reworkRequestedAt)
        }
        $invalidatedAt = Get-FactoryNestedValue -Target $task -Name 'resultInvalidatedAt'
        if ($resultIsForSession -and $invalidatedAt) {
            $resultIsForSession = (ConvertTo-FactoryUtcDateTime $resultEvent.capturedAt) -gt (ConvertTo-FactoryUtcDateTime $invalidatedAt)
        }
        $resultIsCurrent = $resultIsForSession
        $correction = Get-FactoryNestedValue $task 'commitSizeCorrection'
        $resultWasRejected = $commitSizePolicy.enforce -and $resultIsForSession -and $null -ne $correction -and [string]$correction.sessionId -ceq $expectedEventSessionId -and
            [string]$correction.capturedAt -ceq [string]$resultEvent.capturedAt
        if ($resultWasRejected) { $resultIsCurrent = $false }
        $recordedAt = Get-FactoryNestedValue -Target $task -Name "resultRecordedAt" -Default $null
        if ($resultIsCurrent -and $recordedAt) {
            $resultIsCurrent = (ConvertTo-FactoryUtcDateTime -Value $resultEvent.capturedAt) -gt
                (ConvertTo-FactoryUtcDateTime -Value $recordedAt)
        }
        # Older reconciliation marked a valid conflict replacement failed and
        # recorded its event. Recheck that exact failure once under today's
        # commit validation, without reopening unrelated failed results.
        $recheckingConflictResult = (
            -not $resultIsCurrent -and $resultIsForSession -and $recordedAt -and
            [string]$task.status -eq 'failed' -and
            [string]$task.error -in @(
                'Worker commit series is invalid: Rework must append commits after the retained task history.',
                'Worker commit series is invalid: Conflict recovery dropped a task-changed file.'
            ) -and
            $recoverFailedConflictResult -and
            (ConvertTo-FactoryUtcDateTime -Value $resultEvent.capturedAt) -eq (ConvertTo-FactoryUtcDateTime -Value $recordedAt)
        )
        if ($recheckingConflictResult) {
            $resultIsCurrent = $true
        }
        # Sync adopts a rebased commit and advances resultRecordedAt. The saved
        # result event is then historical and must not be checked against HEAD.
        $resultCommitMatchesTask = (
            $resultIsForSession -and
            [string]$task.commit -and
            [string]$resultEvent.payload.commit -eq [string]$task.commit
        )
        $resultMayBeValidated = $resultIsCurrent -or $resultCommitMatchesTask
        $latestKind = if ($latestEventIsCurrent) { [string]$latestEvent.kind } else { "" }
        # A later message or malformed marker cannot displace a completed
        # result while its commit and worktree still pass validation.
        $followupAfterResult = (
            $resultMayBeValidated -and
            [string]$resultEvent.payload.status -eq "completed" -and
            $latestKind -in @("message", "invalid-marker") -and
            (ConvertTo-FactoryUtcDateTime -Value $latestEvent.capturedAt) -gt
                (ConvertTo-FactoryUtcDateTime -Value $resultEvent.capturedAt)
        )

        if ($resultIsCurrent -or $followupAfterResult) {
            $result = $resultEvent.payload
            # Only native validation can populate this review evidence.
            $result.PSObject.Properties.Remove('conflictsResolvedToBase')
            $result.PSObject.Properties.Remove('publicMirrorCheck')
            $resultStatus = [string]$result.status
            $validationError = $null
            $invalidReportedCommit = $false
            $series = $null
            $conflictRecovery = $false
            $unrecordedConflict = $null
            $resolvedToBase = @()
            $sizeCorrection = $null

            if ([string]$result.taskId -ne $taskId) {
                $validationError = "FACTORY_RESULT taskId did not match '$taskId'."
            } elseif ($resultStatus -notin @("completed", "blocked", "failed")) {
                $validationError = "FACTORY_RESULT status '$resultStatus' is invalid."
            } elseif ($resultStatus -eq "completed") {
                $reportedCommit = [string]$result.commit
                $reportedBranch = [string]$result.branch
                $reportedWorktree = [string]$result.worktree
                if (-not $reportedCommit -or -not $reportedBranch -or -not $reportedWorktree) {
                    $validationError = "Completed FACTORY_RESULT is missing branch, commit, or worktree."
                } elseif ($reportedBranch -ne [string]$task.branch) {
                    $validationError = "Worker reported branch '$reportedBranch'; expected '$($task.branch)'."
                } elseif (
                    -not ([IO.Path]::GetFullPath($reportedWorktree)).Equals(
                        [IO.Path]::GetFullPath([string]$task.worktree),
                        [StringComparison]::OrdinalIgnoreCase
                    )
                ) {
                    $validationError = "Worker reported an unexpected worktree: $reportedWorktree"
                } elseif (-not (Test-Path -LiteralPath ([string]$task.worktree))) {
                    $validationError = "Worker worktree no longer exists: $($task.worktree)"
                } else {
                    $commitRead = if ($reportedCommit -match '^[a-fA-F0-9]{40}$') {
                        Invoke-FactoryNativeProcess -Command git -Arguments @('-C', [string]$task.worktree, 'rev-parse', "$reportedCommit^{commit}") -TimeoutSeconds 10
                    } else { $null }
                    $resolvedCommit = if ($null -ne $commitRead) { ([string]$commitRead.stdout).Trim() } else { '' }
                    if ($null -eq $commitRead -or $commitRead.exitCode -ne 0 -or -not $resolvedCommit) {
                        $validationError = "Worker commit is not valid: $reportedCommit"
                        $invalidReportedCommit = $true
                    } else {
                        $headRead = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', [string]$task.worktree, 'rev-parse', 'HEAD') -TimeoutSeconds 10
                        $branchRead = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', [string]$task.worktree, 'branch', '--show-current') -TimeoutSeconds 10
                        $statusRead = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', [string]$task.worktree, 'status', '--porcelain') -TimeoutSeconds 10
                        $head = ([string]$headRead.stdout).Trim()
                        $currentBranch = ([string]$branchRead.stdout).Trim()
                        if ($headRead.exitCode -ne 0 -or $branchRead.exitCode -ne 0 -or $statusRead.exitCode -ne 0) {
                            $validationError = "Worker Git state could not be verified."
                        } elseif ($head -ne $resolvedCommit) {
                            $validationError = "Worker HEAD '$head' does not match result commit '$resolvedCommit'."
                        } elseif ($currentBranch -ne [string]$task.branch) {
                            $validationError = "Worker worktree is on '$currentBranch', expected '$($task.branch)'."
                        } elseif ([string]$statusRead.stdout) {
                            $validationError = "Worker worktree is not clean."
                        } else {
                            $remote = if ([string]$config.remote) { [string]$config.remote } else { 'origin' }
                            $development = if ([string]$config.developmentBranch) { [string]$config.developmentBranch } else { 'develop' }
                            $baseRef = "$remote/$development"
                            try {
                                $series = Get-FactoryTaskCommitSeries -Worktree ([string]$task.worktree) -Commit $resolvedCommit -BaseRef $baseRef
                                if ($reworkRequestedAt -and [string]$task.commit) {
                                    $isCiFailureRework = [string](Get-FactoryNestedValue $task 'reworkCause') -eq 'pr-ci-failure'
                                    $anchor = [string]$task.commit
                                    $verification = Get-FactoryNestedValue -Target $task -Name 'verificationSync'
                                    $preparedAt = [string](Get-FactoryNestedValue -Target $verification -Name 'preparedAt' -Default '')
                                    # CI rework always checks against the retained PR tip.
                                    if (-not $isCiFailureRework -and $preparedAt -and
                                        (ConvertTo-FactoryUtcDateTime $preparedAt) -gt (ConvertTo-FactoryUtcDateTime $reworkRequestedAt)) {
                                        $anchor = if ($recheckingConflictResult) { [string]$verification.commit }
                                            else { [string](Get-FactoryNestedValue $verification 'retainedCommit' ([string]$verification.commit)) }
                                    }
                                    $ancestry = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', [string]$task.worktree, 'merge-base', '--is-ancestor', $anchor, $resolvedCommit) -TimeoutSeconds 10
                                    $allowUnchangedCiRework = $anchor -ceq $resolvedCommit -and (Test-FactoryCiReworkAtPrHead $task)
                                    # Verification may have rebased the PR head or an appended commit.
                                    # Check its replay against the retained task series. A historical
                                    # result reopened for conflict recovery still uses that path.
                                    $retainsHistory = (
                                        $ancestry.exitCode -eq 0 -and ($anchor -cne $resolvedCommit -or $allowUnchangedCiRework)
                                    ) -or (
                                        -not $recheckingConflictResult -and
                                        $ancestry.exitCode -in @(0, 1) -and
                                        (Test-FactoryReworkRetainsHistory -Task $task -Series $series)
                                    )
                                    if ((Get-FactoryNestedValue $task 'reworkCause') -eq 'google-sync') {
                                        # Only a replay recorded by sync-task for this exact session
                                        # may finish without appending a new implementation commit.
                                        . (Join-Path $PSScriptRoot 'google-worker-sync.ps1')
                                        if (-not (Test-FactoryGoogleSyncReplay $task $verification $series.baseCommit $anchor $resolvedCommit)) {
                                            throw 'Automatic sync requires the current verified replay.'
                                        }
                                        $retainsHistory = $true
                                    }
                                    if (-not $retainsHistory) {
                                        if ($isCiFailureRework) {
                                            throw "Rework must append commits after the retained task history."
                                        }
                                        $conflict = Get-FactoryNestedValue -Target $task -Name 'syncConflict'
                                        $conflictBase = [string](Get-FactoryNestedValue -Target $conflict -Name 'baseCommit' -Default '')
                                        $conflictAt = [string](Get-FactoryNestedValue -Target $conflict -Name 'failedAt' -Default '')
                                        $candidateBase = [string]$series.baseCommit
                                        $worktree = [string]$task.worktree
                                        $markerMatchesTask = $conflictBase -match '^[a-fA-F0-9]{40}$' -and
                                            [string](Get-FactoryNestedValue $conflict 'baseRef') -ceq $baseRef -and
                                            [string](Get-FactoryNestedValue $conflict 'retainedCommit' $task.commit) -ceq [string]$task.commit -and
                                            $conflictAt -and (ConvertTo-FactoryUtcDateTime $conflictAt) -le (ConvertTo-FactoryUtcDateTime $resultEvent.capturedAt)
                                        $staleMarker = $markerMatchesTask -and $conflictBase -cne $candidateBase -and
                                            (Invoke-FactoryNativeProcess git @('-C', $worktree, 'merge-base', '--is-ancestor', $conflictBase, $candidateBase) -TimeoutSeconds 10).exitCode -eq 0
                                        $developmentHead = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', [string]$task.worktree, 'rev-parse', "$baseRef^{commit}") -TimeoutSeconds 10
                                        $currentBase = if ($developmentHead.exitCode -eq 0) { ([string]$developmentHead.stdout).Trim() } else { '' }
                                        $conflictProven = $markerMatchesTask -and $conflictBase -ceq $candidateBase
                                        # A missing or older marker requires proof against the actual
                                        # replacement base, which must be current as of this rework.
                                        if (($null -eq $conflict -or $staleMarker) -and $currentBase) {
                                            $reworkHeadRead = Invoke-FactoryNativeProcess git @('-C', $worktree, 'rev-list', '-g', "--before=$reworkRequestedAt", '-1', "refs/remotes/$baseRef") -TimeoutSeconds 10
                                            $reworkHead = if ($reworkHeadRead.exitCode -eq 0) { ([string]$reworkHeadRead.stdout).Trim() } else { '' }
                                            if (-not $reworkHead -and $candidateBase -ceq $currentBase) { $reworkHead = $currentBase }
                                            $conflictProven = $reworkHead -match '^[a-fA-F0-9]{40}$' -and
                                                (Invoke-FactoryNativeProcess git @('-C', $worktree, 'merge-base', '--is-ancestor', $reworkHead, $candidateBase) -TimeoutSeconds 10).exitCode -eq 0 -and
                                                (Test-FactoryReworkBaseConflict -Worktree $worktree -RetainedCommit ([string]$task.commit) -BaseCommit $candidateBase)
                                        }
                                        if (-not $conflictProven -or -not $currentBase -or
                                            (Invoke-FactoryNativeProcess git @('-C', $worktree, 'merge-base', '--is-ancestor', $candidateBase, $currentBase) -TimeoutSeconds 10).exitCode -ne 0) {
                                            throw "Rework must append commits after the retained task history."
                                        }
                                        $conflictRecovery = $true
                                    }
                                } elseif ($reworkRequestedAt) {
                                    # The first result after a guarded reset must still account for the pre-reset work.
                                    $unrecordedConflict = Get-FactoryReworkSyncConflict -Task $task -Config $config -AsOf (ConvertTo-FactoryUtcDateTime $resultEvent.capturedAt)
                                    if ($null -ne $unrecordedConflict) {
                                        $baseAncestry = Invoke-FactoryNativeProcess git @(
                                            '-C', [string]$task.worktree, 'merge-base', '--is-ancestor', [string]$unrecordedConflict.baseCommit, [string]$series.baseCommit
                                        ) -TimeoutSeconds 10
                                        if ($baseAncestry.exitCode -notin @(0, 1)) { throw 'Cannot verify the sync conflict base.' }
                                        $conflictRecovery = $baseAncestry.exitCode -eq 0
                                    }
                                }
                                $derivedFiles = @(Get-FactoryChangedFiles -Worktree ([string]$task.worktree) -Commit $resolvedCommit -BaseCommit $series.baseCommit)
                                if ($conflictRecovery) {
                                    $resolvedToBase = @(Assert-FactoryReworkConflictFiles -Task $task -Series $series `
                                        -DerivedFiles $derivedFiles -UnrecordedConflict $unrecordedConflict -Config $config)
                                } elseif ($resultCommitMatchesTask -and (Test-FactoryTaskHasValidatedResult $task)) {
                                    # A follow-up can revalidate the accepted event after its marker was cleared.
                                    $resolvedToBase = @(Get-FactoryNestedValue $task.workerResult 'conflictsResolvedToBase' @())
                                }
                                $sizeResult = Get-FactoryCommitSizeResult -Task $task -Series $series -Policy $commitSizePolicy -Report $result
                                if ($sizeResult.violations.Count -gt 0) {
                                    $sizeCorrection = Format-FactoryCommitSizeCorrection $sizeResult $commitSizePolicy
                                }
                            } catch {
                                $validationError = "Worker commit series is invalid: $($_.Exception.Message)"
                            }
                        }
                        if (-not $validationError -and -not $sizeCorrection -and $null -ne $series) {
                            $problem = ''
                            if (-not $snapshotPass) {
                                try {
                                    $required = Get-FactoryPublicSnapshotChecker $context.repositoryRoot $series.baseCommit
                                } catch { $problem = $_.Exception.Message }
                                if (-not $problem -and $required) {
                                    $snapshotChecks[$taskId] = @{
                                        base=$series.baseCommit; commit=$resolvedCommit; session=$expectedEventSessionId
                                        status=$task.status; denial=''; problem=''; receipt=$null
                                    }
                                    # A terminal session may already be awaiting review or held.
                                    # Its result is still pending, even if this process stops here.
                                    Set-FactoryProperty $task.backgroundSession 'pendingPublicSnapshot' $task.status
                                    $metadataChanged = $true
                                    Add-ReconcileTransition $task $before
                                    continue
                                }
                            } else {
                                $check = $snapshotChecks[$taskId]
                                if ($check.commit -cne $resolvedCommit -or $check.base -cne $series.baseCommit -or
                                    $check.session -cne $expectedEventSessionId) { continue }
                                $validationError = $check.denial
                                $problem = $check.problem
                                if ($check.receipt) { Set-FactoryProperty $result 'publicMirrorCheck' $check.receipt }
                            }
                            if ($problem) {
                                # Blocked tasks raise attention and are revisited on the next
                                # reconciliation. Do not consume the event or discard its SHA.
                                Set-FactoryProperty $task 'status' 'blocked'
                                Set-FactoryProperty $task 'error' "Public mirror validation pending: $problem"
                                Set-FactoryProperty $task 'updatedAt' (Get-FactoryUtcTimestamp)
                                $metadataChanged = $true
                                if ($before -ne 'blocked') {
                                    $changes.Add([pscustomobject]@{taskId=$taskId; from=$before; to='blocked'; reason=$task.error})
                                }
                                continue
                            }
                        }
                        if (-not $validationError -and -not $sizeCorrection -and $null -ne $series) {
                            $reportedFilesPresent = $null -ne $result.PSObject.Properties["changedFiles"]
                            $reportedFiles = if ($reportedFilesPresent) {
                                @(Get-FactoryNestedValue -Target $result -Name "changedFiles" -Default @() | ForEach-Object { [string]$_ })
                            } else { @() }
                            Set-FactoryProperty -Target $result -Name "changedFiles" -Value $derivedFiles
                            if ($resolvedToBase.Count) { Set-FactoryProperty $result 'conflictsResolvedToBase' $resolvedToBase }
                            Set-FactoryProperty -Target $result -Name 'baseCommit' -Value ([string]$series.baseCommit)
                            Set-FactoryProperty -Target $result -Name 'commits' -Value @($series.commits)
                            Set-FactoryProperty -Target $result -Name 'commitSizes' -Value $sizeResult.sizes
                            Set-FactoryProperty -Target $result -Name 'commitNotes' -Value @($sizeResult.sizes |
                                Where-Object { Get-FactoryNestedValue $_ 'oversizeReason' } | Select-Object commit, oversizeReason)
                            if ($reportedFilesPresent) {
                                $changedFilesDiagnostic = Get-FactoryChangedFilesDiagnostic `
                                    -DerivedFiles $derivedFiles `
                                    -ReportedFiles $reportedFiles
                            }
                            if ($reportedFilesPresent -and -not [bool]$changedFilesDiagnostic.matches) {
                                Set-FactoryProperty -Target $resultEvent -Name "changedFilesDiagnostic" -Value $changedFilesDiagnostic
                                Write-FactoryJsonAtomic -Path $resultPath -Value $resultEvent
                                if (
                                    $latestEventIsCurrent -and
                                    (ConvertTo-FactoryUtcDateTime -Value (Get-FactoryNestedValue -Target $latestEvent -Name "capturedAt")) -eq
                                        (ConvertTo-FactoryUtcDateTime -Value (Get-FactoryNestedValue -Target $resultEvent -Name "capturedAt"))
                                ) {
                                    Set-FactoryProperty -Target $latestEvent -Name "changedFilesDiagnostic" -Value $changedFilesDiagnostic
                                    Set-FactoryProperty -Target $latestEvent -Name "payload" -Value $result
                                    Write-FactoryJsonAtomic -Path $latestPath -Value $latestEvent
                                }
                            }
                        }
                    }
                }
            }

            # Read the event metadata before replacing the accepted result. A
            # malformed follow-up must leave the prior publication evidence intact.
            $eventWarning = ""
            if ($pendingSnapshot) {
                $task.backgroundSession.PSObject.Properties.Remove('pendingPublicSnapshot')
                $metadataChanged = $true
            }
            if (-not $validationError -and $resultStatus -eq "completed" -and $followupAfterResult) {
                $followupText = if ($latestKind -eq "invalid-marker") {
                    "Invalid $([string]$latestEvent.payload.marker) follow-up: $([string]$latestEvent.payload.error)"
                } else {
                    "Worker follow-up after the validated result: $([string]$latestEvent.lastAssistantMessage)"
                }
                $eventWarning = ([regex]::Replace($followupText.Trim(), '\s+', ' '))
                if ($eventWarning.Length -gt 240) { $eventWarning = $eventWarning.Substring(0, 240) + "..." }
            }
            if ($resultIsCurrent -and -not $sizeCorrection) {
                $resultTimestamp = ConvertTo-FactoryRoundtripTimestamp -Value $resultEvent.capturedAt
            }
            if ($sizeCorrection) {
                $correction = [pscustomobject]@{
                    sessionId = $expectedEventSessionId; capturedAt = [string]$resultEvent.capturedAt
                    head = $resolvedCommit; resetTo = $sizeResult.resetTo
                    message = $sizeCorrection; delivery = 'pending'
                }
                Set-FactoryProperty $task 'commitSizeCorrection' $correction
                Set-FactoryProperty $task 'status' 'running'
                Set-FactoryProperty $task 'error' $sizeCorrection
                $resultWasRejected = $true
                $metadataChanged = $true
            } elseif ($validationError) {
                if ($recoverFailedConflictResult) {
                    Set-FactoryProperty -Target $task -Name 'conflictRecoveryCheckedAt' -Value (Get-FactoryUtcTimestamp)
                    Set-FactoryProperty -Target $task -Name 'conflictRecoveryCheckVersion' -Value $conflictRecoveryCheckVersion
                }
                if ($followupAfterResult -and $invalidMarkerIsCurrent -and [string]$latestEvent.payload.marker -eq "FACTORY_RESULT") {
                    $markerError = [string](Get-FactoryNestedValue -Target $latestEvent.payload -Name "error" -Default "The marker JSON could not be parsed.")
                    Set-FactoryProperty -Target $task -Name "status" -Value "awaiting-input"
                    Set-FactoryProperty -Target $task -Name "error" -Value "Invalid FACTORY_RESULT payload: $markerError Worktree and commits are retained. Ask the worker via factory chat $taskId to emit a corrected FACTORY_RESULT report; publication remains gated."
                    Set-FactoryProperty -Target $task -Name "markerErrorRecordedAt" -Value (ConvertTo-FactoryRoundtripTimestamp -Value $latestEvent.capturedAt)
                } else {
                    Set-FactoryProperty -Target $task -Name "status" -Value $(if ($invalidReportedCommit) { "awaiting-input" } else { "failed" })
                    Set-FactoryProperty -Target $task -Name "error" -Value $validationError
                }
            } elseif ($resultStatus -eq "completed") {
                Set-FactoryProperty -Target $task -Name "commit" -Value $resolvedCommit
                Set-FactoryProperty -Target $task -Name 'retainedCommitSizes' -Value $sizeResult.sizes
                Set-FactoryProperty $task 'commitSizeCorrection' $null
                Set-FactoryProperty -Target $task -Name "workerResult" -Value $result
                if ($recoverFailedConflictResult) {
                    Set-FactoryProperty -Target $task -Name 'conflictRecoveryCheckedAt' -Value (Get-FactoryUtcTimestamp)
                    Set-FactoryProperty -Target $task -Name 'conflictRecoveryCheckVersion' -Value $conflictRecoveryCheckVersion
                }
                if ($resultIsCurrent) {
                    Set-FactoryProperty -Target $task -Name "status" -Value "awaiting-review"
                    $invalidateReview = $true
                    Set-FactoryProperty -Target $task -Name "pendingInstructions" -Value $null
                    Set-FactoryProperty -Target $task -Name "reworkRequestedAt" -Value $null
                    Set-FactoryProperty -Target $task -Name "reworkCause" -Value $null
                    if ($conflictRecovery) { Set-FactoryProperty -Target $task -Name 'syncConflict' -Value $null }
                    Set-FactoryProperty -Target $task -Name "error" -Value $null
                } elseif ([string]$task.status -eq "awaiting-input") {
                    Set-FactoryProperty -Target $task -Name "status" -Value "awaiting-review"
                    Set-FactoryProperty -Target $task -Name "error" -Value $null
                }
            } elseif ($resultStatus -eq "blocked") {
                Set-FactoryProperty -Target $task -Name "workerResult" -Value $result
                Set-FactoryProperty -Target $task -Name "status" -Value "blocked"
                Set-FactoryProperty -Target $task -Name "error" -Value ([string]$result.blockingReason)
            } else {
                Set-FactoryProperty -Target $task -Name "workerResult" -Value $result
                Set-FactoryProperty -Target $task -Name "status" -Value "failed"
                Set-FactoryProperty -Target $task -Name "error" -Value ([string]$result.blockingReason)
            }
            if ($resultIsCurrent -and -not $sizeCorrection) {
                Set-FactoryProperty -Target $task -Name "resultRecordedAt" -Value $resultTimestamp
            }
            if ([string](Get-FactoryNestedValue -Target $task -Name "workerEventWarning" -Default "") -ne $eventWarning) {
                Set-FactoryProperty -Target $task -Name "workerEventWarning" -Value $eventWarning
                $metadataChanged = $true
            }
        } elseif ($toolInterruptionAt) {
            # A rejected tool can end the turn without a Stop hook while
            # Agent View still reports working. Keep this attempt attachable.
            Set-FactoryProperty $task 'status' 'awaiting-input'
            Set-FactoryProperty $task 'error' "Tool use interrupted. Run claude attach $expectedBackgroundId then /factory continue <answer>."
            Set-FactoryProperty $task 'inSessionWaiting' ([pscustomobject]@{
                kind = 'tool-interruption'; capturedAt = ConvertTo-FactoryRoundtripTimestamp $toolInterruptionAt
                sessionId = $expectedEventSessionId; backgroundId = $expectedBackgroundId; attempt = Get-FactoryNestedValue $task 'attempts' 1
            })
        } elseif ($resultWasRejected -and $latestKind -eq 'result') {
            # The current event requires a correction, even if the runtime
            # briefly reports a finished turn before delivery.
        } elseif (
            $invalidMarkerIsCurrent -and
            [string]$task.status -in @("starting", "planning", "running", "awaiting-input")
        ) {
            $marker = [string](Get-FactoryNestedValue -Target $latestEvent.payload -Name "marker" -Default "FACTORY marker")
            $markerError = [string](Get-FactoryNestedValue -Target $latestEvent.payload -Name "error" -Default "The marker JSON could not be parsed.")
            # A malformed envelope is a reporting problem, not a failed code
            # change. Keep artifacts and require correction; do not synthesize
            # a validated result or make the task eligible for review/GO.
            Set-FactoryProperty -Target $task -Name "status" -Value "awaiting-input"
            Set-FactoryProperty -Target $task -Name "error" -Value "Invalid $marker payload: $markerError Worktree and commits are retained. Ask the worker via factory chat $taskId to emit a corrected $marker report; publication remains gated."
            Set-FactoryProperty -Target $task -Name "markerErrorRecordedAt" -Value (ConvertTo-FactoryRoundtripTimestamp -Value $latestEvent.capturedAt)
        } elseif ($null -ne $sessionRow -or $sessionMarkedMissing -or $recordedSessionState -eq 'done') {
            $sessionState = [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name "state" -Default "")
            if (Test-FactoryTaskHasCurrentWorkerResult -Task $task) {
                # Only this delivery's result outranks a lagging or vanished session row.
            } elseif ($sessionState -eq "working" -and [string]$task.status -in @("starting", "planning")) {
                Set-FactoryProperty -Target $task -Name "status" -Value $(if ([string]$task.startMode -eq "interactive") { "planning" } else { "running" })
            } elseif ($sessionState -eq "blocked" -and [string]$task.status -in @("starting", "planning", "running")) {
                $blockedAt = Get-FactoryNestedValue -Target $task.backgroundSession -Name "blockedAt"
                $parsedBlockedAt = ConvertFrom-FactoryRoundtripTimestamp -Value $blockedAt
                $blockedSeconds = if ([bool]$parsedBlockedAt.success) {
                    [Math]::Max(0.0, ([DateTime]::UtcNow - ([DateTime]$parsedBlockedAt.value)).TotalSeconds)
                } else { 0 }
                if ($permissionPrompt -and [int]$blockedSeconds -ge $permissionPromptRecoverySeconds) {
                    $recovery = Get-FactoryNestedValue -Target $task -Name 'permissionPromptRecovery'
                    $attempts = [int](Get-FactoryNestedValue -Target $recovery -Name 'attempts' -Default 0)
                    $pendingTool = Get-FactoryPendingPermissionTool -SessionRow $sessionRow
                    $exhausted = $attempts -ge 1
                    $reason = if ($exhausted) {
                        "Claude worker again waited on a permission prompt for tool '$pendingTool' after automatic relaunch. Operator inspection is required."
                    } else {
                        "Claude worker waited on a permission prompt for tool '$pendingTool' for at least $permissionPromptRecoverySeconds seconds. Scheduler will relaunch it automatically."
                    }
                    Set-FactoryProperty -Target $task -Name 'permissionPromptRecovery' -Value ([pscustomobject]@{
                        attempts = $attempts; state = $(if ($exhausted) { 'exhausted' } else { 'pending' })
                        sessionId = $expectedBackgroundId; pendingTool = $pendingTool; detectedAt = Get-FactoryUtcTimestamp
                    })
                    Set-FactoryProperty -Target $task -Name 'status' -Value 'blocked'
                    Set-FactoryProperty -Target $task -Name 'holdReason' -Value $reason
                    Set-FactoryProperty -Target $task -Name 'error' -Value $reason
                    Set-FactoryProperty -Target $task -Name 'inSessionWaiting' -Value ([pscustomobject]@{
                        sessionId = $expectedEventSessionId; capturedAt = Get-FactoryUtcTimestamp; kind = 'permission-prompt'
                        backgroundId = $expectedBackgroundId; attempt = Get-FactoryNestedValue $task 'attempts' 1
                    })
                } elseif (-not $permissionPrompt -and $blockedSeconds -ge ($blockedSessionTimeoutMinutes * 60)) {
                    $blockedReason = [string](Get-FactoryNestedValue -Target $task.backgroundSession -Name "blockedReason" -Default "reason unavailable")
                    $blockedReason = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $task.backgroundSession 'promptStall') 'reason' $blockedReason)
                    $blockedMinutes = [Math]::Floor($blockedSeconds / 60)
                    $holdReason = "Worker session remained blocked for at least $blockedMinutes minute(s). Waiting for: $blockedReason"
                    Set-FactoryProperty -Target $task -Name "status" -Value "blocked"
                    Set-FactoryProperty -Target $task -Name "holdReason" -Value $holdReason
                    Set-FactoryProperty -Target $task -Name "error" -Value $holdReason
                    Set-FactoryProperty -Target $task -Name "inSessionWaiting" -Value ([pscustomobject]@{
                        sessionId = $expectedEventSessionId; capturedAt = Get-FactoryUtcTimestamp; kind = "blocked-timeout"
                        backgroundId = $expectedBackgroundId; attempt = Get-FactoryNestedValue $task 'attempts' 1
                    })
                }
            } elseif ($sessionState -eq "failed" -and [string]$task.status -in @("starting", "planning", "running")) {
                Set-FactoryProperty -Target $task -Name "status" -Value "failed"
                Set-FactoryProperty -Target $task -Name "error" -Value "Worker session failed before a valid FACTORY_RESULT was captured."
            } elseif ($sessionState -eq "stopped" -and [string]$task.status -in @("starting", "planning", "running")) {
                Set-FactoryProperty -Target $task -Name "status" -Value "held"
                Set-FactoryProperty -Target $task -Name "holdReason" -Value "background session stopped without a FACTORY_RESULT"
                Set-FactoryProperty -Target $task -Name "error" -Value "Background session stopped without a FACTORY_RESULT. Use /factory retry or /factory answer."
            } elseif (
                $sessionState -eq "done" -and
                [string]$task.status -in @("starting", "planning", "running")
            ) {
                if ($latestEventIsCurrent -and [string]$latestEvent.kind -eq 'message' -and
                    ([string]$task.status -eq 'running' -or -not (Get-FactoryNestedValue -Target $task -Name 'planRecordedAt'))) {
                    Set-FactoryProperty -Target $task -Name "status" -Value "awaiting-input"
                    Set-FactoryProperty -Target $task -Name "error" -Value "Worker session finished after an unvalidated message and no FACTORY_RESULT. Open factory chat $taskId to inspect it and request a corrected result."
                    Set-FactoryProperty -Target $task -Name 'inSessionWaiting' -Value ([pscustomobject]@{
                        sessionId = $expectedEventSessionId; capturedAt = $latestEvent.capturedAt; kind = 'message'
                    })
                } elseif (-not $latestEventIsCurrent -and [string]$task.startMode -eq "interactive") {
                    Set-FactoryProperty -Target $task -Name "status" -Value "awaiting-input"
                } elseif (-not $latestEventIsCurrent) {
                    Set-FactoryProperty -Target $task -Name "status" -Value "failed"
                    Set-FactoryProperty -Target $task -Name "error" -Value "Worker ended without a captured FACTORY_RESULT."
                }
            }
        }

        # A delivered rework has consumed its instructions. Ordinary retry
        # cannot safely replay it or discard the retained result. Resolve both
        # newly detected prompts and pending claims from older schedulers here.
        if ($sessionRuntime -eq 'claude' -and [string]$task.status -eq 'blocked' -and
            ($reworkRequestedAt -or $taskCommit -or $null -ne $workerResult)) {
            $recovery = Get-FactoryNestedValue $task 'permissionPromptRecovery'
            if ((Get-FactoryNestedValue $recovery 'state') -eq 'pending' -and
                (Get-FactoryNestedValue $recovery 'sessionId') -eq $expectedBackgroundId) {
                $tool = Get-FactoryNestedValue $recovery 'pendingTool' 'unknown tool'
                $reason = if ($reworkRequestedAt) {
                    "Claude requested permission to use '$tool'. Automatic retry cannot safely replay the rework instructions. Inspect the retained session with factory chat $taskId."
                } else {
                    "Claude requested permission to use '$tool'. Automatic retry cannot replace a retained result or commit. Run factory inspect $taskId."
                }
                Set-FactoryProperty $recovery 'state' 'exhausted'
                Set-FactoryProperty $task 'error' $reason
                Set-FactoryProperty $task 'holdReason' $reason
                Set-FactoryProperty $task 'updatedAt' (Get-FactoryUtcTimestamp)
                $metadataChanged = $true
            }
        }

        if (-not $WorkerStopTaskId -and $resultWasRejected -and $latestKind -eq 'result' -and
            $sessionRuntime -eq 'codex' -and $null -ne $sessionRow -and -not $sessionRow.processAlive -and
            [string]$task.status -eq 'running') {
            if ($correction.delivery -eq 'pending') {
                $codexCorrections.Add([pscustomobject]@{ taskId = $taskId; correction = $correction })
            } elseif ($correction.delivery -eq 'resumed') {
                $correction.delivery = 'failed'
                Set-FactoryProperty $task 'error' "$($correction.message) The Codex continuation ended without a new result. Open factory chat $taskId to continue the same session. $($sessionRow.error)"
            }
        }
        if ([string]$task.status -in @("awaiting-input", "blocked") -and $latestEventIsCurrent -and -not $toolInterruptionAt) {
            $waitingKind = [string]$latestEvent.kind
            # An earlier plan must not replace a later runtime timeout.
            if (($task.status -eq 'awaiting-input' -and $waitingKind -in @("plan", "invalid-marker")) -or
                ($task.status -eq 'blocked' -and $waitingKind -eq "result" -and [string]$latestEvent.payload.status -eq "blocked")) {
                Set-FactoryProperty -Target $task -Name "inSessionWaiting" -Value ([pscustomobject]@{
                    sessionId = $expectedEventSessionId; capturedAt = $latestEvent.capturedAt; kind = $waitingKind
                })
            }
        }
        if (Resume-FactoryTaskFromInSessionReply -Context $context -Task $task -SessionRow $sessionRow) { $metadataChanged = $true }
        $inSessionReply = Get-FactoryNestedValue -Target $task -Name "inSessionReply"
        if ([string]$task.status -eq "running" -and $latestEventIsCurrent -and
            [string]$latestEvent.kind -eq "message" -and $null -ne $inSessionReply -and
            [string]$inSessionReply.sessionId -eq $expectedEventSessionId -and
            (ConvertTo-FactoryUtcDateTime -Value $latestEvent.capturedAt) -gt (ConvertTo-FactoryUtcDateTime -Value $inSessionReply.capturedAt)) {
            Set-FactoryProperty -Target $task -Name "status" -Value "awaiting-input"
            Set-FactoryProperty -Target $task -Name "inSessionWaiting" -Value ([pscustomobject]@{
                sessionId = $expectedEventSessionId; capturedAt = $latestEvent.capturedAt; kind = "message"
            })
        }

        Add-ReconcileTransition $task $before
        if ($invalidateReview) {
            Set-FactoryProperty -Target $task -Name "review" -Value $null
            Set-FactoryProperty -Target $task -Name "approval" -Value $null
            $metadataChanged = $true
        }
        } catch {
            $failure = "Reconciliation failed for task '$taskId': $($_.Exception.Message)"
            Set-FactoryProperty -Target $task -Name "status" -Value "failed"
            Set-FactoryProperty -Target $task -Name "error" -Value $failure
            Set-FactoryProperty -Target $task -Name "updatedAt" -Value (Get-FactoryUtcTimestamp)
            $metadataChanged = $true
            if ($before -ne "failed") {
                $changes.Add([pscustomobject]@{ taskId = $taskId; from = $before; to = "failed"; reason = $failure })
            }
        }
    }

    if ($changes.Count -gt 0 -or $metadataChanged) {
        Set-FactoryProperty -Target $state -Name "updatedAt" -Value (Get-FactoryUtcTimestamp)
        Write-FactoryJsonAtomic -Path $context.statePath -Value $state
    }
    Exit-FactoryMutex -Mutex $mutex
    $mutex = $null
}

try {
    . $reconcilePass $false
    if ($snapshotChecks.Count) {
        # Never hold the state mutex while Python scans an entire tree. Re-read
        # state and revalidate the session, event, clean HEAD and series afterward.
        foreach ($check in $snapshotChecks.Values) {
            try {
                $check.receipt = Assert-FactoryPublicSnapshot $context.repositoryRoot $check.base $check.commit
            } catch [IO.InvalidDataException] {
                $check.denial = $_.Exception.Message
            } catch {
                $check.problem = $_.Exception.Message
            }
        }
        . $reconcilePass $true
    }

    # Share this request's Agent View snapshot with in-process status only.
    # Never serialize unrelated sessions into reconciliation output.
    if ($null -ne $ClaudeRowsOut -and $null -ne $claudeListing) { $ClaudeRowsOut.Value = $agentRows }
    [ordered]@{
        changed = $changes.Count
        metadataChanged = $metadataChanged
        transitions = @($changes | ForEach-Object { $_ })
        sessionsSeen = $agentRows.Count + $codexSessionsSeen + $googleSessionsSeen
        googleSessionsSeen = $googleSessionsSeen
        claudeSessionsSeen = $agentRows.Count
        codexSessionsSeen = $codexSessionsSeen
    } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
} finally {
    Exit-FactoryMutex -Mutex $mutex
    foreach ($pending in $codexCorrections) {
        try {
            Send-FactoryCodexCommitSizeCorrection -Context $context -Config $config -TaskId $pending.taskId `
                -Correction $pending.correction -CodexCommand $CodexCommand
        } catch { [Console]::Error.WriteLine("Could not deliver the commit size correction for $($pending.taskId): $($_.Exception.Message)") }
    }
    # Stop exact stalled sessions outside the ledger lock. Retain their checkout,
    # branch and transcript, and release capacity only after a verified stop.
    foreach ($stalledTask in $stalledWorkers) {
        try {
            if ([string](Get-FactoryNestedValue $stalledTask.backgroundSession 'runtime') -eq 'google') {
                $null = Stop-FactoryGoogleWorkerProcess $stalledTask.backgroundSession
            } elseif ([string](Get-FactoryNestedValue $stalledTask.backgroundSession 'runtime') -eq 'codex') {
                $null = Stop-FactoryCodexWorkerProcess -Session $stalledTask.backgroundSession
            } else {
                Stop-FactoryClaudeSessionAndWait -ClaudeCommand $ClaudeCommand -BackgroundId ([string]$stalledTask.backgroundSession.id)
            }
            $stopLock = Enter-FactoryMutex -ProjectKey $context.projectKey
            try {
                $stoppedState = Read-FactoryJson -Path $context.statePath
                $stoppedTask = Get-FactoryTask -State $stoppedState -TaskId ([string]$stalledTask.id)
                if ([string]$stoppedTask.backgroundSession.id -eq [string]$stalledTask.backgroundSession.id) {
                    Set-FactoryProperty -Target $stoppedTask.backgroundSession -Name 'state' -Value 'stopped'
                    Write-FactoryJsonAtomic -Path $context.statePath -Value $stoppedState
                }
            } finally { Exit-FactoryMutex -Mutex $stopLock }
        } catch { [Console]::Error.WriteLine("Could not stop stalled worker $($stalledTask.id): $($_.Exception.Message)") }
    }
}

# Record the sessions this pass observed, outside the ledger lock. The first
# full pass also backfills tasks that ran before the session index existed.
Invoke-FactorySessionIndexSafely 'reconciliation' {
    if (-not $WorkerStopTaskId) { $null = Invoke-FactorySessionIndexBackfill $context $state $config }
    foreach ($warning in @(Sync-FactorySessionIndex $context $state $WorkerStopTaskId)) { [Console]::Error.WriteLine($warning) }
}
