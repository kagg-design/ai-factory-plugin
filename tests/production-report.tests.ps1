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
    Write-Output 'Low-risk production report passed (structure, redaction, eligibility, single edge, idempotent receipt).'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
