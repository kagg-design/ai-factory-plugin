#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-scheduler-tick-contention-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$runtimeHome = Join-Path $fixture 'private'
$schedulerScript = Join-Path $PluginRoot 'scripts/factory-scheduler.ps1'
$schedulerArguments = @('-Repository', $repository, '-RuntimeHome', $runtimeHome, '-ClaudeCommand', 'unused-fixture-command')
$savedHome = $env:CLAUDE_FACTORY_HOME
$tickMutex = $null
$ownsTick = $false
$stateMutex = $null
$ownsState = $false
$started = $null
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    & git -C $repository init --quiet
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the scheduler contention fixture.' }
    $env:CLAUDE_FACTORY_HOME = $runtimeHome
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize |
        ConvertFrom-Json -DateKind String
    $config = Get-Content -LiteralPath $context.configPath -Raw | ConvertFrom-Json -AsHashtable
    $config.ciMonitoring = @{ enabled = $false }
    $config.asana = @{ enabled = $false }
    $config.rocks = @{ enabled = $false }
    $config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $context.configPath

    $safeProjectKey = [string]$context.projectKey -replace '[^A-Za-z0-9_.-]', '-'
    $tickMutex = [Threading.Mutex]::new($false, "Local\ClaudeFactoryTick-$safeProjectKey")
    $ownsTick = $tickMutex.WaitOne(0)
    if (-not $ownsTick) { throw 'Could not hold the fixture tick mutex.' }

    # Keep state.json exclusively open past the normal six read attempts.
    # Start the delay at context initialization, independent of pwsh launch time.
    $ownerPath = Join-Path $context.projectData 'factory-lock-owner.json'
    $ledgerHandle = [IO.File]::Open($context.statePath, 'Open', 'Read', 'None')
    $release = $null
    try {
        $release = Start-ThreadJob -ArgumentList $ledgerHandle, $ownerPath -ScriptBlock {
            param($Handle, $OwnerPath)
            try {
                $deadline = [DateTime]::UtcNow.AddSeconds(30)
                while (-not [IO.File]::Exists($OwnerPath)) {
                    if ([DateTime]::UtcNow -ge $deadline) { throw 'Scheduler did not enter context initialization.' }
                    Start-Sleep -Milliseconds 10
                }
                Start-Sleep -Milliseconds 650
            } finally { $Handle.Dispose() }
        }
        $started = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action start -IntervalSeconds 2 @schedulerArguments |
            ConvertFrom-Json -DateKind String
        if ($LASTEXITCODE -ne 0 -or -not $started.started) { throw 'The fixture scheduler did not start under state file contention.' }
        Receive-Job $release -Wait -ErrorAction Stop
    } finally {
        $ledgerHandle.Dispose()
        if ($null -ne $release) { Remove-Job $release -Force }
    }
    $stdoutPath = $started.scheduler.stdoutPath
    $stderrPath = $started.scheduler.stderrPath

    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    do {
        Start-Sleep -Milliseconds 100
        $stdoutLog = [string](Get-Content -LiteralPath $stdoutPath -Raw)
        $stderrLog = Get-Content -LiteralPath $stderrPath -Raw
        if ($stderrLog -match '"event":"loop-error"') {
            throw "Tick mutex contention caused a scheduler loop error. $stderrLog"
        }
        $skipCount = [regex]::Matches($stdoutLog, '"event":"tick-skipped"').Count
    } while ($skipCount -lt 2 -and [DateTime]::UtcNow -lt $deadline)
    if ($skipCount -lt 2) { throw 'The scheduler did not retry a skipped tick while the mutex was held.' }

    $contended = (Get-Content -LiteralPath $context.statePath -Raw | ConvertFrom-Json -DateKind String).scheduler
    if ($contended.status -ne 'running' -or $contended.failureCount -ne 0 -or
        $contended.lastError -or $contended.lastFailureAt -or $contended.lastTickAt) {
        throw 'A skipped tick changed the scheduler failure status or recorded a completed tick.'
    }

    # Deny reads before the first tick can enter. Keep the handle open across
    # multiple attempts so the reader's short retry window cannot mask the race.
    $ledgerHandle = [IO.File]::Open($context.statePath, 'Open', 'Read', 'None')
    $release = $null
    try {
        $tickMutex.ReleaseMutex()
        $ownsTick = $false
        $deadline = [DateTime]::UtcNow.AddSeconds(15)
        do {
            Start-Sleep -Milliseconds 100
            $stderrLog = [string](Get-Content -LiteralPath $stderrPath -Raw)
            if ($stderrLog -match '"event":"(loop-error|tick-exception)"') {
                throw "State file contention caused a scheduler error. $stderrLog"
            }
            $stdoutLog = [string](Get-Content -LiteralPath $stdoutPath -Raw)
            $fileSkips = [regex]::Matches($stdoutLog, '"reason":"factory state file is busy"').Count
        } while ($fileSkips -lt 2 -and [DateTime]::UtcNow -lt $deadline)
        if ($fileSkips -lt 2 -or $stdoutLog -match '"event":"tick"') {
            throw 'The scheduler did not defer and retry while the ledger was exclusively open.'
        }

        # The orchestration fixture polls status in-process with a cached
        # context. It must survive the same busy ledger as the daemon.
        $release = Start-ThreadJob -ArgumentList $ledgerHandle -ScriptBlock {
            param($Handle)
            try { Start-Sleep -Milliseconds 1000 } finally { $Handle.Dispose() }
        }
        $observed = & $schedulerScript -Action status -Repository $repository -RuntimeHome $runtimeHome `
            -ClaudeCommand 'unused-fixture-command' -ProjectContext $context | ConvertFrom-Json -DateKind String
        Receive-Job $release -Wait -ErrorAction Stop
        if (-not $observed.running -or $observed.pid -ne $started.scheduler.pid -or $observed.lastError) {
            throw 'Status did not observe the original scheduler after the ledger became readable.'
        }
    } finally {
        $ledgerHandle.Dispose()
        if ($null -ne $release) { Remove-Job $release -Force }
    }

    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    do {
        Start-Sleep -Milliseconds 100
        $stdoutLog = Get-Content -LiteralPath $stdoutPath -Raw
    } while ($stdoutLog -notmatch '"event":"tick"' -and [DateTime]::UtcNow -lt $deadline)
    $recovered = (Get-Content -LiteralPath $context.statePath -Raw | ConvertFrom-Json -DateKind String).scheduler
    if ($stdoutLog -notmatch '"event":"tick"' -or $recovered.pid -ne $started.scheduler.pid -or
        $recovered.status -ne 'running' -or -not $recovered.lastTickAt -or
        $recovered.failureCount -ne 0 -or $recovered.lastError -or $recovered.lastFailureAt) {
        throw 'The same scheduler did not recover cleanly after tick and state file contention.'
    }
    if ((Get-Content -LiteralPath $stderrPath -Raw) -match '"event":"loop-error"') {
        throw 'The scheduler logged a loop error while recovering from tick contention.'
    }

    # Hold the same project state mutex as a long-running task rejection.
    $stateMutex = [Threading.Mutex]::new($false, "Local\ClaudeFactory-$safeProjectKey")
    $ownsState = $stateMutex.WaitOne(0)
    if (-not $ownsState) { throw 'Could not hold the fixture state mutex.' }
    $beforeStateContention = (Get-Content -LiteralPath $context.statePath -Raw | ConvertFrom-Json -DateKind String).scheduler
    [IO.File]::WriteAllText($started.scheduler.wakePath, 'wake under state contention')
    $deadline = [DateTime]::UtcNow.AddSeconds(75)
    do {
        Start-Sleep -Milliseconds 100
        $stderrLog = [string](Get-Content -LiteralPath $stderrPath -Raw)
        if ($stderrLog -match '"event":"loop-error"') {
            throw "State mutex contention caused a scheduler loop error. $stderrLog"
        }
        $stdoutLog = [string](Get-Content -LiteralPath $stdoutPath -Raw)
        $stateSkipCount = [regex]::Matches($stdoutLog, '"reason":"factory state lock is busy"').Count
    } while ($stateSkipCount -lt 2 -and [DateTime]::UtcNow -lt $deadline)
    if ($stateSkipCount -lt 2) { throw 'The scheduler did not defer and retry its tick while the state mutex was held.' }

    $stateContended = (Get-Content -LiteralPath $context.statePath -Raw | ConvertFrom-Json -DateKind String).scheduler
    if ($stateContended.status -ne 'running' -or $stateContended.failureCount -ne 0 -or
        $stateContended.lastError -or $stateContended.lastFailureAt -or
        $stateContended.lastTickAt -ne $beforeStateContention.lastTickAt) {
        throw 'State mutex contention recorded a failed or completed tick.'
    }

    $stateMutex.ReleaseMutex()
    $ownsState = $false
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    do {
        Start-Sleep -Milliseconds 100
        $recovered = (Get-Content -LiteralPath $context.statePath -Raw | ConvertFrom-Json -DateKind String).scheduler
    } while ($recovered.lastTickAt -eq $beforeStateContention.lastTickAt -and [DateTime]::UtcNow -lt $deadline)
    if ($recovered.lastTickAt -eq $beforeStateContention.lastTickAt -or $recovered.pid -ne $started.scheduler.pid -or
        $recovered.status -ne 'running' -or $recovered.failureCount -ne 0 -or $recovered.lastFailureAt -or
        (Get-Content -LiteralPath $stderrPath -Raw) -match '"event":"loop-error"') {
        throw 'The same scheduler did not recover cleanly after state mutex contention.'
    }
    Write-Output 'Scheduler tick and state contention regressions passed.'
} finally {
    if ($ownsState) { $stateMutex.ReleaseMutex() }
    if ($null -ne $stateMutex) { $stateMutex.Dispose() }
    if ($ownsTick) { $tickMutex.ReleaseMutex() }
    if ($null -ne $tickMutex) { $tickMutex.Dispose() }
    if ($null -ne $started -and $started.started) {
        $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action stop @schedulerArguments
    }
    $env:CLAUDE_FACTORY_HOME = $savedHome
    Write-Host "Scheduler contention fixture retained at $fixture"
}
