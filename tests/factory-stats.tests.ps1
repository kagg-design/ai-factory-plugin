#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/completed-archive.ps1')
. (Join-Path $PluginRoot 'scripts/factory-stats.ps1')

function Assert-Stats {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$now = [datetime]'2026-11-08T12:00:00Z'
$reviewed = '2026-11-08T10:00:00Z'
$approved = '2026-11-08T10:10:00Z'
$task = [pscustomobject]@{
    id = 'done-a'; title = 'Done A'; commit = 'a' * 40; status = 'done'; attempts = 1
    source = $null; review = [pscustomobject]@{ reviewedAt = $reviewed }; approval = $null
}
$archiveRow = New-FactoryCompletedArchiveRow -Task $task -Outcome development -LandedAt '2026-11-08T11:00:00Z' -ApprovalAudit ([pscustomobject]@{ source = 'operator'; approvedAt = $approved })
Assert-Stats ($archiveRow.approvalSource -eq 'operator' -and $archiveRow.reviewedAt.StartsWith('2026-11-08T10:00:00') -and
    $archiveRow.approvedAt.StartsWith('2026-11-08T10:10:00')) 'Completion lost approval evidence after task approval was cleared.'
Assert-Stats ([Text.Encoding]::UTF8.GetByteCount(($archiveRow | ConvertTo-Json -Compress -Depth 5) + [char]10) -lt 1024) 'Attention metadata exceeded archive row bound.'
$largeTask = [pscustomobject]@{
    id=('i' * 128); title=('T' * 220); commit=('a' * 40); attempts=1
    source=[pscustomobject]@{ adapter='local'; id=('s' * 128); url=('https://example.test/' + ('u' * 187)) }
    review=[pscustomobject]@{ reviewedAt=$reviewed }; approval=$null
}
$largeRow = New-FactoryCompletedArchiveRow -Task $largeTask -Outcome development -LandedAt '2026-11-08T11:00:00Z' -ApprovalAudit ([pscustomobject]@{ source='operator'; approvedAt=$approved })
Assert-Stats ($null -eq $largeRow.PSObject.Properties['approvalSource'] -and $largeRow.source.url -and
    [Text.Encoding]::UTF8.GetByteCount(($largeRow | ConvertTo-Json -Compress -Depth 5) + [char]10) -lt 1024) 'Optional stats displaced archive identity or source URL.'

$autoRow = [pscustomobject]@{ id='done-b'; commit=('b' * 40); landedAt='2026-11-08T11:30:00Z'; approvalSource='auto-go' }
$oldRow = [pscustomobject]@{ id='old'; commit=('c' * 40); landedAt='2026-10-01T12:00:00Z'; approvalSource='operator' }
$unknownRow = [pscustomobject]@{ id='done-c'; commit=('d' * 40); landedAt='2026-11-08T10:30:00Z' }
$history = [pscustomobject]@{ rows = @($archiveRow, $autoRow, $oldRow, $unknownRow); warnings = @() }
$state = [pscustomobject]@{ tasks = @(
    [pscustomobject]@{
        id='waiting'; status='approved'
        review=[pscustomobject]@{ reviewedAt='2026-11-08T11:00:00Z' }
        approval=[pscustomobject]@{ commit=('e' * 40); source='operator'; approvedAt='2026-11-08T11:20:00Z' }
    },
    [pscustomobject]@{ id='done-a'; status='done'; review=$task.review; approval=$null }
) }
$stats = Get-FactoryAttentionStats -State $state -History $history -Days 14 -NowUtc $now
Assert-Stats ($stats.completed -eq 3 -and $stats.operatorCompletions -eq 1 -and
    $stats.autoGoCompletions -eq 1 -and $stats.unknownApprovalSource -eq 1) 'Stats miscounted recent completed tasks or unknown approval sources.'
Assert-Stats ($stats.operatorWaitSamples -eq 2 -and $stats.operatorWaitP50Minutes -eq 15 -and
    $stats.operatorWaitP90Minutes -eq 19 -and $stats.approvedWaiting -eq 1) 'Operator wait percentiles or pending count are wrong.'
$empty = Get-FactoryAttentionStats -State ([pscustomobject]@{ tasks=@() }) -History ([pscustomobject]@{ rows=@(); warnings=@() }) -Days 14 -NowUtc $now
Assert-Stats ($empty.completed -eq 0 -and $empty.operatorWaitSamples -eq 0 -and
    $null -eq $empty.operatorWaitP50Minutes) 'Empty metrics window invented values.'

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-stats-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixtureRoot 'repository'
$savedHome = $env:CLAUDE_FACTORY_HOME
try {
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git init --quiet $repository
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixtureRoot 'runtime'
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $currentTask = [pscustomobject]@{
        id='archived'; title='Archived task'; commit=('f' * 40); status='done'; attempts=1; source=$null
        review=[pscustomobject]@{ reviewedAt=([datetime]::UtcNow.AddMinutes(-10).ToString('o')) }; approval=$null
    }
    $currentRow = New-FactoryCompletedArchiveRow -Task $currentTask -Outcome development -LandedAt ([datetime]::UtcNow.ToString('o')) -ApprovalAudit ([pscustomobject]@{
        source='operator'; approvedAt=([datetime]::UtcNow.AddMinutes(-5).ToString('o'))
    })
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
    try { $null = Add-FactoryCompletedArchiveRows -Context $context -Rows @($currentRow) }
    finally { Exit-FactoryMutex -Mutex $mutex }
    $statePath = [string]$context.statePath
    $configPath = [string]$context.configPath
    $archivePath = Get-FactoryCompletedArchivePath $context
    $stateTime = [IO.File]::GetLastWriteTimeUtc($statePath)
    $configTime = [IO.File]::GetLastWriteTimeUtc($configPath)
    $archiveTime = [IO.File]::GetLastWriteTimeUtc($archivePath)
    $output = & pwsh -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') stats --days 14 -Repository $repository | Out-String
    Assert-Stats ($LASTEXITCODE -eq 0 -and $output -match 'Factory stats' -and $output -match 'Completed: 1' -and
        $output -match 'Approval source: operator 1' -and $output -match '1 samples') 'Public stats command lost archived attention evidence.'
    Assert-Stats ([IO.File]::GetLastWriteTimeUtc($statePath) -eq $stateTime -and
        [IO.File]::GetLastWriteTimeUtc($configPath) -eq $configTime -and
        [IO.File]::GetLastWriteTimeUtc($archivePath) -eq $archiveTime) 'Stats rewrote state, config, or archive.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $fullFixture = [IO.Path]::GetFullPath($fixtureRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
    if ((Split-Path -Parent $fullFixture) -ne $tempRoot -or (Split-Path -Leaf $fullFixture) -notlike 'factory-stats-*') {
        throw "Unsafe stats fixture cleanup: $fullFixture"
    }
    Remove-Item -LiteralPath $fullFixture -Recurse -Force
}
Write-Host 'Factory attention stats tests passed.' -ForegroundColor Green
