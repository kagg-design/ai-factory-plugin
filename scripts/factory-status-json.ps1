#requires -Version 7.6
# `factory status --json [--all]`: one versioned JSON document (docs/status-json.md).
# Dot-sourced by factory-cli.ps1. Tasks and projects are classified by the
# same Get-Cli* functions and Get-CliStatusSummary as the text status; waiting
# reasons and operator items come from its attention events.
# Read-only: no reconciliation, initialization, state or scheduler lock.

$script:FactoryStatusJsonSchemaVersion = 1
# Attention event kinds (Get-FactoryOperatorActionEvents and the CI events) by
# what they wait on. An unknown kind keeps its own name.
$script:FactoryStatusEventTypes = @{
    'asana-question' = 'question'; 'awaiting-input' = 'question'
    'awaiting-approval' = 'go'; 'auto-go' = 'go'; 'my-call' = 'my-call'; 'merge-gate' = 'merge-gate'
    'awaiting-review' = 'review'; 'review-failed' = 'review'; 'review-blocked' = 'review'; 'review-changes-required' = 'review'
    'blocked' = 'blocked'; 'worker-session-blocked' = 'blocked'; 'permission-prompt-exhausted' = 'blocked'; 'stalled-launch' = 'blocked'; 'prompt-stall' = 'blocked'
    'failed' = 'failed'; 'pr-failed' = 'failed'; 'local-ready' = 'handoff'; 'pr-ready' = 'handoff'
    'sync-required' = 'sync'; 'pr-opening' = 'integration'; 'cleanup-interrupted' = 'cleanup'; 'worker-stopped' = 'held'
    'publication-ci' = 'ci'; 'ci-monitor' = 'ci'
}

function Get-FactoryStatusRuntimeHomes {
    param([Parameter(Mandatory = $true)][string]$PluginRoot)

    # The homes project-context.ps1 prefers, in its order. Factories started
    # before CLAUDE_FACTORY_HOME was set may still live in the legacy home.
    $homes = [Collections.Generic.List[string]]::new()
    if ($env:CLAUDE_FACTORY_HOME) { $homes.Add([IO.Path]::GetFullPath($env:CLAUDE_FACTORY_HOME).TrimEnd('\', '/')) }
    elseif ($env:LOCALAPPDATA) { $homes.Add([IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'ClaudeFactory'))) }
    elseif ($env:USERPROFILE) { $homes.Add([IO.Path]::GetFullPath((Join-Path $env:USERPROFILE 'AppData\Local\ClaudeFactory'))) }
    $legacy = [IO.Path]::GetFullPath((Join-Path $PluginRoot 'runtime'))
    if (-not @($homes | Where-Object { $_ -ieq $legacy }).Count) { $homes.Add($legacy) }
    return $homes.ToArray()
}

# A runtime home inside a plugin checkout: the legacy runtime/ folder of this
# plugin, or a runtime/ folder next to another checkout's factory.ps1 and
# MANIFEST.json, and any folder below one of them. The plugin repository protects that folder (CLAUDE.md).
function Test-FactoryStatusPluginRuntimeHome {
    param([Parameter(Mandatory = $true)][string]$RuntimeHome, [Parameter(Mandatory = $true)][string]$PluginRoot)

    $own = [IO.Path]::GetFullPath((Join-Path $PluginRoot 'runtime')).TrimEnd('\', '/')
    $folder = [IO.Path]::GetFullPath($RuntimeHome).TrimEnd('\', '/')
    while ($folder) {
        if ($folder -ieq $own) { return $true }
        $checkout = Split-Path $folder -Parent
        if ($checkout -and (Split-Path $folder -Leaf) -ieq 'runtime' -and
            (Test-Path -LiteralPath (Join-Path $checkout 'factory.ps1') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $checkout 'MANIFEST.json') -PathType Leaf)) { return $true }
        $folder = $checkout
    }
    return $false
}

# A later copy of a project key, with what a removal of the record checks of
# it: why it would count as old, when its state was written, and whether the
# ledger still records a task or session as active. Each is null when it cannot
# be read.
function Get-FactoryStatusShadowedCopy {
    param([Parameter(Mandatory = $true)]$Copy)

    $data = Join-Path (Join-Path ([string]$Copy.runtimeHome) 'projects') ([string]$Copy.projectId)
    $reason = $null; $written = $null; $recordedActive = $null
    try {
        $statePath = Join-Path $data 'state.json'
        $written = (Get-Item -LiteralPath $statePath -Force).LastWriteTimeUtc.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        $state = Read-FactoryJson -Path $statePath -RetryCount 1
        $repository = Resolve-FactoryStatusRepository -ProjectKey ([string]$Copy.projectId) -ProjectData $data -State $state
        $reason = if (-not $repository) { 'repository-unknown' } elseif (-not (Test-Path -LiteralPath $repository -PathType Container)) { 'repository-missing' } else { $null }
        $recordedActive = [bool]@(Get-FactoryRecordPurgeRecordedActivity -State $state).Count
    } catch { $reason = $null; $recordedActive = $null }
    return [ordered]@{ projectId = [string]$Copy.projectId; runtimeHome = [string]$Copy.runtimeHome; shadowedBy = [string]$Copy.shadowedBy; orphanReason = $reason; stateWrittenAt = $written; recordedActive = $recordedActive }
}

function Get-FactoryStatusProjectEntries {
    param([string[]]$RuntimeHomes)

    # The first home wins, as in project-context.ps1; later copies are listed.
    $seen = @{}
    $entries = [Collections.Generic.List[object]]::new()
    $shadowed = [Collections.Generic.List[object]]::new()
    foreach ($runtimeHome in $RuntimeHomes) {
        $projects = Join-Path $runtimeHome 'projects'
        if (-not (Test-Path -LiteralPath $projects -PathType Container)) { continue }
        foreach ($directory in @(Get-ChildItem -LiteralPath $projects -Directory -Force -ErrorAction SilentlyContinue | Sort-Object Name)) {
            # Hidden names are maintenance copies, never live factories.
            if ($directory.Name.StartsWith('.') -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            $key = $directory.Name.ToLowerInvariant()
            if ($seen.ContainsKey($key)) {
                $shadowed.Add([ordered]@{ projectId = $directory.Name; runtimeHome = $runtimeHome; shadowedBy = $seen[$key] })
                continue
            }
            $seen[$key] = $runtimeHome
            $entries.Add([pscustomobject]@{ projectKey = $directory.Name; runtimeHome = $runtimeHome; projectData = $directory.FullName; repositoryRoot = '' })
        }
    }
    return [pscustomobject]@{ entries = $entries.ToArray(); shadowed = $shadowed.ToArray() }
}

function Resolve-FactoryStatusRepository {
    param([string]$ProjectKey, [string]$ProjectData, $State)

    # Accept only a path whose canonical project key names this directory.
    $candidates = [Collections.Generic.List[string]]::new()
    foreach ($name in @('orchestrator-session.json', 'codex-orchestrator-session.json', 'google-orchestrator-session.json')) {
        $path = Join-Path $ProjectData $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try { $candidates.Add([string](Get-FactoryNestedValue (Read-FactoryJson -Path $path -RetryCount 1) 'repositoryRoot' '')) } catch {}
    }
    $repositoryName = $ProjectKey -replace '-[0-9a-f]{8}$', ''
    $marker = '[\\/]\.claude-factory-worktrees[\\/]' + [regex]::Escape($ProjectKey) + '(?:[\\/]|$)'
    foreach ($task in @(Get-FactoryNestedValue $State 'tasks' @())) {
        $worktree = [string](Get-FactoryNestedValue $task 'worktree' '')
        if (-not $worktree) { continue }
        $candidates.Add($worktree)
        $match = [regex]::Match($worktree, $marker, 'IgnoreCase')
        if ($match.Success -and $match.Index -gt 0) { $candidates.Add((Join-Path $worktree.Substring(0, $match.Index) $repositoryName)) }
    }
    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        try { $full = [IO.Path]::GetFullPath($candidate).TrimEnd('\', '/') } catch { continue }
        if ((Get-FactoryProjectKey -RepositoryRoot $full) -ieq $ProjectKey) { return $full }
    }
    return ''
}

function New-FactoryStatusContext {
    param($Entry, [string]$RepositoryRoot, [string]$PluginRoot)

    $data = [string]$Entry.projectData
    $container = if ($RepositoryRoot) { Join-Path (Split-Path $RepositoryRoot -Parent) '.claude-factory-worktrees' } else { '' }
    return [pscustomobject][ordered]@{
        pluginRoot = $PluginRoot; runtimeHome = [string]$Entry.runtimeHome; repositoryRoot = $RepositoryRoot
        currentWorktree = $RepositoryRoot; projectKey = [string]$Entry.projectKey; projectData = $data
        configPath = Join-Path $data 'config.json'; statePath = Join-Path $data 'state.json'
        sessionsPath = Join-Path $data 'sessions'; eventsPath = Join-Path $data 'events'
        previewPath = Join-Path $data 'preview.json'; testLeasePath = Join-Path $data 'test-lease.json'
        attentionPath = Join-Path $data 'orchestrator-attention.json'; previewRoot = Join-Path $data 'preview'
        worktreeContainer = $container
        worktreeRoot = if ($container) { Join-Path $container ([string]$Entry.projectKey) } else { '' }
    }
}

function Get-FactoryStatusSeconds {
    param($Value, [DateTime]$NowUtc)

    $parsed = ConvertFrom-FactoryRoundtripTimestamp -Value $Value
    if (-not [bool]$parsed.success) { return $null }
    return [Math]::Max(0, [long]($NowUtc - ([DateTime]$parsed.value)).TotalSeconds)
}

function Get-FactoryStatusSchedulerHealth {
    param($Context, $Config, $State, $Summary, [DateTime]$NowUtc)

    $scheduler = Get-FactoryNestedValue $State 'scheduler'
    $heartbeatAt = Get-FactoryNestedValue $scheduler 'heartbeatAt'
    $sidecar = Join-Path ([string]$Context.projectData) 'scheduler-heartbeat.json'
    if ($null -ne $scheduler -and (Test-Path -LiteralPath $sidecar -PathType Leaf)) {
        # As in the scheduler: telemetry counts only for the recorded process.
        try {
            $beat = Read-FactoryJson -Path $sidecar -RetryCount 1
            if ([string](Get-FactoryNestedValue $beat 'pid') -ceq [string](Get-FactoryNestedValue $scheduler 'pid') -and
                [string](Get-FactoryNestedValue $beat 'processStartTimeUtc') -ceq [string](Get-FactoryNestedValue $scheduler 'processStartTimeUtc') -and
                [string](Get-FactoryNestedValue $beat 'heartbeatAt') -gt [string]$heartbeatAt) { $heartbeatAt = $beat.heartbeatAt }
        } catch {}
    }
    $interval = [int](Get-FactoryNestedValue $scheduler 'intervalSeconds' 0)
    if ($interval -le 0) { $interval = [int](Get-FactoryNestedValue (Get-FactoryNestedValue $Config 'nativeScheduler') 'intervalSeconds' 15) }
    $staleAfter = [Math]::Max(120, 4 * $interval)
    $heartbeatAge = Get-FactoryStatusSeconds -Value $heartbeatAt -NowUtc $NowUtc
    $health = if ($Summary.schedulerAlive) {
        if ($null -eq $heartbeatAge -or $heartbeatAge -gt $staleAfter) { 'stale' }
        elseif ($Summary.schedulerTickProblem) { 'failing' }
        else { 'healthy' }
    } elseif ($Summary.schedulerStatus -ne 'stopped') { 'dead' } else { 'stopped' }
    $schedulerPid = if ($Summary.schedulerPid -gt 0) { $Summary.schedulerPid } else { $null }
    # The text phrase reads the saved status; never call a dead process running or sleeping.
    $phrase = switch ($health) {
        'dead' { "native dead ($(if ($schedulerPid) { "PID $schedulerPid not alive" } else { 'no process' }); saved status $($Summary.schedulerStatus))" }
        'stale' { "$($Summary.scheduler); heartbeat stale$(if ($null -ne $heartbeatAge) { " for $heartbeatAge s" } else { ', none recorded' })" }
        default { $Summary.scheduler }
    }
    return [ordered]@{
        recordedStatus = $Summary.schedulerStatus; health = $health; alive = [bool]$Summary.schedulerAlive; pid = $schedulerPid
        activity = $Summary.schedulerActivity; lastTickAt = Get-FactoryNestedValue $scheduler 'lastTickAt'
        heartbeatAt = $heartbeatAt; heartbeatAgeSeconds = $heartbeatAge; staleAfterSeconds = $staleAfter
        lastError = if ($Summary.schedulerError) { $Summary.schedulerError } else { $null }
        failureCount = [int](Get-FactoryNestedValue $scheduler 'failureCount' 0)
        actionRequired = [bool]$Summary.schedulerProblem; summary = $phrase
    }
}

function Get-FactoryStatusFreshness {
    param([string]$StatePath, $Scheduler, [DateTime]$NowUtc)

    # This command never reconciles: say how old the saved state is and
    # whether a live scheduler keeps reconciling it.
    $written = (Get-Item -LiteralPath $StatePath -Force).LastWriteTimeUtc
    return [ordered]@{
        stateWrittenAt = $written.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        stateAgeSeconds = [Math]::Max(0, [long]($NowUtc - $written).TotalSeconds)
        reconciled = $false; keptCurrent = $Scheduler.health -eq 'healthy'
    }
}

function Get-FactoryStatusPrerequisites {
    param($Task, $Context, $Config)

    # The scheduler's own launch check for a queued ROCK task; it only reads.
    if (-not [string](Get-FactoryNestedValue $Task 'rockId') -or [string](Get-FactoryNestedValue $Task 'status') -cne 'queued') { return $null }
    $result = [ordered]@{ checked = $false; ready = $null; skipped = $null; blockers = @() }
    if (-not [string]$Context.repositoryRoot) { $result.skipped = 'repository-unresolved'; return $result }
    if (-not (Get-Command Test-FactoryRockTaskLaunchPrerequisites -ErrorAction SilentlyContinue)) { $result.skipped = 'check-unavailable'; return $result }
    $result.checked = $true
    try {
        $check = Test-FactoryRockTaskLaunchPrerequisites $Context $Config $Task
        $result.ready = [bool]$check.ready
        $result.blockers = @(@($check.blockers) | ForEach-Object { ConvertTo-CliLine -Value $_ })
    } catch {
        $result.ready = $false
        $result.blockers = @(ConvertTo-CliLine -Value $_.Exception.Message -Fallback 'Prerequisite check failed.')
    }
    return $result
}

function Get-FactoryStatusEventType {
    param($Attention)
    $kind = [string]$Attention.kind
    if ($script:FactoryStatusEventTypes.ContainsKey($kind)) { return $script:FactoryStatusEventTypes[$kind] }
    return $kind
}

function Get-FactoryStatusEventOwner {
    param($Attention)
    if ([bool](Get-FactoryNestedValue $Attention 'humanDecision' $false)) { return 'operator' }
    if ([bool](Get-FactoryNestedValue $Attention 'aiActionable' $false)) { return 'orchestrator' }
    return 'none'
}

function Get-FactoryStatusWaiting {
    param($Task, [string]$Stage, [object[]]$Events, $Prerequisites, $Summary)

    # The task's attention event decides, as the text status counts it:
    # an operator decision first, then orchestrator work, then CI.
    $candidates = @($Events | Where-Object { $null -ne $_ })
    $selected = @(@($candidates | Where-Object { [bool](Get-FactoryNestedValue $_ 'humanDecision' $false) }) +
        @($candidates | Where-Object { [string]$_.kind -notin @('publication-ci', 'ci-monitor') }) + $candidates | Select-Object -First 1)
    if ($selected.Count) { return @((Get-FactoryStatusEventType $selected[0]), (Get-FactoryStatusEventOwner $selected[0]), [string]$selected[0].kind) }
    $status = [string](Get-FactoryNestedValue $Task 'status')
    if ($null -ne (Get-FactoryNestedValue $Task 'asanaQuestion') -and $status -in @('blocked', 'held', 'awaiting-input')) {
        # A ROCK question without an operator event is answered by the coordinator.
        return @('question', 'orchestrator', $null)
    }
    $pair = switch ($Stage) {
        { $_ -in @('starting', 'planning', 'running', 'awaiting-input', 'review-session-active') } { 'worker', 'worker' }
        'review-pending' { 'automatic-review', 'factory' }
        { $_ -in @('approved', 'integrating', 'production', 'cleaning', 'pr-opening') } { 'integration', 'factory' }
        'pr-checks' { 'ci', 'ci' }
        'queued' {
            $reason = if ($Summary.paused -or -not $Summary.active -or -not $Summary.schedulerAlive) { 'scheduler' }
            elseif ($null -ne $Prerequisites -and $Prerequisites.checked -and -not $Prerequisites.ready) { 'prerequisite' }
            elseif ($Summary.activeWorkers -ge $Summary.concurrency) { 'capacity' }
            else { 'scheduler' }
            $reason, 'factory'
        }
        'awaiting-approval' { 'go', 'none' }
        { $_ -in @('awaiting-review', 'my-call', 'merge-gate', 'held', 'rejected') } { ($_ -replace '^awaiting-', ''), 'none' }
        'syncing' { 'sync', 'none' }
        { $_ -in @('blocked', 'session-blocked') } { 'blocked', 'none' }
        { $_ -in @('failed', 'pr-failed') } { 'failed', 'none' }
        'cleanup-interrupted' { 'cleanup', 'none' }
        default { 'none', 'none' }
    }
    return @($pair[0], $pair[1], $null)
}

function Get-FactoryStatusTaskRecord {
    param($Task, $State, $Config, $Context, $Summary, [object[]]$Events, [DateTime]$NowUtc)

    $stage = Get-CliEffectiveStatus -Task $Task
    $action = $null
    try { $action = Get-CliNextAction -Task $Task -State $State -Config $Config -RepositoryRoot ([string]$Context.repositoryRoot) } catch {}
    $reason = Get-FactoryBoundedAttentionReason (Get-CliTaskReason -Task $Task)
    $createdAt = Get-FactoryNestedValue $Task 'createdAt'
    $updatedAt = Get-FactoryNestedValue $Task 'updatedAt'
    $prerequisites = Get-FactoryStatusPrerequisites -Task $Task -Context $Context -Config $Config
    $waiting = Get-FactoryStatusWaiting -Task $Task -Stage $stage -Events $Events -Prerequisites $prerequisites -Summary $Summary
    return [ordered]@{
        taskId = [string](Get-FactoryNestedValue $Task 'id'); title = [string](Get-FactoryNestedValue $Task 'title' 'Untitled task')
        status = [string](Get-FactoryNestedValue $Task 'status'); stage = $stage; label = Get-CliTaskLabel -Task $Task -Action $action
        group = Get-CliGroup -Status $stage; stateText = Get-CliStateText -Status $stage
        createdAt = $createdAt; updatedAt = $updatedAt
        ageSeconds = Get-FactoryStatusSeconds -Value $createdAt -NowUtc $NowUtc
        stageAgeSeconds = Get-FactoryStatusSeconds -Value $updatedAt -NowUtc $NowUtc
        waitingOn = $waiting[0]; owner = $waiting[1]; attention = $waiting[2]; prerequisites = $prerequisites
        reason = if ($reason) { $reason } else { $null }
        nextAction = if ($null -ne $action -and $action.Primary) { [string]$action.Primary } else { $null }
    }
}

function ConvertTo-FactoryStatusItem {
    param($Attention, [hashtable]$Records)

    $taskId = [string](Get-FactoryNestedValue $Attention 'taskId' '')
    $record = if ($taskId -and $Records.ContainsKey($taskId)) { $Records[$taskId] } else { $null }
    $since = [string](Get-FactoryNestedValue $Attention 'occurredAt' '')
    $reason = Get-FactoryBoundedAttentionReason ([string](Get-FactoryNestedValue $Attention 'reason' ''))
    $command = [string](Get-FactoryNestedValue $Attention 'command' '')
    return [ordered]@{
        type = Get-FactoryStatusEventType $Attention; kind = [string]$Attention.kind
        taskId = if ($taskId) { $taskId } else { $null }; title = [string](Get-FactoryNestedValue $Attention 'title' '')
        stage = if ($null -ne $record) { $record.stage } else { $null }; label = if ($null -ne $record) { $record.label } else { $null }
        since = if ($since) { $since } else { $null }; reason = if ($reason) { $reason } else { $null }
        command = if ($command) { $command } else { $null }
    }
}

# The newest rows of the completed archive, read from its last bytes only: it
# is append-only, rows are under 1 KB, and a status read needs no more than the
# newest finished tasks (a busy factory's holds hundreds of rows). Rows are checked
# loosely; an unreadable archive gives none.
function Read-FactoryStatusArchiveTail {
    param($Context, [int]$MaximumBytes = 262144)

    try {
        $path = Get-FactoryCompletedArchivePath $Context
        if (-not [IO.File]::Exists($path)) { return @() }
        $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $start = [Math]::Max(0L, $stream.Length - $MaximumBytes)
            $stream.Position = $start
            $text = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false)).ReadToEnd()
        } finally { $stream.Dispose() }
        $lines = @($text.Split([char]10))
        # A cut first line is a part of a row, never a whole one.
        if ($start -gt 0) { $lines = @($lines | Select-Object -Skip 1) }
        return @(foreach ($line in $lines) {
            if (-not $line.Trim()) { continue }
            try { $row = ConvertFrom-Json -InputObject $line.TrimEnd([char]13) -DateKind String } catch { continue }
            if ($row -is [pscustomobject] -and [string]$row.id -and [string]$row.outcome -in @('production', 'development', 'rejected')) { $row }
        })
    } catch { return @() }
}

function Get-FactoryStatusFinishedTasks {
    param($Context, $State, [int]$Limit = 50)

    # Finished tasks the task list leaves out, newest first: the ledger's done
    # tasks and the completed archive's rows (cleaned up or rejected), so a
    # reader can name a task the event log mentions. An unreadable archive
    # leaves the ledger's tasks.
    $time = { param($Value) $parsed = ConvertFrom-FactoryRoundtripTimestamp $Value; if ($parsed.success) { $parsed.value.ToUniversalTime().ToString('o', [Globalization.CultureInfo]::InvariantCulture) } else { $null } }
    $title = { param($Value) ConvertTo-FactoryArchiveText (ConvertTo-FactoryStatusLine -Value $Value -Fallback 'Untitled task' -MaximumLength 0) }
    $byId = @{}
    foreach ($row in @(Read-FactoryStatusArchiveTail -Context $Context)) {
        $id = [string]$row.id
        $at = & $time $(if ($row.landedAt) { $row.landedAt } else { $row.archivedAt })
        if (-not $id -or ($byId.ContainsKey($id) -and [string]$byId[$id].finishedAt -ge [string]$at)) { continue }
        $byId[$id] = [ordered]@{ taskId = $id; title = & $title $row.title; status = $(if ([string]$row.outcome -eq 'rejected') { 'rejected' } else { 'done' }); finishedAt = $at }
    }
    foreach ($task in @(@($State.tasks) | Where-Object { [string]$_.status -eq 'done' })) {
        $id = [string](Get-FactoryNestedValue $task 'id' '')
        if (-not $id) { continue }
        $byId[$id] = [ordered]@{ taskId = $id; title = & $title (Get-FactoryNestedValue $task 'title' $null); status = 'done'; finishedAt = & $time (Get-FactoryNestedValue $task 'updatedAt') }
    }
    return @($byId.Values | Sort-Object @{ Expression = { [string]$_.finishedAt }; Descending = $true }, @{ Expression = { [string]$_.taskId } } | Select-Object -First $Limit)
}

# One published line of a configured name or a title: controls, the line and
# paragraph separators and the bidirectional embeddings, overrides and isolates
# become spaces; it is cut to MaximumLength (0: not cut) without splitting a
# surrogate pair; and one with nothing visible left after the cut (only U+200B
# or U+FEFF, say) gives the fallback.
function ConvertTo-FactoryStatusLine {
    param($Value, [string]$Fallback = '', [int]$MaximumLength = 64)

    if ($Value -isnot [string]) { return $Fallback }
    $line = ConvertTo-CliLine -Value ($Value -replace '[\p{Cc}\u2028\u2029\u202A-\u202E\u2066-\u2069]', ' ')
    if ($MaximumLength -gt 0 -and $line.Length -gt $MaximumLength) {
        $cut = if ([char]::IsHighSurrogate($line[$MaximumLength - 1])) { $MaximumLength - 1 } else { $MaximumLength }
        $line = $line.Substring(0, $cut).TrimEnd()
    }
    if ($line -notmatch '[\p{L}\p{N}\p{S}\p{P}]') { return $Fallback }
    return $line
}

function Get-FactoryStatusTitle {
    param($Config, [string]$Name)

    # The session-name alias rule: orchestrator.name, but never the old default,
    # as one line of at most 64 characters (ConvertTo-FactoryStatusLine).
    $configured = Get-FactoryNestedValue (Get-FactoryNestedValue $Config 'orchestrator') 'name' $null
    $line = ConvertTo-FactoryStatusLine -Value $configured -Fallback $Name
    if ($line -cne 'Claude Factory Orchestrator') { return $line }
    return $Name
}

function Get-FactoryStatusProject {
    param($Entry, [string]$PluginRoot, [DateTime]$NowUtc)

    $name = [string]$Entry.projectKey -replace '-[0-9a-f]{8}$', ''
    $statePath = Join-Path ([string]$Entry.projectData) 'state.json'
    $configPath = Join-Path ([string]$Entry.projectData) 'config.json'
    # The title needs only the config, so an unreadable state keeps it.
    $config = $null
    $configError = $null
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        try { $config = Read-FactoryJson -Path $configPath -RetryCount 2 } catch { $configError = $_ }
    }
    $configRepo = [string](Get-FactoryNestedValue $config 'repo' '')
    $record = [ordered]@{
        projectId = [string]$Entry.projectKey; name = $name; title = Get-FactoryStatusTitle -Config $config -Name $name
        repositoryPath = $null; runtimeHome = [string]$Entry.runtimeHome; configRepo = $(if ($configRepo) { ConvertTo-CliLine -Value $configRepo } else { $null })
        orphaned = $false; orphanReason = $null; recordedActive = $null
    }
    $orphanReason = $null
    try {
        if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { throw 'state.json is missing.' }
        if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { throw 'config.json is missing.' }
        $state = Read-FactoryJson -Path $statePath -RetryCount 2
        if ($null -eq $state -or $null -eq $state.PSObject.Properties['tasks']) { throw 'state.json has no task list.' }
        if ($null -ne $configError) { throw $configError }
        $repository = if ($Entry.repositoryRoot) { [string]$Entry.repositoryRoot } else { Resolve-FactoryStatusRepository -ProjectKey $Entry.projectKey -ProjectData $Entry.projectData -State $state }
        if ($repository) {
            $record.repositoryPath = $repository; $record.name = Split-Path $repository -Leaf
            $record.title = Get-FactoryStatusTitle -Config $config -Name $record.name
        }
        # A record whose repository is unknown or gone is an old factory record.
        # A stopped scheduler or an old state never makes one. It is marked only
        # once the whole read succeeds: an ok:false entry stays a visible error.
        if (-not $repository) { $orphanReason = 'repository-unknown' }
        elseif (-not (Test-Path -LiteralPath $repository -PathType Container)) { $orphanReason = 'repository-missing' }
        $context = New-FactoryStatusContext -Entry $Entry -RepositoryRoot $repository -PluginRoot $PluginRoot
        $summary = Get-CliStatusSummary -Context $context -Config $config -State $state
        $events = @{}
        foreach ($attention in @($summary.attentionEvents)) {
            $id = [string](Get-FactoryNestedValue $attention 'taskId' '')
            if (-not $id) { continue }
            if (-not $events.ContainsKey($id)) { $events[$id] = [Collections.Generic.List[object]]::new() }
            $events[$id].Add($attention)
        }
        $records = @{}
        $tasks = @(@($state.tasks) | Where-Object { [string]$_.status -ne 'done' } | ForEach-Object {
            $id = [string](Get-FactoryNestedValue $_ 'id' '')
            $taskEvents = if ($events.ContainsKey($id)) { $events[$id].ToArray() } else { @() }
            $taskRecord = Get-FactoryStatusTaskRecord -Task $_ -State $state -Config $config -Context $context -Summary $summary -Events $taskEvents -NowUtc $NowUtc
            if ($id) { $records[$id] = $taskRecord }
            $taskRecord
        })
        # Exactly the events behind the text "human decisions" and "AI actions" counts.
        $operatorItems = @($summary.humanDecisions | ForEach-Object { ConvertTo-FactoryStatusItem -Attention $_ -Records $records })
        $orchestratorItems = @($summary.aiActions | ForEach-Object { ConvertTo-FactoryStatusItem -Attention $_ -Records $records })
        $failures = Get-FactoryAutopilotFailures -ProjectData ([string]$Entry.projectData) -State $state
        $intakeNotice = Get-FactoryAutopilotNotice -Config $config
        $record.orphaned = [bool]$orphanReason
        $record.orphanReason = $orphanReason
        # Removing such an old record needs -Force (factory-record-purge.ps1).
        if ($orphanReason) { $record.recordedActive = [bool]@(Get-FactoryRecordPurgeRecordedActivity -State $state).Count }
        $record.ok = $true
        $record.error = $null
        # A worker holds its slot even while the factory is paused.
        $record.state = if ($summary.activeWorkers -gt 0) { 'running' } else { 'idle' }
        $record.activity = $summary.activity
        $record.active = [bool]$summary.active
        $record.paused = [bool]$summary.paused
        $record.scheduler = Get-FactoryStatusSchedulerHealth -Context $context -Config $config -State $state -Summary $summary -NowUtc $NowUtc
        $record.freshness = Get-FactoryStatusFreshness -StatePath $statePath -Scheduler $record.scheduler -NowUtc $NowUtc
        $record.capacity = [ordered]@{ limit = $summary.concurrency; activeWorkers = $summary.activeWorkers; available = [Math]::Max(0, $summary.concurrency - $summary.activeWorkers) }
        $record.counts = [ordered]@{
            unfinished = $tasks.Count; nativeRunnable = $summary.nativeRunnable; blocked = $summary.blockedTaskCount
            aiActions = $summary.aiActions.Count; humanDecisions = $summary.humanDecisions.Count
            operatorItems = $operatorItems.Count; orchestratorItems = $orchestratorItems.Count
        }
        # The text status's board intake lines, as data: ticket ids, no text.
        $record.boardIntake = [ordered]@{ notice = $(if ($intakeNotice) { $intakeNotice } else { $null })
            failedPickups = [ordered]@{ count = [int]$failures.count; claimed = [int]$failures.claimed; latestTicketIds = @($failures.latestTicketIds) } }
        $record.tasks = $tasks
        $record.finishedTasks = @(Get-FactoryStatusFinishedTasks -Context $context -State $state)
        $record.operatorItems = $operatorItems
        $record.orchestratorItems = $orchestratorItems
    } catch {
        $record.ok = $false
        $record.orphaned = $false
        $record.orphanReason = $null
        $record.recordedActive = $null
        $record.error = [ordered]@{ message = ConvertTo-CliLine -Value $_.Exception.Message -Fallback 'Unknown project error.' }
    }
    return $record
}

function Get-FactoryStatusDocument {
    param([Parameter(Mandatory = $true)][string]$PluginRoot, [object[]]$Entries, [string[]]$RuntimeHomes, [string]$Scope, [object[]]$Shadowed = @())

    # ROCK launch prerequisites, as checked by the scheduler, need rock-common.
    if (-not (Get-Command Test-FactoryRockTaskLaunchPrerequisites -ErrorAction SilentlyContinue)) {
        try { . (Join-Path $PSScriptRoot 'rock-common.ps1') } catch {}
    }
    if (-not (Get-Command Read-FactoryCompletedArchive -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot 'completed-archive.ps1') }
    $now = [DateTime]::UtcNow
    $projects = @(foreach ($entry in @($Entries)) { Get-FactoryStatusProject -Entry $entry -PluginRoot $PluginRoot -NowUtc $now })
    $healthy = @($projects | Where-Object { $_.ok })
    $version = $null
    try { $version = [string](Read-FactoryJson -Path (Join-Path $PluginRoot 'MANIFEST.json') -RetryCount 1).version } catch {}
    return [ordered]@{
        schemaVersion = $script:FactoryStatusJsonSchemaVersion
        generatedAt = $now.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        scope = $Scope
        machine = [ordered]@{
            pluginVersion = $version; runtimeHomes = @($RuntimeHomes)
            pluginRuntimeHomes = @($RuntimeHomes | Where-Object { Test-FactoryStatusPluginRuntimeHome -RuntimeHome $_ -PluginRoot $PluginRoot })
            shadowedProjects = @($Shadowed | ForEach-Object { Get-FactoryStatusShadowedCopy -Copy $_ })
            projectCount = $projects.Count; errorCount = $projects.Count - $healthy.Count
            orphanedCount = @($projects | Where-Object { $_.orphaned }).Count
            runningCount = @($healthy | Where-Object { $_.state -eq 'running' }).Count
            idleCount = @($healthy | Where-Object { $_.state -eq 'idle' }).Count
            activeWorkers = [int](($healthy | ForEach-Object { $_.capacity.activeWorkers } | Measure-Object -Sum).Sum)
            operatorItems = [int](($healthy | ForEach-Object { $_.operatorItems.Count } | Measure-Object -Sum).Sum)
            orchestratorItems = [int](($healthy | ForEach-Object { $_.orchestratorItems.Count } | Measure-Object -Sum).Sum)
        }
        projects = $projects
    }
}

function Write-FactoryStatusJson {
    param([Parameter(Mandatory = $true)][string]$PluginRoot, [string]$Repository, [switch]$All)

    $shadowed = @()
    if ($All) {
        $homes = @(Get-FactoryStatusRuntimeHomes -PluginRoot $PluginRoot)
        $discovery = Get-FactoryStatusProjectEntries -RuntimeHomes $homes
        $entries = @($discovery.entries)
        $shadowed = @($discovery.shadowed)
    } else {
        # Without -Initialize, project-context only resolves paths through Git.
        $context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository | ConvertFrom-FactoryProjectContextOutput
        $homes = @([string]$context.runtimeHome)
        $entries = @([pscustomobject]@{ projectKey = [string]$context.projectKey; runtimeHome = [string]$context.runtimeHome; projectData = [string]$context.projectData; repositoryRoot = [string]$context.repositoryRoot })
    }
    $document = Get-FactoryStatusDocument -PluginRoot $PluginRoot -Entries $entries -RuntimeHomes $homes -Scope $(if ($All) { 'all' } else { 'project' }) -Shadowed $shadowed
    $document | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
}
