#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("status", "start", "stop", "restart", "pause", "resume", "run", "tick")]
    [string]$Action,
    [Parameter(Mandatory = $true)][string]$Repository,
    [string]$ClaudeCommand = "claude",
    [string]$RuntimeHome = "",
    [int]$IntervalSeconds = 0,
    [Parameter(DontShow = $true)]$ProjectContext = $null
)

$ErrorActionPreference = "Stop"
$pluginRoot = Split-Path -Parent $PSScriptRoot
$schedulerScriptPath = $MyInvocation.MyCommand.Path
. (Join-Path $PSScriptRoot "factory-common.ps1")
. (Join-Path $PSScriptRoot 'rock-common.ps1')
. (Join-Path $PSScriptRoot 'attention-state.ps1')
. (Join-Path $PSScriptRoot 'factory-questions.ps1')
. (Join-Path $PSScriptRoot 'autopilot-intake.ps1')
if(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'factory-incidents.ps1')){. (Join-Path $PSScriptRoot 'factory-incidents.ps1')}

if ($RuntimeHome) {
    $env:CLAUDE_FACTORY_HOME = [IO.Path]::GetFullPath($RuntimeHome)
}
# Ledger events from the scheduler loop and its children are factory actions.
if ($Action -in @('run', 'tick')) { Set-FactoryEventActor -Actor factory }

# Status and stop can race the daemon's ledger replacement just like startup.
# Resident ticks keep their short read window and retry on the next tick.
$waitForCommandState = $Action -in @('start', 'restart', 'resume', 'run', 'status', 'stop')
if ($null -ne $ProjectContext) {
    if ($Action -ne "status" -or -not (Test-FactorySamePath -Left ([string]$ProjectContext.repositoryRoot) -Right $Repository)) {
        throw "A supplied project context is supported only for status of the matching repository."
    }
    $context = $ProjectContext
} else {
    $context = & (Join-Path $PSScriptRoot "project-context.ps1") -Repository $Repository -Initialize -WaitForBusyState:$waitForCommandState |
        ConvertFrom-FactoryProjectContextOutput
}
$config = Read-FactoryJson -Path ([string]$context.configPath)
$schedulerConfig = if ($null -ne $config.PSObject.Properties["nativeScheduler"]) {
    $config.nativeScheduler
} else {
    [pscustomobject]@{ enabled = $true; startWithOrchestrator = $true; intervalSeconds = 15; maximumBackoffSeconds = 300 }
}
if ($IntervalSeconds -le 0) {
    $IntervalSeconds = [int]$schedulerConfig.intervalSeconds
}
if ($IntervalSeconds -lt 2) { $IntervalSeconds = 2 }
$maximumBackoffSeconds = [int]$schedulerConfig.maximumBackoffSeconds
if ($maximumBackoffSeconds -lt $IntervalSeconds) { $maximumBackoffSeconds = $IntervalSeconds }

$stopPath = Join-Path ([string]$context.projectData) "scheduler.stop"
$wakePath = Join-Path ([string]$context.projectData) "scheduler.wake"
$stdoutPath = Join-Path ([string]$context.projectData) "scheduler.stdout.log"
$stderrPath = Join-Path ([string]$context.projectData) "scheduler.stderr.log"
$heartbeatPath = Join-Path ([string]$context.projectData) "scheduler-heartbeat.json"
$script:lastHeartbeatWriteUtc = [DateTime]::MinValue
$script:lastReconcileUtc = [DateTime]::MinValue
$script:rockMonitor = $null
$script:rockConfigPath = ''
$projectWatcher = $null
$script:heartbeatIdentity = $null
$safeProjectKey = ([string]$context.projectKey) -replace '[^A-Za-z0-9_.-]', '-'
$schedulerMutexName = "Local\ClaudeFactoryNativeScheduler-$safeProjectKey"

function Initialize-SchedulerLogs {
    New-Item -ItemType Directory -Path ([string]$context.projectData) -Force | Out-Null
    foreach ($path in @($stdoutPath, $stderrPath)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            try {
                [IO.File]::WriteAllText($path, "", (New-Object Text.UTF8Encoding($false)))
            } catch [IO.IOException] {
                if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw }
            }
        }
    }
}

function Request-SchedulerWake {
    New-Item -ItemType Directory -Path ([string]$context.projectData) -Force | Out-Null
    [IO.File]::WriteAllText($wakePath, (Get-FactoryUtcTimestamp), (New-Object Text.UTF8Encoding($false)))
}

function Rotate-SchedulerLogIfNeeded {
    param([string]$Path, [int]$IncomingBytes)

    $maxBytes = 4MB
    $file = [IO.FileInfo]::new($Path)
    $file.Refresh()
    if (-not $file.Exists -or $file.Length + $IncomingBytes -le $maxBytes) { return }

    # Keep complete recent JSONL lines in one bounded archive. Read only the
    # tail even when the old log is much larger than the retention limit.
    $archivePath = "$Path.1"
    $temporaryPath = "$archivePath.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $start = [Math]::Max(0L, $stream.Length - $maxBytes)
            $stream.Position = $start
            $buffer = [byte[]]::new([int]($stream.Length - $start))
            $read = 0
            while ($read -lt $buffer.Length) {
                $count = $stream.Read($buffer, $read, $buffer.Length - $read)
                if ($count -eq 0) { break }
                $read += $count
            }
        } finally { $stream.Dispose() }
        $offset = 0
        if ($start -gt 0) {
            $newline = [Array]::IndexOf($buffer, [byte]10, 0, $read)
            $offset = if ($newline -ge 0) { $newline + 1 } else { $read }
        }
        $tail = [byte[]]::new($read - $offset)
        [Array]::Copy($buffer, $offset, $tail, 0, $tail.Length)
        [IO.File]::WriteAllBytes($temporaryPath, $tail)
        [IO.File]::Move($temporaryPath, $archivePath, $true)
        [IO.File]::WriteAllText($Path, '', $script:FactoryUtf8NoBom)
    } finally {
        if ([IO.File]::Exists($temporaryPath)) { [IO.File]::Delete($temporaryPath) }
    }
}

function Write-SchedulerLog {
    param(
        [ValidateSet("stdout", "stderr")][string]$Stream,
        [string]$Event,
        [hashtable]$Values = @{}
    )

    $entry = [ordered]@{ timestamp = Get-FactoryUtcTimestamp; event = $Event }
    foreach ($item in $Values.GetEnumerator()) { $entry[[string]$item.Key] = $item.Value }
    $line = $entry | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20 -Compress
    $path = if ($Stream -eq "stderr") { $stderrPath } else { $stdoutPath }
    $logMutex = Enter-FactoryMutex -ProjectKey "$([string]$context.projectKey)-scheduler-log"
    try {
        Initialize-SchedulerLogs
        $encodedLine = $line + [Environment]::NewLine
        for ($attempt = 1; $attempt -le 6; $attempt++) {
            try {
                Rotate-SchedulerLogIfNeeded -Path $path -IncomingBytes ($script:FactoryUtf8NoBom.GetByteCount($encodedLine))
                [IO.File]::AppendAllText($path, $encodedLine, $script:FactoryUtf8NoBom)
                break
            } catch [IO.IOException] {
                if ($attempt -ge 6) { throw }
                Start-Sleep -Milliseconds (20 * $attempt)
            }
        }
    } finally { Exit-FactoryMutex -Mutex $logMutex }
}

function Get-SchedulerState {
    param([switch]$WaitForBusyState)

    $state = Read-FactoryStateJson -Path ([string]$context.statePath) -WaitIfBusy:$WaitForBusyState
    if ($null -eq $state.PSObject.Properties["scheduler"]) { return $null }
    return Merge-SchedulerHeartbeat -Scheduler $state.scheduler
}

function Get-SchedulerIdleInputVersion {
    return @(
        (Get-FactoryFileVersion -Path ([string]$context.statePath)),
        (Get-FactoryFileVersion -Path ([string]$context.configPath)),
        (Get-FactoryFileVersion -Path (Join-Path ([string]$context.projectData) 'publication-ci.json')),
        $(if ($script:rockConfigPath) { Get-FactoryFileVersion -Path $script:rockConfigPath } else { 'none' }),
        $(if ($null -ne $script:rockMonitor) { $script:rockMonitor.Revision } else { -1 })
    ) -join '|'
}

function Merge-SchedulerHeartbeat {
    param($Scheduler)

    # Lifecycle state remains authoritative. Ignore telemetry from an older
    # process or activity, including a heartbeat racing with stop/start.
    if ($null -ne $Scheduler -and [IO.File]::Exists($heartbeatPath)) {
        try {
            $heartbeat = Read-FactoryJson -Path $heartbeatPath
            $matches = $true
            foreach ($name in @("pid", "processStartTimeUtc", "activity", "activitySince")) {
                if ([string](Get-CliSafeProperty $Scheduler $name) -cne [string](Get-CliSafeProperty $heartbeat $name)) { $matches = $false }
            }
            if ($matches -and [string]$heartbeat.heartbeatAt -gt [string]$Scheduler.heartbeatAt) {
                $Scheduler.heartbeatAt = $heartbeat.heartbeatAt
                if ([string]$Scheduler.activity -ne "idle") { $Scheduler.activityHeartbeatAt = $heartbeat.heartbeatAt }
            }
        } catch {
            # Telemetry is optional; the durable scheduler identity is intact.
        }
    }
    return $Scheduler
}

function Test-SchedulerProcess {
    param($Scheduler)

    if ($null -eq $Scheduler -or -not [int](Get-CliSafeProperty -InputObject $Scheduler -Name "pid" -Default 0)) {
        return $false
    }
    $pidValue = [int]$Scheduler.pid
    try {
        $process = Get-Process -Id $pidValue -ErrorAction Stop
        $expectedStart = Get-CliSafeProperty -InputObject $Scheduler -Name "processStartTimeUtc" -Default $null
        if (-not $expectedStart) { return $true }
        $actual = $process.StartTime.ToUniversalTime()
        $expected = ConvertTo-FactoryUtcDateTime -Value $expectedStart
        return [Math]::Abs(($actual - $expected).TotalSeconds) -lt 1
    } catch {
        return $false
    }
}

function Test-SchedulerOwnershipHeld {
    $probe = New-Object Threading.Mutex($false, $schedulerMutexName)
    $ownsProbe = $false
    try {
        try {
            $ownsProbe = $probe.WaitOne(0)
        } catch [Threading.AbandonedMutexException] {
            $ownsProbe = $true
        }
        if ($ownsProbe) {
            try { $probe.ReleaseMutex() } catch {}
            return $false
        }
        return $true
    } finally {
        $probe.Dispose()
    }
}

# The board poll runs only for a factory with Asana and autopilot pickup on.
# A factory with pickup off never starts the poller, so it costs no process per
# tick, and it never wakes the idle daemon for a poll: both the poll-due check
# and the next-poll wake come from this one helper. $null means no poll at all.
function Get-SchedulerAutopilotNextPollAt {
    param($Config, $State)
    $asanaEnabled = Get-CliSafeProperty -InputObject (Get-CliSafeProperty -InputObject $Config -Name 'asana') -Name 'enabled' -Default $false
    $autopilotEnabled = Get-CliSafeProperty -InputObject (Get-CliSafeProperty -InputObject $Config -Name 'autopilot') -Name 'enabled' -Default $false
    if (-not ($asanaEnabled -is [bool] -and $asanaEnabled -and $autopilotEnabled -is [bool] -and $autopilotEnabled)) { return $null }
    if ([bool](Get-CliSafeProperty -InputObject $State -Name 'paused' -Default $false)) { return $null }
    $lastAsanaPoll = ConvertFrom-FactoryRoundtripTimestamp -Value (Get-CliSafeProperty -InputObject $State -Name 'asanaPollAt')
    $pollMinutes = [Math]::Max(1, [int](Get-CliSafeProperty -InputObject (Get-CliSafeProperty -InputObject $Config -Name 'poll') -Name 'intervalMinutes' -Default 1))
    if (-not $lastAsanaPoll.success) { return [DateTime]::UtcNow }
    return $lastAsanaPoll.value.AddMinutes($pollMinutes)
}

function Test-SchedulerAutopilotPollDue {
    param($Config, $State)
    $next = Get-SchedulerAutopilotNextPollAt -Config $Config -State $State
    return $null -ne $next -and [DateTime]::UtcNow -ge $next
}

function Get-CliSafeProperty {
    param($InputObject, [string]$Name, $Default = $null)

    if ($null -eq $InputObject -or $null -eq $InputObject.PSObject.Properties[$Name]) { return $Default }
    $value = $InputObject.$Name
    if ($null -eq $value) { return $Default }
    return $value
}

function Update-SchedulerState {
    param(
        [hashtable]$Values = @{},
        [Nullable[bool]]$Active = $null,
        [Nullable[bool]]$Paused = $null,
        $IdleSnapshot = $null,
        [int]$TimeoutMilliseconds = 30000,
        [switch]$WaitForBusyState
    )

    $mutex = $null
    try {
        $mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey) -TimeoutMilliseconds $TimeoutMilliseconds
        $state = Read-FactoryStateJson -Path ([string]$context.statePath) -WaitIfBusy:$WaitForBusyState
        if ($null -eq $state.PSObject.Properties["scheduler"] -or $null -eq $state.scheduler) {
            Set-FactoryProperty -Target $state -Name "scheduler" -Value ([pscustomobject]@{})
        }
        foreach ($entry in $Values.GetEnumerator()) {
            Set-FactoryProperty -Target $state.scheduler -Name ([string]$entry.Key) -Value $entry.Value
        }
        # A GO or rework can arrive after this tick counted work. Apply the
        # idle decision only to the same revision, under the writer's mutex.
        if ($null -ne $IdleSnapshot) {
            $idleInvalidated = -not $state.active -or $state.paused -or
                (Get-CliSafeProperty $state 'updatedAt') -cne (Get-CliSafeProperty $IdleSnapshot 'updatedAt') -or
                @($state.tasks | Where-Object { $_.status -in @('queued','approved','integrating','production','pr-checks') }).Count -gt 0
            if (-not $idleInvalidated) { $Active = $false }
        }
        if ($null -ne $Active) { Set-FactoryProperty -Target $state -Name "active" -Value ([bool]$Active) }
        if ($null -ne $Paused) { Set-FactoryProperty -Target $state -Name "paused" -Value ([bool]$Paused) }
        Set-FactoryProperty -Target $state -Name "updatedAt" -Value (Get-FactoryUtcTimestamp)
        Write-FactoryJsonAtomic -Path ([string]$context.statePath) -Value $state
        $script:heartbeatIdentity = $state.scheduler
        if ($null -ne $IdleSnapshot) { return $idleInvalidated }
    } finally {
        Exit-FactoryMutex -Mutex $mutex
    }
}

function Set-SchedulerActivity {
    param(
        [ValidateSet("idle", "reconciling", "integrating", "launching", "opening-pr")][string]$Activity,
        [string]$TaskId = "",
        [string]$TaskTitle = "",
        [string]$Since = ""
    )

    $now = Get-FactoryUtcTimestamp
    $values = @{
        status = if ($Activity -eq "idle") { "running" } else { "busy" }
        activity = $Activity
        activityTaskId = if ($TaskId) { $TaskId } else { $null }
        activityTaskTitle = if ($TaskTitle) { $TaskTitle } else { $null }
        activitySince = if ($Activity -eq "idle") { $null } elseif ($Since) { $Since } else { $now }
        activityHeartbeatAt = if ($Activity -eq "idle") { $null } else { $now }
        heartbeatAt = $now
    }
    Update-SchedulerState -Values $values -TimeoutMilliseconds 1000
}

function Touch-SchedulerHeartbeat {
    param([int]$TimeoutMilliseconds = 30000)

    if (([DateTime]::UtcNow - $script:lastHeartbeatWriteUtc).TotalSeconds -lt 1) { return }
    if ($null -eq $script:heartbeatIdentity) { $script:heartbeatIdentity = Get-SchedulerState }
    $values = [ordered]@{ heartbeatAt = Get-FactoryUtcTimestamp }
    foreach ($name in @("pid", "processStartTimeUtc", "activity", "activitySince")) {
        $values[$name] = Get-CliSafeProperty -InputObject $script:heartbeatIdentity -Name $name
    }
    Write-FactoryJsonAtomic -Path $heartbeatPath -Value $values
    $script:lastHeartbeatWriteUtc = [DateTime]::UtcNow
}

function Write-SchedulerLoopErrorSafe {
    param(
        [Parameter(Mandatory = $true)][string]$ErrorText,
        [Parameter(Mandatory = $true)][string]$Operation,
        [int]$FailureCount = 0
    )

    try {
        Write-SchedulerLog -Stream stderr -Event "loop-error" -Values @{
            pid = $PID
            error = $ErrorText
            failureCount = $FailureCount
            operation = $Operation
            transient = $true
        }
    } catch {
        # State-lock contention must not become fatal merely because its
        # diagnostic log is temporarily unavailable too.
        try { [Console]::Error.WriteLine("Scheduler $Operation bookkeeping failed: $ErrorText") } catch {}
    }
}

function Update-SchedulerLoopStateSafe {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Values,
        [Parameter(Mandatory = $true)][string]$Operation,
        [int]$FailureCount = 0
    )

    try {
        # This timeout is intentionally short. Scheduler telemetry is
        # disposable bookkeeping; the next loop can refresh it, and waiting
        # for the general 30-second state timeout would stall queue progress.
        Update-SchedulerState -Values $Values -TimeoutMilliseconds 1000
        return $true
    } catch {
        Write-SchedulerLoopErrorSafe `
            -ErrorText "Scheduler bookkeeping '$Operation' was skipped: $($_.Exception.Message)" `
            -Operation $Operation `
            -FailureCount $FailureCount
        return $false
    }
}

function Touch-SchedulerLoopHeartbeatSafe {
    param([int]$FailureCount = 0)

    try {
        Touch-SchedulerHeartbeat -TimeoutMilliseconds 1000
        return $true
    } catch {
        Write-SchedulerLoopErrorSafe `
            -ErrorText "Scheduler bookkeeping 'heartbeat' was skipped: $($_.Exception.Message)" `
            -Operation "heartbeat" `
            -FailureCount $FailureCount
        return $false
    }
}

function Get-SchedulerStatusResult {
    $state = Read-FactoryStateJson -Path ([string]$context.statePath) -WaitIfBusy:$waitForCommandState
    $scheduler = if ($null -ne $state.PSObject.Properties["scheduler"]) { Merge-SchedulerHeartbeat -Scheduler $state.scheduler } else { $null }
    $processRunning = Test-SchedulerProcess -Scheduler $scheduler
    $ownershipHeld = Test-SchedulerOwnershipHeld
    $running = $processRunning -or $ownershipHeld
    $savedStatus = [string](Get-CliSafeProperty -InputObject $scheduler -Name "status" -Default "stopped")
    $activity = [string](Get-CliSafeProperty -InputObject $scheduler -Name "activity" -Default "idle")
    $stopPending = $running -and (Test-Path -LiteralPath $stopPath -PathType Leaf)
    $operationalStatus = if ($stopPending) {
        "stopping"
    } elseif ($running -and $activity -ne "idle") {
        "busy"
    } elseif ($running -and $savedStatus -eq "failed") {
        "failed"
    } elseif ($running) {
        "running"
    } elseif ($savedStatus -eq "failed") {
        "failed"
    } else {
        "stopped"
    }
    $runnableTaskCount = @($state.tasks | Where-Object { [string]$_.status -in @("queued", "approved", "pr-checks") -or (Test-FactoryPendingReview $_) }).Count
    $actionRequired = $runnableTaskCount -gt 0 -and ([bool]$state.paused -or -not $running)
    $problem = if ($runnableTaskCount -gt 0 -and [bool]$state.paused) {
        "Factory is paused with $runnableTaskCount runnable task(s); the scheduler will not launch or publish them. Run 'factory resume'."
    } elseif ($runnableTaskCount -gt 0 -and -not $running) {
        "Scheduler is $operationalStatus with $runnableTaskCount runnable task(s); run 'factory resume' or inspect the scheduler error log."
    } else { $null }
    return [ordered]@{
        projectKey = [string]$context.projectKey
        repository = [string]$context.repositoryRoot
        enabled = [bool]$schedulerConfig.enabled
        running = $running
        status = $operationalStatus
        active = [bool]$state.active
        paused = [bool]$state.paused
        runnableTaskCount = $runnableTaskCount
        actionRequired = $actionRequired
        problem = $problem
        recommendedAction = if ($actionRequired) { "factory resume" } else { $null }
        pid = if ($running) { [int]$scheduler.pid } else { $null }
        intervalSeconds = if ($running -and [int](Get-CliSafeProperty -InputObject $scheduler -Name "intervalSeconds" -Default 0) -gt 0) {
            [int]$scheduler.intervalSeconds
        } else { $IntervalSeconds }
        startedAt = Get-CliSafeProperty -InputObject $scheduler -Name "startedAt"
        heartbeatAt = Get-CliSafeProperty -InputObject $scheduler -Name "heartbeatAt"
        lastTickAt = Get-CliSafeProperty -InputObject $scheduler -Name "lastTickAt"
        lastTransitionAt = Get-CliSafeProperty -InputObject $scheduler -Name "lastTransitionAt"
        lastError = Get-CliSafeProperty -InputObject $scheduler -Name "lastError"
        lastFailureAt = Get-CliSafeProperty -InputObject $scheduler -Name "lastFailureAt"
        failureCount = [int](Get-CliSafeProperty -InputObject $scheduler -Name "failureCount" -Default 0)
        activity = $activity
        activityTaskId = Get-CliSafeProperty -InputObject $scheduler -Name "activityTaskId"
        activityTaskTitle = Get-CliSafeProperty -InputObject $scheduler -Name "activityTaskTitle"
        activitySince = Get-CliSafeProperty -InputObject $scheduler -Name "activitySince"
        activityHeartbeatAt = Get-CliSafeProperty -InputObject $scheduler -Name "activityHeartbeatAt"
        lastExitReason = Get-CliSafeProperty -InputObject $scheduler -Name "lastExitReason"
        ownershipHeld = $ownershipHeld
        stdoutPath = $stdoutPath
        stderrPath = $stderrPath
        wakePath = $wakePath
    }
}

function Invoke-SchedulerChildJson {
    param([string]$ScriptName, [string[]]$Arguments)

    if ($ScriptName -eq "integrate-task.ps1") {
        $testDelay = 0
        if ([int]::TryParse([string]$env:CLAUDE_FACTORY_TEST_SCHEDULER_BUSY_MILLISECONDS, [ref]$testDelay) -and $testDelay -gt 0) {
            $delayDeadline = [DateTime]::UtcNow.AddMilliseconds($testDelay)
            while ([DateTime]::UtcNow -lt $delayDeadline) {
                if (Test-Path -LiteralPath $stopPath) {
                    throw "Scheduler stop requested during synthetic busy delay."
                }
                Touch-SchedulerHeartbeat
                Start-Sleep -Milliseconds ([Math]::Min(250, [Math]::Max(1, [int]($delayDeadline - [DateTime]::UtcNow).TotalMilliseconds)))
            }
        }
    }
    $childRoot = Join-Path ([string]$context.projectData) "scheduler-children"
    New-Item -ItemType Directory -Path $childRoot -Force | Out-Null
    $childId = [Guid]::NewGuid().ToString("N")
    $requestPath = Join-Path $childRoot "$childId.request.json"
    $resultPath = Join-Path $childRoot "$childId.result.json"
    $stdoutPath = Join-Path $childRoot "$childId.stdout.log"
    $stderrPath = Join-Path $childRoot "$childId.stderr.log"
    Write-FactoryJsonAtomic -Path $requestPath -Value ([ordered]@{
        version = 1
        scriptPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $ScriptName))
        arguments = @($Arguments | ForEach-Object { [string]$_ })
        workingDirectory = [string]$context.repositoryRoot
        resultPath = $resultPath
        stdoutPath = $stdoutPath
        stderrPath = $stderrPath
        createdAt = Get-FactoryUtcTimestamp
    })
    $childArguments = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", (Join-Path $PSScriptRoot "scheduler-child-runner.ps1"),
        "-RequestPath", $requestPath
    )
    $resolvedPowerShell = Get-Command pwsh -ErrorAction Stop
    $powerShellExecutable = if ([string]$resolvedPowerShell.Source) { [string]$resolvedPowerShell.Source } else { [string]$resolvedPowerShell.Path }
    $childArgumentLine = (@($childArguments | ForEach-Object { ConvertTo-FactoryWindowsArgument -Value ([string]$_) }) -join " ")

    if (-not ("ClaudeFactory.DetachedProcessLauncher" -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace ClaudeFactory
{
    public static class DetachedProcessLauncher
    {
        private const uint CREATE_NO_WINDOW = 0x08000000;

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct STARTUPINFO
        {
            public int cb;
            public string lpReserved;
            public string lpDesktop;
            public string lpTitle;
            public int dwX;
            public int dwY;
            public int dwXSize;
            public int dwYSize;
            public int dwXCountChars;
            public int dwYCountChars;
            public int dwFillAttribute;
            public int dwFlags;
            public short wShowWindow;
            public short cbReserved2;
            public IntPtr lpReserved2;
            public IntPtr hStdInput;
            public IntPtr hStdOutput;
            public IntPtr hStdError;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_INFORMATION
        {
            public IntPtr hProcess;
            public IntPtr hThread;
            public int dwProcessId;
            public int dwThreadId;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CreateProcess(
            string lpApplicationName,
            StringBuilder lpCommandLine,
            IntPtr lpProcessAttributes,
            IntPtr lpThreadAttributes,
            bool bInheritHandles,
            uint dwCreationFlags,
            IntPtr lpEnvironment,
            string lpCurrentDirectory,
            ref STARTUPINFO lpStartupInfo,
            out PROCESS_INFORMATION lpProcessInformation);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);

        public static int Start(string applicationName, string arguments, string currentDirectory)
        {
            if (applicationName.IndexOf('\"') >= 0)
                throw new ArgumentException("Executable path contains an invalid quote.", "applicationName");

            var commandLine = new StringBuilder();
            commandLine.Append('\"').Append(applicationName).Append('\"');
            if (!String.IsNullOrWhiteSpace(arguments))
                commandLine.Append(' ').Append(arguments);

            var startup = new STARTUPINFO();
            startup.cb = Marshal.SizeOf(typeof(STARTUPINFO));
            PROCESS_INFORMATION process;
            if (!CreateProcess(
                applicationName,
                commandLine,
                IntPtr.Zero,
                IntPtr.Zero,
                false,
                CREATE_NO_WINDOW,
                IntPtr.Zero,
                currentDirectory,
                ref startup,
                out process))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }

            try { return process.dwProcessId; }
            finally
            {
                if (process.hThread != IntPtr.Zero) CloseHandle(process.hThread);
                if (process.hProcess != IntPtr.Zero) CloseHandle(process.hProcess);
            }
        }
    }
}
'@
    }
    $runnerProcessId = [ClaudeFactory.DetachedProcessLauncher]::Start(
        $powerShellExecutable,
        $childArgumentLine,
        [string]$context.repositoryRoot
    )
    try {
        while (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
            Start-Sleep -Milliseconds 100
            Touch-SchedulerHeartbeat
            try {
                $runnerAlive = $null -ne (Get-Process -Id $runnerProcessId -ErrorAction Stop)
            } catch {
                $runnerAlive = $false
            }
            if (-not $runnerAlive -and -not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
                Start-Sleep -Milliseconds 100
                if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
                    throw "Scheduler child runner for '$ScriptName' exited without an atomic result file."
                }
            }
        }
        if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
            throw "Scheduler child runner for '$ScriptName' exited without an atomic result file."
        }
        $result = Read-FactoryJson -Path $resultPath
        $stdout = ([string](Get-CliSafeProperty -InputObject $result -Name "stdout" -Default "")).Trim()
        $stderr = ([string](Get-CliSafeProperty -InputObject $result -Name "stderr" -Default "")).Trim()
        $childExitCode = [int](Get-CliSafeProperty -InputObject $result -Name "exitCode" -Default 1)
        if ($childExitCode -ne 0) {
            $detailParts = @($stdout, $stderr) | Where-Object { $_ } | ForEach-Object { [string]$_ }
            $detail = Remove-FactoryAnsiSequences -Value ($detailParts -join [Environment]::NewLine)
            $detail = (Get-FactoryBoundedTextTail -Value $detail -MaximumLength 8192).Trim()
            throw "$ScriptName exited with code $childExitCode`: $detail"
        }
        if (-not $stdout) { return $null }
        return ($stdout | ConvertFrom-Json -DateKind String)
    } finally {
        foreach ($path in @($requestPath, $resultPath, $stdoutPath, $stderrPath)) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }
}

function Update-SchedulerGoogleBranches {
    param($Context, $Config, $State)
    if (-not $State.active -or $State.paused) { return $State }
    . (Join-Path $PSScriptRoot 'google-worker-sync.ps1')
    foreach ($sync in @(Add-FactoryGoogleSyncWork $Context $Config $State)) {
        Write-SchedulerLog -Stream stdout -Event 'google-auto-sync' -Values @{
            taskId=$sync.taskId; commit=$sync.commit; base=$sync.base; target=$sync.target
        }
    }
    return Read-FactoryJson $Context.statePath
}

function Test-SchedulerPendingPermissionRecovery {
    param($Task)

    if ($Task.status -ne 'blocked') { return $false }
    $recovery = Get-CliSafeProperty $Task 'permissionPromptRecovery'
    $sessionId = Get-CliSafeProperty $recovery 'sessionId'
    $session = Get-CliSafeProperty $Task 'backgroundSession'
    return $sessionId -and (Get-CliSafeProperty $recovery 'state') -eq 'pending' -and
        $sessionId -eq (Get-CliSafeProperty $session 'id') -and (Get-CliSafeProperty $session 'runtime' 'claude') -eq 'claude'
}

function Save-SchedulerPermissionRecoveryFailure {
    param($PromptTask, [string]$Failure, [int]$TimeoutMilliseconds)

    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey -TimeoutMilliseconds $TimeoutMilliseconds
    try {
        # The child may have committed the retry before its response was lost,
        # or the operator may have intervened while it was running.
        $state = Read-FactoryJson $context.statePath
        $task = $state.tasks | Where-Object { $_.id -eq $PromptTask.id } | Select-Object -First 1
        if (-not $state.active -or $state.paused -or -not $task -or
            -not (Test-SchedulerPendingPermissionRecovery $task)) { return }
        $recovery = $task.permissionPromptRecovery
        $expected = $PromptTask.permissionPromptRecovery
        if ($recovery.sessionId -ne $expected.sessionId -or
            (Get-CliSafeProperty $task 'attempts') -ne (Get-CliSafeProperty $PromptTask 'attempts') -or
            (Get-CliSafeProperty $recovery 'detectedAt') -ne (Get-CliSafeProperty $expected 'detectedAt')) { return }

        # One delayed retry of the failed claim, separate from the single
        # successful relaunch allowed by task-action.
        $now = [DateTime]::UtcNow
        $tool = Get-CliSafeProperty $recovery 'pendingTool' 'unknown tool'
        Set-FactoryProperty $recovery 'lastError' (Get-FactoryBoundedAttentionReason $Failure)
        if (Get-CliSafeProperty $recovery 'retryAfter') {
            Set-FactoryProperty $recovery 'state' 'exhausted'
            Set-FactoryProperty $recovery 'retryAfter' $null
            $detail = Get-FactoryBoundedTextTail $Failure -MaximumLength 512 -OmissionMarker '...'
            $reason = "Automatic permission recovery for '$tool' failed twice. Operator inspection is required. $detail"
        } else {
            $delay = [Math]::Min($maximumBackoffSeconds, [Math]::Max(60, 2 * $IntervalSeconds))
            Set-FactoryProperty $recovery 'retryAfter' $now.AddSeconds($delay).ToString('o')
            $reason = "Automatic permission recovery for '$tool' failed. The scheduler will retry after $($recovery.retryAfter)."
        }
        Set-FactoryProperty $task 'error' $reason
        Set-FactoryProperty $task 'holdReason' $reason
        Set-FactoryProperty $task 'updatedAt' $now.ToString('o')
        Set-FactoryProperty $state 'updatedAt' $now.ToString('o')
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
}

function Open-SchedulerTaskPr {
    param($Task, $Opened, $Errors)

    try {
        if ($Action -eq 'run') {
            Set-SchedulerActivity -Activity opening-pr -TaskId ([string]$Task.id) `
                -TaskTitle ([string](Get-CliSafeProperty $Task 'title' 'Untitled task'))
        }
        $result = Invoke-SchedulerChildJson -ScriptName 'open-task-pr.ps1' -Arguments @(
            '-Repository', [string]$context.repositoryRoot, '-TaskId', [string]$Task.id, '-Automatic', '1'
        )
        if ($result -and [string]$result.status -ne 'deferred') { $Opened.Add($result) }
    } catch { $Errors.Add("PR opening for $($Task.id): $($_.Exception.Message)") }
    # The end of the tick also resets the activity, so a busy state lock is harmless.
    if ($Action -eq 'run') { try { Set-SchedulerActivity -Activity idle } catch { } }
}

function Invoke-SchedulerTick {
    Initialize-SchedulerLogs
    $tickStartedAt = Get-FactoryUtcTimestamp
    # The resident scheduler can retry quickly without blocking its heartbeat.
    $stateLockTimeoutMilliseconds = if ($Action -eq "run") { 1000 } else { 30000 }
    $tickMutex = New-Object Threading.Mutex($false, "Local\ClaudeFactoryTick-$safeProjectKey")
    $ownsTick = $false
    try {
        try {
            $ownsTick = $tickMutex.WaitOne(0)
        } catch [Threading.AbandonedMutexException] {
            $ownsTick = $true
        }
        if (-not $ownsTick) {
            $skippedResult = [ordered]@{ skipped = $true; reason = "another tick is running"; launched = @(); errors = @() }
            Write-SchedulerLog -Stream stdout -Event "tick-skipped" -Values @{ reason = "another tick is running" }
            return $skippedResult
        }

        if ([string]$env:CLAUDE_FACTORY_TEST_SCHEDULER_THROW_ONCE_MARKER -and (Test-Path -LiteralPath ([string]$env:CLAUDE_FACTORY_TEST_SCHEDULER_THROW_ONCE_MARKER))) {
            Remove-Item -LiteralPath ([string]$env:CLAUDE_FACTORY_TEST_SCHEDULER_THROW_ONCE_MARKER) -Force
            throw "Synthetic one-shot scheduler loop failure."
        }
        if ($env:CLAUDE_FACTORY_TEST_SCHEDULER_THROW_ON_TICK -eq "1") {
            throw "Synthetic scheduler loop failure."
        }
        $state = Read-FactoryJson -Path ([string]$context.statePath)
        $tickConfig = Read-FactoryJson -Path ([string]$context.configPath)
        $googleBridge = (Get-FactoryRuntimeSelection $tickConfig).orchestrator -eq 'google' -and
            [bool]$tickConfig.orchestrator.attentionBridge
        $needsReconcile = ($Action -eq 'run' -and ([DateTime]::UtcNow - $script:lastReconcileUtc).TotalMinutes -ge 5) -or
            @($state.tasks | Where-Object {
                [string]$_.status -in @('starting', 'planning') -or
                ((Test-FactoryPendingReview $_) -and -not (Test-FactoryReviewWorkerClosed $_)) -or
                ($googleBridge -and $_.status -eq 'awaiting-review' -and
                    (Get-CliSafeProperty $_.backgroundSession 'state') -eq 'working') -or
                (Test-FactoryTaskHasActiveSession -Task $_) -or (Test-SchedulerPendingPermissionRecovery $_)
            }).Count -gt 0
        $reconcile = [pscustomobject]@{ changed = 0 }
        if ($needsReconcile) {
            if ($Action -eq "run") { Set-SchedulerActivity -Activity reconciling -Since $tickStartedAt }
            $reconcile = Invoke-SchedulerChildJson -ScriptName "reconcile-worker-sessions.ps1" -Arguments @(
                "-Repository", [string]$context.repositoryRoot,
                "-ClaudeCommand", $ClaudeCommand
            )
            $script:lastReconcileUtc = [DateTime]::UtcNow
        }
        $launched = New-Object Collections.Generic.List[object]
        $integrated = New-Object Collections.Generic.List[object]
        $errors = New-Object Collections.Generic.List[string]

        $state = Read-FactoryJson -Path ([string]$context.statePath)
        $asanaConfig = Read-FactoryJson -Path ([string]$context.configPath)
        if ([bool]$state.active -and -not [bool]$state.paused) {
            foreach ($promptTask in @($state.tasks | Where-Object { Test-SchedulerPendingPermissionRecovery $_ })) {
                $retryAfter = ConvertFrom-FactoryRoundtripTimestamp (Get-CliSafeProperty $promptTask.permissionPromptRecovery 'retryAfter')
                if ($retryAfter.success -and $retryAfter.value -gt [DateTime]::UtcNow) { continue }
                try {
                    $null = Invoke-SchedulerChildJson -ScriptName 'task-action.ps1' -Arguments @(
                        '-Repository', [string]$context.repositoryRoot,
                        '-TaskId', [string]$promptTask.id,
                        '-Action', 'retry', '-AutomaticPermissionRecovery', '1',
                        '-ClaudeCommand', $ClaudeCommand
                    )
                } catch {
                    Save-SchedulerPermissionRecoveryFailure $promptTask $_.Exception.Message $stateLockTimeoutMilliseconds
                }
            }
            $state = Read-FactoryJson -Path ([string]$context.statePath)
        }
        try { Sync-FactoryDisabledAsanaReports -Context $context -State $state -Config $asanaConfig }
        catch { $errors.Add("Asana production reports: $($_.Exception.Message)") }
        # Ends the pickup period once pickup is seen off, paused or not, so a
        # re-enable does not take the tickets created in between. One write.
        try { $null = Close-FactoryAutopilotPeriod -Context $context -Config $asanaConfig -State $state }
        catch { $errors.Add("Autopilot period: $($_.Exception.Message)") }
        if (-not [bool]$state.paused) {
            try {
                Sync-FactoryRockTaskEvents -Context $context -Config $asanaConfig -State $state
                Start-FactoryRockService -Context $context -Config $asanaConfig
            } catch { $errors.Add("Direct ROCK: $($_.Exception.Message)") }
            if (Test-SchedulerAutopilotPollDue -Config $asanaConfig -State $state) { try {
                $asanaPoll = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments @(
                    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'asana-poller.ps1'),
                    '-Repository', [string]$context.repositoryRoot
                ) -TimeoutSeconds 120
                if ([int]$asanaPoll.exitCode -ne 0) { throw [string]$asanaPoll.output }
                if ([string]$asanaPoll.stdout -match 'Picked up:') {
                    Write-SchedulerLog -Stream stdout -Event 'asana-poll' -Values @{ result = [string]$asanaPoll.stdout }
                }
            } catch {
                $errors.Add("Asana poll failed: $($_.Exception.Message)")
            } }
            $state = Read-FactoryJson -Path ([string]$context.statePath)
            if (@($state.tasks | Where-Object {
                [bool](Get-CliSafeProperty -InputObject $_ -Name 'asanaMode' -Default $false) -and (
                    ($null -ne (Get-CliSafeProperty -InputObject $_ -Name 'asanaQuestion') -and [string]$_.status -in @('blocked', 'held', 'awaiting-input')) -or
                    ([string]$_.status -in @('done', 'failed') -and [string](Get-CliSafeProperty -InputObject $_ -Name 'asanaSyncedState' -Default '') -ne [string]$_.status)
                )
            }).Count -gt 0) { try {
                $asanaSync = Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments @(
                    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'asana-sync.ps1'),
                    '-Repository', [string]$context.repositoryRoot
                ) -TimeoutSeconds 120
                if ([int]$asanaSync.exitCode -ne 0) { throw [string]$asanaSync.output }
                if ([string]$asanaSync.stdout) {
                    Write-SchedulerLog -Stream stdout -Event 'asana-sync' -Values @{ result = [string]$asanaSync.stdout }
                }
            } catch {
                $errors.Add("Asana sync failed: $($_.Exception.Message)")
            } }
            $state = Read-FactoryJson -Path ([string]$context.statePath)
        }
        # A second GO may already be queued when the first publication moves
        # development. Revoke stale approvals before entering the merge lane.
        $autoSync = Get-FactoryNestedValue (Get-FactoryNestedValue $tickConfig 'googleWorker') 'autoSyncStaleBranches'
        if ($autoSync -is [bool] -and $autoSync) { $state = Update-SchedulerGoogleBranches $context $tickConfig $state }
        # A failed inline PR claim may outlive the work that kept Factory active.
        if (-not [bool]$state.paused) {
            $prReviews = @($state.tasks | Where-Object {
                $pr = Get-CliSafeProperty $_ 'pr'
                $prStatus = [string](Get-CliSafeProperty $pr 'status')
                $prCommit = [string](Get-CliSafeProperty $pr 'commit')
                (Get-FactoryPublicationMode -Config $null -Task $_) -in @('pr','pr-only') -and
                [string]$_.status -eq 'awaiting-review' -and
                (Test-FactoryTaskHasCurrentApprovedReview -Task $_) -and
                -not (Test-FactoryTaskHasActiveSession -Task $_) -and
                ($prStatus -ne 'open' -or $prCommit -cne [string]$_.commit) -and
                ([bool]$state.active -or ($prStatus -eq 'opening' -and $prCommit -ceq [string]$_.commit -and
                    [bool](Get-CliSafeProperty $pr 'error')))
            } | Sort-Object createdAt, id)
            foreach ($prTask in $prReviews) { Open-SchedulerTaskPr $prTask $integrated $errors }
            $state = Read-FactoryJson -Path ([string]$context.statePath)
        }
        if (-not [bool]$state.paused) {
            foreach ($handoff in @($state.tasks | Where-Object { $_.status -eq 'pr-checks' -and (Get-FactoryPublicationMode $null $_) -eq 'pr-only' })) {
                if ($Action -eq 'run') {
                    $lastCheck = ConvertFrom-FactoryRoundtripTimestamp -Value (Get-CliSafeProperty (Get-CliSafeProperty $handoff.pr 'checks') 'observedAt')
                    if ($lastCheck.success -and $lastCheck.value.AddSeconds(60) -gt [DateTime]::UtcNow) { continue }
                }
                try {
                    $null = Invoke-SchedulerChildJson -ScriptName 'integrate-pr-task.ps1' -Arguments @(
                        '-Repository', [string]$context.repositoryRoot, '-TaskId', [string]$handoff.id, '-PrAction', 'observe'
                    )
                } catch { $errors.Add("PR checks for $($handoff.id): $($_.Exception.Message)") }
            }
        }
        if ([bool]$state.active -and -not [bool]$state.paused) {
            $approved = @($state.tasks | Where-Object {
                [string]$_.status -eq 'approved' -or
                ((Get-FactoryPublicationMode -Config $null -Task $_) -eq 'pr' -and
                    ([string]$_.status -in @('integrating', 'production') -or
                     ([string]$_.status -eq 'blocked' -and
                      [string](Get-CliSafeProperty (Get-CliSafeProperty $_ 'production') 'status') -eq 'pr-open')))
            } | Sort-Object createdAt, id)
            $mergeSlotAvailable = $true
            foreach ($approvedTask in $approved) {
                $prMode = (Get-FactoryPublicationMode -Config $null -Task $approvedTask) -eq 'pr'
                if (-not $prMode -and -not $mergeSlotAvailable) { continue }
                if ($Action -eq "run") {
                    Set-SchedulerActivity `
                        -Activity integrating `
                        -TaskId ([string]$approvedTask.id) `
                        -TaskTitle ([string](Get-CliSafeProperty -InputObject $approvedTask -Name "title" -Default "Untitled task"))
                }
                try {
                    $pipelineScript = if ($prMode) { 'integrate-pr-task.ps1' } else { 'integrate-task.ps1' }
                    $arguments = @(
                        "-Repository", [string]$context.repositoryRoot,
                        "-TaskId", [string]$approvedTask.id,
                        "-ClaudeCommand", $ClaudeCommand
                    )
                    if ($prMode) {
                        $pipeline = Invoke-SchedulerChildJson -ScriptName $pipelineScript -Arguments ($arguments + @('-PrAction', 'observe'))
                        if ([string]$pipeline.status -eq 'pr-ready' -and $mergeSlotAvailable) {
                            $mergeSlotAvailable = $false
                            $pipeline = Invoke-SchedulerChildJson -ScriptName $pipelineScript -Arguments $arguments
                        }
                    } else {
                        $pipeline = Invoke-SchedulerChildJson -ScriptName $pipelineScript -Arguments $arguments
                        if ([string]$pipeline.status -ne 'merge-gate') { $mergeSlotAvailable = $false }
                    }
                    if ([string]$pipeline.status -eq 'merge-gate') { continue }
                    if ([string]$pipeline.status -notin @('ci-blocked', 'source-unpublished', 'pr-waiting', 'pr-ready', 'pr-blocked')) { $integrated.Add($pipeline) }
                    if (-not $prMode) { break }
                } catch {
                    $errors.Add($_.Exception.Message)
                    if (-not $prMode) { break }
                }
            }
        }

        while ($true) {
            $state = Read-FactoryJson -Path ([string]$context.statePath)
            $configNow = Read-FactoryJson -Path ([string]$context.configPath)
            if (-not [bool]$state.active -or [bool]$state.paused) { break }
            $activeWorkers = Get-FactoryLaunchedWorkerCount -State $state
            $capacity = (Get-FactoryCodingConcurrency -Config $configNow) - $activeWorkers
            if ($capacity -le 0) { break }
            $queued = @($state.tasks | Where-Object { [string]$_.status -eq "queued" } | Sort-Object createdAt, id)
            if ($queued.Count -eq 0) { break }
            $eligible = @($queued | Where-Object { (Test-FactoryRockTaskLaunchPrerequisites $context $configNow $_).ready })
            if ($eligible.Count -eq 0) { break }
            $task = $eligible[0]
            if ($Action -eq "run") {
                Set-SchedulerActivity `
                    -Activity launching `
                    -TaskId ([string]$task.id) `
                    -TaskTitle ([string](Get-CliSafeProperty -InputObject $task -Name "title" -Default "Untitled task"))
            }
            try {
                $launch = Invoke-SchedulerChildJson -ScriptName "start-worker-session.ps1" -Arguments @(
                    "-Repository", [string]$context.repositoryRoot,
                    "-TaskId", [string]$task.id,
                    "-Mode", [string]$task.startMode,
                    "-ClaudeCommand", $ClaudeCommand
                )
                if (-not [bool](Get-CliSafeProperty $launch 'deferred' $false)) { $launched.Add($launch) }
            } catch {
                $errors.Add($_.Exception.Message)
                break
            }
        }

        $state = Read-FactoryJson -Path ([string]$context.statePath)
        # Integration or a launch fetch can also move the base in this tick.
        # Queue before review and idle detection, even when no work remains.
        if ($autoSync -is [bool] -and $autoSync) { $state = Update-SchedulerGoogleBranches $context $tickConfig $state }
        # A separate, opt-in reviewer owns this step regardless of the
        # orchestrator/worker runtimes. Process one commit per scheduler tick.
        $reviewPending = $false
        if ($state.active -and -not $state.paused) {
            $reviewQueue = @($state.tasks | Where-Object { Test-FactoryPendingReview $_ })
            $reviewPending = $reviewQueue.Count -gt 0
            $candidate = $reviewQueue | Where-Object { Test-FactoryReviewWorkerClosed $_ } | Select-Object -First 1
            if ($null -ne $candidate) {
                try {
                    $decision = Invoke-SchedulerChildJson -ScriptName 'run-review.ps1' -Arguments @(
                        '-Repository', [string]$context.repositoryRoot, '-TaskId', [string]$candidate.id,
                        '-ClaudeCommand', $ClaudeCommand, '-Automatic', '1', '-DeferPr', '1'
                    )
                    Write-SchedulerLog -Stream stdout -Event 'independent-review' -Values @{
                        taskId = $candidate.id; commit = $candidate.commit; verdict = $decision.verdict
                        runtime = $candidate.reviewer.runtime; model = $candidate.reviewer.model
                    }
                } catch { $errors.Add("Independent review for $($candidate.id): $($_.Exception.Message)") }
                $state = Read-FactoryJson -Path ([string]$context.statePath)
                $reviewed = $state.tasks | Where-Object id -eq $candidate.id | Select-Object -First 1
                if ($reviewed -and -not $state.paused -and [string]$reviewed.status -eq 'awaiting-review' -and
                    (Get-FactoryPublicationMode -Config $null -Task $reviewed) -in @('pr','pr-only') -and
                    (Test-FactoryTaskHasCurrentApprovedReview -Task $reviewed)) {
                    Open-SchedulerTaskPr $reviewed $integrated $errors
                    $state = Read-FactoryJson -Path ([string]$context.statePath)
                }
            }
        }
        $nextAsanaPoll = Get-SchedulerAutopilotNextPollAt -Config $asanaConfig -State $state
        $nextAsanaPollAt = if ($null -ne $nextAsanaPoll) { $nextAsanaPoll.ToString('o') } else { $null }
        $activeWorkers = Get-FactoryLaunchedWorkerCount -State $state
        $queuedCount = @($state.tasks | Where-Object { [string]$_.status -eq "queued" }).Count
        $approvedCount = @($state.tasks | Where-Object { [string]$_.status -in @("approved", "integrating", "production") }).Count
        $handoffCount = @($state.tasks | Where-Object status -eq 'pr-checks').Count
        $runnableCount = $activeWorkers + $queuedCount + $approvedCount + $handoffCount
        $permissionPending = $state.active -and -not $state.paused -and
            @($state.tasks | Where-Object { Test-SchedulerPendingPermissionRecovery $_ }).Count -gt 0
        if ($permissionPending) { $runnableCount++ }
        if ($reviewPending) { $runnableCount++ }
        # Publication or a worker result may have completed during this tick.
        try { Sync-FactoryRockTaskEvents -Context $context -Config $asanaConfig -State $state }
        catch { $errors.Add("Direct ROCK event capture: $($_.Exception.Message)") }
        # Questions of a task that is done, rejected or removed leave the operator inbox.
        try { $null = Close-FactoryQuestionRecordsForState -Context $context -LockTimeoutMilliseconds $stateLockTimeoutMilliseconds }
        catch { $errors.Add("Question records: $($_.Exception.Message)") }
        # Preserve an active factory until Google has handled its last event.
        # A retry needs an active queue even when the last worker just exited.
        $googlePending = $false
        if ($googleBridge -and -not $state.paused -and $state.active -and $runnableCount -eq 0) {
            try {
                $scan = Sync-FactoryAttentionState -Context $context -State $state -Config $asanaConfig
                $googlePending = [long]$scan.revision -gt [long]$scan.orchestratorAcknowledgedRevision
            } catch {
                $googlePending = $true
                $errors.Add('Google attention scan failed.')
            }
            if ($googlePending) { $runnableCount++ }
        }
        # A pending ROCK exchange is unfinished work. Keep an already-active
        # factory active; never reactivate an inactive factory or clear pause.
        if ([bool]$state.active -and $runnableCount -eq 0) {
            if (@($state.tasks | Where-Object { $null -ne (Get-FactoryPendingSourceCompletion $_ $asanaConfig) -or $null -ne (Get-FactoryPendingProductionReport $_ $asanaConfig) }).Count) { $runnableCount++ }
            try { if (Test-FactoryRockHasPendingWork -Config $asanaConfig) { $runnableCount++ } }
            catch { $runnableCount++; $errors.Add("Direct ROCK pending-work check: $($_.Exception.Message)") }
        }
        $idleSnapshot = $null
        $rockIdleTicks = 0
        if ($runnableCount -eq 0 -and [bool]$state.active -and -not [bool]$state.paused) {
            # A ROCK event may be written just after this tick's capture and
            # pending-work check. Give direct ROCK one more tick to publish it.
            $directRockEnabled = $false
            try { $directRockEnabled = $null -ne (Get-FactoryRockConfiguration -Config $asanaConfig) }
            catch { $runnableCount++; $errors.Add("Direct ROCK idle check: $($_.Exception.Message)") }
            if ($runnableCount -eq 0) {
                if ($directRockEnabled) {
                    $rockIdleTicks = [int](Get-CliSafeProperty -InputObject $state.scheduler -Name "rockIdleTicks" -Default 0) + 1
                }
                if (-not $directRockEnabled -or $rockIdleTicks -ge 2) {
                    $idleSnapshot = $state
                    $rockIdleTicks = 0
                }
            }
        }
        $now = Get-FactoryUtcTimestamp
        $tickError = if ($errors.Count -gt 0) { @($errors.ToArray()) -join "; " } else { $null }
        $savedScheduler = Get-SchedulerState
        $previousFailures = [int](Get-CliSafeProperty -InputObject $savedScheduler -Name "failureCount" -Default 0)
        $schedulerOwned = (Test-SchedulerOwnershipHeld) -or (Test-SchedulerProcess -Scheduler $savedScheduler)
        $schedulerValues = @{
            mode = "native"
            lastTickAt = $now
            heartbeatAt = $now
            activity = "idle"
            activityTaskId = $null
            activityTaskTitle = $null
            activitySince = $null
            activityHeartbeatAt = $null
            status = if ($tickError) { "failed" } elseif ($schedulerOwned) { "running" } else { "stopped" }
            lastError = $tickError
            failureCount = if ($tickError) { $previousFailures + 1 } else { 0 }
            rockIdleTicks = $rockIdleTicks
        }
        if ($tickError) { $schedulerValues.lastFailureAt = $now }
        if ($launched.Count -gt 0 -or $integrated.Count -gt 0 -or [int](Get-CliSafeProperty -InputObject $reconcile -Name "changed" -Default 0) -gt 0) {
            $schedulerValues.lastTransitionAt = $now
        }
        $idleInvalidated = [bool](Update-SchedulerState -Values $schedulerValues -IdleSnapshot $idleSnapshot -TimeoutMilliseconds $stateLockTimeoutMilliseconds)
        $attention = $null
        $attentionConfig = Read-FactoryJson -Path ([string]$context.configPath)
        $attentionSettings = Get-CliSafeProperty -InputObject $attentionConfig -Name "orchestrator"
        # Claude consumes the journal directly. Codex and Google dispatch
        # through a child, with the resident scheduler maintaining heartbeat.
        try {
            $attentionInputState = Read-FactoryJson -Path ([string]$context.statePath)
            $attentionState = Sync-FactoryAttentionState -Context $context -State $attentionInputState -Config $attentionConfig
            if((Test-FactoryProviderAllowed $attentionConfig 'codex') -and (Get-Command Invoke-FactoryIncidentReconcile -ErrorAction SilentlyContinue)){
                $null=Invoke-FactoryIncidentReconcile (Get-FactoryIncidentRuntimeHome $context)
            }
            $attention = [ordered]@{ revision = [long]$attentionState.revision; dispatched = $false }
            $attentionRuntime = (Get-FactoryRuntimeSelection -Config $attentionConfig).orchestrator
            if ($attentionRuntime -eq 'google' -and -not $attentionInputState.paused -and
                $attentionSettings.attentionBridge -and
                [long]$attentionState.revision -gt [long]$attentionState.orchestratorAcknowledgedRevision) {
                $googlePending = $true
                $backoff = Get-CliSafeProperty $attentionState 'googleRetry'
                if ($null -eq $backoff -or [DateTime]::UtcNow -ge [DateTime]::Parse($backoff.after).ToUniversalTime()) {
                    $attention = Invoke-SchedulerChildJson -ScriptName 'orchestrator-attention.ps1' -Arguments @(
                        '-Repository', [string]$context.repositoryRoot, '-Action', 'dispatch',
                        '-ExpectedRuntime', 'google', '-ClaudeCommand', $ClaudeCommand
                    )
                }
            } elseif ($attentionRuntime -eq "codex" -and
                [bool](Get-CliSafeProperty -InputObject $attentionSettings -Name "attentionBridge" -Default $true) -and
                ([long]$attentionState.revision -gt [long]$attentionState.orchestratorAcknowledgedRevision -or
                 @(Get-FactoryIncidentReviewRetryEvents $attentionState).Count -gt 0)) {
                $attention = Invoke-SchedulerChildJson -ScriptName "orchestrator-attention.ps1" -Arguments @(
                    "-Repository", [string]$context.repositoryRoot, "-Action", "dispatch", "-ExpectedRuntime", "codex"
                )
            }
            if ($null -ne $attention -and [bool](Get-CliSafeProperty -InputObject $attention -Name "dispatched" -Default $false)) {
                Write-SchedulerLog -Stream stdout -Event "orchestrator-wake" -Values @{
                    revision = [long](Get-CliSafeProperty -InputObject $attention -Name "revision" -Default 0)
                    threadId = [string](Get-CliSafeProperty -InputObject $attention -Name "threadId" -Default "")
                    turnId = [string](Get-CliSafeProperty -InputObject $attention -Name "turnId" -Default "")
                }
            }
        } catch {
            # AI notification must never stop native reconciliation, launch, or
            # publication. The durable attention journal remains pending.
            Write-SchedulerLog -Stream stderr -Event "orchestrator-wake-error" -Values @{ error = $_.Exception.Message }
        }
        $tickResult = [ordered]@{
            skipped = $false
            reconciledTransitions = [int](Get-CliSafeProperty -InputObject $reconcile -Name "changed" -Default 0)
            launched = $launched.ToArray()
            launchedCount = $launched.Count
            integrated = $integrated.ToArray()
            integratedCount = $integrated.Count
            activeWorkers = $activeWorkers
            queued = $queuedCount
            approvedPipelineTasks = $approvedCount
            pendingPrChecks = $handoffCount
            runnableCount = $runnableCount
            nextAsanaPollAt = $nextAsanaPollAt
            attention = $attention
            googlePending = $googlePending
            reviewPending = $reviewPending
            permissionPending = $permissionPending
            idleInvalidated = $idleInvalidated
            errors = $errors.ToArray()
        }
        Write-SchedulerLog -Stream stdout -Event "tick" -Values @{
            startedAt = $tickStartedAt
            reconciledTransitions = [int](Get-CliSafeProperty -InputObject $reconcile -Name "changed" -Default 0)
            launchedTaskIds = @($launched.ToArray() | ForEach-Object { [string](Get-CliSafeProperty -InputObject $_ -Name "taskId" -Default "") } | Where-Object { $_ })
            integratedTaskIds = @($integrated.ToArray() | ForEach-Object { [string](Get-CliSafeProperty -InputObject $_ -Name "taskId" -Default "") } | Where-Object { $_ })
            activeWorkers = $activeWorkers
            queued = $queuedCount
            approvedPipelineTasks = $approvedCount
            errorCount = $errors.Count
        }
        if ($tickError) { Write-SchedulerLog -Stream stderr -Event "tick-error" -Values @{ error = $tickError } }
        return $tickResult
    } catch {
        $failure = $_.Exception.Message
        # A failed read of this ledger cannot be recorded by reopening it.
        # Let the resident loop retry just as it does for the project mutex.
        $mutexBusy = $_.Exception -is [TimeoutException] -and
            $_.Exception.Data["FactoryMutexProjectKey"] -ceq [string]$context.projectKey
        $fileBusy = $_.Exception.Data['FactoryJsonBusyPath'] -ceq [string]$context.statePath
        if ($Action -eq "run" -and ($mutexBusy -or $fileBusy)) {
            $reason = if ($fileBusy) { "factory state file is busy" } else { "factory state lock is busy" }
            Write-SchedulerLog -Stream stdout -Event "tick-skipped" -Values @{ reason = $reason; error = $failure }
            return [ordered]@{ skipped = $true; reason = $reason; launched = @(); errors = @() }
        }
        $savedScheduler = Get-SchedulerState
        $previousFailures = [int](Get-CliSafeProperty -InputObject $savedScheduler -Name "failureCount" -Default 0)
        $failureValues = @{
            status = "failed"
            heartbeatAt = Get-FactoryUtcTimestamp
            lastError = $failure
            lastFailureAt = Get-FactoryUtcTimestamp
            failureCount = $previousFailures + 1
            activity = "idle"
            activityTaskId = $null
            activityTaskTitle = $null
            activitySince = $null
            activityHeartbeatAt = $null
        }
        if ($Action -eq "run") {
            $null = Update-SchedulerLoopStateSafe -Values $failureValues -Operation "tick-failure" -FailureCount ($previousFailures + 1)
        } else {
            Update-SchedulerState -Values $failureValues
        }
        Write-SchedulerLog -Stream stdout -Event "tick" -Values @{
            startedAt = $tickStartedAt
            result = "failed"
            errorCount = 1
        }
        Write-SchedulerLog -Stream stderr -Event "tick-exception" -Values @{ startedAt = $tickStartedAt; error = $failure }
        throw
    } finally {
        if ($ownsTick) {
            try { $tickMutex.ReleaseMutex() } catch {}
        }
        $tickMutex.Dispose()
    }
}

function Start-NativeScheduler {
    if (-not [bool]$schedulerConfig.enabled) {
        throw "Native scheduler is disabled in the private project config."
    }
    $current = Get-SchedulerStatusResult
    if ([bool]$current.running) {
        if ([string]$current.status -eq "stopping") {
            $reason = "Scheduler process $([int]$current.pid) is stopping; wait for it to exit before starting a replacement."
            return [ordered]@{ started = $false; alreadyRunning = $false; stopping = $true; reason = $reason; warning = $reason; scheduler = $current }
        }
        $reason = if ([string]$current.activity -ne "idle") {
            "Scheduler is busy $([string]$current.activity) task '$([string]$current.activityTaskId)' since $([string]$current.activitySince); a second scheduler was not started."
        } else {
            "Scheduler ownership is already held; a second scheduler was not started."
        }
        $warning = if ([bool]$current.paused) {
            "Factory remains paused; the scheduler will not launch or publish tasks. Run 'factory resume'."
        } else { $null }
        return [ordered]@{ started = $false; alreadyRunning = $true; reason = $reason; warning = $warning; scheduler = $current }
    }
    Initialize-SchedulerLogs
    Remove-Item -LiteralPath $stopPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $wakePath -Force -ErrorAction SilentlyContinue
    $argumentLine = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $schedulerScriptPath,
        "-Action", "run",
        "-Repository", [string]$context.repositoryRoot,
        "-ClaudeCommand", $ClaudeCommand,
        "-RuntimeHome", [string]$context.runtimeHome,
        "-IntervalSeconds", [string]$IntervalSeconds
    ) | ForEach-Object { ConvertTo-FactoryWindowsArgument -Value ([string]$_) }
    $process = Start-Process `
        -FilePath (Get-Command pwsh -ErrorAction Stop).Source `
        -ArgumentList ($argumentLine -join " ") `
        -WorkingDirectory ([string]$context.repositoryRoot) `
        -WindowStyle Hidden `
        -PassThru
    # A cold PowerShell startup can take longer than five seconds even though
    # the child process is healthy. Wait for its own heartbeat before claiming
    # that start or restart failed.
    $startupTimeoutSeconds = 30
    $deadline = [DateTime]::UtcNow.AddSeconds($startupTimeoutSeconds)
    do {
        Start-Sleep -Milliseconds 100
        $status = Get-SchedulerStatusResult
        if ([bool]$status.running -and [int]$status.pid -eq $process.Id) {
            $warning = if ([bool]$status.paused) {
                "Factory remains paused; the scheduler is running but will not launch or publish tasks. Run 'factory resume'."
            } else { $null }
            return [ordered]@{ started = $true; alreadyRunning = $false; warning = $warning; scheduler = $status }
        }
        if ($process.HasExited) {
            $winner = Get-SchedulerStatusResult
            if ([bool]$winner.running) {
                if ([string]$winner.status -eq "stopping") {
                    $reason = "Scheduler process $([int]$winner.pid) is stopping; wait for it to exit before starting a replacement."
                    return [ordered]@{ started = $false; alreadyRunning = $false; stopping = $true; reason = $reason; warning = $reason; scheduler = $winner }
                }
                $warning = if ([bool]$winner.paused) {
                    "Factory remains paused; the scheduler will not launch or publish tasks. Run 'factory resume'."
                } else { $null }
                return [ordered]@{ started = $false; alreadyRunning = $true; warning = $warning; scheduler = $winner }
            }
            throw "Native scheduler exited during startup. Inspect scheduler state for its last error."
        }
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Native scheduler process $($process.Id) did not publish a heartbeat within $startupTimeoutSeconds seconds. Check 'factory scheduler status' before retrying."
}

function Stop-NativeScheduler {
    param([int]$TimeoutSeconds = 10)

    $current = Get-SchedulerStatusResult
    if (-not [bool]$current.running) {
        Update-SchedulerState -WaitForBusyState:$waitForCommandState -Values @{
            status = "stopped"; pid = $null; processStartTimeUtc = $null
            activity = "idle"; activityTaskId = $null; activityTaskTitle = $null
            activitySince = $null; activityHeartbeatAt = $null
        }
        return [ordered]@{ stopped = $false; alreadyStopped = $true; scheduler = Get-SchedulerStatusResult }
    }
    [IO.File]::WriteAllText($stopPath, (Get-FactoryUtcTimestamp), (New-Object Text.UTF8Encoding($false)))
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        Start-Sleep -Milliseconds 100
        $status = Get-SchedulerStatusResult
        if (-not [bool]$status.running) {
            return [ordered]@{ stopped = $true; alreadyStopped = $false; scheduler = $status }
        }
    } while ([DateTime]::UtcNow -lt $deadline)
    $status = Get-SchedulerStatusResult
    if (-not [bool]$status.running) {
        return [ordered]@{ stopped = $true; alreadyStopped = $false; scheduler = $status }
    }
    $warning = "Scheduler process $([int]$status.pid) is still stopping; check 'factory scheduler status' before starting a replacement."
    return [ordered]@{ stopped = $false; alreadyStopped = $false; stopping = $true; warning = $warning; scheduler = $status }
}

function Restart-NativeScheduler {
    if (-not [bool]$schedulerConfig.enabled) {
        throw "Native scheduler is disabled in the private project config."
    }

    $restartMutex = Enter-FactoryMutex -ProjectKey "$($context.projectKey)-scheduler-restart"
    try {
        $stopTimeoutSeconds = 60
        $stopResult = Stop-NativeScheduler -TimeoutSeconds $stopTimeoutSeconds
        if ([bool]$stopResult["stopping"]) {
            throw "Scheduler restart timed out after $stopTimeoutSeconds seconds. $($stopResult.warning) Retry 'factory scheduler restart' after it exits."
        }
        $startResult = Start-NativeScheduler
        if ([bool]$startResult["stopping"]) { throw $startResult.warning }
        return $startResult
    } finally {
        Exit-FactoryMutex -Mutex $restartMutex
    }
}

switch ($Action) {
    "status" {
        $statusResult = Get-SchedulerStatusResult
        $savedScheduler = Get-SchedulerState -WaitForBusyState
        $savedStatus = [string](Get-CliSafeProperty -InputObject $savedScheduler -Name "status" -Default "stopped")
        $savedPid = [int](Get-CliSafeProperty -InputObject $savedScheduler -Name "pid" -Default 0)
        if (-not [bool]$statusResult.running -and $savedPid -gt 0 -and $savedStatus -ne "stopped") {
            $failure = "Recorded scheduler process is no longer running; its launcher or an external process may have terminated it."
            $failureAt = Get-FactoryUtcTimestamp
            Update-SchedulerState -WaitForBusyState -Values @{
                status = "failed"
                pid = $null
                processStartTimeUtc = $null
                lastError = $failure
                lastFailureAt = $failureAt
                lastTransitionAt = $failureAt
                lastExitReason = "unexpected process termination"
            }
            Write-SchedulerLog -Stream stderr -Event "process-missing" -Values @{
                previousStatus = $savedStatus
                activity = [string](Get-CliSafeProperty -InputObject $savedScheduler -Name "activity" -Default "idle")
                taskId = [string](Get-CliSafeProperty -InputObject $savedScheduler -Name "activityTaskId" -Default "")
                error = $failure
            }
            $statusResult = Get-SchedulerStatusResult
        }
        $statusResult | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
    }
    "start" {
        Start-NativeScheduler | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
    }
    "stop" {
        Stop-NativeScheduler | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
    }
    "restart" {
        Restart-NativeScheduler | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
    }
    "pause" {
        Update-SchedulerState -Paused $true
        [ordered]@{ paused = $true; scheduler = Get-SchedulerStatusResult } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20
    }
    "resume" {
        if (-not [bool]$schedulerConfig.enabled) { throw "Native scheduler is disabled in the private project config." }
        Update-SchedulerState -WaitForBusyState -Active $true -Paused $false
        $current = Get-SchedulerStatusResult
        if ([bool]$current.running -and [string]$current.activity -ne "idle") {
            [ordered]@{
                resumed = $false
                reason = "Scheduler is busy $([string]$current.activity) task '$([string]$current.activityTaskId)' since $([string]$current.activitySince); resume did not start or tick another scheduler."
                start = [ordered]@{ started = $false; alreadyRunning = $true; scheduler = $current }
                tick = $null
                scheduler = $current
            } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30
            break
        }
        $started = Start-NativeScheduler
        Request-SchedulerWake
        [ordered]@{
            resumed = $true
            start = $started
            tick = $null
            wakeRequested = $true
            scheduler = Get-SchedulerStatusResult
        } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30
    }
    "tick" {
        Invoke-SchedulerTick | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30
    }
    "run" {
        $schedulerMutex = New-Object Threading.Mutex($false, $schedulerMutexName)
        $ownsScheduler = $false
        $exitReason = "stop requested"
        $fatalError = ""
        try {
            try {
                $ownsScheduler = $schedulerMutex.WaitOne(0)
            } catch [Threading.AbandonedMutexException] {
                $ownsScheduler = $true
            }
            if (-not $ownsScheduler) {
                Write-SchedulerLog -Stream stderr -Event "duplicate-run-refused" -Values @{ pid = $PID; reason = "scheduler ownership is already held" }
                exit 0
            }
            Initialize-SchedulerLogs
            $self = Get-Process -Id $PID
            $startedAt = Get-FactoryUtcTimestamp
            Update-SchedulerState -WaitForBusyState -Values @{
                mode = "native"
                status = "running"
                pid = $PID
                intervalSeconds = $IntervalSeconds
                processStartTimeUtc = $self.StartTime.ToUniversalTime().ToString("o")
                startedAt = $startedAt
                heartbeatAt = $startedAt
                lastError = $null
                lastFailureAt = $null
                failureCount = 0
                activity = "idle"
                activityTaskId = $null
                activityTaskTitle = $null
                activitySince = $null
                activityHeartbeatAt = $null
                lastExitReason = $null
            }
            Write-SchedulerLog -Stream stdout -Event "process-start" -Values @{ pid = $PID; intervalSeconds = $IntervalSeconds }
            . (Join-Path $PSScriptRoot 'rock-change-monitor.ps1')
            try {
                $projectWatcher = [IO.FileSystemWatcher]::new([string]$context.projectData)
                $projectWatcher.NotifyFilter = [IO.NotifyFilters]::FileName -bor [IO.NotifyFilters]::LastWrite -bor [IO.NotifyFilters]::Size
                foreach ($name in @('scheduler.stop', 'scheduler.wake', 'state.json', 'config.json', 'publication-ci.json')) {
                    $projectWatcher.Filters.Add($name)
                }
                $projectWatcher.EnableRaisingEvents = $true
            } catch {
                if ($null -ne $projectWatcher) { $projectWatcher.Dispose(); $projectWatcher = $null }
            }
            $script:rockConfigPath = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $config 'rocks') 'configPath' '')
            try { $script:rockMonitor = New-FactoryRockChangeMonitor -Config $config } catch { $script:rockMonitor = $null }
            $lastRockConfigVersion = if ($script:rockConfigPath) { Get-FactoryFileVersion -Path $script:rockConfigPath } else { 'none' }
            $idleSafetySeconds = 300
            $nextAsanaPollUtc = [DateTime]::MinValue
            $failureCount = 0
            $pendingFailureAt = $null
            $lastIdleInputVersion = $null
            $lastFullTickUtc = [DateTime]::MinValue
            $lastTickIdle = $false
            while (-not (Test-Path -LiteralPath $stopPath)) {
                $woken = Test-Path -LiteralPath $wakePath
                Remove-Item -LiteralPath $wakePath -Force -ErrorAction SilentlyContinue
                $lastError = $null
                $failureAt = $null
                $ranTick = $false
                try {
                    if (
                        [string]$env:CLAUDE_FACTORY_TEST_SCHEDULER_DAEMON_THROW_ONCE_MARKER -and
                        (Test-Path -LiteralPath ([string]$env:CLAUDE_FACTORY_TEST_SCHEDULER_DAEMON_THROW_ONCE_MARKER))
                    ) {
                        Remove-Item -LiteralPath ([string]$env:CLAUDE_FACTORY_TEST_SCHEDULER_DAEMON_THROW_ONCE_MARKER) -Force
                        throw "Synthetic one-shot scheduler daemon-loop failure."
                    }
                    $idleInputs = Get-SchedulerIdleInputVersion
                    # A quiet project needs only metadata checks and the small
                    # heartbeat sidecar; poll remote/unsignalled inputs at 60 s.
                    $runTick = -not $lastTickIdle -or $woken -or
                        $idleInputs -cne $lastIdleInputVersion -or
                        ([DateTime]::UtcNow - $lastFullTickUtc).TotalSeconds -ge $idleSafetySeconds -or
                        [DateTime]::UtcNow -ge $nextAsanaPollUtc
                    if ($runTick) {
                        $currentConfig = Read-FactoryJson -Path ([string]$context.configPath)
                        if ($null -ne $currentConfig.PSObject.Properties["nativeScheduler"] -and -not [bool]$currentConfig.nativeScheduler.enabled) {
                            $exitReason = "disabled in project config"
                            break
                        }
                        $newRockConfigPath = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $currentConfig 'rocks') 'configPath' '')
                        $newRockConfigVersion = if ($newRockConfigPath) { Get-FactoryFileVersion -Path $newRockConfigPath } else { 'none' }
                        if ($newRockConfigPath -cne $script:rockConfigPath -or $newRockConfigVersion -cne $lastRockConfigVersion -or
                            ($null -eq $script:rockMonitor -and [bool](Get-FactoryNestedValue (Get-FactoryNestedValue $currentConfig 'rocks') 'enabled' $false))) {
                            if ($null -ne $script:rockMonitor) { $script:rockMonitor.Dispose(); $script:rockMonitor = $null }
                            try { $script:rockMonitor = New-FactoryRockChangeMonitor -Config $currentConfig } catch { $script:rockMonitor = $null }
                            $script:rockConfigPath = $newRockConfigPath
                            $lastRockConfigVersion = $newRockConfigVersion
                        }
                        $rocksEnabled = [bool](Get-FactoryNestedValue (Get-FactoryNestedValue $currentConfig 'rocks') 'enabled' $false)
                        $idleSafetySeconds = if ($rocksEnabled -and ($null -eq $script:rockMonitor -or -not $script:rockMonitor.Healthy)) { 60 } else { 300 }
                        $tick = Invoke-SchedulerTick
                        if ($tick.skipped) {
                            # Retry on the next loop and use the observed inputs for the wait.
                            $lastTickIdle = $false
                            $lastIdleInputVersion = $idleInputs
                        } else {
                            $ranTick = $true
                            $lastFullTickUtc = [DateTime]::UtcNow
                            # Pending source closure and ROCK operator/browser work
                            # keep Factory active, but cannot be advanced by another
                            # immediate scheduler tick. Input watchers and the safety
                            # tick will wake us when their state actually changes.
                            $lastTickIdle = [int]$tick.activeWorkers -eq 0 -and
                                -not $tick.idleInvalidated -and
                                -not $tick.googlePending -and
                                -not $tick.reviewPending -and
                                -not $tick.permissionPending -and
                                [int]$tick.queued -eq 0 -and
                                [int]$tick.approvedPipelineTasks -eq 0 -and
                                [int]$tick.pendingPrChecks -eq 0 -and
                                [int]$tick.launchedCount -eq 0 -and
                                [int]$tick.integratedCount -eq 0 -and
                                [int]$tick.reconciledTransitions -eq 0 -and
                                @($tick.errors).Count -eq 0
                            $nextPoll = ConvertFrom-FactoryRoundtripTimestamp -Value $tick.nextAsanaPollAt
                            $nextAsanaPollUtc = if ($nextPoll.success) { $nextPoll.value } else { [DateTime]::MaxValue }
                            if (@($tick.errors).Count -gt 0) {
                                $lastError = @($tick.errors) -join "; "
                                $failureAt = Get-FactoryUtcTimestamp
                                $failureCount++
                            } else {
                                $failureCount = 0
                            }
                        }
                    }
                } catch {
                    $lastError = $_.Exception.Message
                    $failureAt = Get-FactoryUtcTimestamp
                    $failureCount++
                    $lastTickIdle = $false
                    Write-SchedulerLog -Stream stderr -Event "loop-error" -Values @{ pid = $PID; error = $lastError; failureCount = $failureCount }
                    if(Get-Command Report-FactoryNativeIncident -ErrorAction SilentlyContinue){Report-FactoryNativeIncident $context scheduler 'unhandled-loop-error' $_.Exception.GetType().FullName (Join-Path $context.projectData 'scheduler.stderr.log')}
                }
                if ($failureAt) { $pendingFailureAt = $failureAt }
                if ($ranTick -and -not $lastError -and -not $pendingFailureAt) {
                    # Invoke-SchedulerTick already persisted the scheduler
                    # result. Do not replace the large ledger a second time.
                    $lastIdleInputVersion = Get-SchedulerIdleInputVersion
                } elseif ($ranTick -or $lastError) {
                    $schedulerValues = @{
                        status = if ($lastError) { "failed" } else { "running" }
                        heartbeatAt = Get-FactoryUtcTimestamp
                        lastError = $lastError
                        failureCount = $failureCount
                        activity = "idle"
                        activityTaskId = $null
                        activityTaskTitle = $null
                        activitySince = $null
                        activityHeartbeatAt = $null
                    }
                    if ($pendingFailureAt) { $schedulerValues.lastFailureAt = $pendingFailureAt }
                    $schedulerStateRecorded = Update-SchedulerLoopStateSafe `
                        -Values $schedulerValues `
                        -Operation "loop-state" `
                        -FailureCount $failureCount
                    if ($schedulerStateRecorded -and $pendingFailureAt) { $pendingFailureAt = $null }
                    $lastIdleInputVersion = Get-SchedulerIdleInputVersion
                } else {
                    $null = Touch-SchedulerLoopHeartbeatSafe -FailureCount $failureCount
                }
                $delay = if ($failureCount -gt 0) {
                    [Math]::Min($maximumBackoffSeconds, $IntervalSeconds * [Math]::Pow(2, [Math]::Min(5, $failureCount)))
                } else { $IntervalSeconds }
                $heartbeatSeconds = if ($lastTickIdle -and -not $lastError) { 15 } else { 5 }
                $waitUntilUtc = [DateTime]::UtcNow.AddSeconds($delay)
                $nextHeartbeatUtc = [DateTime]::UtcNow.AddSeconds($heartbeatSeconds)
                while (
                    [DateTime]::UtcNow -lt $waitUntilUtc -and
                    -not (Test-Path -LiteralPath $stopPath) -and
                    -not (Test-Path -LiteralPath $wakePath)
                ) {
                    $nowUtc = [DateTime]::UtcNow
                    $maximumSlice = if ($null -ne $projectWatcher) { 15000 } else { 2000 }
                    $slice = [Math]::Max(1, [int][Math]::Min($maximumSlice, [Math]::Min(
                        ($waitUntilUtc - $nowUtc).TotalMilliseconds,
                        ($nextHeartbeatUtc - $nowUtc).TotalMilliseconds
                    )))
                    if ($null -ne $projectWatcher) {
                        try { $null = $projectWatcher.WaitForChanged([IO.WatcherChangeTypes]::All, $slice) }
                        catch {
                            $projectWatcher.Dispose()
                            $projectWatcher = $null
                            Start-Sleep -Milliseconds ([Math]::Min(2000, $slice))
                        }
                    } else { Start-Sleep -Milliseconds $slice }
                    if ([DateTime]::UtcNow -ge $nextHeartbeatUtc) {
                        $null = Touch-SchedulerLoopHeartbeatSafe -FailureCount $failureCount
                        $nextHeartbeatUtc = [DateTime]::UtcNow.AddSeconds($heartbeatSeconds)
                    }
                    if ((Get-SchedulerIdleInputVersion) -cne $lastIdleInputVersion) { break }
                }
            }
        } catch {
            $fatalError = $_.Exception.Message
            $exitReason = "fatal scheduler error"
            if(Get-Command Report-FactoryNativeIncident -ErrorAction SilentlyContinue){Report-FactoryNativeIncident $context scheduler 'fatal-process-error' $_.Exception.GetType().FullName (Join-Path $context.projectData 'scheduler.stderr.log')}
            if ($ownsScheduler) {
                try {
                    Update-SchedulerState -Values @{
                        status = "failed"
                        heartbeatAt = Get-FactoryUtcTimestamp
                        lastError = $fatalError
                        lastFailureAt = Get-FactoryUtcTimestamp
                    }
                    Write-SchedulerLog -Stream stderr -Event "process-error" -Values @{ pid = $PID; error = $fatalError }
                } catch {}
            }
            throw
        } finally {
            if ($null -ne $projectWatcher) { $projectWatcher.Dispose() }
            if ($null -ne $script:rockMonitor) { $script:rockMonitor.Dispose(); $script:rockMonitor = $null }
            if ($ownsScheduler) {
                try {
                    Update-SchedulerState -Values @{
                        status = if ($fatalError) { "failed" } else { "stopped" }
                        pid = $null
                        processStartTimeUtc = $null
                        heartbeatAt = Get-FactoryUtcTimestamp
                        lastError = if ($fatalError) { $fatalError } else { $null }
                        lastFailureAt = if ($fatalError) { Get-FactoryUtcTimestamp } else { $null }
                        activity = "idle"
                        activityTaskId = $null
                        activityTaskTitle = $null
                        activitySince = $null
                        activityHeartbeatAt = $null
                        lastExitReason = $exitReason
                    }
                } catch {
                    Write-SchedulerLoopErrorSafe `
                        -ErrorText "Scheduler final-state bookkeeping was skipped: $($_.Exception.Message)" `
                        -Operation "process-exit" `
                        -FailureCount $failureCount
                }
                Write-SchedulerLog -Stream stdout -Event "process-exit" -Values @{ pid = $PID; reason = $exitReason; error = if ($fatalError) { $fatalError } else { $null } }
                Remove-Item -LiteralPath $stopPath -Force -ErrorAction SilentlyContinue
                try { $schedulerMutex.ReleaseMutex() } catch {}
            }
            $schedulerMutex.Dispose()
        }
    }
}
