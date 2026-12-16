#requires -Version 7.6
if ($null -eq (Get-Command Invoke-FactoryNativeProcess -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot "factory-common.ps1")
}

function Get-FactoryConfiguredCodexCommand {
    param($Config, [string]$ExplicitCommand = "")

    if ($ExplicitCommand) { return $ExplicitCommand }
    if ($env:CLAUDE_FACTORY_CODEX_COMMAND) { return [string]$env:CLAUDE_FACTORY_CODEX_COMMAND }
    if ($null -ne $Config -and $null -ne $Config.PSObject.Properties["codexCommand"] -and [string]$Config.codexCommand) {
        return [string]$Config.codexCommand
    }
    return "codex"
}

function Resolve-FactoryCodexCommand {
    param(
        $Config,
        [string]$ExplicitCommand = "",
        [string]$DiscoveryRoot = ""
    )

    $configuredCommand = Get-FactoryConfiguredCodexCommand -Config $Config -ExplicitCommand $ExplicitCommand
    if ($env:OS -ne "Windows_NT") { return $configuredCommand }

    $leafName = Split-Path -Leaf $configuredCommand
    if ($leafName -notin @("codex", "codex.cmd", "codex.bat")) {
        return $configuredCommand
    }

    # The desktop installer may leave a stable, older executable beside newer
    # versioned installations. A user-provided codex.cmd commonly selects the
    # newest one for interactive use, but Codex auto-review must be launched as
    # a real executable so its child processes inherit a valid image path.
    $candidatePaths = New-Object Collections.Generic.List[string]
    foreach ($commandName in @($configuredCommand, "codex.exe")) {
        foreach ($command in @(Get-Command -Name $commandName -All -ErrorAction SilentlyContinue)) {
            $path = if ([string]$command.Source) { [string]$command.Source } else { [string]$command.Path }
            if ($path -and [IO.Path]::GetExtension($path) -ieq ".exe" -and (Test-Path -LiteralPath $path -PathType Leaf)) {
                $candidatePaths.Add([IO.Path]::GetFullPath($path))
            }
        }
    }

    $installationRoot = $DiscoveryRoot
    if (-not $installationRoot) {
        $localAppData = [Environment]::GetFolderPath("LocalApplicationData")
        if ($localAppData) { $installationRoot = Join-Path $localAppData "OpenAI\Codex\bin" }
    }
    if ($installationRoot -and (Test-Path -LiteralPath $installationRoot -PathType Container)) {
        foreach ($item in @(Get-ChildItem -LiteralPath $installationRoot -Filter "codex.exe" -File -Recurse -ErrorAction SilentlyContinue)) {
            $candidatePaths.Add([IO.Path]::GetFullPath([string]$item.FullName))
        }
    }

    $viable = @()
    foreach ($path in @($candidatePaths | Sort-Object -Unique)) {
        try {
            $probe = Invoke-FactoryNativeProcess -Command $path -Arguments @("--version")
            if ([int]$probe.exitCode -ne 0) { continue }
            $match = [regex]::Match([string]$probe.output, '(?<!\d)(?<version>\d+\.\d+\.\d+)')
            $version = if ($match.Success) { [version]$match.Groups["version"].Value } else { [version]"0.0.0" }
            $viable += [pscustomobject]@{
                path = $path
                version = $version
                modifiedUtc = (Get-Item -Force -LiteralPath $path).LastWriteTimeUtc
            }
        } catch {
            continue
        }
    }
    $selected = @($viable | Sort-Object -Property @(
        @{ Expression = { $_.version }; Descending = $true },
        @{ Expression = { $_.modifiedUtc }; Descending = $true }
    ) | Select-Object -First 1)
    if ($selected.Count -gt 0) { return [string]$selected[0].path }

    return $configuredCommand
}

function Get-FactoryCodexCapabilities {
    param([Parameter(Mandatory = $true)][string]$CodexCommand)

    try {
        $version = Invoke-FactoryNativeProcess -Command $CodexCommand -Arguments @("--version")
        $exec = Invoke-FactoryNativeProcess -Command $CodexCommand -Arguments @("exec", "--help")
        $execResume = Invoke-FactoryNativeProcess -Command $CodexCommand -Arguments @("exec", "resume", "--help")
        $resume = Invoke-FactoryNativeProcess -Command $CodexCommand -Arguments @("resume", "--help")
        $root = Invoke-FactoryNativeProcess -Command $CodexCommand -Arguments @("--help")
        $appServer = Invoke-FactoryNativeProcess -Command $CodexCommand -Arguments @("app-server", "--help")
        $agents = Invoke-FactoryNativeProcess -Command $CodexCommand -Arguments @("agents", "--help")
        $supported = (
            [int]$version.exitCode -eq 0 -and
            [int]$exec.exitCode -eq 0 -and [string]$exec.stdout -match '(?m)^\s+--json\b' -and
            [string]$exec.stdout -match '--output-last-message' -and
            [int]$execResume.exitCode -eq 0 -and [string]$execResume.stdout -match '\[SESSION_ID\]' -and
            [int]$resume.exitCode -eq 0 -and [string]$resume.stdout -match '--include-non-interactive' -and
            [int]$root.exitCode -eq 0 -and [string]$root.stdout -match '--remote' -and
            [int]$appServer.exitCode -eq 0 -and [string]$appServer.stdout -match '--listen' -and
            [int]$agents.exitCode -eq 0 -and [string]$agents.stdout -match '--remote'
        )
        return [pscustomobject]@{
            supported = $supported
            version = ([string]$version.stdout).Trim()
            command = $CodexCommand
            detail = if ($supported) { "exec JSONL, shared app-server WebSocket, agents dashboard, and interactive remote resume are available" } else { "required Codex CLI shared-session capabilities are missing" }
        }
    } catch {
        return [pscustomobject]@{ supported = $false; version = ""; command = $CodexCommand; detail = $_.Exception.Message }
    }
}

function Start-FactoryCodexWorkerProcess {
    param(
        [Parameter(Mandatory = $true)][string]$CodexCommand,
        [Parameter(Mandatory = $true)][string]$PluginRoot,
        [Parameter(Mandatory = $true)][string]$Worktree,
        [Parameter(Mandatory = $true)][string]$PromptPath,
        [Parameter(Mandatory = $true)][string]$ArtifactPrefix,
        [Parameter(Mandatory = $true)][string]$SessionName,
        $Capabilities = $null,
        [hashtable]$Environment = @{},
        [string]$Model = "",
        [string]$Effort = "",
        [string]$ResumeThreadId = ""
    )

    $capabilities = if ($null -ne $Capabilities) { $Capabilities } else { Get-FactoryCodexCapabilities -CodexCommand $CodexCommand }
    if (-not [bool]$capabilities.supported) {
        throw "Codex worker runtime is unavailable: $($capabilities.detail)"
    }
    $resolvedCodex = Get-Command $CodexCommand -ErrorAction Stop
    $executable = if ([string]$resolvedCodex.Source) { [string]$resolvedCodex.Source } else { [string]$resolvedCodex.Path }
    $realGit = Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $jsonlPath = "$ArtifactPrefix-codex.jsonl"
    $stderrPath = "$ArtifactPrefix-codex.stderr.log"
    $lastMessagePath = "$ArtifactPrefix-codex.last-message.txt"
    $shimDirectory = "$ArtifactPrefix-codex-bin"
    New-Item -ItemType Directory -Path $shimDirectory -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $PluginRoot "scripts\codex-git.cmd") -Destination (Join-Path $shimDirectory "git.cmd") -Force
    foreach ($path in @($jsonlPath, $stderrPath, $lastMessagePath)) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }

    $arguments = @("exec", "--approve-for-me", "-C", [IO.Path]::GetFullPath($Worktree))
    if ($ResumeThreadId) { $arguments += 'resume' }
    $arguments += @("--json", "--output-last-message", $lastMessagePath)
    if ($Model -and $Model -ne "inherit") { $arguments += @("--model", $Model) }
    if ($Effort -and $Effort -ne "inherit") {
        if ($Effort -notin @("minimal", "low", "medium", "high", "xhigh")) {
            throw "Unsupported Codex reasoning effort '$Effort'."
        }
        $arguments += @("--config", "model_reasoning_effort=`"$Effort`"")
    }
    if ($ResumeThreadId) { $arguments += $ResumeThreadId }
    $arguments += "-"
    $argumentLine = @($arguments | ForEach-Object { ConvertTo-FactoryWindowsArgument -Value ([string]$_) }) -join " "

    $factoryEnvironment = @{}
    foreach ($entry in $Environment.GetEnumerator()) { $factoryEnvironment[[string]$entry.Key] = $entry.Value }
    $factoryEnvironment["CLAUDE_FACTORY_PLUGIN_ROOT"] = [IO.Path]::GetFullPath($PluginRoot)
    $factoryEnvironment["CLAUDE_FACTORY_REAL_GIT"] = [string]$realGit.Source
    $factoryEnvironment["CLAUDE_FACTORY_WORKTREE"] = [IO.Path]::GetFullPath($Worktree)
    $factoryEnvironment["PATH"] = "$shimDirectory;$env:PATH"
    $launchRequest = "$ArtifactPrefix-codex-launch.json"
    $launchResult = "$ArtifactPrefix-codex-launch-result.json"
    Remove-Item -LiteralPath $launchResult -ErrorAction SilentlyContinue
    # Only non-secret paths/argv go to disk. Environment values cross the OS
    # process boundary directly, never through global SetEnvironmentVariable.
    Write-FactoryJsonAtomic $launchRequest ([ordered]@{
        executable = $executable; arguments = $argumentLine; worktree = [IO.Path]::GetFullPath($Worktree)
        promptPath = $PromptPath; stdoutPath = $jsonlPath; stderrPath = $stderrPath; resultPath = $launchResult
        sessionName = $(if (-not $ResumeThreadId) { $SessionName }); nameStatusPath = "$ArtifactPrefix-codex-name.json"
    })
    try {
        if (-not ('ClaudeFactory.DetachedWorkerProcess' -as [type])) {
            Add-Type -Path (Join-Path $PSScriptRoot 'DetachedWorkerProcess.cs')
        }
        $launcherExe = (Get-Command pwsh -ErrorAction Stop).Source
        $launcherArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'start-codex-process.ps1'), '-RequestPath', $launchRequest)
        $launcherLine = ($launcherArgs | ForEach-Object { ConvertTo-FactoryWindowsArgument $_ }) -join ' '
        $launcherPid = [ClaudeFactory.DetachedWorkerProcess]::Start($launcherExe, $launcherLine, $PluginRoot, $factoryEnvironment)
        # Keep the launch reservation while its helper is alive. A timeout
        # could otherwise report failure just before a delayed worker starts.
        while (-not (Test-Path -LiteralPath $launchResult)) {
            if (-not (Get-Process -Id $launcherPid -ErrorAction SilentlyContinue)) {
                # The launcher publishes atomically before exit; its last write
                # can race the first existence check in this polling iteration.
                if (Test-Path -LiteralPath $launchResult) { break }
                throw "Codex worker launcher did not publish its result; inspect '$launchRequest'."
            }
            Start-Sleep -Milliseconds 50
        }
        $process = Read-FactoryJson $launchResult
        if ([string]$process.error) { throw "Codex worker launch failed: $($process.error)" }
    } finally {
        if (Test-Path -LiteralPath $launchResult) { Remove-Item -LiteralPath $launchRequest, $launchResult -Force }
    }
    return [pscustomobject]@{
        runtime = "codex"
        id = "codex-$($process.processId)"
        sessionId = $null
        name = $SessionName
        nameStatusPath = "$ArtifactPrefix-codex-name.json"
        state = "working"
        processId = [int]$process.processId
        processStartTimeUtc = [string]$process.processStartTimeUtc
        transcriptPath = $jsonlPath
        stderrPath = $stderrPath
        lastMessagePath = $lastMessagePath
        shimDirectory = $shimDirectory
        attachCommand = $null
        cliVersion = [string]$capabilities.version
    }
}

function Send-FactoryCodexCommitSizeCorrection {
    param($Context, $Config, [string]$TaskId, $Correction, [string]$CodexCommand)

    $mutex = Enter-FactoryMutex -ProjectKey $Context.projectKey
    try {
        $state = Read-FactoryJson $Context.statePath
        $task = Get-FactoryTask -State $state -TaskId $TaskId
        $session = $task.backgroundSession
        $pending = Get-FactoryNestedValue $task 'commitSizeCorrection'
        if ($task.status -ne 'running' -or $null -eq $pending -or $pending.delivery -ne 'pending' -or
            [string]$pending.capturedAt -cne [string]$Correction.capturedAt -or
            [string]$session.sessionId -cne [string]$Correction.sessionId) { return }

        try {
            $safeTaskId = ConvertTo-FactoryTaskArtifactName $TaskId
            $metadata = Read-FactoryJson (Join-Path $Context.sessionsPath "$safeTaskId.json")
            $settings = Get-FactoryTestDatabaseSettings -Config $Config -RepositoryRoot $Context.repositoryRoot
            $environment = New-FactoryWorkerEnvironment -Context $Context -Task $task -Worktree $task.worktree `
                -PromptPath $metadata.promptPath -DatabaseSettings $settings -DatabaseName ([string](Get-FactoryNestedValue $task 'testDatabase'))
            $stamp = [string]$Correction.capturedAt -replace '[:.]', '-'
            $prefix = Join-Path $Context.sessionsPath "$safeTaskId-correction-$stamp"
            $promptPath = "$prefix.txt"
            [IO.File]::WriteAllText($promptPath, [string]$Correction.message)
            $command = Resolve-FactoryCodexCommand -Config $Config -ExplicitCommand $CodexCommand
            $process = Start-FactoryCodexWorkerProcess -CodexCommand $command -PluginRoot $Context.pluginRoot `
                -Worktree $task.worktree -PromptPath $promptPath -ArtifactPrefix $prefix -SessionName $session.name `
                -Capabilities @{ supported = $true; version = (Get-FactoryNestedValue $session 'cliVersion') } -Environment $environment `
                -Model ([string]$Config.codexModel) -Effort ([string]$Config.codexReasoningEffort) -ResumeThreadId $session.sessionId
            foreach ($name in @('processId', 'processStartTimeUtc', 'transcriptPath', 'stderrPath', 'lastMessagePath', 'shimDirectory', 'state')) {
                Set-FactoryProperty $session $name $process.$name
            }
            Set-FactoryProperty $session 'lastCapturedMessageHash' $null
            $pending.delivery = 'resumed'
        } catch {
            $pending.delivery = 'failed'
            Set-FactoryProperty $task 'error' "$($pending.message) Factory could not resume this Codex session: $($_.Exception.Message) Open factory chat $TaskId to continue the same session."
        }
        Write-FactoryJsonAtomic $Context.statePath $state
    } finally { Exit-FactoryMutex -Mutex $mutex }
}

function Get-FactoryCodexSessionNameWarning {
    param([Parameter(Mandatory = $true)]$Session)

    $nameStatusPath = [string](Get-FactoryNestedValue $Session 'nameStatusPath' '')
    if ($nameStatusPath -and (Test-Path -LiteralPath $nameStatusPath)) {
        try {
            $nameStatus = Read-FactoryJson $nameStatusPath
            if ([string]$nameStatus.status -eq 'failed') { return [string]$nameStatus.warning }
        } catch { return 'Could not read the native Codex title update status.' }
    }
    return ''
}

function Get-FactoryCodexSessionSnapshot {
    param([Parameter(Mandatory = $true)]$Session)

    $threadId = if ($null -ne $Session.PSObject.Properties["sessionId"]) { [string]$Session.sessionId } else { "" }
    $lastMessage = ""
    $terminal = $false
    $eventError = ""
    $transcriptPath = [string]$Session.transcriptPath
    if ($transcriptPath -and (Test-Path -LiteralPath $transcriptPath -PathType Leaf)) {
        $transcriptLines = try { @([IO.File]::ReadAllLines($transcriptPath, (New-Object Text.UTF8Encoding($false)))) } catch { @() }
        foreach ($line in $transcriptLines) {
            if (-not $line.Trim()) { continue }
            try { $event = $line | ConvertFrom-Json -DateKind String } catch { continue }
            $type = [string]$event.type
            if ($type -eq "thread.started" -and [string]$event.thread_id) { $threadId = [string]$event.thread_id }
            if ($type -eq "item.completed" -and $null -ne $event.item -and [string]$event.item.type -eq "agent_message") {
                $lastMessage = [string]$event.item.text
            }
            if ($type -eq "turn.completed") { $terminal = $true }
            if ($type -in @("error", "turn.failed")) {
                # Codex uses message on error events, but error.message on
                # turn.failed. Missing optional fields must not abort the queue.
                $errorMessage = [string](Get-FactoryNestedValue -Target $event -Name "message" -Default "")
                if (-not $errorMessage) {
                    $errorDetail = Get-FactoryNestedValue -Target $event -Name "error"
                    $errorMessage = [string](Get-FactoryNestedValue -Target $errorDetail -Name "message" -Default "")
                }
                $eventError = if ($errorMessage) { $errorMessage } else { $line }
            }
        }
    }
    $lastMessagePath = if ($null -ne $Session.PSObject.Properties["lastMessagePath"]) { [string]$Session.lastMessagePath } else { "" }
    if ($lastMessagePath -and (Test-Path -LiteralPath $lastMessagePath -PathType Leaf)) {
        $fileMessage = try { [IO.File]::ReadAllText($lastMessagePath, (New-Object Text.UTF8Encoding($false))) } catch { "" }
        if ($fileMessage.Trim()) { $lastMessage = $fileMessage }
    }
    $stderrPath = if ($null -ne $Session.PSObject.Properties["stderrPath"]) { [string]$Session.stderrPath } else { "" }
    $stderr = if ($stderrPath -and (Test-Path -LiteralPath $stderrPath -PathType Leaf)) {
        try { [IO.File]::ReadAllText($stderrPath, (New-Object Text.UTF8Encoding($false))).Trim() } catch { "" }
    } else { "" }

    $alive = $false
    $processId = if ($null -ne $Session.PSObject.Properties["processId"]) { [int]$Session.processId } else { 0 }
    if ($processId -gt 0) {
        try {
            $process = Get-Process -Id $processId -ErrorAction Stop
            $expected = if ($null -ne $Session.PSObject.Properties["processStartTimeUtc"]) { $Session.processStartTimeUtc } else { $null }
            $alive = -not $expected -or [Math]::Abs(($process.StartTime.ToUniversalTime() - (ConvertTo-FactoryUtcDateTime -Value $expected)).TotalSeconds) -lt 1
        } catch { $alive = $false }
    }
    $state = if ($alive) { "working" } elseif ($eventError) { "failed" } elseif ($terminal) { "done" } else { "stopped" }
    $messageHash = if ($lastMessage) {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($lastMessage)))).Replace("-", "").ToLowerInvariant() } finally { $sha.Dispose() }
    } else { "" }
    $nameWarning = Get-FactoryCodexSessionNameWarning -Session $Session
    return [pscustomobject]@{
        runtime = "codex"
        id = [string]$Session.id
        sessionId = $threadId
        name = [string]$Session.name
        nameWarning = $nameWarning
        state = $state
        status = $state
        transcriptPath = $transcriptPath
        lastAssistantMessage = $lastMessage
        messageHash = $messageHash
        error = if ($eventError) { $eventError } else { $stderr }
        processAlive = $alive
    }
}

function Stop-FactoryCodexWorkerProcess {
    param([Parameter(Mandatory = $true)]$Session)

    $processId = if ($null -ne $Session.PSObject.Properties["processId"]) { [int]$Session.processId } else { 0 }
    if ($processId -le 0) { return [pscustomobject]@{ stopped = $false; alreadyStopped = $true } }
    try {
        $process = Get-Process -Id $processId -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ stopped = $false; alreadyStopped = $true }
    }
    $expected = if ($null -ne $Session.PSObject.Properties["processStartTimeUtc"]) { $Session.processStartTimeUtc } else { $null }
    if ($expected -and [Math]::Abs(($process.StartTime.ToUniversalTime() - (ConvertTo-FactoryUtcDateTime -Value $expected)).TotalSeconds) -ge 1) {
        throw "Refusing to stop PID $processId because its process identity no longer matches the Codex worker."
    }
    $result = Invoke-FactoryNativeProcess -Command "taskkill" -Arguments @("/PID", [string]$processId, "/T", "/F")
    if ([int]$result.exitCode -ne 0) {
        try { $null = Get-Process -Id $processId -ErrorAction Stop } catch { return [pscustomobject]@{ stopped = $false; alreadyStopped = $true } }
        throw "Failed to stop Codex worker PID $processId`: $($result.output)"
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    do {
        try {
            $remaining = Get-Process -Id $processId -ErrorAction Stop
            if ($expected -and [Math]::Abs(($remaining.StartTime.ToUniversalTime() - (ConvertTo-FactoryUtcDateTime -Value $expected)).TotalSeconds) -ge 1) {
                return [pscustomobject]@{ stopped = $true; alreadyStopped = $false }
            }
        } catch {
            return [pscustomobject]@{ stopped = $true; alreadyStopped = $false }
        }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Codex worker PID $processId is still live after taskkill and may still hold its worktree."
}

function Invoke-FactoryCodexSessionDisposition {
    param(
        [Parameter(Mandatory = $true)][string]$CodexCommand,
        [Parameter(Mandatory = $true)]$Session,
        [ValidateSet("none", "archive", "delete")][string]$Disposition = "none"
    )

    $threadId = if ($null -ne $Session.PSObject.Properties["sessionId"]) { [string]$Session.sessionId } else { "" }
    if (-not $threadId) {
        try { $threadId = [string](Get-FactoryCodexSessionSnapshot -Session $Session).sessionId } catch { $threadId = "" }
    }
    $stop = Stop-FactoryCodexWorkerProcess -Session $Session
    $warning = $null
    if ($threadId -and $Disposition -ne "none") {
        $arguments = if ($Disposition -eq "delete") { @("delete", "--force", $threadId) } else { @("archive", $threadId) }
        $result = Invoke-FactoryNativeProcess -Command $CodexCommand -Arguments $arguments
        if ([int]$result.exitCode -ne 0) { $warning = "Codex session '$threadId' could not complete disposition '$Disposition': $($result.output)" }
    }
    return [pscustomobject]@{ stopped = [bool]$stop.stopped; threadId = $threadId; disposition = $Disposition; warning = $warning }
}

function Stop-FactoryGoogleWorkerProcess {
    param($Session)
    if (-not $Session.processStartTimeUtc) { throw 'Missing Google worker process identity.' }
    if (-not (Get-FactoryGoogleSessionSnapshot $Session).processAlive) { return $false }
    $process = Get-Process -Id $Session.processId -ErrorAction Stop
    if ($process.StartTime.ToUniversalTime().ToString('o') -cne $Session.processStartTimeUtc) { throw 'Google worker process changed.' }
    $process.Kill($true)
    if (-not $process.WaitForExit(5000)) { throw 'Google worker did not exit.' }
    return $true
}

function Close-FactoryTaskWorkerSessions {
    param(
        [AllowNull()]$Session = $null,
        [Parameter(Mandatory = $true)][string]$TaskId,
        [string]$Worktree = "",
        [Parameter(Mandatory = $true)][string]$ClaudeCommand,
        [Parameter(Mandatory = $true)][string]$CodexCommand,
        [ValidateSet("none", "archive", "delete")][string]$CodexDisposition = "archive",
        $Config
    )

    $runtime = if ($null -ne $Session -and $null -ne $Session.PSObject.Properties["runtime"] -and [string]$Session.runtime) {
        [string]$Session.runtime
    } else { "claude" }
    if ($runtime -eq 'google' -or ($null -eq $Session -and $Config -and -not (Test-FactoryProviderAllowed $Config 'claude'))) {
        $stopped = $null -ne $Session -and (Stop-FactoryGoogleWorkerProcess $Session)
        return [pscustomobject]@{
            matchedAgentSessions = @(if ($Session) { $Session.id })
            stoppedAgentSessions = @(if ($stopped) { $Session.id })
            alreadyGoneAgentSessions = @(if ($Session -and -not $stopped) { $Session.id })
            removedAgentSessions = @(); stopFailures = @(); removeFailures = @(); warnings = @()
        }
    }
    if ($Config) { Assert-FactoryProviderAllowed $Config $runtime 'worker cleanup' }
    if ($runtime -ne "codex") {
        return Remove-FactoryTaskAgentSessions -ClaudeCommand $ClaudeCommand -TaskId $TaskId -Worktree $Worktree -Session $Session
    }
    try {
        $result = Invoke-FactoryCodexSessionDisposition -CodexCommand $CodexCommand -Session $Session -Disposition $CodexDisposition
        $id = if ([string]$result.threadId) { [string]$result.threadId } else { [string]$Session.id }
        return [pscustomobject]@{
            matchedAgentSessions = @($id)
            stoppedAgentSessions = @($(if ([bool]$result.stopped) { $id }))
            removedAgentSessions = @($(if ($CodexDisposition -ne "none" -and [string]$result.threadId -and -not [string]$result.warning) { $id }))
            alreadyGoneAgentSessions = @()
            stopFailures = @()
            removeFailures = @($(if ([string]$result.warning) { [pscustomobject]@{ id = $id; warning = [string]$result.warning } }))
            warnings = @($(if ([string]$result.warning) { [string]$result.warning }))
        }
    } catch {
        $id = if ($null -ne $Session) { [string]$Session.id } else { "codex" }
        return [pscustomobject]@{
            matchedAgentSessions = @($id)
            stoppedAgentSessions = @()
            removedAgentSessions = @()
            alreadyGoneAgentSessions = @()
            stopFailures = @([pscustomobject]@{ id = $id; warning = $_.Exception.Message })
            removeFailures = @()
            warnings = @($_.Exception.Message)
        }
    }
}
