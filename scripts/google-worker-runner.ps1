#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Repository,
    [Parameter(Mandatory)][string]$RuntimeHome,
    [Parameter(Mandatory)][string]$RequestPath
)
$ErrorActionPreference = 'Stop'
$env:CLAUDE_FACTORY_HOME = $RuntimeHome
. (Join-Path $PSScriptRoot 'factory-common.ps1')
. (Join-Path $PSScriptRoot 'google-worker.ps1')
. (Join-Path $PSScriptRoot 'worker-event.ps1')
. (Join-Path $PSScriptRoot 'session-index.ps1')

$context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository | ConvertFrom-Json -DateKind String
if (-not (Test-FactoryPathInsideRoot $RequestPath $context.sessionsPath)) { throw 'Invalid Google worker request.' }
$request = Read-FactoryJson $RequestPath

# A detached runner must wait until its parent has committed this exact reservation.
function Get-ReservedGoogleTask {
    param([switch]$Wait)
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        $state = Read-FactoryJson $context.statePath
        $candidate = Get-FactoryTask $state $request.taskId
        if ($state.paused -or $candidate.attempts -ne $request.attempt) { break }
        if ($candidate.status -in @('running','planning') -and $candidate.backgroundSession -and
            $candidate.backgroundSession.runtime -eq 'google' -and
            $candidate.backgroundSession.sessionId -ceq $request.sessionId -and
            $candidate.backgroundSession.processId -eq $PID -and $candidate.backgroundSession.state -eq 'working') {
            return $candidate
        }
        if (-not $Wait -or $candidate.status -ne 'starting') { break }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $deadline)
    throw 'Google worker: reservation expired, paused or replaced.'
}

function Assert-GoogleWorkerReservation {
    $latest = Get-ReservedGoogleTask
    $fresh = Read-FactoryJson $context.configPath
    $current = Get-FactoryGoogleWorkerSettings $fresh
    if ((Get-FactoryRuntimeSelection $fresh).worker -ne 'google' -or
        $current.uri -cne $request.endpoint -or $current.authMode -cne $request.authMode -or
        ($config.googleWorker | ConvertTo-Json -Compress) -cne ($fresh.googleWorker | ConvertTo-Json -Compress) -or
        ($config.testDatabaseIsolation | ConvertTo-Json -Compress) -cne ($fresh.testDatabaseIsolation | ConvertTo-Json -Compress) -or
        $latest.testDatabase -cne $task.testDatabase -or
        $latest.worktree -cne $root -or $latest.branch -cne $task.branch -or
        (Invoke-GoogleWorkerGit $root @('branch','--show-current')) -cne $task.branch) {
        throw 'Google worker: project configuration or task checkout changed.'
    }
}

$task = Get-ReservedGoogleTask -Wait
$root = $task.worktree
# The runner log beside the request is this session's transcript.
$googleIndexEntry = @{
    Context = $context; TaskId = [string]$task.id; Attempt = [int]$request.attempt; Role = 'worker'; Engine = 'gemini'
    SessionId = [string]$request.sessionId; TranscriptPath = ($RequestPath -replace '\.json$', '.log'); Source = 'runner'
}
Invoke-FactorySessionIndexSafely 'Google worker start' { Set-FactorySessionIndexEntry @googleIndexEntry -Reopen }
$marker = 'FACTORY_RESULT'
$result = [ordered]@{
    taskId=$task.id; branch=$task.branch; worktree=$root; status='failed'; commit=''; baseCommit=''
    tests=@(); notes=''; blockingReason=''
}
$stage = 'initialization'
try {
    $config = Read-FactoryJson $context.configPath
    $settings = Get-FactoryGoogleWorkerSettings $config
    if (-not (Test-FactoryPathInsideRoot $root $context.worktreeRoot) -or $task.branch -notlike 'factory-worker/*' -or
        (Get-Item -LiteralPath $root -Force).LinkType) { throw 'Google worker: invalid worktree.' }
    Assert-GoogleWorkerReservation
    $head = Invoke-GoogleWorkerGit $root @('rev-parse','HEAD')
    if (Invoke-GoogleWorkerGit $root @('status','--porcelain')) { throw 'Google worker: initial checkout must be clean.' }
    $stage = 'file validation'
    $files = Get-GoogleWorkerFiles $root $config.googleWorker.files
    $decisions = ''
    $path = Join-Path $root 'FACTORY-DECISIONS.md'
    if ((Get-FactoryNestedValue $task 'answerHash') -and (Test-Path -LiteralPath $path -PathType Leaf)) {
        $file = Get-Item -LiteralPath $path -Force
        if ($file.LinkType -or $file.Length -gt 32000 -or (Invoke-GoogleWorkerGit $root @('ls-files','--','FACTORY-DECISIONS.md'))) {
            throw 'Google worker: invalid operator decisions file.'
        }
        $decisions = [IO.File]::ReadAllText($path)
    }
    $stage = 'Vertex AI proposal'
    Assert-GoogleWorkerReservation
    $useTools = Test-GoogleWorkerTools $config.googleWorker
    $syncOnly = (Get-FactoryNestedValue $task 'reworkCause') -eq 'google-sync'
    if ($syncOnly) {
        . (Join-Path $PSScriptRoot 'google-worker-sync.ps1')
        Assert-FactoryGoogleSyncReservation $task $config
        if ($head -cne $task.commit -or $task.status -ne 'running') {
            throw 'Google worker: automatic sync requires the retained commit.'
        }
        Write-Host "Google worker synchronizing retained commit $head without a coding turn"
        $proposal = @{action='sync';summary='Synchronized the retained task series and repeated verification.'}
    } elseif ($useTools) {
        $guard = {
            Assert-GoogleWorkerReservation
            if ((Invoke-GoogleWorkerGit $root @('rev-parse','HEAD')) -cne $head -or
                (Invoke-GoogleWorkerGit $root @('status','--porcelain'))) { throw 'Google worker: concurrent worktree change.' }
        }
        $proposal = Invoke-GoogleWorkerTools $context $task $settings $config.googleWorker $files $head $request.instructions $decisions ($task.status -eq 'planning') $guard
    } else {
        $proposal = Get-GoogleWorkerProposal $settings $task $files $request.instructions $decisions ($task.status -eq 'planning')
    }
    Assert-GoogleWorkerReservation
    if ($proposal.action -eq 'plan') {
        $marker = 'FACTORY_PLAN'
        $result = [ordered]@{taskId=$task.id;summary=$proposal.summary;plan=$proposal.summary}
    } elseif ($proposal.action -eq 'blocked') {
        $result.status = 'blocked'
        $result.blockingReason = $proposal.summary
    } else {
        if (-not $syncOnly) {
            $stage = 'applying proposal'
            $paths = @($proposal.files | ForEach-Object { $_.path })
            if ((Invoke-GoogleWorkerGit $root @('rev-parse','HEAD')) -cne $head) { throw 'Google worker: concurrent HEAD change.' }
            if (-not (Test-GoogleWorkerPhpUnit $config.googleWorker)) {
                $fresh = Get-GoogleWorkerFiles $root $config.googleWorker.files
                if (($fresh | ConvertTo-Json -Compress) -cne ($files | ConvertTo-Json -Compress) -or
                    (Invoke-GoogleWorkerGit $root @('status','--porcelain'))) { throw 'Google worker: concurrent worktree change.' }
                foreach ($change in $proposal.files) {
                    $destination = Join-Path $root $change.path
                    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
                    [IO.File]::WriteAllText($destination,$change.content,[Text.UTF8Encoding]::new($false))
                }
            }
            $null = Invoke-GoogleWorkerGit $root (@('add','--') + $paths)
            $null = Invoke-GoogleWorkerGit $root @('diff','--cached','--check')
            $staged = (Invoke-GoogleWorkerGit $root @('diff','--cached','--name-only')) -split '\r?\n'
            if (-not $staged[0] -or @($staged | Where-Object { $_ -cnotin $paths }).Count) {
                throw 'Google worker: unexpected or empty staged diff.'
            }
            Assert-GoogleWorkerReservation
            $null = Invoke-GoogleWorkerGit $root (@('commit','--only','-m',"Implement factory task $($task.id)",'--') + $paths)
        }
        $stage = 'verification lease'
        $leaseScript = Join-Path $PSScriptRoot 'test-lease.ps1'
        $lease = & $leaseScript -Repository $Repository -TaskId $task.id -Action acquire -Phase verify -OwnerPid $PID | ConvertFrom-Json
        if (-not $lease.acquired) { throw 'Google worker: no verification lease.' }
        try {
            $stage = 'task synchronization'
            Assert-GoogleWorkerReservation
            $sync = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile','-File',(Join-Path $PSScriptRoot 'sync-task.ps1'),'-Repository',$Repository,'-TaskId',$task.id,'-Action','prepare','-LeaseToken',$lease.token) -TimeoutSeconds 600 -KillProcessTreeOnTimeout
            if ($sync.exitCode -ne 0) {
                if ($sync.stderr -cmatch '(?m)^FactorySyncLine=([0-9]{1,6})\r?$') {
                    Write-Host "Google worker sync-task.ps1 line $($Matches[1])"
                }
                throw 'Google worker: synchronization failed.'
            }
            $series = $sync.stdout | ConvertFrom-Json -DateKind String
            $stage = 'verification'
            Assert-GoogleWorkerReservation
            if ($syncOnly) {
                if ($series.alreadyCurrent -or $series.oldCommit -cne $head -or $series.commit -ceq $head) {
                    throw 'Google worker: expected a new synchronized tip.'
                }
                $paths = @($series.changedFiles)
                if (-not (Test-FactoryGoogleSyncPaths $config.googleWorker $paths)) {
                    throw 'Google worker: unexpected paths after automatic sync.'
                }
            }
            $merge = Get-FactoryNestedValue $series 'googleMerge'
            if ($merge) {
                # The conflict can belong to a prior commit of this rework.
                # Include the resolved file even when this turn only added tests.
                $paths = @(($paths + @($merge.path)) | Sort-Object -Unique)
                Write-Host "Google worker resolved PHP conflict with $($merge.model) ($($merge.order))"
            }
            $null = Get-GoogleWorkerFiles $root $config.googleWorker.files
            $profile = Get-FactoryProjectProfile $config
            if ($profile -and ($profile.verification -eq 'ci' -or $profile.checks.Count)) {
                $checks = & (Join-Path $PSScriptRoot 'project-checks.ps1') -Repository $Repository -TaskId $task.id -Scope worker -ExpectedCommit $series.commit | ConvertFrom-Json -DateKind String
                $result.tests = @($checks.tests) + @(Invoke-GoogleWorkerSecurityCheck $context $task)
            } else {
                $result.tests = @(Invoke-GoogleWorkerChecks $context $task $config.googleWorker $series.baseCommit $paths)
            }
            Assert-GoogleWorkerReservation
            if ((Invoke-GoogleWorkerGit $root @('rev-parse','HEAD')) -cne $series.commit -or
                (Invoke-GoogleWorkerGit $root @('status','--porcelain'))) { throw 'Google worker: checkout changed during verification.' }
            $result.commit = $series.commit
            $result.baseCommit = $series.baseCommit
            $result.notes = $proposal.summary
        } finally {
            $null = & $leaseScript -Action release -Repository $Repository -TaskId $task.id -Token $lease.token
        }
        $result.status = 'completed'
    }
} catch {
    # Never relay API bodies, credentials, snippets, or test output to the journal.
    $failure = $_
    $result.blockingReason = switch -Regex ($failure.Exception.Message) {
        '^Google worker: [a-zA-Z0-9 .-]+$' { $_; break }
        '^Google Cloud returned no complete response \([A-Z_]{1,40}\)\.$' { $_; break }
        '^Google Cloud inference failed with HTTP [0-9]{3}\.$' { $_; break }
        '^Google Cloud CLI requires reauthentication' { 'Google Cloud CLI requires reauthentication.'; break }
        default { "Google worker failed during $stage."; break }
    }
    Write-Output "$($result.blockingReason) $([IO.Path]::GetFileName($failure.InvocationInfo.ScriptName)) line $($failure.InvocationInfo.ScriptLineNumber)"
}
$null = Get-ReservedGoogleTask
$message = $marker + [Environment]::NewLine + ($result | ConvertTo-Json -Depth 20 -Compress)
$null = Publish-FactoryWorkerEvent -Context $context -Task $task -SessionId $request.sessionId -Worktree $root -Message $message -EventName 'GoogleWorkerStop'
Invoke-FactorySessionIndexSafely 'Google worker stop' { Set-FactorySessionIndexEntry @googleIndexEntry -EndedAt (Get-FactoryUtcTimestamp) }
