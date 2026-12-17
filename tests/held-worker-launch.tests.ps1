#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')

function Assert-HeldLaunch {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Invoke-HeldLaunchFixture {
    param([string]$Repository, [string]$TaskId, [string]$MissingWorker)
    return Invoke-FactoryNativeProcess -Command 'pwsh' -Arguments @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PluginRoot 'scripts/start-worker-session.ps1'),
        '-Repository', $Repository, '-TaskId', $TaskId,
        '-ClaudeCommand', $MissingWorker
    )
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-held-launch-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$savedHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'private-home'
$missingWorker = Join-Path $fixture 'missing-worker.exe'

try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    git -C $repository init --quiet
    Assert-HeldLaunch ($LASTEXITCODE -eq 0) 'Could not create the isolated Git fixture.'
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize |
        ConvertFrom-Json -DateKind String

    $enqueued = & (Join-Path $PluginRoot 'scripts/enqueue-task.ps1') -Repository $repository `
        -LocalText 'Hold a queued task before its selected launch acquires the mutex.' -NoResume |
        ConvertFrom-Json -DateKind String
    $taskId = [string]$enqueued.taskId
    Assert-HeldLaunch ($enqueued.queued -and $taskId) 'The test task was not queued.'

    # The scheduler can select a queued task before the launcher takes the mutex.
    # Holding it now reproduces the interleaving without timing or a worker process.
    $held = & (Join-Path $PluginRoot 'scripts/task-action.ps1') -Repository $repository `
        -Action hold -TaskId $taskId | ConvertFrom-Json -DateKind String
    Assert-HeldLaunch ($held.status -eq 'held' -and $held.heldFromStatus -eq 'queued') 'Queued hold did not succeed.'
    $before = [IO.File]::ReadAllText($context.statePath)
    $launch = Invoke-HeldLaunchFixture $repository $taskId $missingWorker
    Assert-HeldLaunch ($launch.exitCode -eq 0) "Held launch failed instead of deferring: $($launch.output)"
    $result = $launch.stdout | ConvertFrom-Json -DateKind String
    Assert-HeldLaunch ($result.deferred -and $result.status -eq 'held') 'Held launch was not reported as deferred.'
    Assert-HeldLaunch ([IO.File]::ReadAllText($context.statePath) -ceq $before) 'Held launch changed Factory state.'
    $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $taskId
    Assert-HeldLaunch ($saved.status -eq 'held' -and $saved.heldFromStatus -eq 'queued' -and
        [int]$saved.attempts -eq 0 -and $null -eq $saved.backgroundSession) 'Held task consumed an attempt or session.'
    Assert-HeldLaunch (@(Get-ChildItem -LiteralPath $context.sessionsPath -File).Count -eq 0) 'Held task created session artifacts.'

    # Queued first launches, retries, and rework deliveries must still enter the
    # launch path. The missing executable stops each before any agent can start.
    $released = & (Join-Path $PluginRoot 'scripts/task-action.ps1') -Repository $repository `
        -Action release -TaskId $taskId | ConvertFrom-Json -DateKind String
    Assert-HeldLaunch ($released.status -eq 'queued') 'Held fixture did not return to the queue.'

    $retry = & (Join-Path $PluginRoot 'scripts/enqueue-task.ps1') -Repository $repository `
        -LocalText 'Retry fixture' -NoResume | ConvertFrom-Json -DateKind String
    $rework = & (Join-Path $PluginRoot 'scripts/enqueue-task.ps1') -Repository $repository `
        -LocalText 'Rework delivery fixture' -NoResume | ConvertFrom-Json -DateKind String
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $retryTask = Get-FactoryTask $state ([string]$retry.taskId)
        $reworkTask = Get-FactoryTask $state ([string]$rework.taskId)
        Set-FactoryProperty $retryTask 'attempts' 1
        Set-FactoryProperty $reworkTask 'attempts' 1
        Set-FactoryProperty $reworkTask 'pendingInstructions' 'Deliver review findings'
        Set-FactoryProperty $reworkTask 'reworkRequestedAt' (Get-FactoryUtcTimestamp)
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }

    foreach ($case in @(
        @{ id = $taskId; attempts = 1 },
        @{ id = [string]$retry.taskId; attempts = 2 },
        @{ id = [string]$rework.taskId; attempts = 2 }
    )) {
        $attempted = Invoke-HeldLaunchFixture $repository $case.id $missingWorker
        $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $case.id
        Assert-HeldLaunch ($attempted.exitCode -ne 0 -and $saved.status -eq 'failed' -and
            [int]$saved.attempts -eq $case.attempts -and [bool]$saved.launchFailedAt -and
            $null -eq $saved.backgroundSession) "Queued launch did not reserve the expected attempt for $($case.id)."
    }
    $delivered = Get-FactoryTask (Read-FactoryJson $context.statePath) ([string]$rework.taskId)
    Assert-HeldLaunch ($delivered.pendingInstructions -eq 'Deliver review findings') 'Failed rework launch lost its instructions.'
    Write-Output 'Held launch defers without mutation; queued first, retry, and rework launches still reserve attempts.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
}
