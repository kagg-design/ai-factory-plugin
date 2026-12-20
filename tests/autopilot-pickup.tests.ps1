#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/asana-common.ps1')
. (Join-Path $PluginRoot 'scripts/autopilot-intake.ps1')

function Assert-Pickup { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }

# A synthetic board: no request leaves the process. Every request is recorded
# so the test can prove the retired Factory field is never filtered, read or set.
$global:PickupRequests = [Collections.Generic.List[object]]::new()
$global:PickupTickets = @{}; $global:PickupStories = @{}; $global:PickupRace = @{}
function Invoke-RestMethod {
    param($Uri, $Method, $Headers, $Body, $ContentType, $ErrorAction)
    $global:PickupRequests.Add([pscustomobject]@{ method = [string]$Method; uri = [string]$Uri; body = [string]$Body })
    $route = ([Uri]$Uri).AbsolutePath.Substring('/api/1.0'.Length)
    if ($Method -eq 'GET' -and $route -like '/workspaces/*/tasks/search') { return [pscustomobject]@{ data = @($global:PickupTickets.Values); next_page = $null } }
    if ($route -match '^/tasks/(\d+)/stories$') {
        $gid = $Matches[1]
        if (-not $global:PickupStories.ContainsKey($gid)) { $global:PickupStories[$gid] = @() }
        if ($Method -eq 'POST') {
            # A racing factory's marker lands first, with an earlier timestamp.
            if ($global:PickupRace.ContainsKey($gid)) {
                $global:PickupStories[$gid] = @($global:PickupStories[$gid]) + @([pscustomobject]@{ gid = "race-$gid"; resource_subtype = 'comment_added'
                    created_at = [DateTime]::UtcNow.AddSeconds(-1).ToString('o'); text = $global:PickupRace[$gid] })
            }
            $story = [pscustomobject]@{ gid = "story-$($global:PickupRequests.Count)"; resource_subtype = 'comment_added'; created_at = Get-FactoryUtcTimestamp
                created_by = [pscustomobject]@{ gid = 'owner-1' }; text = ($Body | ConvertFrom-Json -DateKind String).data.text }
            $global:PickupStories[$gid] = @($global:PickupStories[$gid]) + @($story)
            return [pscustomobject]@{ data = $story }
        }
        return [pscustomobject]@{ data = @($global:PickupStories[$gid]); next_page = $null }
    }
    if ($Method -eq 'GET' -and $route -match '^/tasks/(\d+)$') { return [pscustomobject]@{ data = $global:PickupTickets[$Matches[1]] } }
    throw "Unexpected fixture request $Method $route. No network allowed."
}
function New-PickupTicket { param([string]$Gid, [string]$Product = 'Orbit People', [string]$Notes = 'The leave balance is wrong.')
    $now = Get-FactoryUtcTimestamp
    $ticket = [pscustomobject]@{ gid = $Gid; name = "Ticket $Gid"; notes = $Notes; completed = $false; created_at = $now; modified_at = $now
        created_by = [pscustomobject]@{ gid = 'reporter-1' }
        permalink_url = "https://app.asana.com/0/20/$Gid"; assignee = $null
        memberships = @([pscustomobject]@{ project = [pscustomobject]@{ gid = '20' }; section = [pscustomobject]@{ gid = 'triage'; name = 'Triage' } })
        custom_fields = @(
            [pscustomobject]@{ gid = 'product-field'; name = 'Product'; enum_value = [pscustomobject]@{ name = $Product } }
            [pscustomobject]@{ gid = 'type-field'; name = 'Type'; enum_value = [pscustomobject]@{ name = 'Bug' } }
            # The retired field still exists on the board. Pickup must not depend on it.
            [pscustomobject]@{ gid = 'factory-field'; name = 'Factory'; enum_value = [pscustomobject]@{ gid = 'ready-option'; name = 'Ready' } }
        ) }
    $global:PickupTickets[$Gid] = $ticket
    return $ticket
}
function Get-PickupEvents { param([string]$Gid) @(Read-FactoryEvents -ProjectData ([string]$context.projectData) -TaskId $Gid | Where-Object { [string]$_.type -like 'intake.*' }) }
function Get-PickupMarkers { param([string]$Gid) @(@($global:PickupStories[$Gid]) | Where-Object { $null -ne $_ -and [string]$_.text -like 'PICKED UP (factory):*' }) }

$root = Join-Path ([IO.Path]::GetTempPath()) ('factory-autopilot-pickup-' + [Guid]::NewGuid().ToString('N'))
$saved = @{ home = $env:CLAUDE_FACTORY_HOME; token = $env:FACTORY_ASANA_TOKEN }
$env:CLAUDE_FACTORY_HOME = Join-Path $root 'runtime'
$env:FACTORY_ASANA_TOKEN = 'synthetic-autopilot-secret-do-not-print'
try {
    $repository = Join-Path $root 'orbit-people'
    $null = New-Item -ItemType Directory -Path $repository -Force
    & git -C $repository init -q
    & git -C $repository remote add origin https://example.test/owner/orbit-people.git
    & git -C $repository -c user.name=Fixture -c user.email=fixture@example.test -c commit.gpgsign=false commit -q --allow-empty -m base
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize | ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.repo = 'orbit-people'; $config.nativeScheduler.enabled = $false
    $config.asana.enabled = $true; $config.asana.workspace = '10'; $config.asana.project = '20'; $config.asana.operatorGid = 'owner-1'
    $config.asana.fields.factory = 'factory-field'; $config.asana.fields.ready = 'ready-option'
    $config.autopilot.enabled = $true; $config.autopilot.products = @('Orbit People'); $config.autopilot.productField = 'Product'
    Write-FactoryJsonAtomic $context.configPath $config
    $settings = Get-FactoryAutopilotSettings $config
    $factories = @(Get-FactoryAutopilotFactories $context $config)
    $ledger = Read-FactoryAutopilotLedger $context

    # A routed ticket: one marker, one queued task, one event, ledger done.
    $null = New-PickupTicket '7001'
    Assert-Pickup (Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7001' 'orbit-people') 'A routed ticket was not picked up.'
    $task = Get-FactoryTask (Read-FactoryJson $context.statePath) '7001'
    Assert-Pickup ($task.status -eq 'queued' -and $task.startMode -eq 'auto' -and -not $task.asanaMode -and $task.sourceNotes[0] -match 'product Orbit People') 'The picked-up ticket was not queued as a native automatic task.'
    Assert-Pickup ([bool]$task.repoForce) 'A product route did not force the repository check.'
    $markers = @(Get-PickupMarkers '7001')
    $selfId = Get-FactoryAutopilotFactoryId ([string]$context.projectKey)
    Assert-Pickup ($markers.Count -eq 1 -and $markers[0].text -ceq "PICKED UP (factory): repo orbit-people, factory $selfId, routed by product Orbit People. The orbit-people factory has claimed this ticket; no manual add is needed.") 'The board marker was not written once.'
    Assert-Pickup ($markers[0].text -notmatch '[A-Za-z]:\\|synthetic-autopilot-secret|/Users/|AppData') 'The board marker exposed a local path or a secret.'
    Assert-Pickup ((Get-FactoryAsanaCommentActor $markers[0].text) -eq 'factory') 'The marker was read as an operator comment.'
    $events = @(Get-PickupEvents '7001')
    Assert-Pickup ($events.Count -eq 1 -and $events[0].type -eq 'intake.picked-up' -and $events[0].data.repo -eq 'orbit-people' -and $events[0].data.route -eq 'product' -and $events[0].actor -eq 'factory') 'The pickup event was not written once.'
    Assert-Pickup ((Get-FactoryAutopilotEntry (Read-FactoryAutopilotLedger $context) '7001').outcome -eq 'picked-up') 'The ledger did not record the pickup.'

    # A retry repeats no board or event-log write.
    $null = Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7001' 'orbit-people'
    Assert-Pickup (@(Get-PickupMarkers '7001').Count -eq 1 -and @(Get-PickupEvents '7001').Count -eq 1) 'A retry wrote a second marker or event.'

    # Restart after a crash that lost the ledger: the marker and the event ID
    # already on record prevent a second marker and a second event.
    Remove-Item -LiteralPath (Get-FactoryAutopilotLedgerPath $context) -Force
    $ledger = Read-FactoryAutopilotLedger $context
    Assert-Pickup (Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7001' 'orbit-people') 'A restart could not finish the pickup.'
    Assert-Pickup (@(Get-PickupMarkers '7001').Count -eq 1 -and @(Get-PickupEvents '7001').Count -eq 1) 'A restart wrote a second marker or event.'
    Assert-Pickup (@((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq '7001').Count -eq 1) 'A restart queued the ticket twice.'

    # A crash after the marker but before the queue: the restart queues it without a new marker.
    $null = New-PickupTicket '7002'
    $global:PickupStories['7002'] = @([pscustomobject]@{ gid = 'earlier'; resource_subtype = 'comment_added'; created_at = Get-FactoryUtcTimestamp
        text = (Get-FactoryAutopilotMarkerText 'orbit-people' $selfId ([pscustomobject]@{ route = 'product'; product = 'Orbit People' })) })
    Assert-Pickup (Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7002' 'orbit-people') 'A marked ticket was not queued after a restart.'
    Assert-Pickup (@(Get-PickupMarkers '7002').Count -eq 1 -and @(Get-PickupEvents '7002').Count -eq 1 -and @((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq '7002').Count -eq 1) 'Recovery repeated the marker or lost the queue entry.'

    # Trust lever: pickupStartMode=interactive starts the picked-up ticket with the plan stop.
    $null = New-PickupTicket '7004'
    $interactive = $settings | ConvertTo-Json -Depth 5 | ConvertFrom-Json -DateKind String; $interactive.pickupStartMode = 'interactive'
    Assert-Pickup (Invoke-FactoryAutopilotPickup $context $config $interactive $factories $ledger '7004' 'orbit-people') 'An interactive pickup failed.'
    Assert-Pickup ((Get-FactoryTask (Read-FactoryJson $context.statePath) '7004').startMode -eq 'interactive') 'pickupStartMode=interactive did not add the plan stop.'

    # Another factory's marker: no pickup here, one visible conflict.
    $null = New-PickupTicket '7003'
    $global:PickupStories['7003'] = @([pscustomobject]@{ gid = 'foreign'; resource_subtype = 'comment_added'; created_at = Get-FactoryUtcTimestamp
        text = 'PICKED UP (factory): repo orbit-help, factory 0123abcd, routed by product Orbit Help. The orbit-help factory has claimed this ticket; no manual add is needed.' })
    Assert-Pickup (-not (Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7003' 'orbit-people')) "A ticket marked by another factory was picked up."
    $null = Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7003' 'orbit-people'
    $events = @(Get-PickupEvents '7003')
    Assert-Pickup ($events.Count -eq 1 -and $events[0].type -eq 'intake.conflict' -and $events[0].data.reason -eq 'picked-up-elsewhere' -and @(Get-PickupMarkers '7003').Count -eq 1) 'A foreign marker did not produce exactly one conflict event.'
    Assert-Pickup (-not @((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq '7003').Count) 'A conflicting ticket was queued.'
    # A second factory on the same repo (another runtime home) marked it first:
    # its marker is not taken for this factory's own.
    $null = New-PickupTicket '7005'
    $twinMarker = "PICKED UP (factory): repo orbit-people, factory ffffffff, routed by product Orbit People. The orbit-people factory has claimed this ticket; no manual add is needed."
    $global:PickupStories['7005'] = @([pscustomobject]@{ gid = 'twin'; resource_subtype = 'comment_added'; created_at = Get-FactoryUtcTimestamp; text = $twinMarker })
    Assert-Pickup (-not (Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7005' 'orbit-people')) "A same-repo factory's marker was taken for this factory's own."
    Assert-Pickup ((@(Get-PickupEvents '7005') | ForEach-Object { "$($_.type)/$($_.data.reason)/$($_.data.detail)" }) -join ',' -ceq 'intake.conflict/picked-up-elsewhere/factory ffffffff') 'The same-repo marker did not produce one conflict.'
    # Two factories race on one ticket: both post, the earliest marker wins and
    # the loser records a conflict and does not queue it.
    $null = New-PickupTicket '7006'
    $global:PickupRace['7006'] = $twinMarker
    Assert-Pickup (-not (Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7006' 'orbit-people')) 'The factory that lost the race queued the ticket.'
    $events = @(Get-PickupEvents '7006')
    Assert-Pickup (@(Get-PickupMarkers '7006').Count -eq 2 -and $events.Count -eq 1 -and $events[0].data.reason -eq 'lost-race' -and (Get-FactoryAutopilotEntry $ledger '7006').outcome -eq 'claimed-elsewhere') 'A lost race did not record one conflict.'
    Assert-Pickup (-not @((Read-FactoryJson $context.statePath).tasks | Where-Object { $_.id -in @('7005', '7006') }).Count) 'A ticket claimed by the other factory was queued.'
    $null = Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7006' 'orbit-people'
    Assert-Pickup (@(Get-PickupMarkers '7006').Count -eq 2 -and @(Get-PickupEvents '7006').Count -eq 1) 'A retry after a lost race wrote again.'

    # A ticket that can never be queued is refused before any marker, once.
    $null = New-PickupTicket '7007'; $global:PickupTickets['7007'].name = 'x' * 600
    Assert-Pickup (-not (Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7007' 'orbit-people')) 'An unqueueable ticket was picked up.'
    $null = Invoke-FactoryAutopilotPickup $context $config $settings $factories $ledger '7007' 'orbit-people'
    Assert-Pickup ((@(Get-PickupEvents '7007') | ForEach-Object { "$($_.type)/$($_.data.reason)" }) -join ',' -ceq 'intake.failed/title-too-long' -and -not @(Get-PickupMarkers '7007').Count) 'An unqueueable ticket was claimed or reported twice.'
    Assert-Pickup ((Get-FactoryAutopilotEntry $ledger '7007').outcome -eq 'failed') 'The refusal was not terminal.'
    foreach ($message in @('Normalized intake title may contain at most 500 characters.', 'Normalized intake brief may contain at most 50000 characters.')) {
        Assert-Pickup ((Get-FactoryAutopilotEnqueueFailureCode $message) -match 'too-long') "Enqueue refusal '$message' was treated as transient."
    }
    # A transient enqueue failure is retried, a bounded number of times.
    $null = New-PickupTicket '7008'
    $broken = $context | ConvertTo-Json -Depth 5 | ConvertFrom-Json -DateKind String; $broken.sessionsPath = Join-Path $context.configPath 'not-a-directory'
    foreach ($attempt in 1..($script:FactoryAutopilotEnqueueRetries - 1)) {
        $thrown = $false; try { $null = Invoke-FactoryAutopilotPickup $broken $config $settings $factories $ledger '7008' 'orbit-people' } catch { $thrown = $true }
        Assert-Pickup ($thrown -and -not @(Get-PickupEvents '7008').Count) "Transient enqueue failure $attempt was not retried."
    }
    Assert-Pickup (-not (Invoke-FactoryAutopilotPickup $broken $config $settings $factories $ledger '7008' 'orbit-people')) 'The retry bound did not stop the pickup.'
    Assert-Pickup ((@(Get-PickupEvents '7008') | ForEach-Object { "$($_.type)/$($_.data.reason)" }) -join ',' -ceq 'intake.failed/enqueue-retries-exhausted' -and @(Get-PickupMarkers '7008').Count -eq 1) 'Exhausted retries were not one terminal failure.'
    # Status and doctor show failed pickups by ticket id, the claimed ones apart.
    $failures = Get-FactoryAutopilotFailures -ProjectData ([string]$context.projectData) -State (Read-FactoryJson $context.statePath)
    Assert-Pickup ($failures.count -eq 2 -and $failures.claimed -eq 1 -and (@($failures.latestTicketIds | Sort-Object) -join ',') -ceq '7007,7008') "Failed pickups were not counted: $($failures | ConvertTo-Json -Compress)"
    $notice = Get-FactoryAutopilotFailureNotice $failures
    Assert-Pickup ($notice -match '^Autopilot pickup failed for 2 ticket\(s\), 1 claimed on the board with nothing queued \(latest: 700[78], 700[78]\)' -and $notice -notmatch 'x{20}') "The failed pickup notice is wrong or carries ticket text: $notice"
    Assert-Pickup (-not (Get-FactoryAutopilotFailureNotice (Get-FactoryAutopilotFailures -ProjectData ([string]$context.projectData) -State ([pscustomobject]@{ tasks = @([pscustomobject]@{ id = '7007' }, [pscustomobject]@{ id = '7008' }) })))) 'A failed ticket added by hand still showed as failed.'
    # A header route whose repo is not this factory's is refused before any marker.
    $mismatch = [pscustomobject]@{ name = 'Ticket'; notes = "Repo: owner/orbit-renamed`nBody" }
    Assert-Pickup ((Get-FactoryAutopilotEnqueueRefusal $mismatch ([pscustomobject]@{ route = 'header' }) 'orbit-people') -ceq 'repo-mismatch') 'A header route for another repo was not refused before the marker.'
    Assert-Pickup (-not (Get-FactoryAutopilotEnqueueRefusal $mismatch ([pscustomobject]@{ route = 'product' }) 'orbit-people')) 'A forced product route was refused for its header.'

    # A picked-up ticket follows the published auto-GO contract: off by default,
    # and when enabled only a low-risk review qualifies, never a MY CALL review.
    $base = (& git -C $repository rev-parse HEAD).Trim()
    $picked = Get-FactoryTask (Read-FactoryJson $context.statePath) '7001'
    Set-FactoryProperty $picked 'commit' ('a' * 40); Set-FactoryProperty $picked 'worktree' $repository; Set-FactoryProperty $picked 'status' 'awaiting-review'
    Set-FactoryProperty $picked 'workerResult' ([pscustomobject]@{ commit = ('a' * 40); tests = @([pscustomobject]@{ status = 'passed' }) })
    function Set-PickupReview { param([bool]$Required)
        $humanCall = if ($Required) { [pscustomobject]@{ required = $true; reason = 'Changes access control.'; categories = @('security'); policyVersion = (Get-FactoryMyCallPolicy).version
                plan = 'Publish after approval.'; risks = @('Access regression.'); rollback = 'Revert the commit.' } }
            else { [pscustomobject]@{ required = $false; reason = ''; categories = @(); plan = ''; risks = @(); rollback = ''; policyVersion = (Get-FactoryMyCallPolicy).version } }
        Set-FactoryProperty $picked 'review' ([pscustomobject]@{ verdict = 'approved'; commit = ('a' * 40); mode = 'ai'; baseCommit = $base; humanCall = $humanCall })
    }
    Set-PickupReview $false
    Assert-Pickup (-not (Test-FactoryAutoGoEligible -Config $config -Task $picked)) 'A picked-up ticket was auto-GO eligible with the default (off).'
    $autoGo = $config | ConvertTo-Json -Depth 30 | ConvertFrom-Json -DateKind String; $autoGo.orchestrator.autoGoApprovedReviews = $true
    Assert-Pickup (Test-FactoryAutoGoEligible -Config $autoGo -Task $picked) 'A low-risk picked-up ticket was not auto-GO eligible when enabled.'
    $event = @(Get-FactoryOperatorActionEvents -State ([pscustomobject]@{ tasks = @($picked) }) -Config $autoGo | Where-Object taskId -eq '7001')[0]
    Assert-Pickup ($event.kind -eq 'auto-go') 'A low-risk picked-up ticket did not reach the auto-GO edge.'
    Set-PickupReview $true
    Assert-Pickup (-not (Test-FactoryAutoGoEligible -Config $autoGo -Task $picked)) 'A MY CALL review of a picked-up ticket was auto-GO eligible.'
    $event = @(Get-FactoryOperatorActionEvents -State ([pscustomobject]@{ tasks = @($picked) }) -Config $autoGo | Where-Object taskId -eq '7001')[0]
    Assert-Pickup ($event.kind -eq 'my-call') 'A MY CALL review of a picked-up ticket left the GO/approval flow.'

    # A full poll: sibling factories own Orbit Help, and two of them both claim Orbit Logs.
    foreach ($sibling in @(@('orbit-help', 'Orbit Help'), @('logger-one', 'Orbit Logs'), @('logger-two', 'Orbit Logs'))) {
        $directory = Join-Path (Split-Path -Parent ([string]$context.projectData)) "$($sibling[0])-0000abcd"
        $null = New-Item -ItemType Directory -Path $directory -Force
        Write-FactoryJsonAtomic (Join-Path $directory 'config.json') ([pscustomobject]@{ repo = $sibling[0]
            asana = [pscustomobject]@{ enabled = $true; project = '20' }; autopilot = [pscustomobject]@{ enabled = $true; products = @($sibling[1]) } })
        [IO.File]::WriteAllText((Join-Path $directory 'state.json'), (@{ updatedAt = (Get-FactoryUtcTimestamp); tasks = @() } | ConvertTo-Json))
    }
    $config.poll.maxParallelWorkers = 20
    Write-FactoryJsonAtomic $context.configPath $config
    $poller = Join-Path $PluginRoot 'scripts/asana-poller.ps1'
    $global:PickupTickets.Clear()
    # A dry run on a fresh factory evaluates every open ticket, labels those
    # before the cutoff and writes nothing: no POST, ledger, event or state.
    $null = New-PickupTicket '8000'
    $ledgerBefore = [IO.File]::ReadAllText((Get-FactoryAutopilotLedgerPath $context)); $stateBefore = [IO.File]::ReadAllText($context.statePath)
    $global:PickupRequests.Clear()
    $output = @(& $poller -Repository $repository -DryRun) -join "`n"
    Assert-Pickup ($output -match 'Not picked up: 8000 \| before the cutoff, created before pickup was enabled') "A fresh dry run did not label the older ticket: $output"
    Assert-Pickup ($global:PickupRequests[0].uri -notmatch 'created_at\.after' -and -not @($global:PickupRequests | Where-Object method -ne 'GET').Count) 'A dry run did not list every open ticket or wrote to the board.'
    Assert-Pickup ([IO.File]::ReadAllText((Get-FactoryAutopilotLedgerPath $context)) -ceq $ledgerBefore -and [IO.File]::ReadAllText($context.statePath) -ceq $stateBefore -and -not @(Get-PickupEvents '8000').Count) 'A dry run wrote the ledger, the state or an event.'
    # The first poll opens the pickup period: a ticket created before it stays manual.
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    $period = (Read-FactoryJson $context.statePath).autopilotPickup
    Assert-Pickup ($output -notmatch 'Picked up' -and -not @(Get-PickupEvents '8000').Count -and $period.enabledAt -and $period.firstEnabledAt -and -not $period.disabledAt) 'The first poll did not open the period or took an older ticket.'
    Assert-Pickup ($period.slug -ceq 'owner/orbit-people' -and $period.slugMismatch -eq $false) 'The poll did not publish the slug siblings route headers by.'
    # A failed pickup the operator closes on the board stops counting and keeps
    # its outcome; an open one stays counted. Neither is evaluated again.
    (New-PickupTicket '7007').completed = $true
    $null = New-PickupTicket '7008'
    $global:PickupRequests.Clear()
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    $closedLedger = Read-FactoryAutopilotLedger $context
    $failures = Get-FactoryAutopilotFailures -ProjectData ([string]$context.projectData) -State (Read-FactoryJson $context.statePath)
    Assert-Pickup ($failures.count -eq 1 -and $failures.claimed -eq 1 -and (@($failures.latestTicketIds) -join ',') -ceq '7008') "A closed failed ticket still counted, or an open one stopped counting: $($failures | ConvertTo-Json -Compress)"
    Assert-Pickup ((Get-FactoryAutopilotEntry $closedLedger '7007').outcome -eq 'failed' -and [string](Get-FactoryAutopilotEntry $closedLedger '7007').closedAt -and
        -not [string](Get-FactoryNestedValue (Get-FactoryAutopilotEntry $closedLedger '7008') 'closedAt' '')) 'The closed failed ticket was not recorded as closed, or the open one was.'
    Assert-Pickup ($output -notmatch 'Picked up' -and -not @($global:PickupRequests | Where-Object method -ne 'GET').Count -and
        @(Get-PickupEvents '7007').Count -eq 1 -and @(Get-PickupEvents '7008').Count -eq 1) 'Closing a failed ticket wrote to the board or the event log, or re-picked it.'
    Assert-Pickup (-not @($global:PickupRequests | Where-Object uri -match '/tasks/7008\?').Count) 'An open failed ticket in the listing cost a request.'
    $global:PickupTickets['7008'].completed = $true
    $null = @(& $poller -Repository $repository -Force)
    Assert-Pickup ((Get-FactoryAutopilotFailures -ProjectData ([string]$context.projectData) -State (Read-FactoryJson $context.statePath)).count -eq 0) 'Closing every failed ticket did not clear the failure count.'
    $global:PickupRequests.Clear()
    $null = @(& $poller -Repository $repository -Force)
    Assert-Pickup (-not @($global:PickupRequests | Where-Object uri -match '/tasks/700[78]\?').Count) 'A failed ticket already closed was read again.'
    $global:PickupTickets.Clear()
    $null = New-PickupTicket '8001'
    (New-PickupTicket '8002').custom_fields[1].enum_value.name = 'Service Request'
    $null = New-PickupTicket '8003' 'Orbit Chat'
    $null = New-PickupTicket '8004' 'Orbit Help'
    (New-PickupTicket '8005').created_at = [DateTime]::UtcNow.AddDays(-3).ToString('o')
    (New-PickupTicket '8006').assignee = [pscustomobject]@{ gid = 'someone-else' }
    (New-PickupTicket '8007').memberships[0].section = [pscustomobject]@{ gid = 'hold'; name = 'Hold Off On' }
    $null = New-PickupTicket '8008' 'Orbit Logs'
    $null = New-PickupTicket '8009' 'Orbit Chat' "Repo: owner/orbit-people`nReview finding"
    $global:PickupRequests.Clear()
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -match 'Picked up: 8001' -and $output -match 'Picked up: 8009' -and @([regex]::Matches($output, 'Picked up:')).Count -eq 2) "The poll did not pick up exactly the routed tickets: $output"
    $expected = @{ '8001' = 'intake.picked-up/'; '8002' = 'intake.skipped/type'; '8003' = 'intake.unrouted/unknown-product'; '8004' = ''; '8005' = ''
        '8006' = 'intake.skipped/assigned-elsewhere'; '8007' = 'intake.skipped/section'; '8008' = 'intake.conflict/several-factories'; '8009' = 'intake.picked-up/' }
    foreach ($gid in $expected.Keys) {
        $seen = @(Get-PickupEvents $gid | ForEach-Object { "$($_.type)/$($_.data.reason)" }) -join ','
        Assert-Pickup ($seen -ceq $expected[$gid]) "Ticket $gid produced '$seen' instead of '$($expected[$gid])'."
        $wantMarker = [int]($expected[$gid] -like 'intake.picked-up*')
        Assert-Pickup (@(Get-PickupMarkers $gid).Count -eq $wantMarker) "Ticket $gid has the wrong number of board markers."
    }
    Assert-Pickup ((@(Get-PickupEvents '8009')[0]).data.route -eq 'header') 'The Repo: header did not route the review-desk ticket.'
    Assert-Pickup (-not [bool](Get-FactoryTask (Read-FactoryJson $context.statePath) '8009').repoForce) 'A header route to this factory forced the repository check.'
    Assert-Pickup ($global:PickupRequests[0].uri -match '/tasks/search\?projects\.any=20&completed=false&opt_fields=' -and $global:PickupRequests[0].uri -match 'created_at\.after=') 'The poll did not list the board by project from the cutoff.'
    # A second poll, as after a restart, repeats no marker, event or queue
    # entry, and decided tickets cost no further request until they change.
    $global:PickupRequests.Clear()
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -notmatch 'Picked up:' -and -not @($global:PickupRequests | Where-Object method -eq 'POST').Count) 'A repeated poll wrote to the board again.'
    Assert-Pickup (-not @($global:PickupRequests | Where-Object uri -match '/tasks/\d+').Count) 'A repeated poll evaluated decided tickets again.'
    foreach ($gid in $expected.Keys) { Assert-Pickup (@(Get-PickupEvents $gid).Count -eq [int][bool]$expected[$gid]) "A repeated poll wrote a second event for $gid." }
    # A ticket is evaluated again when its inputs change, even when modified_at
    # does not: a move out of Hold Off On keeps modified_at.
    $global:PickupTickets['8007'].memberships[0].section = [pscustomobject]@{ gid = 'triage'; name = 'Triage' }
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -match 'Picked up: 8007' -and (@(Get-PickupEvents '8007').type -join ',') -ceq 'intake.skipped,intake.picked-up') "A section move with unchanged modified_at was not evaluated again: $output"
    # A config change re-evaluates decided tickets: a product added here, and a
    # skip type removed, with no change to the tickets themselves.
    $config.autopilot.products = @('Orbit People', 'Orbit Chat'); $config.autopilot.skipTypes = @(); Write-FactoryJsonAtomic $context.configPath $config
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -match 'Picked up: 8003' -and (@(Get-PickupEvents '8003').type -join ',') -ceq 'intake.unrouted,intake.picked-up') "An added product did not re-evaluate an unrouted ticket: $output"
    Assert-Pickup ($output -match 'Picked up: 8002' -and (@(Get-PickupEvents '8002').type -join ',') -ceq 'intake.skipped,intake.picked-up') "A removed skip type did not re-evaluate a skipped ticket: $output"
    $config.autopilot.skipTypes = @('Service Request'); Write-FactoryJsonAtomic $context.configPath $config
    # A pair enabled by mistake conflicts; turning one off lets the other pick
    # it up. A picked-up or claimed ticket is never evaluated again.
    $twin = Join-Path (Split-Path -Parent ([string]$context.projectData)) 'people-twin-0000abcd'
    $null = New-Item -ItemType Directory -Path $twin -Force
    $twinConfig = [pscustomobject]@{ repo = 'people-twin'; asana = [pscustomobject]@{ enabled = $true; project = '20' }; autopilot = [pscustomobject]@{ enabled = $true; products = @('Orbit People') } }
    Write-FactoryJsonAtomic (Join-Path $twin 'config.json') $twinConfig
    [IO.File]::WriteAllText((Join-Path $twin 'state.json'), (@{ updatedAt = (Get-FactoryUtcTimestamp); tasks = @() } | ConvertTo-Json))
    $null = New-PickupTicket '8015'
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -notmatch 'Picked up' -and (@(Get-PickupEvents '8015').data.reason -join ',') -ceq 'several-factories') "A pair of owners did not conflict: $output"
    $twinConfig.autopilot.enabled = $false; Write-FactoryJsonAtomic (Join-Path $twin 'config.json') $twinConfig
    $global:PickupRequests.Clear()
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -match 'Picked up: 8015' -and $output -notmatch 'Picked up: 800[1-9]' -and @(Get-PickupMarkers '8015').Count -eq 1) "Turning one owner off did not release the conflict: $output"
    Assert-Pickup (@($global:PickupRequests | Where-Object { $_.uri -match '/tasks/(\d+)' -and $Matches[1] -ne '8015' }).Count -eq 0) 'A config change re-evaluated a picked-up ticket.'
    Remove-Item -LiteralPath $twin -Recurse -Force
    # A ticket added by hand is never picked up, even after it leaves the state.
    $manualIntake = Join-Path $context.sessionsPath 'manual-8014.json'
    Write-FactoryJsonAtomic $manualIntake ([ordered]@{ version = 1; source = [ordered]@{ adapter = 'asana'; id = '8014'; url = 'https://app.asana.com/0/20/8014'; suppliedUrl = 'https://app.asana.com/0/20/8014' }
        startMode = 'auto'; title = 'Ticket 8014'; brief = 'Added by hand.'; acceptanceCriteria = @(); sourceNotes = @(); sourceError = $null })
    $null = & (Join-Path $PluginRoot 'scripts/enqueue-task.ps1') -Repository $repository -IntakePath $manualIntake -NoResume -Force
    $null = New-PickupTicket '8014'
    $null = @(& $poller -Repository $repository -Force)
    Assert-Pickup ((Get-FactoryAutopilotEntry (Read-FactoryAutopilotLedger $context) '8014').outcome -eq 'manual') 'A ticket added by hand had no manual ledger entry.'
    $lock = Enter-FactoryMutex -ProjectKey ([string]$context.projectKey)
    try { $removed = Read-FactoryJson $context.statePath; $removed.tasks = @($removed.tasks | Where-Object id -ne '8014'); Write-FactoryJsonAtomic $context.statePath $removed -RemovedTaskIds @('8014') } finally { Exit-FactoryMutex -Mutex $lock }
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -notmatch 'Picked up: 8014' -and -not @(Get-PickupMarkers '8014').Count -and -not @(Get-PickupEvents '8014').Count) 'A ticket removed after a manual add was picked up.'
    # A dry run lists the decision and writes nothing.
    $null = New-PickupTicket '8010'
    $global:PickupRequests.Clear()
    $output = @(& $poller -Repository $repository -DryRun) -join "`n"
    Assert-Pickup ($output -match 'Pickup: 8010' -and -not @($global:PickupRequests | Where-Object method -ne 'GET').Count -and -not @(Get-PickupEvents '8010').Count) 'A dry run wrote to the board or the event log.'
    # Tickets beyond the free worker slots are shown, not hidden.
    $config.poll.maxParallelWorkers = 1; Write-FactoryJsonAtomic $context.configPath $config
    $output = @(& $poller -Repository $repository -DryRun) -join "`n"
    Assert-Pickup ($output -match 'Pickup when a slot frees: 8010') "A dry run hid a ticket beyond capacity: $output"
    $config.poll.maxParallelWorkers = 20; Write-FactoryJsonAtomic $context.configPath $config

    # Regression: the Factory field is never part of a request, and nothing is PUT.
    Assert-Pickup (-not @($global:PickupRequests | Where-Object { $_.method -notin @('GET', 'POST') }).Count) 'Pickup changed an Asana task field.'
    Assert-Pickup (-not @($global:PickupRequests | Where-Object { ($_.uri + $_.body) -match 'factory-field|ready-option|custom_fields\.\d|custom_fields"' }).Count) 'Pickup read, filtered or set the retired Factory field.'
    Assert-Pickup (-not @($global:PickupRequests | Where-Object { $_.method -eq 'POST' -and $_.uri -notmatch '/stories$' }).Count) 'Pickup wrote anything but its marker.'

    # Pickup is off by default: with the shipped setting the poll touches nothing.
    $config.autopilot.enabled = $false; Write-FactoryJsonAtomic $context.configPath $config
    $global:PickupRequests.Clear()
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -match 'Autopilot intake disabled' -and $global:PickupRequests.Count -eq 0) 'A factory with pickup off polled the board.'
    # The scheduler ends the pickup period once it sees pickup off, with one write.
    Assert-Pickup (Close-FactoryAutopilotPeriod $context $config (Read-FactoryJson $context.statePath)) 'The pickup period was not ended when pickup went off.'
    Assert-Pickup (-not (Close-FactoryAutopilotPeriod $context $config (Read-FactoryJson $context.statePath))) 'Ending the pickup period wrote twice.'
    # A ticket created while pickup is off is listed by the dry run, never taken.
    $global:PickupTickets.Remove('8010'); $null = New-PickupTicket '8011'
    $output = @(& $poller -Repository $repository -DryRun) -join "`n"
    Assert-Pickup ($output -match 'Not picked up: 8011 \| before the cutoff, created while pickup was off; add it by hand' -and -not @($global:PickupRequests | Where-Object method -ne 'GET').Count -and -not @(Get-PickupEvents '8011').Count) "A dry run with pickup off did not label the ticket or wrote something: $output"
    Assert-Pickup (-not @((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq '8011').Count) 'A dry run queued a ticket.'
    # Re-enabling starts a new period: the backlog of the off time stays manual.
    $config.autopilot.enabled = $true; Write-FactoryJsonAtomic $context.configPath $config
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -notmatch 'Picked up' -and -not @(Get-PickupMarkers '8011').Count -and -not @(Get-PickupEvents '8011').Count) 'A re-enable took a ticket created while pickup was off.'
    $null = New-PickupTicket '8012'
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -match 'Picked up: 8012' -and $output -notmatch 'Picked up: 8011') 'A ticket created after the re-enable was not picked up.'
    # An invalid cutoff refuses pickup with one config line; the poll time still advances.
    $config.autopilot.createdAfter = '2026-12-20 09:00'; Write-FactoryJsonAtomic $context.configPath $config
    $polledBefore = [string](Read-FactoryJson $context.statePath).asanaPollAt
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -match 'Autopilot intake refused: autopilot\.createdAfter' -and [string](Read-FactoryJson $context.statePath).asanaPollAt -cne $polledBefore) "An invalid createdAfter did not refuse pickup cleanly: $output"
    # The retired Factory field as a routing field is refused the same way, and
    # the scheduler's period check does not throw on it.
    $config.autopilot.createdAfter = ''; $config.autopilot.productField = 'Factory'; Write-FactoryJsonAtomic $context.configPath $config
    Start-Sleep -Milliseconds 20
    $polledBefore = [string](Read-FactoryJson $context.statePath).asanaPollAt
    $global:PickupRequests.Clear()
    $output = @(& $poller -Repository $repository -Force) -join "`n"
    Assert-Pickup ($output -match 'Autopilot intake refused: .*retired Factory field' -and [string](Read-FactoryJson $context.statePath).asanaPollAt -cne $polledBefore -and $global:PickupRequests.Count -eq 0) "The retired Factory field did not refuse pickup cleanly: $output"
    Assert-Pickup (-not (Close-FactoryAutopilotPeriod $context $config (Read-FactoryJson $context.statePath))) 'The period check failed on the retired Factory field.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $saved.home; $env:FACTORY_ASANA_TOKEN = $saved.token
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output 'Autopilot pickup tests passed.'
