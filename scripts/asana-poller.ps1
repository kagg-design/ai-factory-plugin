#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [switch]$DryRun,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
. (Join-Path $PSScriptRoot 'asana-common.ps1')
. (Join-Path $PSScriptRoot 'autopilot-intake.ps1')

function Get-AsanaPriorityRank {
    param($Task)
    $customFields = $Task.PSObject.Properties['custom_fields']
    if ($null -eq $customFields) { return 3 }
    foreach ($field in @($customFields.Value)) {
        if ($null -eq $field) { continue }
        if ([string](Get-FactoryNestedValue -Target $field -Name 'name' -Default '') -ne 'Priority') { continue }
        $enumValue = $field.PSObject.Properties['enum_value']
        $textValue = $field.PSObject.Properties['text_value']
        $value = if ($null -ne $enumValue -and $null -ne $enumValue.Value) { [string]$enumValue.Value.name } elseif ($null -ne $textValue) { [string]$textValue.Value } else { '' }
        switch ($value.ToLowerInvariant()) {
            'high' { return 0 }
            'medium' { return 1 }
            'low' { return 2 }
            default { return 3 }
        }
    }
    return 3
}

# Lists the board's open tickets, from the cutoff on when one is given. The
# retired Factory field is neither a filter nor read.
function Get-AutopilotTickets {
    param($Config, $AfterUtc = $null)
    $asana = $Config.asana
    $fields = Get-FactoryAutopilotTicketFields
    $query = "/workspaces/$($asana.workspace)/tasks/search?projects.any=$($asana.project)&completed=false&opt_fields=$fields"
    # created_at.after is exclusive: one millisecond back keeps a ticket made at the cutoff.
    $after = if ($null -ne $AfterUtc) { ([DateTime]$AfterUtc).AddMilliseconds(-1).ToString('o') } else { '' }
    try {
        $tasks = @(Get-FactoryAsanaSearchTasks -Config $Config -Path $query -After $after -FallbackPath "/projects/$($asana.project)/tasks?limit=100&completed_since=now&opt_fields=$fields")
    } catch {
        $tasks = @(Get-FactoryAsanaPages -Config $Config -Path "/projects/$($asana.project)/tasks?limit=100&completed_since=now&opt_fields=$fields")
    }
    return @($tasks | Where-Object { -not [bool]$_.completed } | Sort-Object @{ Expression = { Get-AsanaPriorityRank $_ } },
        @{ Expression = { [string]$_.created_at } }, @{ Expression = { [string]$_.gid } })
}

$context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository -Initialize:(-not $DryRun) | ConvertFrom-Json -DateKind String
if (-not (Test-Path -LiteralPath $context.configPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $context.statePath -PathType Leaf)) {
    throw 'Factory project config and state must exist before polling.'
}
$config = Read-FactoryJson -Path $context.configPath
if (-not [bool]$config.asana.enabled) { Write-Output 'Asana polling disabled.'; return }
$settings = Get-FactoryAutopilotSettings -Config $config
# A dry run previews the decisions before pickup is switched on.
if (-not $settings.enabled -and -not $DryRun) { Write-Output 'Autopilot intake disabled.'; return }
$state = Read-FactoryJson -Path $context.statePath
if ([bool]$state.paused -and -not $DryRun) { Write-Output 'Factory paused.'; return }

$pollMutex = $null
$ownsPollMutex = $false
try {
    if (-not $DryRun) {
        $pollMutex = New-Object Threading.Mutex($false, "Local\FactoryAsanaPoll-$($context.projectKey)")
        try { $ownsPollMutex = $pollMutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsPollMutex = $true }
        if (-not $ownsPollMutex) { Write-Output 'Asana poll already running.'; return }
        $lastPoll = Get-FactoryNestedValue -Target $state -Name 'asanaPollAt'
        $minutes = [Math]::Max(1, [int]$config.poll.intervalMinutes)
        if (-not $Force -and $lastPoll -and
            ([DateTime]::UtcNow - (ConvertTo-FactoryUtcDateTime -Value $lastPoll)).TotalMinutes -lt $minutes) {
            Write-Output 'Asana poll not due.'
            return
        }
        $stateMutex = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
        try {
            $state = Read-FactoryJson -Path $context.statePath
            if ([bool]$state.paused) { Write-Output 'Factory paused.'; return }
            Set-FactoryProperty -Target $state -Name 'asanaPollAt' -Value (Get-FactoryUtcTimestamp)
            if (-not $settings.configError) { Open-FactoryAutopilotPeriod -State $state -Now (Get-FactoryUtcTimestamp) }
            # Siblings route Repo: headers by the identity this factory publishes.
            Set-FactoryAutopilotIdentity -State $state -Identity (Get-FactoryAutopilotIdentity $config ([string]$context.repositoryRoot))
            Write-FactoryJsonAtomic -Path $context.statePath -Value $state
        } finally { Exit-FactoryMutex -Mutex $stateMutex }
    }

    # An invalid setting refuses pickup with one clear line, after the poll
    # time is recorded, so it neither throws nor reruns on every tick.
    if ($settings.configError) { Write-Output "Autopilot intake refused: $($settings.configError)"; return }
    $ledger = Read-FactoryAutopilotLedger -Context $context
    # Only tickets created in the current pickup period are new; older ones,
    # and those created while pickup was off, stay manual.
    $cutoff = Get-FactoryAutopilotCutoff -Settings $settings -State $state
    $factories = @(Get-FactoryAutopilotFactories -Context $context -Config $config)
    $routingFingerprint = Get-FactoryAutopilotRoutingFingerprint -Settings $settings -Factories $factories
    if ($DryRun) { foreach ($factory in @($factories | Where-Object self)) { $factory.enabled = $true } }
    $selfRepo = [string]@($factories | Where-Object self)[0].repo
    . (Join-Path $PSScriptRoot 'rock-common.ps1')
    $directConfiguration = Get-FactoryRockConfiguration -Config $config
    $held = @($state.tasks | Where-Object {
        [string](Get-FactoryNestedValue (Get-FactoryAutopilotEntry $ledger ([string]$_.id)) 'phase' '') -and [string]$_.status -notin @('done', 'failed', 'rejected')
    }).Count
    $capacity = [Math]::Max(0, [int]$config.poll.maxParallelWorkers - $held)
    $picked = 0
    $pollErrors = New-Object Collections.Generic.List[string]
    # A poll lists only tickets from the cutoff on; a dry run evaluates every
    # open ticket and labels those before the cutoff. A dry run never writes.
    $listed = @(Get-AutopilotTickets -Config $config -AfterUtc $(if ($DryRun) { $null } else { $cutoff }))
    foreach ($ticket in $listed) {
        $gid = [string]$ticket.gid
        if (-not $gid -or [bool]$ticket.completed) { continue }
        $created = if ([string]$ticket.created_at) { ConvertTo-FactoryUtcDateTime -Value ([string]$ticket.created_at) } else { $null }
        $early = $null -eq $created -or $created -lt $cutoff
        if ($early -and -not $DryRun) { continue }
        if ($null -ne $directConfiguration -and $null -ne (Get-FactoryRockOwner $directConfiguration $gid ([string]$context.repositoryRoot))) { continue }
        $entry = Get-FactoryAutopilotEntry $ledger $gid
        if (Test-FactoryAutopilotDecided $entry $ticket $settings $routingFingerprint) {
            if ($DryRun) { Write-Output "Already decided: $gid | $([string]$entry.outcome)" }
            continue
        }
        # A ticket added by hand is never picked up, even after it leaves the state.
        $phase = [string](Get-FactoryNestedValue $entry 'phase' '')
        if (@($state.tasks | Where-Object { [string]$_.id -eq $gid }).Count -and $phase -notin @('marking', 'marked')) {
            if ($DryRun) { Write-Output "Not picked up: $gid | added by hand" }
            else { Set-FactoryAutopilotEntry $context $ledger $gid ([ordered]@{ outcome = 'manual' }) }
            continue
        }
        $decision = Get-FactoryAutopilotDecision $ticket $settings $factories
        if ($decision.action -eq 'ignore') { continue }
        if ($DryRun) {
            $why = if ($null -eq $created) { 'no creation time' } elseif ($early) { Get-FactoryAutopilotCutoffLabel -Settings $settings -State $state -CreatedUtc $created } else { '' }
            if ($decision.action -eq 'event') { Write-Output ("Not picked up: $gid | $($decision.type) $($decision.reason) $($decision.detail)".TrimEnd()) }
            elseif ($why) { Write-Output "Not picked up: $gid | before the cutoff, $why; add it by hand if wanted | $($ticket.name)" }
            elseif ($picked -ge $capacity) { Write-Output "Pickup when a slot frees: $gid | $($ticket.name) | $($ticket.permalink_url)" }
            else { Write-Output "Pickup: $gid | $($ticket.name) | $($ticket.permalink_url)"; $picked++ }
            continue
        }
        if ($decision.action -eq 'event') {
            $key = Get-FactoryAutopilotEventKey $gid $decision
            try {
                if ([string](Get-FactoryNestedValue $entry 'eventKey' '') -cne $key) { $null = Write-FactoryAutopilotEvent $context $gid $decision }
                Set-FactoryAutopilotEntry $context $ledger $gid ([ordered]@{ outcome = $decision.type; eventKey = $key
                    routingFingerprint = $routingFingerprint; ticketFingerprint = (Get-FactoryAutopilotTicketFingerprint $ticket $settings) })
            } catch { $pollErrors.Add("Autopilot event for ticket $gid failed: $($_.Exception.Message)") }
            continue
        }
        if ($picked -ge $capacity) { continue }
        $latestState = Read-FactoryJson -Path $context.statePath
        if ([bool]$latestState.paused) { break }
        try {
            if (Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger $gid $selfRepo) {
                $picked++
                Write-Output "Picked up: $gid | $([string]$ticket.name)"
            }
        } catch { $pollErrors.Add("Autopilot pickup of ticket $gid failed: $($_.Exception.Message)") }
    }
    # A failed pickup the operator closed on the board stops counting as one.
    if (-not $DryRun) { $null = Update-FactoryAutopilotClosedFailures $context $config $ledger $state @($listed | ForEach-Object { [string]$_.gid }) }
    if ($DryRun -and $picked -eq 0) { Write-Output 'No tickets to pick up.' }
    if ($pollErrors.Count) { throw ($pollErrors.ToArray() -join [Environment]::NewLine) }
} finally {
    if ($ownsPollMutex) { $pollMutex.ReleaseMutex() }
    if ($pollMutex) { $pollMutex.Dispose() }
}
