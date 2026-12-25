#requires -Version 7.6
# Manual 60-second CPU sample on a private 128-task ledger. PendingRock
# models an operator action that must not keep the scheduler on a hot cadence.
param([ValidateRange(10, 600)][int]$Seconds = 60, [switch]$Rock, [switch]$Asana,
    [switch]$PendingRock, [switch]$LargeAttention)

if ($PendingRock -and -not $Rock) { throw '-PendingRock requires -Rock.' }

$ErrorActionPreference = 'Stop'
$pluginRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $pluginRoot 'scripts/factory-common.ps1')
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-idle-cpu-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$runtime = Join-Path $fixture 'runtime'
$previousHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = $runtime
$scheduler = Join-Path $pluginRoot 'scripts/factory-scheduler.ps1'
$hook = Join-Path $pluginRoot 'scripts/orchestrator-attention-hook.ps1'
$hookProcess = $null
$schedulerStarted = $false

try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    & git -C $repository init -q
    if ($LASTEXITCODE -ne 0) { throw 'Could not create the benchmark repository.' }
    $context = & (Join-Path $pluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $padding = 'x' * 37000
        $state.tasks = @(for ($index = 0; $index -lt 128; $index++) {
            [pscustomobject]@{
                id = "local:idle-$index"; title = "Completed $index"; status = 'done'
                brief = $padding; source = $null; attempts = 0; runId = ''; commit = ''
            }
        })
        $state.active = [bool]$PendingRock
        $state.paused = $false
        if ($Asana) { $state | Add-Member -NotePropertyName asanaPollAt -NotePropertyValue (Get-FactoryUtcTimestamp) -Force }
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    if ($Rock) {
        $memoryDir = Join-Path $fixture 'rocks'
        $null = New-Item -ItemType Directory -Path $memoryDir -Force
        $rockPath = Join-Path $fixture 'rock-config.json'
        Write-FactoryJsonAtomic $rockPath ([ordered]@{
            claudePath = 'must-never-run'; timeoutMinutes = 1
            direct = @{ enabled = $true; memoryDir = $memoryDir }
            orchestrators = @(@{
                name = 'idle'; epicGid = '100'; epicUrl = 'https://app.asana.com/0/0/100'
                repoPath = $repository; extraDirs = @(); ownedTasks = @(); watchedTasks = @()
            })
        })
        if ($PendingRock) {
            $rockMemory = Join-Path $memoryDir '100/memory.json'
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $rockMemory) -Force
            Write-FactoryJsonAtomic $rockMemory ([ordered]@{
                version = 1; rockId = '100'; revision = 1; summary = ''
                decisions = @(); questions = @(@{ id = 'waiting'; status = 'open'; text = 'Operator decision pending' })
                sources = @(); sourcesUpdatedAt = $null; sourceRefreshRequired = $false
                appliedCycles = @(); paused = $false
            })
        }
        $config = Read-FactoryJson $context.configPath
        $config.rocks.enabled = $true
        $config.rocks.configPath = $rockPath
        Write-FactoryJsonAtomic $context.configPath $config
    }
    if ($Asana) {
        $config = Read-FactoryJson $context.configPath
        $config.asana.enabled = $true
        $config.poll.intervalMinutes = 5
        Write-FactoryJsonAtomic $context.configPath $config
    }
    if ($LargeAttention) {
        . (Join-Path $pluginRoot 'scripts/attention-state.ps1')
        $attention = New-FactoryAttentionState
        $attention.revision = 1024
        $attention.waitAcknowledgedRevision = 1024
        $attention.orchestratorAcknowledgedRevision = 1024
        $attention.events = @(for ($index = 1; $index -le 1024; $index++) {
            [pscustomobject]@{
                revision = $index; key = "historical-$index"; kind = 'historical'; taskId = $null
                title = "Past event $index"; status = 'closed'; audience = 'human'
                aiActionable = $false; humanDecision = $false; includeInDefaultWait = $false
                reason = 'x' * 500; command = ''; occurredAt = ''; detectedAt = '2026-01-01T00:00:00Z'
            }
        })
        Write-FactoryJsonAtomic (Join-Path $context.projectData 'orchestrator-attention.json') $attention
    }
    $sessionId = [Guid]::NewGuid().ToString()
    Write-FactoryJsonAtomic (Join-Path $context.projectData 'orchestrator-session.json') ([pscustomobject]@{ sessionId = $sessionId })

    $started = & pwsh -NoProfile -ExecutionPolicy Bypass -File $scheduler -Action start -Repository $repository -RuntimeHome $runtime -IntervalSeconds 15 | ConvertFrom-Json -DateKind String
    if (-not $started.started) { throw "Scheduler did not start: $($started | ConvertTo-Json -Compress)" }
    $schedulerStarted = $true
    $schedulerPid = [int]$started.scheduler.pid

    $launch = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh).Source)
    foreach ($argument in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hook, '-ConsumerSeconds', [string]($Seconds + 30))) {
        [void]$launch.ArgumentList.Add($argument)
    }
    $launch.UseShellExecute = $false
    $launch.CreateNoWindow = $true
    $launch.RedirectStandardInput = $true
    $launch.RedirectStandardOutput = $true
    $launch.RedirectStandardError = $true
    $hookProcess = [Diagnostics.Process]::Start($launch)
    $hookProcess.StandardInput.WriteLine((@{ session_id = $sessionId; cwd = $repository; hook_event_name = 'SessionStart' } | ConvertTo-Json -Compress))
    $hookProcess.StandardInput.Close()

    Start-Sleep -Seconds 15
    if ($hookProcess.HasExited) { throw "Hook exited during warm-up: $($hookProcess.StandardError.ReadToEnd())" }
    $schedulerProcess = Get-Process -Id $schedulerPid -ErrorAction Stop
    $schedulerProcess.Refresh()
    $hookProcess.Refresh()
    $beforeSchedulerCpu = $schedulerProcess.TotalProcessorTime
    $beforeHookCpu = $hookProcess.TotalProcessorTime
    $childRoot = Join-Path $context.projectData 'scheduler-children'
    $beforeChildren = @(Get-ChildItem -LiteralPath $childRoot -Filter '*.request.json' -File -ErrorAction SilentlyContinue).Count
    $tickLogPath = Join-Path $context.projectData 'scheduler.stdout.log'
    $beforeTicks = @([IO.File]::ReadAllLines($tickLogPath) | Where-Object { $_ -match '"event":"tick"' }).Count
    $startedAt = [DateTime]::UtcNow
    Start-Sleep -Seconds $Seconds
    $elapsed = ([DateTime]::UtcNow - $startedAt).TotalSeconds
    $schedulerProcess.Refresh()
    $hookProcess.Refresh()
    $schedulerCpu = ($schedulerProcess.TotalProcessorTime - $beforeSchedulerCpu).TotalSeconds
    $hookCpu = ($hookProcess.TotalProcessorTime - $beforeHookCpu).TotalSeconds
    $afterChildren = @(Get-ChildItem -LiteralPath $childRoot -Filter '*.request.json' -File -ErrorAction SilentlyContinue).Count
    $afterTicks = @([IO.File]::ReadAllLines($tickLogPath) | Where-Object { $_ -match '"event":"tick"' }).Count
    $finalScheduler = (Read-FactoryStateJson -Path $context.statePath -WaitIfBusy).scheduler
    if ([string]$finalScheduler.lastError) { throw "Idle scheduler reported an error: $($finalScheduler.lastError)" }
    if ($PendingRock -and ($afterTicks -ne $beforeTicks -or $afterChildren -ne $beforeChildren)) {
        throw 'An operator-owned ROCK item kept the scheduler on a hot tick or started an idle child.'
    }
    [pscustomobject]@{
        seconds = [Math]::Round($elapsed, 1)
        rockEnabled = [bool]$Rock
        pendingRock = [bool]$PendingRock
        asanaEnabled = [bool]$Asana
        stateBytes = ([IO.FileInfo]::new($context.statePath)).Length
        attentionBytes = ([IO.FileInfo]::new((Join-Path $context.projectData 'orchestrator-attention.json'))).Length
        schedulerCpuSeconds = [Math]::Round($schedulerCpu, 3)
        hookCpuSeconds = [Math]::Round($hookCpu, 3)
        combinedPercentOfOneCore = [Math]::Round(100 * ($schedulerCpu + $hookCpu) / $elapsed, 2)
        childRunnerStarts = $afterChildren - $beforeChildren
        schedulerTicks = $afterTicks - $beforeTicks
        schedulerLastError = [string]$finalScheduler.lastError
    } | ConvertTo-Json -Compress
} finally {
    if ($null -ne $hookProcess) {
        if (-not $hookProcess.HasExited) { $hookProcess.Kill(); $hookProcess.WaitForExit() }
        $hookProcess.Dispose()
    }
    if ($schedulerStarted) {
        $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $scheduler -Action stop -Repository $repository -RuntimeHome $runtime
    }
    $env:CLAUDE_FACTORY_HOME = $previousHome
    $resolved = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-idle-cpu-'
    if ($resolved.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
