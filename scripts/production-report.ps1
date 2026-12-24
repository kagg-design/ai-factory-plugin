#requires -Version 7.6
Set-StrictMode -Version 2.0

# By default a low-risk auto-GO task gets one ticket report after production. The
# structured record is built only from native state so a later inbox or event
# log can display it. Text leaves the machine: redact secrets and local paths.
function ConvertTo-FactoryReportText {
    param($Text, [int]$MaximumLength = 400)
    $value = ([string]$Text) -replace '\s+', ' '
    $value = [regex]::Replace($value, '(?i)\b(gh[pousr]_[A-Za-z0-9]{16,}|github_pat_\w{16,}|xox[abprs]-[A-Za-z0-9-]{8,}|sk-[A-Za-z0-9_-]{16,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{30,}|eyJ[\w-]{10,}\.[\w-]{10,}\.[\w-]{10,})', '[redacted]')
    $value = [regex]::Replace($value, '(?i)\b(password|passwd|secret|token|api[_-]?key|private[_-]?key|credential)(s?\s*[:=]\s*)\S+', '$1$2[redacted]')
    # Internal hosts and their URLs: localhost, private IPv4, local-only
    # suffixes and staging hosts. Public hosts such as github.com stay.
    $value = [regex]::Replace($value, '(?i)(?<![\w.-])(?:[a-z][a-z0-9+.-]*://)?(?:[\w-]+@)?(?:localhost|127(?:\.\d{1,3}){3}|10(?:\.\d{1,3}){3}|192\.168(?:\.\d{1,3}){2}|172\.(?:1[6-9]|2\d|3[01])(?:\.\d{1,3}){2}|(?:[\w-]+\.)+(?:local|localhost|internal|intranet|corp|lan|home\.arpa|test)|(?:[\w-]+\.)*[\w-]*staging[\w-]*(?:\.[\w-]+)+)(?::\d+)?(?![\w-]|\.[\w-])(?:/[^\s''"`<>|]*)?', '[internal]')
    $value = [regex]::Replace($value, '(?i)(?<![\w/])[a-z]:[\\/][^\s''"`<>|]*', '[path]')
    $value = [regex]::Replace($value, '\\\\[^\s''"`<>|]+', '[path]')
    $value = [regex]::Replace($value, '(?<![\w.:/~-])~?/(?:[\w.@-]+/)+[\w.@-]*', '[path]')
    $value = $value.Trim()
    if ($value.Length -gt $MaximumLength) { $value = $value.Substring(0, $MaximumLength - 3).TrimEnd() + '...' }
    return $value
}

function Test-FactoryAsanaProductionReportsEnabled {
    param($Config)
    $value = Get-FactoryNestedValue (Get-FactoryNestedValue $Config 'asana') 'postProductionReports' $true
    # Only an explicit JSON false authorizes a permanent operator decline.
    return $value -isnot [bool] -or $value
}

function Get-FactoryLowRiskProductionReport {
    param($Task, $Config, [switch]$ForDecline)
    $source = Get-FactoryNestedValue $Task 'source'
    $asana = [string](Get-FactoryNestedValue $source 'adapter') -ceq 'asana'
    if ($ForDecline) {
        if (-not $asana) { return $null }
    } elseif ($asana -and -not (Test-FactoryAsanaProductionReportsEnabled $Config)) {
        return $null
    }
    $commit = [string](Get-FactoryNestedValue $Task 'commit')
    # Cleanup clears the live approval when it marks the task done and keeps
    # its source and commit in completedApproval.
    $approval = Get-FactoryNestedValue $Task 'approval'
    if ($null -eq $approval) { $approval = Get-FactoryNestedValue $Task 'completedApproval' }
    $review = Get-FactoryNestedValue $Task 'review'
    $required = Get-FactoryNestedValue (Get-FactoryNestedValue $review 'humanCall') 'required'
    if ([string](Get-FactoryNestedValue $Task 'status') -cne 'done' -or $commit -cnotmatch '^[0-9a-f]{40}$' -or
        [string](Get-FactoryNestedValue $approval 'source') -cne 'auto-go' -or [string](Get-FactoryNestedValue $approval 'commit') -cne $commit -or
        [string](Get-FactoryNestedValue $review 'verdict') -cne 'approved' -or [string](Get-FactoryNestedValue $review 'commit') -cne $commit -or
        $required -isnot [bool] -or $required -or (Get-FactoryHumanCallReason $review)) { return $null }
    $integration = Get-FactoryNestedValue $Task 'integration'
    if ([string](Get-FactoryNestedValue $integration 'status') -cne 'published' -or
        [string](Get-FactoryNestedValue $integration 'taskCommit') -cne $commit) { return $null }
    $plan = Get-FactoryNestedValue $review 'integrationPlan'
    $productionBranch = [string](Get-FactoryNestedValue $plan 'productionBranch')
    $production = Get-FactoryNestedValue $Task 'production'
    if ($productionBranch -and [string](Get-FactoryNestedValue $production 'status') -cne 'published') { return $null }
    $ticket = [string](Get-FactoryNestedValue $Task 'url' (Get-FactoryNestedValue $source 'url'))
    if ([string](Get-FactoryNestedValue $source 'adapter') -cnotin @('asana', 'github') -or
        $ticket -notmatch '\Ahttps://(app\.asana\.com|github\.com)/[^\s]+\z') { return $null }

    $id = [string](Get-FactoryNestedValue $Task 'id')
    $developmentMerge = [string](Get-FactoryNestedValue $integration 'mergeCommit')
    $productionMerge = [string](Get-FactoryNestedValue $production 'mergeCommit')
    $fingerprint = Get-FactoryTextSha256 ("low-risk-production/$id/$(Get-FactoryNestedValue $Task 'runId')/" +
        "$([int](Get-FactoryNestedValue $Task 'attempts' 0))/$commit/$developmentMerge/$productionMerge")
    $marker = "factory-report:$($fingerprint.Substring(0, 16))"
    if ($ForDecline) {
        return [pscustomobject]@{taskId=$id; ticket=$ticket; fingerprint=$fingerprint; marker=$marker}
    }
    $evidence = Get-FactoryCheckEvidence $Task @(Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'workerResult') 'tests' @())
    $tests = @($evidence.checks)
    $securityText = ConvertTo-FactoryReportText (Format-FactorySecurityOutcome $evidence.security)
    $checks = [ordered]@{}
    $checks.passed = $evidence.workerPassed
    $checks.failed = $evidence.failed
    $checks.skipped = @($tests | Where-Object { [string](Get-FactoryNestedValue $_ 'status') -eq 'skipped' }).Count
    $prUrl = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'pr') 'url')
    if ($prUrl -notmatch '\Ahttps://github\.com/[\w.-]+/[\w.-]+/pull/\d+\z') { $prUrl = '' }
    $runtime = [string](Get-FactoryNestedValue $review 'runtime')
    $title = ConvertTo-FactoryReportText (Get-FactoryNestedValue $Task 'title') 160
    $changed = ConvertTo-FactoryReportText (Get-FactoryNestedValue $review 'summary' $title)
    $report = [ordered]@{
        version = 1; kind = 'low-risk-production'; taskId = $id; title = $title; ticket = $ticket
        changed = $changed; commit = $commit; pr = $prUrl
        development = [ordered]@{ branch = [string](Get-FactoryNestedValue $plan 'developmentBranch'); mergeCommit = $developmentMerge }
        production = if ($productionBranch) { [ordered]@{ branch = $productionBranch; mergeCommit = $productionMerge } } else { $null }
        verification = [ordered]@{
            review = if ($runtime) { "approved by $runtime/$(Get-FactoryNestedValue $review 'model')" } else { 'approved by the orchestrator review' }
            humanCallRequired = $false; workerChecks = $checks
            security = [ordered]@{ status = $evidence.security.status; scope = $evidence.security.scope; text = $securityText }
            published = @(@('development', $(if ($productionBranch) { 'production' })) | Where-Object { $_ })
        }
        marker = $marker; fingerprint = $fingerprint
    }
    $merged = @("$($report.development.branch) $developmentMerge")
    if ($productionBranch) { $merged += "$productionBranch $productionMerge" }
    $lines = @(
        'DONE (factory): Low-risk change is in production.'
        "Task: $title"
        "Changed: $changed"
        "Commit: $commit$(if ($prUrl) { " (PR $prUrl)" })"
        "Merged: $($merged -join '; ')"
        "Verification: $($report.verification.review); worker checks $($checks.passed) passed, $($checks.failed) failed, $($checks.skipped) skipped."
        "Security: $securityText"
        "Ref: $($report.marker)"
    )
    $report.text = $lines -join "`n"
    return [pscustomobject]$report
}

# ROCK-owned and legacy Asana-mode tickets keep their own channels; the ROCK
# done event carries the same structured report for its coordinator.
function Get-FactoryPendingProductionReport {
    param($Task, $Config, [switch]$ForDecline)
    if ([string](Get-FactoryNestedValue $Task 'status') -cne 'done' -or
        [bool](Get-FactoryNestedValue $Task 'asanaMode' $false) -or [string](Get-FactoryNestedValue $Task 'rockId') -or
        (Test-FactoryTaskHasLiveSession $Task)) { return $null }
    $report = Get-FactoryLowRiskProductionReport $Task $Config -ForDecline:$ForDecline
    if ($null -eq $report -or [string](Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'productionReport') 'fingerprint') -ceq $report.fingerprint) {
        return $null
    }
    return $report
}

# The caller holds the project mutex. A declined fingerprint is terminal just
# like a confirmed one, but has no reportedAt or evidence of a posted comment.
function Close-FactoryAsanaProductionReports {
    param($State, $Config)
    foreach ($task in $State.tasks) {
        $pending = Get-FactoryPendingProductionReport $task $Config -ForDecline
        if ($null -eq $pending) { continue }
        Set-FactoryProperty $task 'productionReport' ([pscustomobject][ordered]@{
            status = 'declined'; actor = 'operator'; reason = 'declined by the operator'
            declinedAt = Get-FactoryUtcTimestamp; fingerprint = $pending.fingerprint
            marker = $pending.marker; ticket = $pending.ticket
        })
        [pscustomobject]@{taskId = $pending.taskId; marker = $pending.marker}
    }
}

# A private config edit or a release while disabled can also need a decision.
# Avoid taking the state lock on idle ticks. Recheck both files under the lock.
function Sync-FactoryDisabledAsanaReports {
    param($Context, $State, $Config)
    if (Test-FactoryAsanaProductionReportsEnabled $Config) { return }
    foreach ($task in $State.tasks) {
        if ($null -eq (Get-FactoryPendingProductionReport $task $Config -ForDecline)) { continue }
        $mutex = Enter-FactoryMutex $Context.projectKey
        try {
            $current = Read-FactoryJson $Context.configPath
            if (Test-FactoryAsanaProductionReportsEnabled $current) { return }
            $latest = Read-FactoryJson $Context.statePath
            if (@(Close-FactoryAsanaProductionReports $latest $current).Count) {
                Write-FactoryJsonAtomic $Context.statePath $latest
            }
        } finally { Exit-FactoryMutex $mutex }
        return
    }
}
