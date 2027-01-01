#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

. (Join-Path $PSScriptRoot 'test-executable.ps1')
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-status-json-' + [Guid]::NewGuid().ToString('N'))
# A plugin copy owns its legacy runtime home, so both homes are fixtures.
$plugin = Join-Path $fixtureRoot 'plugin'
$runtime = Join-Path $fixtureRoot 'runtime'
$legacy = Join-Path $plugin 'runtime'
$lockProbe = Join-Path $fixtureRoot 'lock-probe.txt'
$fakeRuntime = Join-Path $fixtureRoot 'status-runtime.exe'
$pwshPath = Get-FactoryPowerShellCommand
$previousHome = $env:CLAUDE_FACTORY_HOME
$previousRows = $env:FACTORY_STATUS_TEST_ROWS
$previousProbe = $env:FACTORY_STATUS_TEST_LOCK_PROBE

function Assert-Json { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "status --json: $Message" } }
function New-JsonFixtureProject {
    param([string]$Name, [object[]]$Tasks, [int]$Concurrency, $Scheduler, [bool]$Active, [bool]$Paused = $false, [hashtable]$Config = @{})
    $repository = Join-Path $fixtureRoot $Name
    New-Item -ItemType Directory -Path $repository -Force | Out-Null
    & git init --quiet $repository
    if ($LASTEXITCODE -ne 0) { throw "Could not initialize $Name." }
    $context = (& (Join-Path $plugin 'scripts\project-context.ps1') -Repository $repository -Initialize) | ConvertFrom-Json -DateKind String
    $values = Read-FactoryJson -Path $context.configPath
    Set-FactoryProperty $values 'codingConcurrency' $Concurrency
    foreach ($entry in $Config.GetEnumerator()) {
        $current = Get-FactoryNestedValue $values $entry.Key
        if ($current -is [pscustomobject]) { foreach ($item in $entry.Value.PSObject.Properties) { Set-FactoryProperty $current $item.Name $item.Value } }
        else { Set-FactoryProperty $values $entry.Key $entry.Value }
    }
    Write-FactoryJsonAtomic -Path $context.configPath -Value $values
    $state = Read-FactoryJson -Path $context.statePath
    foreach ($task in $Tasks) { $task.worktree = Join-Path $context.worktreeRoot "worker-$($task.id)" }
    $state.tasks = $Tasks
    $state.active = $Active
    Set-FactoryProperty $state 'paused' $Paused
    foreach ($entry in $Scheduler.GetEnumerator()) { $state.scheduler.($entry.Key) = $entry.Value }
    $mutex = Enter-FactoryMutex -ProjectKey $context.projectKey
    try { Write-FactoryJsonAtomic -Path $context.statePath -Value $state } finally { Exit-FactoryMutex -Mutex $mutex }
    return $context
}
function New-JsonTask {
    param([string]$Id, [string]$Status, [hashtable]$Values = @{})
    $task = [pscustomobject]@{
        id = $Id; title = "Fixture $Id"; brief = ''; url = $null; source = $null; startMode = 'auto'; status = $Status
        attempts = 1; backgroundSession = $null; branch = $null; commit = $null; worktree = $null; plan = $null
        workerResult = $null; review = $null; approval = $null; error = $null
        createdAt = [DateTime]::UtcNow.AddHours(-2).ToString('o'); updatedAt = [DateTime]::UtcNow.AddMinutes(-5).ToString('o')
    }
    foreach ($entry in $Values.GetEnumerator()) { Set-FactoryProperty $task $entry.Key $entry.Value }
    return $task
}
function New-RawProject {
    param([string]$RuntimeHome, [string]$Key, [string]$State, [string]$Config)
    $directory = Join-Path $RuntimeHome "projects\$Key"
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    if ($State) { [IO.File]::WriteAllText((Join-Path $directory 'state.json'), $State) }
    if ($Config) { [IO.File]::WriteAllText((Join-Path $directory 'config.json'), $Config) }
}
function Invoke-Factory {
    param([string[]]$Arguments)
    $output = & $pwshPath -NoProfile -File (Join-Path $plugin 'factory.ps1') @Arguments -ClaudeCommand $fakeRuntime 2>&1
    return [pscustomobject]@{ exitCode = $LASTEXITCODE; text = $output -join [Environment]::NewLine }
}
function Invoke-JsonStatus {
    param([string]$Repository, [string[]]$Options)
    $result = Invoke-Factory -Arguments (@('status') + $Options + @('-Repository', $Repository))
    if ($result.exitCode -ne 0) { throw "status $($Options -join ' ') failed: $($result.text)" }
    return $result.text | ConvertFrom-Json -DateKind String
}
function Get-RuntimeSnapshot {
    @(Get-ChildItem -LiteralPath $runtime, $legacy -Recurse -Force -File | Sort-Object FullName | ForEach-Object {
        "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)|$((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)"
    }) -join "`n"
}
function Get-Project { param($Document, [string]$Id) return @($Document.projects | Where-Object projectId -eq $Id)[0] }
function Get-Waiting {
    param($Project)
    $map = @{}; foreach ($task in $Project.tasks) { $map[$task.taskId] = "$($task.stage)/$($task.waitingOn)/$($task.owner)" }
    return $map
}

try {
    New-Item -ItemType Directory -Path $plugin -Force | Out-Null
    foreach ($name in @('scripts', 'resources')) { Copy-Item -LiteralPath (Join-Path $PluginRoot $name) -Destination $plugin -Recurse }
    foreach ($name in @('config.default.json', 'factory.ps1', 'MANIFEST.json')) { Copy-Item -LiteralPath (Join-Path $PluginRoot $name) -Destination $plugin }
    # Record every state-lock attempt, so a wait fails the test even when it is caught.
    $common = Join-Path $plugin 'scripts\factory-common.ps1'
    $anchor = '    $safeKey = $ProjectKey -replace ''[^A-Za-z0-9_.-]'', ''-''' + "`n"
    $source = [IO.File]::ReadAllText($common).Replace("`r`n", "`n")
    Assert-Json ($source.Contains($anchor)) 'Enter-FactoryMutex probe anchor changed.'
    $probe = '    if ($env:FACTORY_STATUS_TEST_LOCK_PROBE) { [IO.File]::AppendAllText($env:FACTORY_STATUS_TEST_LOCK_PROBE, "$ProjectKey`n") }' + "`n"
    [IO.File]::WriteAllText($common, $source.Replace($anchor, $probe + $anchor))
    $env:CLAUDE_FACTORY_HOME = $runtime
    $env:FACTORY_STATUS_TEST_ROWS = Join-Path $fixtureRoot 'rows.json'
    [IO.File]::WriteAllText($env:FACTORY_STATUS_TEST_ROWS, '[]')
    $fakeSource = Join-Path $fixtureRoot 'StatusRuntime.cs'
    @'
using System;
using System.IO;
public static class StatusRuntime {
    public static int Main(string[] args) {
        if (args.Length > 0 && args[0] == "agents") { Console.WriteLine(File.ReadAllText(Environment.GetEnvironmentVariable("FACTORY_STATUS_TEST_ROWS"))); return 0; }
        return 1;
    }
}
'@ | Set-Content -LiteralPath $fakeSource -Encoding UTF8
    Build-FactoryTestExecutable -Path $fakeSource -OutputAssembly $fakeRuntime

    $commit = 'a' * 40
    $self = Get-Process -Id $PID
    $started = $self.StartTime.ToUniversalTime().ToString('o')
    $alive = @{ status = 'running'; pid = $PID; processStartTimeUtc = $started; heartbeatAt = [DateTime]::UtcNow.ToString('o') }
    $result = @{ commit = $commit; workerResult = [pscustomobject]@{ commit = $commit } }
    $approved = { param([bool]$HumanCall)
        $classification = if ($HumanCall) {
            [pscustomobject]@{ required = $true; reason = 'Billing change'; categories = @('sensitive-data'); plan = 'Publish after approval.'; risks = @('Invoice totals.'); rollback = 'Revert the commit.' }
        } else { [pscustomobject]@{ required = $false; reason = ''; categories = @(); plan = ''; risks = @(); rollback = ''; policyVersion = 1 } }
        $result + @{ review = [pscustomobject]@{ commit = $commit; verdict = 'approved'; humanCall = $classification } } }
    $reviewer = [pscustomobject]@{ runtime = 'codex'; model = 'fixture-model' }
    $rockFile = Join-Path $fixtureRoot 'rock.json'
    $rockConfig = @{ rocks = [pscustomobject]@{ enabled = $true; configPath = $rockFile } }

    $alpha = New-JsonFixtureProject -Name 'alpha' -Concurrency 1 -Active $true -Scheduler $alive -Config ($rockConfig + @{ orchestrator = [pscustomobject]@{ name = ' AlphaTitle ' } }) -Tasks @(
        (New-JsonTask 'run' 'running' @{ backgroundSession = [pscustomobject]@{ id = 'session-run'; runtime = 'claude'; state = 'working' } }),
        (New-JsonTask 'queue' 'queued'),
        (New-JsonTask 'input' 'awaiting-input' @{ plan = [pscustomobject]@{ questions = @('Which API version?') } }),
        (New-JsonTask 'go' 'awaiting-review' (& $approved $false)),
        (New-JsonTask 'mycall' 'awaiting-review' (& $approved $true)),
        (New-JsonTask '701' 'queued' @{ rockId = '100' }),
        (New-JsonTask '702' 'held' @{ holdReason = 'held by operator' })
    )
    $rock = [ordered]@{ claudePath = 'must-never-run'; timeoutMinutes = 1
        direct = @{ enabled = $true; coordinatorId = 'status'; memoryDir = (Join-Path $fixtureRoot 'rock-memory') }
        orchestrators = @(@{ name = 'alpha'; epicGid = '100'; epicUrl = 'https://app.asana.com/0/0/100'; repoPath = $alpha.repositoryRoot; extraDirs = @()
            ownedTasks = @(@{ taskId = '701'; repository = $alpha.repositoryRoot; prerequisites = @(@{ taskId = '702'; repository = $alpha.repositoryRoot; stage = 'done' }) },
                @{ taskId = '702'; repository = $alpha.repositoryRoot }) }) }
    Write-FactoryJsonAtomic -Path $rockFile -Value $rock
    $beta = New-JsonFixtureProject -Name 'beta' -Concurrency 2 -Active $false -Scheduler @{ status = 'running'; pid = [int]::MaxValue } -Tasks @(
        (New-JsonTask 'review' 'awaiting-review' $result),
        (New-JsonTask 'blocked' 'blocked' @{ error = 'Needs a scope decision' }),
        (New-JsonTask 'failed' 'failed' @{ error = 'Fixture tests failed' }),
        (New-JsonTask 'finished' 'done'),
        (New-JsonTask 'pending' 'awaiting-review' ($result + @{ reviewer = $reviewer })),
        (New-JsonTask 'closing' 'awaiting-review' ($result + @{ reviewer = $reviewer; backgroundSession = [pscustomobject]@{ id = 'session-closing'; runtime = 'claude'; state = 'working' } })),
        (New-JsonTask 'changes' 'awaiting-review' ($result + @{ review = [pscustomobject]@{ runtime = 'codex'; model = 'fixture-model'; commit = $commit; verdict = 'changes-required'; summary = 'Fix the parser' } })),
        (New-JsonTask 'prfail' 'pr-failed' ($result + @{ error = 'Checks failed' })),
        (New-JsonTask 'exhausted' 'blocked' @{ error = 'Permission prompts exhausted'; permissionPromptRecovery = [pscustomobject]@{ state = 'exhausted' } })
    )
    Write-FactoryJsonAtomic -Path (Join-Path $beta.projectData 'orchestrator-session.json') -Value ([pscustomobject]@{ version = 1; repositoryRoot = $beta.repositoryRoot })
    # Two cleaned-up tasks in the completed archive; one is also done in the ledger, which wins.
    New-Item -ItemType Directory -Path (Join-Path $beta.projectData 'archive') -Force | Out-Null
    $archiveRow = { param($Id, $Title, $Outcome, $At) [ordered]@{ id = $Id; title = $Title; outcome = $Outcome; commit = $null; landedAt = $At; attempts = 1; source = [ordered]@{ adapter = 'local'; id = $Id; url = $null }; archivedAt = $At } | ConvertTo-Json -Compress }
    # Only the archive's last 256 KiB is read: a row before them is not listed.
    $filler = @(1..400 | ForEach-Object { & $archiveRow "filler-$_" ('f' * 600) 'unknown' '2025-01-01T00:00:00.0000000Z' })
    [IO.File]::WriteAllLines((Join-Path $beta.projectData 'archive\completed-tasks.jsonl'), [string[]]@(
        (& $archiveRow 'ancient-row' 'Beyond the tail' 'development' '2026-12-15T10:00:00.0000000Z')) + $filler + [string[]]@(
        (& $archiveRow 'local:20261201-101010-0a0b0c0d' "Archived`u{202E}export" 'development' '2026-12-01T10:10:10.0000000Z'),
        (& $archiveRow 'finished' 'Old title' 'rejected' '2026-11-01T10:00:00.0000000Z')))
    $stale = @{ status = 'running'; pid = $PID; processStartTimeUtc = $started; heartbeatAt = [DateTime]::UtcNow.AddHours(-1).ToString('o') }
    $gamma = New-JsonFixtureProject -Name 'gamma' -Concurrency 2 -Active $true -Paused $true -Scheduler $stale -Config @{ orchestrator = [pscustomobject]@{ autoGoApprovedReviews = $true; name = 'Claude Factory Orchestrator' } } -Tasks @(
        (New-JsonTask 'work' 'running' @{ backgroundSession = [pscustomobject]@{ id = 'session-work'; runtime = 'claude'; state = 'working' } }),
        (New-JsonTask 'perm' 'running' @{ backgroundSession = [pscustomobject]@{ id = 'session-perm'; runtime = 'claude'; state = 'blocked'; blockedReason = 'waitingFor: permission prompt' } }),
        (New-JsonTask 'gate' 'approved' ($result + @{ mergeGate = [pscustomobject]@{ commit = $commit; requestedAt = [DateTime]::UtcNow.ToString('o') } })),
        (New-JsonTask 'autogo' 'awaiting-review' (& $approved $false))
    )
    # Auto-GO also needs the review base, which identifies the owning project.
    & git -C $gamma.repositoryRoot -c user.name=Fixture -c user.email=fixture@example.test -c commit.gpgsign=false commit --quiet --allow-empty -m base
    if ($LASTEXITCODE -ne 0) { throw 'Could not create the gamma review base.' }
    $mutex = Enter-FactoryMutex -ProjectKey $gamma.projectKey
    try {
        $gammaState = Read-FactoryJson -Path $gamma.statePath
        Set-FactoryProperty (Get-FactoryTask $gammaState 'autogo').review 'baseCommit' ((& git -C $gamma.repositoryRoot rev-parse HEAD).Trim())
        Write-FactoryJsonAtomic -Path $gamma.statePath -Value $gammaState
    } finally { Exit-FactoryMutex -Mutex $mutex }
    # A stopped scheduler with its repository is a real factory; a removed repository is an old record.
    $delta = New-JsonFixtureProject -Name 'delta' -Concurrency 1 -Active $false -Scheduler @{ status = 'stopped' } -Tasks @()
    $gone = New-JsonFixtureProject -Name 'gone' -Concurrency 1 -Active $false -Scheduler @{ status = 'stopped' } -Config @{ orchestrator = [pscustomobject]@{ name = 'GoneTitle' } } -Tasks @()
    foreach ($project in @($delta, $gone)) {
        Write-FactoryJsonAtomic -Path (Join-Path $project.projectData 'orchestrator-session.json') -Value ([pscustomobject]@{ version = 1; repositoryRoot = $project.repositoryRoot })
    }
    Remove-Item -LiteralPath $gone.repositoryRoot -Recurse -Force
    $orphanState = @{ version = 1; active = $false; paused = $false; scheduler = @{ status = 'stopped' }; tasks = @((New-JsonTask '801' 'queued' @{ rockId = '100' })) } | ConvertTo-Json -Depth 10
    $orphanKey = 'orphan-' + '0a1b2c3d'
    New-RawProject -RuntimeHome $runtime -Key $orphanKey -State $orphanState -Config ($rockConfig | ConvertTo-Json -Depth 5)
    New-RawProject -RuntimeHome $runtime -Key 'broken-0badf00d' -State '{ not json' -Config '{ not json either'
    # Nothing visible: blanks, a zero-width space, a byte order mark and a line separator.
    New-RawProject -RuntimeHome $runtime -Key 'empty-12345678' -State $null -Config '{ "orchestrator": { "name": " \r\n\t\u200B\uFEFF\u2028 " } }'
    # Visible only after the 64-character cut: nothing visible is published.
    New-RawProject -RuntimeHome $runtime -Key 'hidden-12345670' -State $null -Config (@{ orchestrator = @{ name = ("`u{200B}" * 70) + 'Visible' } } | ConvertTo-Json -Depth 5)
    # No repository, and a later step of the read fails: an error, never an old record.
    # Bidirectional controls and separators become spaces, as the line breaks do.
    $longName = "Old`r`nschema`u{202E}`u{2066}`u{2029}title " + ('x' * 80)
    $oldSchemaConfig = @{ codingConcurrency = 'lots'; orchestrator = @{ name = $longName } } | ConvertTo-Json -Depth 5
    New-RawProject -RuntimeHome $runtime -Key 'oldschema-1a2b3c4d' -State $orphanState -Config $oldSchemaConfig
    New-RawProject -RuntimeHome $runtime -Key 'noconfig-12345679' -State $orphanState -Config $null
    New-RawProject -RuntimeHome $runtime -Key '.pre-rebind-copy' -State $orphanState -Config '{}'
    New-RawProject -RuntimeHome $legacy -Key 'legacy-0c0d0e0f' -State ($orphanState -replace '"801"', '"901"') -Config '{}'
    New-RawProject -RuntimeHome $legacy -Key $alpha.projectKey -State '{ shadowed' -Config '{}'

    # Read-only and lock-free while the state and scheduler locks are held elsewhere.
    $baseline = [Diagnostics.Stopwatch]::StartNew()
    $null = Invoke-JsonStatus -Repository $alpha.repositoryRoot -Options @('--json', '--all')
    $baseline.Stop()
    $stateMutex = Enter-FactoryMutex -ProjectKey $alpha.projectKey
    $schedulerMutex = [Threading.Mutex]::new($true, "Local\ClaudeFactoryNativeScheduler-$($alpha.projectKey)")
    try {
        $before = Get-RuntimeSnapshot
        $env:FACTORY_STATUS_TEST_LOCK_PROBE = $lockProbe
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $document = Invoke-JsonStatus -Repository $alpha.repositoryRoot -Options @('--json', '--all')
        $watch.Stop()
        $env:FACTORY_STATUS_TEST_LOCK_PROBE = $previousProbe
        Assert-Json (-not (Test-Path -LiteralPath $lockProbe)) "requested a state lock: $(if (Test-Path -LiteralPath $lockProbe) { Get-Content -LiteralPath $lockProbe -Raw })"
        # Far below the 30 s state-lock timeout: a held lock must not add a wait.
        Assert-Json ($watch.Elapsed.TotalSeconds - $baseline.Elapsed.TotalSeconds -lt 10) "waited for a lock ($($watch.Elapsed.TotalSeconds) s, unlocked $($baseline.Elapsed.TotalSeconds) s)."
        Assert-Json ((Get-RuntimeSnapshot) -ceq $before -and -not (Test-Path -LiteralPath (Join-Path $fixtureRoot 'rock-memory'))) 'changed runtime or ROCK files.'
    } finally {
        $env:FACTORY_STATUS_TEST_LOCK_PROBE = $previousProbe
        $schedulerMutex.ReleaseMutex(); $schedulerMutex.Dispose()
        Exit-FactoryMutex -Mutex $stateMutex
    }

    Assert-Json ($document.schemaVersion -eq 1 -and $document.scope -eq 'all') 'missing schema version or scope.'
    Assert-Json ([DateTime]::Parse($document.generatedAt).Kind -ne [DateTimeKind]::Unspecified -and $document.generatedAt.EndsWith('Z')) 'generatedAt is not UTC.'
    $ids = @($alpha.projectKey, $beta.projectKey, $gamma.projectKey, $delta.projectKey, $gone.projectKey, $orphanKey, 'broken-0badf00d', 'empty-12345678', 'hidden-12345670', 'noconfig-12345679', 'oldschema-1a2b3c4d', 'legacy-0c0d0e0f')
    Assert-Json ((@($document.projects.projectId | Sort-Object) -join ',') -ceq (@($ids | Sort-Object) -join ',')) "unexpected projects $(@($document.projects.projectId) -join ',')."
    Assert-Json ((@($document.machine.runtimeHomes) -join '|') -ieq "$runtime|$legacy") "runtime homes $(@($document.machine.runtimeHomes) -join '|')."
    $shadow = @($document.machine.shadowedProjects)
    Assert-Json ($shadow.Count -eq 1 -and $shadow[0].projectId -eq $alpha.projectKey -and $shadow[0].runtimeHome -ieq $legacy -and $shadow[0].shadowedBy -ieq $runtime) 'duplicate project was not shadowed.'
    # A removal checks every copy: an unreadable one has no orphan reason, but its write time shows.
    Assert-Json ($null -eq $shadow[0].orphanReason -and $shadow[0].stateWrittenAt -and $null -ne $shadow[0].PSObject.Properties['orphanReason']) "shadowed copy details: $($shadow[0] | ConvertTo-Json -Compress)"
    Assert-Json ((@($document.machine.pluginRuntimeHomes) -join '|') -ieq $legacy) "plugin runtime homes $(@($document.machine.pluginRuntimeHomes) -join '|')."
    # A home nested below a checkout's runtime folder is protected as well.
    . (Join-Path $PluginRoot 'scripts\factory-status-json.ps1')
    $otherCheckout = Join-Path $fixtureRoot 'other-checkout'
    New-Item -ItemType Directory -Path $otherCheckout -Force | Out-Null
    foreach ($name in @('factory.ps1', 'MANIFEST.json')) { [IO.File]::WriteAllText((Join-Path $otherCheckout $name), '') }
    foreach ($case in @(@((Join-Path $legacy 'nested\home'), $true), @((Join-Path $otherCheckout 'runtime'), $true), @((Join-Path $otherCheckout 'runtime\a\b\'), $true),
        @((Join-Path $otherCheckout 'data'), $false), @($runtime, $false), @((Join-Path $runtime 'nested'), $false))) {
        Assert-Json ((Test-FactoryStatusPluginRuntimeHome -RuntimeHome $case[0] -PluginRoot $plugin) -eq $case[1]) "plugin runtime home $($case[0]) is not $($case[1])."
    }
    Assert-Json ((Get-Project $document 'legacy-0c0d0e0f').ok -and (Get-Project $document 'legacy-0c0d0e0f').runtimeHome -ieq $legacy) 'legacy home was not scanned.'
    Assert-Json ($document.machine.projectCount -eq 12 -and $document.machine.errorCount -eq 5 -and $document.machine.runningCount -eq 2 -and $document.machine.idleCount -eq 5 -and $document.machine.orphanedCount -eq 3) "wrong machine counts $($document.machine | ConvertTo-Json -Compress)."
    Assert-Json ((Get-Project $document 'broken-0badf00d').error.message -match 'JSON') 'corrupt project was not reported.'
    Assert-Json ((Get-Project $document 'empty-12345678').error.message -match 'state\.json is missing') 'missing state was not reported.'
    Assert-Json ((Get-Project $document 'noconfig-12345679').error.message -match 'config\.json is missing') 'missing config was not reported.'
    $failed = Get-Project $document 'oldschema-1a2b3c4d'
    Assert-Json (-not $failed.ok -and $failed.error.message -and $null -eq $failed.repositoryPath -and $failed.orphaned -eq $false -and $null -eq $failed.orphanReason) "a failed read of a repository-less project is marked: $($failed | ConvertTo-Json -Compress)."
    # Titles: orchestrator.name as one trimmed line of at most 64 characters, else
    # the repository folder name, else the name from the key.
    $capped = ('Old schema title ' + ('x' * 80)).Substring(0, 64)
    $titles = @{ $alpha.projectKey = 'AlphaTitle'; $beta.projectKey = 'beta'; $gamma.projectKey = 'gamma'; $gone.projectKey = 'GoneTitle'; 'broken-0badf00d' = 'broken'; 'noconfig-12345679' = 'noconfig'; 'empty-12345678' = 'empty'; 'hidden-12345670' = 'hidden'; 'oldschema-1a2b3c4d' = $capped }
    foreach ($key in $titles.Keys) { Assert-Json ((Get-Project $document $key).title -ceq $titles[$key]) "title of $key is '$((Get-Project $document $key).title)'." }
    Assert-Json ((Get-Project $document $alpha.projectKey).name -ceq 'alpha' -and (Get-Project $document $alpha.projectKey).projectId -ceq $alpha.projectKey) 'a title changed name or projectId.'
    # Old records: an unknown or removed repository, never a stopped or dead scheduler.
    $orphans = @{ $orphanKey = 'repository-unknown'; 'legacy-0c0d0e0f' = 'repository-unknown'; $gone.projectKey = 'repository-missing' }
    foreach ($project in @($document.projects)) {
        $reason = $orphans[[string]$project.projectId]
        Assert-Json ([bool]$project.orphaned -eq [bool]$reason -and $project.orphanReason -ceq $reason) "orphaned of $($project.projectId) is $($project.orphaned)/$($project.orphanReason)."
    }
    $d = Get-Project $document $delta.projectKey
    Assert-Json ($d.ok -and $d.repositoryPath -ieq $delta.repositoryRoot -and $d.scheduler.health -eq 'stopped' -and $d.title -ceq 'delta') 'a stopped factory with its repository is wrong.'
    $removed = Get-Project $document $gone.projectKey
    Assert-Json ($removed.ok -and $removed.repositoryPath -ieq $gone.repositoryRoot -and $removed.name -ceq 'gone') 'a removed repository is not named.'

    $a = Get-Project $document $alpha.projectKey
    Assert-Json ($a.ok -and $a.state -eq 'running' -and $a.repositoryPath -ieq $alpha.repositoryRoot -and $a.name -eq 'alpha' -and $a.runtimeHome -ieq $runtime) 'alpha identity or state is wrong.'
    Assert-Json ($a.scheduler.health -eq 'healthy' -and $a.scheduler.alive -and $a.freshness.keptCurrent -and -not $a.freshness.reconciled -and $a.freshness.stateAgeSeconds -ge 0) 'alpha scheduler or freshness is wrong.'
    Assert-Json ($a.capacity.limit -eq 1 -and $a.capacity.activeWorkers -eq 1) 'alpha capacity is wrong.'
    Assert-Json ($null -ne $a.boardIntake -and $null -eq $a.boardIntake.notice -and $a.boardIntake.failedPickups.count -eq 0 -and @($a.boardIntake.failedPickups.latestTicketIds).Count -eq 0) 'alpha board intake is wrong.'
    $waiting = Get-Waiting $a
    $expected = @{ run = 'running/worker/worker'; queue = 'queued/capacity/factory'; input = 'awaiting-input/question/operator'; go = 'awaiting-approval/go/operator'
        mycall = 'my-call/my-call/operator'; '701' = 'queued/prerequisite/factory'; '702' = 'held/held/none' }
    foreach ($key in $expected.Keys) { Assert-Json ($waiting[$key] -eq $expected[$key]) "alpha $key is $($waiting[$key])." }
    $rockTask = @($a.tasks | Where-Object taskId -eq '701')[0]
    Assert-Json ($rockTask.prerequisites.checked -and -not $rockTask.prerequisites.ready -and (@($rockTask.prerequisites.blockers) -join ' ') -match '702') 'ROCK prerequisite result is missing.'
    Assert-Json ($null -eq @($a.tasks | Where-Object taskId -eq 'queue')[0].prerequisites) 'non-ROCK task has a prerequisite check.'
    Assert-Json ((@($a.operatorItems | Where-Object taskId | ForEach-Object type) -join ',') -eq 'question,go,my-call' -and @($a.tasks)[0].ageSeconds -ge 7000) 'alpha operator items or age are wrong.'

    $b = Get-Project $document $beta.projectKey
    Assert-Json ($b.ok -and $b.state -eq 'idle' -and $b.repositoryPath -ieq $beta.repositoryRoot -and $b.scheduler.health -eq 'dead' -and -not $b.freshness.keptCurrent) 'beta identity or dead scheduler is wrong.'
    Assert-Json ($b.scheduler.summary.StartsWith('native dead (') -and $b.scheduler.summary -notmatch 'native (running|sleeping)|sleeping') "dead scheduler summary: $($b.scheduler.summary)"
    $waiting = Get-Waiting $b
    $expected = @{ review = 'awaiting-review/review/orchestrator'; blocked = 'blocked/blocked/orchestrator'; failed = 'failed/failed/orchestrator'
        pending = 'review-pending/automatic-review/factory'; closing = 'review-session-active/worker/worker'; changes = 'awaiting-review/review/operator'
        prfail = 'pr-failed/failed/operator'; exhausted = 'blocked/blocked/operator' }
    foreach ($key in $expected.Keys) { Assert-Json ($waiting[$key] -eq $expected[$key]) "beta $key is $($waiting[$key])." }
    Assert-Json (-not $waiting.ContainsKey('finished')) 'done task is listed.'
    $finished = @($b.finishedTasks | ForEach-Object { "$($_.taskId)|$($_.title)|$($_.status)" })
    Assert-Json (($finished -join ',') -ceq 'finished|Fixture finished|done,local:20261201-101010-0a0b0c0d|Archived export|done') "beta finished tasks: $($finished -join ',')"
    Assert-Json (@($b.finishedTasks)[0].finishedAt -match 'Z$') 'finishedAt is not UTC.'
    Assert-Json ((@($b.operatorItems | Where-Object taskId | ForEach-Object { "$($_.taskId):$($_.type)" }) -join ',') -eq 'changes:review,prfail:failed,exhausted:blocked') "beta operator items $(@($b.operatorItems.taskId) -join ',')."
    Assert-Json (@($b.operatorItems | Where-Object taskId -eq 'prfail')[0].reason -match 'Checks failed') 'failed reason is missing.'

    $g = Get-Project $document $gamma.projectKey
    Assert-Json ($g.ok -and $g.paused -and $g.activity -eq 'paused' -and $g.state -eq 'running' -and $g.capacity.activeWorkers -eq 2) 'paused factory with workers is not running.'
    Assert-Json ($g.scheduler.health -eq 'stale' -and $g.scheduler.summary -match 'heartbeat stale' -and -not $g.freshness.keptCurrent) 'stale heartbeat is not reported.'
    $waiting = Get-Waiting $g
    $expected = @{ work = 'running/worker/worker'; perm = 'session-blocked/blocked/operator'; gate = 'merge-gate/merge-gate/operator'; autogo = 'awaiting-approval/go/orchestrator' }
    foreach ($key in $expected.Keys) { Assert-Json ($waiting[$key] -eq $expected[$key]) "gamma $key is $($waiting[$key])." }
    Assert-Json ((@($g.operatorItems | Where-Object taskId | ForEach-Object taskId) -join ',') -eq 'perm,gate') 'gamma operator items are wrong.'
    Assert-Json (@($g.orchestratorItems | Where-Object { $_.taskId -eq 'autogo' -and $_.type -eq 'go' }).Count -eq 1) 'auto-go is not an orchestrator item.'

    $o = Get-Project $document $orphanKey
    $orphanTask = @($o.tasks)[0]
    Assert-Json ($o.ok -and $null -eq $o.repositoryPath -and $orphanTask.waitingOn -eq 'scheduler' -and -not $orphanTask.prerequisites.checked -and $orphanTask.prerequisites.skipped -eq 'repository-unresolved') 'unresolved repository was not skipped explicitly.'
    $text = ($document | ConvertTo-Json -Depth 20)
    Assert-Json ($text -notmatch [regex]::Escape($env:FACTORY_STATUS_TEST_ROWS) -and $text -notmatch '(?i)token|secret|password') 'document exposes environment values.'

    # The same fixtures through the text status (it may reconcile a dead scheduler afterwards).
    $single = Invoke-JsonStatus -Repository $alpha.repositoryRoot -Options @('--json')
    Assert-Json ($single.scope -eq 'project' -and @($single.projects).Count -eq 1 -and $single.projects[0].projectId -eq $alpha.projectKey) 'single-project document is wrong.'
    $dash = [char]0x2500
    foreach ($project in @($a, $b, $g)) {
        $status = Invoke-Factory -Arguments @('status', '-NoReconcile', '-Repository', $project.repositoryPath)
        Assert-Json ($status.exitCode -eq 0) "text status failed: $($status.text)"
        $status = $status.text
        Assert-Json ($status -match "(?m)^\S+\s+$($project.activity) \S+ .* coding slots $($project.capacity.activeWorkers)/$($project.capacity.limit) ") "header disagrees for $($project.name): $status"
        $attention = "attention $dash AI actions $($project.orchestratorItems.Count) $dash human decisions $($project.operatorItems.Count) $dash blocked tasks $($project.counts.blocked)"
        Assert-Json ($status.Contains($attention)) "attention counts disagree for $($project.name): $attention / $status"
        foreach ($task in $project.tasks) {
            Assert-Json ($status.Contains("$($task.label) $dash $($task.taskId) $dash $($task.title)")) "row disagrees for $($task.taskId): $status"
        }
        foreach ($group in @('Needs your action', 'Working', 'Waiting', 'Problems')) {
            # The text status adds its scheduler and attention-consumer rows to the task rows.
            $count = @($project.tasks | Where-Object group -eq $group).Count + $(switch ($group) {
                'Needs your action' { [int]$project.scheduler.actionRequired + @($project.operatorItems | Where-Object kind -eq 'orchestrator-attention').Count }
                'Problems' { [int]($project.scheduler.health -eq 'failing') }
                default { 0 } })
            $heading = "$($group.ToUpperInvariant()) $dash $count"
            Assert-Json (($count -eq 0 -and -not $status.Contains("$($group.ToUpperInvariant()) $dash")) -or $status.Contains($heading)) "group $group disagrees for $($project.name): $status"
        }
    }

    Assert-Json ((Invoke-Factory -Arguments @('status', '--all', '-Repository', $alpha.repositoryRoot)).exitCode -ne 0) '--all without --json was accepted.'
    Write-Output 'Factory status JSON regressions passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
    $env:FACTORY_STATUS_TEST_ROWS = $previousRows
    $env:FACTORY_STATUS_TEST_LOCK_PROBE = $previousProbe
    Remove-Item -LiteralPath $fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
}
