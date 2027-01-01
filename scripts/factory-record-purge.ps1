#requires -Version 7.6
# `factory purge record <projectId> [-Yes] [--json]`: removes the runtime folder
# of one old factory record (docs/status-json.md, "Old factory records"): a
# project whose repository is unknown or gone, so `factory purge`, which needs
# the repository, cannot reach it. Dot-sourced by factory-cli.ps1 after
# factory-status-json.ps1. Without -Yes it only previews. It refuses any
# project that is not such a record or that has a live process (the checks of
# migrate-runtime.ps1; an unreadable owner file counts as live), removes only
# <runtime home>\projects\<projectId> while holding the project's state lock,
# and records each attempt in <runtime home>\removed-records.jsonl. The folder
# is first renamed to a hidden sibling .removing-<id>-<stamp>, which fails while
# a file in it is open and which discovery skips; a later confirmed run
# finishes such a leftover when its deletion stopped halfway, after its own
# record was checked and removed and only under the leftover record's lock. A
# copy in a plugin checkout's runtime/ folder also needs -IncludePluginRuntime,
# and so does the leftover of another record there. With -ExpectedFolder a run
# finishes only its own record's leftovers. Leftovers it leaves are reported.

# A runtime folder name; Windows drops a trailing dot, so none is accepted.
$script:FactoryRecordPurgeKey = '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}(?<!\.)$'
$script:FactoryRecordPurgeRecentDays = 7
$script:FactoryRecordPurgeLeftover = '^\.removing-(?<key>[A-Za-z0-9][A-Za-z0-9._-]{0,127})-\d{8}-\d{6}-\d{3}$'
$script:FactoryRecordPurgeLeftoverLockMs = 500
# Task statuses a runtime move refuses as well (migrate-runtime.ps1), even
# without a recorded session or a live launcher. Nothing updates the ledger of
# an abandoned record, so here -Force overrides them once the state is old.
$script:FactoryRecordPurgeActiveStatuses = @('starting', 'planning', 'awaiting-input', 'running', 'integrating', 'production', 'cleaning')

function Test-FactoryRecordPurgeMutexHeld {
    param([Parameter(Mandatory = $true)][string]$Name)

    $probe = [Threading.Mutex]::new($false, $Name)
    try {
        $acquired = $false
        try { $acquired = $probe.WaitOne(0) } catch [Threading.AbandonedMutexException] { $acquired = $true }
        if ($acquired) { try { $probe.ReleaseMutex() } catch {} }
        return -not $acquired
    } finally { $probe.Dispose() }
}

# What still runs for this record, as migrate-runtime.ps1 checks it before it
# moves a runtime. An owner or preview file that cannot be read counts as live.
function Get-FactoryRecordPurgeLiveProcesses {
    param([Parameter(Mandatory = $true)][string]$ProjectKey, [Parameter(Mandatory = $true)][string]$ProjectData, $State, [switch]$SkipLockOwner)

    $live = [Collections.Generic.List[string]]::new()
    $safeKey = $ProjectKey -replace '[^A-Za-z0-9_.-]', '-'
    if (Test-FactoryRecordPurgeMutexHeld -Name "Local\ClaudeFactorySession-$safeKey") { $live.Add('the factory orchestrator session') }
    if (Test-FactoryRecordPurgeMutexHeld -Name "Local\ClaudeFactoryNativeScheduler-$safeKey") { $live.Add('the native scheduler (its lock is held)') }
    $scheduler = Get-FactoryNestedValue $State 'scheduler'
    if (Test-FactoryRecordedProcess -ProcessRecord $scheduler) { $live.Add("the scheduler (PID $([int](Get-FactoryNestedValue $scheduler 'pid' 0)))") }
    foreach ($task in @(Get-FactoryNestedValue $State 'tasks' @())) {
        $id = [string](Get-FactoryNestedValue $task 'id' '')
        $status = [string](Get-FactoryNestedValue $task 'status' '')
        if (Test-FactoryTaskLauncherActive -Task $task) { $live.Add("the launch process of task $id") }
        if ($status -eq 'cleaning' -and (Test-FactoryRecordedProcess -ProcessRecord (Get-FactoryNestedValue $task 'cleanup'))) { $live.Add("the cleanup of task $id") }
        $session = Get-FactoryNestedValue $task 'backgroundSession'
        if (Test-FactoryRecordedProcess -ProcessRecord ([pscustomobject]@{ pid = Get-FactoryNestedValue $session 'processId' 0; processStartTimeUtc = Get-FactoryNestedValue $session 'processStartTimeUtc' })) { $live.Add("the session process of task $id") }
    }
    $files = [ordered]@{ 'test-lease.json' = 'the test-lane holder'; 'factory-lock-owner.json' = 'the state lock owner'; 'preview.json' = 'the browser preview' }
    foreach ($name in $files.Keys) {
        if ($SkipLockOwner -and $name -eq 'factory-lock-owner.json') { continue }
        $path = Join-Path $ProjectData $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try { $owner = Read-FactoryJson -Path $path -RetryCount 1 } catch { $live.Add("$($files[$name]) ($name cannot be read)"); continue }
        $records = switch ($name) {
            'test-lease.json' { if ($null -ne (Get-FactoryNestedValue $owner 'holder')) { $live.Add($files[$name]) }; @() }
            'factory-lock-owner.json' { if ([int](Get-FactoryNestedValue $owner 'pid' 0) -ne $PID) { @($owner) } else { @() } }
            'preview.json' { @((Get-FactoryNestedValue $owner 'app'), (Get-FactoryNestedValue $owner 'assets')) }
        }
        foreach ($record in @($records)) {
            if (Test-FactoryRecordedProcess -ProcessRecord $record) { $live.Add("$($files[$name]) (PID $([int](Get-FactoryNestedValue $record 'pid' 0)))") }
        }
    }
    return $live.ToArray()
}

# Tasks and sessions the ledger still records as active although none of the
# checks above proves a live process: an abandoned record keeps them forever.
function Get-FactoryRecordPurgeRecordedActivity {
    param($State)

    foreach ($task in @(Get-FactoryNestedValue $State 'tasks' @())) {
        $id = [string](Get-FactoryNestedValue $task 'id' '')
        $status = [string](Get-FactoryNestedValue $task 'status' '')
        if ($status -in $script:FactoryRecordPurgeActiveStatuses) { "task $id is recorded as $status" }
        if (Test-FactoryTaskHasActiveSession -Task $task) { "the $(if ($status -eq 'awaiting-review') { 'review' } else { 'worker' }) session of task $id is recorded as active" }
    }
}

# One copy of the record, checked on its own: an old record, readable, a plain
# folder directly below its home's projects folder, and with no live process.
function Get-FactoryRecordPurgeCopy {
    param([Parameter(Mandatory = $true)]$Entry, [Parameter(Mandatory = $true)][string]$PluginRoot, [Parameter(Mandatory = $true)][string]$Label, [switch]$SkipLockOwner)

    $projects = [IO.Path]::GetFullPath((Join-Path ([string]$Entry.runtimeHome) 'projects')).TrimEnd('\', '/')
    $folder = [IO.Path]::GetFullPath([string]$Entry.projectData).TrimEnd('\', '/')
    $item = Get-Item -LiteralPath $folder -Force
    if ((Split-Path $folder -Parent) -ine $projects -or $item.Name -ine [string]$Entry.projectKey -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing $($Label): its folder $folder is not a plain folder directly below $projects."
    }
    $record = Get-FactoryStatusProject -Entry $Entry -PluginRoot $PluginRoot -NowUtc ([DateTime]::UtcNow)
    if (-not $record.ok) { throw "Refusing $($Label): its state cannot be read ($($record.error.message)), so it is not known to be an old record." }
    if (-not $record.orphaned) { throw "Refusing $($Label): it is a live factory with the repository $($record.repositoryPath). Use 'factory purge' in its repository." }
    try { $state = Read-FactoryJson -Path (Join-Path $folder 'state.json') -RetryCount 1 } catch { throw "Refusing $($Label): its state cannot be read ($($_.Exception.Message))." }
    $live = @(Get-FactoryRecordPurgeLiveProcesses -ProjectKey ([string]$Entry.projectKey) -ProjectData $folder -State $state -SkipLockOwner:$SkipLockOwner)
    if ($live.Count) { throw "Refusing $($Label): it has live processes: $($live -join ', '). Stop them first." }
    $written = (Get-Item -LiteralPath (Join-Path $folder 'state.json') -Force).LastWriteTimeUtc
    return [ordered]@{
        projectData = $folder; runtimeHome = [string]$Entry.runtimeHome; title = [string]$record.title; configRepo = $record.configRepo
        orphanReason = [string]$record.orphanReason; stateWrittenAt = $record.freshness.stateWrittenAt
        # An unknown repository, or one that reads as missing while its drive is
        # unplugged, does not prove the factory is old: a recent one needs -Force.
        recentlyWritten = $written -gt [DateTime]::UtcNow.AddDays(-$script:FactoryRecordPurgeRecentDays)
        # The plugin repository protects its runtime/ folder: such a copy needs -IncludePluginRuntime.
        pluginRuntime = Test-FactoryStatusPluginRuntimeHome -RuntimeHome ([string]$Entry.runtimeHome) -PluginRoot $PluginRoot
        # Recorded, not proven: an old record needs -Force for it.
        recordedActive = @(Get-FactoryRecordPurgeRecordedActivity -State $state)
    }
}

function Get-FactoryRecordPurgeTarget {
    param([Parameter(Mandatory = $true)][string]$PluginRoot, [Parameter(Mandatory = $true)][string]$ProjectId, [switch]$AllCopies, [string[]]$ExpectedFolder = @(), [switch]$SkipLockOwner)

    if ($ProjectId -cnotmatch $script:FactoryRecordPurgeKey) { throw "Refusing project ID '$ProjectId': it is a runtime folder name of letters, digits, dots, underscores and hyphens that does not end with a dot." }
    $homes = @(Get-FactoryStatusRuntimeHomes -PluginRoot $PluginRoot)
    # Every folder of this name in any home, in any case, links included: removing
    # the first would let the next one take its place as the record.
    $copies = @(foreach ($runtimeHome in $homes) {
        $projects = Join-Path $runtimeHome 'projects'
        if (-not (Test-Path -LiteralPath $projects -PathType Container)) { continue }
        foreach ($directory in @(Get-ChildItem -LiteralPath $projects -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq $ProjectId })) {
            [pscustomobject]@{ projectKey = $directory.Name; runtimeHome = $runtimeHome; projectData = $directory.FullName; repositoryRoot = '' }
        }
    })
    $named = ($copies | ForEach-Object { "$($_.projectData) (runtime home $($_.runtimeHome))" }) -join '; '
    # Exactly the entry the status document lists under this ID: the first home wins.
    $entry = @((Get-FactoryStatusProjectEntries -RuntimeHomes $homes).entries | Where-Object { [string]$_.projectKey -ceq $ProjectId })[0]
    if ($null -eq $entry) {
        $found = if ($copies.Count) { " Folders of that name in another case or as a link: $named." } else { '' }
        throw "No factory record '$ProjectId' in the runtime homes $($homes -join ', ').$found Give the ID exactly as factory status --json --all lists it."
    }
    $others = @($copies | Where-Object { $_.projectData -ine $entry.projectData })
    if ($others.Count -and -not $AllCopies) {
        throw "Refusing '$ProjectId': the runtime homes hold $($copies.Count) copies of this record: $named. Removing one would bring the next back as the record. Check each copy, then add -AllCopies to remove every copy."
    }
    # The confirmed folders are exactly the folders that would go, as a set.
    if (@($ExpectedFolder).Count) {
        $folders = @(@($entry) + $others | ForEach-Object { [IO.Path]::GetFullPath([string]$_.projectData).TrimEnd('\', '/') })
        $expected = @(foreach ($folder in $ExpectedFolder) { try { [IO.Path]::GetFullPath([string]$folder).TrimEnd('\', '/') } catch { "invalid:$folder" } })
        $key = { param($list) (@($list | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object) -join "`n") }
        if ((& $key $expected) -cne (& $key $folders)) {
            throw "Refusing '$ProjectId': the confirmed folders $(@($ExpectedFolder) -join '; ') are not its runtime folders $($folders -join '; '). Read the record again; nothing was removed."
        }
    }
    $primary = Get-FactoryRecordPurgeCopy -Entry $entry -PluginRoot $PluginRoot -Label "'$ProjectId'" -SkipLockOwner:$SkipLockOwner
    $all = @($primary) + @($others | ForEach-Object { Get-FactoryRecordPurgeCopy -Entry $_ -PluginRoot $PluginRoot -Label "the copy $($_.projectData) of '$ProjectId'" -SkipLockOwner:$SkipLockOwner })
    # A recent state may still belong to a running factory: -Force does not help.
    $recorded = @($all | Where-Object { @($_.recordedActive).Count })
    $recent = @($all | Where-Object { $_.recentlyWritten })
    if ($recorded.Count -and $recent.Count) {
        throw "Refusing '$ProjectId': $(@($recorded | ForEach-Object { $_.recordedActive }) -join ', '), and its state was written within $($script:FactoryRecordPurgeRecentDays) days ($(@($recent | ForEach-Object { "$($_.projectData) at $($_.stateWrittenAt)" }) -join '; ')). Reconnect its repository and run 'factory stop' there, or try again with -Force once the state is older than that."
    }
    return [ordered]@{ projectId = $ProjectId } + $primary + [ordered]@{ copies = $all }
}

# Deletes a tree without following links: a junction or symbolic link inside
# loses only the link, never its target.
function Remove-FactoryRecordTree {
    param([Parameter(Mandatory = $true)][string]$Path)

    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        if ($item.PSIsContainer) { [IO.Directory]::Delete($Path, $false) } else { [IO.File]::Delete($Path) }
        return
    }
    foreach ($child in @(Get-ChildItem -LiteralPath $Path -Force)) {
        if ($child.PSIsContainer -or ($child.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Remove-FactoryRecordTree -Path $child.FullName; continue }
        $child.Attributes = [IO.FileAttributes]::Normal
        $child.Delete()
    }
    [IO.Directory]::Delete($Path, $false)
}

function Add-FactoryRecordPurgeLog {
    param([string]$Log, $Line)
    [IO.File]::AppendAllText($Log, ($Line | ConvertTo-Json -Compress -EscapeHandling EscapeHtml -Depth 5) + "`n", [Text.UTF8Encoding]::new($false))
}

# Hidden .removing-<key>-<stamp> folders of earlier runs whose deletion stopped
# halfway, with the key of the record each one belongs to.
function Get-FactoryRecordPurgeLeftovers {
    param([Parameter(Mandatory = $true)][string]$PluginRoot)

    foreach ($runtimeHome in @(Get-FactoryStatusRuntimeHomes -PluginRoot $PluginRoot)) {
        $projects = Join-Path $runtimeHome 'projects'
        if (-not (Test-Path -LiteralPath $projects -PathType Container)) { continue }
        foreach ($directory in @(Get-ChildItem -LiteralPath $projects -Directory -Force -ErrorAction SilentlyContinue)) {
            $match = [regex]::Match($directory.Name, $script:FactoryRecordPurgeLeftover)
            if ($match.Success) { [pscustomobject]@{ runtimeHome = $runtimeHome; path = $directory.FullName; projectKey = $match.Groups['key'].Value } }
        }
    }
}

# Why this run only reports a leftover instead of finishing it; empty when it
# may finish it. A record's own leftover was confirmed when it was moved aside.
function Get-FactoryRecordPurgeLeftoverRefusal {
    param([Parameter(Mandatory = $true)]$Leftover, [Parameter(Mandatory = $true)][string]$PluginRoot, [Parameter(Mandatory = $true)][string]$ProjectId, [switch]$OwnOnly, [switch]$IncludePluginRuntime)

    if ($Leftover.projectKey -ceq $ProjectId) { return '' }
    if ($OwnOnly) { return "it belongs to '$($Leftover.projectKey)', and -ExpectedFolder confirmed only the folders of '$ProjectId'" }
    if (-not $IncludePluginRuntime -and (Test-FactoryStatusPluginRuntimeHome -RuntimeHome $Leftover.runtimeHome -PluginRoot $PluginRoot)) {
        return "it belongs to '$($Leftover.projectKey)' in the runtime folder of a plugin checkout, which needs -IncludePluginRuntime"
    }
    return ''
}

# Finishes the given leftovers, each under the state lock of its own record. A
# leftover whose lock another command holds may be a removal still deleting it
# or a copy an -AllCopies rollback is about to move back: it is skipped and
# reported, never touched. One that is already gone counts as finished.
function Complete-FactoryRecordPurgeLeftovers {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Leftovers, [Parameter(Mandatory = $true)][string]$PluginRoot, [Parameter(Mandatory = $true)][string]$ProjectId,
        [string]$Actor = 'operator', [switch]$OwnOnly, [switch]$IncludePluginRuntime)

    $finished = [Collections.Generic.List[string]]::new()
    $skipped = [Collections.Generic.List[object]]::new()
    foreach ($leftover in $Leftovers) {
        $refusal = Get-FactoryRecordPurgeLeftoverRefusal -Leftover $leftover -PluginRoot $PluginRoot -ProjectId $ProjectId -OwnOnly:$OwnOnly -IncludePluginRuntime:$IncludePluginRuntime
        if ($refusal) { $skipped.Add([ordered]@{ path = $leftover.path; reason = $refusal }); continue }
        try { $mutex = Enter-FactoryMutex -ProjectKey $leftover.projectKey -TimeoutMilliseconds $script:FactoryRecordPurgeLeftoverLockMs } catch {
            $skipped.Add([ordered]@{ path = $leftover.path; reason = "the state lock of '$($leftover.projectKey)' is held by another factory command, which may still be removing or restoring it" })
            continue
        }
        try {
            # Another run may have finished it while this one waited.
            if (-not (Test-Path -LiteralPath $leftover.path)) { $finished.Add($leftover.path); continue }
            try { Remove-FactoryRecordTree -Path $leftover.path } catch {
                $skipped.Add([ordered]@{ path = $leftover.path; reason = "it could not be removed: $($_.Exception.Message)" })
                continue
            }
            Add-FactoryRecordPurgeLog -Log (Join-Path $leftover.runtimeHome 'removed-records.jsonl') -Line ([ordered]@{ event = 'removed'; removedAt = (Get-FactoryUtcTimestamp); actor = $Actor; projectId = $leftover.projectKey; hiddenPath = $leftover.path; leftover = $true })
            $finished.Add($leftover.path)
        } finally { Exit-FactoryMutex -Mutex $mutex }
    }
    return [pscustomobject]@{ finished = $finished.ToArray(); skipped = $skipped.ToArray() }
}

function Get-FactoryRecordPurgeGuards {
    param([Parameter(Mandatory = $true)]$Target)

    $recent = @($Target.copies | Where-Object { $_.recentlyWritten })
    $plugin = @($Target.copies | Where-Object { $_.pluginRuntime })
    $recorded = @($Target.copies | ForEach-Object { $_.recordedActive })
    return [pscustomobject]@{
        recent = $recent; plugin = $plugin; needsForce = [bool]($recent.Count + $recorded.Count)
        # Never both: a recent record with recorded activity is refused outright.
        why = if ($recorded.Count) { "$($recorded -join ', '). No live process was found and the state is older than $($script:FactoryRecordPurgeRecentDays) days, but a session may have outlived its record, and without a repository 'factory stop' cannot run" } else { "its state was written within $($script:FactoryRecordPurgeRecentDays) days ($(@($recent | ForEach-Object { "$($_.projectData) at $($_.stateWrittenAt)" }) -join '; ')), and a repository that is unknown, or reads as missing because its drive is unplugged or unmapped, does not prove the factory is old, so it may still be a live factory" }
        pluginWhy = "$(@($plugin | ForEach-Object { $_.projectData }) -join '; ') $(if ($plugin.Count -gt 1) { 'are' } else { 'is' }) in the runtime folder of a plugin checkout ($(@($plugin | ForEach-Object { $_.runtimeHome } | Select-Object -Unique) -join '; ')), which the plugin's repository protects"
    }
}

function Assert-FactoryRecordPurgeGuards {
    param([Parameter(Mandatory = $true)]$Guards, [Parameter(Mandatory = $true)][string]$ProjectId, [switch]$Force, [switch]$IncludePluginRuntime)

    if ($Guards.needsForce -and -not $Force) { throw "Refusing '$ProjectId': $($Guards.why). Check that no factory or session uses it, then add -Force." }
    if ($Guards.plugin.Count -and -not $IncludePluginRuntime) { throw "Refusing '$ProjectId': $($Guards.pluginWhy). Check that it is an old record, then add -IncludePluginRuntime." }
}

function Invoke-FactoryRecordPurge {
    param([Parameter(Mandatory = $true)][string]$PluginRoot, [Parameter(Mandatory = $true)][string]$ProjectId, [switch]$Confirm, [switch]$Json, [string]$Actor = 'operator',
        [switch]$AllCopies, [switch]$Force, [switch]$IncludePluginRuntime, [string[]]$ExpectedFolder = @())

    $choice = @{ PluginRoot = $PluginRoot; ProjectId = $ProjectId; AllCopies = $AllCopies; ExpectedFolder = $ExpectedFolder }
    $leftovers = @(Get-FactoryRecordPurgeLeftovers -PluginRoot $PluginRoot)
    $leftoverChoice = @{ PluginRoot = $PluginRoot; ProjectId = $ProjectId; OwnOnly = [bool]@($ExpectedFolder).Count; IncludePluginRuntime = $IncludePluginRuntime }
    $sweepChoice = $leftoverChoice + @{ Actor = $Actor }
    try { $target = Get-FactoryRecordPurgeTarget @choice } catch {
        # The record itself went with an earlier run that stopped halfway: a
        # confirmed run finishes its leftover under the record's lock.
        $failure = $_
        $own = @($leftovers | Where-Object { $_.projectKey -ceq $ProjectId })
        if (-not $Confirm -or -not $own.Count -or $failure.Exception.Message -cnotlike 'No factory record*') { throw }
        $sweep = Complete-FactoryRecordPurgeLeftovers -Leftovers $leftovers @sweepChoice
        if (-not @($sweep.finished | Where-Object { @($own | ForEach-Object { $_.path }) -contains $_ }).Count) {
            throw "$($failure.Exception.Message) Its leftover of an earlier removal was not finished: $(@($sweep.skipped | ForEach-Object { "$($_.path) ($($_.reason))" }) -join '; ')."
        }
        $done = [ordered]@{ schemaVersion = 1; projectId = $ProjectId; removed = $true; removedAt = (Get-FactoryUtcTimestamp); leftovers = @(); leftoversRemoved = @($sweep.finished); leftoversSkipped = @($sweep.skipped) }
        if ($Json) { return $done | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 5 }
        return @(@($sweep.finished | ForEach-Object { "Finished the removal of an earlier run: $_" }) + @($sweep.skipped | ForEach-Object { "Leftover of an earlier removal not finished: $($_.path) ($($_.reason))" }))
    }
    $guards = Get-FactoryRecordPurgeGuards -Target $target
    $command = "factory purge record $ProjectId$(if ($AllCopies) { ' -AllCopies' })$(if ($guards.needsForce) { ' -Force' })$(if ($guards.plugin.Count) { ' -IncludePluginRuntime' }) -Yes"
    if ($Confirm) { Assert-FactoryRecordPurgeGuards -Guards $guards -ProjectId $ProjectId -Force:$Force -IncludePluginRuntime:$IncludePluginRuntime }
    $log = Join-Path $target.runtimeHome 'removed-records.jsonl'
    $result = [ordered]@{ schemaVersion = 1 } + $target + [ordered]@{
        removed = $false; removedAt = $null; hiddenPath = $null; log = $log; command = $command
        needsForce = $guards.needsForce; forceReason = $(if ($guards.needsForce) { $guards.why } else { $null })
        needsPluginRuntime = [bool]$guards.plugin.Count; pluginRuntimeFolders = @($guards.plugin | ForEach-Object { $_.projectData }); pluginRuntimeReason = $(if ($guards.plugin.Count) { $guards.pluginWhy } else { $null })
        leftovers = @(); leftoversRemoved = @(); leftoversSkipped = @()
    }
    if (-not $Confirm) {
        $shown = @($leftovers | ForEach-Object { [ordered]@{ path = $_.path; reason = Get-FactoryRecordPurgeLeftoverRefusal -Leftover $_ @leftoverChoice } })
        $result.leftovers = @($shown | Where-Object { -not $_.reason } | ForEach-Object { $_.path })
        $result.leftoversSkipped = @($shown | Where-Object { $_.reason })
    }
    if ($Confirm) {
        try { $mutex = Enter-FactoryMutex -ProjectKey $ProjectId -TimeoutMilliseconds 10000 } catch { throw "Refusing '$ProjectId': its state lock is held by another factory command ($($_.Exception.Message))." }
        try {
            # Read again under the lock: nothing may have started since the preview.
            $target = Get-FactoryRecordPurgeTarget @choice -SkipLockOwner
            Assert-FactoryRecordPurgeGuards -Guards (Get-FactoryRecordPurgeGuards -Target $target) -ProjectId $ProjectId -Force:$Force -IncludePluginRuntime:$IncludePluginRuntime
            $stamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss-fff', [Globalization.CultureInfo]::InvariantCulture)
            $copies = @($target.copies)
            $lines = @(foreach ($copy in $copies) {
                $line = [ordered]@{ event = 'removing'; removedAt = $null; actor = $Actor; projectId = $ProjectId } + $copy + [ordered]@{ allCopies = [bool]$AllCopies; force = [bool]$Force; includePluginRuntime = [bool]$IncludePluginRuntime }
                $line.Remove('copies')
                $line
            })
            # Move every copy aside first; one that cannot move puts the others back.
            for ($index = 0; $index -lt $copies.Count; $index++) {
                $hidden = Join-Path (Split-Path $copies[$index].projectData -Parent) ".removing-$ProjectId-$stamp"
                try { [IO.Directory]::Move($copies[$index].projectData, $hidden) } catch {
                    $failure = $_.Exception.Message
                    $stuck = [Collections.Generic.List[string]]::new()
                    for ($back = $index - 1; $back -ge 0; $back--) {
                        try { [IO.Directory]::Move($copies[$back].hiddenPath, $copies[$back].projectData) } catch {
                            # It stays hidden: record it so it is known and a later run finishes it.
                            $lines[$back].removedAt = Get-FactoryUtcTimestamp; $lines[$back].hiddenPath = $copies[$back].hiddenPath; $lines[$back].rollbackError = $_.Exception.Message
                            Add-FactoryRecordPurgeLog -Log (Join-Path $copies[$back].runtimeHome 'removed-records.jsonl') -Line $lines[$back]
                            $stuck.Add("$($copies[$back].hiddenPath) (back to $($copies[$back].projectData): $($_.Exception.Message))")
                        }
                    }
                    $moved = "Refusing '$ProjectId': its folder $($copies[$index].projectData) could not be moved aside, probably because a file in it is open ($failure)."
                    if ($stuck.Count) { throw "$moved Copies moved aside before it could not be moved back and stay hidden: $($stuck -join '; '). They are recorded in removed-records.jsonl; a later 'factory purge record' run with -Yes removes them, or move them back by hand to keep them." }
                    throw "$moved Nothing was removed."
                }
                $copies[$index].hiddenPath = $hidden
                $lines[$index].hiddenPath = $hidden
            }
            $result.copies = $copies
            $result.hiddenPath = $copies[0].hiddenPath
            # Every copy moved aside is recorded before any deletion starts.
            try {
                for ($index = 0; $index -lt $copies.Count; $index++) {
                    $lines[$index].removedAt = Get-FactoryUtcTimestamp
                    Add-FactoryRecordPurgeLog -Log (Join-Path $copies[$index].runtimeHome 'removed-records.jsonl') -Line $lines[$index]
                }
            } catch {
                throw "The removal of '$ProjectId' could not be recorded in $(Join-Path $copies[$index].runtimeHome 'removed-records.jsonl') ($($_.Exception.Message)), so nothing was deleted. Its folders were already moved aside and stay hidden: $(@($copies | ForEach-Object { $_.hiddenPath }) -join '; '). A later 'factory purge record' run with -Yes removes them, or move them back by hand to keep them."
            }
            for ($index = 0; $index -lt $copies.Count; $index++) {
                $copyLog = Join-Path $copies[$index].runtimeHome 'removed-records.jsonl'
                $line = $lines[$index]
                try { Remove-FactoryRecordTree -Path $copies[$index].hiddenPath } catch {
                    $failure = $_.Exception.Message
                    $line.event = 'failed'; $line.removedAt = Get-FactoryUtcTimestamp; $line.error = $failure
                    try { Add-FactoryRecordPurgeLog -Log $copyLog -Line $line } catch { $failure += " (and $copyLog could not be written: $($_.Exception.Message))" }
                    $hiddenLeft = @($copies[$index..($copies.Count - 1)] | ForEach-Object { $_.hiddenPath })
                    throw "The folder $($copies[$index].projectData) of '$ProjectId' was moved aside to $($copies[$index].hiddenPath) but could not be removed completely: $failure. Still hidden: $($hiddenLeft -join '; '). A later 'factory purge record' run with -Yes finishes them."
                }
                $line.event = 'removed'; $line.removedAt = Get-FactoryUtcTimestamp
                try { Add-FactoryRecordPurgeLog -Log $copyLog -Line $line } catch {
                    $hiddenLeft = @($copies | Select-Object -Skip ($index + 1) | ForEach-Object { $_.hiddenPath })
                    throw "The folder $($copies[$index].projectData) of '$ProjectId' was removed, but $copyLog could not be written: $($_.Exception.Message).$(if ($hiddenLeft.Count) { " Still hidden: $($hiddenLeft -join '; '). A later 'factory purge record' run with -Yes finishes them." })"
                }
            }
            $result.removed = $true
            $result.removedAt = Get-FactoryUtcTimestamp
        } finally { Exit-FactoryMutex -Mutex $mutex }
        # Leftovers of earlier runs go only after this record was checked and
        # removed, each under its own record's lock.
        $sweep = Complete-FactoryRecordPurgeLeftovers -Leftovers @(Get-FactoryRecordPurgeLeftovers -PluginRoot $PluginRoot) @sweepChoice
        $result.leftoversRemoved = @($sweep.finished)
        $result.leftoversSkipped = @($sweep.skipped)
    }
    if ($Json) { return $result | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 6 }
    $tree = @{ Top = [char]0x256D; Branch = [char]0x251C; Bottom = [char]0x2570; Line = [char]0x2500 }
    $lines = @(
        "$($tree.Top)$($tree.Line) Old factory record $(if ($Confirm) { 'removed' } else { 'removal preview' }) $($tree.Line) $ProjectId"
        "$($tree.Branch)$($tree.Line) Title: $($target.title)"
        "$($tree.Branch)$($tree.Line) Configured repo: $(if ($target.configRepo) { $target.configRepo } else { 'none' })"
        "$($tree.Branch)$($tree.Line) Reason: $($target.orphanReason)"
    )
    foreach ($copy in @($target.copies)) {
        $lines += "$($tree.Branch)$($tree.Line) Runtime folder: $($copy.projectData)"
        $lines += "$($tree.Branch)$($tree.Line)   Runtime home: $($copy.runtimeHome)$(if ($copy.pluginRuntime) { ' (a plugin checkout)' }); state last written: $($copy.stateWrittenAt)$(if ($copy.recentlyWritten) { ' (within 7 days)' })"
    }
    if (-not $Confirm) {
        if ($guards.needsForce) { $lines += "$($tree.Branch)$($tree.Line) Needs -Force: $($guards.why)." }
        if ($guards.plugin.Count) { $lines += "$($tree.Branch)$($tree.Line) Needs -IncludePluginRuntime: $($guards.pluginWhy)." }
    }
    foreach ($path in @($result.leftovers)) { $lines += "$($tree.Branch)$($tree.Line) Leftover of an earlier removal, finished with -Yes: $path" }
    foreach ($path in @($result.leftoversRemoved)) { $lines += "$($tree.Branch)$($tree.Line) Finished the removal of an earlier run: $path" }
    foreach ($skip in @($result.leftoversSkipped)) { $lines += "$($tree.Branch)$($tree.Line) Leftover of an earlier removal $(if ($Confirm) { 'not finished' } else { 'that stays' }): $($skip.path) ($($skip.reason))" }
    $lines += if ($Confirm) { "$($tree.Bottom)$($tree.Line) Removed; recorded in $log" } else { "$($tree.Bottom)$($tree.Line) Nothing was removed. Confirm: $command" }
    return $lines
}
