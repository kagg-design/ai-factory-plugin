#requires -Version 7.6

<#
.SYNOPSIS
Factory metrics from this repository's factory event log.

.DESCRIPTION
Reads the factory event log through its read contract, Read-FactoryEvents
(docs/dev/FACTORY-EVENT-LOG.md), and reports for the window from -Since to
-Until and for the last -Weeks UTC weeks (Monday start): tasks done, time from
creation and from pickup to done, time waiting for the operator, the share of
tasks done without operator input, failures, and escaped defects, next to the
fixed board baseline and every event log gap (an incomplete read, unreadable
or partial lines, lost seq numbers, replay mismatches against the ledger).
Definitions: docs/dev/FACTORY-METRICS.md. The console shows the same report
at #/metrics.

Changed when the Factory field was retired: the report no longer reads Asana.
The Factory field, Asana stories and TAKEN, DONE, QUESTION or FAILED comments
are not used, and neither are metricsSeeds or metricsReporterNames. The event
log has no escaped-defect signal, so escaped defects are reported as not
recorded, never estimated. Reports moved to metrics/event-log/ (latest.md,
latest.json, weekly.csv) under the factory's private state directory; the
older metrics/<repo>/ files are left as they are.

.PARAMETER Repository
A checkout of the repository whose factory is reported.

.PARAMETER Since
Start of the window, inclusive. Default: seven days before -Until.

.PARAMETER Until
End of the window, exclusive, and the time the weeks are counted back from. Default: now.

.PARAMETER Weeks
How many UTC weeks to list, 1 to 26, the last one holding -Until. Default: 8.

.PARAMETER Post
Also append the window's row to weekly.csv and post the summary as one
comment to metricsTaskGid when the factory config sets it.

.PARAMETER DryRun
Only print. No files, initialization, state or Asana writes, also with -Post.

.EXAMPLE
.\factory-metrics.ps1 -Repository C:\path\to\your-app -DryRun
#>
[CmdletBinding()]
param(
    [string]$Repository = '.',
    [DateTimeOffset]$Since,
    [DateTimeOffset]$Until = [DateTimeOffset]::UtcNow,
    [ValidateRange(1, 26)][int]$Weeks = 8,
    [switch]$Post,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\factory-common.ps1')
. (Join-Path $PSScriptRoot 'scripts\factory-event-metrics.ps1')
$untilUtc = $Until.UtcDateTime
$sinceUtc = if ($PSBoundParameters.ContainsKey('Since')) { $Since.UtcDateTime } else { $untilUtc.AddDays(-7) }
if ($sinceUtc -gt $untilUtc) { throw 'Since must be before Until.' }
# DryRun never initializes or migrates config/state, and never acquires a lock
# that writes runtime diagnostics. It only reads the existing configuration.
$context = & (Join-Path $PSScriptRoot 'scripts\project-context.ps1') -Repository $Repository -Initialize:(-not $DryRun) | ConvertFrom-Json -DateKind String

# The ledger is read only to check the replay; no measure comes from it. It is
# read before the log, so a task that moves in between has an event newer than
# ledgerAt and is not reported as a mismatch.
$ledger = $null
$ledgerAt = [DateTime]::UtcNow
if (Test-Path -LiteralPath $context.statePath) {
    $ledger = [ordered]@{}
    foreach ($task in @((Read-FactoryJson -Path $context.statePath).tasks)) { if ($null -ne $task) { $ledger[[string]$task.id] = [string]$task.status } }
}
$read = Read-FactoryEvents -ProjectData $context.projectData -Detailed
$factory = [pscustomobject]@{ projectId = [string]$context.projectKey; name = [string]$context.projectKey; read = $read; ledgerStatuses = $ledger; ledgerAt = $ledgerAt }
$report = Get-FactoryEventMetricsReport -Factories @($factory) -Weeks $Weeks -Now $untilUtc
$facts = @((Get-FactoryMetricTaskFacts -Events @($read.events)).facts)
$window = Measure-FactoryMetricWindow -Facts $facts -Start $sinceUtc -End $untilUtc
$entry = $report.factories[0]

function Format-MetricsHours { param($Value) if ($null -eq $Value) { 'n/a' } else { '{0} h' -f ([double]$Value).ToString('0.##', [Globalization.CultureInfo]::InvariantCulture) } }
function Format-MetricsShare { param($Value) if ($null -eq $Value) { 'n/a' } else { '{0}%' -f ([Math]::Round([double]$Value * 100, 1)).ToString([Globalization.CultureInfo]::InvariantCulture) } }
function Format-MetricsDuration { param($Value) "median $(Format-MetricsHours $Value.medianHours), $(Format-MetricsShare $Value.within24h) within 24 h (n=$($Value.count)$(if ($Value.excluded) { ", $($Value.excluded) left out" }))" }
function Format-MetricsMeasures {
    param($Measures)
    $wait = $Measures.operatorWait; $kinds = $wait.byKind; $without = $Measures.doneWithoutOperatorInput
    return @(
        "done $($Measures.tasksDone)"
        "creation to done $(Format-MetricsDuration $Measures.creationToDone)"
        "pickup to done $(Format-MetricsDuration $Measures.pickupToDone)"
        "operator wait $(Format-MetricsDuration $wait), total $(Format-MetricsHours $wait.totalHours) (question $(Format-MetricsHours $kinds.question), input $(Format-MetricsHours $kinds.input), held $(Format-MetricsHours $kinds.held), GO or MY CALL $(Format-MetricsHours $kinds.go))"
        "done without operator input $($without.count)/$($without.of) ($(Format-MetricsShare $without.share))"
        "failures $($Measures.failures.events) ($($Measures.failures.tasks) task(s))"
        'escaped defects not recorded'
    ) -join '; '
}

$windowGaps = @(Get-FactoryMetricWindowGaps -Gaps @($entry.gaps) -Facts $facts -Start $sinceUtc -End $untilUtc)
$baseline = $report.baseline
$lines = [Collections.Generic.List[string]]::new()
$lines.Add("[factory-metrics] $($context.projectKey)")
$lines.Add('Source: the factory event log (Read-FactoryEvents); no Asana data. Weeks are UTC from Monday. Creation is the first event the log has for a task (task queued).')
$lines.Add("Window $($sinceUtc.ToString('o')) to $($untilUtc.ToString('o')): $(Format-MetricsMeasures $window)$(if ($windowGaps.Count) { " [gaps: $($windowGaps -join ', ')]" })")
foreach ($week in $entry.weeks) {
    $lines.Add("Week of $($week.start.Substring(0, 10))$(if ($week.current) { ' (current)' }): $(Format-MetricsMeasures $week.measures)$(if (@($week.gaps).Count) { " [gaps: $(@($week.gaps) -join ', ')]" })")
}
$groups = @($baseline.groups | ForEach-Object { "$($_.label) $($_.tickets) tickets, median $(Format-MetricsHours $_.medianHours), $(Format-MetricsShare $_.within24h) within 24 h" }) -join '; '
$lines.Add("Baseline ($($baseline.source), $($baseline.period.start) to $($baseline.period.end), $($baseline.measure)): $groups. $($baseline.note)")
if (@($entry.gaps).Count) {
    $lines.Add('Event log gaps:')
    foreach ($gap in $entry.gaps) { $lines.Add("- $($gap.id) $($gap.kind): $($gap.message)") }
} else { $lines.Add('Event log gaps: none.') }
$summary = $lines -join "`n"
if ($DryRun) { Write-Output $summary; return }

$defaults = Read-FactoryJson -Path (Join-Path $PSScriptRoot 'config.default.json')
$config = if (Test-Path -LiteralPath $context.configPath) { Read-FactoryJson -Path $context.configPath } else { $defaults }
Add-MissingFactoryProperties -Target $config -Defaults $defaults
$utf8 = New-Object Text.UTF8Encoding($false)
$mutex = Enter-FactoryMutex -ProjectKey "$($context.projectKey)-metrics"
try {
    $folder = Join-Path (Join-Path $context.projectData 'metrics') 'event-log'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $folder 'latest.md'), $summary + "`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $folder 'latest.json'), ($report | ConvertTo-Json -Depth 32) + "`n", $utf8)
    $weeklyPath = Join-Path $folder 'weekly.csv'
    if (-not (Test-Path -LiteralPath $weeklyPath)) {
        [IO.File]::WriteAllText($weeklyPath, '"run_at","since","until","done","median_creation_hours","creation_within_24h","median_pickup_hours","median_operator_wait_hours","operator_wait_hours","done_without_input","failures","escaped_defects","gaps"' + "`r`n", $utf8)
    }
    if ($Post) {
        [pscustomobject][ordered]@{
            run_at = [DateTime]::UtcNow.ToString('o'); since = $sinceUtc.ToString('o'); until = $untilUtc.ToString('o')
            done = $window.tasksDone; median_creation_hours = $window.creationToDone.medianHours; creation_within_24h = $window.creationToDone.within24h
            median_pickup_hours = $window.pickupToDone.medianHours; median_operator_wait_hours = $window.operatorWait.medianHours
            operator_wait_hours = $window.operatorWait.totalHours; done_without_input = $window.doneWithoutOperatorInput.share
            failures = $window.failures.events; escaped_defects = 'not recorded'; gaps = $windowGaps.Count
        } | Export-Csv -LiteralPath $weeklyPath -NoTypeInformation -Append -Encoding utf8NoBOM
        $metricsTask = [string](Get-FactoryNestedValue $config 'metricsTaskGid' '')
        if ($metricsTask) { $null = Add-FactoryAsanaComment -Config $config -Gid $metricsTask -Text $summary }
    }
} finally { Exit-FactoryMutex -Mutex $mutex }
Write-Output $summary
