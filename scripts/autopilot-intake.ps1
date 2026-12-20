#requires -Version 7.6
# Autopilot intake: routes new board tickets to the owning factory without the
# retired Factory field. Dot-source after factory-common.ps1 and asana-common.ps1.
# Contract: docs/dev/PROJECT-CONFIG.md (autopilot) and docs/ASANA-INTEGRATION.md.

function Get-FactoryAutopilotList {
    param($Value)
    return @(@($Value) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique)
}

# A cutoff must name its offset: a bare local time would shift with the machine.
function Test-FactoryAutopilotTimestamp {
    param([string]$Value)
    if ($Value -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d{1,7})?)?(?:Z|[+-]\d{2}:\d{2})$') { return $false }
    $parsed = [DateTimeOffset]::MinValue
    return [DateTimeOffset]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed)
}

# Normalizes one factory's autopilot settings. Only a literal JSON true enables pickup.
function Get-FactoryAutopilotSettings {
    param($Config)
    $autopilot = Get-FactoryNestedValue -Target $Config -Name 'autopilot'
    $asana = Get-FactoryNestedValue -Target $Config -Name 'asana'
    $enabled = Get-FactoryNestedValue -Target $autopilot -Name 'enabled' -Default $false
    $asanaEnabled = Get-FactoryNestedValue -Target $asana -Name 'enabled' -Default $false
    $owner = [string](Get-FactoryNestedValue -Target $autopilot -Name 'ownerGid' -Default '')
    if (-not $owner) { $owner = [string](Get-FactoryNestedValue -Target $asana -Name 'operatorGid' -Default '') }
    # Trust levers keep the brief's behaviour by default: only a literal false
    # turns header routing off, and only 'interactive' adds the plan stop.
    $headerRouting = Get-FactoryNestedValue -Target $autopilot -Name 'headerRouting' -Default $true
    $startMode = [string](Get-FactoryNestedValue -Target $autopilot -Name 'pickupStartMode' -Default 'auto')
    $createdAfter = [string](Get-FactoryNestedValue -Target $autopilot -Name 'createdAfter' -Default '')
    $configError = ''
    if ($startMode -cnotin @('auto', 'interactive')) { $configError = "autopilot.pickupStartMode must be 'auto' or 'interactive'." }
    if ($createdAfter -and -not (Test-FactoryAutopilotTimestamp $createdAfter)) {
        $configError = 'autopilot.createdAfter must be an ISO-8601 time with an explicit offset or Z, for example 2026-12-20T09:00:00Z.'
    }
    $settings = [pscustomobject]@{
        enabled = ($enabled -is [bool] -and $enabled -and $asanaEnabled -is [bool] -and $asanaEnabled)
        board = [string](Get-FactoryNestedValue -Target $asana -Name 'project' -Default '')
        products = @(Get-FactoryAutopilotList (Get-FactoryNestedValue -Target $autopilot -Name 'products' -Default @()))
        productField = [string](Get-FactoryNestedValue -Target $autopilot -Name 'productField' -Default '')
        typeField = [string](Get-FactoryNestedValue -Target $autopilot -Name 'typeField' -Default 'Type')
        skipTypes = @(Get-FactoryAutopilotList (Get-FactoryNestedValue -Target $autopilot -Name 'skipTypes' -Default @()))
        skipSections = @(Get-FactoryAutopilotList (Get-FactoryNestedValue -Target $autopilot -Name 'skipSections' -Default @()))
        ownerGid = $owner
        createdAfter = $(if ($configError) { '' } else { $createdAfter })
        allowedCreators = @(Get-FactoryAutopilotList (Get-FactoryNestedValue -Target $autopilot -Name 'allowedCreators' -Default @()))
        headerRouting = -not ($headerRouting -is [bool] -and -not $headerRouting)
        pickupStartMode = $(if ($startMode -ceq 'interactive') { 'interactive' } else { 'auto' })
        configError = $configError
    }
    # The Factory field is retired: routing must never be configured to read
    # it. That is a config error, like any refused setting, so the poll time
    # is still recorded and no caller throws on every scheduler tick.
    $factoryField = [string](Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $asana -Name 'fields') -Name 'factory' -Default '')
    foreach ($name in @('productField', 'typeField')) {
        $field = [string]$settings.$name
        if ($field -ieq 'Factory' -or ($factoryField -and $field -ceq $factoryField)) {
            $settings.$name = ''
            $settings.configError = "Autopilot routing cannot use the retired Factory field (autopilot.$name)."
        }
    }
    return $settings
}

# What status and doctor show when a board factory has no working intake:
# Asana on with pickup off (Factory = Ready no longer starts anything), or an
# autopilot setting that refuses pickup. Empty when intake works or Asana is off.
function Get-FactoryAutopilotNotice {
    param($Config)
    $asanaEnabled = Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $Config -Name 'asana') -Name 'enabled' -Default $false
    if (-not ($asanaEnabled -is [bool] -and $asanaEnabled)) { return '' }
    try { $settings = Get-FactoryAutopilotSettings $Config } catch { return "Autopilot intake refused: $($_.Exception.Message)" }
    if (-not $settings.enabled) { return 'No board intake: Factory = Ready is retired; enable autopilot or add tickets by hand.' }
    if ($settings.configError) { return "Autopilot intake refused: $($settings.configError)" }
    return ''
}

# Failed pickups for status and doctor: ticket ids only, never ticket text. A
# failure after the marker leaves a claimed ticket with nothing queued. A
# ticket since added by hand, or closed on the board (closedAt), is no longer
# a failure.
function Get-FactoryAutopilotFailures {
    param([string]$ProjectData, $State = $null)
    $none = [pscustomobject]@{ count = 0; claimed = 0; latestTicketIds = @() }
    $path = Join-Path $ProjectData 'autopilot-intake.json'
    if (-not [IO.File]::Exists($path)) { return $none }
    try { $ledger = Read-FactoryJson -Path $path } catch { return $none }
    $queued = @(@(Get-FactoryNestedValue $State 'tasks' @()) | ForEach-Object { [string](Get-FactoryNestedValue $_ 'id' '') })
    $failed = @(foreach ($ticket in @((Get-FactoryNestedValue $ledger 'tickets' ([pscustomobject]@{})).PSObject.Properties)) {
        if ([string](Get-FactoryNestedValue $ticket.Value 'outcome' '') -cne 'failed' -or $ticket.Name -in $queued -or
            [string](Get-FactoryNestedValue $ticket.Value 'closedAt' '')) { continue }
        [pscustomobject]@{ id = $ticket.Name; updatedAt = [string](Get-FactoryNestedValue $ticket.Value 'updatedAt' '')
            claimed = [string](Get-FactoryNestedValue $ticket.Value 'phase' '') -in @('marking', 'marked') }
    })
    if (-not $failed.Count) { return $none }
    return [pscustomobject]@{ count = $failed.Count; claimed = @($failed | Where-Object claimed).Count
        latestTicketIds = @($failed | Sort-Object @{ Expression = 'updatedAt'; Descending = $true }, @{ Expression = 'id' } | Select-Object -First 3 | ForEach-Object id) }
}

# Records closedAt on each failed ticket the board now shows completed, so it
# stops counting as a failed pickup. Its outcome stays failed: it is never
# evaluated or picked up again, and nothing is written to the board. Tickets
# in this poll's open listing need no request; one that cannot be read stays
# counted. Call only under the poll mutex.
function Update-FactoryAutopilotClosedFailures {
    param($Context, $Config, $Ledger, $State, [string[]]$OpenGids = @())
    $queued = @(@(Get-FactoryNestedValue $State 'tasks' @()) | ForEach-Object { [string](Get-FactoryNestedValue $_ 'id' '') })
    $closed = 0
    foreach ($ticket in @($Ledger.tickets.PSObject.Properties)) {
        if ([string](Get-FactoryNestedValue $ticket.Value 'outcome' '') -cne 'failed' -or [string](Get-FactoryNestedValue $ticket.Value 'closedAt' '') -or
            $ticket.Name -in $queued -or $ticket.Name -in $OpenGids) { continue }
        try { $fresh = (Invoke-FactoryAsana -Config $Config -Path "/tasks/$($ticket.Name)?opt_fields=completed").data } catch { continue }
        if ($null -eq $fresh -or -not [bool](Get-FactoryNestedValue $fresh 'completed' $false)) { continue }
        Set-FactoryAutopilotEntry $Context $Ledger $ticket.Name ([ordered]@{ closedAt = Get-FactoryUtcTimestamp })
        $closed++
    }
    return $closed
}

function Get-FactoryAutopilotFailureNotice {
    param($Failures)
    if ([int]$Failures.count -le 0) { return '' }
    $claimed = if ([int]$Failures.claimed) { ", $($Failures.claimed) claimed on the board with nothing queued" } else { '' }
    return "Autopilot pickup failed for $($Failures.count) ticket(s)$claimed (latest: $(@($Failures.latestTicketIds) -join ', ')); add them by hand or close them."
}

# A short, non-sensitive factory id for the board marker: two factories on one
# repo, or in runtime homes that never see each other, still tell markers apart.
function Get-FactoryAutopilotFactoryId { param([string]$ProjectKey) (Get-FactoryTextSha256 -Value "autopilot|$ProjectKey").Substring(0, 8) }

# The owner/repo a Repo: header must name: config.repo when it names the owner,
# else the Git remote's. A remote whose name is not the factory's repo would be
# refused by enqueue-task.ps1, so it leaves the factory with no header route.
function Get-FactoryAutopilotIdentity {
    param($Config, [string]$Repository = '')
    $repo = ([string](Get-FactoryNestedValue -Target $Config -Name 'repo' -Default '')).ToLowerInvariant() -replace '\.git$', ''
    if ($repo -match '^[a-z0-9_.-]+/[a-z0-9_.-]+$') { return [pscustomobject]@{ slug = $repo; slugMismatch = $false } }
    $slug = ''
    if ($Repository) { try { $slug = Get-FactoryRepositorySlug -Repository $Repository -Remote ([string](Get-FactoryNestedValue $Config 'remote' 'origin')) } catch { $slug = '' } }
    if ($slug -and $repo -and (Get-FactoryRepoName $slug) -cne (Get-FactoryRepoName $repo)) { return [pscustomobject]@{ slug = ''; slugMismatch = $true } }
    return [pscustomobject]@{ slug = $slug; slugMismatch = $false }
}

# Each poll publishes the identity in state.json, so sibling factories, which
# cannot read this factory's Git remote, see the same slug as this factory.
function Set-FactoryAutopilotIdentity {
    param($State, $Identity)
    $period = Get-FactoryNestedValue $State 'autopilotPickup'
    if ($null -eq $period) { $period = [pscustomobject]@{}; Set-FactoryProperty $State 'autopilotPickup' $period }
    Set-FactoryProperty $period 'slug' ([string]$Identity.slug)
    Set-FactoryProperty $period 'slugMismatch' ([bool]$Identity.slugMismatch)
}

# Only the sibling state fields routing needs, without building the whole
# task list: whether it ever ran, and the identity it published.
function Read-FactoryAutopilotSiblingState {
    param([string]$Path)
    $document = [Text.Json.JsonDocument]::Parse([IO.File]::ReadAllText($Path))
    try {
        $read = {
            param([string[]]$Names)
            $element = $document.RootElement
            foreach ($name in $Names) {
                $next = [Text.Json.JsonElement]::new()
                if ($element.ValueKind -ne [Text.Json.JsonValueKind]::Object -or -not $element.TryGetProperty($name, [ref]$next)) { return $null }
                $element = $next
            }
            return $element
        }
        $text = { param([string[]]$Names) $value = & $read $Names; if ($null -ne $value -and $value.ValueKind -eq [Text.Json.JsonValueKind]::String) { $value.GetString() } else { '' } }
        $mismatch = & $read @('autopilotPickup', 'slugMismatch')
        return [pscustomobject]@{
            ran = [bool]((& $text @('updatedAt')) -or (& $text @('scheduler', 'heartbeatAt')))
            identity = [pscustomobject]@{ slug = ([string](& $text @('autopilotPickup', 'slug'))).ToLowerInvariant()
                slugMismatch = ($null -ne $mismatch -and $mismatch.ValueKind -eq [Text.Json.JsonValueKind]::True) }
        }
    } finally { $document.Dispose() }
}

# One factory as every factory on the board sees it. Factories on another
# board never compete for this board's tickets.
function New-FactoryAutopilotFactoryEntry {
    param([string]$Key, [bool]$Self, [string]$Repo, $Settings, $Identity, [string]$Board)
    return [pscustomobject]@{
        key = $Key; self = $Self; repo = $Repo; slug = [string]$Identity.slug; board = $Settings.board; products = @($Settings.products)
        headerRouting = ([bool]$Settings.headerRouting -and -not [bool]$Identity.slugMismatch)
        enabled = ([bool]$Settings.enabled -and -not $Settings.configError -and $Settings.board -ceq $Board)
    }
}

# Every live factory registered in this runtime home, for header validity and
# conflicts. Snapshots (.pre-rebind-*), stray folders and projects that never
# ran are not factories. A sibling that cannot be read stays in the list as
# unreadable, so its products are not silently dropped from the conflict rule.
function Get-FactoryAutopilotFactories {
    param([Parameter(Mandatory = $true)]$Context, [Parameter(Mandatory = $true)]$Config)
    $selfKey = [string]$Context.projectKey
    $selfSettings = Get-FactoryAutopilotSettings $Config
    $factories = New-Object Collections.Generic.List[object]
    $selfRepo = Get-FactoryOwnRepo -Config $Config -Repository ([string]$Context.repositoryRoot)
    $factories.Add((New-FactoryAutopilotFactoryEntry $selfKey $true $selfRepo $selfSettings (Get-FactoryAutopilotIdentity $Config ([string]$Context.repositoryRoot)) $selfSettings.board))
    $projects = Split-Path -Parent ([IO.Path]::GetFullPath([string]$Context.projectData))
    foreach ($directory in @([IO.Directory]::GetDirectories($projects) | Sort-Object)) {
        $key = Split-Path -Leaf $directory
        if ($key -ceq $selfKey -or $key -cnotmatch '^[A-Za-z0-9_-][A-Za-z0-9._-]*-[0-9a-f]{8}$') { continue }
        $path = Join-Path $directory 'config.json'
        $statePath = Join-Path $directory 'state.json'
        if (-not [IO.File]::Exists($path) -or -not [IO.File]::Exists($statePath)) { continue }
        try {
            $other = Read-FactoryJson -Path $path
            $otherState = Read-FactoryAutopilotSiblingState $statePath
            $repo = Get-FactoryRepoName ([string](Get-FactoryNestedValue -Target $other -Name 'repo' -Default ''))
            $settings = Get-FactoryAutopilotSettings $other
        } catch {
            Write-Warning "Autopilot could not read factory '$key'; this factory picks up nothing until it can."
            $factories.Add([pscustomobject]@{ key = $key; self = $false; repo = ''; slug = ''; board = ''; products = @(); headerRouting = $false; enabled = $false; unreadable = $true })
            continue
        }
        if (-not $repo -or -not $otherState.ran) { continue }
        $identity = Get-FactoryAutopilotIdentity $other
        if (-not $identity.slug) { $identity = $otherState.identity }
        $factories.Add((New-FactoryAutopilotFactoryEntry $key $false $repo $settings $identity $selfSettings.board))
    }
    return $factories.ToArray()
}

# A header names a factory by its repo. The factory accepts it when it routes
# by header and the owner matches its slug (any owner when none is known).
function Test-FactoryAutopilotHeaderTarget {
    param($Factory, [string]$Header)
    if (-not [bool](Get-FactoryNestedValue $Factory 'headerRouting' $true)) { return $false }
    $slug = [string](Get-FactoryNestedValue $Factory 'slug' '')
    return -not $slug -or $slug -ceq $Header
}

# Display names of one custom field, matched by GID or case-insensitive name.
function Get-FactoryAutopilotFieldValues {
    param($Ticket, [string]$Field)
    if (-not $Field) { return @() }
    $values = foreach ($custom in @(Get-FactoryNestedValue -Target $Ticket -Name 'custom_fields' -Default @())) {
        if ($null -eq $custom) { continue }
        if ([string](Get-FactoryNestedValue $custom 'gid' '') -cne $Field -and [string](Get-FactoryNestedValue $custom 'name' '') -ine $Field) { continue }
        $enum = Get-FactoryNestedValue -Target $custom -Name 'enum_value'
        if ($null -ne $enum) { [string](Get-FactoryNestedValue $enum 'name' '') }
        foreach ($option in @(Get-FactoryNestedValue -Target $custom -Name 'multi_enum_values' -Default @())) {
            if ($null -ne $option) { [string](Get-FactoryNestedValue $option 'name' '') }
        }
        [string](Get-FactoryNestedValue -Target $custom -Name 'text_value' -Default '')
    }
    return Get-FactoryAutopilotList $values
}

# Outcome own | other | unrouted | conflict. Every factory computes the same
# route from the same list: a Repo: header that a named factory accepts wins
# over the product field. A header no factory accepts (wrong owner, or the
# factory routes by product only) falls back to the product, and when no
# product route applies either, the ticket is unrouted with the header reason.
function Resolve-FactoryAutopilotRoute {
    param($Ticket, $Settings, [object[]]$Factories)
    $header = Get-FactoryAsanaTaskRepo -Notes ([string](Get-FactoryNestedValue $Ticket 'notes' ''))
    $products = @(Get-FactoryAutopilotFieldValues $Ticket $Settings.productField)
    $product = if ($products.Count -eq 1) { $products[0] } else { '' }
    $result = [ordered]@{ outcome = 'unrouted'; route = ''; product = $product; repo = ''; reason = ''; factories = @() }
    $live = @($Factories | Where-Object { -not [bool](Get-FactoryNestedValue $_ 'unreadable' $false) })
    $named = @(if ($header) { $live | Where-Object { [string]$_.repo -ceq (Get-FactoryRepoName $header) } })
    $targets = @($named | Where-Object { Test-FactoryAutopilotHeaderTarget $_ $header })
    $headerReason = ''
    if ($header -and -not $named.Count) { $headerReason = 'invalid-header' }
    elseif ($named.Count -and -not $targets.Count) {
        $wrongOwner = @($named | Where-Object { [bool](Get-FactoryNestedValue $_ 'headerRouting' $true) -and [string](Get-FactoryNestedValue $_ 'slug' '') -cne $header }).Count
        $headerReason = if ($wrongOwner) { 'header-owner-mismatch' } else { 'header-routing-off' }
    }
    if ($targets.Count) {
        $result.route = 'header'
        $owners = @($targets | Where-Object enabled)
        if ($owners.Count -eq 0) {
            # The header names a known factory that does not pick up on this board.
            $result.reason = 'header-target-not-enabled'; $result.repo = Get-FactoryRepoName $header
            $result.factories = @($targets | ForEach-Object { [string]$_.repo } | Sort-Object -Unique)
            return [pscustomobject]$result
        }
    } else {
        $unrouted = {
            param($Reason)
            $result.reason = if ($headerReason -eq 'invalid-header') { "invalid-header-$Reason" } elseif ($headerReason) { $headerReason } else { $Reason }
            if ($headerReason -and $headerReason -ne 'invalid-header') { $result.repo = Get-FactoryRepoName $header }
            [pscustomobject]$result
        }
        if ($products.Count -eq 0) { return & $unrouted 'no-product' }
        if ($products.Count -gt 1) { return & $unrouted 'ambiguous-product' }
        $result.route = 'product'
        $owners = @($live | Where-Object { $_.enabled -and @($_.products | Where-Object { $_ -ieq $product }).Count })
        if ($owners.Count -eq 0) { $result.route = ''; return & $unrouted 'unknown-product' }
    }
    $result.factories = @($owners | ForEach-Object { [string]$_.repo } | Sort-Object)
    if ($owners.Count -gt 1) { $result.outcome = 'conflict'; $result.reason = 'several-factories' }
    else {
        $result.repo = [string]$owners[0].repo
        $result.outcome = if ([bool]$owners[0].self) { 'own' } else { 'other' }
    }
    return [pscustomobject]$result
}

# Returns the first skip rule a ticket hits, or $null. Assignment only matters
# for a ticket routed to this factory: unrouted tickets have no owner yet.
function Get-FactoryAutopilotSkip {
    param($Ticket, $Settings, [string]$Outcome)
    foreach ($membership in @(Get-FactoryNestedValue -Target $Ticket -Name 'memberships' -Default @())) {
        $project = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $membership 'project') 'gid' '')
        if ($Settings.board -and $project -and $project -cne $Settings.board) { continue }
        $section = Get-FactoryNestedValue -Target $membership -Name 'section'
        $sectionName = [string](Get-FactoryNestedValue $section 'name' '')
        $sectionGid = [string](Get-FactoryNestedValue $section 'gid' '')
        foreach ($skip in $Settings.skipSections) {
            if (($sectionGid -and $skip -ceq $sectionGid) -or ($sectionName -and $skip -ieq $sectionName)) {
                return [pscustomobject]@{ reason = 'section'; detail = $(if ($sectionName) { $sectionName } else { $sectionGid }) }
            }
        }
    }
    foreach ($type in @(Get-FactoryAutopilotFieldValues $Ticket $Settings.typeField)) {
        if (@($Settings.skipTypes | Where-Object { $_ -ieq $type }).Count) { return [pscustomobject]@{ reason = 'type'; detail = $type } }
    }
    $assignee = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $Ticket 'assignee') 'gid' '')
    if ($Outcome -eq 'own' -and $assignee -and $assignee -cne $Settings.ownerGid) {
        return [pscustomobject]@{ reason = 'assigned-elsewhere'; detail = '' }
    }
    # Trust lever: only listed creators may start an unattended worker here.
    $creator = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $Ticket 'created_by') 'gid' '')
    if ($Outcome -eq 'own' -and @($Settings.allowedCreators).Count -and $creator -cnotin @($Settings.allowedCreators)) {
        return [pscustomobject]@{ reason = 'creator-not-allowed'; detail = '' }
    }
    return $null
}

# One decision per ticket: pickup, ignore (another factory's ticket) or a
# visible skipped/unrouted/conflict event.
function Get-FactoryAutopilotDecision {
    param($Ticket, $Settings, [object[]]$Factories)
    $route = Resolve-FactoryAutopilotRoute $Ticket $Settings $Factories
    $decision = [ordered]@{ action = 'ignore'; type = ''; route = $route.route; product = $route.product; repo = $route.repo
        reason = $route.reason; detail = ''; factories = @($route.factories) }
    if ($route.outcome -eq 'other') { return [pscustomobject]$decision }
    $skip = Get-FactoryAutopilotSkip $Ticket $Settings $route.outcome
    $unreadable = @($Factories | Where-Object { [bool](Get-FactoryNestedValue $_ 'unreadable' $false) } | ForEach-Object { [string]$_.key })
    if ($null -ne $skip) {
        $decision.action = 'event'; $decision.type = 'intake.skipped'; $decision.reason = $skip.reason; $decision.detail = $skip.detail
    } elseif ($route.outcome -eq 'own' -and $unreadable.Count) {
        # An unreadable sibling may own the same route: nobody picks it up.
        $decision.action = 'event'; $decision.type = 'intake.conflict'; $decision.reason = 'factory-unreadable'
        $decision.factories = @(@($route.factories) + $unreadable)
    } elseif ($route.outcome -eq 'own') { $decision.action = 'pickup'; $decision.type = 'intake.picked-up' }
    else { $decision.action = 'event'; $decision.type = "intake.$($route.outcome)" }
    return [pscustomobject]$decision
}

function Get-FactoryAutopilotTicketFields {
    return 'gid,name,notes,permalink_url,created_at,modified_at,completed,created_by.gid,assignee.gid,memberships.project.gid,memberships.section.gid,' +
        'memberships.section.name,custom_fields.gid,custom_fields.name,custom_fields.enum_value.name,' +
        'custom_fields.multi_enum_values.name,custom_fields.text_value'
}

# Local idempotency ledger, written only under the project's poll mutex.
function Get-FactoryAutopilotLedgerPath { param($Context) Join-Path ([string]$Context.projectData) 'autopilot-intake.json' }

function Read-FactoryAutopilotLedger {
    param($Context)
    $path = Get-FactoryAutopilotLedgerPath $Context
    $ledger = if ([IO.File]::Exists($path)) { Read-FactoryJson -Path $path } else { $null }
    if ($null -eq $ledger) { $ledger = [pscustomobject]@{ version = 1; tickets = [pscustomobject]@{} } }
    if ($null -eq (Get-FactoryNestedValue $ledger 'tickets')) { Set-FactoryProperty $ledger 'tickets' ([pscustomobject]@{}) }
    return $ledger
}

function Get-FactoryAutopilotEntry { param($Ledger, [string]$Gid) Get-FactoryNestedValue $Ledger.tickets $Gid }

# The routing inputs a decision depends on: this factory's settings and what
# it sees of every factory. This factory's own enabled flag is left out: no
# decision is made while it is off, and a dry run forces it on.
function Get-FactoryAutopilotRoutingFingerprint {
    param($Settings, [object[]]$Factories)
    $sorted = { param($Values) @(@($Values) | ForEach-Object { ([string]$_).ToLowerInvariant() } | Sort-Object -Unique) }
    $inputs = [ordered]@{
        board = $Settings.board; products = & $sorted $Settings.products; productField = $Settings.productField; typeField = $Settings.typeField
        skipTypes = & $sorted $Settings.skipTypes; skipSections = & $sorted $Settings.skipSections; ownerGid = $Settings.ownerGid
        allowedCreators = & $sorted $Settings.allowedCreators
        factories = @(@($Factories) | Sort-Object { [string]$_.key } | ForEach-Object {
            [ordered]@{ key = [string]$_.key; self = [bool]$_.self; enabled = $(if ($_.self) { $null } else { [bool]$_.enabled }); board = [string]$_.board
                products = & $sorted $_.products; slug = [string](Get-FactoryNestedValue $_ 'slug' ''); headerRouting = [bool](Get-FactoryNestedValue $_ 'headerRouting' $true)
                unreadable = [bool](Get-FactoryNestedValue $_ 'unreadable' $false) }
        })
    }
    return Get-FactoryTextSha256 -Value ($inputs | ConvertTo-Json -Depth 6 -Compress)
}

# The ticket inputs a decision depends on, all from the board listing. A
# section move does not change modified_at, so modified_at alone is not enough.
function Get-FactoryAutopilotTicketFingerprint {
    param($Ticket, $Settings)
    $sections = @(foreach ($membership in @(Get-FactoryNestedValue -Target $Ticket -Name 'memberships' -Default @())) {
        $section = Get-FactoryNestedValue $membership 'section'
        "$([string](Get-FactoryNestedValue (Get-FactoryNestedValue $membership 'project') 'gid' '')):$([string](Get-FactoryNestedValue $section 'gid' '')):$([string](Get-FactoryNestedValue $section 'name' ''))"
    }) | Sort-Object
    $inputs = [ordered]@{
        sections = @($sections); types = @(Get-FactoryAutopilotFieldValues $Ticket $Settings.typeField); products = @(Get-FactoryAutopilotFieldValues $Ticket $Settings.productField)
        assignee = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $Ticket 'assignee') 'gid' '')
        creator = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $Ticket 'created_by') 'gid' '')
        header = Get-FactoryAsanaTaskRepo -Notes ([string](Get-FactoryNestedValue $Ticket 'notes' ''))
    }
    return Get-FactoryTextSha256 -Value ($inputs | ConvertTo-Json -Depth 4 -Compress)
}

# A decided ticket is not evaluated again: a pickup, a claim by another
# factory, a terminal failure or a manual add for good; a skipped, unrouted or
# conflict event until its routing or ticket inputs change.
function Test-FactoryAutopilotDecided {
    param($Entry, $Ticket, $Settings, [string]$RoutingFingerprint)
    $outcome = [string](Get-FactoryNestedValue $Entry 'outcome' '')
    if ($outcome -in @('picked-up', 'claimed-elsewhere', 'failed', 'manual')) { return $true }
    if ($outcome -notlike 'intake.*') { return $false }
    return $RoutingFingerprint -and $RoutingFingerprint -ceq [string](Get-FactoryNestedValue $Entry 'routingFingerprint' '') -and
        (Get-FactoryAutopilotTicketFingerprint $Ticket $Settings) -ceq [string](Get-FactoryNestedValue $Entry 'ticketFingerprint' '')
}

# Pickup periods live in state.json under autopilotPickup: enabledAt starts
# the current period, firstEnabledAt is the first ever, and disabledAt is set
# when the scheduler first sees pickup off. Only tickets created in the current
# period are picked up: a re-enable never takes the backlog of the off time.
function Open-FactoryAutopilotPeriod {
    param($State, [string]$Now)
    $period = Get-FactoryNestedValue $State 'autopilotPickup'
    if ($null -eq $period) { $period = [pscustomobject]@{}; Set-FactoryProperty $State 'autopilotPickup' $period }
    if (-not [string](Get-FactoryNestedValue $period 'enabledAt' '') -or [string](Get-FactoryNestedValue $period 'disabledAt' '')) {
        Set-FactoryProperty $period 'enabledAt' $Now
        Set-FactoryProperty $period 'disabledAt' $null
    }
    if (-not [string](Get-FactoryNestedValue $period 'firstEnabledAt' '')) { Set-FactoryProperty $period 'firstEnabledAt' $Now }
}

# Called by the scheduler on every tick; it writes state once, when it first
# sees pickup off after a period was opened.
function Close-FactoryAutopilotPeriod {
    param($Context, $Config, $State)
    $open = { param($Period) [string](Get-FactoryNestedValue $Period 'enabledAt' '') -and -not [string](Get-FactoryNestedValue $Period 'disabledAt' '') }
    if (-not (& $open (Get-FactoryNestedValue $State 'autopilotPickup'))) { return $false }
    if ((Get-FactoryAutopilotSettings $Config).enabled) { return $false }
    $mutex = Enter-FactoryMutex -ProjectKey ([string]$Context.projectKey)
    try {
        $latest = Read-FactoryJson -Path ([string]$Context.statePath)
        $period = Get-FactoryNestedValue $latest 'autopilotPickup'
        if (-not (& $open $period)) { return $false }
        Set-FactoryProperty $period 'disabledAt' (Get-FactoryUtcTimestamp)
        Write-FactoryJsonAtomic -Path ([string]$Context.statePath) -Value $latest
    } finally { Exit-FactoryMutex -Mutex $mutex }
    return $true
}

# The later of autopilot.createdAfter and the start of the current period.
# Before the first enable, or while pickup is off, a dry run previews from now.
function Get-FactoryAutopilotCutoff {
    param($Settings, $State)
    $period = Get-FactoryNestedValue $State 'autopilotPickup'
    $enabledAt = [string](Get-FactoryNestedValue $period 'enabledAt' '')
    $cutoff = if ($enabledAt -and -not [string](Get-FactoryNestedValue $period 'disabledAt' '')) { ConvertTo-FactoryUtcDateTime $enabledAt } else { [DateTime]::UtcNow }
    if ($Settings.createdAfter) {
        $after = ConvertTo-FactoryUtcDateTime $Settings.createdAfter
        if ($after -gt $cutoff) { $cutoff = $after }
    }
    return $cutoff
}

# Why a ticket before the cutoff is not picked up, for the dry run.
function Get-FactoryAutopilotCutoffLabel {
    param($Settings, $State, [DateTime]$CreatedUtc)
    if ($Settings.createdAfter -and $CreatedUtc -lt (ConvertTo-FactoryUtcDateTime $Settings.createdAfter)) { return 'created before autopilot.createdAfter' }
    $first = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $State 'autopilotPickup') 'firstEnabledAt' '')
    if ($first -and $CreatedUtc -ge (ConvertTo-FactoryUtcDateTime $first)) { return 'created while pickup was off' }
    return 'created before pickup was enabled'
}

function Set-FactoryAutopilotEntry {
    param($Context, $Ledger, [string]$Gid, [Collections.IDictionary]$Values)
    $entry = Get-FactoryAutopilotEntry $Ledger $Gid
    if ($null -eq $entry) { $entry = [pscustomobject]@{}; Set-FactoryProperty $Ledger.tickets $Gid $entry }
    foreach ($name in @($Values.Keys)) { Set-FactoryProperty $entry ([string]$name) $Values[$name] }
    Set-FactoryProperty $entry 'updatedAt' (Get-FactoryUtcTimestamp)
    $null = Write-FactoryJsonAtomic -Path (Get-FactoryAutopilotLedgerPath $Context) -Value $Ledger
}

function Get-FactoryAutopilotEventKey {
    param([string]$Gid, $Decision)
    if ($Decision.type -eq 'intake.picked-up') { return "intake.picked-up:$Gid" }
    return "$($Decision.type):$($Gid):$($Decision.reason):$($Decision.detail):$(@($Decision.factories) -join ',')"
}

# Intake event IDs already in the log: read once per process and kept current
# by Write-FactoryAutopilotEvent, so a new event costs no scan of the log.
$script:FactoryAutopilotLoggedEvents = $null
function Test-FactoryAutopilotEventLogged {
    param($Context, [string]$EventId)
    $cache = $script:FactoryAutopilotLoggedEvents
    if ($null -eq $cache -or $cache.projectData -cne [string]$Context.projectData) {
        $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($logged in @(Read-FactoryEvents -ProjectData ([string]$Context.projectData))) {
            if ([string]$logged.type -like 'intake.*') { [void]$ids.Add([string]$logged.eventId) }
        }
        $cache = [pscustomobject]@{ projectData = [string]$Context.projectData; ids = $ids }
        $script:FactoryAutopilotLoggedEvents = $cache
    }
    return $cache.ids.Contains($EventId)
}

# Writes one intake event at most once: its ID derives from the project and
# the decision, and an ID already in the log is never appended again.
function Write-FactoryAutopilotEvent {
    param($Context, [string]$Gid, $Decision)
    $key = Get-FactoryAutopilotEventKey $Gid $Decision
    $eventId = [Guid]::ParseExact((Get-FactoryTextSha256 -Value "$([string]$Context.projectKey)|$key").Substring(0, 32), 'N').ToString()
    if (Test-FactoryAutopilotEventLogged $Context $eventId) { return $false }
    $data = [ordered]@{ source = 'asana'; ticket = $Gid; route = [string]$Decision.route; product = [string]$Decision.product
        repo = [string]$Decision.repo; reason = [string]$Decision.reason; detail = [string]$Decision.detail; factories = @($Decision.factories) }
    $record = New-FactoryEventRecord -ProjectId ([string]$Context.projectKey) -Task ([pscustomobject]@{ id = $Gid; attempts = 0 }) -Type ([string]$Decision.type) -Actor 'factory' -Data $data
    $record.eventId = $eventId
    if (-not (Write-FactoryEvents -ProjectData ([string]$Context.projectData) -Events @($record))) {
        throw "Could not write the $($Decision.type) event for ticket $Gid."
    }
    [void]$script:FactoryAutopilotLoggedEvents.ids.Add($eventId)
    return $true
}

# Records a visible event once and the ticket's outcome in the ledger.
function Set-FactoryAutopilotOutcome {
    param($Context, $Ledger, [string]$Gid, $Decision, [string]$Outcome, [Collections.IDictionary]$Values = @{})
    $key = Get-FactoryAutopilotEventKey $Gid $Decision
    if ([string](Get-FactoryNestedValue (Get-FactoryAutopilotEntry $Ledger $Gid) 'eventKey' '') -cne $key) { $null = Write-FactoryAutopilotEvent $Context $Gid $Decision }
    $record = [ordered]@{ outcome = $Outcome; eventKey = $key }
    foreach ($name in @($Values.Keys)) { $record[$name] = $Values[$name] }
    Set-FactoryAutopilotEntry $Context $Ledger $Gid $record
}

function New-FactoryAutopilotDecision {
    param($Decision, [string]$Type, [string]$Reason, [string]$Detail = '', [string[]]$Factories = @())
    $copy = [ordered]@{ type = $Type; route = [string]$Decision.route; product = [string]$Decision.product; repo = [string]$Decision.repo
        reason = $Reason; detail = $Detail; factories = $(if ($Factories.Count) { @($Factories) } else { @($Decision.factories) }) }
    return [pscustomobject]$copy
}

# The limits enqueue-task.ps1 enforces: a ticket that breaks one can never be
# queued, so it is refused before the board says it is claimed. A header route
# is queued unforced, so its repo must be this factory's, as enqueue checks.
function Get-FactoryAutopilotEnqueueRefusal {
    param($Ticket, $Decision = $null, [string]$SelfRepo = '')
    $title = ([string]$Ticket.name).Trim()
    if (-not $title) { return 'empty-title' }
    if ($title.Length -gt 500) { return 'title-too-long' }
    if (([string]$Ticket.notes).Trim().Length -gt 50000) { return 'brief-too-long' }
    if ($null -ne $Decision -and [string]$Decision.route -eq 'header' -and
        (Get-FactoryRepoName (Get-FactoryAsanaTaskRepo -Notes ([string]$Ticket.notes))) -cne $SelfRepo) { return 'repo-mismatch' }
    return ''
}

# A refusal by enqueue-task.ps1 that no retry can change, as a fixed code.
function Get-FactoryAutopilotEnqueueFailureCode {
    param([string]$Message)
    if ($Message -match 'title may contain at most') { return 'title-too-long' }
    if ($Message -match 'brief may contain at most') { return 'brief-too-long' }
    if ($Message -match 'requires non-empty title and brief') { return 'empty-title' }
    if ($Message -match 'Task belongs to repo|has no Repo header') { return 'repo-mismatch' }
    return ''
}
$script:FactoryAutopilotEnqueueRetries = 5

# The board marker names the repo and a short factory id only: no paths,
# tokens or local details. It says "claimed": the queue entry comes next.
function Get-FactoryAutopilotMarkerText {
    param([string]$Repo, [string]$FactoryId, $Decision)
    $via = if ($Decision.route -eq 'header') { 'its Repo: header' } else { "product $($Decision.product)" }
    return "PICKED UP (factory): repo $Repo, factory $FactoryId, routed by $via. The $Repo factory has claimed this ticket; no manual add is needed."
}

# Markers in board order (created_at, then gid): the first one wins.
function Get-FactoryAutopilotMarkers {
    param([object[]]$Comments = @())
    return @(foreach ($comment in @($Comments)) {
        if ([string](Get-FactoryNestedValue $comment 'text' '') -match '^\s*PICKED UP \(factory\): repo ([a-z0-9_.-]+), factory ([0-9a-f]{8}),') {
            [pscustomobject]@{ repo = $Matches[1]; factoryId = $Matches[2] }
        }
    })
}

# One pickup per ticket: the ledger, the marker read-back and the event ID
# each make a retry or a restart repeat no board or event-log write. When two
# factories claim a ticket at once, the earliest marker wins and the other
# records a conflict without queueing it.
function Invoke-FactoryAutopilotPickup {
    param($Context, $Config, $Settings, [object[]]$Factories, $Ledger, [string]$Gid, [string]$SelfRepo)
    $fresh = (Invoke-FactoryAsana -Config $Config -Path "/tasks/$Gid`?opt_fields=$(Get-FactoryAutopilotTicketFields)").data
    if ($null -eq $fresh -or [bool]$fresh.completed) { return $false }
    $decision = Get-FactoryAutopilotDecision $fresh $Settings $Factories
    if ($decision.action -ne 'pickup') { return $false }
    $selfId = Get-FactoryAutopilotFactoryId ([string]$Context.projectKey)
    $markers = @(Get-FactoryAutopilotMarkers @(Get-FactoryAsanaComments -Config $Config -Gid $Gid))
    if (-not $markers.Count) {
        $refusal = Get-FactoryAutopilotEnqueueRefusal $fresh $decision $SelfRepo
        if ($refusal) {
            Set-FactoryAutopilotOutcome $Context $Ledger $Gid (New-FactoryAutopilotDecision $decision 'intake.failed' $refusal) 'failed'
            return $false
        }
        Set-FactoryAutopilotEntry $Context $Ledger $Gid ([ordered]@{ phase = 'marking'; route = $decision.route; product = $decision.product })
        $null = Add-FactoryAsanaComment -Config $Config -Gid $Gid -Text (Get-FactoryAutopilotMarkerText $SelfRepo $selfId $decision)
        $markers = @(Get-FactoryAutopilotMarkers @(Get-FactoryAsanaComments -Config $Config -Gid $Gid))
        if (-not $markers.Count) { throw "The pickup marker of ticket $Gid did not read back." }
    }
    if ($markers[0].factoryId -cne $selfId) {
        # Derived from the board, not this attempt, so a retry keeps the same event.
        $reason = if (@($markers | Where-Object factoryId -ceq $selfId).Count) { 'lost-race' } else { 'picked-up-elsewhere' }
        $conflict = New-FactoryAutopilotDecision $decision 'intake.conflict' $reason "factory $($markers[0].factoryId)" @(@([string]$markers[0].repo, $SelfRepo) | Sort-Object -Unique)
        Set-FactoryAutopilotOutcome $Context $Ledger $Gid $conflict 'claimed-elsewhere'
        return $false
    }
    Set-FactoryAutopilotEntry $Context $Ledger $Gid ([ordered]@{ phase = 'marked'; route = $decision.route; product = $decision.product })
    $url = [string]$fresh.permalink_url
    if (-not $url) { $url = "https://app.asana.com/0/0/$Gid" }
    $notes = [string]$fresh.notes
    if (-not $notes) { $notes = "Asana task $Gid`: $([string]$fresh.name)" }
    $via = if ($decision.route -eq 'header') { 'Repo: header' } else { "product $($decision.product)" }
    $intake = [ordered]@{
        version = 1
        source = [ordered]@{ adapter = 'asana'; id = $Gid; url = $url; suppliedUrl = $url }
        startMode = $Settings.pickupStartMode; title = [string]$fresh.name; brief = $notes; acceptanceCriteria = @()
        sourceNotes = @("Picked up by autopilot intake routing ($via).")
        sourceError = $null
    }
    $intakePath = Join-Path $Context.sessionsPath "autopilot-$Gid-$([Guid]::NewGuid().ToString('N')).json"
    try {
        Write-FactoryJsonAtomic -Path $intakePath -Value $intake
        # A product route was decided here, so only it forces the repository
        # check; a header route names this factory and passes it unforced.
        $queued = & (Join-Path $PSScriptRoot 'enqueue-task.ps1') -Repository $Context.repositoryRoot -IntakePath $intakePath -NoResume -Force:($decision.route -ne 'header') | ConvertFrom-Json -DateKind String
        if (-not $queued.duplicate -and -not $queued.queued) { throw "Factory could not queue ticket $Gid." }
    } catch {
        # A refusal no retry can change is terminal; a transient failure is
        # retried on later polls, a bounded number of times.
        $code = Get-FactoryAutopilotEnqueueFailureCode $_.Exception.Message
        $attempts = [int](Get-FactoryNestedValue (Get-FactoryAutopilotEntry $Ledger $Gid) 'enqueueAttempts' 0) + 1
        if (-not $code -and $attempts -ge $script:FactoryAutopilotEnqueueRetries) { $code = 'enqueue-retries-exhausted' }
        if ($code) {
            Set-FactoryAutopilotOutcome $Context $Ledger $Gid (New-FactoryAutopilotDecision $decision 'intake.failed' $code) 'failed' ([ordered]@{ enqueueAttempts = $attempts })
            return $false
        }
        Set-FactoryAutopilotEntry $Context $Ledger $Gid ([ordered]@{ enqueueAttempts = $attempts })
        throw
    } finally { Remove-Item -LiteralPath $intakePath -Force -ErrorAction SilentlyContinue }
    $null = Write-FactoryAutopilotEvent $Context $Gid $decision
    Set-FactoryAutopilotEntry $Context $Ledger $Gid ([ordered]@{ phase = 'done'; outcome = 'picked-up'; eventKey = (Get-FactoryAutopilotEventKey $Gid $decision); pickedUpAt = Get-FactoryUtcTimestamp })
    return $true
}
