#requires -Version 7.6
# Native quality gates. Scanner output is kept in memory and only marked summary
# lines cross the boundary into state, logs or Asana. No raw scanner log is saved.
. (Join-Path $PSScriptRoot 'asana-common.ps1')

function Get-FactoryBlankEnvKeys {
    param($Config)
    return @(Get-FactoryNestedValue -Target $Config -Name 'blankEnvKeys' -Default @(
        'ASANA_ACCESS_TOKEN', 'ACCESS_*', 'BILLING_*', 'GITHUB_APP_*', '*_KEY_FILE', '*_TOKEN', '*_SECRET', '*_API_KEY'
    ))
}

function Protect-FactoryEnvironmentFile {
    param($Config, [string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    $keys = New-Object Collections.Generic.List[string]
    $patterns = @(Get-FactoryBlankEnvKeys -Config $Config)
    $text = [IO.File]::ReadAllText($Path)
    # Consume quoted multiline values as well as ordinary dotenv values.
    $pattern = '(?m)^(?<prefix>[ \t]*(?:export[ \t]+)?)(?<key>[A-Za-z_][A-Za-z0-9_]*)(?<eq>[ \t]*=[ \t]*)(?:"(?:\\.|[^"\\])*"|''(?:\\.|[^''\\])*''|[^\r\n]*)(?<tail>[ \t]*(?:#[^\r\n]*)?)'
    $replace = [Text.RegularExpressions.MatchEvaluator]{ param($match)
        $key = $match.Groups['key'].Value
        $blank = @($patterns | Where-Object { $key -like $_ }).Count -gt 0
        if ($key -eq 'APP_KEY' -or $key -like 'DB_*') { $blank = $false }
        if (-not $blank) { return $match.Value }
        if (-not $keys.Contains($key)) { $keys.Add($key) }
        return $match.Groups['prefix'].Value + $key + '='
    }
    $clean = [regex]::Replace($text, $pattern, $replace)
    [IO.File]::WriteAllText($Path, $clean, (New-Object Text.UTF8Encoding($false)))
    if ($keys.Count) { [Console]::Error.WriteLine('Blanked environment keys: ' + ($keys.ToArray() -join ', ')) }
}

function Assert-FactoryCopyDestination {
    param([string]$Worktree, [string]$Source, [string]$Destination)

    # A worker can leave a link where Factory copies a file. The copy would then
    # overwrite the target of the link, for example a file of the main checkout.
    $refuse = {
        param([string]$Path)
        $type = Get-FactoryLinkType $Path
        if ($type) { throw "Refusing to copy '$Source' to '$Destination': '$Path' is a link ($type), and the copy would overwrite its target. Nothing was written there. Stop a running preview or remove the link itself, check that '$Source' is unchanged, then retry." }
    }
    $current = $Worktree
    foreach ($part in [IO.Path]::GetRelativePath($Worktree, $Destination).Split([IO.Path]::DirectorySeparatorChar)) {
        $current = Join-Path $current $part
        & $refuse $current
    }
    if (-not [IO.Directory]::Exists($Destination)) { return }
    # Copy-Item puts a file or directory into a directory that exists there.
    $pending = [Collections.Generic.Stack[string[]]]::new()
    $pending.Push([string[]]($Source, (Join-Path $Destination (Split-Path $Source -Leaf))))
    while ($pending.Count) {
        $from, $to = $pending.Pop()
        & $refuse $to
        if (-not [IO.Directory]::Exists($from) -or -not [IO.Directory]::Exists($to)) { continue }
        foreach ($entry in [IO.DirectoryInfo]::new($from).EnumerateFileSystemInfos()) {
            $target = Join-Path $to $entry.Name
            if ($entry -is [IO.DirectoryInfo]) { $pending.Push([string[]]($entry.FullName, $target)) } else { & $refuse $target }
        }
    }
}

function Copy-FactoryIgnoredFiles {
    param($Config, [string]$RepositoryRoot, [string]$Destination)

    foreach ($relative in @($Config.copyIgnoredFiles)) {
        if (-not [string]$relative) { continue }
        $source = Join-Path $RepositoryRoot ([string]$relative)
        if (-not (Test-Path -LiteralPath $source)) { continue }
        $ignored = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $RepositoryRoot, 'check-ignore', '-q', '--', [string]$relative)
        if ($ignored.exitCode) { continue }
        $target = Join-Path $Destination ([string]$relative)
        Assert-FactoryCopyDestination $Destination $source $target
        $null = [IO.Directory]::CreateDirectory((Split-Path $target -Parent))
        Copy-Item -LiteralPath $source -Destination $target -Recurse -Force
        if ((Split-Path $target -Leaf) -like '.env*') { Protect-FactoryEnvironmentFile -Config $Config -Path $target }
    }
}

function Invoke-FactorySecurityCheck {
    param($Config, [string]$Repository, [string]$Worktree)
    $repo = Get-FactoryOwnRepo -Config $Config -Repository $Repository
    $profile = Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $Config -Name 'repos') -Name $repo
    $command = [string](Get-FactoryNestedValue -Target $profile -Name 'securityCommand' -Default '')
    if (-not $command) { return [pscustomobject]@{ status = 'skipped'; reason = 'not-configured'; summary = 'not configured for this repo'; exitCode = 0 } }
    $presentWhen = [string](Get-FactoryNestedValue -Target $profile -Name 'securityPresentWhen' -Default '')
    if ($presentWhen) {
        if ($presentWhen -ne 'composer.json has scripts.security') { throw 'Unsupported securityPresentWhen condition.' }
        $composerPath = Join-Path $Worktree 'composer.json'
        $present = $false
        if (Test-Path -LiteralPath $composerPath -PathType Leaf) {
            $composer = Read-FactoryJson -Path $composerPath
            $present = $null -ne (Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $composer -Name 'scripts') -Name 'security')
        }
        if (-not $present) { return [pscustomobject]@{ status = 'skipped'; reason = 'command-not-present'; summary = 'command not present yet'; exitCode = 0 } }
    }
    if ($command.Length -gt 4096 -or $command -match '[\r\n]') { throw 'Invalid security command in repository config.' }
    $run = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments @('-NoProfile', '-Command', ($command + '; if (-not $?) { exit 1 }; exit $LASTEXITCODE')) -WorkingDirectory $Worktree
    $lines = @((Remove-FactoryAnsiSequences -Value ([string]$run.output)) -split '\r?\n' | Where-Object {
        $_ -match '^\s*(?:Security:|Summary:|\[security-summary\])'
    } | Select-Object -First 20 | ForEach-Object { $_.Trim() })
    $summary = $lines -join '; '
    if (-not $summary) { $summary = "Security command exited $($run.exitCode); no summary lines returned." }
    # The repo masks scanner details. Also redact known process credentials if a
    # buggy command repeats one in a summary (never serialize the credential).
    foreach ($name in [Environment]::GetEnvironmentVariables().Keys) {
        if (@(Get-FactoryBlankEnvKeys -Config $Config | Where-Object { [string]$name -like $_ }).Count) {
            $secret = [Environment]::GetEnvironmentVariable([string]$name)
            if ($secret) { $summary = $summary.Replace($secret, '[REDACTED]') }
        }
    }
    $passed = $run.exitCode -eq 0
    return [pscustomobject]@{
        status = $(if ($passed) { 'passed' } else { 'failed' }); reason = $(if ($passed) { 'scan-passed' } else { 'scan-failed' })
        summary = $summary; exitCode = [int]$run.exitCode
    }
}

function Invoke-FactoryTaskSecurityCheck {
    param($Context, $Config, $Task)

    # Tie the outcome to HEAD only when the checkout was clean at that commit
    # both before and after the scan. Anything else is saved as unbound and
    # cannot certify a result. Explicit options keep the repository's own Git
    # configuration from hiding changes, and an assume-unchanged or
    # skip-worktree entry counts as a change. Files ignored by info/exclude or
    # core.excludesFile stay allowed, as those in .gitignore do: they are never
    # part of the commit, and answer-task.ps1 excludes FACTORY-DECISIONS.md there.
    $worktree = [string]$Task.worktree
    $readCleanHead = {
        $changes = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $worktree, '-c', 'core.fsmonitor=false', 'status', '--porcelain', '--untracked-files=all', '--ignore-submodules=none')
        if ($changes.exitCode -ne 0 -or ([string]$changes.stdout).Trim()) { return }
        $index = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $worktree, '-c', 'core.fsmonitor=false', 'ls-files', '-v')
        if ($index.exitCode -ne 0 -or [string]$index.stdout -cmatch '(?m)^[a-zS] ') { return }
        $read = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $worktree, 'rev-parse', '--verify', 'HEAD')
        if ($read.exitCode -eq 0) { ([string]$read.stdout).Trim() }
    }
    $head = [string](& $readCleanHead)
    $security = Invoke-FactorySecurityCheck -Config $Config -Repository ([string]$Context.repositoryRoot) -Worktree $worktree
    if ($head -and [string](& $readCleanHead) -cne $head) { $head = '' }
    Set-FactoryProperty $security 'commit' $head
    Set-FactoryProperty $security 'attempt' ([int](Get-FactoryNestedValue $Task 'attempts' 0))
    Set-FactoryProperty $security 'checkedAt' (Get-FactoryUtcTimestamp)
    Save-FactoryGateProperty -Context $Context -Task $Task -Name 'security' -Value $security
    return $security
}

function Test-FactoryMergeGate {
    param($Context, $Config, $Task, [switch]$TerminalYes)
    $operatorGid = [string](Get-FactoryNestedValue -Target $Config.asana -Name 'operatorGid' -Default '')
    $notes = [string]$Task.brief + "`n" + (@(Get-FactoryNestedValue $Task 'sourceNotes' @()) -join "`n")
    $gate = Get-FactoryNestedValue -Target $Task -Name 'mergeGate'
    $legacyGate = $gate -is [bool] -and $gate
    $asana = [bool](Get-FactoryNestedValue -Target $Task -Name 'asanaMode' -Default $false)
    if ($asana) {
        $remote = Get-FactoryAsanaTask -Config $Config -Gid ([string]$Task.id)
        if ((Get-FactoryAsanaField -Task $remote -Gid ([string]$Config.asana.fields.factory)) -ne [string]$Config.asana.fields.taken) {
            throw 'Asana task is no longer Taken. The legacy run cannot merge.'
        }
        $notes += "`n" + [string]$remote.notes
    }
    $approval = Get-FactoryNestedValue -Target $Task -Name 'approval'
    if ([string](Get-FactoryNestedValue -Target $approval -Name 'source' -Default '') -ceq 'operator' -and
        [string](Get-FactoryNestedValue -Target $approval -Name 'commit' -Default '') -ceq [string]$Task.commit) {
        return $true
    }
    if (-not $legacyGate -and $notes -notmatch '(?im)^\s*Merge gate:\s*ask \S+ before merging\s*$') { return $true }
    if ($null -eq $gate -or [string](Get-FactoryNestedValue $gate 'commit') -ne [string]$Task.commit) {
        $text = "MERGE GATE (factory): ready to merge $($Task.commit). Waiting for the operator: confirm in the terminal$(if ($operatorGid) { ', or comment /merge here' })."
        $requestedAt = Get-FactoryUtcTimestamp
        if ($asana) {
            $requestStory = Add-FactoryAsanaComment -Config $Config -Gid ([string]$Task.id) -Text $text
            $serverTime = Get-FactoryNestedValue $requestStory 'created_at'
            if ($serverTime) { $requestedAt = (ConvertTo-FactoryUtcDateTime $serverTime).ToString('o') }
        }
        $gate = [pscustomobject]@{ commit = [string]$Task.commit; requestedAt = $requestedAt; confirmedAt = $null; via = $null }
        Save-FactoryGateProperty -Context $Context -Task $Task -Name 'mergeGate' -Value $gate
        if ($TerminalYes) { throw 'Merge gate request recorded. Review its SHA, then confirm again.' }
        return $false
    }
    if ($gate.confirmedAt) { return $true }
    $via = if ($TerminalYes) { 'terminal' } else { '' }
    if ($asana -and -not $via) {
        $comments = @(Get-FactoryAsanaComments -Config $Config -Gid ([string]$Task.id))
        if ($operatorGid -and @($comments | Where-Object {
            [string]$_.created_by.gid -eq $operatorGid -and
            (Get-FactoryAsanaCommentActor -Text ([string]$_.text)) -eq 'operator' -and
            [string]$_.text -match '^\s*/merge(?:\s|$)' -and
            (ConvertTo-FactoryUtcDateTime $_.created_at) -gt (ConvertTo-FactoryUtcDateTime $gate.requestedAt)
        }).Count) { $via = 'comment' }
    }
    if (-not $via) { return $false }
    $now = Get-FactoryUtcTimestamp
    if ($asana) { $null = Add-FactoryAsanaComment -Config $Config -Gid ([string]$Task.id) -Text "MERGE GATE (factory): Operator confirmed ($via) at $now. Merging $($Task.commit)." }
    $gate.confirmedAt = $now
    $gate.via = $via
    Save-FactoryGateProperty -Context $Context -Task $Task -Name 'mergeGate' -Value $gate
    return $true
}

function Save-FactoryGateProperty {
    param($Context, $Task, [string]$Name, $Value)
    $lock = Enter-FactoryMutex -ProjectKey ([string]$Context.projectKey)
    try {
        $state = Read-FactoryJson -Path $Context.statePath
        $current = Get-FactoryTask -State $state -TaskId ([string]$Task.id)
        if ([string]$current.commit -ne [string]$Task.commit -or
            [int](Get-FactoryNestedValue $current 'attempts' 0) -ne [int](Get-FactoryNestedValue $Task 'attempts' 0) -or
            [string](Get-FactoryNestedValue $current 'runId') -ne [string](Get-FactoryNestedValue $Task 'runId')) { throw 'Task changed while checking its quality gate.' }
        # Read the earlier record under the lock: another scan may have saved it
        # since this one started. The commit can still contain a failed finding
        # that uncommitted changes hid, so an unbound record keeps it open. A
        # bound one clears it only while it covers the delivered commit, so it
        # remembers the failure until a scan of the current commit was saved.
        if ($Name -eq 'security' -and (Test-FactorySecurityFailureOpen (Get-FactoryNestedValue $current 'security') `
            $(if ((Get-FactorySecurityOutcome $current).scope -eq 'current') { 'current' }))) {
            if (-not (Get-FactoryNestedValue $Value 'commit')) { Set-FactoryProperty $Value 'unresolvedFailure' $true }
            elseif ([string](Get-FactoryNestedValue $Value 'status') -ne 'failed') { Set-FactoryProperty $Value 'clearedFailure' $true }
        }
        Set-FactoryProperty -Target $current -Name $Name -Value $Value
        Write-FactoryJsonAtomic -Path $Context.statePath -Value $state
    } finally { Exit-FactoryMutex -Mutex $lock }
    Set-FactoryProperty -Target $Task -Name $Name -Value $Value
}

function Get-FactoryClaudeTranscriptActivity {
    param([string]$Path, [string]$SessionId)

    # Reconciliation holds the state lock. Read only the tail, sharing the
    # file with Claude, and ignore a partial row at either end of the read.
    try {
        $stream = [IO.File]::Open($Path, 'Open', 'Read', [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try {
            $length = $stream.Length
            $buffer = [byte[]]::new([Math]::Min($length, 512KB))
            $stream.Position = $length - $buffer.Length
            $stream.ReadExactly($buffer, 0, $buffer.Length)
        } finally { $stream.Dispose() }
    } catch { return }
    $lines = [Text.Encoding]::UTF8.GetString($buffer).Split("`n")
    $first = if ($length -gt $buffer.Length) { 1 } else { 0 }
    for ($i = $lines.Length - 1; $i -ge $first; $i--) {
        if (-not $lines[$i].Trim()) { continue }
        try { $row = ConvertFrom-Json -InputObject $lines[$i] -AsHashtable -DateKind String -NoEnumerate -ErrorAction Stop }
        catch { continue }
        if ($row -isnot [Collections.IDictionary] -or $row['type'] -notin @('assistant', 'user') -or
            $row['message'] -isnot [Collections.IDictionary] -or $row['isSidechain'] -or
            ($row['sessionId'] -and $SessionId -and $row['sessionId'] -ne $SessionId)) { continue }

        $interrupted = $inFlight = $false
        foreach ($block in @($row['message']['content'])) {
            $kind = if ($block -is [Collections.IDictionary]) { $block['type'] }
            if ($row['type'] -eq 'assistant') {
                if ($kind -eq 'tool_use') { $inFlight = $true }
            } elseif ($kind -eq 'tool_result' -and $block['is_error'] -ne $false) {
                foreach ($part in @($block['content'])) {
                    $text = if ($part -is [string]) { $part } elseif ($part -is [Collections.IDictionary]) { $part['text'] }
                    if ($text -match "^The user doesn't want to proceed with this tool use\b") { $interrupted = $true }
                }
            } else {
                $text = if ($block -is [string]) { $block } elseif ($kind -eq 'text') { $block['text'] }
                if ($text -is [string] -and $text.Trim() -ceq '[Request interrupted by user for tool use]') { $interrupted = $true }
            }
        }
        if ($row['isMeta'] -and -not $interrupted) { continue }
        # A later turn supersedes any earlier rejection or outstanding call.
        $time = ConvertFrom-FactoryRoundtripTimestamp $row['timestamp']
        if (-not $time.success) { return }
        return [pscustomobject]@{ time = $time.value; interrupted = $interrupted; inFlight = $inFlight }
    }
}

function Get-FactoryClaudeTranscriptPaths {
    # Candidate transcripts of this worker session; they may not exist.
    param($Task, $SessionRow = $null)

    $session = Get-FactoryNestedValue $Task 'backgroundSession'
    $paths = @((Get-FactoryNestedValue $session 'transcriptPath'), (Get-FactoryNestedValue $SessionRow 'transcriptPath'))
    # Before the first Stop, Agent View may omit the transcript. Probe only
    # this UUID in the worker's Claude project, never a sibling attempt.
    $sessionId = [string](Get-FactoryNestedValue $session 'sessionId')
    $worktree = [string](Get-FactoryNestedValue $Task 'worktree')
    if ($sessionId -match '\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z' -and [IO.Path]::IsPathFullyQualified($worktree)) {
        $root = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.claude' }
        $projects = [IO.Path]::Combine($root, 'projects')
        $project = $worktree.TrimEnd('\', '/') -replace '[^a-zA-Z0-9]', '-'
        $folders = @([IO.Path]::Combine($projects, $project))
        if ($project.Length -gt 200) {
            # Claude cuts a longer name to 200 characters and appends a hash.
            try { $folders += [IO.Directory]::GetDirectories($projects, $project.Substring(0, 200) + '-*') } catch { }
        }
        $paths += $folders | ForEach-Object { [IO.Path]::Combine($_, "$sessionId.jsonl") }
    }
    return @($paths | Where-Object { $_ } | Select-Object -Unique)
}

function Get-FactoryWorkerActivity {
    param($Task, $SessionRow = $null, $Event = $null, [string]$RepositoryRoot = '', [ref]$ToolInterruptionAt)
    if ($null -ne $ToolInterruptionAt) { $ToolInterruptionAt.Value = $null }
    $times = New-Object Collections.Generic.List[DateTime]
    $session = Get-FactoryNestedValue -Target $Task -Name 'backgroundSession'
    foreach ($value in @((Get-FactoryNestedValue $Task 'launchStartedAt'), (Get-FactoryNestedValue $session 'startedAt'),
        (Get-FactoryNestedValue $Event 'capturedAt'))) {
        $parsed = ConvertFrom-FactoryRoundtripTimestamp -Value $value
        if ($parsed.success) { $times.Add($parsed.value) }
    }
    $paths = @((Get-FactoryNestedValue $session 'transcriptPath'), (Get-FactoryNestedValue $SessionRow 'transcriptPath'))
    $message = $null
    if ((Get-FactoryNestedValue $session 'runtime' 'claude') -eq 'claude') {
        $sessionId = [string](Get-FactoryNestedValue $session 'sessionId')
        $paths = @(Get-FactoryClaudeTranscriptPaths $Task $SessionRow)
        foreach ($path in $paths) {
            if (-not [IO.File]::Exists($path)) { continue }
            $candidate = Get-FactoryClaudeTranscriptActivity $path $sessionId
            if ($candidate -and (-not $message -or $candidate.time -gt $message.time)) { $message = $candidate }
        }
        if ($message) {
            $times.Add($message.time)
            $paths = @()
            # A verified continuation can precede the next transcript write.
            $reply = Get-FactoryNestedValue $Task 'inSessionReply'
            if ($sessionId -and (Get-FactoryNestedValue $reply 'sessionId') -ceq $sessionId -and
                (Get-FactoryNestedValue $reply 'attempt') -eq (Get-FactoryNestedValue $Task 'attempts' 1)) {
                $answered = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $reply 'capturedAt')
                if ($answered.success) { $times.Add($answered.value) }
            }
        }
        # A commit advances the worker's own branch log even when transcript
        # writes lag. Avoid spawning Git under the reconciliation mutex.
        $branch = [string](Get-FactoryNestedValue $Task 'branch')
        if ($RepositoryRoot -and (Get-FactoryNestedValue $session 'state') -eq 'blocked' -and
            $branch -cmatch '\Afactory-worker/[a-zA-Z0-9._-]+\z') {
            $paths += [IO.Path]::Combine($RepositoryRoot, '.git', 'logs/refs/heads', $branch)
        }
    }
    # Agent View and saved activity can mirror a rewrite. During a long tool
    # call they are still needed: Claude writes no result until it returns.
    if (-not $message -or $message.inFlight) {
        foreach ($value in @((Get-FactoryNestedValue $session 'lastActivityAt'), (Get-FactoryNestedValue $SessionRow 'updatedAt'),
            (Get-FactoryNestedValue $SessionRow 'lastActivityAt'))) {
            $parsed = ConvertFrom-FactoryRoundtripTimestamp -Value $value
            if ($parsed.success) { $times.Add($parsed.value) }
        }
    }
    foreach ($path in $paths) {
        if ([IO.File]::Exists($path)) { $times.Add([IO.File]::GetLastWriteTimeUtc($path)) }
    }
    if (-not $times.Count) { return $null }
    $activity = $times | Sort-Object -Descending | Select-Object -First 1
    if ($null -ne $ToolInterruptionAt -and $message -and $message.interrupted -and $message.time -eq $activity) {
        $ToolInterruptionAt.Value = $message.time
    }
    return $activity
}
