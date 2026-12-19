#requires -Version 7.6
Set-StrictMode -Version 2.0
# Keep helpers a caller has already loaded (and any test doubles of them).
if ($null -eq (Get-Command Write-FactoryJsonAtomic -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'factory-common.ps1')
}

# Per-task index of the orchestrator and worker sessions of every attempt.
# It records where transcripts are; transcripts are never copied or changed.
$script:FactorySessionIndexClosedTasks = @('done', 'rejected')
$script:FactorySessionIndexEndedStates = @('stopped', 'done', 'failed')

function ConvertTo-FactorySessionEngine {
    param([string]$Runtime)
    switch ($Runtime) {
        'codex' { 'codex' }
        { $_ -in @('google', 'gemini') } { 'gemini' }
        default { 'claude' }
    }
}

function Get-FactoryClaudeProjectsPath {
    $root = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.claude' }
    return Join-Path $root 'projects'
}

function Get-FactoryCodexHomePath {
    if ($env:CODEX_HOME) { return $env:CODEX_HOME }
    return Join-Path ([Environment]::GetFolderPath('UserProfile')) '.codex'
}

function Test-FactoryTranscriptPathAllowed {
    param([Parameter(Mandatory = $true)]$Context, [string]$Path)
    # Transcripts live only in Factory sessions, Claude projects and CODEX_HOME.
    if (-not $Path) { return $false }
    foreach ($root in @([string](Get-FactoryNestedValue $Context 'sessionsPath' ''), (Get-FactoryClaudeProjectsPath), (Get-FactoryCodexHomePath))) {
        if (-not $root) { continue }
        try { if (Test-FactoryPathInsideRoot -Path $Path -Root $root) { return $true } } catch { }
    }
    return $false
}

function Get-FactorySessionIndexPath {
    param([Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)][string]$TaskId)
    $directory = Join-Path ([string]$Context.projectData) 'session-index'
    return Join-Path $directory ((ConvertTo-FactoryTaskArtifactName -TaskId $TaskId) + '.json')
}

function Read-FactorySessionIndex {
    param([Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)][string]$TaskId)
    $path = Get-FactorySessionIndexPath $Context $TaskId
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return [pscustomobject]@{ version = 1; taskId = $TaskId; updatedAt = $null; entries = @() }
    }
    $index = Read-FactoryJson -Path $path
    if ([string](Get-FactoryNestedValue $index 'taskId' '') -cne $TaskId) {
        throw "Session index '$path' belongs to another task."
    }
    Set-FactoryProperty $index 'entries' @(@(Get-FactoryNestedValue $index 'entries' @()) | Where-Object { $null -ne $_ })
    return $index
}

function Update-FactorySessionIndex {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)][string]$TaskId,
        [Parameter(Mandatory = $true)][scriptblock]$Change
    )
    # A dedicated lock: index writers never take the task ledger lock, so a
    # caller holding the ledger lock cannot deadlock with another writer.
    $indexLock = Enter-FactoryMutex -ProjectKey "$([string]$Context.projectKey).session-index"
    try {
        $index = Read-FactorySessionIndex $Context $TaskId
        $indexEntries = [Collections.Generic.List[object]]::new()
        foreach ($item in @($index.entries)) { $indexEntries.Add($item) }
        if (-not (& $Change $indexEntries)) { return $false }
        $index.entries = $indexEntries.ToArray()
        Set-FactoryProperty $index 'updatedAt' (Get-FactoryUtcTimestamp)
        Write-FactoryJsonAtomic -Path (Get-FactorySessionIndexPath $Context $TaskId) -Value $index
        return $true
    } finally { Exit-FactoryMutex -Mutex $indexLock }
}

function Set-FactorySessionIndexEntry {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)][string]$TaskId,
        [Parameter(Mandatory = $true)][int]$Attempt,
        [Parameter(Mandatory = $true)][ValidateSet('orchestrator', 'worker', 'reviewer')][string]$Role,
        [Parameter(Mandatory = $true)][ValidateSet('claude', 'codex', 'gemini')][string]$Engine,
        [string]$SessionId = '',
        [string]$BackgroundId = '',
        [string]$TranscriptPath = '',
        [string]$StartedAt = '',
        [string]$EndedAt = '',
        [switch]$Reopen,
        [string]$Source = 'launch'
    )
    # Attempt 0 is a backfilled session whose attempt no record proves.
    if ((-not $SessionId -and -not $BackgroundId) -or $Attempt -lt 0 -or ($Attempt -eq 0 -and $Source -cne 'backfill')) { return $false }
    $transcript = if (Test-FactoryTranscriptPathAllowed $Context $TranscriptPath) { [IO.Path]::GetFullPath($TranscriptPath) } else { '' }
    return Update-FactorySessionIndex $Context $TaskId {
        param($Entries)
        $same = @($Entries | Where-Object {
            [int](Get-FactoryNestedValue $_ 'attempt' 0) -eq $Attempt -and [string]$_.role -ceq $Role -and
                [string]$_.engine -ceq $Engine -and (
                    ($SessionId -and [string](Get-FactoryNestedValue $_ 'sessionId' '') -ceq $SessionId) -or
                    ($BackgroundId -and [string](Get-FactoryNestedValue $_ 'backgroundId' '') -ceq $BackgroundId))
        })
        $known = @($same | Where-Object { $transcript -and [string](Get-FactoryNestedValue $_ 'transcriptPath' '') -ieq $transcript }) +
            @($same | Where-Object { -not [string](Get-FactoryNestedValue $_ 'transcriptPath' '') }) +
            @(if (-not $transcript) { $same })
        if ($known.Count -eq 0) {
            # A resumed session can write a new transcript file (for example a
            # Codex correction turn). It becomes a later segment of the session.
            $now = Get-FactoryUtcTimestamp
            foreach ($previous in $same) {
                if (-not [string](Get-FactoryNestedValue $previous 'endedAt' '')) { Set-FactoryProperty $previous 'endedAt' $now }
            }
            $Entries.Add([pscustomobject][ordered]@{
                taskId = $TaskId; attempt = if ($Attempt -gt 0) { $Attempt } else { $null }; role = $Role; engine = $Engine
                sessionId = if ($SessionId) { $SessionId } else { $null }
                transcriptPath = if ($transcript) { $transcript } else { $null }
                startedAt = if ($StartedAt) { $StartedAt } else { $now }
                endedAt = if ($EndedAt) { $EndedAt } else { $null }
                backgroundId = if ($BackgroundId) { $BackgroundId } else { $null }
                source = $Source
            })
            return $true
        }
        $target = $known[0]
        $updated = $false
        foreach ($field in @(@('sessionId', $SessionId), @('transcriptPath', $transcript), @('backgroundId', $BackgroundId))) {
            if ($field[1] -and -not [string](Get-FactoryNestedValue $target $field[0] '')) {
                Set-FactoryProperty $target $field[0] $field[1]
                $updated = $true
            }
        }
        # Sources disagree on when a session began (launch, first event):
        # keep the earliest one. Keep the first end: later polls move lastSeenAt.
        $began = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $target 'startedAt')
        $offered = ConvertFrom-FactoryRoundtripTimestamp $StartedAt
        if ($offered.success -and (-not $began.success -or $offered.value -lt $began.value)) {
            Set-FactoryProperty $target 'startedAt' $StartedAt
            $updated = $true
        }
        $ended = [string](Get-FactoryNestedValue $target 'endedAt' '')
        if ($Reopen -and $ended) { Set-FactoryProperty $target 'endedAt' $null; $updated = $true }
        elseif ($EndedAt -and -not $ended) { Set-FactoryProperty $target 'endedAt' $EndedAt; $updated = $true }
        return $updated
    }
}

function Close-FactorySessionIndexEntries {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)][string]$TaskId,
        [string]$EndedAt = '',
        [string]$Role = '',
        [int]$BeforeAttempt = 0,
        [string]$ExceptSessionId = ''
    )
    if (-not (Test-Path -LiteralPath (Get-FactorySessionIndexPath $Context $TaskId) -PathType Leaf)) { return $false }
    $stamp = if ($EndedAt) { $EndedAt } else { Get-FactoryUtcTimestamp }
    return Update-FactorySessionIndex $Context $TaskId {
        param($Entries)
        $closed = $false
        foreach ($candidate in $Entries) {
            if ([string](Get-FactoryNestedValue $candidate 'endedAt' '') -or ($Role -and [string]$candidate.role -cne $Role) -or
                ($BeforeAttempt -gt 0 -and [int]$candidate.attempt -ge $BeforeAttempt) -or
                ($ExceptSessionId -and [string](Get-FactoryNestedValue $candidate 'sessionId' '') -ceq $ExceptSessionId)) { continue }
            Set-FactoryProperty $candidate 'endedAt' $stamp
            $closed = $true
        }
        return $closed
    }
}

function Invoke-FactorySessionIndexSafely {
    param([Parameter(Mandatory = $true)][string]$Operation, [Parameter(Mandatory = $true)][scriptblock]$Action)
    # The index is history for readers: it must never fail a session operation.
    try { $null = & $Action }
    catch { [Console]::Error.WriteLine("Session index ($Operation) skipped: $(($_.Exception.Message -replace '[\r\n]+', ' ').Trim())") }
}

function Register-FactoryWorkerSessionIndex {
    param([Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)]$Task, [string]$Source = 'reconcile')
    $session = Get-FactoryNestedValue $Task 'backgroundSession'
    $attempt = [int](Get-FactoryNestedValue $Task 'attempts' 0)
    if ($null -eq $session -or $attempt -lt 1) { return $false }
    $state = [string](Get-FactoryNestedValue $session 'state' '')
    $ended = ''
    if ($state -in $script:FactorySessionIndexEndedStates) {
        foreach ($name in @('stoppedAt', 'missingAt', 'lastSeenAt')) {
            $ended = [string](Get-FactoryNestedValue $session $name '')
            if ($ended) { break }
        }
        if (-not $ended) { $ended = Get-FactoryUtcTimestamp }
    }
    return Set-FactorySessionIndexEntry -Context $Context -TaskId ([string]$Task.id) -Attempt $attempt -Role worker `
        -Engine (ConvertTo-FactorySessionEngine ([string](Get-FactoryNestedValue $session 'runtime' 'claude'))) `
        -SessionId ([string](Get-FactoryNestedValue $session 'sessionId' '')) `
        -BackgroundId ([string](Get-FactoryNestedValue $session 'id' '')) `
        -TranscriptPath ([string](Get-FactoryNestedValue $session 'transcriptPath' '')) `
        -StartedAt ([string](Get-FactoryNestedValue $session 'startedAt' '')) -EndedAt $ended `
        -Reopen:($state -in @('working', 'blocked')) -Source $Source
}

function Get-FactoryOrchestratorTranscriptHint {
    param([Parameter(Mandatory = $true)]$Context, [string]$Runtime, [string]$SessionId)
    # Google keeps its conversation in private data. Claude and Codex paths
    # are resolved from their own session stores when the index is read.
    if ($Runtime -eq 'google' -and $SessionId -cmatch '^[0-9a-f]{32}$') {
        return Join-Path ([string]$Context.sessionsPath) "google-orchestrator-$SessionId.json"
    }
    return ''
}

function Get-FactoryCurrentOrchestratorSession {
    param([Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)]$Config)
    $runtime = (Get-FactoryRuntimeSelection -Config $Config).orchestrator
    # Same file names as Get-FactoryOrchestratorIdentityPath.
    $name = if ($runtime -eq 'claude') { 'orchestrator-session.json' } else { "$runtime-orchestrator-session.json" }
    $path = Join-Path ([string]$Context.projectData) $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try { $identity = Read-FactoryJson -Path $path } catch { return $null }
    $sessionId = [string](Get-FactoryNestedValue $identity 'sessionId' '')
    $root = [string](Get-FactoryNestedValue $identity 'repositoryRoot' '')
    if (-not $sessionId -or -not $root -or -not (Test-FactorySamePath $root ([string]$Context.repositoryRoot))) { return $null }
    return [pscustomobject]@{
        runtime = $runtime; engine = ConvertTo-FactorySessionEngine $runtime; sessionId = $sessionId
        transcriptPath = Get-FactoryOrchestratorTranscriptHint $Context $runtime $sessionId
        updatedAt = [string](Get-FactoryNestedValue $identity 'updatedAt' '')
    }
}

function Register-FactoryOrchestratorSessionIndex {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)][string]$Runtime,
        [string]$SessionId,
        [string]$TranscriptPath = '',
        [string]$Source = 'orchestrator-start'
    )
    # One orchestrator conversation serves every open task attempt.
    $statePath = [string](Get-FactoryNestedValue $Context 'statePath' '')
    if (-not $SessionId -or -not $statePath -or -not (Test-Path -LiteralPath $statePath -PathType Leaf)) { return 0 }
    if (-not $TranscriptPath) { $TranscriptPath = Get-FactoryOrchestratorTranscriptHint $Context $Runtime $SessionId }
    $linked = 0
    foreach ($task in @((Read-FactoryJson -Path $statePath).tasks)) {
        $attempt = [int](Get-FactoryNestedValue $task 'attempts' 0)
        if ($attempt -lt 1 -or [string]$task.status -in $script:FactorySessionIndexClosedTasks) { continue }
        $null = Close-FactorySessionIndexEntries $Context ([string]$task.id) -Role orchestrator -ExceptSessionId $SessionId
        if (Set-FactorySessionIndexEntry -Context $Context -TaskId ([string]$task.id) -Attempt $attempt -Role orchestrator `
                -Engine (ConvertTo-FactorySessionEngine $Runtime) -SessionId $SessionId -TranscriptPath $TranscriptPath `
                -Reopen -Source $Source) { $linked++ }
    }
    return $linked
}

function Register-FactoryLaunchSessionIndex {
    param([Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)]$Task)
    $taskId = [string]$Task.id
    $attempt = [int](Get-FactoryNestedValue $Task 'attempts' 0)
    $null = Close-FactorySessionIndexEntries $Context $taskId -BeforeAttempt $attempt
    $null = Register-FactoryWorkerSessionIndex $Context $Task 'launch'
    $orchestrator = Get-FactoryCurrentOrchestratorSession $Context $Config
    if ($null -eq $orchestrator) { return }
    # The first attempt includes the orchestrator turns that created the task.
    $start = if ($attempt -eq 1) { [string](Get-FactoryNestedValue $Task 'createdAt' '') } else { '' }
    if (-not $start) { $start = [string](Get-FactoryNestedValue $Task 'launchStartedAt' '') }
    $null = Set-FactorySessionIndexEntry -Context $Context -TaskId $taskId -Attempt $attempt -Role orchestrator `
        -Engine $orchestrator.engine -SessionId $orchestrator.sessionId -TranscriptPath $orchestrator.transcriptPath `
        -StartedAt $start -Source 'launch'
}

function Sync-FactorySessionIndex {
    param([Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)]$State, [string]$TaskId = '')
    $warnings = [Collections.Generic.List[string]]::new()
    foreach ($task in @($State.tasks)) {
        $id = [string]$task.id
        if (($TaskId -and $id -cne $TaskId) -or [int](Get-FactoryNestedValue $task 'attempts' 0) -lt 1) { continue }
        try {
            if ([string]$task.status -notin $script:FactorySessionIndexClosedTasks) {
                $null = Register-FactoryWorkerSessionIndex $Context $task
                continue
            }
            # Close a finished task once: its index is then newer than the task.
            $path = Get-FactorySessionIndexPath $Context $id
            $finished = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $task 'updatedAt')
            if (-not $finished.success -or -not (Test-Path -LiteralPath $path -PathType Leaf) -or
                [IO.File]::GetLastWriteTimeUtc($path) -ge $finished.value) { continue }
            $null = Register-FactoryWorkerSessionIndex $Context $task
            $stamp = ConvertTo-FactoryRoundtripTimestamp $finished.value
            if (-not (Close-FactorySessionIndexEntries $Context $id -EndedAt $stamp)) {
                [IO.File]::SetLastWriteTimeUtc($path, [DateTime]::UtcNow)
            }
        } catch {
            $warnings.Add("Session index for task '$id' was not updated: $($_.Exception.Message)")
        }
    }
    return $warnings.ToArray()
}
