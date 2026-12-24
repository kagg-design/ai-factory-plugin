#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/attention-state.ps1')

function Assert-Report { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Save-ReportState { param($Context, $State)
    $mutex = Enter-FactoryMutex -ProjectKey $Context.projectKey
    try { Write-FactoryJsonAtomic $Context.statePath $State } finally { Exit-FactoryMutex $mutex }
}
function Invoke-ReportSource { param([string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess -Command pwsh -Arguments (@('-NoProfile', '-File',
        (Join-Path $PluginRoot 'scripts/source-completion.ps1'), '-Repository', $repository) + $Arguments) -TimeoutSeconds 60
    return $run
}
function Invoke-ReportCli { param([string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess -Command pwsh -Arguments (@('-NoProfile', '-File',
        (Join-Path $PluginRoot 'factory.ps1'), '-Repository', $repository) + $Arguments) -TimeoutSeconds 90
    if ($run.exitCode) { throw $run.output }
    return $run.stdout
}
function New-ReportTask([string]$Id) {
    $copy = $task | ConvertTo-Json -Depth 10 | ConvertFrom-Json -DateKind String
    $copy.id = $Id
    $copy.source.id = $Id
    $copy.url = $copy.source.url = "https://app.asana.com/0/0/$Id"
    return $copy
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-production-report-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$savedHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    & git -C $repository init -q
    if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the production report fixture.' }
    $context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize) | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $state = Read-FactoryJson $context.statePath
    $state.active = $true
    $sha = 'b' * 40
    $ticket = 'https://app.asana.com/0/0/7001'
    $task = [pscustomobject]@{
        id = '7001'; title = 'Tidy the export label'; status = 'done'; asanaMode = $false; url = $ticket
        source = [pscustomobject]@{ adapter = 'asana'; id = '7001'; url = $ticket }
        commit = $sha; runId = 'run-1'; attempts = 1; updatedAt = Get-FactoryUtcTimestamp
        workerResult = [pscustomobject]@{ commit = $sha; tests = @([pscustomobject]@{ command = 'pwsh -File C:\work\secret\run.ps1'; status = 'passed' }, [pscustomobject]@{ status = 'skipped' }) }
        review = [pscustomobject]@{
            verdict = 'approved'; commit = $sha; runtime = 'claude'; model = 'fixture'
            summary = 'Renames the label in C:' + '\Users\someone\repo\app.php and /home/ci/build/x.txt; token=ghp_abcdefghijklmnopqrstuvwxyz0123 kept. Checked on http://localhost:8080/wp-admin, staging.example.com and 10.0.4.7:3306. See scripts/app.php and https://github.com/example/app/pull/12.'
            humanCall = [pscustomobject]@{ required = $false; reason = '' }
            integrationPlan = [pscustomobject]@{ developmentBranch = 'develop'; productionBranch = 'main' }
        }
        approval = [pscustomobject]@{ commit = $sha; source = 'auto-go' }
        integration = [pscustomobject]@{ status = 'published'; taskCommit = $sha; mergeCommit = 'd' * 40 }
        production = [pscustomobject]@{ status = 'published'; mergeCommit = 'e' * 40 }
        pr = [pscustomobject]@{ url = 'https://github.com/example/app/pull/12' }
    }
    $state.tasks = @($task)
    Save-ReportState $context $state

    $report = Get-FactoryLowRiskProductionReport $task $config
    Assert-Report ($null -ne $report -and $report.kind -ceq 'low-risk-production' -and $report.commit -ceq $sha -and
        $report.production.mergeCommit -ceq ('e' * 40) -and $report.verification.workerChecks.passed -eq 1 -and
        $report.verification.workerChecks.skipped -eq 1 -and $report.pr -ceq $task.pr.url) 'The structured production report is incomplete.'
    $serialized = $report | ConvertTo-Json -Depth 10 -Compress
    foreach ($leak in @('C:\\Users', '/home/ci', 'ghp_abc', 'C:\\work', 'run.ps1', 'localhost', 'wp-admin', 'staging.example', '10.0.4.7')) {
        Assert-Report (-not $serialized.Contains($leak)) "The production report leaked '$leak'."
    }
    Assert-Report ($report.text -match 'scripts/app\.php' -and $report.text -match 'pull/12' -and $report.text.StartsWith('DONE (factory):') -and
        $report.text.Contains($report.marker)) 'The production report text lost its public facts or marker.'
    Assert-Report ((Get-FactoryLowRiskProductionReport $task $config).fingerprint -ceq $report.fingerprint) 'The report fingerprint is not stable on retry.'
    # The Factory scan is reported separately. A worker's row for it is not a
    # passed check, a failed one still counts, and the summary is redacted.
    Assert-Report ($report.verification.security.scope -ceq 'missing' -and $report.text.Contains('Security: not recorded')) 'A missing security record was not reported.'
    $scanned = $task | ConvertTo-Json -Depth 10 | ConvertFrom-Json -DateKind String
    $native = [pscustomobject]@{ command = 'security-check.ps1'; status = 'passed' }
    $scanned.workerResult.tests = @($scanned.workerResult.tests) + @($native)
    $scanned | Add-Member -NotePropertyName security -NotePropertyValue ([pscustomobject]@{ status = 'skipped'; reason = 'not-configured'
        summary = 'not configured for this repo'; exitCode = 0; commit = $sha; attempt = 1 })
    $seen = Get-FactoryLowRiskProductionReport $scanned $config
    Assert-Report ($seen.verification.workerChecks.passed -eq 1 -and $seen.verification.workerChecks.failed -eq 0 -and
        $seen.verification.security.status -ceq 'skipped' -and $seen.verification.security.scope -ceq 'current' -and
        $seen.text.Contains('worker checks 1 passed, 0 failed, 1 skipped.') -and
        $seen.text.Contains('Security: skipped - not configured for this repo (commit bbbbbbbb, attempt 1)')) "The report counted a skipped scan as a pass: $($seen.text)"
    $native.command = 'pwsh -File scripts/security-check.ps1 -TaskId x | tail -5'
    Assert-Report ((Get-FactoryLowRiskProductionReport $scanned $config).verification.workerChecks.passed -eq 1) 'The report counted a piped security check as a passed worker check.'
    $native.command = 'security-check.ps1'; $native.status = 'failed'
    $scanned.security.status = 'passed'; $scanned.security.summary = 'Summary: clean, log in C:' + '\Users\someone\scan.txt'
    $seen = Get-FactoryLowRiskProductionReport $scanned $config
    Assert-Report ($seen.verification.workerChecks.failed -eq 1 -and $seen.text.Contains('Security: passed - Summary: clean, log in [path]') -and
        -not ($seen | ConvertTo-Json -Depth 10).Contains('someone')) "The report hid a failed row or leaked a local path: $($seen.text)"
    # Cleanup clears the live approval and keeps its source in completedApproval.
    $cleaned = $task | ConvertTo-Json -Depth 10 | ConvertFrom-Json -DateKind String
    $cleaned.approval = $null
    $cleaned | Add-Member -NotePropertyName completedApproval -NotePropertyValue ([pscustomobject]@{ source = 'auto-go'; commit = $sha; approvedAt = '' })
    Assert-Report ((Get-FactoryLowRiskProductionReport $cleaned $config).fingerprint -ceq $report.fingerprint) 'A cleaned-up auto-GO task lost its production report.'
    $cleaned.completedApproval.source = 'operator'
    Assert-Report ($null -eq (Get-FactoryLowRiskProductionReport $cleaned $config)) 'A cleaned-up operator GO produced a low-risk report.'

    foreach ($mutation in @(
        { param($t) $t.approval.source = 'operator' },
        { param($t) $t.review.humanCall = [pscustomobject]@{ required = $true; reason = 'Touches secrets.' } },
        { param($t) $t.review.PSObject.Properties.Remove('humanCall') },
        { param($t) $t.production.status = 'failed' },
        { param($t) $t.status = 'production' },
        { param($t) $t.source.adapter = 'local' }
    )) {
        $copy = $task | ConvertTo-Json -Depth 10 | ConvertFrom-Json -DateKind String
        & $mutation $copy
        Assert-Report ($null -eq (Get-FactoryLowRiskProductionReport $copy $config)) "A report was built for an ineligible task: $mutation"
    }
    $rock = $task | ConvertTo-Json -Depth 10 | ConvertFrom-Json -DateKind String
    $rock | Add-Member -NotePropertyName rockId -NotePropertyValue '9001'
    Assert-Report ($null -ne (Get-FactoryLowRiskProductionReport $rock $config) -and $null -eq (Get-FactoryPendingProductionReport $rock $config)) 'A ROCK-owned ticket bypassed its coordinator.'

    $first = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    $edges = @($first.events | Where-Object kind -eq 'production-report')
    Assert-Report ($edges.Count -eq 1 -and $edges[0].aiActionable -and -not $edges[0].humanDecision) 'Production report did not raise one AI-actionable edge.'
    $again = Sync-FactoryAttentionState -Context $context -State $state -Config $config
    Assert-Report ($again.revision -eq $first.revision) 'An unchanged production report raised a duplicate edge.'

    $listed = (Invoke-ReportSource @('-Action', 'reports')).stdout | ConvertFrom-Json -DateKind String -NoEnumerate
    Assert-Report ($listed.Count -eq 1 -and $listed[0].fingerprint -ceq $report.fingerprint) 'factory source reports did not list the pending report.'
    $receiptPath = Join-Path $fixture 'receipt.json'
    Write-FactoryJsonAtomic $receiptPath ([pscustomobject]@{ fingerprint = $report.fingerprint; url = $ticket; observedText = 'DONE (factory): unrelated' })
    $wrong = Invoke-ReportSource @('-Action', 'report', '-TaskId', '7001', '-File', $receiptPath)
    Assert-Report ($wrong.exitCode -ne 0 -and $wrong.output -match 'report marker') 'A receipt without the marker was accepted.'
    Write-FactoryJsonAtomic $receiptPath ([pscustomobject]@{ fingerprint = $report.fingerprint; url = $ticket; observedText = $report.text })
    $confirmed = (Invoke-ReportSource @('-Action', 'report', '-TaskId', '7001', '-File', $receiptPath)).stdout | ConvertFrom-Json -DateKind String
    $retried = (Invoke-ReportSource @('-Action', 'report', '-TaskId', '7001', '-File', $receiptPath)).stdout | ConvertFrom-Json -DateKind String
    Assert-Report ($confirmed.confirmed -and $retried.alreadyConfirmed) 'Report confirmation was not idempotent.'
    $remaining = (Invoke-ReportSource @('-Action', 'reports')).stdout | ConvertFrom-Json -DateKind String -NoEnumerate
    $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) '7001'
    Assert-Report ($remaining.Count -eq 0 -and $saved.productionReport.fingerprint -ceq $report.fingerprint -and
        $saved.productionReport.report.kind -ceq 'low-risk-production') 'The confirmed report stayed pending or lost its structured record.'
    $after = Sync-FactoryAttentionState -Context $context -State (Read-FactoryJson $context.statePath) -Config $config
    Assert-Report ($after.revision -eq $first.revision -and -not @($after.activeKeys | Where-Object { $_ -like '*production-report*' }).Count) 'A confirmed report raised or kept an edge.'
    # One project can decline Asana comments without touching its previously
    # posted report, the source completion channel, or a second checkout.
    $other = Join-Path $fixture 'other'
    & git init -q $other
    $otherContext = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $other -Initialize | ConvertFrom-Json -DateKind String
    $otherState = Read-FactoryJson $otherContext.statePath
    $otherState.tasks = @((New-ReportTask '7002'))
    Save-ReportState $otherContext $otherState
    $otherConfigBefore = [IO.File]::ReadAllText($otherContext.configPath)
    $otherStateBefore = [IO.File]::ReadAllText($otherContext.statePath)

    $state = Read-FactoryJson $context.statePath
    $pendingTask = New-ReportTask '7002'
    $pendingReport = Get-FactoryPendingProductionReport $pendingTask $config
    $state.tasks = @($saved, $pendingTask)
    Save-ReportState $context $state
    $beforeOff = Sync-FactoryAttentionState $context $state $config
    $edge = @($beforeOff.events | Where-Object { $_.kind -eq 'production-report' -and $_.taskId -eq '7002' })
    Assert-Report ($edge.Count -eq 1 -and $edge[0].key -in $beforeOff.activeKeys) 'Default-on report missing.'
    $current = Invoke-ReportCli @('source','asana-reports') | ConvertFrom-Json
    Assert-Report ($current.enabled -and $current.projectKey -ceq $context.projectKey -and -not $current.declined.Count) 'Reading the setting changed reports.'
    $off = Invoke-ReportCli @('source','asana-reports','off') | ConvertFrom-Json
    Assert-Report (-not $off.enabled -and $off.declined.Count -eq 1 -and $off.declined[0].marker -ceq $pendingReport.marker) 'Wrong operator decision.'
    $disabled = Read-FactoryJson $context.configPath
    $state = Read-FactoryJson $context.statePath
    $closed = Get-FactoryTask $state '7002'
    $decision = $closed.productionReport
    Assert-Report ($disabled.asana.postProductionReports -eq $false -and $decision.status -eq 'declined' -and
        $decision.reason -ceq 'declined by the operator' -and $decision.declinedAt -and
        $decision.fingerprint -ceq $pendingReport.fingerprint -and -not $decision.PSObject.Properties['reportedAt'] -and
        $closed.status -eq 'done' -and $closed.production.mergeCommit -ceq $task.production.mergeCommit) 'Decline lost release history or fabricated a posted report.'
    Assert-Report ((Get-FactoryTask $state '7001').productionReport.reportedAt -ceq $saved.productionReport.reportedAt) 'A posted receipt changed.'
    $journal = Read-FactoryJson (Get-FactoryAttentionPath $context)
    Assert-Report ($edge[0].key -notin $journal.activeKeys -and $edge[0].key -notin $journal.events.key) 'A delayed consumer could post a declined report.'
    Write-FactoryJsonAtomic $receiptPath @{fingerprint=$pendingReport.fingerprint;url=$pendingTask.url;observedText=$pendingReport.text}
    $late = Invoke-ReportSource @('-Action','report','-TaskId','7002','-File',$receiptPath)
    Assert-Report ($late.exitCode -ne 0 -and $late.output -match 'declined by the operator') 'Declined report was treated as confirmed.'
    $againOff = Invoke-ReportCli @('source','asana-reports','off') | ConvertFrom-Json
    Assert-Report ($againOff.declined.Count -eq 0) 'Repeated off declined a report twice.'

    $future = New-ReportTask '7003'
    $state.tasks += $future
    Save-ReportState $context $state
    $events = @(Get-FactoryOperatorActionEvents $state $disabled)
    Assert-Report (-not @($events | Where-Object kind -eq 'production-report').Count -and
        @($events | Where-Object { $_.kind -eq 'source-completion' -and $_.taskId -eq '7002' }).Count -eq 1) 'Off suppressed source completion or raised a report.'
    $noReports = (Invoke-ReportSource @('-Action','reports')).stdout | ConvertFrom-Json -NoEnumerate
    Assert-Report ($noReports.Count -eq 0) 'Disabled report was listed for posting.'
    $github = New-ReportTask '7004'
    $github.source.adapter = 'github'
    $github.url = 'https://github.com/example/app/issues/1'
    Assert-Report ($null -ne (Get-FactoryPendingProductionReport $github $disabled)) 'Asana policy affected GitHub.'
    Assert-Report ($null -eq (Get-FactoryLowRiskProductionReport $rock $disabled)) 'ROCK received a disabled Asana comment.'
    foreach ($item in $state.tasks) {
        $completion = Get-FactoryPendingSourceCompletion $item $disabled
        Write-FactoryJsonAtomic $receiptPath @{fingerprint=$completion.fingerprint;url=$item.url;completed=$true;observedText='Completed'}
        $done = Invoke-ReportSource @('-Action','confirm','-TaskId',$item.id,'-File',$receiptPath)
        Assert-Report ($done.exitCode -eq 0 -and ($done.stdout | ConvertFrom-Json).confirmed) "Source completion failed: $($done.output)"
    }
    $state = Read-FactoryJson $context.statePath
    Assert-Report (-not @(Get-FactoryOperatorActionEvents $state $disabled | Where-Object aiActionable).Count) 'Off left an AI action after source confirmation.'
    $history = Invoke-ReportCli @('status','done','-NoReconcile')
    Assert-Report ($history -match 'AI actions 0' -and $history -match '7002') 'Done history or AI count changed unexpectedly.'
    $otherConfig = Read-FactoryJson $otherContext.configPath
    Assert-Report ($otherConfig.asana.postProductionReports -and $null -ne (Get-FactoryPendingProductionReport $otherState.tasks[0] $otherConfig) -and
        [IO.File]::ReadAllText($otherContext.configPath) -ceq $otherConfigBefore -and [IO.File]::ReadAllText($otherContext.statePath) -ceq $otherStateBefore) 'A second project changed.'
    Sync-FactoryDisabledAsanaReports $context $state $disabled
    $state = Read-FactoryJson $context.statePath
    Assert-Report ((Get-FactoryTask $state '7003').productionReport.status -eq 'declined') 'A disabled release could be posted later.'
    # A release between scheduler ticks must also stay closed after re-enabling.
    $state.tasks += New-ReportTask '7006'
    Save-ReportState $context $state
    $on = Invoke-ReportCli @('source','asana-reports','on') | ConvertFrom-Json
    $state = Read-FactoryJson $context.statePath
    $enabled = Read-FactoryJson $context.configPath
    Assert-Report ($on.enabled -and $on.declined.Count -eq 1 -and $on.declined[0].taskId -eq '7006' -and
        $null -ne (Get-FactoryPendingProductionReport (New-ReportTask '7005') $enabled) -and
        -not @(Get-FactoryOperatorActionEvents $state $enabled | Where-Object kind -eq 'production-report').Count) 'Re-enabling resurrected old reports or blocked fresh ones.'
    Write-Output 'Production reports passed (redaction, eligibility, idempotent receipt, project opt-out, decline, history and source completion).'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
