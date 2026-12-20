#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/asana-common.ps1')
. (Join-Path $PluginRoot 'scripts/autopilot-intake.ps1')

function Assert-Routing { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }

# Example mapping from docs/dev/PROJECT-CONFIG.md: three product factories, and
# a review-desk factory whose tickets carry a Repo: header instead of a product.
function New-RoutingConfig { param([string]$Repo, [string[]]$Products, [bool]$Enabled = $true, [string]$Board = '20')
    $config = Get-FactoryProjectConfigDefaults
    $config.repo = $Repo
    $config.asana.enabled = $true; $config.asana.project = $Board; $config.asana.operatorGid = 'owner-1'
    $config.asana.fields.factory = 'factory-field'
    $config.autopilot.enabled = $Enabled; $config.autopilot.products = @($Products); $config.autopilot.productField = 'Product'
    return $config
}
function New-Factory { param([string]$Repo, [string[]]$Products, [bool]$Self = $false, [bool]$Enabled = $true)
    [pscustomobject]@{ key = $Repo; self = $Self; repo = $Repo; enabled = $Enabled; board = '20'; products = @($Products) }
}
function New-Ticket { param([string]$Product = '', [string]$Notes = 'Steps to reproduce', [string]$Type = 'Bug', [string]$Section = 'Triage', [string]$Assignee = '', [string[]]$MultiProduct = @(), [string]$Creator = 'reporter-1')
    $fields = @([pscustomobject]@{ gid = 'type-field'; name = 'Type'; enum_value = [pscustomobject]@{ name = $Type } })
    if ($Product) { $fields += [pscustomobject]@{ gid = 'product-field'; name = 'Product'; enum_value = [pscustomobject]@{ name = $Product } } }
    if ($MultiProduct.Count) { $fields += [pscustomobject]@{ gid = 'product-field'; name = 'Product'; enum_value = $null; multi_enum_values = @($MultiProduct | ForEach-Object { [pscustomobject]@{ name = $_ } }) } }
    [pscustomobject]@{ gid = '9001'; name = 'Ticket'; notes = $Notes; completed = $false; custom_fields = $fields; created_by = [pscustomobject]@{ gid = $Creator }
        assignee = $(if ($Assignee) { [pscustomobject]@{ gid = $Assignee } } else { $null })
        memberships = @([pscustomobject]@{ project = [pscustomobject]@{ gid = '20' }; section = [pscustomobject]@{ gid = "s-$Section"; name = $Section } }) }
}

$selfConfig = New-RoutingConfig 'orbit-people' @('Orbit People')
$settings = Get-FactoryAutopilotSettings $selfConfig
$factories = @(
    (New-Factory 'orbit-people' @('Orbit People') -Self $true)
    (New-Factory 'orbit-help' @('Orbit Help'))
    (New-Factory 'orbit-logs' @('Orbit Logs'))
    (New-Factory 'review-desk' @())
)
function Get-Decision { param($Ticket, $Factories = $factories) Get-FactoryAutopilotDecision $Ticket $settings $Factories }

# Off by default, and the shipped settings skip Service Requests and Hold Off On.
$defaults = Get-FactoryProjectConfigDefaults
$defaultSettings = Get-FactoryAutopilotSettings $defaults
Assert-Routing (-not $defaultSettings.enabled -and $defaults.autopilot.enabled -is [bool] -and -not $defaults.autopilot.enabled) 'Autopilot pickup is not off by default.'
Assert-Routing (@($defaultSettings.products).Count -eq 0 -and -not $defaultSettings.productField) 'The shipped config routes a product to a factory.'
Assert-Routing ('Service Request' -in $defaultSettings.skipTypes -and 'Hold Off On' -in $defaultSettings.skipSections) 'Shipped skip rules are missing.'
$stringFlag = New-RoutingConfig 'orbit-people' @('Orbit People'); $stringFlag.autopilot.enabled = 'true'
Assert-Routing (-not (Get-FactoryAutopilotSettings $stringFlag).enabled) 'A non-boolean autopilot flag enabled pickup.'
$asanaOff = New-RoutingConfig 'orbit-people' @('Orbit People'); $asanaOff.asana.enabled = $false
Assert-Routing (-not (Get-FactoryAutopilotSettings $asanaOff).enabled) 'Autopilot ran without the existing Asana configuration.'
foreach ($field in @('Factory', 'factory-field')) {
    $retired = New-RoutingConfig 'orbit-people' @('Orbit People'); $retired.autopilot.productField = $field
    $parsed = Get-FactoryAutopilotSettings $retired
    Assert-Routing ($parsed.configError -match 'retired Factory field' -and -not $parsed.productField) "Routing accepted the retired Factory field as '$field'."
    Assert-Routing ((Get-FactoryAutopilotNotice $retired) -match '^Autopilot intake refused: .*retired Factory field') "The retired Factory field as '$field' showed no intake notice."
}
# Trust levers keep the brief's behaviour by default; a bad value is a clear
# config error, and a cutoff without an explicit offset is refused.
Assert-Routing ($settings.headerRouting -and $settings.pickupStartMode -eq 'auto' -and -not @($settings.allowedCreators).Count -and -not $settings.configError) 'The trust levers changed the default behaviour.'
foreach ($case in @(@('2026-12-20T09:00:00Z', ''), @('2026-12-20T11:00:00.5+02:00', ''), @('2026-12-20T09:00:00', 'createdAfter'), @('20/12/2026', 'createdAfter'), @('2026-13-40T09:00:00Z', 'createdAfter'))) {
    $timed = New-RoutingConfig 'orbit-people' @('Orbit People'); $timed.autopilot.createdAfter = $case[0]
    $parsed = Get-FactoryAutopilotSettings $timed
    Assert-Routing ($(if ($case[1]) { $parsed.configError -match $case[1] -and -not $parsed.createdAfter } else { -not $parsed.configError -and $parsed.createdAfter -eq $case[0] })) "createdAfter '$($case[0])' was not validated."
}
$badMode = New-RoutingConfig 'orbit-people' @('Orbit People'); $badMode.autopilot.pickupStartMode = 'later'
Assert-Routing ((Get-FactoryAutopilotSettings $badMode).configError -match 'pickupStartMode') 'An unknown pickupStartMode was accepted.'
# Status and doctor show a board factory without intake, and stay quiet otherwise.
$noIntake = New-RoutingConfig 'orbit-people' @('Orbit People') -Enabled $false
Assert-Routing ((Get-FactoryAutopilotNotice $noIntake) -ceq 'No board intake: Factory = Ready is retired; enable autopilot or add tickets by hand.') 'Asana with pickup off showed no intake notice.'
Assert-Routing ((Get-FactoryAutopilotNotice $badMode) -match '^Autopilot intake refused: autopilot\.pickupStartMode') 'A refused autopilot setting showed no notice.'
Assert-Routing (-not (Get-FactoryAutopilotNotice $selfConfig) -and -not (Get-FactoryAutopilotNotice $asanaOff)) 'A working or non-Asana factory showed an intake notice.'
foreach ($caller in @('factory-cli.ps1', 'factory-doctor.ps1', 'factory-status-json.ps1')) {
    $callerText = [IO.File]::ReadAllText((Join-Path $PluginRoot "scripts/$caller"))
    Assert-Routing ($callerText -match 'Get-FactoryAutopilotNotice' -and $callerText -match 'Get-FactoryAutopilotFailures') "$caller does not show the board intake notice and failed pickups."
}

# Routing by product.
$decision = Get-Decision (New-Ticket 'Orbit People')
Assert-Routing ($decision.action -eq 'pickup' -and $decision.route -eq 'product' -and $decision.repo -eq 'orbit-people' -and $decision.product -eq 'Orbit People') 'The product did not route to the owning factory.'
Assert-Routing ((Get-Decision (New-Ticket 'orbit people')).action -eq 'pickup') 'Product matching is case-sensitive.'
Assert-Routing ((Get-Decision (New-Ticket 'Orbit Help')).action -eq 'ignore') "Another factory's product was not left alone."
# A Repo: header routes, and a valid header wins over the product.
$decision = Get-Decision (New-Ticket -Notes "Repo: owner/orbit-people`nReview finding")
Assert-Routing ($decision.action -eq 'pickup' -and $decision.route -eq 'header') 'A Repo: header did not route without a product.'
$decision = Get-Decision (New-Ticket 'Orbit People' "Repo: owner/review-desk`nReview finding")
Assert-Routing ($decision.action -eq 'ignore' -and $decision.repo -eq 'review-desk') 'The product overrode a valid Repo: header.'
$decision = Get-Decision (New-Ticket 'Orbit Logs' "Repo: owner/orbit-people`nBody")
Assert-Routing ($decision.action -eq 'pickup' -and $decision.route -eq 'header') 'The header did not take precedence over another product.'
# An invalid header (no registered factory owns it) falls back to the product.
$decision = Get-Decision (New-Ticket 'Orbit People' "Repo: owner/unknown-repo`nBody")
Assert-Routing ($decision.action -eq 'pickup' -and $decision.route -eq 'product') 'An invalid header blocked product routing.'
$decision = Get-Decision (New-Ticket '' "Repo: owner/unknown-repo`nBody")
Assert-Routing ($decision.type -eq 'intake.unrouted' -and $decision.reason -eq 'invalid-header-no-product') 'An invalid header without product was not unrouted.'

# Unknown and ambiguous products stay visible as unrouted events.
$decision = Get-Decision (New-Ticket 'Orbit Chat')
Assert-Routing ($decision.action -eq 'event' -and $decision.type -eq 'intake.unrouted' -and $decision.reason -eq 'unknown-product') 'An unknown product was not unrouted.'
$decision = Get-Decision (New-Ticket)
Assert-Routing ($decision.type -eq 'intake.unrouted' -and $decision.reason -eq 'no-product') 'A ticket without product was not unrouted.'
$decision = Get-Decision (New-Ticket -MultiProduct @('Orbit People', 'Orbit Help'))
Assert-Routing ($decision.type -eq 'intake.unrouted' -and $decision.reason -eq 'ambiguous-product') 'An ambiguous product was picked up.'

# Two factories that both claim the route: nobody picks it up, a conflict is visible.
$twin = @($factories + @(New-Factory 'orbit-people-two' @('Orbit People')))
$decision = Get-Decision (New-Ticket 'Orbit People') $twin
Assert-Routing ($decision.action -eq 'event' -and $decision.type -eq 'intake.conflict' -and ($decision.factories -join ',') -eq 'orbit-people,orbit-people-two') 'Conflicting factories did not produce a conflict.'
$sameRepo = @($factories + @([pscustomobject]@{ key = 'copy'; self = $false; repo = 'orbit-people'; enabled = $true; board = '20'; products = @() }))
Assert-Routing ((Get-Decision (New-Ticket -Notes "Repo: owner/orbit-people`nBody") $sameRepo).type -eq 'intake.conflict') 'Two factories for one header repo did not conflict.'
$disabledTwin = @($factories + @(New-Factory 'orbit-people-two' @('Orbit People') -Enabled $false))
Assert-Routing ((Get-Decision (New-Ticket 'Orbit People') $disabledTwin).action -eq 'pickup') 'A factory with pickup off caused a conflict.'

# A valid header for a factory that does not pick up on this board stays visible.
$parked = @($factories | Where-Object repo -ne 'review-desk') + @(New-Factory 'review-desk' @() -Enabled $false)
$decision = Get-Decision (New-Ticket 'Orbit People' "Repo: owner/review-desk`nReview finding") $parked
Assert-Routing ($decision.type -eq 'intake.unrouted' -and $decision.reason -eq 'header-target-not-enabled' -and $decision.repo -eq 'review-desk') 'A header for a factory with pickup off was ignored silently.'
# A header must name the owner when the factory's owner is known.
$owned = @($factories | Where-Object { -not $_.self }) + @([pscustomobject]@{ key = 'orbit-people'; self = $true; repo = 'orbit-people'; slug = 'owner/orbit-people'; enabled = $true; board = '20'; products = @('Orbit People') })
Assert-Routing ((Get-Decision (New-Ticket -Notes "Repo: owner/orbit-people`nBody") $owned).action -eq 'pickup') 'The full owner/repo header did not route.'
$decision = Get-Decision (New-Ticket -Notes "Repo: anyone/orbit-people`nBody") $owned
Assert-Routing ($decision.type -eq 'intake.unrouted' -and $decision.reason -eq 'header-owner-mismatch' -and $decision.repo -eq 'orbit-people') "A header with another owner targeted this factory."
# Trust levers: headerRouting=false makes the factory refuse headers that name
# it; a header for another factory is that factory's call. allowedCreators
# limits who starts a run.
$productOnly = @($factories | Where-Object { -not $_.self }) + @([pscustomobject]@{ key = 'orbit-people'; self = $true; repo = 'orbit-people'; enabled = $true; board = '20'; products = @('Orbit People'); headerRouting = $false })
$decision = Get-Decision (New-Ticket -Notes "Repo: owner/orbit-people`nBody") $productOnly
Assert-Routing ($decision.type -eq 'intake.unrouted' -and $decision.reason -eq 'header-routing-off') 'headerRouting=false still routed by header.'
Assert-Routing ((Get-Decision (New-Ticket 'Orbit People' "Repo: owner/orbit-people`nBody") $productOnly).action -eq 'pickup') 'headerRouting=false did not fall back to the product.'
Assert-Routing ((Get-Decision (New-Ticket 'Orbit People' "Repo: owner/review-desk`nBody") $productOnly).action -eq 'ignore') "headerRouting=false overrode another factory's header."

# Every factory computes the same route for a ticket. Two factories, each
# seeing the other with the slug it published: the product owner and a
# review desk that is named only by Repo: headers.
$deskSettings = Get-FactoryAutopilotSettings (New-RoutingConfig 'review-desk' @())
function Get-PairOutcome { param($Ticket, [bool]$DeskHeaders = $true)
    $view = { param([string]$Self) @(
        [pscustomobject]@{ key = 'people'; self = ($Self -eq 'people'); repo = 'orbit-people'; slug = 'owner/orbit-people'; enabled = $true; board = '20'; products = @('Orbit People'); headerRouting = $true }
        [pscustomobject]@{ key = 'desk'; self = ($Self -eq 'desk'); repo = 'review-desk'; slug = 'owner/review-desk'; enabled = $true; board = '20'; products = @(); headerRouting = $DeskHeaders }) }
    $people = Get-FactoryAutopilotDecision $Ticket $settings (& $view 'people')
    $desk = Get-FactoryAutopilotDecision $Ticket $deskSettings (& $view 'desk')
    return "$($people.action)/$($people.reason)|$($desk.action)/$($desk.reason)"
}
$pairCases = @(
    , @('a header with the wrong owner falls back to the product', (New-Ticket 'Orbit People' "Repo: attacker/review-desk`nBody"), $true, 'pickup/|ignore/')
    , @('a header refused by headerRouting falls back to the product', (New-Ticket 'Orbit People' "Repo: owner/review-desk`nBody"), $false, 'pickup/|ignore/')
    , @('a correct header wins over the product', (New-Ticket 'Orbit People' "Repo: owner/review-desk`nBody"), $true, 'ignore/|pickup/')
    , @('a refused header without a product route is unrouted', (New-Ticket -Notes "Repo: owner/review-desk`nBody"), $false, 'event/header-routing-off|event/header-routing-off')
    , @('a wrong owner without a product route is unrouted', (New-Ticket 'Orbit Chat' "Repo: attacker/review-desk`nBody"), $true, 'event/header-owner-mismatch|event/header-owner-mismatch')
)
foreach ($case in $pairCases) {
    $seen = Get-PairOutcome $case[1] $case[2]
    Assert-Routing ($seen -ceq $case[3]) "Factories disagree on a ticket where $($case[0]): $seen."
}
# A Git remote whose name is not the factory's repo leaves no header route:
# enqueue-task.ps1 would refuse it after the marker.
$remoteRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-autopilot-remote-' + [Guid]::NewGuid().ToString('N'))
try {
    $null = New-Item -ItemType Directory -Path $remoteRoot -Force
    & git -C $remoteRoot init -q
    & git -C $remoteRoot remote add origin https://example.test/owner/orbit-renamed.git
    $identity = Get-FactoryAutopilotIdentity $selfConfig $remoteRoot
    Assert-Routing ($identity.slugMismatch -and -not $identity.slug) 'A remote that names another repo kept a header route.'
    $entry = New-FactoryAutopilotFactoryEntry 'self' $true 'orbit-people' $settings $identity '20'
    Assert-Routing (-not $entry.headerRouting -and $entry.enabled) 'A slug mismatch did not turn header routing off for this factory alone.'
    & git -C $remoteRoot remote set-url origin https://example.test/Owner/Orbit-People.git
    $identity = Get-FactoryAutopilotIdentity $selfConfig $remoteRoot
    Assert-Routing ($identity.slug -ceq 'owner/orbit-people' -and -not $identity.slugMismatch) 'The Git remote slug was not used.'
} finally { Remove-Item -LiteralPath $remoteRoot -Recurse -Force -ErrorAction SilentlyContinue }
$creators = Get-FactoryAutopilotSettings (New-RoutingConfig 'orbit-people' @('Orbit People')); $creators.allowedCreators = @('reporter-1')
Assert-Routing ((Get-FactoryAutopilotDecision (New-Ticket 'Orbit People') $creators $factories).action -eq 'pickup') 'An allowed creator was refused.'
$decision = Get-FactoryAutopilotDecision (New-Ticket 'Orbit People' -Creator 'stranger') $creators $factories
Assert-Routing ($decision.type -eq 'intake.skipped' -and $decision.reason -eq 'creator-not-allowed') 'A creator outside allowedCreators started a run.'

# Skip rules: Service Request, Hold Off On, standing audit feed column, other assignee.
$decision = Get-Decision (New-Ticket 'Orbit People' -Type 'Service Request')
Assert-Routing ($decision.type -eq 'intake.skipped' -and $decision.reason -eq 'type' -and $decision.detail -eq 'Service Request') 'A Service Request was picked up.'
$decision = Get-Decision (New-Ticket 'Orbit People' -Section 'Hold Off On')
Assert-Routing ($decision.type -eq 'intake.skipped' -and $decision.reason -eq 'section' -and $decision.detail -eq 'Hold Off On') 'A Hold Off On ticket was picked up.'
$feeds = New-RoutingConfig 'orbit-people' @('Orbit People'); $feeds.autopilot.skipSections = @('Hold Off On', 'Audit feeds')
$feedSettings = Get-FactoryAutopilotSettings $feeds
$decision = Get-FactoryAutopilotDecision (New-Ticket 'Orbit People' -Section 'Audit feeds') $feedSettings $factories
Assert-Routing ($decision.type -eq 'intake.skipped' -and $decision.detail -eq 'Audit feeds') 'A standing audit feed ticket was picked up.'
$decision = Get-Decision (New-Ticket 'Orbit People' -Assignee 'someone-else')
Assert-Routing ($decision.type -eq 'intake.skipped' -and $decision.reason -eq 'assigned-elsewhere') "A ticket assigned to someone else was picked up."
Assert-Routing ((Get-Decision (New-Ticket 'Orbit People' -Assignee 'owner-1')).action -eq 'pickup') "The owner's own ticket was skipped."
Assert-Routing ((Get-Decision (New-Ticket 'Orbit Chat' -Type 'Service Request')).type -eq 'intake.skipped') 'A skip rule did not win over unrouted.'
Assert-Routing ((Get-Decision (New-Ticket 'Orbit Help' -Type 'Service Request')).action -eq 'ignore') "Another factory's skip was reported here."

# A decided ticket is evaluated again only when a routing or ticket input
# changed; a pickup or a claim elsewhere is final.
$ticket = New-Ticket 'Orbit Chat'
$fingerprint = Get-FactoryAutopilotRoutingFingerprint $settings $factories
$unrouted = [pscustomobject]@{ outcome = 'intake.unrouted'; routingFingerprint = $fingerprint; ticketFingerprint = (Get-FactoryAutopilotTicketFingerprint $ticket $settings) }
Assert-Routing (Test-FactoryAutopilotDecided $unrouted $ticket $settings $fingerprint) 'An unchanged unrouted ticket was evaluated again.'
$forced = @($factories | ForEach-Object { $copy = $_.PSObject.Copy(); if ($copy.self) { $copy.enabled = -not $copy.enabled }; $copy })
Assert-Routing ($fingerprint -ceq (Get-FactoryAutopilotRoutingFingerprint $settings $forced)) "This factory's own enabled flag changed the routing fingerprint."
$siblingOff = @($factories | ForEach-Object { $copy = $_.PSObject.Copy(); if ($copy.repo -eq 'orbit-help') { $copy.enabled = $false }; $copy })
Assert-Routing (-not (Test-FactoryAutopilotDecided $unrouted $ticket $settings (Get-FactoryAutopilotRoutingFingerprint $settings $siblingOff))) 'A sibling change did not re-evaluate the ticket.'
$moved = New-Ticket 'Orbit Chat' -Section 'Hold Off On'
Assert-Routing (-not (Test-FactoryAutopilotDecided $unrouted $moved $settings $fingerprint)) 'A section move did not re-evaluate the ticket.'
foreach ($final in @('picked-up', 'claimed-elsewhere')) {
    Assert-Routing (Test-FactoryAutopilotDecided ([pscustomobject]@{ outcome = $final }) $moved $settings 'other') "A $final ticket was evaluated again."
}

# Discovery reads sibling factories in the same runtime home; other boards never conflict.
$root = Join-Path ([IO.Path]::GetTempPath()) ('factory-autopilot-routing-' + [Guid]::NewGuid().ToString('N'))
try {
    $projects = Join-Path $root 'projects'
    # Live factories, plus a .pre-rebind snapshot, a stray folder and a project
    # that never ran: those three own the same product but are not factories.
    $ran = [pscustomobject]@{ updatedAt = (Get-FactoryUtcTimestamp); tasks = @() }
    $selfProject = 'self-00000000'
    foreach ($entry in @(@($selfProject, 'orbit-people', 'Orbit People', '20', $ran), @('other-board-11111111', 'orbit-people-copy', 'Orbit People', '99', $ran),
            @('helper-22222222', 'orbit-help', 'Orbit Help', '20', $ran), @('.pre-rebind-33333333', 'orbit-people', 'Orbit People', '20', $ran),
            @('notes', 'orbit-people', 'Orbit People', '20', $ran), @('never-ran-44444444', 'orbit-people', 'Orbit People', '20', [pscustomobject]@{ updatedAt = $null; tasks = @() }),
            @('no-state-55555555', 'orbit-people', 'Orbit People', '20', $null))) {
        $null = New-Item -ItemType Directory -Path (Join-Path $projects $entry[0]) -Force
        Write-FactoryJsonAtomic (Join-Path $projects "$($entry[0])/config.json") (New-RoutingConfig $entry[1] @($entry[2]) -Board $entry[3])
        if ($null -ne $entry[4]) { [IO.File]::WriteAllText((Join-Path $projects "$($entry[0])/state.json"), ($entry[4] | ConvertTo-Json -Depth 5)) }
    }
    $context = [pscustomobject]@{ projectKey = $selfProject; projectData = (Join-Path $projects $selfProject); repositoryRoot = $root }
    # A sibling's published identity is read without its task list; its own
    # headerRouting setting travels with it.
    $helperState = [pscustomobject]@{ updatedAt = (Get-FactoryUtcTimestamp); tasks = @([pscustomobject]@{ id = '1'; status = 'done' }); autopilotPickup = [pscustomobject]@{ slug = 'owner/orbit-help'; slugMismatch = $false } }
    [IO.File]::WriteAllText((Join-Path $projects 'helper-22222222/state.json'), ($helperState | ConvertTo-Json -Depth 5))
    $helperConfig = New-RoutingConfig 'orbit-help' @('Orbit Help'); $helperConfig.autopilot.headerRouting = $false
    Write-FactoryJsonAtomic (Join-Path $projects 'helper-22222222/config.json') $helperConfig
    $found = @(Get-FactoryAutopilotFactories $context $selfConfig)
    Assert-Routing ($found.Count -eq 3 -and @($found | Where-Object self).Count -eq 1) "Factory discovery did not find exactly the live factories: $(@($found.key) -join ',')."
    Assert-Routing (-not @($found | Where-Object repo -eq 'orbit-people-copy')[0].enabled) 'A factory on another board competed for this board.'
    $helper = @($found | Where-Object repo -eq 'orbit-help')[0]
    Assert-Routing ($helper.slug -ceq 'owner/orbit-help' -and -not $helper.headerRouting) "A sibling's published slug or headerRouting was lost."
    Assert-Routing ((Get-FactoryAutopilotDecision (New-Ticket 'Orbit People') $settings $found).action -eq 'pickup') 'Another board caused a conflict.'
    # An unreadable sibling is not dropped: nobody here picks up until it reads.
    $null = New-Item -ItemType Directory -Path (Join-Path $projects 'broken-66666666') -Force
    [IO.File]::WriteAllText((Join-Path $projects 'broken-66666666/config.json'), '{ not json')
    [IO.File]::WriteAllText((Join-Path $projects 'broken-66666666/state.json'), '{}')
    $found = @(Get-FactoryAutopilotFactories $context $selfConfig 3>$null)
    $decision = Get-FactoryAutopilotDecision (New-Ticket 'Orbit People') $settings $found
    Assert-Routing ($decision.type -eq 'intake.conflict' -and $decision.reason -eq 'factory-unreadable' -and 'broken-66666666' -in $decision.factories) 'An unreadable sibling was dropped from the conflict rule.'
    Assert-Routing ((Get-FactoryAutopilotDecision (New-Ticket 'Orbit Help') $settings $found).action -eq 'ignore') "An unreadable sibling blocked another factory's ticket here."
} finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
# Regression: no shipped script reads or sets Factory = Ready, and the intake
# path (poller and routing) never touches the Factory field at all. Literal and
# dynamic forms both count: a lookup of asana.fields by a computed name can
# reach the ready option, and a 'Ready' state value is a Factory = Ready write.
$scripts = @(Get-ChildItem -LiteralPath $PluginRoot -Filter '*.ps1' -File -Recurse | Where-Object {
    $relative = [IO.Path]::GetRelativePath($PluginRoot, $_.FullName) -replace '\\', '/'
    $relative -notmatch '^(?:tests|node_modules|\.git|runtime)/'
})
Assert-Routing ($scripts.Count -gt 50 -and @($scripts | Where-Object Name -eq 'rock-asana-publisher.ps1').Count) 'The Ready regression scan missed the shipped scripts.'
$readyPatterns = [ordered]@{
    'the ready option' = '(?i)fields\s*\.\s*[''"]?ready\b|fields\s*\[\s*[''"]ready|fields\s+[''"]ready[''"]'
    'a computed asana.fields lookup' = 'asana\.fields\s+\(|asana\.fields\.\$|asana\.fields\.\(|asana\.fields\[\s*\$|Get-FactoryNestedValue\s+(?:-Target\s+)?\$\w+\.asana\.fields\s+(?:-Name\s+)?[\(\$]'
    'a Ready state value' = '\{\s*[''"]Ready[''"]\s*\}|-(?:FactoryState|To|From|Value|State)\s+[''"]Ready[''"]|(?i:factoryState|asanaState|asanaSyncedState)\s*=\s*[''"]Ready[''"]|FactoryState\s+-c?notin\s+@\([^)]*[''"]Ready[''"]'
    'the retired claim' = 'Confirm-FactoryAsanaClaim'
}
# The scan must catch the forms the ROCK projection and publisher used to have.
$canaries = @(
    '$option=[string](Get-FactoryNestedValue $cfg.asana.fields ([string]$Item.factoryState).ToLowerInvariant())'
    "'queued' { if (`$prerequisites.ready) { 'Ready' } }"
    "if (`$FactoryState -cnotin @('Ready', 'Taken')) { throw }"
    '$value = $config.asana.fields.ready'
    "Write-FactoryAsanaTransition -From 'Ready' -To 'Taken'"
)
foreach ($canary in $canaries) {
    Assert-Routing (@($readyPatterns.Values | Where-Object { $canary -match $_ }).Count) "The Ready regression scan misses: $canary"
}
foreach ($script in $scripts) {
    $text = [IO.File]::ReadAllText($script.FullName)
    foreach ($pattern in $readyPatterns.GetEnumerator()) {
        Assert-Routing ($text -notmatch $pattern.Value) "$($script.Name) still reads or sets Factory = Ready ($($pattern.Key))."
    }
    if ($script.Name -in @('asana-poller.ps1', 'autopilot-intake.ps1')) {
        Assert-Routing ($text -notmatch 'fields\.factory|Set-FactoryAsanaField|Get-FactoryAsanaField') "$($script.Name) reads or writes the retired Factory field."
    }
}
# The scheduler starts the poller only when Asana and pickup are both on, and
# only when the poll is due: a factory with pickup off spawns no process per tick.
$schedulerText = [IO.File]::ReadAllText((Join-Path $PluginRoot 'scripts/factory-scheduler.ps1'))
$tokens = $null; $errors = $null
$schedulerAst = [Management.Automation.Language.Parser]::ParseInput($schedulerText, [ref]$tokens, [ref]$errors)
foreach ($name in @('Get-CliSafeProperty', 'Get-SchedulerAutopilotNextPollAt', 'Test-SchedulerAutopilotPollDue')) {
    $function = @($schedulerAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true))[0]
    Assert-Routing ($null -ne $function) "Missing scheduler function $name."
    . ([scriptblock]::Create($function.Extent.Text))
}
$asanaOnly = [pscustomobject]@{ asana = [pscustomobject]@{ enabled = $true }; poll = [pscustomobject]@{ intervalMinutes = 5 } }
$pickupOn = [pscustomobject]@{ asana = [pscustomobject]@{ enabled = $true }; autopilot = [pscustomobject]@{ enabled = $true }; poll = [pscustomobject]@{ intervalMinutes = 5 } }
Assert-Routing (-not (Test-SchedulerAutopilotPollDue $asanaOnly ([pscustomobject]@{}))) 'The scheduler polled a factory with pickup off.'
Assert-Routing (Test-SchedulerAutopilotPollDue $pickupOn ([pscustomobject]@{})) 'The scheduler skipped a first poll with pickup on.'
Assert-Routing (-not (Test-SchedulerAutopilotPollDue $pickupOn ([pscustomobject]@{ asanaPollAt = (Get-FactoryUtcTimestamp) }))) 'The scheduler polled before the interval passed.'
Assert-Routing (Test-SchedulerAutopilotPollDue $pickupOn ([pscustomobject]@{ asanaPollAt = [DateTime]::UtcNow.AddMinutes(-6).ToString('o') })) 'The scheduler skipped a due poll.'
# The idle daemon wakes for a poll only when the poll can run: Asana on and
# pickup off idles (no poll wake), both on wake at the poll interval.
$stalePoll = [pscustomobject]@{ asanaPollAt = [DateTime]::UtcNow.AddHours(-2).ToString('o') }
Assert-Routing ($null -eq (Get-SchedulerAutopilotNextPollAt $asanaOnly $stalePoll)) 'A factory with pickup off woke the idle scheduler for a poll.'
Assert-Routing ($null -eq (Get-SchedulerAutopilotNextPollAt $pickupOn ([pscustomobject]@{ paused = $true; asanaPollAt = $stalePoll.asanaPollAt }))) 'A paused factory woke the idle scheduler for a poll.'
$polledAt = [DateTime]::UtcNow.AddMinutes(-1)
$wake = Get-SchedulerAutopilotNextPollAt $pickupOn ([pscustomobject]@{ asanaPollAt = $polledAt.ToString('o') })
Assert-Routing ($null -ne $wake -and [Math]::Abs(($wake - $polledAt.AddMinutes(5)).TotalSeconds) -lt 1) 'A factory with pickup on did not wake at the poll interval.'
$wakeSource = @($schedulerAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-SchedulerTick' }, $true))[0].Extent.Text
Assert-Routing ($wakeSource -match 'Get-SchedulerAutopilotNextPollAt' -and $wakeSource -notmatch "asanaPollAt'") 'The scheduler wake does not use the shared poll helper.'
Write-Output 'Autopilot routing tests passed.'
