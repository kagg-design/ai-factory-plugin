#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
. (Join-Path $PSScriptRoot 'test-executable.ps1')
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/publication-ci.ps1')
$pipelineTestRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-ci-pipeline-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $pipelineTestRoot 'repository'
$remote = Join-Path $pipelineTestRoot 'remote.git'
$previousRuntime = $env:CLAUDE_FACTORY_HOME
$context = $null
$null = New-Item -ItemType Directory -Path $repository -Force
$env:CLAUDE_FACTORY_HOME = Join-Path $pipelineTestRoot 'runtime'
$fakeClaude = Join-Path $pipelineTestRoot 'claude-fake.exe'
function Assert-PipelineCi { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Invoke-CiGit { param([string]$Directory, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess -Command git -Arguments (@('-C', $Directory) + $Arguments)
    if ($run.exitCode -ne 0) { throw $run.output }; return $run.stdout
}
function Invoke-CiScript { param([string]$Name, [string[]]$Arguments = @())
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $run = Invoke-FactoryNativeProcess -Command pwsh -Arguments (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PluginRoot "scripts/$Name"), '-Repository', $repository) + $Arguments)
    Write-Host ('CI {0} {1} {2:N1}s' -f $Name,$Arguments[1],$clock.Elapsed.TotalSeconds)
    if ($run.exitCode -ne 0) { throw "$Name failed: $($run.output)" }
    return $run.stdout | ConvertFrom-Json -DateKind String
}
function Get-CiLeaseStatus {
    & (Join-Path $PluginRoot 'scripts/test-lease.ps1') -Action status -Repository $repository -ProjectContext $context | ConvertFrom-Json -DateKind String
}
function New-CiApprovedTask { param([string]$Id, [string[]]$Checks = @('git diff --check'), [switch]$MyCall, [switch]$FactoryPluginCall, [switch]$AutoGo)
    $branch = "factory-worker/$Id"
    $worktree = Join-Path $context.worktreeRoot $Id
    $development = (Read-FactoryJson $context.configPath).developmentBranch
    $null = Invoke-CiGit $repository @('fetch', 'origin', $development)
    $null = Invoke-CiGit $repository @('worktree', 'add', '-b', $branch, $worktree, "origin/$development")
    [IO.File]::WriteAllText((Join-Path $worktree "$Id.txt"), "Regression fixture $Id`n")
    $null = Invoke-CiGit $worktree @('add', '.')
    $null = Invoke-CiGit $worktree @('commit', '-m', "fix: $Id")
    $sha = Invoke-CiGit $worktree @('rev-parse', 'HEAD')
    $now = Get-FactoryUtcTimestamp
    $task = [pscustomobject]@{
        id = $Id; title = "CI pipeline $Id"; url = $null; source = $null; brief = 'Synthetic publication'
        status = 'awaiting-review'; startMode = 'auto'; attempts = 1; agentId = $null; backgroundSession = $null
        branch = $branch; worktree = $worktree; commit = $sha; review = $null; approval = $null; plan = $null
        workerResult = [pscustomobject]@{ status = 'completed'; commit = $sha; branch = $branch; worktree = $worktree
            tests = @([pscustomobject]@{ command = 'git diff --check'; status = 'passed'; summary = 'Fixture' }); notes = 'Targeted coverage.' }
        error = $null; createdAt = $now; updatedAt = $now
    }
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @($state.tasks) + @($task)
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $reviewPath = Join-Path $context.sessionsPath "$Id.review.json"
    $reviewInput = [pscustomobject]@{ commit = $sha; verdict = 'approved'; summary = 'Synthetic reviewed change'
        riskNotes = @(); humanCall = [pscustomobject]@{ required = [bool]$MyCall; reason = if ($MyCall) { 'Changes billing behavior.' } else { '' } }
        integrationTestCommands = $Checks; releaseTestCommands = @() }
    if ($FactoryPluginCall) {
        # A Factory plugin checkout is always MY CALL: record it as such, then GO by hand.
        $reviewInput.humanCall = [pscustomobject]@{ required = $true; reason = 'Changes the Factory plugin itself.'
            categories = @('factory-plugin'); plan = 'Publish after operator approval.'
            risks = @('Factory runtime regression.'); rollback = 'Revert the task commit.' }
    } elseif (-not $MyCall) { $reviewInput.humanCall | Add-Member -NotePropertyName categories -NotePropertyValue @() }
    if ($MyCall) {
        $reviewInput.PSObject.Properties.Remove('humanCall')
        Write-FactoryJsonAtomic $reviewPath $reviewInput
        $unclassified = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
            (Join-Path $PluginRoot 'scripts/record-review.ps1'), '-Repository', $repository, '-TaskId', $Id, '-ReviewPath', $reviewPath)
        Assert-PipelineCi ($unclassified.exitCode -ne 0 -and $unclassified.output -match 'humanCall.required') 'An unclassified approved review was accepted.'
        $reviewInput | Add-Member -NotePropertyName humanCall -NotePropertyValue ([pscustomobject]@{ required = $true; reason = '' })
        Write-FactoryJsonAtomic $reviewPath $reviewInput
        $unexplained = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
            (Join-Path $PluginRoot 'scripts/record-review.ps1'), '-Repository', $repository, '-TaskId', $Id, '-ReviewPath', $reviewPath)
        Assert-PipelineCi ($unexplained.exitCode -ne 0 -and $unexplained.output -match 'humanCall.reason') 'My Call without a reason was accepted.'
        $reviewInput.humanCall.reason = 'Changes billing behavior.'
        foreach ($field in @(@('categories', @('sensitive-data')), @('plan', 'Publish after operator approval.'), @('risks', @('Behavior regression.')), @('rollback', 'Revert the task commit.'))) {
            $reviewInput.humanCall | Add-Member -NotePropertyName $field[0] -NotePropertyValue $field[1]
        }
    }
    Write-FactoryJsonAtomic $reviewPath $reviewInput
    $null = & (Join-Path $PluginRoot 'scripts/record-review.ps1') -Repository $repository -TaskId $Id -ReviewPath $reviewPath | ConvertFrom-Json -DateKind String
    $autoGoConfig = Read-FactoryJson $context.configPath
    $autoGoConfig.orchestrator.autoGoApprovedReviews = $true
    $reviewedState = Read-FactoryJson $context.statePath
    $approvalEvent = @(Get-FactoryOperatorActionEvents -State $reviewedState -Config $autoGoConfig | Where-Object taskId -eq $Id)[0]
    if ($MyCall) {
        Assert-PipelineCi ($approvalEvent.kind -eq 'my-call' -and $approvalEvent.humanDecision -and -not $approvalEvent.aiActionable) 'My Call review produced automatic GO.'
        $reviewedTask = Get-FactoryTask -State $reviewedState -TaskId $Id
        $reviewedTask.review.PSObject.Properties.Remove('humanCall')
        $legacyEvent = @(Get-FactoryOperatorActionEvents -State $reviewedState -Config $autoGoConfig | Where-Object taskId -eq $Id)[0]
        Assert-PipelineCi ($legacyEvent.kind -eq 'my-call' -and $legacyEvent.humanDecision) 'An unclassified legacy review produced automatic GO.'
        $reviewedTask.review | Add-Member -NotePropertyName humanCall -NotePropertyValue ([pscustomobject]@{ required = $false; reason = 'Conflicting risk note.' })
        $conflictingEvent = @(Get-FactoryOperatorActionEvents -State $reviewedState -Config $autoGoConfig | Where-Object taskId -eq $Id)[0]
        Assert-PipelineCi ($conflictingEvent.kind -eq 'my-call') 'A contradictory no-call classification produced automatic GO.'
    } elseif ($FactoryPluginCall) {
        Assert-PipelineCi ($approvalEvent.kind -eq 'my-call' -and $approvalEvent.humanDecision -and -not $approvalEvent.aiActionable) 'A Factory plugin MY CALL produced automatic GO.'
    } else {
        Assert-PipelineCi ($approvalEvent.kind -eq 'auto-go' -and $approvalEvent.aiActionable) 'Explicit ordinary review did not permit configured auto-go.'
    }
    if ($AutoGo) {
        $unconfigured = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
            (Join-Path $PluginRoot 'scripts/task-action.ps1'), '-Repository', $repository,
            '-TaskId', $Id, '-Action', 'go', '-AutoGo', '-ClaudeCommand', $fakeClaude)
        Assert-PipelineCi ($unconfigured.exitCode -ne 0) 'Automatic GO ignored the persisted policy.'
        Write-FactoryJsonAtomic $context.configPath $autoGoConfig
        $go = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File',
            (Join-Path $PluginRoot 'factory.ps1'), 'go', $Id, '--auto-go', '-Repository', $repository,
            '-ClaudeCommand', $fakeClaude)
        # This fixture disables the native daemon so publication stays under test control.
        Assert-PipelineCi ($go.exitCode -ne 0 -and $go.output -match 'Native scheduler is disabled') "CLI automatic GO did not reach the expected scheduler boundary: $($go.output)"
        $approved = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $Id
        Assert-PipelineCi ($approved.status -eq 'approved' -and $approved.approval.source -eq 'auto-go') 'CLI did not forward automatic GO provenance.'
    } else {
        $null = & (Join-Path $PluginRoot 'scripts/task-action.ps1') -Repository $repository -TaskId $Id -Action go -ClaudeCommand $fakeClaude | ConvertFrom-Json -DateKind String
    }
    return $task
}
function Save-PipelineCi { param($Journal)
    # Freeze the synthetic poll clock so this fixture never calls real GitHub.
    foreach ($entry in $Journal.entries) { $entry.lastPollAt = [DateTime]::UtcNow.AddDays(1).ToString('o') }
    $mutex = Enter-FactoryMutex "$($context.projectKey)-ci"
    try { Write-FactoryJsonAtomic (Get-FactoryCiPath $context) $Journal }
    finally { Exit-FactoryMutex $mutex }
}
try {
    Build-FactoryTestExecutable -Path (Join-Path $PluginRoot 'tests/FakeClaude.cs') -OutputAssembly $fakeClaude
    $null = Invoke-CiGit $repository @('init', '-b', 'develop')
    $null = Invoke-CiGit $repository @('config', 'user.name', 'CI fixture')
    $null = Invoke-CiGit $repository @('config', 'user.email', 'ci@example.test')
    $null = Invoke-CiGit $repository @('config', 'commit.gpgsign', 'false')
    $null = Invoke-CiGit $repository @('config', 'core.hooksPath', (Join-Path $pipelineTestRoot 'no-hooks'))
    [IO.File]::WriteAllText((Join-Path $repository 'README.md'), "CI pipeline fixture`n")
    $null = Invoke-CiGit $repository @('add', '.')
    $null = Invoke-CiGit $repository @('commit', '-m', 'initial')
    $null = Invoke-CiGit $pipelineTestRoot @('init', '--bare', $remote)
    $null = Invoke-CiGit $repository @('remote', 'add', 'origin', $remote)
    $null = Invoke-CiGit $repository @('push', '-u', 'origin', 'develop')
    $context = Invoke-CiScript 'project-context.ps1' @('-Initialize')
    $config = Read-FactoryJson $context.configPath
    $config.productionBranch = ''; $config.integrationTestCommands = @('git diff --check')
    $config.autoPushDevelopment = $true
    $config.repos = [pscustomobject]@{ exampleapp = [pscustomobject]@{ securityCommand = ''; securityPresentWhen = '' } }
    $config.nativeScheduler.enabled = $false
    $config.testLease.heartbeatSeconds = 1
    Write-FactoryJsonAtomic $context.configPath $config

    $task = New-CiApprovedTask 'ci-first' -MyCall
    Register-FactoryCiPublication -Context $context -Task $task -Slug fixture/project -Branch develop -Sha ('a' * 40)
    Save-PipelineCi (Read-FactoryCiJournal $context)
    $result = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    Assert-PipelineCi ($result.status -eq 'done') 'Pending CI prevented native local checks/push/cleanup.'
    Assert-PipelineCi ((Read-FactoryCiJournal $context).entries.Count -eq 1) 'Cleanup deleted CI history.'
    $lease = Get-CiLeaseStatus
    Assert-PipelineCi ($null -eq $lease.holder) 'Pending CI retained the publication test lease.'

    $task = New-CiApprovedTask 'ci-second'
    $journal = Read-FactoryCiJournal $context
    $entry = $journal.entries[0]
    Set-FactoryCiObservation $entry ([pscustomobject]@{ complete = $true; runs = @([pscustomobject]@{
        id = 501; run_attempt = 1; name = 'CI'; head_sha = $entry.sha; head_branch = 'develop'; event = 'push'
        status = 'completed'; conclusion = 'failure'
    }) })
    Save-PipelineCi $journal
    $before = Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop')
    $result = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    Assert-PipelineCi ($result.status -eq 'ci-blocked') 'Known failure did not block native publication.'
    Assert-PipelineCi ((Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop')) -eq $before) 'CI-blocked task pushed anyway.'
    $savedTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task.id
    Assert-PipelineCi ($savedTask.status -eq 'approved' -and $null -ne $savedTask.approval) 'CI gate discarded approval.'
    $status = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'), 'status', '-Repository', $repository, '-NoReconcile', '-ClaudeCommand', $fakeClaude)
    Assert-PipelineCi ($status.exitCode -eq 0 -and $status.stdout.Contains('PUBLICATIONS BLOCKED') -and $status.stdout.Contains('actions/runs/501')) "Status lost CI evidence: $($status.output)"
    $ack = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1'),
        'ci', 'acknowledge', $entry.sha, 'Operator authorizes repair publication.', '-Repository', $repository)
    Assert-PipelineCi ($ack.exitCode -eq 0 -and $ack.stdout.Contains('operator acknowledged; not green')) "Native acknowledgement failed: $($ack.output)"
    $result = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    Assert-PipelineCi ($result.status -eq 'done') 'Acknowledged CI failure prevented the repair publication.'
    Assert-PipelineCi ((Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop')) -ne $before) 'Repair was not published.'
    # CI goes red while local checks are running: the pre-push gate must catch
    # it, preserve approval and release the lane without changing the remote.
    $raceJournalPath = Join-Path $pipelineTestRoot 'red-during-checks.json'
    $journal = Read-FactoryCiJournal $context
    $journal.entries[0].failures[0].attempt = 2
    $journal.entries[0].failures[0].key = '501/2'
    Write-FactoryJsonAtomic $raceJournalPath $journal
    $commonLiteral = (Join-Path $PluginRoot 'scripts/factory-common.ps1').Replace("'", "''")
    $sourceLiteral = $raceJournalPath.Replace("'", "''")
    $targetLiteral = (Get-FactoryCiPath $context).Replace("'", "''")
    $raceCheck = ". '$commonLiteral'; `$m = Enter-FactoryMutex '$($context.projectKey)-ci'; try { Write-FactoryJsonAtomic '$targetLiteral' (Read-FactoryJson '$sourceLiteral') } finally { Exit-FactoryMutex `$m }; git diff --check"
    $task = New-CiApprovedTask 'ci-during-checks' @($raceCheck)
    $before = Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop')
    $result = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    Assert-PipelineCi ($result.status -eq 'ci-blocked') 'A CI failure observed during local checks was ignored.'
    Assert-PipelineCi ((Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop')) -eq $before) 'Pre-push gate allowed a known-red publication.'
    $savedTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task.id
    Assert-PipelineCi ($savedTask.status -eq 'approved' -and $savedTask.integration.status -eq 'validated') 'Pre-push block lost the locally validated approval.'
    $lease = Get-CiLeaseStatus
    Assert-PipelineCi ($null -eq $lease.holder) 'Pre-push CI block retained the test lease.'

    # Native security gates must prevent publication independently of worker
    # instructions, including after the operator explicitly approves a result.
    $null = Invoke-CiScript 'task-action.ps1' @('-TaskId', 'ci-during-checks', '-Action', 'hold')
    $journal = Read-FactoryCiJournal $context
    $null = Confirm-FactoryCiFailure -Context $context -Sha $journal.entries[0].sha -Reason 'Synthetic fixture authorizes the next publication.'
    $config.ciMonitoring.enabled = $false; $config.repo = 'exampleapp'
    $config.repos.exampleapp.securityPresentWhen = ''
    $config.repos.exampleapp.securityCommand = "Write-Output 'raw-scanner-data-do-not-relay'; Write-Output 'Summary: vulnerable dependency'; exit 1"
    Write-FactoryJsonAtomic $context.configPath $config
    $task = New-CiApprovedTask 'security-red'
    $before = Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop')
    $red = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PluginRoot 'scripts/integrate-task.ps1'), '-Repository', $repository, '-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    $savedTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task.id
    Assert-PipelineCi ($red.exitCode -ne 0 -and $savedTask.status -eq 'failed' -and $savedTask.security.summary -eq 'Summary: vulnerable dependency') 'Native pipeline accepted a vulnerable result.'
    Assert-PipelineCi (-not $red.output.Contains('raw-scanner-data-do-not-relay') -and (Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop')) -eq $before) 'Security failure leaked raw output or pushed.'

    $config.repos.exampleapp.securityCommand = "Write-Output 'Summary: clean'; exit 0"
    Write-FactoryJsonAtomic $context.configPath $config
    $task = New-CiApprovedTask 'merge-manual'
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        (Get-FactoryTask $state $task.id).brief = 'Merge gate: ask Alex before merging'
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $approvedTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task.id
    Assert-PipelineCi ($approvedTask.approval.source -eq 'operator') 'Manual GO lost its provenance.'
    $result = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    $savedTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task.id
    Assert-PipelineCi ($result.status -eq 'done' -and $null -eq $savedTask.mergeGate) 'Manual GO did not cover merge of its approved SHA.'

    $task = New-CiApprovedTask 'merge-confirmation' -AutoGo
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        (Get-FactoryTask $state $task.id).brief = 'Merge gate: ask Alex before merging'
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $before = Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop')
    $pending = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    Assert-PipelineCi ($pending.status -eq 'merge-gate' -and (Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop')) -eq $before) 'Merge gate allowed an unconfirmed publication.'
    $savedTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task.id
    Assert-PipelineCi ($savedTask.approval.source -eq 'auto-go') 'Automatic GO lost its provenance.'
    $tick = Invoke-CiScript 'factory-scheduler.ps1' @('-Action', 'tick', '-ClaudeCommand', $fakeClaude)
    Assert-PipelineCi ($tick.integratedCount -eq 0 -and @($tick.errors).Count -eq 0) 'Scheduler counted a pending merge gate as a publication or failure.'
    $confirmed = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PluginRoot 'factory.ps1'), 'merge', $task.id, '-Yes', '-Repository', $repository)
    Assert-PipelineCi ($confirmed.exitCode -eq 0) "Terminal confirmation failed: $($confirmed.output)"
    $result = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    $savedTask = Get-FactoryTask -State (Read-FactoryJson $context.statePath) -TaskId $task.id
    Assert-PipelineCi ($result.status -eq 'done' -and $savedTask.mergeGate.via -eq 'terminal' -and $savedTask.security.summary -eq 'Summary: clean') 'Confirmed clean result was not published with gate evidence.'

    # Model a local Factory installation during candidate checks using two
    # existing fixture commits. The worker and review still agree on origin/main.
    $installed = Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop')
    $base = Invoke-CiGit $remote @('rev-parse', 'refs/heads/develop^1')
    $null = Invoke-CiGit $remote @('update-ref', 'refs/heads/main', $base)
    $null = Invoke-CiGit $repository @('update-ref', 'refs/heads/main', $base)
    Write-FactoryJsonAtomic (Join-Path $repository 'MANIFEST.json') @{ name = 'ai-factory-plugin' }
    [IO.File]::WriteAllText((Join-Path $repository 'factory.ps1'), '# Factory source fixture')
    $config.developmentBranch = 'main'
    Write-FactoryJsonAtomic $context.configPath $config
    $task = New-CiApprovedTask 'unpublished-main' -FactoryPluginCall @("if ((git rev-parse refs/heads/main) -eq '$base') { git update-ref refs/heads/main $installed $base }")
    $approved = Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
    $result = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
    Assert-PipelineCi ($result.status -eq 'source-unpublished' -and $saved.integration.status -eq 'validated' -and
        (Invoke-CiGit $remote @('rev-parse', 'refs/heads/main')) -ceq $base) 'Publication missed a local advance during checks.'
    Assert-PipelineCi ($null -eq (Get-CiLeaseStatus).holder) 'Waiting for Factory main retained the test lane.'

    # Retrying while still ahead must stop before preparing the integrator.
    $integrator = Join-Path $context.worktreeRoot 'factory-integrator'
    $before = Invoke-CiGit $integrator @('rev-parse', 'HEAD')
    $result = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
    Assert-PipelineCi ($result.status -eq 'source-unpublished' -and $result.error -match 'ahead of origin/main') 'Pipeline missed unpublished Factory main.'
    Assert-PipelineCi ($saved.status -eq 'approved' -and $saved.approval.planHash -ceq $approved.approval.planHash) 'Waiting for Factory main changed approval.'
    Assert-PipelineCi ((Invoke-CiGit $integrator @('rev-parse', 'HEAD')) -ceq $before -and
        (Invoke-CiGit $remote @('rev-parse', 'refs/heads/main')) -ceq $base) 'Pipeline built or published a candidate excluding the installed repair.'

    # Once the installed repair is upstream, publish from a clean Factory main.
    # The two source markers above are fixture metadata, outside the test history.
    $null = Invoke-CiGit $repository @('push','origin','refs/heads/main:refs/heads/main')
    $null = Invoke-CiGit $repository @('switch', 'main')
    [IO.File]::AppendAllText((Join-Path $repository '.git/info/exclude'), "`n/MANIFEST.json`n/factory.ps1`n")
    $result = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    $published = Invoke-CiGit $remote @('rev-parse', 'refs/heads/main')
    $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
    Assert-PipelineCi ($result.status -eq 'done' -and $published -cne $installed -and
        (Invoke-CiGit $repository @('rev-parse', 'HEAD')) -ceq $published -and
        (Test-Path -LiteralPath (Join-Path $repository 'unpublished-main.txt'))) 'Verified publication left Factory main behind.'
    Assert-PipelineCi ($saved.integration.baseAdvances[0].actualBase -ceq $installed -and
        $saved.integration.baseAdvances[0].approvalCarriedForward -and $saved.integration.approvedAt -ceq $approved.approval.approvedAt) 'The source wait lost the original GO.'
    Assert-PipelineCi ($saved.integration.sourceCheckout.status -eq 'fast-forwarded' -and
        $saved.integration.sourceCheckout.previousCommit -ceq $installed -and
        $saved.integration.mergeCommit -ceq $published) 'Cleanup lost the Factory checkout audit.'

    $localFile = Join-Path $repository 'local-only.txt'
    [IO.File]::WriteAllText($localFile, 'preserve me')
    $task = New-CiApprovedTask 'source-dirty' -FactoryPluginCall
    $result = Invoke-CiScript 'integrate-task.ps1' @('-TaskId', $task.id, '-ClaudeCommand', $fakeClaude)
    $saved = Get-FactoryTask (Read-FactoryJson $context.statePath) $task.id
    Assert-PipelineCi ($result.status -eq 'done' -and $saved.integration.status -eq 'published' -and
        $saved.integration.sourceCheckout.status -eq 'pending' -and
        (Invoke-CiGit $remote @('rev-parse', 'refs/heads/main')) -cne $published -and
        (Invoke-CiGit $repository @('rev-parse', 'HEAD')) -ceq $published -and
        [IO.File]::ReadAllText($localFile) -ceq 'preserve me') 'Dirty Factory checkout was updated or invalidated publication.'
} finally {
    if ($null -eq $previousRuntime) { Remove-Item Env:CLAUDE_FACTORY_HOME -ErrorAction SilentlyContinue }
    else { $env:CLAUDE_FACTORY_HOME = $previousRuntime }
    $resolved = [IO.Path]::GetFullPath($pipelineTestRoot)
    if ((Split-Path $resolved -Leaf) -notlike 'factory-ci-pipeline-*' -or
        -not $resolved.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()), [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Unexpected pipeline fixture cleanup path.'
    }
    # A released test-lease heartbeat can briefly retain its working directory.
    for ($attempt = 0; $attempt -lt 40; $attempt++) {
        try { if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }; break }
        catch { if ($attempt -eq 39) { throw }; Start-Sleep -Milliseconds 250 }
    }
}
Write-Output 'Publication CI and quality gates passed (CI block/repair, pre-push race, security failure, merge wait and terminal confirmation).'
