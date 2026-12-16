#requires -Version 7.6

function Get-FactoryStatsDate {
    param($Value)
    if (-not $Value) { return $null }
    try { return ConvertTo-FactoryUtcDateTime $Value } catch { return $null }
}

function Get-FactoryStatsPercentile {
    param([double[]]$Values, [double]$Percentile)
    $sorted = @($Values | Sort-Object)
    if ($sorted.Count -eq 0) { return $null }
    $position = ($sorted.Count - 1) * $Percentile
    $low = [int][Math]::Floor($position)
    $high = [int][Math]::Ceiling($position)
    return [Math]::Round($sorted[$low] + ($sorted[$high] - $sorted[$low]) * ($position - $low), 1)
}

function Get-FactoryAttentionStats {
    param($State, $History, [int]$Days = 14, [datetime]$NowUtc = [datetime]::UtcNow)

    $cutoff = $NowUtc.AddDays(-$Days)
    $completed = New-Object Collections.Generic.List[object]
    $seenCompleted = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($row in @($History.rows | Sort-Object @{ Expression = { [string]$_.landedAt }; Descending = $true })) {
        $landed = Get-FactoryStatsDate (Get-FactoryNestedValue $row 'landedAt')
        if ($null -eq $landed -or $landed -lt $cutoff -or $landed -gt $NowUtc) { continue }
        if ($seenCompleted.Add([string]$row.id)) { $completed.Add($row) }
    }
    $sourceCounts = @{ operator = 0; 'auto-go' = 0; unknown = 0 }
    foreach ($row in $completed) {
        $source = [string](Get-FactoryNestedValue $row 'approvalSource' '')
        if ($source -in @('operator', 'auto-go')) { $sourceCounts[$source]++ }
        else { $sourceCounts.unknown++ }
    }

    $waits = New-Object Collections.Generic.List[double]
    $seenApprovals = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $approvalRows = @($completed.ToArray())
    foreach ($task in @($State.tasks)) {
        $approval = Get-FactoryNestedValue $task 'approval'
        if ($null -eq $approval) { continue }
        $approvalRows += [pscustomobject]@{
            id = [string]$task.id
            commit = [string](Get-FactoryNestedValue $approval 'commit' '')
            approvalSource = Get-FactoryNestedValue $approval 'source' ''
            reviewedAt = Get-FactoryNestedValue (Get-FactoryNestedValue $task 'review') 'reviewedAt' ''
            approvedAt = Get-FactoryNestedValue $approval 'approvedAt' ''
        }
    }
    foreach ($row in $approvalRows) {
        if ([string](Get-FactoryNestedValue $row 'approvalSource') -ne 'operator') { continue }
        $reviewed = Get-FactoryStatsDate (Get-FactoryNestedValue $row 'reviewedAt')
        $approved = Get-FactoryStatsDate (Get-FactoryNestedValue $row 'approvedAt')
        if ($null -eq $reviewed -or $null -eq $approved -or $approved -lt $reviewed -or
            $approved -lt $cutoff -or $approved -gt $NowUtc) { continue }
        $key = "$([string]$row.id)|$([string](Get-FactoryNestedValue $row 'commit'))"
        if ($seenApprovals.Add($key)) { $waits.Add(($approved - $reviewed).TotalMinutes) }
    }
    return [pscustomobject]@{
        days = $Days
        completed = $completed.Count
        operatorCompletions = $sourceCounts.operator
        autoGoCompletions = $sourceCounts['auto-go']
        unknownApprovalSource = $sourceCounts.unknown
        operatorWaitSamples = $waits.Count
        operatorWaitP50Minutes = Get-FactoryStatsPercentile -Values $waits.ToArray() -Percentile 0.5
        operatorWaitP90Minutes = Get-FactoryStatsPercentile -Values $waits.ToArray() -Percentile 0.9
        approvedWaiting = @($State.tasks | Where-Object { [string]$_.status -eq 'approved' }).Count
        archiveWarnings = @($History.warnings)
    }
}
