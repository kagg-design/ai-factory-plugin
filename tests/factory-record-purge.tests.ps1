#requires -Version 7.6
# factory purge record <project-id>: only an old factory record without a
# repository and without a live process loses its runtime folder, and only
# that folder; each removal is recorded. Fixtures only.
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-record-purge-' + [Guid]::NewGuid().ToString('N'))
$plugin = Join-Path $fixtureRoot 'plugin'
$runtime = Join-Path $fixtureRoot 'runtime'
$outside = Join-Path $fixtureRoot 'not-a-repository'
$pwshPath = Get-FactoryPowerShellCommand
$previousHome = $env:CLAUDE_FACTORY_HOME

function Assert-Purge { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "purge record: $Message" } }
function Invoke-Factory {
    param([string[]]$Arguments)
    Push-Location $outside
    try { $output = & $pwshPath -NoProfile -File (Join-Path $plugin 'factory.ps1') @Arguments 2>&1 } finally { Pop-Location }
    return [pscustomobject]@{ exitCode = $LASTEXITCODE; text = $output -join [Environment]::NewLine }
}
function New-Record {
    param([string]$Key, [string]$Repo = 'old-shop', [hashtable]$Scheduler = @{ status = 'stopped' }, [object[]]$Tasks = @(), [string]$RuntimeHome = $runtime, [string]$State = '', [switch]$Recent)
    $directory = Join-Path $RuntimeHome "projects\$Key"
    New-Item -ItemType Directory -Path (Join-Path $directory 'events') -Force | Out-Null
    $text = if ($State) { $State } else { @{ version = 1; active = $false; paused = $false; scheduler = $Scheduler; tasks = $Tasks } | ConvertTo-Json -Depth 5 }
    [IO.File]::WriteAllText((Join-Path $directory 'state.json'), $text)
    [IO.File]::WriteAllText((Join-Path $directory 'config.json'), (@{ repo = $Repo; orchestrator = @{ name = "Old $Key" } } | ConvertTo-Json -Depth 5))
    [IO.File]::WriteAllText((Join-Path $directory 'events\events.jsonl'), "{}`n")
    # Old unless -Recent: a recent record without a recorded repository needs -Force.
    if (-not $Recent) { (Get-Item -LiteralPath (Join-Path $directory 'state.json')).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-30) }
    return $directory
}

try {
    New-Item -ItemType Directory -Path $plugin, $outside -Force | Out-Null
    foreach ($name in @('scripts', 'resources')) { Copy-Item -LiteralPath (Join-Path $PluginRoot $name) -Destination $plugin -Recurse }
    foreach ($name in @('config.default.json', 'factory.ps1', 'MANIFEST.json')) { Copy-Item -LiteralPath (Join-Path $PluginRoot $name) -Destination $plugin }
    $env:CLAUDE_FACTORY_HOME = $runtime
    $old = New-Record -Key 'old-shop-0a1b2c3d'
    $busy = New-Record -Key 'busy-shop-0a1b2c3d'
    $self = [pscustomobject]@{ pid = $PID; processStartTimeUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o') }
    Write-FactoryJsonAtomic -Path (Join-Path $busy 'factory-lock-owner.json') -Value ([pscustomobject]@{ pid = $PID; processStartTimeUtc = $self.processStartTimeUtc; caller = 'test' })
    # Each live part the runtime's own migration guard checks, and unreadable owner files.
    $scheduled = New-Record -Key 'sched-shop-0a1b2c3d' -Scheduler @{ status = 'running'; pid = $PID; processStartTimeUtc = $self.processStartTimeUtc }
    $working = New-Record -Key 'worker-shop-0a1b2c3d' -Tasks @(@{ id = '7'; title = 'Busy'; status = 'running'; backgroundSession = @{ id = 'session-7'; state = 'working'; runtime = 'claude' } })
    $launching = New-Record -Key 'launch-shop-0a1b2c3d' -Tasks @(@{ id = '8'; title = 'Starting'; status = 'queued'; launchProcessId = $PID; launchProcessStartTimeUtc = $self.processStartTimeUtc })
    $codex = New-Record -Key 'codex-shop-0a1b2c3d' -Tasks @(@{ id = '6'; title = 'Codex'; status = 'running'; backgroundSession = @{ id = 'session-6'; state = 'working'; runtime = 'codex'; processId = $PID; processStartTimeUtc = $self.processStartTimeUtc } })
    $recentBusy = New-Record -Key 'recentbusy-shop-0a1b2c3d' -Recent -Tasks @(@{ id = '4'; title = 'Busy'; status = 'running' })
    $asking = New-Record -Key 'ask-shop-0a1b2c3d' -Tasks @(@{ id = '2'; title = 'Asking'; status = 'awaiting-input' })
    # A planning task refuses it even without a recorded session or launcher, as a runtime move does.
    $planning = New-Record -Key 'plan-shop-0a1b2c3d' -Tasks @(@{ id = '5'; title = 'Planning'; status = 'planning' })
    $previewing = New-Record -Key 'preview-shop-0a1b2c3d'
    Write-FactoryJsonAtomic -Path (Join-Path $previewing 'preview.json') -Value ([pscustomobject]@{ taskId = '9'; app = $null; assets = $self })
    $unreadablePreview = New-Record -Key 'badpreview-shop-0a1b2c3d'
    [IO.File]::WriteAllText((Join-Path $unreadablePreview 'preview.json'), '{ not json')
    $leased = New-Record -Key 'lease-shop-0a1b2c3d'
    Write-FactoryJsonAtomic -Path (Join-Path $leased 'test-lease.json') -Value ([pscustomobject]@{ holder = [pscustomobject]@{ taskId = '3'; token = 'lease-token' } })
    $broken = New-Record -Key 'broken-shop-0a1b2c3d' -State '{ "tasks": ['
    $fresh = New-Record -Key 'fresh-shop-0a1b2c3d' -Recent
    # The same record in the legacy home of the plugin checkout, in another case.
    $twin = New-Record -Key 'twin-shop-0a1b2c3d'
    $legacy = Join-Path $plugin 'runtime'
    $twinLegacy = New-Record -Key 'TWIN-SHOP-0a1b2c3d' -RuntimeHome $legacy
    # A record only in the plugin checkout's runtime folder, which its repository protects.
    $legacyOnly = New-Record -Key 'legacy-shop-0a1b2c3d' -RuntimeHome $legacy
    # A junction in the projects folder is never a record, and its target survives.
    $elsewhere = Join-Path $fixtureRoot 'elsewhere'
    $null = New-Record -Key 'elsewhere' -RuntimeHome $fixtureRoot
    New-Item -ItemType Junction -Path (Join-Path $runtime 'projects\junction-shop-0a1b2c3d') -Target (Join-Path $fixtureRoot 'projects\elsewhere') | Out-Null
    # A junction inside a record points outside: removal takes the link, not the target.
    $keepOutside = Join-Path $fixtureRoot 'outside-target'
    New-Item -ItemType Directory -Path $keepOutside -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $keepOutside 'keep.txt'), 'keep')
    New-Item -ItemType Junction -Path (Join-Path $old 'linked') -Target $keepOutside | Out-Null
    # A live factory: its repository exists.
    $repository = Join-Path $fixtureRoot 'live-shop'
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git init --quiet $repository
    $live = (& (Join-Path $plugin 'scripts\project-context.ps1') -Repository $repository -Initialize) | ConvertFrom-Json -DateKind String
    Write-FactoryJsonAtomic -Path (Join-Path $live.projectData 'orchestrator-session.json') -Value ([pscustomobject]@{ version = 1; repositoryRoot = $live.repositoryRoot })
    # A recent factory whose repository reads as missing, as on an unplugged drive.
    $unplugged = Join-Path $fixtureRoot 'unplugged-shop'
    New-Item -ItemType Directory -Path $unplugged -Force | Out-Null
    & git init --quiet $unplugged
    $missing = (& (Join-Path $plugin 'scripts\project-context.ps1') -Repository $unplugged -Initialize) | ConvertFrom-Json -DateKind String
    Write-FactoryJsonAtomic -Path (Join-Path $missing.projectData 'orchestrator-session.json') -Value ([pscustomobject]@{ version = 1; repositoryRoot = $missing.repositoryRoot })
    Remove-Item -LiteralPath $unplugged -Recurse -Force

    # The status document names the configured repo of every entry.
    $status = Invoke-Factory -Arguments @('status', '--json', '--all')
    Assert-Purge ($status.exitCode -eq 0) "status failed: $($status.text)"
    $document = $status.text | ConvertFrom-Json -DateKind String
    $entry = @($document.projects | Where-Object projectId -eq 'old-shop-0a1b2c3d')[0]
    Assert-Purge ($entry.orphaned -and $entry.configRepo -ceq 'old-shop' -and $entry.freshness.stateWrittenAt) "status entry: $($entry | ConvertTo-Json -Compress -Depth 3)"

    # It says which old records the ledger still records as active.
    $activity = 'old-shop-0a1b2c3d', 'worker-shop-0a1b2c3d', $live.projectKey | ForEach-Object { $key = $_; "$(@($document.projects | Where-Object projectId -eq $key)[0].recordedActive)" }
    Assert-Purge (($activity -join '|') -ceq 'False|True|' -and @($document.machine.shadowedProjects)[0].recordedActive -eq $false) "recorded activity: $($activity -join '|') / $($document.machine.shadowedProjects | ConvertTo-Json -Compress)"

    # A preview removes nothing and says what would go.
    $preview = Invoke-Factory -Arguments @('purge', 'record', 'old-shop-0a1b2c3d', '--json')
    Assert-Purge ($preview.exitCode -eq 0) "preview failed: $($preview.text)"
    $shown = $preview.text | ConvertFrom-Json -DateKind String
    Assert-Purge (-not $shown.removed -and $shown.projectData -ieq $old -and $shown.runtimeHome -ieq $runtime -and $shown.configRepo -ceq 'old-shop' -and
        $shown.orphanReason -ceq 'repository-unknown' -and $shown.title -ceq 'Old old-shop-0a1b2c3d' -and $shown.command -ceq 'factory purge record old-shop-0a1b2c3d -Yes') "preview: $($preview.text)"
    Assert-Purge (Test-Path -LiteralPath $old) 'the preview removed the folder.'
    $text = Invoke-Factory -Arguments @('purge', 'record', 'old-shop-0a1b2c3d')
    Assert-Purge ($text.exitCode -eq 0 -and $text.text.Contains("Runtime folder: $old") -and $text.text.Contains('Nothing was removed.')) "text preview: $($text.text)"

    # Refusals: a live factory, a live process, an unreadable record, an unknown or unsafe ID, an extra argument.
    foreach ($case in @(
        @{ arguments = @('purge', 'record', $live.projectKey, '-Yes'); pattern = 'is a live factory'; keep = $live.projectData }
        @{ arguments = @('purge', 'record', 'busy-shop-0a1b2c3d', '-Yes'); pattern = 'the state lock owner (PID'; keep = $busy }
        @{ arguments = @('purge', 'record', 'sched-shop-0a1b2c3d', '-Yes'); pattern = 'the scheduler (PID'; keep = $scheduled }
        @{ arguments = @('purge', 'record', 'worker-shop-0a1b2c3d', '-Yes'); pattern = 'task 7 is recorded as running, the worker session of task 7 is recorded as active. No live process was found'; keep = $working }
        @{ arguments = @('purge', 'record', 'codex-shop-0a1b2c3d', '-Force', '-Yes'); pattern = 'the session process of task 6'; keep = $codex }
        @{ arguments = @('purge', 'record', 'launch-shop-0a1b2c3d', '-Force', '-Yes'); pattern = 'the launch process of task 8'; keep = $launching }
        @{ arguments = @('purge', 'record', 'recentbusy-shop-0a1b2c3d', '-Force', '-Yes'); pattern = "task 4 is recorded as running, and its state was written within 7 days"; keep = $recentBusy }
        @{ arguments = @('purge', 'record', 'ask-shop-0a1b2c3d', '-Yes'); pattern = 'task 2 is recorded as awaiting-input'; keep = $asking }
        @{ arguments = @('purge', 'record', 'launch-shop-0a1b2c3d', '-Yes'); pattern = 'the launch process of task 8'; keep = $launching }
        @{ arguments = @('purge', 'record', 'plan-shop-0a1b2c3d', '-Yes'); pattern = 'task 5 is recorded as planning'; keep = $planning }
        @{ arguments = @('purge', 'record', 'preview-shop-0a1b2c3d', '-Yes'); pattern = 'the browser preview (PID'; keep = $previewing }
        @{ arguments = @('purge', 'record', 'badpreview-shop-0a1b2c3d', '-Yes'); pattern = 'preview.json cannot be read'; keep = $unreadablePreview }
        @{ arguments = @('purge', 'record', 'lease-shop-0a1b2c3d', '-Yes'); pattern = 'the test-lane holder'; keep = $leased }
        @{ arguments = @('purge', 'record', 'broken-shop-0a1b2c3d', '-Yes'); pattern = 'its state cannot be read'; keep = $broken }
        @{ arguments = @('purge', 'record', 'junction-shop-0a1b2c3d', '-Yes'); pattern = "No factory record 'junction-shop-0a1b2c3d'"; keep = (Join-Path $fixtureRoot 'projects\elsewhere\state.json') }
        @{ arguments = @('purge', 'record', 'OLD-SHOP-0A1B2C3D', '-Yes'); pattern = "No factory record 'OLD-SHOP-0A1B2C3D'"; keep = $old }
        @{ arguments = @('purge', 'record', 'old-shop-0a1b2c3d.', '-Yes'); pattern = 'Refusing project ID'; keep = $old }
        @{ arguments = @('purge', 'record', 'nope-00000000', '-Yes'); pattern = "No factory record 'nope-00000000'"; keep = $old }
        @{ arguments = @('purge', 'record', '..\runtime', '-Yes'); pattern = 'Refusing project ID'; keep = $old }
        @{ arguments = @('purge', 'record', 'old-shop-0a1b2c3d', 'extra', '-Yes'); pattern = 'Use: factory purge record'; keep = $old }
        @{ arguments = @('purge', 'record', 'old-shop-0a1b2c3d', '-Yes', '-Keep'); pattern = 'Use: factory purge record'; keep = $old }
        @{ arguments = @('purge', 'record', 'old-shop-0a1b2c3d', '-ExpectedFolder', $busy, '-Yes'); pattern = "the confirmed folders $busy are not its runtime folders $old"; keep = $old }
        @{ arguments = @('purge', 'record', 'old-shop-0a1b2c3d', '-ExpectedFolder', $old, '-ExpectedFolder', $busy, '-Yes'); pattern = "the confirmed folders $old; $busy are not its runtime folders $old"; keep = $old }
        @{ arguments = @('purge', 'record', 'old-shop-0a1b2c3d', '-ExpectedFolder', '-Yes'); pattern = 'Use: factory purge record'; keep = $old }
        @{ arguments = @('purge', 'record', 'fresh-shop-0a1b2c3d', '-Yes'); pattern = 'written within 7 days'; keep = $fresh }
        @{ arguments = @('purge', 'record', $missing.projectKey, '-Yes'); pattern = 'written within 7 days'; keep = $missing.projectData }
        @{ arguments = @('purge', 'record', 'legacy-shop-0a1b2c3d', '-Yes'); pattern = "$legacyOnly is in the runtime folder of a plugin checkout ($legacy)"; keep = $legacyOnly }
        @{ arguments = @('purge', 'record', 'twin-shop-0a1b2c3d', '-AllCopies', '-ExpectedFolder', $twin, '-IncludePluginRuntime', '-Yes'); pattern = "are not its runtime folders $twin; $twinLegacy"; keep = $twinLegacy }
        @{ arguments = @('purge', 'record', 'twin-shop-0a1b2c3d', '-Yes'); pattern = "hold 2 copies of this record: $twin (runtime home $runtime); $twinLegacy (runtime home $legacy)"; keep = $twinLegacy }
    )) {
        $refused = Invoke-Factory -Arguments $case.arguments
        Assert-Purge ($refused.exitCode -ne 0 -and $refused.text -match [regex]::Escape($case.pattern)) "$($case.arguments -join ' ') was not refused: $($refused.text)"
        Assert-Purge (Test-Path -LiteralPath $case.keep) "$($case.arguments -join ' ') removed $($case.keep)."
    }
    Assert-Purge (-not (Test-Path -LiteralPath (Join-Path $runtime 'removed-records.jsonl'))) 'a refusal was recorded as a removal.'

    # An abandoned record whose task stays running: the preview names -Force, which removes it.
    $workingPreview = (Invoke-Factory -Arguments @('purge', 'record', 'worker-shop-0a1b2c3d', '--json')).text | ConvertFrom-Json -DateKind String
    Assert-Purge ($workingPreview.needsForce -and $workingPreview.forceReason -match "'factory stop' cannot run" -and @($workingPreview.copies[0].recordedActive).Count -eq 2 -and
        $workingPreview.command -ceq 'factory purge record worker-shop-0a1b2c3d -Force -Yes') "recorded-as-running preview: $($workingPreview | ConvertTo-Json -Compress -Depth 4)"
    $workingGone = Invoke-Factory -Arguments @('purge', 'record', 'worker-shop-0a1b2c3d', '-Force', '-Yes')
    Assert-Purge ($workingGone.exitCode -eq 0 -and -not (Test-Path -LiteralPath $working)) "-Force did not remove the abandoned record: $($workingGone.text)"
    Remove-Item -LiteralPath (Join-Path $runtime 'removed-records.jsonl')

    # A recent record without a recorded repository: the preview says why -Force is needed.
    $freshPreview = (Invoke-Factory -Arguments @('purge', 'record', 'fresh-shop-0a1b2c3d', '--json')).text | ConvertFrom-Json -DateKind String
    Assert-Purge ($freshPreview.needsForce -and $freshPreview.forceReason -match 'may still be a live factory' -and $freshPreview.copies[0].recentlyWritten -and
        $freshPreview.command -ceq 'factory purge record fresh-shop-0a1b2c3d -Force -Yes') "recent preview: $($freshPreview | ConvertTo-Json -Compress -Depth 4)"
    $forced = Invoke-Factory -Arguments @('purge', 'record', 'fresh-shop-0a1b2c3d', '-Force', '-Yes')
    Assert-Purge ($forced.exitCode -eq 0 -and -not (Test-Path -LiteralPath $fresh)) "-Force did not remove the recent record: $($forced.text)"
    Remove-Item -LiteralPath (Join-Path $runtime 'removed-records.jsonl')
    # A repository that reads as missing needs -Force as well when the state is recent.
    $missingPreview = (Invoke-Factory -Arguments @('purge', 'record', $missing.projectKey, '--json')).text | ConvertFrom-Json -DateKind String
    Assert-Purge ($missingPreview.orphanReason -ceq 'repository-missing' -and $missingPreview.needsForce -and $missingPreview.forceReason -match 'unplugged or unmapped') "missing-repository preview: $($missingPreview | ConvertTo-Json -Compress -Depth 4)"

    # A copy in the plugin checkout's runtime folder: the preview says so, -IncludePluginRuntime removes it.
    $legacyPreview = (Invoke-Factory -Arguments @('purge', 'record', 'legacy-shop-0a1b2c3d', '--json')).text | ConvertFrom-Json -DateKind String
    Assert-Purge ($legacyPreview.needsPluginRuntime -and @($legacyPreview.pluginRuntimeFolders) -join '|' -ieq $legacyOnly -and $legacyPreview.copies[0].pluginRuntime -and
        $legacyPreview.command -ceq 'factory purge record legacy-shop-0a1b2c3d -IncludePluginRuntime -Yes') "plugin runtime preview: $($legacyPreview | ConvertTo-Json -Compress -Depth 4)"
    $legacyGone = Invoke-Factory -Arguments @('purge', 'record', 'legacy-shop-0a1b2c3d', '-IncludePluginRuntime', '-Yes')
    Assert-Purge ($legacyGone.exitCode -eq 0 -and -not (Test-Path -LiteralPath $legacyOnly)) "-IncludePluginRuntime did not remove the record: $($legacyGone.text)"
    Remove-Item -LiteralPath (Join-Path $legacy 'removed-records.jsonl')

    # -AllCopies shows every copy, refuses while any copy is live, then removes every copy.
    $twinPreview = (Invoke-Factory -Arguments @('purge', 'record', 'twin-shop-0a1b2c3d', '-AllCopies', '--json')).text | ConvertFrom-Json -DateKind String
    Assert-Purge (@($twinPreview.copies.projectData) -join '|' -ieq "$twin|$twinLegacy" -and $twinPreview.command -ceq 'factory purge record twin-shop-0a1b2c3d -AllCopies -IncludePluginRuntime -Yes') "all-copies preview: $($twinPreview | ConvertTo-Json -Compress -Depth 4)"
    $twinText = (Invoke-Factory -Arguments @('purge', 'record', 'twin-shop-0a1b2c3d', '-AllCopies')).text
    Assert-Purge ($twinText.Contains("Runtime folder: $twin") -and $twinText.Contains("Runtime folder: $twinLegacy")) "all-copies text preview: $twinText"
    Write-FactoryJsonAtomic -Path (Join-Path $twinLegacy 'preview.json') -Value ([pscustomobject]@{ app = $self })
    $twinLive = Invoke-Factory -Arguments @('purge', 'record', 'twin-shop-0a1b2c3d', '-AllCopies', '-Yes')
    Assert-Purge ($twinLive.exitCode -ne 0 -and $twinLive.text -match "the copy $([regex]::Escape($twinLegacy)) of 'twin-shop-0a1b2c3d'.*browser preview" -and (Test-Path -LiteralPath $twin) -and (Test-Path -LiteralPath $twinLegacy)) "a live copy did not stop -AllCopies: $($twinLive.text)"
    Remove-Item -LiteralPath (Join-Path $twinLegacy 'preview.json')
    $twinPlugin = Invoke-Factory -Arguments @('purge', 'record', 'twin-shop-0a1b2c3d', '-AllCopies', '-Yes')
    Assert-Purge ($twinPlugin.exitCode -ne 0 -and $twinPlugin.text -match 'add -IncludePluginRuntime' -and (Test-Path -LiteralPath $twin) -and (Test-Path -LiteralPath $twinLegacy)) "the legacy copy did not need -IncludePluginRuntime: $($twinPlugin.text)"
    # A copy that cannot move puts the copy moved before it back: both stay, nothing is recorded.
    $twinArguments = @('purge', 'record', 'twin-shop-0a1b2c3d', '-AllCopies', '-ExpectedFolder', $twinLegacy, '-ExpectedFolder', $twin, '-IncludePluginRuntime', '-Yes')
    $held = [IO.File]::Open((Join-Path $twinLegacy 'config.json'), 'Open', 'Read', 'Read')
    try { $rolledBack = Invoke-Factory -Arguments $twinArguments } finally { $held.Dispose() }
    Assert-Purge ($rolledBack.exitCode -ne 0 -and $rolledBack.text -match "folder $([regex]::Escape($twinLegacy)) could not be moved aside.*Nothing was removed" -and
        (Test-Path -LiteralPath (Join-Path $twin 'state.json')) -and (Test-Path -LiteralPath (Join-Path $twinLegacy 'state.json'))) "the rollback did not restore every copy: $($rolledBack.text)"
    Assert-Purge (-not @(Get-ChildItem -LiteralPath (Join-Path $runtime 'projects'), (Join-Path $legacy 'projects') -Directory -Force -Filter '.removing-*').Count -and
        -not (Test-Path -LiteralPath (Join-Path $runtime 'removed-records.jsonl'))) 'the rollback left a hidden copy or a record of a removal.'
    $twinGone = Invoke-Factory -Arguments ($twinArguments + '--json')
    Assert-Purge ($twinGone.exitCode -eq 0 -and -not (Test-Path -LiteralPath $twin) -and -not (Test-Path -LiteralPath $twinLegacy)) "-AllCopies did not remove every copy: $($twinGone.text)"
    $legacyLog = @(Get-Content -LiteralPath (Join-Path $legacy 'removed-records.jsonl') | ForEach-Object { $_ | ConvertFrom-Json -DateKind String })
    Assert-Purge ($legacyLog.Count -eq 2 -and $legacyLog[1].event -ceq 'removed' -and $legacyLog[1].projectData -ieq $twinLegacy -and $legacyLog[1].allCopies -and $legacyLog[1].includePluginRuntime) "legacy log: $($legacyLog | ConvertTo-Json -Compress)"
    # Every copy moved aside is recorded before the first deletion.
    $twinLog = @(Get-Content -LiteralPath (Join-Path $runtime 'removed-records.jsonl') | ForEach-Object { $_ | ConvertFrom-Json -DateKind String })
    Assert-Purge ([DateTime]::Parse($legacyLog[0].removedAt) -le [DateTime]::Parse($twinLog[1].removedAt) -and $legacyLog[0].hiddenPath) "a copy was recorded after a deletion: $($legacyLog | ConvertTo-Json -Compress) / $($twinLog | ConvertTo-Json -Compress)"
    Remove-Item -LiteralPath (Join-Path $runtime 'removed-records.jsonl')

    # An open file keeps the folder from being moved aside: nothing is removed or recorded.
    $held = [IO.File]::Open((Join-Path $old 'config.json'), 'Open', 'Read', 'Read')
    try { $blocked = Invoke-Factory -Arguments @('purge', 'record', 'old-shop-0a1b2c3d', '-Yes') } finally { $held.Dispose() }
    Assert-Purge ($blocked.exitCode -ne 0 -and $blocked.text -match 'could not be moved aside' -and (Test-Path -LiteralPath (Join-Path $old 'state.json'))) "an open file did not stop the removal: $($blocked.text)"
    Assert-Purge (-not (Test-Path -LiteralPath (Join-Path $runtime 'removed-records.jsonl'))) 'a refused move was recorded.'

    # A leftover of an earlier run waits until a removal was checked, and one
    # whose record's lock another command holds is skipped and reported.
    $heldLeftover = Join-Path $runtime 'projects\.removing-held-shop-0a1b2c3d-20261201-000000-000'
    New-Item -ItemType Directory -Path $heldLeftover -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $heldLeftover 'state.json'), '{}')
    $refusedFirst = Invoke-Factory -Arguments @('purge', 'record', 'nope-00000000', '-Yes')
    Assert-Purge ($refusedFirst.exitCode -ne 0 -and (Test-Path -LiteralPath $heldLeftover)) "a refused removal finished a leftover: $($refusedFirst.text)"
    $otherRun = Enter-FactoryMutex -ProjectKey 'held-shop-0a1b2c3d' -TimeoutMilliseconds 1000
    try {
        # -Yes removes exactly that folder and records it.
        $removed = Invoke-Factory -Arguments @('purge', 'record', 'old-shop-0a1b2c3d', '-Yes', '--json')
    } finally { Exit-FactoryMutex -Mutex $otherRun }
    Assert-Purge ($removed.exitCode -eq 0) "removal failed: $($removed.text)"
    $result = $removed.text | ConvertFrom-Json -DateKind String
    Assert-Purge ($result.removed -and $result.removedAt -and $result.hiddenPath -and -not (Test-Path -LiteralPath $old) -and -not (Test-Path -LiteralPath $result.hiddenPath)) "removal: $($removed.text)"
    Assert-Purge ((Test-Path -LiteralPath (Join-Path $heldLeftover 'state.json')) -and @($result.leftoversSkipped).Count -eq 1 -and $result.leftoversSkipped[0].path -ceq $heldLeftover -and
        $result.leftoversSkipped[0].reason -match 'state lock' -and -not @($result.leftoversRemoved).Count) "a leftover under another run's lock was touched: $($removed.text)"
    Assert-Purge ((Test-Path -LiteralPath $busy) -and (Test-Path -LiteralPath $live.projectData) -and (Test-Path -LiteralPath $repository)) 'another folder was removed.'
    Assert-Purge ((Get-Content -LiteralPath (Join-Path $keepOutside 'keep.txt') -Raw) -ceq 'keep') 'the target of a junction inside the record was removed.'
    $log = @(Get-Content -LiteralPath (Join-Path $runtime 'removed-records.jsonl') | ForEach-Object { $_ | ConvertFrom-Json -DateKind String })
    Assert-Purge ($log.Count -eq 2 -and @($log.event) -join ',' -ceq 'removing,removed' -and $log[1].projectId -ceq 'old-shop-0a1b2c3d' -and $log[1].actor -ceq 'operator' -and
        $log[1].projectData -ieq $old -and $log[1].configRepo -ceq 'old-shop' -and $log[0].hiddenPath -ceq $result.hiddenPath) "log: $($log | ConvertTo-Json -Compress)"
    $after = (Invoke-Factory -Arguments @('status', '--json', '--all')).text | ConvertFrom-Json -DateKind String
    Assert-Purge (-not @($after.projects | Where-Object projectId -eq 'old-shop-0a1b2c3d').Count) 'the removed record is still listed.'
    $again = Invoke-Factory -Arguments @('purge', 'record', 'old-shop-0a1b2c3d', '-Yes')
    Assert-Purge ($again.exitCode -ne 0 -and $again.text -match 'No factory record') "a second removal was not refused: $($again.text)"

    # A deletion that fails after the move: the hidden folder stays, is recorded and named.
    $stuck = New-Record -Key 'stuck-shop-0a1b2c3d'
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    foreach ($deny in @(@{ path = (Join-Path $stuck 'events\events.jsonl'); right = 'Delete' }, @{ path = (Join-Path $stuck 'events'); right = 'DeleteSubdirectoriesAndFiles' })) {
        $acl = Get-Acl -LiteralPath $deny.path
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($me, $deny.right, 'Deny'))
        Set-Acl -LiteralPath $deny.path -AclObject $acl
    }
    $failed = Invoke-Factory -Arguments @('purge', 'record', 'stuck-shop-0a1b2c3d', '-Yes')
    $stuckHidden = @(Get-ChildItem -LiteralPath (Join-Path $runtime 'projects') -Directory -Force -Filter '.removing-stuck-shop-0a1b2c3d-*' | ForEach-Object { $_.FullName })
    Assert-Purge ($failed.exitCode -ne 0 -and $failed.text -match 'could not be removed completely' -and $stuckHidden.Count -eq 1 -and $failed.text.Contains("Still hidden: $($stuckHidden[0])") -and
        -not (Test-Path -LiteralPath $stuck)) "a failed deletion was not reported: $($failed.text)"
    $stuckLog = @(Get-Content -LiteralPath (Join-Path $runtime 'removed-records.jsonl') | ForEach-Object { $_ | ConvertFrom-Json -DateKind String } | Where-Object projectId -ceq 'stuck-shop-0a1b2c3d')
    Assert-Purge (@($stuckLog.event) -join ',' -ceq 'removing,failed' -and $stuckLog[1].hiddenPath -ceq $stuckHidden[0] -and $stuckLog[1].error) "the failed deletion was not recorded: $($stuckLog | ConvertTo-Json -Compress)"
    & icacls $stuckHidden[0] /reset /T /Q | Out-Null
    $retried = (Invoke-Factory -Arguments @('purge', 'record', 'stuck-shop-0a1b2c3d', '-Yes', '--json')).text | ConvertFrom-Json -DateKind String
    Assert-Purge ($retried.removed -and @($retried.leftoversRemoved) -contains $stuckHidden[0] -and @($retried.leftoversRemoved) -contains $heldLeftover -and
        -not (Test-Path -LiteralPath $stuckHidden[0]) -and -not (Test-Path -LiteralPath $heldLeftover)) "a later run did not finish the leftovers: $($retried | ConvertTo-Json -Compress -Depth 4)"

    # A removal that stopped halfway left a hidden folder: status skips it, a later run finishes it.
    $leftover = Join-Path $runtime 'projects\.removing-gone-shop-0a1b2c3d-20261201-000000-000'
    New-Item -ItemType Directory -Path (Join-Path $leftover 'events') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $leftover 'events\events.jsonl'), "{}`n")
    $listed = (Invoke-Factory -Arguments @('status', '--json', '--all')).text | ConvertFrom-Json -DateKind String
    Assert-Purge (-not @($listed.projects | Where-Object projectId -like '*gone-shop*').Count) 'status lists a leftover.'
    $finish = Invoke-Factory -Arguments @('purge', 'record', 'gone-shop-0a1b2c3d', '-Yes', '--json')
    $finished = $finish.text | ConvertFrom-Json -DateKind String
    Assert-Purge ($finish.exitCode -eq 0 -and $finished.removed -and @($finished.leftoversRemoved) -contains $leftover -and -not (Test-Path -LiteralPath $leftover)) "the leftover was not finished: $($finish.text)"
    $logged = @(Get-Content -LiteralPath (Join-Path $runtime 'removed-records.jsonl') | ForEach-Object { $_ | ConvertFrom-Json -DateKind String })[-1]
    Assert-Purge ($logged.leftover -and $logged.hiddenPath -ceq $leftover) "the leftover was not recorded: $($logged | ConvertTo-Json -Compress)"

    # With -ExpectedFolder another record's leftover is only reported; without
    # -IncludePluginRuntime so is one in a plugin checkout's runtime folder.
    $newLeftover = {
        param([string]$RuntimeHome, [string]$Key)
        $path = Join-Path $RuntimeHome "projects\.removing-$Key-20261201-000000-000"
        New-Item -ItemType Directory -Path $path -Force | Out-Null
        return $path
    }
    $mainLeft = & $newLeftover $runtime 'main-left-0a1b2c3d'
    $pluginLeft = & $newLeftover $legacy 'plugin-left-0a1b2c3d'
    $confirmed = New-Record -Key 'confirmed-shop-0a1b2c3d'
    $own = & $newLeftover $runtime 'confirmed-shop-0a1b2c3d'
    $scoped = (Invoke-Factory -Arguments @('purge', 'record', 'confirmed-shop-0a1b2c3d', '-ExpectedFolder', $confirmed, '-Yes', '--json')).text | ConvertFrom-Json -DateKind String
    Assert-Purge ($scoped.removed -and @($scoped.leftoversRemoved) -join '|' -ceq $own -and (Test-Path -LiteralPath $mainLeft) -and (Test-Path -LiteralPath $pluginLeft) -and
        @($scoped.leftoversSkipped.path) -join '|' -ceq "$mainLeft|$pluginLeft") "-ExpectedFolder did not limit the leftovers: $($scoped | ConvertTo-Json -Compress -Depth 4)"
    $null = New-Record -Key 'sweep-shop-0a1b2c3d'
    $sweepPreview = (Invoke-Factory -Arguments @('purge', 'record', 'sweep-shop-0a1b2c3d', '--json')).text | ConvertFrom-Json -DateKind String
    Assert-Purge (@($sweepPreview.leftovers) -join '|' -ceq $mainLeft -and @($sweepPreview.leftoversSkipped.path) -join '|' -ceq $pluginLeft) "leftover preview: $($sweepPreview | ConvertTo-Json -Compress -Depth 4)"
    $swept = (Invoke-Factory -Arguments @('purge', 'record', 'sweep-shop-0a1b2c3d', '-Yes', '--json')).text | ConvertFrom-Json -DateKind String
    Assert-Purge (@($swept.leftoversRemoved) -join '|' -ceq $mainLeft -and (Test-Path -LiteralPath $pluginLeft) -and $swept.leftoversSkipped[0].reason -match 'needs -IncludePluginRuntime') "a plugin leftover was finished: $($swept | ConvertTo-Json -Compress -Depth 4)"
    $null = New-Record -Key 'sweep-shop-0a1b2c3d'
    $sweptPlugin = (Invoke-Factory -Arguments @('purge', 'record', 'sweep-shop-0a1b2c3d', '-IncludePluginRuntime', '-Yes', '--json')).text | ConvertFrom-Json -DateKind String
    Assert-Purge (@($sweptPlugin.leftoversRemoved) -join '|' -ceq $pluginLeft -and -not (Test-Path -LiteralPath $pluginLeft)) "-IncludePluginRuntime did not finish the leftover: $($sweptPlugin | ConvertTo-Json -Compress -Depth 4)"

    # A leftover that another run finished meanwhile counts as finished.
    . (Join-Path $PluginRoot 'scripts\factory-status-json.ps1')
    . (Join-Path $PluginRoot 'scripts\factory-record-purge.ps1')
    $missingLeftover = [pscustomobject]@{ runtimeHome = $runtime; path = (Join-Path $runtime 'projects\.removing-raced-shop-0a1b2c3d-20261201-000000-000'); projectKey = 'raced-shop-0a1b2c3d' }
    $raced = Complete-FactoryRecordPurgeLeftovers -Leftovers @($missingLeftover) -PluginRoot $plugin -ProjectId 'raced-shop-0a1b2c3d'
    Assert-Purge (@($raced.finished) -join '|' -ceq $missingLeftover.path -and -not @($raced.skipped).Count) "a missing leftover was not finished: $($raced | ConvertTo-Json -Compress -Depth 4)"

    # A log that cannot be written: nothing is deleted and the hidden folder is named.
    $unlogged = New-Record -Key 'unlogged-shop-0a1b2c3d'
    Remove-Item -LiteralPath (Join-Path $runtime 'removed-records.jsonl')
    New-Item -ItemType Directory -Path (Join-Path $runtime 'removed-records.jsonl') | Out-Null
    $noLog = Invoke-Factory -Arguments @('purge', 'record', 'unlogged-shop-0a1b2c3d', '-Yes')
    $unloggedHidden = @(Get-ChildItem -LiteralPath (Join-Path $runtime 'projects') -Directory -Force -Filter '.removing-unlogged-shop-0a1b2c3d-*' | ForEach-Object { $_.FullName })
    Assert-Purge ($noLog.exitCode -ne 0 -and -not (Test-Path -LiteralPath $unlogged) -and $unloggedHidden.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $unloggedHidden[0] 'state.json')) -and
        $noLog.text.Contains("stay hidden: $($unloggedHidden[0])")) "a failed log append did not name the hidden folder: $($noLog.text)"
    Write-Output 'Factory record purge regressions passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
    if (Test-Path -LiteralPath $fixtureRoot) { & icacls $fixtureRoot /reset /T /Q 2>&1 | Out-Null }
    Remove-Item -LiteralPath $fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
}
