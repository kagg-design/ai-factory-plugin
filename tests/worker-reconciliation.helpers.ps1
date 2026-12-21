#requires -Version 7.6
# Tests using these helpers initialize one repository per fixture. Share its
# paths only. The real scripts read the current ledger and refs on every call.
function Invoke-TestWorkerReconciliation {
    param($Context, [string]$WorkerStopTaskId = '')

    $result = & (Join-Path $PluginRoot 'scripts/reconcile-worker-sessions.ps1') -Repository $Context.repositoryRoot -ProjectContext $Context `
        -ClaudeCommand 'missing-factory-claude-fixture' -WorkerStopTaskId $WorkerStopTaskId | ConvertFrom-Json -DateKind String
    if ($null -eq $result.PSObject.Properties['changed']) { throw 'Reconciliation returned no result.' }
    return $result
}

# These short leases belong to the test process. Heartbeat and waiter tests
# exercise the child process boundary separately.
function Enter-TestWorkerLease {
    param($Context, [string]$TaskId, [string]$Phase)

    $lease = & (Join-Path $PluginRoot 'scripts/test-lease.ps1') -Repository $Context.repositoryRoot -Action acquire `
        -TaskId $TaskId -Phase $Phase -OwnerPid $PID -NoHeartbeat | ConvertFrom-Json -DateKind String
    if (-not $lease.token) { throw "Missing $Phase lease for $TaskId." }
    return $lease
}

function Exit-TestWorkerLease {
    param($Context, $Lease)

    $result = & (Join-Path $PluginRoot 'scripts/test-lease.ps1') -Repository $Context.repositoryRoot -Action release -Token $Lease.token |
        ConvertFrom-Json -DateKind String
    if (-not $result.released) { throw 'Failed to release test lease.' }
}
