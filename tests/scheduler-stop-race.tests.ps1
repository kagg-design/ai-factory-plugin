#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
function Assert-SchedulerStopRace {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

# Copy the scheduler and its dependencies so a long, idle reconciliation can be
# forced without adding a timing hook to production code or touching live state.
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-scheduler-stop-race-' + [Guid]::NewGuid().ToString('N'))
$fixturePlugin = Join-Path $fixture 'plugin'
$repository = Join-Path $fixture 'repository'
$runtimeHome = Join-Path $fixture 'runtime'
$delayFlag = Join-Path $fixture 'delay-reconciliation.flag'
$savedHome = $env:CLAUDE_FACTORY_HOME
$schedulerPid = 0
try {
    New-Item -ItemType Directory -Path $fixturePlugin, $repository -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $PluginRoot 'scripts') -Destination $fixturePlugin -Recurse
    Copy-Item -LiteralPath (Join-Path $PluginRoot 'resources') -Destination $fixturePlugin -Recurse
    Copy-Item -LiteralPath (Join-Path $PluginRoot 'config.default.json') -Destination $fixturePlugin
    Copy-Item -LiteralPath (Join-Path $PluginRoot 'factory.ps1') -Destination $fixturePlugin
    $reconcileScript = Join-Path $fixturePlugin 'scripts/reconcile-worker-sessions.ps1'
    $reconcileSource = [IO.File]::ReadAllText($reconcileScript)
    # Keep reconciliation in flight across stop and start, even on a slow runner.
    # The deadline only protects against the test exiting without releasing it.
    $delayCode = @'

$delayFlag = '__DELAY_FLAG__'
if (Test-Path -LiteralPath $delayFlag) {
    $delayTimer = [Diagnostics.Stopwatch]::StartNew()
    [IO.File]::WriteAllText("$delayFlag.waiting", '')
    while (Test-Path -LiteralPath $delayFlag) {
        if ($delayTimer.Elapsed.TotalMinutes -ge 3) { throw 'Timed out waiting for the test to release reconciliation.' }
        Start-Sleep -Milliseconds 100
    }
    Remove-Item -LiteralPath "$delayFlag.waiting"
}
'@.Replace('__DELAY_FLAG__', $delayFlag.Replace("'", "''"))
    $anchor = '$ErrorActionPreference = "Stop"'
    Assert-SchedulerStopRace ($reconcileSource.Contains($anchor)) 'Reconciliation fixture anchor changed.'
    [IO.File]::WriteAllText($reconcileScript, $reconcileSource.Replace($anchor, $anchor + $delayCode))

    & git -C $repository init --quiet
    Assert-SchedulerStopRace ($LASTEXITCODE -eq 0) 'Could not initialize the disposable Git repository.'
    $env:CLAUDE_FACTORY_HOME = $runtimeHome
    . (Join-Path $fixturePlugin 'scripts/factory-common.ps1')
    $context = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $fixturePlugin 'scripts/project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $config = Get-Content -LiteralPath $context.configPath -Raw | ConvertFrom-Json -DateKind String
    $config | Add-Member -NotePropertyName ciMonitoring -NotePropertyValue ([pscustomobject]@{ enabled = $false }) -Force
    $config | Add-Member -NotePropertyName asana -NotePropertyValue ([pscustomobject]@{ enabled = $false }) -Force
    $config | Add-Member -NotePropertyName rocks -NotePropertyValue ([pscustomobject]@{ enabled = $false }) -Force
    $config | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 | Set-Content -LiteralPath $context.configPath
    $schedulerScript = Join-Path $fixturePlugin 'scripts/factory-scheduler.ps1'
    $arguments = @('-Repository', $repository, '-RuntimeHome', $runtimeHome, '-ClaudeCommand', 'unused-fixture-command')

    $quickStart = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action start @arguments | ConvertFrom-Json -DateKind String
    Assert-SchedulerStopRace ($LASTEXITCODE -eq 0 -and [bool]$quickStart.started) 'Quick-stop fixture scheduler did not start.'
    $quickStop = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action stop @arguments | ConvertFrom-Json -DateKind String
    Assert-SchedulerStopRace ($LASTEXITCODE -eq 0 -and [bool]$quickStop.stopped -and -not [bool]$quickStop.scheduler.running) 'A normal quick stop did not complete.'

    # Delay only the copied daemon's first heartbeat. The CLI must wait past
    # the former five-second limit and report a successful restart.
    $schedulerSource = [IO.File]::ReadAllText($schedulerScript)
    $runAnchor = '    "run" {'
    Assert-SchedulerStopRace ($schedulerSource.Split(@($runAnchor), [StringSplitOptions]::None).Count -eq 2) 'Scheduler run fixture anchor changed.'
    [IO.File]::WriteAllText($schedulerScript, $schedulerSource.Replace($runAnchor, "$runAnchor`r`n        Start-Sleep -Seconds 7"))
    try {
        $slowRestartOutput = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $fixturePlugin 'factory.ps1') scheduler restart -Repository $repository -ClaudeCommand 'unused-fixture-command' | Out-String
        $slowRestartExit = $LASTEXITCODE
        if ($slowRestartExit -ne 0) { Start-Sleep -Seconds 3 } # Let a late daemon become visible before fixture cleanup.
        $slowStatus = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action status @arguments | ConvertFrom-Json -DateKind String
        Assert-SchedulerStopRace ($slowRestartExit -eq 0 -and $slowRestartOutput.Contains('Native scheduler: running') -and
            [bool]$slowStatus.running -and [int]$slowStatus.pid -gt 0) "Slow first heartbeat was reported as a failed restart: $slowRestartOutput"
    } finally {
        $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action stop @arguments
        [IO.File]::WriteAllText($schedulerScript, $schedulerSource)
    }

    New-Item -ItemType File -Path $delayFlag | Out-Null
    $started = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action start @arguments | ConvertFrom-Json -DateKind String
    Assert-SchedulerStopRace ($LASTEXITCODE -eq 0 -and [bool]$started.started) 'Long-reconciliation fixture scheduler did not start.'
    $schedulerPid = [int]$started.scheduler.pid
    $schedulerStartTime = [DateTime]((Read-FactoryStateJson -Path $context.statePath -WaitIfBusy).scheduler.processStartTimeUtc)
    Assert-SchedulerStopRace ($schedulerPid -ne [int]$quickStart.scheduler.pid) 'The second start reused the quick-stop PID.'
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    do {
        $status = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action status @arguments | ConvertFrom-Json -DateKind String
        if ([string]$status.activity -eq 'reconciling' -and (Test-Path -LiteralPath "$delayFlag.waiting")) { break }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    Assert-SchedulerStopRace ([string]$status.activity -eq 'reconciling') 'Fixture did not enter a long idle reconciliation.'
    Assert-SchedulerStopRace (Test-Path -LiteralPath "$delayFlag.waiting") 'The reconciliation child did not reach the delay flag.'

    $priorErrorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $stopOutput = @(& pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action stop @arguments 2>&1 | ForEach-Object { [string]$_ })
        $stopExit = $LASTEXITCODE
    } finally { $ErrorActionPreference = $priorErrorPreference }
    $pendingStart = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action start @arguments | ConvertFrom-Json -DateKind String
    Assert-SchedulerStopRace ($stopExit -eq 0) "A slow stop failed instead of reporting stopping: $($stopOutput -join ' ')"
    # A nested pwsh can emit this host-only provider warning on stderr while
    # still returning a valid JSON result on stdout.
    $jsonOutput = @($stopOutput | Where-Object { $_ -cne "Attempting to perform the InitializeDefaultDrives operation on the 'FileSystem' provider failed." })
    try { $stopResult = ($jsonOutput -join "`n") | ConvertFrom-Json -DateKind String }
    catch { throw "Stop output was not JSON: $($stopOutput -join ' | ')" }
    Assert-SchedulerStopRace (-not [bool]$stopResult.stopped -and [bool]$stopResult.stopping -and [string]$stopResult.scheduler.status -eq 'stopping') 'A slow stop did not report the pending termination.'
    Assert-SchedulerStopRace ($LASTEXITCODE -eq 0 -and -not [bool]$pendingStart.started -and [bool]$pendingStart.stopping -and -not [bool]$pendingStart.alreadyRunning) 'Start claimed the old stopping process as a restart or an ordinary running scheduler.'
    Assert-SchedulerStopRace ([int]$pendingStart.scheduler.pid -eq $schedulerPid) 'Start replaced the stopping process.'
    Assert-SchedulerStopRace (Test-Path -LiteralPath (Join-Path $context.projectData 'scheduler.stop')) 'The pending stop request was lost.'
    Assert-SchedulerStopRace (Test-Path -LiteralPath "$delayFlag.waiting") 'Reconciliation ended before the pending start was checked.'

    Remove-Item -LiteralPath $delayFlag
    $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action pause @arguments
    $restartOutput = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $fixturePlugin 'factory.ps1') scheduler restart -Repository $repository -ClaudeCommand 'unused-fixture-command' | Out-String
    Assert-SchedulerStopRace ($LASTEXITCODE -eq 0) "Scheduler restart failed: $restartOutput"
    Assert-SchedulerStopRace (-not (Test-Path -LiteralPath "$delayFlag.waiting")) 'The reconciliation child did not observe the release.'
    $replacement = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action status @arguments | ConvertFrom-Json -DateKind String
    Assert-SchedulerStopRace ([bool]$replacement.running -and [int]$replacement.pid -ne $schedulerPid) 'Restart did not launch a new process.'
    Assert-SchedulerStopRace ([bool]$replacement.paused -and $restartOutput.Contains("Process: PID $($replacement.pid)") -and $restartOutput.Contains('factory resume')) 'Restart did not preserve and report the explicit pause.'

    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    do {
        $oldProcess = Get-Process -Id $schedulerPid -ErrorAction SilentlyContinue
        $oldProcessAlive = $null -ne $oldProcess -and -not $oldProcess.HasExited -and
            [Math]::Abs(($oldProcess.StartTime.ToUniversalTime() - $schedulerStartTime.ToUniversalTime()).TotalSeconds) -lt 1
        if (-not $oldProcessAlive) { break }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    Assert-SchedulerStopRace (-not $oldProcessAlive) 'The original scheduler PID remains alive after its graceful stop.'
    Assert-SchedulerStopRace (-not (Test-Path -LiteralPath (Join-Path $context.projectData 'scheduler.stop'))) 'The exited daemon left its stop request behind.'
    $exitEvent = Get-Content -LiteralPath $replacement.stdoutPath |
        ForEach-Object { $_ | ConvertFrom-Json -DateKind String } |
        Where-Object { $_.event -eq 'process-exit' -and $_.pid -eq $schedulerPid }
    Assert-SchedulerStopRace ($exitEvent.reason -eq 'stop requested') 'The daemon did not exit gracefully for the stop request.'

    $finalStop = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action stop @arguments | ConvertFrom-Json -DateKind String
    Assert-SchedulerStopRace ([bool]$finalStop.stopped) 'Replacement daemon did not stop.'
    $finalState = Get-Content -LiteralPath $context.statePath -Raw | ConvertFrom-Json -DateKind String
    Assert-SchedulerStopRace (-not [bool]$finalState.active -and [bool]$finalState.paused -and @($finalState.tasks).Count -eq 0) 'Stop/restart altered the fixture queue or factory activity settings.'
    Write-Output 'Scheduler stop/start race and CLI restart regression passed.'
} finally {
    if (Test-Path -LiteralPath $delayFlag) { Remove-Item -LiteralPath $delayFlag }
    if ((Test-Path -LiteralPath $repository -PathType Container) -and (Test-Path -LiteralPath (Join-Path $fixturePlugin 'scripts/factory-scheduler.ps1'))) {
        $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $fixturePlugin 'scripts/factory-scheduler.ps1') -Action stop -Repository $repository -RuntimeHome $runtimeHome -ClaudeCommand 'unused-fixture-command' 2>$null
    }
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $absoluteFixture = [IO.Path]::GetFullPath($fixture)
    $temporaryPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-scheduler-stop-race-'
    if ($absoluteFixture.StartsWith($temporaryPrefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $fixture)) {
        Remove-Item -LiteralPath $fixture -Recurse -Force
    }
}
