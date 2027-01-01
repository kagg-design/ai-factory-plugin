#requires -Version 7.6
# From a saved reviewer choice to one team-owned PR, through real scheduler ticks.
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')
function Assert-Pipeline([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Invoke-PipelineGit([string]$Directory, [string[]]$Arguments) {
    $result = Invoke-FactoryNativeProcess git (@('-C',$Directory) + $Arguments)
    if ($result.exitCode) { throw $result.output }
    return $result.stdout.Trim()
}
function Invoke-PipelineScript([string]$Script, [string[]]$Arguments) {
    $result = Invoke-FactoryNativeProcess pwsh (@('-NoProfile','-File',(Join-Path $PluginRoot $Script)) + $Arguments + @('-Repository',$repo)) -TimeoutSeconds 90
    if ($result.exitCode) { throw "$Script $Arguments returned $($result.exitCode): $($result.output)" }
    return $result.stdout
}
function Get-PipelineLines([string]$Name, [string]$Pattern = '.') {
    $path = Join-Path $temp $Name
    if (-not (Test-Path -LiteralPath $path)) { return 0 }
    return @([IO.File]::ReadAllLines($path) | Where-Object { $_ -cmatch $Pattern }).Count
}
function Update-PipelineState([scriptblock]$Change) {
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        & $Change $state
        $state.active = $true
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
}
function Get-PipelineTask([string]$Id) { Get-FactoryTask (Read-FactoryJson $context.statePath) $Id }
function Set-PipelineReviewer([string]$Runtime, [string]$Model) {
    $config = Read-FactoryJson $context.configPath
    $config.reviewer.runtime = $Runtime
    $config.reviewer.model = $Model
    Write-FactoryJsonAtomic $context.configPath $config
}
function Add-PipelineTask([string]$Text) {
    $added = Invoke-PipelineScript scripts/enqueue-task.ps1 @('-LocalText',$Text,'-StartMode','auto','-NoResume') | ConvertFrom-Json
    return [string]$added.taskId
}
# Submit a finished worker result without starting a worker.
function Complete-PipelineTask([string]$Id, [string]$Name) {
    $worktree = Join-Path $context.worktreeRoot $Name
    $null = Invoke-PipelineGit $repo @('worktree','add','-q','-b',"factory-worker/$Name",$worktree,'origin/main')
    [IO.File]::WriteAllText((Join-Path $worktree 'change.txt'), "$Name`n")
    $null = Invoke-PipelineGit $worktree @('add','.')
    $null = Invoke-PipelineGit $worktree @('commit','-qm',"Change $Name")
    $commit = Invoke-PipelineGit $worktree @('rev-parse','HEAD')
    Update-PipelineState {
        param($state)
        $task = Get-FactoryTask $state $Id
        $task.branch = "factory-worker/$Name"
        $task.worktree = $worktree
        $task.commit = $commit
        $task.workerResult = [pscustomobject]@{ commit = $commit; status = 'completed'; tests = @(); notes = '' }
        $task.status = 'awaiting-review'
    }
}
function Invoke-PipelineTick {
    # Idle detection may deactivate the factory between fixture ticks.
    Update-PipelineState { }
    $tick = Invoke-PipelineScript scripts/factory-scheduler.ps1 @('-Action','tick','-ClaudeCommand',$claude) | ConvertFrom-Json
    Assert-Pipeline (-not $tick.errors.Count) "Scheduler tick failed: $($tick.errors -join '; ')"
}
function Get-DoctorReviewer([string[]]$Arguments = @(), [string[]]$Check = @('reviewer')) {
    $report = Invoke-PipelineScript scripts/factory-doctor.ps1 (@('-ClaudeCommand',$claude) + $Arguments) | ConvertFrom-Json
    return $report.checks | Where-Object name -in $Check
}

$previous = @{}
foreach ($key in @('CLAUDE_FACTORY_HOME','PATH','FACTORY_PIPELINE_FIXTURE','GIT_ALLOW_PROTOCOL','FACTORY_TEST_PR_REAL_GIT',
    'FACTORY_TEST_PR_BARE_REMOTE','FACTORY_TEST_PR_PUSH_REMOTE','FACTORY_TEST_PR_PUSH_SCENARIO','FACTORY_TEST_PR_GIT_LOG')) { $previous[$key] = [Environment]::GetEnvironmentVariable($key) }
$temp = [IO.Directory]::CreateTempSubdirectory('factory-reviewer-test-').FullName
try {
    $env:FACTORY_PIPELINE_FIXTURE = $temp
    $env:CLAUDE_FACTORY_HOME = Join-Path $temp 'private'
    $env:GIT_ALLOW_PROTOCOL = 'file'
    $repo = Join-Path $temp 'demo'
    $remote = Join-Path $temp 'remote.git'
    $null = Invoke-PipelineGit $temp @('init','-q','--bare',$remote)
    $null = Invoke-PipelineGit $temp @('init','-q','-b','main',$repo)
    $null = Invoke-PipelineGit $repo @('config','user.name','Pipeline test')
    $null = Invoke-PipelineGit $repo @('config','user.email','pipeline@example.test')
    [IO.File]::WriteAllText((Join-Path $repo 'README.md'), "Fixture`n")
    $null = Invoke-PipelineGit $repo @('add','.')
    $null = Invoke-PipelineGit $repo @('commit','-qm','Initial')
    $null = Invoke-PipelineGit $repo @('remote','add','origin',$remote)
    $null = Invoke-PipelineGit $repo @('push','-q','origin','main')
    $null = Invoke-PipelineGit $repo @('remote','set-url','origin','https://github.com/example/demo.git')

    # One fake for the Claude CLI and gh. The task text selects the verdict.
    $claude = Join-Path $temp 'claude.exe'
    Build-FactoryTestExecutable -OutputAssembly $claude -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
public static class PipelineClient {
    static string root = Environment.GetEnvironmentVariable("FACTORY_PIPELINE_FIXTURE");
    static string At(string name) { return Path.Combine(root, name); }
    public static int Main(string[] args) {
        string cmd = String.Join(" ", args);
        if (cmd == "--version") { Console.WriteLine("2.1.246 (Claude Code)"); return 0; }
        if (args[0] == "agents") { Console.WriteLine(File.Exists(At("agents")) ? File.ReadAllText(At("agents")) : "[]"); return 0; }
        if (args[0] == "mcp") return 0;
        if (args[0] == "--print") {
            Console.InputEncoding = new UTF8Encoding(false);
            string data = Console.In.ReadToEnd();
            string sha = Regex.Match(data, "\"commit\":\"([0-9a-f]{40})\"").Groups[1].Value;
            File.AppendAllText(At("reviews"), sha + " " + args[Array.IndexOf(args, "--model") + 1] + "\n");
            if (data.Contains("fixture-provider-error")) return 1;
            string verdict = data.Contains("fixture-rework") ? "changes-required" : "approved";
            Console.WriteLine("{\"commit\":\"" + sha + "\",\"verdict\":\"" + verdict + "\",\"summary\":\"Fixture review.\",\"riskNotes\":[]," +
                "\"humanCall\":{\"required\":false,\"reason\":\"\",\"categories\":[],\"plan\":\"\",\"risks\":[],\"rollback\":\"\"}}");
            return 0;
        }
        File.AppendAllText(At("requests"), cmd + "\n");
        if (cmd.StartsWith("pr checks ")) Console.WriteLine("[]");
        else if (cmd.Contains("/pulls?")) Console.WriteLine(File.Exists(At("opened")) ? "[" + File.ReadAllText(At("opened")) + "]" : "[]");
        else if (cmd.Contains("POST repos/example/demo/pulls")) { File.Copy(At("pull"), At("opened"), true); Console.WriteLine("{}"); }
        else if (cmd.EndsWith("GET repos/example/demo/pulls/7")) Console.WriteLine(File.ReadAllText(At("opened")));
        else return 2;
        return 0;
    }
}
'@
    Copy-Item -LiteralPath $claude -Destination (Join-Path $temp 'gh.exe')
    # PR opening reads the worker branch at the GitHub push URL. This Git answers from the local bare repository.
    $gitShim = [IO.Directory]::CreateDirectory((Join-Path $temp 'git-shim')).FullName
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakePrGit.cs') -OutputAssembly (Join-Path $gitShim 'git.exe')
    $env:FACTORY_TEST_PR_REAL_GIT = (Get-Command git).Source
    $env:FACTORY_TEST_PR_BARE_REMOTE = $env:FACTORY_TEST_PR_PUSH_REMOTE = $remote
    $env:FACTORY_TEST_PR_PUSH_SCENARIO = $null
    $env:FACTORY_TEST_PR_GIT_LOG = Join-Path $temp 'pr-git.log'
    $env:PATH = "$gitShim;$temp;$($previous.PATH)"

    # Declined first: tasks queued now keep the in-session review for good.
    $null = Invoke-PipelineScript factory.ps1 @('init','--mode','pr-only','--ci-only','--yes')
    $context = Invoke-PipelineScript scripts/project-context.ps1 @('-Initialize') | ConvertFrom-Json -DateKind String
    $null = Invoke-PipelineGit $repo @('remote','set-url','origin',$remote)
    $null = Invoke-PipelineGit $repo @('remote','set-url','--push','origin','git@github.com:example/demo.git')
    $check = Get-DoctorReviewer
    Assert-Pipeline ($check.passed -and $check.severity -eq 'info' -and $check.detail -match 'in-session review' -and $check.detail -match 'factory config edit') "Doctor hid the in-session review: $($check.detail)"
    $older = Add-PipelineTask 'Older task, fixture-rework'
    Assert-Pipeline ($null -eq (Get-FactoryNestedValue (Get-PipelineTask $older) 'reviewer')) 'A task without a configured reviewer recorded one.'

    Set-PipelineReviewer 'claude' 'fixture-review'
    $check = Get-DoctorReviewer
    Assert-Pipeline ($check.passed -and $check.detail -match '^claude/fixture-review via ' -and $check.detail -match 'Local client found, provider access and model not verified' -and
        $check.detail -match 'opens the PR without a chat instruction') "Doctor misreported the reviewer: $($check.detail)"
    Assert-Pipeline ((Get-PipelineLines 'reviews') -eq 0) 'Doctor called the reviewer model.'
    $approved = Add-PipelineTask 'Approved change'
    $failing = Add-PipelineTask 'fixture-provider-error'
    $rework = Add-PipelineTask 'fixture-rework'
    $dirty = Add-PipelineTask 'Missing evidence'
    $switched = Add-PipelineTask 'Switched provider'
    $pinned = (Get-PipelineTask $approved).reviewer
    Assert-Pipeline ($pinned.runtime -ceq 'claude' -and $pinned.model -ceq 'fixture-review') 'Intake did not pin the reviewer.'
    # Hold everything so that ticks start no worker.
    Update-PipelineState { param($state) foreach ($task in $state.tasks) { $task.status = 'held' } }

    Complete-PipelineTask $older 'older'
    Complete-PipelineTask $approved 'approved'
    $task = Get-PipelineTask $approved
    $null = Invoke-PipelineGit $task.worktree @('push','-q',$remote,"$($task.commit):refs/heads/$($task.branch)")
    $pull = @{number=7;html_url='https://github.com/example/demo/pull/7';state='open';merge_commit_sha=$null
        head=@{sha=$task.commit;ref=$task.branch;repo=@{full_name='example/demo'}}
        base=@{ref='main';repo=@{full_name='example/demo'}}}
    [IO.File]::WriteAllText((Join-Path $temp 'pull'),($pull | ConvertTo-Json -Depth 6 -Compress))
    $session = [ordered]@{ id='11111111'; sessionId='11111111-2222-4333-8444-555555555555'; name='worker'; cwd=$task.worktree; state='working'; pid=$PID }
    [IO.File]::WriteAllText((Join-Path $temp 'agents'),(ConvertTo-Json -InputObject @($session) -Compress))
    Update-PipelineState { param($state) (Get-FactoryTask $state $approved).backgroundSession = [pscustomobject]$session }
    Invoke-PipelineTick
    Assert-Pipeline ((Get-PipelineLines 'reviews') -eq 0 -and (Get-PipelineLines 'requests') -eq 0) 'A running worker or an older task was reviewed.'

    Update-PipelineState { param($state) (Get-FactoryTask $state $approved).backgroundSession.state = 'done' }
    [IO.File]::WriteAllText((Join-Path $temp 'agents'),'[]')
    foreach ($round in 1,2) {
        Invoke-PipelineTick
        $task = Get-PipelineTask $approved
        Assert-Pipeline ((Get-PipelineLines 'reviews' "^$($task.commit) fixture-review$") -eq 1 -and (Get-PipelineLines 'reviews') -eq 1) "Tick $round did not leave exactly one review of the current commit."
        Assert-Pipeline ((Get-PipelineLines 'requests' 'POST ') -eq 1) "Tick $round did not leave exactly one PR."
        Assert-Pipeline ((Get-PipelineLines 'pr-git.log' '^ls-remote push-url ') -ge 1 -and (Get-PipelineLines 'pr-git.log' '^push ') -eq 0) "Tick $round pushed a branch that the remote already had."
        Assert-Pipeline ($task.status -eq 'pr-checks' -and $task.pr.number -eq 7 -and $task.review.automatic -and
            $null -eq $task.approval -and $null -eq $task.integration) "Tick $round changed the team handoff: $($task.status)."
    }

    # None of these may open a PR, repeat or try another provider.
    Complete-PipelineTask $failing 'failing'
    Complete-PipelineTask $rework 'rework'
    Complete-PipelineTask $dirty 'dirty'
    [IO.File]::WriteAllText((Join-Path (Get-PipelineTask $dirty).worktree 'untracked.txt'), 'left over')
    foreach ($round in 1..4) { Invoke-PipelineTick }
    Assert-Pipeline ((Get-PipelineLines 'reviews') -eq 3) 'A failed, rejected or incomplete review was repeated or sent without evidence.'
    $task = Get-PipelineTask $failing
    Assert-Pipeline ($task.reviewFailure.commit -ceq $task.commit -and $task.reviewFailure.message -match 'claude/fixture-review' -and $null -eq $task.review) 'A provider error was not reported.'
    Assert-Pipeline ((Get-PipelineTask $rework).review.verdict -eq 'changes-required') 'The rejection was lost.'
    Assert-Pipeline ((Get-PipelineTask $dirty).reviewFailure.message -match 'clean text diff') 'Missing evidence was not reported.'

    # New settings leave queued tasks with their own reviewer.
    Set-PipelineReviewer 'codex' 'other-review'
    Complete-PipelineTask $switched 'switched'
    Invoke-PipelineTick
    $task = Get-PipelineTask $switched
    Assert-Pipeline ($task.reviewer.runtime -ceq 'claude' -and $task.reviewFailure.commit -ceq $task.commit -and $null -eq $task.review) 'A queued task moved to the new provider.'
    Assert-Pipeline ($null -eq (Get-PipelineTask $older).review -and (Get-PipelineLines 'reviews') -eq 3) 'An older task was reviewed automatically.'
    Set-PipelineReviewer 'claude' 'current-review'
    $manual = Invoke-PipelineScript factory.ps1 @('review',$older,'-ClaudeCommand',$claude,'-NoReconcile')
    Assert-Pipeline ($manual -match 'claude/current-review changes-required' -and (Get-PipelineLines 'reviews' 'current-review$') -eq 1) "Explicit review ignored the current settings: $manual"

    Assert-Pipeline ((Get-PipelineLines 'requests' 'POST ') -eq 1 -and (Get-PipelineLines 'requests' 'PUT |PATCH |DELETE |/merge') -eq 0) 'An unapproved task reached GitHub or a PR was merged.'
    Assert-Pipeline (-not @((Read-FactoryJson $context.statePath).tasks | Where-Object { $_.approval }).Count) 'A review issued GO.'
    # Doctor names who controls the merge or push for both auto-GO settings.
    $config = Read-FactoryJson $context.configPath
    foreach ($autoGo in $false,$true) {
        $config.orchestrator.autoGoApprovedReviews = $autoGo
        $config.publication.mode = 'direct'
        $routes = @(@{ action = 'push'; text = (Get-FactoryReviewRoute $config).publication })
        $config.publication.mode = 'pr'
        Write-FactoryJsonAtomic $context.configPath $config
        $detail = (Get-DoctorReviewer).detail
        Assert-Pipeline ($detail -cmatch 'not verified\. An approved review') "Doctor joined the route badly: $detail"
        $routes += @{ action = 'merge'; text = $detail }
        foreach ($route in $routes) {
            $manualGo = $route.text.Contains("GO still controls the $($route.action).")
            $automaticGo = $route.text.Contains("Auto-GO is on: an eligible approval without MY CALL issues GO, so the $($route.action) needs no operator step")
            Assert-Pipeline ($manualGo -eq (-not $autoGo) -and $automaticGo -eq $autoGo) "Wrong GO wording with auto-GO ${autoGo}: $($route.text)"
        }
    }
    $config.orchestrator.autoGoApprovedReviews = $false
    $config.publication.mode = 'other'
    Write-FactoryJsonAtomic $context.configPath $config
    $invalid = @(Get-DoctorReviewer -Check 'reviewer','publicationPipeline','projectProfile')
    Assert-Pipeline ($invalid.Count -eq 3 -and -not @($invalid | Where-Object { $_.detail -notmatch "Unsupported factory publication mode 'other'" }).Count -and
        (@($invalid | Where-Object passed).name -join ',') -ceq 'reviewer') "Doctor misreported the invalid delivery mode: $($invalid | ConvertTo-Json -Compress)"
    $config.publication.mode = 'pr-only'
    $config.reviewer.runtime = 'codex'
    Write-FactoryJsonAtomic $context.configPath $config
    $check = Get-DoctorReviewer @('-CodexCommand',(Join-Path $temp 'missing-client.exe'))
    Assert-Pipeline (-not $check.passed -and $check.severity -eq 'required' -and $check.detail -match 'Local client missing, provider access and model not verified') "Doctor accepted a missing reviewer client: $($check.detail)"
    $config.allowedProviders = @('claude')
    $config.reviewer.runtime = 'codex'
    Write-FactoryJsonAtomic $context.configPath $config
    $check = Get-DoctorReviewer
    Assert-Pipeline (-not $check.passed -and $check.severity -eq 'required' -and $check.detail -match 'allowedProviders') 'Doctor accepted a disallowed reviewer.'
    Write-Output 'Reviewer pipeline passed (pinned choice, one review, one PR, failures without PR, no GO or merge).'
} finally {
    foreach ($key in $previous.Keys) { [Environment]::SetEnvironmentVariable($key,$previous[$key]) }
    $parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\','/')
    if ([IO.Path]::GetDirectoryName($temp) -eq $parent -and (Split-Path $temp -Leaf) -like 'factory-reviewer-test-*') {
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}
