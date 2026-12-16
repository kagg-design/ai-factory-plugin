#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [ValidateSet('status', 'questions', 'answer', 'withdraw', 'pause', 'resume', 'import', 'migrate', 'retry', 'configure', 'cycle', 'browser', 'publication', 'dependencies')][string]$Action = 'status',
    [string]$EpicGid = '', [string]$QuestionId = '', [string]$Text = '', [string]$File = '', [string]$EventId = '',
    [ValidateSet('list', 'claim', 'confirm', 'defer', 'absent', 'retry', 'discard')][string]$BrowserAction = 'list',
    [ValidateSet('list','pending','review')][string]$PublicationAction = 'list'
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'rock-common.ps1')
$context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository | ConvertFrom-Json -DateKind String
$config = Read-FactoryJson -Path $context.configPath
if ($Action -eq 'configure') {
    if (-not $File) { throw 'Configure requires a reviewed direct ROCK JSON file.' }
    $reviewed = Get-FactoryRockConfiguration -ConfigPath ([IO.Path]::GetFullPath($File))
    if ($null -eq $reviewed) { throw 'The reviewed direct configuration must be enabled.' }
    $bindings = @($reviewed.orchestrators | ForEach-Object { @($_.ownedTasks) + @($_.watchedTasks) })
    if (-not @($bindings | Where-Object { Test-FactorySamePath ([string]$_.repository) ([string]$context.repositoryRoot) }).Count) { throw 'This project has no reviewed ownership/watch binding.' }
    $destination = Join-Path (Get-FactoryRockCoordinatorPaths $reviewed).root 'config.json'
    $raw = Read-FactoryJson ([IO.Path]::GetFullPath($File))
    foreach ($goal in @($raw.orchestrators)) {
        $validated = Get-FactoryRockOrchestrator $reviewed ([string]$goal.epicGid)
        Set-FactoryProperty $goal 'epicUrl' ([string]$validated.epicUrl)
    }
    # Configure and the coordinator cycle share a runner gate. A membership
    # change must be committed before a cycle can read the installed config.
    $paths = Get-FactoryRockCoordinatorPaths $reviewed
    $runner = New-Object Threading.Mutex($false, $paths.mutexName)
    $runnerOwned = $false
    try {
        try { $runnerOwned = $runner.WaitOne(0) } catch [Threading.AbandonedMutexException] { $runnerOwned = $true }
        if (-not $runnerOwned) { throw 'The shared ROCK coordinator is running; configure after its current cycle.' }
        $mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
        try {
            $memoryMutex = Enter-FactoryMutex -ProjectKey "rock-coordinator-memory-$([IO.Path]::GetFileName($paths.root))-$((Get-FactoryTextSha256 $paths.root).Substring(0,16))"
            try {
                $requestedIds = @($reviewed.orchestrators | ForEach-Object { [string]$_.epicGid } | Sort-Object)
                $memory = $null
                $addedIds = @()
                if (Test-Path -LiteralPath $paths.memory) {
                    $memory = Read-FactoryJson $paths.memory
                    $existingIds = @($memory.goalIds | ForEach-Object { [string]$_ } | Sort-Object)
                    if ([int]$memory.version -ne 1 -or [string]$memory.coordinatorId -cne [string]$reviewed.direct.coordinatorId -or
                        -not $existingIds.Count -or @($existingIds | Select-Object -Unique).Count -ne $existingIds.Count -or
                        @($existingIds | Where-Object { $_ -cnotin $requestedIds }).Count) {
                        throw 'Coordinator memory identity/membership mismatch; removing or replacing goals requires an explicit migration.'
                    }
                    $addedIds = @($requestedIds | Where-Object { $_ -cnotin $existingIds })
                } elseif (Test-Path -LiteralPath "$($paths.memory).previous.bak") {
                    throw 'Coordinator memory is missing but a recovery copy exists.'
                }
                # The preflight above rejects incompatible configs before either
                # installed config or project settings are written.
                Write-FactoryJsonAtomic $destination $raw
                $settings = Get-FactoryNestedValue $config 'rocks'
                if ($null -eq $settings) { $settings = [pscustomobject]@{}; Set-FactoryProperty $config 'rocks' $settings }
                Set-FactoryProperty $settings 'enabled' $true
                Set-FactoryProperty $settings 'configPath' $destination
                Write-FactoryJsonAtomic $context.configPath $config
                if ($addedIds.Count) {
                    $memory.goalIds = $requestedIds
                    $memory.revision = [long]$memory.revision + 1
                    Write-FactoryRockJson $paths.memory $memory
                }
            } finally { Exit-FactoryMutex $memoryMutex }
        } finally { Exit-FactoryMutex $mutex }
    } finally { if ($runnerOwned) { $runner.ReleaseMutex() }; $runner.Dispose() }
    [pscustomobject]@{ configured = $true; configurationPath = $destination; repository = [string]$context.repositoryRoot; factoryPauseAndActivityPreserved = $true } | ConvertTo-Json -EscapeHandling EscapeHtml
    return
}
$rock = Get-FactoryRockConfiguration -Config $config
if ($null -eq $rock) { throw 'Direct ROCK is disabled for this project. Configure rocks.enabled and rocks.configPath.' }
if($Action -eq 'migrate'){
    if(-not $File -or $EpicGid){throw 'Use: factory rock migrate --file WORKING_CONTEXT_MANIFEST'}
    Import-FactoryRockWorkingContext $rock $context $File|ConvertTo-Json -EscapeHandling EscapeHtml -Depth 15
    return
}
if ($Action -in @('answer', 'withdraw', 'import', 'retry') -and -not $EpicGid) { throw 'This action requires a ROCK epic GID.' }
if ($Action -in @('pause', 'resume') -and (-not $EpicGid -or $EpicGid -ceq 'all')) {
    $null = Update-FactoryRockCoordinatorMemory $rock { param($record) $record.paused = $Action -eq 'pause' }
    if ($Action -eq 'resume') { Start-FactoryRockService -Context $context -Config $config }
    Write-Output "Shared ROCK coordinator: $Action. Factory activity and pause flags are preserved."
    return
}
if ($EpicGid) { $null = Get-FactoryRockOrchestrator $rock $EpicGid }
if ($Action -eq 'publication') {
    if (-not (Test-FactoryRockCoordinatorPublication $rock)) { throw 'Coordinator-owned publication is not enabled.' }
    if ($PublicationAction -eq 'review') {
        if (-not $File) { throw 'Publication review requires a receipt file.' }
        Submit-FactoryRockPublicationReview $rock $context $File | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 15
        Start-FactoryRockService -Context $context -Config $config
    } elseif ($PublicationAction -eq 'pending') {
        Sync-FactoryRockPublicationProposals $rock
        @(Get-FactoryRockBrowserItems $rock | Where-Object { $_.status -in @('pending','claimed','blocked') -and (-not $EpicGid -or $_.rockId -ceq $EpicGid) }) | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30
    } else {
        @(Get-FactoryRockPublicationReviews $rock ([string]$context.repositoryRoot) | Where-Object { -not $EpicGid -or $_.rockId -ceq $EpicGid }) | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 25
    }
    return
}
if ($Action -eq 'cycle') {
    . (Join-Path $PSScriptRoot 'rock-actions.ps1')
    Invoke-FactoryRockCoordinatorCycle $rock -Epic $EpicGid | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 8
    return
}
if ($Action -eq 'browser') {
    Invoke-FactoryRockBrowserControl $rock -Action $BrowserAction -EpicGid $EpicGid -ReceiptFile $File | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30
    return
}
if ($Action -eq 'dependencies') {
    foreach ($goal in @($rock.orchestrators)) {
        if ($EpicGid -and [string]$goal.epicGid -cne $EpicGid) { continue }
        foreach ($binding in @($goal.ownedTasks)) { [pscustomobject]@{ rockId = [string]$goal.epicGid; taskId = [string]$binding.taskId; repository = [string]$binding.repository; prerequisites = Test-FactoryRockPrerequisites $rock ([string]$binding.taskId) ([string]$binding.repository) } | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20 -Compress }
    }
    return
}
if ($Action -eq 'withdraw') {
    if (-not $QuestionId -or -not $Text.Trim() -or $Text.Length -gt 16000) { throw 'Withdraw requires an agent question ID and a review reason.' }
    # A supervisor may withdraw an erroneous agent question, never manufacture
    # an operator answer or approval. An already published question needs a visible correction.
    $paths = Get-FactoryRockCoordinatorPaths $rock
    $browserId = Get-FactoryTextSha256 "browser/$EpicGid/comment/$QuestionId"
    $browserPath = Join-Path $paths.outbox "$browserId.json"
    $browserMutex = Enter-FactoryMutex -ProjectKey "rock-browser-$((Get-FactoryTextSha256 $paths.root).Substring(0,16))"
    try {
        $item = if (Test-Path -LiteralPath $browserPath) { Read-FactoryJson $browserPath } else { $null }
        if ($null -ne $item -and ($item.status -notin @('pending', 'superseded') -or [bool]$item.needsVerification)) { throw 'Inspect uncertain/published browser work before withdrawing this question.' }
        $null = Update-FactoryRockMemory $rock $EpicGid {
            param($memory)
            $question = @($memory.questions | Where-Object { [string]$_.id -ceq $QuestionId })
            if ($question.Count -ne 1 -or $question[0].status -notin @('open', 'withdrawn')) { throw 'Only an open agent question can be withdrawn.' }
            $question[0].status = 'withdrawn'
            Set-FactoryProperty $question[0] 'reviewReason' $Text
            Set-FactoryProperty $question[0] 'reviewedAt' (Get-FactoryUtcTimestamp)
            $reviewKey = "withdraw/$QuestionId"
            if (-not @($memory.decisions | Where-Object { [string](Get-FactoryNestedValue $_ 'reviewId') -ceq $reviewKey }).Count) {
                $memory.decisions = @($memory.decisions) + @([pscustomobject]@{actor='factory-supervisor';reviewId=$reviewKey;questionId=$QuestionId;text="Agent question withdrawn: $Text No operator answer or approval was recorded.";createdAt=Get-FactoryUtcTimestamp})
            }
        }
        if ($null -ne $item) { $item.status = 'superseded'; $item.error = $Text; Write-FactoryRockJson $browserPath $item }
    } finally { Exit-FactoryMutex $browserMutex }
    Write-Output 'Agent question withdrawn with review reason. No operator answer or approval was recorded.'
    return
}
if ($Action -eq 'answer') {
    if (-not $QuestionId -or -not $Text.Trim() -or $Text.Length -gt 16000) { throw 'Answer requires question ID and 1-16000 characters.' }
    $null = Update-FactoryRockMemory $rock $EpicGid {
        param($memory)
        $question = @($memory.questions | Where-Object { [string]$_.id -ceq $QuestionId })
        if ($question.Count -ne 1) { throw 'Unknown ROCK question.' }
        if ($question[0].status -eq 'answered') {
            if ([string]$question[0].answer -cne $Text) { throw 'Question already has a different answer.' }
            return
        }
        $question[0].status = 'answered'; $question[0].answer = $Text
        $memory.decisions = @($memory.decisions) + @([pscustomobject]@{ actor = 'operator'; text = $Text; questionId = $QuestionId; createdAt = Get-FactoryUtcTimestamp })
    }
    $null = Add-FactoryRockEvent $rock $EpicGid "operator-answer/$QuestionId" @{ kind = 'operator-answer'; questionId = $QuestionId; text = $Text; owner = $false }
    Start-FactoryRockService -Context $context -Config $config
    Write-Output 'Operator answer saved; ROCK will continue. This does not approve code, GO or a merge gate.'
    return
}
if ($Action -in @('pause', 'resume')) {
    $null = Update-FactoryRockMemory $rock $EpicGid { param($memory) $memory.paused = $Action -eq 'pause' }
    if ($Action -eq 'resume') { Start-FactoryRockService -Context $context -Config $config }
    Write-Output "ROCK $EpicGid`: $Action. Factory pause/approval policies remain in effect."
    return
}
if ($Action -eq 'import') {
    if (-not $File -or -not (Test-Path -LiteralPath $File -PathType Leaf)) { throw 'Import requires an existing UTF-8 snapshot file.' }
    $snapshot = [IO.File]::ReadAllText([IO.Path]::GetFullPath($File), (New-Object Text.UTF8Encoding($false, $true)))
    if (-not $snapshot.Trim() -or $snapshot.Length -gt 1000000) { throw 'Snapshot must contain 1-1000000 characters.' }
    $paths = Get-FactoryRockPaths $rock $EpicGid
    $id = Get-FactoryTextSha256 $snapshot
    $destination = Join-Path $paths.root "sources\$id.json"
    Write-FactoryJsonAtomic -Path $destination -Value @{ content = $snapshot; importedAt = Get-FactoryUtcTimestamp; sourceFile = [IO.Path]::GetFileName($File); authority = 'source-material' }
    $null = Update-FactoryRockMemory $rock $EpicGid {
        param($memory)
        $sources = @((Get-FactoryNestedValue $memory 'sources' @()))
        if ($destination -cnotin $sources) { Set-FactoryProperty $memory 'sources' @($sources + @($destination)) }
        Set-FactoryProperty $memory 'sourceRefreshRequired' $false
        Set-FactoryProperty $memory 'sourcesUpdatedAt' (Get-FactoryUtcTimestamp)
    }
    $null = Add-FactoryRockEvent $rock $EpicGid "source-import/$id" @{ kind = 'source-import'; taskId = ''; repository = ''; owner = $false; snapshot = $destination }
    Write-Output "Saved source snapshot: $destination. Imported text does not grant operator authority."
    return
}
if ($Action -eq 'retry') {
    if ($EventId -notmatch '^[0-9a-f]{64}$') { throw 'Retry requires a full native event ID.' }
    $paths = Get-FactoryRockPaths $rock $EpicGid
    $path = Join-Path $paths.events "$EventId.json"
    $mutex = New-Object Threading.Mutex($false, (Get-FactoryRockCoordinatorPaths $rock).mutexName)
    $owns = $false
    try {
        try { $owns = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owns = $true }
        if (-not $owns) { throw 'ROCK runner is busy; retry after its current cycle.' }
        $event = Read-FactoryJson -Path $path
        if ($event.status -ne 'failed') { throw 'Only failed events can be retried; completed actions are never replayed.' }
        if ($event.sourcesUpdatedAt -and [string]$event.sourcesUpdatedAt -cne [string](Get-FactoryNestedValue (Read-FactoryRockMemory $rock $EpicGid) 'sourcesUpdatedAt')) {
            $event.result = $null
            $event.sourcesUpdatedAt = $null
            # Keep receipts from actions already applied before the source import.
        }
        $event.status = 'pending'; $event.attempts = 0; $event.applyAttempts = 0; $event.retryAt = $null; $event.error = $null
        Write-FactoryJsonAtomic -Path $path -Value $event
    } finally { if ($owns) { $mutex.ReleaseMutex() }; $mutex.Dispose() }
    Start-FactoryRockService -Context $context -Config $config
    return
}
foreach ($item in @($rock.orchestrators)) {
    if ($EpicGid -and [string]$item.epicGid -cne $EpicGid) { continue }
    $paths = Get-FactoryRockPaths $rock ([string]$item.epicGid)
    $memory = Read-FactoryRockMemory $rock ([string]$item.epicGid)
    Write-Output "ROCK $($item.name) / $($item.epicGid) / revision $($memory.revision) / paused $($memory.paused)"
    Write-Output "Memory: $($paths.root)"
    if ([bool](Get-FactoryNestedValue $memory 'sourceRefreshRequired' $false)) { Write-Output "Browser source refresh required: factory rock import $($item.epicGid) --file SNAPSHOT" }
    if ($Action -eq 'status') {
        $coordinator = Read-FactoryRockCoordinatorMemory $rock
        Write-Output "Shared coordinator: $($coordinator.coordinatorId), revision $($coordinator.revision)"
        Write-Output ([string]$memory.summary)
        $events = if (Test-Path -LiteralPath $paths.events) { @(Get-ChildItem -LiteralPath $paths.events -Filter '*.json' -File | ForEach-Object { Read-FactoryJson $_.FullName }) } else { @() }
        Write-Output "Events: pending $(@($events | Where-Object status -eq 'pending').Count), failed $(@($events | Where-Object status -eq 'failed').Count), completed $(@($events | Where-Object status -eq 'completed').Count)"
        foreach ($event in @($events | Where-Object status -eq 'failed')) { Write-Output "Failed $($event.id): $($event.error)" }
        foreach ($event in @($events | Where-Object { $_.status -eq 'pending' -and $_.error })) { Write-Output "Pending $($event.id): $($event.error)" }
    }
    foreach ($question in @($memory.questions | Where-Object status -eq 'open')) {
        Write-Output "Question $($question.id): $($question.text)"
        Write-Output "factory rock answer $($item.epicGid) $($question.id) --text YOUR_ANSWER"
    }
}
