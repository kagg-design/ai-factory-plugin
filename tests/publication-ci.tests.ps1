#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/publication-ci.ps1')
. (Join-Path $PluginRoot 'scripts/attention-state.ps1')
$ciTestRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-ci-tests-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $ciTestRoot
$savedCiFactoryHome = $env:CLAUDE_FACTORY_HOME
$env:CLAUDE_FACTORY_HOME = Join-Path $ciTestRoot 'runtime'
$ciContext = [pscustomobject]@{ projectKey = ('ci-test-' + [Guid]::NewGuid().ToString('N')); projectData = $ciTestRoot; repositoryRoot = $ciTestRoot }
$script:CiAssertions = 0
$originalReader = $null
$originalNative = $null
function Assert-Ci { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }; $script:CiAssertions++
}
function New-CiRun { param([string]$Sha, [string]$Conclusion = '', [int]$Attempt = 1, [string]$Id = '10', [string]$Branch = 'develop')
    [pscustomobject]@{ id = $Id; name = 'CI'; head_sha = $Sha; head_branch = $Branch; event = 'push'
        run_attempt = $Attempt; status = $(if ($Conclusion) { 'completed' } else { 'in_progress' }); conclusion = $Conclusion }
}
function Save-CiFixture { param($Journal)
    $mutex = Enter-FactoryMutex -ProjectKey "$($ciContext.projectKey)-ci"
    try { Write-FactoryJsonAtomic -Path (Get-FactoryCiPath $ciContext) -Value $Journal }
    finally { Exit-FactoryMutex $mutex }
}
try {
    # An installation can advance Factory main without changing the tracking
    # ref. The source project must notify even when no worker is publishing.
    & {
        $source = [pscustomobject]@{ repositoryRoot = $ciTestRoot; pluginRoot = $ciTestRoot
            projectKey = 'source-' + [Guid]::NewGuid().ToString('N'); projectData = Join-Path $ciTestRoot 'source' }
        $config = [pscustomobject]@{ remote = 'upstream'; developmentBranch = 'main'; publication = [pscustomobject]@{ mode = 'direct' } }
        $state = [pscustomobject]@{ tasks = @(); active = $false; paused = $false }
        $counts = "5`t0"
        $expectedRef = 'refs/remotes/upstream/main'
        function Invoke-FactoryNativeProcess {
            param($Command, $Arguments, $TimeoutSeconds, $Environment)
            Assert-Ci ($Command -eq 'git' -and $Arguments[1] -eq $ciTestRoot -and
                $Environment.GIT_NO_LAZY_FETCH -eq '1' -and
                ($Arguments[2..($Arguments.Count-1)] -join ' ') -eq "rev-list --left-right --count refs/heads/main...$expectedRef --") 'Expected a local comparison against the exact Factory publication base.'
            [pscustomobject]@{ exitCode = 0; stdout = $counts }
        }
        $first = Sync-FactoryAttentionState $source $state $config
        $repeat = Sync-FactoryAttentionState $source $state $config
        $notices = @(Get-FactoryClaudeDeliverableEvents $repeat | Where-Object kind -eq 'factory-source-publication')
        Assert-Ci ($notices.Count -eq 1 -and $first.revision -eq $repeat.revision -and $repeat.events.Count -eq 1) 'Unpublished Factory main must raise one operator notice.'
        Assert-Ci ($notices[0].humanDecision -and $notices[0].aiActionable -and $notices[0].includeInDefaultWait -and
            $notices[0].reason.Contains('git push upstream refs/heads/main:refs/heads/main') -and
            $notices[0].command -notmatch 'push') 'The source notice must give the operator the exact non-force push without instructing the agent to push.'
        foreach ($counts in @("0`t0", "0`t3")) {
            $clear = Sync-FactoryAttentionState $source $state $config
            Assert-Ci (-not $clear.activeKeys.Count -and -not $clear.events[0].includeInDefaultWait) 'A stale push notice survived recovery.'
        }
        $counts = "2`t1"
        $split = Sync-FactoryAttentionState $source $state $config
        $notice = @(Get-FactoryClaudeDeliverableEvents $split)
        Assert-Ci ($notice.Count -eq 1 -and $notice[0].reason -match 'diverged' -and $notice[0].reason -notmatch 'git push') 'Divergent history suggested a push.'
        $config.publication.mode = 'pr-only'
        Assert-Ci (-not (Get-FactorySourcePublicationIssue $source $config)) 'Team-owned PR delivery suggested a direct push.'
        $config.publication.mode = 'direct'
        $expectedRef = 'a' * 40
        Assert-Ci ((Get-FactorySourcePublicationIssue $source $config $expectedRef).status -eq 'diverged') 'Publication ignored the fetched base.'
        $counts = 'unreadable'
        Assert-Ci ((Get-FactorySourcePublicationIssue $source $config $expectedRef).status -eq 'unknown') 'Publication failed open on unknown ancestry.'
        $counts = "5`t0"
        $source.pluginRoot = Join-Path $ciTestRoot 'unrelated-plugin'
        Assert-Ci (-not (Get-FactorySourcePublicationIssue $source $config $expectedRef)) 'An ordinary application received a Factory source alert.'
    }
    & {
        $source = [pscustomobject]@{ repositoryRoot = $ciTestRoot; pluginRoot = $ciTestRoot
            projectKey = 'checkout-' + [Guid]::NewGuid().ToString('N'); projectData = Join-Path $ciTestRoot 'checkout' }
        $config = [pscustomobject]@{ remote = 'origin'; developmentBranch = 'main'; publication = [pscustomobject]@{ mode = 'direct' } }
        $base = 'a' * 40
        $published = 'b' * 40
        $git = @{ head = $base; branch = 'main'; dirty = ''; ancestor = $true; failMerge = $false; merges = @() }
        function Invoke-FactoryNativeProcess {
            param($Command, $Arguments, $TimeoutSeconds, $Environment)
            $code = 0
            $output = switch ($Arguments[2]) {
                'rev-parse' { $git.head }
                'branch' { $git.branch }
                'status' { $git.dirty }
                'merge-base' {
                    if ($Arguments[4] -eq $published) { $code = [int]($git.head -ne $published) }
                    else { $code = [int](-not $git.ancestor) }
                }
                'merge' {
                    $git.merges += ,$Arguments
                    if ($git.failMerge) { $code = 1 } else { $git.head = $Arguments[-1] }
                }
                'rev-list' { if ($git.head -eq $published) { "0`t0" } else { "0`t2" } }
                default { throw "Unexpected Git operation: $Arguments" }
            }
            [pscustomobject]@{ exitCode = $code; stdout = [string]$output }
        }
        foreach ($branch in @('topic', '')) {
            $git.branch = $branch
            $pending = Sync-FactorySourceCheckout $source $config $published
            Assert-Ci ($pending.status -eq 'pending' -and -not $git.merges.Count) 'A different or detached HEAD was updated.'
        }
        $git.branch = 'main'
        $git.dirty = ' M factory.ps1'
        $pending = Sync-FactorySourceCheckout $source $config $published
        Assert-Ci ($pending.status -eq 'pending' -and -not $git.merges.Count) 'A tracked local edit did not prevent the fast-forward.'
        $git.dirty = ''
        $git.ancestor = $false
        $pending = Sync-FactorySourceCheckout $source $config $published
        Assert-Ci ($pending.status -eq 'pending' -and -not $git.merges.Count) 'A concurrent local commit was overwritten.'
        $git.ancestor = $true
        $git.failMerge = $true
        $pending = Sync-FactorySourceCheckout $source $config $published
        Assert-Ci ($pending.status -eq 'pending' -and $git.merges.Count -eq 1) 'A failed fast-forward lost its manual recovery.'
        $audit = [pscustomobject]@{ status = 'published'; publishedAt = Get-FactoryUtcTimestamp; mergeCommit = $published; sourceCheckout = $pending }
        $state = [pscustomobject]@{ tasks = @([pscustomobject]@{ id = 'source'; status = 'done'; integration = $audit }); active = $false; paused = $false }
        $first = Sync-FactoryAttentionState $source $state $config
        $repeat = Sync-FactoryAttentionState $source $state $config
        $notices = @(Get-FactoryClaudeDeliverableEvents $repeat | Where-Object kind -eq 'factory-source-publication')
        Assert-Ci ($notices.Count -eq 1 -and $first.revision -eq $repeat.revision -and $notices[0].humanDecision -and
            $notices[0].includeInDefaultWait -and $notices[0].reason.Contains("git merge --ff-only $published") -and
            $notices[0].command -notmatch 'merge') 'Expected one operator notice pinned to the published SHA.'
        Assert-Ci (-not (Get-FactorySourcePublicationIssue $source $config $published)) 'A pending checkout blocked direct publication.'
        $git.failMerge = $false
        $updated = Sync-FactorySourceCheckout $source $config $published
        Assert-Ci ($updated.status -eq 'fast-forwarded' -and $updated.previousCommit -ceq $base -and $git.head -ceq $published -and
            $git.merges.Count -eq 2 -and $git.merges[1] -contains '--ff-only' -and
            $git.merges[1] -contains '--no-overwrite-ignore' -and $git.merges[1] -contains '--no-autostash') 'The exact published SHA was not safely fast-forwarded.'
        Assert-Ci ((Sync-FactorySourceCheckout $source $config $published).status -eq 'current' -and $git.merges.Count -eq 2) 'An up-to-date checkout was merged again.'
        $clear = Sync-FactoryAttentionState $source $state $config
        Assert-Ci (-not $clear.activeKeys.Count -and -not $clear.events[0].includeInDefaultWait) 'Recovered checkout still prompted the operator.'
        $git.head = $base
        $config.publication.mode = 'pr'
        Assert-Ci (-not (Sync-FactorySourceCheckout $source $config $published) -and $git.merges.Count -eq 2) 'PR delivery updated the local checkout.'
        $config.publication.mode = 'direct'
        $config.developmentBranch = 'develop'
        Assert-Ci (-not (Sync-FactorySourceCheckout $source $config $published) -and $git.merges.Count -eq 2) 'A different development branch updated main.'
        $config.developmentBranch = 'main'
        $source.pluginRoot = Join-Path $ciTestRoot 'other'
        Assert-Ci (-not (Sync-FactorySourceCheckout $source $config $published) -and $git.merges.Count -eq 2) 'An application checkout was updated.'
    }
    $sha = 'a' * 40; $nextSha = 'b' * 40
    $task = [pscustomobject]@{ id = 'local:ci-test'; title = 'Targeted worker / full go' }
    Assert-Ci (-not (Get-FactoryCiStatus $ciContext).blocked) 'An absent journal blocked existing projects.'
    Register-FactoryCiPublication -Context $ciContext -Task $task -Slug 'fixture/project' -Branch develop -Sha $sha
    Register-FactoryCiPublication -Context $ciContext -Task $task -Slug 'fixture/project' -Branch develop -Sha $sha
    $journal = Read-FactoryCiJournal $ciContext
    Assert-Ci ($journal.entries.Count -eq 1) 'Register was not idempotent.'
    Assert-Ci (-not (Get-FactoryCiStatus $ciContext).blocked) 'Pending CI blocked publication.'
    $entry = $journal.entries[0]
    # The independent test suite can turn a push red even if its mirror passed.
    $mainEntry = $entry | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String
    $mainEntry.branch = 'main'
    $mainEntry.key = "fixture/project|main|$sha"
    $mirror = New-CiRun $sha success 1 '20' main
    $mirror.name = 'Public mirror'
    $suite = New-CiRun $sha failure 1 '21' main
    $suite.name = 'Factory tests'
    Set-FactoryCiObservation $mainEntry ([pscustomobject]@{complete=$true; runs=@($mirror,$suite)})
    Save-CiFixture ([pscustomobject]@{version=1;entries=@($mainEntry)})
    $notice = @(Get-FactoryCiAttentionEvents $ciContext)
    Assert-Ci ((Get-FactoryCiStatus $ciContext).blocked -and $notice.Count -eq 1 -and $notice[0].reason -match 'Factory tests: failure' -and
        $notice[0].command -eq 'factory ci') 'A green mirror hid the failed Windows suite on main.'
    Save-CiFixture $journal
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @() })
    Assert-Ci ($entry.status -eq 'pending') 'No workflow was treated as passing CI.'
    # A batch push may only start workflows for its tip. The earlier SHA
    # has a complete empty snapshot, and will never be polled after day seven.
    & {
        $now = [DateTime]::UtcNow
        $first = $entry.PSObject.Copy()
        $first.publishedAt = $now.AddDays(-8).ToString('o')
        $first.lastPollAt = $now.AddDays(-1).AddMinutes(-1).ToString('o')
        $tip = $first.PSObject.Copy()
        $tip.sha = $nextSha
        $tip.key = "fixture/project|develop|$nextSha"
        Set-FactoryCiObservation $tip ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $nextSha success)) })
        Save-CiFixture ([pscustomobject]@{ version = 1; entries = @($first, $tip) })
        $view = Get-FactoryCiStatus $ciContext
        Assert-Ci (-not $view.error -and -not $view.blocked -and ($view.entries.status -join ',') -eq 'skipped,passed') 'An expired SHA without runs stayed pending or inherited the tip result.'
        Assert-Ci ((Read-FactoryCiJournal $ciContext).entries[0].status -eq 'pending') 'Reading CI status wrote the journal.'
        $required = [pscustomobject]@{ ciMonitoring = [pscustomobject]@{ requireSuccessfulRunOn = @('dev*') } }
        Assert-Ci ((Get-FactoryCiStatus $ciContext $required).entries[0].status -eq 'pending') 'Expiry waived a required workflow.'

        $script:CiReadCount = 0
        function Get-FactoryCiRuns { $script:CiReadCount++; throw 'Unexpected poll outside the observation window.' }
        $synced = Sync-FactoryPublicationCi $ciContext
        $saved = (Read-FactoryCiJournal $ciContext).entries[0]
        Assert-Ci (-not $synced.error -and $script:CiReadCount -eq 0 -and $saved.status -eq 'skipped' -and
            $saved.skipReason -match 'No .*runs.*7.day' -and $saved.lastPollAt -ceq $first.lastPollAt -and -not $saved.runs.Count) 'Expiry did not preserve the last observation and explain the skip offline.'
        Assert-Ci (-not (Update-FactoryCiSkippedEntries $synced.entries $null)) 'Expiry was not idempotent.'

        $boundary = $first.PSObject.Copy()
        $boundary.publishedAt = $now.AddDays(-7)
        $neverPolled = $first.PSObject.Copy()
        $neverPolled.lastPollAt = $null
        $unavailable = $first.PSObject.Copy()
        Set-FactoryCiObservation $unavailable $null -ErrorText 'Timeout'
        $running = $first.PSObject.Copy()
        Set-FactoryCiObservation $running ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha)) })
        $controls = @($boundary, $neverPolled, $unavailable, $running)
        Assert-Ci (-not (Update-FactoryCiSkippedEntries $controls $null -NowUtc $now) -and
            @($controls | Where-Object status -ne 'pending').Count -eq 0) 'Expiry hid a still eligible, unobserved, unreadable or running publication.'

        # A failed run on the same push still blocks and stays eligible for reruns.
        Set-FactoryCiObservation $tip ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $nextSha failure 2)) })
        $tip.lastPollAt = $first.lastPollAt
        Save-CiFixture ([pscustomobject]@{ version = 1; entries = @($first, $tip) })
        $red = Get-FactoryCiStatus $ciContext
        Assert-Ci ($red.blocked -and ($red.entries.status -join ',') -eq 'skipped,failed' -and
            @(Get-FactoryCiAttentionEvents $ciContext -Status $red).Count -eq 1) 'Expiry hid a failure or depended on a different SHA passing.'
        $due = @(Get-FactoryCiDueEntries @($boundary, $first, $tip) -NowUtc $now)
        Assert-Ci ($due.Count -eq 2 -and $boundary -in $due -and $tip -in $due) 'Expiry and the polling cutoff disagreed.'
    }
    Save-CiFixture $journal
    $run = New-CiRun $sha
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @($run) })
    Assert-Ci ($entry.status -eq 'pending') 'Running CI was not pending.'
    $skipEntry = $entry | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 30 | ConvertFrom-Json -DateKind String
    Set-FactoryCiObservation $skipEntry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha success 2), (New-CiRun $sha skipped 1 '12')) })
    Assert-Ci ($skipEntry.status -eq 'passed' -and @($skipEntry.runs | Where-Object { $_.conclusion -eq 'skipped' }).Count -eq 1) 'A skipped companion workflow hid successful deploy CI or lost skip evidence.'
    $skipEntry.runs = @()
    Set-FactoryCiObservation $skipEntry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha skipped)) })
    Assert-Ci ($skipEntry.status -eq 'skipped') 'An entirely skipped CI remained actionable.'
    $skipEntry.runs = @()
    Set-FactoryCiObservation $skipEntry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha neutral)) })
    Assert-Ci ($skipEntry.status -eq 'skipped') 'Neutral-only CI remained actionable.'
    $requiredConfig = [pscustomobject]@{ ciMonitoring = [pscustomobject]@{ requireSuccessfulRunOn = @('develop') } }
    Set-FactoryCiObservation $skipEntry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha neutral)) }) -Config $requiredConfig
    Assert-Ci ($skipEntry.status -eq 'unverified') 'An explicitly required success was waived.'
    $optionalConfig = [pscustomobject]@{ ciMonitoring = [pscustomobject]@{ requireSuccessfulRunOn = @('master', 'release/*') } }
    $skipEntry.runs = @()
    Set-FactoryCiObservation $skipEntry ([pscustomobject]@{ complete = $true; runs = @() }) -Config $optionalConfig
    Assert-Ci ($skipEntry.status -eq 'skipped') 'A branch with no required CI stayed pending without workflows.'
    Assert-Ci ((Get-FactoryCiBranchPolicy $optionalConfig 'release/1').requireSuccess) 'Required branch patterns were ignored.'
    $emptyPolicy = [pscustomobject]@{ ciMonitoring = [pscustomobject]@{ requireSuccessfulRunOn = @() } }
    Assert-Ci ((Get-FactoryCiBranchPolicy $emptyPolicy 'develop').configured) 'An explicit empty required-branch list was lost.'
    Set-FactoryCiObservation $skipEntry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha failure)) }) -Config $optionalConfig
    Assert-Ci ($skipEntry.status -eq 'failed') 'A no-required-CI branch hid a known failure.'
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $nextSha failure)) })
    Assert-Ci ($entry.failures.Count -eq 0) 'Unrelated SHA affected the gate.'
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha failure 1 '10' master)) })
    Assert-Ci ($entry.failures.Count -eq 0) 'Unrelated branch affected the gate.'
    $run = New-CiRun $sha failure
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @($run) })
    Save-CiFixture $journal
    Assert-Ci ((Get-FactoryCiStatus $ciContext).blocked) 'Known CI failure did not block.'
    Assert-Ci (@(Get-FactoryCiAttentionEvents $ciContext).Count -eq 1) 'CI failure emitted no attention.'
    $fakeState = [pscustomobject]@{ tasks = @(); active = $false; paused = $false; scheduler = [pscustomobject]@{ status = 'stopped' } }
    $attention = Sync-FactoryAttentionState -Context $ciContext -State $fakeState -Config ([pscustomobject]@{})
    $again = Sync-FactoryAttentionState -Context $ciContext -State $fakeState -Config ([pscustomobject]@{})
    Assert-Ci ($attention.revision -eq $again.revision -and $again.events.Count -eq 1) 'Unchanged CI failure spammed attention.'
    Assert-Ci ($again.events[0].aiActionable) 'CI failure was not visible to the orchestrator.'
    # A transient unreadable, missing, or empty source cannot resolve CI keys.
    $failureKey = $again.events[0].key
    foreach ($sourceState in @('invalid', 'missing', 'empty')) {
        if ($sourceState -eq 'invalid') { Write-FactoryJsonAtomic -Path (Get-FactoryCiPath $ciContext) -Value ([pscustomobject]@{ version = 1 }) }
        elseif ($sourceState -eq 'missing') { Remove-Item -LiteralPath (Get-FactoryCiPath $ciContext) }
        else { Save-CiFixture ([pscustomobject]@{ version = 1; entries = @() }) }
        $gap = Sync-FactoryAttentionState -Context $ciContext -State $fakeState -Config ([pscustomobject]@{})
        Assert-Ci ($gap.activeKeys -contains $failureKey) "$sourceState source dropped a known CI key."
        Save-CiFixture $journal
        $recovered = Sync-FactoryAttentionState -Context $ciContext -State $fakeState -Config ([pscustomobject]@{})
        Assert-Ci (@($recovered.events | Where-Object kind -eq 'publication-ci').Count -eq 1) "$sourceState source recovery replayed CI."
    }
    Set-FactoryCiObservation -Entry $entry -Observation $null -ErrorText 'Authentication expired'
    Assert-Ci ($entry.status -eq 'failed' -and $entry.failures.Count -eq 1) 'Auth error erased known failure.'
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha '' 2)) })
    Assert-Ci ($entry.failures.Count -eq 1) 'Pending rerun cleared failure too early.'
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha cancelled 2)) })
    Assert-Ci ($entry.failures.Count -eq 1) 'Cancelled rerun cleared failure.'
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha success 2 '11')) })
    Assert-Ci ($entry.failures.Count -eq 1) 'A different workflow run cleared failure.'
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha success 2)) })
    Assert-Ci ($entry.failures.Count -eq 0) 'Successful exact rerun did not recover.'
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $false; runs = @((New-CiRun $sha success 2)) })
    Assert-Ci ($entry.status -eq 'unknown') 'Truncated API snapshot was treated as green.'
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $false; runs = @((New-CiRun $sha failure 3)) })
    Assert-Ci ($entry.failures.Count -eq 1) 'Truncated API snapshot hid a visible failure.'
    Save-CiFixture $journal
    $accepted = Confirm-FactoryCiFailure -Context $ciContext -Sha $sha -Reason 'Operator authorizes publishing a repair.'
    Assert-Ci (-not $accepted.blocked -and $accepted.entries[0].status -eq 'failed') 'Acknowledgement pretended CI passed.'
    Assert-Ci ($accepted.entries[0].acknowledgements[0].reason -match 'repair') 'Acknowledgement was not audited.'
    $journal = Read-FactoryCiJournal $ciContext; $entry = $journal.entries[0]
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha failure 4)) })
    Save-CiFixture $journal
    Assert-Ci ((Get-FactoryCiStatus $ciContext).blocked) 'A new failed attempt inherited the old waiver.'
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $sha failure 3)) })
    Save-CiFixture $journal
    Assert-Ci ((Get-FactoryCiStatus $ciContext).blocked -and $entry.failures[0].attempt -eq 4) 'A stale API attempt reused an older acknowledgement.'
    Register-FactoryCiPublication -Context $ciContext -Task $task -Slug 'fixture/project' -Branch develop -Sha $nextSha
    Assert-Ci ((Get-FactoryCiStatus $ciContext).blocked) 'A newer publication erased the older failure.'

    # Fake the read boundary, not the production decision logic. Observe while
    # another publication/ack is registered, verifying merge-on-write behavior.
    $originalReader = ${function:Get-FactoryCiRuns}
    $script:CiReadCount = 0
    function Get-FactoryCiRuns {
        param($Context, $Entry, [int]$TimeoutSeconds)
        $script:CiReadCount++
        $stateOwnership = "$([Threading.Thread]::CurrentThread.ManagedThreadId):$([IO.Path]::GetFullPath((Join-Path $Context.projectData 'state.json')))"
        Assert-Ci (-not $global:FactoryStateMutexOwnership.ContainsKey($stateOwnership)) 'CI network read held the task-state lock.'
        Register-FactoryCiPublication -Context $Context -Task $task -Slug 'fixture/project' -Branch master -Sha ('c' * 40)
        [pscustomobject]@{ complete = $true; runs = @((New-CiRun $Entry.sha success 5), (New-CiRun $Entry.sha success 5 '11')) }
    }
    $journal = Read-FactoryCiJournal $ciContext
    foreach ($item in $journal.entries) { $item.lastPollAt = $null }
    Save-CiFixture $journal
    $polled = Sync-FactoryPublicationCi $ciContext
    Assert-Ci (-not $polled.error) "Poll failed: $($polled.error)"
    Assert-Ci (@($polled.entries | Where-Object { $_.error }).Count -eq 0) 'Per-entry observation failed.'
    Assert-Ci ($script:CiReadCount -ge 1) 'Poll did not query due entries.'
    Assert-Ci ($polled.entries.Count -eq 3) 'Polling overwrote a concurrent publication.'
    Assert-Ci (-not $polled.blocked) 'Observer failed to clear successful rerun.'
    $journal = Read-FactoryCiJournal $ciContext
    foreach ($item in $journal.entries) { $item.lastPollAt = Get-FactoryUtcTimestamp }
    Save-CiFixture $journal
    $before = $script:CiReadCount
    $null = Sync-FactoryPublicationCi $ciContext
    Assert-Ci ($script:CiReadCount -eq $before) 'Polling ignored the cooldown.'

    $sortNow = [DateTime]::SpecifyKind([DateTime]'2026-09-27T12:00:00', [DateTimeKind]::Utc)
    $mixedDue = @(Get-FactoryCiDueEntries -NowUtc $sortNow -Entries @(
        [pscustomobject]@{ key = 'never'; publishedAt = $sortNow.AddHours(-1); lastPollAt = $null; status = 'pending'; failures = @(); acknowledgements = @() },
        [pscustomobject]@{ key = 'datetime'; publishedAt = $sortNow.AddHours(-1).ToString('o'); lastPollAt = $sortNow.AddMinutes(-3); status = 'pending'; failures = @(); acknowledgements = @() },
        [pscustomobject]@{ key = 'string'; publishedAt = $sortNow.AddHours(-1); lastPollAt = $sortNow.AddMinutes(-2).ToString('o'); status = 'pending'; failures = @(); acknowledgements = @() },
        [pscustomobject]@{ key = 'offset'; publishedAt = $sortNow.AddHours(-1).ToString('o'); lastPollAt = [DateTimeOffset]$sortNow.AddMinutes(-1); status = 'pending'; failures = @(); acknowledgements = @() }
    ))
    Assert-Ci ((@($mixedDue | ForEach-Object { $_.key }) -join ',') -eq 'never,datetime,string,offset') 'Due CI sorting compared mixed timestamp representations directly.'
    Set-Item Function:Get-FactoryCiRuns -Value $originalReader

    # Exercise the real API/remote parsing boundary with captured native output.
    $originalNative = ${function:Invoke-FactoryNativeProcess}
    $script:CiRemoteUrl = 'git@github.com:example/project.git'
    $script:CiApiArguments = @()
    function Invoke-FactoryNativeProcess {
        param([string]$Command, [string[]]$Arguments, [string]$WorkingDirectory, [int]$TimeoutSeconds)
        if ($Command -eq 'git') {
            Assert-Ci ($TimeoutSeconds -eq 3) 'Remote lookup timeout changed.'
            return [pscustomobject]@{ exitCode = 0; stdout = $script:CiRemoteUrl }
        }
        Assert-Ci ($TimeoutSeconds -eq 15) 'CI read did not use the 15-second default timeout.'
        Assert-Ci ($Command -eq 'gh') 'Observer invoked an unexpected executable.'
        $script:CiApiArguments = $Arguments
        [pscustomobject]@{ exitCode = 0; stdout = '{"total_count":101,"workflow_runs":[]}' }
    }
    foreach ($url in @('git@github.com:example/project.git', 'https://github.com/example/project.git', 'ssh://git@github.com/example/project.git')) {
        $script:CiRemoteUrl = $url
        Assert-Ci ((Get-FactoryCiRepository $ciContext ([pscustomobject]@{})) -eq 'example/project') "Could not resolve GitHub remote $url"
    }
    $script:CiRemoteUrl = 'C:\temporary\remote.git'
    Assert-Ci (-not (Get-FactoryCiRepository $ciContext ([pscustomobject]@{}))) 'Local remotes unexpectedly enabled network monitoring.'
    $script:CiRemoteUrl = 'git@github.com:example/project.git'
    Assert-Ci (-not (Get-FactoryCiRepository $ciContext ([pscustomobject]@{ ciMonitoring = [pscustomobject]@{ enabled = $false } }))) 'Disabled registration ignored config.'
    $apiEntry = [pscustomobject]@{ repository = 'example/project'; branch = 'feature/test'; sha = $sha }
    $response = Get-FactoryCiRuns $ciContext $apiEntry
    Assert-Ci (-not $response.complete) 'API boundary did not mark pagination incomplete.'
    Assert-Ci (($script:CiApiArguments -join ' ') -match 'api --hostname github.com --method GET repos/example/project/actions/runs\?head_sha=a{40}&branch=feature%2Ftest&event=push&per_page=100') 'API query was not pinned to the exact host/branch/SHA/push event.'
    Set-Item Function:Invoke-FactoryNativeProcess -Value $originalNative

    $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
    $fakeGh = Join-Path $ciTestRoot 'gh.exe'
    & $compiler /nologo /target:exe "/out:$fakeGh" (Join-Path $PluginRoot 'tests\FakeGh.cs') | Out-Null
    Assert-Ci ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $fakeGh)) 'Could not build the slow gh fixture.'
    $savedPath = $env:PATH
    try {
        $env:PATH = "$ciTestRoot;$savedPath"
        $env:FACTORY_FAKE_GH_SHA = 'd' * 40
        $env:FACTORY_FAKE_GH_BRANCH = 'develop'
        $env:FACTORY_FAKE_GH_MODE = 'success'
        Register-FactoryCiPublication -Context $ciContext -Task $task -Slug 'fixture/project' -Branch develop -Sha $env:FACTORY_FAKE_GH_SHA
        $slowJournal = Read-FactoryCiJournal $ciContext
        $slowJournal.entries = @($slowJournal.entries | Where-Object { $_.sha -eq $env:FACTORY_FAKE_GH_SHA })
        Save-CiFixture $slowJournal
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $slowStatus = Sync-FactoryPublicationCi -Context $ciContext -Config ([pscustomobject]@{
            ciMonitoring = [pscustomobject]@{ apiTimeoutSeconds = 15; pollBudgetSeconds = 20; maxObservationAttempts = 5 }
        })
        Assert-Ci ($slowStatus.entries[0].status -eq 'passed' -and $watch.Elapsed.TotalSeconds -ge 5 -and $watch.Elapsed.TotalSeconds -lt 15) 'A five-second gh response did not pass CI.'

        $env:FACTORY_FAKE_GH_MODE = 'timeout'
        $env:FACTORY_FAKE_GH_SHA = 'e' * 40
        Register-FactoryCiPublication -Context $ciContext -Task $task -Slug 'fixture/project' -Branch develop -Sha $env:FACTORY_FAKE_GH_SHA
        $timeoutJournal = Read-FactoryCiJournal $ciContext
        $timeoutJournal.entries = @($timeoutJournal.entries | Where-Object { $_.sha -eq $env:FACTORY_FAKE_GH_SHA })
        Save-CiFixture $timeoutJournal
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            $timeoutJournal = Read-FactoryCiJournal $ciContext
            $timeoutJournal.entries[0].lastPollAt = $null
            Save-CiFixture $timeoutJournal
            $timeoutStatus = Sync-FactoryPublicationCi -Context $ciContext -Config ([pscustomobject]@{
                ciMonitoring = [pscustomobject]@{ apiTimeoutSeconds = 1; pollBudgetSeconds = 2; maxObservationAttempts = 5 }
            })
            $expectedStatus = if ($attempt -eq 5) { 'unverified' } else { 'pending' }
            Assert-Ci ($timeoutStatus.entries[0].status -eq $expectedStatus -and
                [int]$timeoutStatus.entries[0].observationFailures -eq $attempt) "Timeout attempt $attempt had the wrong CI state."
        }
        $attentionState = [pscustomobject]@{ tasks = @(); active = $false; paused = $false; scheduler = [pscustomobject]@{ status = 'stopped' } }
        $firstUnverified = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        $timeoutJournal = Read-FactoryCiJournal $ciContext
        $timeoutJournal.entries[0].error = 'Native command gh timed out again.'
        Save-CiFixture $timeoutJournal
        $secondUnverified = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        Assert-Ci ($firstUnverified.revision -eq $secondUnverified.revision) 'Changing timeout wording replayed one unverified outcome.'
        $unverifiedKey = @($secondUnverified.events | Where-Object status -eq 'unverified')[-1].key
        Assert-Ci (@(Get-FactoryClaudeDeliverableEvents $secondUnverified | Where-Object key -eq $unverifiedKey).Count -eq 1) 'Unverified outcome was not initially deliverable.'
        $timeoutJournal.entries[0].status = 'pending'; Save-CiFixture $timeoutJournal
        $null = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        $timeoutJournal.entries[0].status = 'unverified'; Save-CiFixture $timeoutJournal
        $beforeDelivery = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        Assert-Ci ($beforeDelivery.revision -eq $secondUnverified.revision -and
            @(Get-FactoryClaudeDeliverableEvents $beforeDelivery | Where-Object key -eq $unverifiedKey).Count -eq 1) 'A temporary gap lost an undelivered unverified notification.'
        $null = Update-FactoryAttentionRecord -Context $ciContext -Mutator {
            param($record)
            $record.orchestratorAcknowledgedRevision = $record.revision
        }
        $delivered = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        Assert-Ci (@($delivered.events | Where-Object { $_.key -eq $unverifiedKey -and $_.includeInDefaultWait }).Count -eq 0) 'A delivered unverified outcome remained in default wait.'
        Assert-Ci (@(Get-FactoryClaudeDeliverableEvents $delivered).Count -eq 0) 'A delivered unverified outcome rewoke Claude.'
        # Upgrade an old journal that already contains repeated revisions for
        # the same delivered identity. None of those duplicates may wake again.
        $null = Update-FactoryAttentionRecord -Context $ciContext -Mutator {
            param($record)
            $duplicate = @($record.events | Where-Object key -eq $unverifiedKey)[0] | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 20 | ConvertFrom-Json -DateKind String
            $record.revision++
            $duplicate.revision = $record.revision
            $record.events = @($record.events) + @($duplicate)
        }
        $delivered = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        Assert-Ci (@($delivered.events | Where-Object { $_.key -eq $unverifiedKey -and ($_.includeInDefaultWait -or $_.aiActionable) }).Count -eq 0) 'An old duplicate revision replayed a delivered identity.'
        $timeoutJournal.entries[0].status = 'pending'; Save-CiFixture $timeoutJournal
        $null = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        $timeoutJournal.entries[0].status = 'unverified'; Save-CiFixture $timeoutJournal
        $returned = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        Assert-Ci ($returned.revision -eq $delivered.revision) 'A temporary pending outcome re-raised an unverified publication.'
        $null = Update-FactoryAttentionRecord -Context $ciContext -Mutator { param($record) $record.events = @() }
        $trimmed = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        Assert-Ci ($trimmed.revision -eq $returned.revision) 'Trimming attention history forgot a CI notification identity.'
        Set-FactoryCiObservation $timeoutJournal.entries[0] ([pscustomobject]@{ complete = $true; runs = @((New-CiRun $env:FACTORY_FAKE_GH_SHA failure)) })
        Save-CiFixture $timeoutJournal
        $red = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        Assert-Ci ($red.revision -eq $returned.revision + 1 -and @(Get-FactoryClaudeDeliverableEvents $red).Count -eq 1) 'A new failure did not wake after an unverified notification.'
        Register-FactoryCiPublication -Context $ciContext -Task $task -Slug 'fixture/project' -Branch develop -Sha ('f' * 40)
        $newPublication = Read-FactoryCiJournal $ciContext
        $newPublication.entries[1].status = 'unverified'
        Save-CiFixture $newPublication
        $newShaAttention = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        Assert-Ci ($newShaAttention.revision -eq $red.revision + 1) 'A new unverified SHA reused an older publication notification.'
        $null = Update-FactoryAttentionRecord -Context $ciContext -Mutator { param($record) $record.waitAcknowledgedRevision = $record.revision }
        $manuallyDelivered = Sync-FactoryAttentionState -Context $ciContext -State $attentionState -Config ([pscustomobject]@{})
        Assert-Ci (@($manuallyDelivered.events | Where-Object { $_.status -eq 'unverified' -and $_.includeInDefaultWait }).Count -eq 0) 'Manual wait delivery left unverified notifications actionable.'
        $timeoutJournal.entries[0].failures = @(); $timeoutJournal.entries[0].runs = @()
        $timeoutJournal.entries[0].status = 'unverified'
        $timeoutJournal.entries[0].publishedAt = [DateTime]::UtcNow.AddDays(-8).ToString('o')
        Save-CiFixture $timeoutJournal
        Assert-Ci (@(Get-FactoryCiAttentionEvents $ciContext).Count -eq 0) 'An expired unverified publication still produced attention.'
    } finally {
        $env:PATH = $savedPath
        Remove-Item Env:\FACTORY_FAKE_GH_MODE,Env:\FACTORY_FAKE_GH_SHA,Env:\FACTORY_FAKE_GH_BRANCH -ErrorAction SilentlyContinue
    }

    # Cached skipped-only evidence migrates even after its polling window,
    # persists once, and never needs a GitHub read or an operator journal edit.
    $migration = Read-FactoryCiJournal $ciContext
    $legacy = $migration.entries[0]
    $legacy.status = 'unverified'; $legacy.error = ''
    $legacy.runs = @([pscustomobject]@{ id = '10'; attempt = 1; status = 'completed'; conclusion = 'skipped'; name = 'CI' })
    Save-CiFixture $migration
    Assert-Ci ((Get-FactoryCiStatus $ciContext).entries[0].status -eq 'skipped') 'Legacy skipped runs still produced attention before polling.'
    Assert-Ci (@(Get-FactoryCiAttentionEvents $ciContext).Count -eq 0) 'Legacy skipped runs still raised an edge.'
    $migrated = Sync-FactoryPublicationCi $ciContext
    Assert-Ci ($migrated.entries[0].status -eq 'skipped' -and (Read-FactoryCiJournal $ciContext).entries[0].status -eq 'skipped') 'Skipped migration was not persisted outside the polling window.'
    $migrationText = [IO.File]::ReadAllText((Get-FactoryCiPath $ciContext))
    $null = Sync-FactoryPublicationCi $ciContext
    Assert-Ci ([IO.File]::ReadAllText((Get-FactoryCiPath $ciContext)) -ceq $migrationText) 'Skipped migration rewrote the journal repeatedly.'

    # Native command timeout is opt-in; regular callers retain their behavior.
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $timedOut = $false
    try { $null = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-Command', 'Start-Sleep -Seconds 20') -TimeoutSeconds 1 }
    catch { $timedOut = $_.Exception.Message -match 'timed out' }
    Assert-Ci ($timedOut -and $watch.Elapsed.TotalSeconds -lt 5) 'CI native read timeout was not bounded.'
    $echo = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-Command', "Write-Output 'unchanged'")
    Assert-Ci ($echo.exitCode -eq 0 -and $echo.stdout -eq 'unchanged') 'Default process capture regressed.'

    # Corruption cannot silently reset failure history.
    $journal.entries[0].failures = $null
    Save-CiFixture $journal
    Assert-Ci ((Get-FactoryCiStatus $ciContext).blocked) 'Malformed CI evidence failed open.'

    foreach ($file in @('agents/worker.md', 'resources/codex-worker-instructions.md')) {
        $contract = Get-Content -LiteralPath (Join-Path $PluginRoot $file) -Raw
        Assert-Ci ($contract.Contains('default worker policy is targeted')) "$file still requires blanket full suites."
        Assert-Ci ($contract -match 'analyzers\s+until the PR exists' -and $contract -match 'as not executed' -and
            $contract -match 'not test\s+execution') "$file presents deferred tests as executed."
        Assert-Ci ($contract.Contains('testLeaseScript') -and $contract.Contains('syncScript')) "$file lost safe sync/full-suite leases."
    }
    $launcher = Get-Content -LiteralPath (Join-Path $PluginRoot 'scripts/start-worker-session.ps1') -Raw
    Assert-Ci ($launcher.Contains('verificationMode = "targeted"') -and -not $launcher.Contains('fullTestCommands =')) 'Worker payload still inherits the integration suite.'
    Write-Output "Publication CI tests passed ($script:CiAssertions assertions)."
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedCiFactoryHome
    if ($originalReader) { Set-Item Function:Get-FactoryCiRuns -Value $originalReader }
    if ($originalNative) { Set-Item Function:Invoke-FactoryNativeProcess -Value $originalNative }
    # Only this test's newly created, explicitly resolved temporary directory.
    $resolved = [IO.Path]::GetFullPath($ciTestRoot)
    if ((Split-Path $resolved -Leaf) -notlike 'factory-ci-tests-*' -or
        -not $resolved.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()), [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Unexpected CI fixture cleanup path.'
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}

# Offline pre-publication checks use the private mirror policy when available.
if (-not (Test-Path -LiteralPath (Join-Path $PluginRoot 'maintenance/public_snapshot.py'))) {
    Write-Output 'Private mirror policy is absent in this distribution.'
    return
}
. (Join-Path $PluginRoot 'scripts/worker-event.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')

function Assert-Mirror([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$expectedPython = [IO.File]::ReadAllText((Join-Path $PluginRoot 'maintenance/.python-version')).Trim()
$mirrorPython = Get-FactoryPythonPath
$actualPython = Invoke-FactoryNativeProcess $mirrorPython @('-I', '--version') -TimeoutSeconds 10
Assert-Mirror ($actualPython.exitCode -eq 0 -and $actualPython.stdout -ceq "Python $expectedPython") "Expected Python $expectedPython for mirror checks."

function Invoke-MirrorGit([string]$Directory, [string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess git (@('-C', $Directory) + $Arguments) -TimeoutSeconds 30
    if ($run.exitCode) { throw $run.output }
    return $run.stdout
}
function Invoke-MirrorScript([string]$Name, [string[]]$Arguments, [hashtable]$Environment = @{}) {
    Invoke-FactoryNativeProcess pwsh (@('-NoProfile', '-File', (Join-Path $PluginRoot "scripts/$Name.ps1"),
        '-Repository', $repository) + $Arguments) -Environment $Environment -TimeoutSeconds 90
}
function Save-MirrorTask($Task) {
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @($Task)
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
}
function New-MirrorRevision([string]$Directory) {
    $null = Invoke-MirrorGit $Directory @('add', '-A')
    $null = Invoke-MirrorGit $Directory @('update-index', '--chmod=+x', '--', 'factory')
    $tree = Invoke-MirrorGit $Directory @('write-tree')
    $parents = if ($Directory -ne $repository) { @('-p', $base) }
    $tip = Invoke-MirrorGit $Directory (@('commit-tree', $tree, '-m', 'Fixture') + $parents)
    $null = Invoke-MirrorGit $Directory @('update-ref', 'HEAD', $tip)
    return $tip
}
function Submit-MirrorResult([string]$Status, [string]$Tip, [hashtable]$Environment = @{}, [switch]$WithPlan) {
    $now = Get-FactoryUtcTimestamp
    $task = [pscustomobject]@{
        id=$id; title='Mirror fixture'; brief='Fixture'; sourceNotes=@(); url=''; source=$null
        status=$Status; startMode='auto'; branch=$branch; worktree=$worker
        commit=$null; workerResult=$null; review=$null; approval=$null; error=$null; attempts=1
        createdAt=$now; updatedAt=$now; resultRecordedAt=$null
        backgroundSession=[pscustomobject]@{ runtime='google'; id='offline'; sessionId='fixture'; state='working'
            name='Offline fixture'; processId=0; processStartTimeUtc='2000-01-01T00:00:00.0000000Z' }
    }
    if ($WithPlan) {
        $task.startMode = 'interactive'
        $null = Publish-FactoryWorkerEvent $context $task 'fixture' $worker ('FACTORY_PLAN' + "`n" + (@{taskId=$id} | ConvertTo-Json))
    }
    Save-MirrorTask $task
    $result = @{ taskId=$id; status='completed'; branch=$branch; worktree=$worker; commit=$Tip; tests=$checks }
    $null = Publish-FactoryWorkerEvent $context $task 'fixture' $worker ("FACTORY_RESULT`n" + ($result | ConvertTo-Json -Depth 6))
    Invoke-MirrorReconcile $Environment -WithPlan:$WithPlan
}
function Invoke-MirrorReconcile([hashtable]$Environment = @{}, [switch]$WithPlan) {
    $run = Invoke-MirrorScript 'reconcile-worker-sessions' @() $Environment
    Assert-Mirror ($run.exitCode -eq 0) $run.output
    $summary = $run.stdout | ConvertFrom-Json
    Assert-Mirror ($summary.googleSessionsSeen -eq 1 -and $summary.sessionsSeen -eq 1) "Unexpected worker count: $($run.output)"
    if ($WithPlan) {
        Assert-Mirror (($summary.transitions.to -join ',') -eq 'awaiting-input,awaiting-review') "Lost deferred transition: $($run.output)"
    }
    return (Read-FactoryJson $context.statePath).tasks[0]
}

function Set-MirrorPlan($Task, [string]$Mode, [string]$ReleaseBase = '') {
    # Model a previously reviewed task, so the publication tests cannot be
    # satisfied by the earlier worker or review checks.
    $plan = [pscustomobject]@{
        version=1; taskId=$id; taskCommit=$Task.commit; remote='origin'; developmentBranch='develop'; developmentBase=$base
        productionBranch=''; productionBase=$ReleaseBase; productionMode='development-only'; allowUnrelatedDevelopCommitsToProduction=$false
        integrationTestCommands=@('git diff --check'); releaseTestCommands=@(); autoPushDevelopment=$true; autoPromoteToProduction=$false
        publicationMode=$Mode; developmentChecks=@(); productionChecks=@(); planHash=''
    }
    if ($ReleaseBase) {
        $plan.productionBranch='release'; $plan.productionMode='merge-develop'; $plan.autoPromoteToProduction=$true
        $plan.allowUnrelatedDevelopCommitsToProduction=$true; $plan.releaseTestCommands=@('git diff --check')
    }
    if ($Mode -eq 'pr') { $plan.version=2; $plan.integrationTestCommands=@(); $plan.releaseTestCommands=@() }
    $plan.planHash = Get-FactoryIntegrationPlanHash $plan
    $Task.status = 'approved'
    Set-FactoryProperty $Task 'publicationMode' $Mode
    $Task.review = [pscustomobject]@{ verdict='approved'; commit=$Task.commit; integrationPlan=$plan; summary='Fixture review' }
    $Task.approval = [pscustomobject]@{ commit=$Task.commit; planHash=$plan.planHash }
}
function Test-MirrorDirect($Task, [string]$ReleaseBase = '') {
    Set-MirrorPlan $Task 'direct' $ReleaseBase
    Save-MirrorTask $Task
    $run = Invoke-MirrorScript 'integrate-task' @('-TaskId',$id)
    $saved = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-Mirror ($run.exitCode -ne 0 -and $saved.status -ne 'done' -and $saved.error -like "*$hit*") `
        "Publication did not report the candidate denial: $($run.output) $($saved.error)"
    Assert-Mirror ((Invoke-MirrorGit $bare @('rev-parse','develop')) -eq $base) 'Denied candidate reached development.'
    if ($ReleaseBase) {
        Assert-Mirror ($saved.production.stage -eq 'production' -and (Invoke-MirrorGit $bare @('rev-parse','release')) -eq $ReleaseBase) 'Release candidate was not checked before publication.'
    } else {
        Assert-Mirror ($saved.integration.stage -eq 'integration') 'Development merge was not checked.'
    }
}

function Test-MirrorPr($Task, [string]$ReleaseBase = '') {
    Set-MirrorPlan $Task 'pr' $ReleaseBase
    $slug = 'example/pr-pilot'
    Set-FactoryProperty $Task 'pr' ([pscustomobject]@{number=17; repository=$slug; status='open'; commit=$Task.commit; url='fixture'})
    $number = 17
    $target = 'develop'
    $parent = $base
    $sourceBranch = $branch
    if ($ReleaseBase) {
        $number = 18
        $target = 'release'
        $parent = $ReleaseBase
        $sourceBranch = "factory-promote/$id"
        $Task.status = 'production'
        Set-FactoryProperty $Task 'integration' ([pscustomobject]@{status='published'; taskCommit=$Task.commit; mergeCommit=$Task.commit})
        Set-FactoryProperty $Task 'production' ([pscustomobject]@{status='pr-open'; prNumber=$number; sourceCommit=$Task.commit; prUrl='fixture'})
    }
    Save-MirrorTask $Task
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakePrGh.cs') -OutputAssembly (Join-Path $fixture 'gh.exe')
    $pullPath = Join-Path $fixture 'pull.json'
    $offline = @{
        PATH="$fixture$([IO.Path]::PathSeparator)$env:PATH"; FACTORY_TEST_PR_GH_STATE=$pullPath
        FACTORY_TEST_PR_PROMOTION_STATE=$pullPath; FACTORY_TEST_PR_GH_RESPONSE='{}'
        FACTORY_TEST_PR_CHECKS='[{"name":"CI","bucket":"pass","event":"pull_request"}]'
    }
    $fetchHead = Join-Path $repository '.git/FETCH_HEAD'
    [IO.File]::WriteAllText($fetchHead, 'operator fetch')
    $tree = Invoke-MirrorGit $repository @('rev-parse',"$bad^{tree}")
    foreach ($stale in $true, $false) {
        $first = if ($stale) { $Task.commit } else { $parent }
        $second = if ($stale) { $parent } else { $Task.commit }
        $merge = Invoke-MirrorGit $repository @('commit-tree',$tree,'-p',$first,'-p',$second,'-m','Test merge')
        $null = Invoke-MirrorGit $bare @('update-ref',"refs/pull/$number/merge",$merge)
        Write-FactoryJsonAtomic $pullPath @{
            number=$number; state='open'; merged=$false; mergeable=$true; mergeable_state='clean'; draft=$false; merge_commit_sha=$merge
            head=@{sha=$Task.commit; ref=$sourceBranch; repo=@{full_name=$slug}}
            base=@{ref=$target; repo=@{full_name=$slug}}
        }
        $run = Invoke-MirrorScript 'integrate-pr-task' @('-TaskId',$id) $offline
        Assert-Mirror ($run.exitCode -eq 0) $run.output
        Assert-Mirror ([IO.File]::ReadAllText($fetchHead) -ceq 'operator fetch') 'Checking a PR disturbed FETCH_HEAD.'
        $saved = (Read-FactoryJson $context.statePath).tasks[0]
        if ($stale) {
            Assert-Mirror (($run.stdout | ConvertFrom-Json).status -eq 'pr-waiting' -and $saved.status -eq $Task.status) "Stale PR test merge was used: $($run.output)"
        } elseif ($ReleaseBase) {
            Assert-Mirror ($saved.status -eq 'blocked' -and $saved.error.Contains($hit)) "Promotion did not block: $($run.output)"
        } else {
            Assert-Mirror ($saved.status -eq 'queued' -and $saved.pendingInstructions.Contains($hit)) "Development denial did not reach rework: $($run.output)"
        }
    }
}

function Test-MirrorFixture([switch]$Release) {
    $fixture = [IO.Directory]::CreateTempSubdirectory('mirror-').FullName
    $repository = Join-Path $fixture 'repo'
    $bare = Join-Path $fixture 'remote.git'
    $savedHome = $env:CLAUDE_FACTORY_HOME
    $savedScanner = $env:GITLEAKS_BIN
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'private'
    $id = 'snapshot'
    $branch = "factory-worker/$id"
    $checks = @(@{ command='git diff --check'; status='passed'; summary='Fixture' })
    try {
        $null = Invoke-MirrorGit $fixture @('init', '-b', 'develop', $repository)
        $null = Invoke-MirrorGit $repository @('config', 'user.name', 'Fixture')
        $null = Invoke-MirrorGit $repository @('config', 'user.email', 'test@example.invalid')
        $null = Invoke-MirrorGit $repository @('config', 'core.autocrlf', 'false')
        $null = Invoke-MirrorGit $repository @('config', 'core.filemode', 'false')
        $maintenance = [IO.Directory]::CreateDirectory((Join-Path $repository 'maintenance')).FullName
        foreach ($name in 'public_snapshot.py','publish-denylist.txt') {
            Copy-Item -LiteralPath (Join-Path $PluginRoot "maintenance/$name") -Destination $maintenance
        }
        [IO.File]::WriteAllText((Join-Path $maintenance 'public-files.txt'), "README.md`nLICENSE`nMANIFEST.json`nfactory`n")
        foreach ($name in 'README.md','LICENSE') {
            $notice = Get-Content -LiteralPath (Join-Path $PluginRoot $name) | Where-Object { $_ -like 'Copyright (c)*' }
            [IO.File]::WriteAllText((Join-Path $repository $name), "$notice`n")
        }
        [IO.File]::WriteAllText((Join-Path $repository 'factory'), "#!/bin/sh`n")
        [IO.File]::WriteAllText((Join-Path $repository 'MANIFEST.json'), '{}')
        $base = New-MirrorRevision $repository
        $null = Invoke-MirrorGit $fixture @('init', '--bare', $bare)
        [IO.File]::WriteAllText((Join-Path $bare 'objects/info/alternates'), ((Join-Path $repository '.git/objects').Replace('\','/') + "`n"))
        $null = Invoke-MirrorGit $bare @('update-ref', 'refs/heads/develop', $base)
        $null = Invoke-MirrorGit $repository @('remote', 'add', 'origin', $bare)
        $null = Invoke-MirrorGit $repository @('update-ref', 'refs/remotes/origin/develop', $base)
        $init = Invoke-MirrorScript 'project-context' @('-Initialize')
        Assert-Mirror ($init.exitCode -eq 0) $init.output
        $context = $init.stdout | ConvertFrom-Json -DateKind String
        $config = Read-FactoryJson $context.configPath
        $config.ciMonitoring.enabled = $false
        $config.autoPushDevelopment = $true
        $config.integrationTestCommands = @('git diff --check')
        Write-FactoryJsonAtomic $context.configPath $config
        $worker = Join-Path $context.worktreeRoot "worker-$id"
        $null = Invoke-MirrorGit $repository @('worktree','add','-b',$branch,$worker,$base)
        $readme = Join-Path $worker 'README.md'
        $notice = [IO.File]::ReadAllText($readme)
        # A scanner-only finding passes all the path and text rules. Require
        # the same redaction and decoding as CI on just the exported blobs.
        $env:GITLEAKS_BIN = Join-Path $fixture 'gitleaks.exe'
        Build-FactoryTestExecutable -OutputAssembly $env:GITLEAKS_BIN -TypeDefinition @'
using System;
using System.IO;
using System.Linq;
class Scanner {
    static int Main(string[] args) {
        if (args.Contains("--report-format=json"))
            Console.WriteLine(@"[{""File"":""README.md"",""StartLine"":2,""RuleID"":""fixture-rule"",""Match"":""private-scanner-output""}]");
        else Console.WriteLine("private-scanner-output");
        Console.Error.WriteLine("private-scanner-error");
        if (args.Length < 2 || args[0] != "dir" ||
            !new[] {"--no-banner", "--redact=100", "--ignore-gitleaks-allow", "--max-decode-depth=2", "--exit-code=64"}.All(args.Contains) ||
            Environment.GetEnvironmentVariable("GITLEAKS_CONFIG") != null ||
            Directory.GetFiles(args[1], "*", SearchOption.AllDirectories).Length != 4) return 2;
        if (Environment.GetEnvironmentVariable("FACTORY_TEST_SCAN_ERROR") == "1") return 1;
        return File.ReadAllText(Path.Combine(args[1], "README.md")).Contains("scanner-fixture") ? 64 : 0;
    }
}
'@
        [IO.File]::WriteAllText($readme, "${notice}scanner-fixture`n")
        $flagged = New-MirrorRevision $worker
        if (-not $Release) {
            $denial = Submit-MirrorResult 'running' $flagged @{GITLEAKS_BIN=$null; PATH="$fixture;$env:PATH"; GITLEAKS_CONFIG='ignored'}
            Assert-Mirror ($denial.status -eq 'failed' -and $denial.resultRecordedAt -and -not $denial.commit -and
                $denial.error -match 'Gitleaks flagged' -and $denial.error.Contains('README.md:2 fixture-rule') -and
                $denial.error -notmatch 'private-scanner') 'Scanner-only finding was accepted, lost its location or leaked scanner output.'
            $pending = Submit-MirrorResult 'running' $flagged @{FACTORY_TEST_SCAN_ERROR='1'}
            Assert-Mirror ($pending.status -eq 'blocked' -and -not $pending.resultRecordedAt -and
                $pending.error -match 'Gitleaks' -and $pending.error -notmatch 'private-scanner') 'A scanner error consumed the worker result or leaked output.'
            $withoutScanner = @($PSHOME, (Split-Path (Get-Command git).Source), (Split-Path $mirrorPython),
                [Environment]::SystemDirectory) -join [IO.Path]::PathSeparator
            $deferred = Invoke-MirrorReconcile @{GITLEAKS_BIN=$null; PATH=$withoutScanner; LOCALAPPDATA=$fixture}
            Assert-Mirror ($deferred.status -eq 'awaiting-review' -and $deferred.workerResult.publicMirrorCheck.status -eq 'skipped' -and
                $deferred.workerResult.publicMirrorCheck.summary -match 'Gitleaks unavailable') 'Missing scanner was not explicitly recorded.'
        }
        if ($Release) {
            # Development and the worker are clean. Only the release merge contains the finding.
            $bad = $flagged
            $hit = 'README.md:2 fixture-rule'
            $null = Invoke-MirrorGit $bare @('update-ref','refs/heads/release',$bad)
            $null = Invoke-MirrorGit $repository @('update-ref','refs/remotes/origin/release',$bad)
            [IO.File]::WriteAllText($readme, $notice)
            [IO.File]::AppendAllText((Join-Path $worker 'factory'), "# safe`n")
            $good = New-MirrorRevision $worker
            $safe = Submit-MirrorResult 'running' $good -WithPlan
            Assert-Mirror ($safe.status -eq 'awaiting-review' -and $safe.commit -eq $good) "Safe result failed: $($safe.error)"
            Assert-Mirror ($safe.workerResult.publicMirrorCheck.status -eq 'passed') 'Successful scan was not recorded.'
            Test-MirrorDirect $safe $bad
            Test-MirrorPr $safe $bad
            return
        }
        $denied = 'H' + 'R'
        $privateAddress = 'user' + '@inside.invalid'
        [IO.File]::WriteAllText($readme, "$notice$denied`n$denied`n$privateAddress`n")
        $bad = New-MirrorRevision $worker
        $hit = 'README.md:2 denied by policy line 22'
        $task = Submit-MirrorResult 'running' $bad
        Assert-Mirror ($task.status -eq 'failed' -and $task.error.Contains($hit) -and $task.resultRecordedAt -and -not $task.commit -and
            $task.error.Contains('README.md:3 denied by policy line 22') -and $task.error.Contains('README.md:4 denied by policy line 38') -and
            -not $task.error.Contains('inside.invalid')) `
            "Denied result entered $($task.status): $($task.error)"

        $task.status = 'awaiting-review'
        $task.error = $null
        $task.commit = $bad
        $task.workerResult = [pscustomobject]@{taskId=$id; status='completed'; commit=$bad; baseCommit=$base; tests=$checks}
        Save-MirrorTask $task
        $review = Join-Path $context.sessionsPath 'review.json'
        Write-FactoryJsonAtomic $review @{commit=$bad; verdict='approved'; summary='Fixture'
            humanCall=@{required=$true; reason='Fixture'; categories=@('factory-plugin'); plan='Local test'; risks=@('Regression'); rollback='Revert'}}
        $run = Invoke-MirrorScript 'record-review' @('-TaskId',$id,'-ReviewPath',$review)
        Assert-Mirror ($run.exitCode -ne 0 -and $run.output -match 'README.md:2' -and -not (Read-FactoryJson $context.statePath).tasks[0].review) "Review missed denial: $($run.output)"
        $report = Join-Path $context.sessionsPath 'checks.json'
        Write-FactoryJsonAtomic $report @{tests=$checks}
        $lease = Invoke-MirrorScript 'test-lease' @('-Action','acquire','-TaskId',$id,'-Phase','verify','-OwnerPid',"$PID")
        Assert-Mirror ($lease.exitCode -eq 0) $lease.output
        $token = ($lease.stdout | ConvertFrom-Json).token
        try {
            $run = Invoke-MirrorScript 'sync-task' @('-Action','finalize','-TaskId',$id,'-TestsPath',$report,'-LeaseToken',$token)
            Assert-Mirror ($run.exitCode -ne 0 -and $run.output -match 'README.md:2' -and (Test-Path -LiteralPath $report)) "Sync missed denial: $($run.output)"
        } finally { $null = Invoke-MirrorScript 'test-lease' @('-Action','release','-Token',$token) }
        Test-MirrorDirect $task
        Test-MirrorPr $task

        # Uncommitted operator edits must never supply executable code or policy.
        [IO.File]::WriteAllText((Join-Path $maintenance 'public_snapshot.py'), 'raise SystemExit(90)')
        [IO.File]::WriteAllText((Join-Path $maintenance 'publish-denylist.txt'), 'safe')
        [IO.File]::WriteAllText($readme, "${notice}safe`n")
        $good = New-MirrorRevision $worker
        $minimalPath = @($PSHOME, (Split-Path (Get-Command git).Source), [Environment]::SystemDirectory) -join [IO.Path]::PathSeparator
        $pending = Submit-MirrorResult 'running' $good @{PATH=$minimalPath}
        Assert-Mirror ($pending.status -eq 'blocked' -and -not $pending.resultRecordedAt -and $pending.error -match 'Python') "Missing interpreter consumed the event: $($pending.error)"
        $recovered = Invoke-MirrorReconcile
        Assert-Mirror ($recovered.status -eq 'awaiting-review' -and $recovered.commit -eq $good -and $recovered.resultRecordedAt) 'The pending event did not recover when Python returned.'
        foreach ($status in 'awaiting-review','held') {
            $accepted = Submit-MirrorResult $status $good
            Assert-Mirror ($accepted.status -eq 'awaiting-review' -and $accepted.commit -eq $good -and $accepted.resultRecordedAt) `
                "Lost $status result when the session closed: $($accepted.error)"
        }
        [IO.File]::AppendAllText((Join-Path $worker 'maintenance/public-files.txt'), "absent.md`n")
        $unlisted = Submit-MirrorResult 'running' (New-MirrorRevision $worker)
        Assert-Mirror ($unlisted.status -eq 'failed' -and $unlisted.error -match '1 missing') 'Candidate policy file was ignored.'
        [IO.File]::WriteAllText((Join-Path $worker 'maintenance/public-files.txt'), [IO.File]::ReadAllText((Join-Path $maintenance 'public-files.txt')))
        $checker = Join-Path $worker 'maintenance/public_snapshot.py'
        [IO.File]::WriteAllText($checker, 'raise SystemExit(0)')
        $changed = Submit-MirrorResult 'awaiting-review' (New-MirrorRevision $worker)
        Assert-Mirror ($changed.status -eq 'blocked' -and -not $changed.resultRecordedAt -and $changed.error -match 'maintenance/public_snapshot.py') 'Changed checker consumed a worker result.'
        $again = Invoke-MirrorReconcile
        Assert-Mirror ($again.status -eq 'blocked' -and -not $again.resultRecordedAt) 'An infrastructure failure was not retryable.'
        $null = Invoke-MirrorGit $worker @('rm','--','maintenance/public_snapshot.py')
        $removed = Submit-MirrorResult 'running' (New-MirrorRevision $worker)
        Assert-Mirror ($removed.status -eq 'blocked' -and -not $removed.resultRecordedAt -and $removed.error -match 'maintenance/public_snapshot.py') 'Removing the checker bypassed validation.'
    } finally {
        $env:GITLEAKS_BIN = $savedScanner
        $env:CLAUDE_FACTORY_HOME = $savedHome
        Write-Host "Mirror fixture: $fixture"
    }
}
Test-MirrorFixture
Test-MirrorFixture -Release
