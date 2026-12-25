#requires -Version 7.6
param(
    [string]$PluginRoot,
    [string]$Repository,
    [string]$RuntimeHome,
    [string]$ClaudeCommand,
    [int]$Seconds = 60,
    [switch]$Busy,
    [switch]$ObserveOnly
)

$ErrorActionPreference = 'Stop'
if (-not $Repository -and -not $RuntimeHome -and -not $ClaudeCommand) {
    # Measure idle and busy ticks with the five held tasks previously left by
    # the state-ledger test. No other test needs to run or remain on disk.
    . (Join-Path $PSScriptRoot 'test-executable.ps1')
    $fixture = [IO.Directory]::CreateTempSubdirectory('factory-ledger-').FullName
    $repo = [IO.Directory]::CreateDirectory((Join-Path $fixture 'repository')).FullName
    $runtime = Join-Path $fixture 'runtime'
    $fake = Join-Path $fixture 'claude-fake.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakeClaude.cs') -OutputAssembly $fake
    & git init --quiet $repo
    if ($LASTEXITCODE) { throw 'Cannot initialize scheduler ledger fixture.' }
    $previousHome = $env:CLAUDE_FACTORY_HOME
    try {
        $env:CLAUDE_FACTORY_HOME = $runtime
        $fixtureContext = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize | ConvertFrom-Json -DateKind String
        $mutex = Enter-FactoryMutex -ProjectKey $fixtureContext.projectKey
        try {
            $state = Read-FactoryJson $fixtureContext.statePath
            $state.tasks = @(2..6 | ForEach-Object { [pscustomobject]@{
                id="ledger-$_"; status='held'; title="Ledger fixture $_"; worktree=$null; branch=$null; commit=$null
            } })
            Write-FactoryJsonAtomic $fixtureContext.statePath $state
        } finally { Exit-FactoryMutex $mutex }
    } finally { $env:CLAUDE_FACTORY_HOME = $previousHome }
    $fixtureArgs = @{ PluginRoot=$PluginRoot; Repository=$repo; RuntimeHome=$runtime; ClaudeCommand=$fake; ObserveOnly=$ObserveOnly }
    if (-not $Busy) { & $PSCommandPath @fixtureArgs -Seconds $Seconds }
    & $PSCommandPath @fixtureArgs -Busy -Seconds 15
    return
}
$fixturePrefix = Join-Path ([IO.Path]::GetTempPath()) 'factory-ledger-'
if (-not ([IO.Path]::GetFullPath($RuntimeHome)).StartsWith($fixturePrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Scheduler measurement requires an isolated factory-ledger-* temporary runtime.'
}
$savedHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = $RuntimeHome
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
$context = & (Join-Path $PluginRoot 'scripts\project-context.ps1') -Repository $Repository -Initialize | ConvertFrom-Json -DateKind String
$schedulerScript = Join-Path $PluginRoot 'scripts\factory-scheduler.ps1'
$savedThreshold = $env:CLAUDE_FACTORY_LOCK_SLOW_MILLISECONDS
$savedBusy = $env:CLAUDE_FACTORY_TEST_SCHEDULER_BUSY_MILLISECONDS
$env:CLAUDE_FACTORY_LOCK_SLOW_MILLISECONDS = '1'
$lockPath = Join-Path $context.projectData 'factory-locks.jsonl'
$ownsMeasurementScheduler = $false
function Read-LedgerText {
    # Compare the exact on-disk text, including formatting. As with
    # Read-FactoryStateJson -WaitIfBusy, retry only sharing/lock violations.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try { return [IO.File]::ReadAllText($context.statePath) }
        catch [IO.IOException] {
            if ($_.Exception.GetBaseException().HResult -notin 0x80070020, 0x80070021 -or
                $clock.ElapsedMilliseconds -ge 3000) { throw }
            Start-Sleep -Milliseconds 50
        }
    }
}
try {
    if ($Busy) {
        $mutex = Enter-FactoryMutex $context.projectKey
        try {
            $state = Read-FactoryJson $context.statePath
            $state.tasks[0].status = 'approved'
            $state.active = $true
            $state.paused = $false
            Write-FactoryJsonAtomic $context.statePath $state
        } finally { Exit-FactoryMutex $mutex }
        $env:CLAUDE_FACTORY_TEST_SCHEDULER_BUSY_MILLISECONDS = [string](($Seconds + 30) * 1000)
    }
    $previousTickAt = [string](Read-FactoryJson $context.statePath).scheduler.lastTickAt
    $started = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action start -Repository $Repository -RuntimeHome $RuntimeHome -ClaudeCommand $ClaudeCommand -IntervalSeconds 15 | ConvertFrom-Json -DateKind String
    if ($LASTEXITCODE -ne 0 -or -not $started.started) { throw 'Measurement scheduler did not start.' }
    $ownsMeasurementScheduler = $true
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    do {
        Start-Sleep -Milliseconds 100
        $state = Read-FactoryStateJson -Path $context.statePath -WaitIfBusy
        $ready = if ($Busy) { [string]$state.scheduler.activity -eq 'integrating' } else { [string]$state.scheduler.lastTickAt -ne $previousTickAt }
    } while (-not $ready -and [DateTime]::UtcNow -lt $deadline)
    if (-not $ready) { throw 'Measurement scheduler did not reach the target activity.' }
    $before = Read-LedgerText
    $measurementStart = [DateTime]::UtcNow
    Start-Sleep -Seconds $Seconds
    $measurementEnd = [DateTime]::UtcNow
    $after = Read-LedgerText
    $holds = @(Get-Content -LiteralPath $lockPath | ForEach-Object { $_ | ConvertFrom-Json -DateKind String } | Where-Object {
        $_.event -eq 'released' -and ([DateTime]$_.timestamp).ToUniversalTime() -ge $measurementStart -and ([DateTime]$_.timestamp).ToUniversalTime() -le $measurementEnd
    })
    $rate = [Math]::Round($holds.Count * 60 / ($measurementEnd - $measurementStart).TotalSeconds, 1)
    $bytes = @($holds | ForEach-Object { ($_ | ConvertTo-Json -EscapeHandling EscapeHtml -Compress).Length + 2 } | Measure-Object -Sum).Sum
    $measurementName = if ($Busy) { 'ledger-lock-measurement.busy.json' } else { 'ledger-lock-measurement.idle.json' }
    Write-FactoryJsonAtomic -Path (Join-Path $context.projectData $measurementName) -Value ([ordered]@{
        startedAt = $measurementStart.ToString('o'); endedAt = $measurementEnd.ToString('o')
        busy = [bool]$Busy; holds = $holds.Count; holdsPerMinute = $rate; journalBytes = $bytes
    })
    Write-Host "Scheduler ledger measurement: busy=$Busy; holds=$($holds.Count); seconds=$Seconds; holds/min=$rate; journalBytes=$bytes"
    $holds | Group-Object caller | ForEach-Object { Write-Host "  $($_.Count) $($_.Name)" }
    if (-not $ObserveOnly) {
        if ($Busy -and $before -cne $after) { throw 'Busy heartbeats rewrote the ledger.' }
        if ($rate -gt 25) { throw "Scheduler state-lock rate is excessive: $rate/min." }
        $heartbeat = Read-FactoryJson (Join-Path $context.projectData 'scheduler-heartbeat.json')
        if (([DateTime]$heartbeat.heartbeatAt).ToUniversalTime() -lt $measurementStart) { throw 'Scheduler sidecar heartbeat did not advance.' }
    }
} finally {
    if ($ownsMeasurementScheduler) {
        $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $schedulerScript -Action stop -Repository $Repository -RuntimeHome $RuntimeHome -ClaudeCommand $ClaudeCommand
    }
    $env:CLAUDE_FACTORY_LOCK_SLOW_MILLISECONDS = $savedThreshold
    $env:CLAUDE_FACTORY_TEST_SCHEDULER_BUSY_MILLISECONDS = $savedBusy
    $env:CLAUDE_FACTORY_HOME = $savedHome
}
