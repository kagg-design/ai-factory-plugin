#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-idle-race-' + [Guid]::NewGuid().ToString('N'))
$repo = Join-Path $fixture 'repository'
$privateHome = Join-Path $fixture 'private'
$previousHome = $env:CLAUDE_FACTORY_HOME
try {
    $null = New-Item -ItemType Directory -Path $repo -Force
    git -C $repo init --quiet
    if ($LASTEXITCODE) { throw 'Could not create the isolated repository.' }
    $env:CLAUDE_FACTORY_HOME = $privateHome
    $scripts = Join-Path $PluginRoot 'scripts'
    $ctx = & "$scripts/project-context.ps1" -Repository $repo -Initialize | ConvertFrom-Json -DateKind String
    $settings = Get-Content $ctx.configPath -Raw | ConvertFrom-Json -AsHashtable
    $settings.ciMonitoring = @{enabled=$false}
    $settings.asana = @{enabled=$false}
    $settings.rocks = @{enabled=$false}
    $settings.orchestrator = @{runtime='claude';attentionBridge=$false}
    $settings.allowedProviders = @('claude')
    $settings | ConvertTo-Json -Depth 20 | Set-Content $ctx.configPath

    $null = & "$scripts/enqueue-task.ps1" -Repository $repo -LocalText 'Synthetic idle race' -NoResume
    $null = . "$scripts/factory-scheduler.ps1" -Action status -Repository $repo -RuntimeHome $privateHome -ClaudeCommand unused
    $baseline = Read-FactoryJson $ctx.statePath
    $baseline.active = $true
    $baseline.paused = $false
    $baseline.tasks[0].status = 'awaiting-review'
    Set-FactoryProperty $baseline.tasks[0] 'reviewer' $null
    $baseline.tasks[0].commit = 'a' * 40
    $baseline.tasks[0].workerResult = @{commit=$baseline.tasks[0].commit; status='completed'}

    # Interleave the other writer after the tick has counted runnable work.
    # This runs the actual idle transition without relying on process timing.
    function Test-FactoryRockHasPendingWork {
        param($Config)
        if ($transition -eq 'unchanged') { return $false }
        $mutex = Enter-FactoryMutex -ProjectKey $ctx.projectKey
        try {
            $fresh = Read-FactoryJson $ctx.statePath
            if ($fresh.tasks[0].status -eq $transition) { return $false }
            $fresh.tasks[0].status = $transition
            $fresh.updatedAt = Get-FactoryUtcTimestamp
            $fresh.tasks[0].updatedAt = $fresh.updatedAt
            if ($transition -eq 'queued') {
                $fresh.tasks[0].reworkRequestedAt = $fresh.updatedAt
                $fresh.tasks[0].pendingInstructions = 'Add a regression test'
            } elseif ($transition -eq 'approved') {
                $fresh.tasks[0].approval = @{commit=$fresh.tasks[0].commit; source='operator'}
            } elseif ($transition -eq 'held') {
                # No runnable task remains, but this revision has not been evaluated yet.
                $fresh.tasks[0].holdReason = 'Operator requested a pause'
            }
            Write-FactoryJsonAtomic $ctx.statePath $fresh
        } finally {
            Exit-FactoryMutex $mutex
        }
        return $false
    }

    foreach ($transition in @('approved','queued','held','unchanged')) {
        $baseline.updatedAt = '2026-12-12T15:41:49.0000000Z'
        $setupLock = Enter-FactoryMutex -ProjectKey $ctx.projectKey
        try { Write-FactoryJsonAtomic $ctx.statePath $baseline }
        finally { Exit-FactoryMutex $setupLock }
        $tick = Invoke-SchedulerTick
        if ($tick.skipped -or $tick.errors.Count) { throw "Tick failed $($tick.errors)" }
        $saved = Read-FactoryJson $ctx.statePath
        if ($transition -eq 'unchanged') {
            if ($saved.active -or $tick.idleInvalidated) { throw 'Unchanged idle queue stayed active.' }
        } else {
            if ($saved.tasks[0].status -ne $transition -or -not $saved.active) {
                throw "A stale idle transition disabled concurrent $transition work."
            }
            if (-not $tick.idleInvalidated) { throw 'The daemon could sleep through the new work.' }
            if ($transition -eq 'held') {
                $nextTick = Invoke-SchedulerTick
                if ($nextTick.idleInvalidated -or (Read-FactoryJson $ctx.statePath).active) {
                    throw 'A stable held task kept the scheduler busy.'
                }
            }
        }
    }
    Write-Host 'Scheduler idle transition preserved concurrent GO and rework.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
}
