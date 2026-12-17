#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/completed-archive.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')

function Assert-LegacyReject {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Invoke-LegacyReject {
    param($Task, [switch]$Yes, [switch]$Cli)
    $arguments = if ($Cli) {
        @('-File', (Join-Path $PluginRoot 'scripts/factory-cli.ps1'), '-Command', 'reject', '-Target', $Task.id, '-NoReconcile')
    } else {
        @('-File', (Join-Path $PluginRoot 'scripts/reject-task.ps1'), '-TaskId', $Task.id)
    }
    $arguments += @('-Repository', $repository, '-ClaudeCommand', $fakeClaude)
    if ($Yes) { $arguments += '-Yes' }
    Invoke-FactoryNativeProcess pwsh (@('-NoProfile') + $arguments) -Environment @{
        CLAUDE_FACTORY_TEST_NO_AGENTS = '1'; CLAUDE_FACTORY_CODEX_COMMAND = $fakeClaude
    }
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('reject-legacy-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'renamed'
$previousHome = $env:CLAUDE_FACTORY_HOME
try {
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'private'
    & git init -q -b develop $repository
    if ($LASTEXITCODE) { throw 'Failed to create the reject fixture.' }
    $fakeClaude = Join-Path $fixture 'fake-claude.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakeClaude.cs') -OutputAssembly $fakeClaude
    $context = (& pwsh -NoProfile -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize) |
        ConvertFrom-Json -DateKind String
    $legacy = Join-Path $context.worktreeContainer 'previous-name-1234abcd'
    $state = Read-FactoryJson $context.statePath
    $state.tasks = @(foreach ($case in 'missing', 'existing', 'registered', 'branch') {
        $id = "local:$case"
        $name = ConvertTo-FactoryTaskArtifactName $id
        [pscustomobject]@{
            id = $id; title = $case; status = 'failed'; backgroundSession = $null; commit = $null
            worktree = Join-Path $legacy "worker-$name-a1"; branch = "factory-worker/$name-a1"
            createdAt = Get-FactoryUtcTimestamp; updatedAt = Get-FactoryUtcTimestamp
        }
    })
    $missing, $existing, $registered, $branch = $state.tasks
    $mutex = Enter-FactoryMutex $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }

    $null = New-Item -ItemType Directory -Path $existing.worktree -Force
    $sentinel = Join-Path $existing.worktree 'keep.txt'
    [IO.File]::WriteAllText($sentinel, 'untouched')
    # Model a missing checkout still listed by Git, independent of the worker branch.
    $registration = Join-Path $repository '.git/worktrees/stale'
    $null = New-Item -ItemType Directory -Path $registration -Force
    [IO.File]::WriteAllText((Join-Path $registration 'HEAD'), "ref: refs/heads/unborn`n")
    [IO.File]::WriteAllText((Join-Path $registration 'commondir'), "../..`n")
    [IO.File]::WriteAllText((Join-Path $registration 'gitdir'), ($registered.worktree.Replace('\', '/') + "/.git`n"))
    $listed = & git -C $repository worktree list --porcelain
    Assert-LegacyReject ("worktree $($registered.worktree.Replace('\', '/'))" -in $listed) 'Git did not list the missing worktree.'

    # Give Git a resolvable local worker ref without creating a commit.
    $blob = 'fixture' | & git -C $repository hash-object -w --stdin
    & git -C $repository update-ref refs/tags/fixture $blob
    & git -C $repository symbolic-ref "refs/heads/$($branch.branch)" refs/tags/fixture
    & git -C $repository show-ref --verify --quiet "refs/heads/$($branch.branch)"
    Assert-LegacyReject ($LASTEXITCODE -eq 0) 'Missing fixture branch.'

    $run = Invoke-LegacyReject $missing
    Assert-LegacyReject ($run.exitCode -eq 0) "Missing legacy worktree blocked preview: $($run.output)"
    $preview = $run.stdout | ConvertFrom-Json -DateKind String
    Assert-LegacyReject ($preview.confirmationRequired -and $preview.legacyWorktree -eq $missing.worktree -and
        -not $preview.worktree -and -not $preview.branch -and $preview.result -match 'No worktree or branch will be removed') 'Preview must require confirmation even without private metadata and omit absent deletion targets.'
    $name = ConvertTo-FactoryTaskArtifactName $missing.id
    $metadata = Join-Path $context.sessionsPath "$name-a1.json"
    [IO.File]::WriteAllText($metadata, '{}')
    $events = Join-Path $context.eventsPath $name
    $null = New-Item -ItemType Directory -Path $events
    $cli = Invoke-LegacyReject $missing -Cli
    Assert-LegacyReject ($cli.exitCode -eq 0 -and $cli.stdout.Contains($missing.worktree) -and
        $cli.stdout -match 'No worktree or branch will be removed' -and $cli.stdout -match 'Confirm discard') "CLI preview was unclear: $($cli.output)"

    foreach ($task in $existing, $registered, $branch) {
        $refusal = Invoke-LegacyReject $task -Yes
        Assert-LegacyReject ($refusal.exitCode -ne 0 -and $refusal.output.Contains($task.worktree) -and
            $refusal.output -match 'outside' -and $refusal.output -match 'manually') "Unsafe discard was not clearly refused for $($task.id): $($refusal.output)"
    }
    Assert-LegacyReject (@((Read-FactoryJson $context.statePath).tasks).Count -eq 4 -and
        (Test-Path -LiteralPath $metadata) -and (Test-Path -LiteralPath $events)) 'Preview or refusal discarded state or metadata.'
    $run = Invoke-LegacyReject $missing -Yes
    Assert-LegacyReject ($run.exitCode -eq 0) "Confirmed discard failed: $($run.output)"
    $result = $run.stdout | ConvertFrom-Json -DateKind String
    $remaining = @((Read-FactoryJson $context.statePath).tasks)
    Assert-LegacyReject ($result.removedFromState -and -not $result.removedWorktree -and -not $result.deletedBranch -and
        $remaining.Count -eq 3 -and $missing.id -notin $remaining.id -and
        -not (Test-Path -LiteralPath $metadata) -and -not (Test-Path -LiteralPath $events)) 'Discard must remove only the missing task and its private metadata.'
    Assert-LegacyReject (@((Read-FactoryCompletedArchive $context).rows | Where-Object { $_.id -eq $missing.id -and $_.outcome -eq 'rejected' }).Count -eq 1) 'Missing rejection audit.'
    & git -C $repository show-ref --verify --quiet "refs/heads/$($branch.branch)"
    Assert-LegacyReject ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $registration) -and
        [IO.File]::ReadAllText($sentinel) -ceq 'untouched') 'Discard changed a legacy artifact or pruned an unrelated registration.'
    Write-Host 'Legacy worktree rejection tests passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
    Write-Host "Legacy reject fixture: $fixture"
}

. (Join-Path $PSScriptRoot 'worker-worktree-fixture.ps1')

Invoke-WorktreeFixture {
    $missing = New-WorktreeTask 'missing' $legacy
    $existing = New-WorktreeTask 'existing' $legacy
    $registered = New-WorktreeTask 'registered' $legacy
    $backed = New-WorktreeTask 'branch-backed' $legacy
    $outside = New-WorktreeTask 'outside' $fixture
    $unsafe = New-WorktreeTask 'unsafe' $legacy
    $unsafe.branch = 'main'
    $redirected = New-WorktreeTask 'junction'
    $null = New-Item -ItemType Directory -Path $existing.worktree
    $null = New-Item -ItemType Junction -Path $redirected.worktree -Target $existing.worktree
    $null = Invoke-WorktreeGit @('branch', $backed.branch, $tip)
    # Leave only the Git registration. A detached worktree has no backing worker branch.
    $null = Invoke-WorktreeGit @('worktree', 'add', '--detach', $registered.worktree, $tip)
    Assert-WorktreeFixture (Test-FactoryPathInsideRoot $registered.worktree $fixture) 'Unexpected fixture path.'
    Rename-Item -LiteralPath $registered.worktree -NewName 'preserved-detached-tree'
    $metadata = Join-Path $context.sessionsPath "$(ConvertTo-FactoryTaskArtifactName $missing.id).json"
    Set-Content -LiteralPath $metadata -Value '{}'
    Save-WorktreeTasks @($missing, $existing, $registered, $backed, $outside, $unsafe, $redirected)

    $refusal = Invoke-WorktreeScript reject-task $redirected.id @('-Yes')
    Assert-WorktreeFixture ($refusal.exitCode -ne 0 -and $refusal.output -match 'reparse point' -and
        (Test-Path -LiteralPath $redirected.worktree)) "Discard accepted a redirected directory: $($refusal.output)"
    foreach ($task in @($existing, $registered, $backed, $outside, $unsafe)) {
        $reject = Invoke-WorktreeScript reject-task $task.id @('-Yes')
        Assert-WorktreeFixture ($reject.exitCode -ne 0 -and $reject.output -match 'outside|unsafe branch') "Unexpected reject for $($task.id): $($reject.output)"
        $null = Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
    }
    $preview = Invoke-WorktreeScript reject-task $missing.id
    Assert-WorktreeFixture ($preview.exitCode -eq 0 -and ($preview.stdout | ConvertFrom-Json).confirmationRequired -and
        (Test-Path -LiteralPath $metadata)) "Missing legacy preview failed: $($preview.output)"
    $discard = Invoke-WorktreeScript reject-task $missing.id @('-Yes')
    Assert-WorktreeFixture ($discard.exitCode -eq 0) "Missing legacy discard failed: $($discard.output)"
    $result = $discard.stdout | ConvertFrom-Json
    Assert-WorktreeFixture ($result.removedFromState -and -not $result.removedWorktree -and -not $result.deletedBranch -and
        -not (Test-Path -LiteralPath $metadata) -and $missing.id -notin (Read-FactoryJson $context.statePath).tasks.id) 'Missing legacy discard did not remove only task metadata.'
    Assert-WorktreeFixture ((Test-Path -LiteralPath $existing.worktree) -and
        (Invoke-WorktreeGit @('rev-parse', $backed.branch)) -ceq $tip -and
        (Invoke-WorktreeGit @('worktree', 'list', '--porcelain')).Contains('worker-registered')) 'Legacy discard changed artifacts of another task.'

    $residue = New-WorktreeTask 'discard-residue'
    $resumed = New-WorktreeTask 'cleanup-residue'
    $resumed.status = 'cleaning'
    $resumed.commit = $tip
    Set-FactoryProperty $resumed 'cleanup' ([pscustomobject]@{ status = 'running'; taskCommit = $tip; pid = 0 })
    $fresh = New-WorktreeTask 'fresh-cleanup'
    $fresh.commit = $tip
    foreach ($task in @($residue, $resumed, $fresh)) {
        $null = New-Item -ItemType Directory -Path $task.worktree
        Set-Content -LiteralPath (Join-Path $task.worktree 'residual.txt') -Value 'residue'
    }
    Save-WorktreeTasks @($residue, $resumed, $fresh)
    $discard = Invoke-WorktreeScript reject-task $residue.id @('-Yes')
    Assert-WorktreeFixture ($discard.exitCode -eq 0 -and -not (Test-Path -LiteralPath $residue.worktree)) "Discard left residue: $($discard.output)"
    $cleanup = Invoke-WorktreeScript cleanup-task $resumed.id
    $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $resumed.id
    Assert-WorktreeFixture ($cleanup.exitCode -eq 0 -and $saved.status -eq 'done' -and $saved.cleanup.resumed -and
        $saved.cleanup.artifacts.removedWorktree -and -not (Test-Path -LiteralPath $resumed.worktree)) "Resumed cleanup left residue: $($cleanup.output)"
    $refusal = Invoke-WorktreeScript cleanup-task $fresh.id
    Assert-WorktreeFixture ($refusal.exitCode -ne 0 -and $refusal.output -match 'not a registered' -and
        (Test-Path -LiteralPath $fresh.worktree)) "Fresh cleanup accepted unregistered directory: $($refusal.output)"
    Write-Output 'Legacy reject, confirmed discard, resumed cleanup residue and fresh cleanup refusal passed.'
}
