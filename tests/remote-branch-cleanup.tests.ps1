#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
$ErrorActionPreference = 'Stop'

function Assert-RemoteCleanup { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Invoke-RemoteCleanupGit {
    param([string]$Directory, [string[]]$Arguments)
    $command = if ($env:FACTORY_TEST_REMOTE_REAL_GIT) { $env:FACTORY_TEST_REMOTE_REAL_GIT } else { 'git' }
    $run = Invoke-FactoryNativeProcess $command (@('-C', $Directory) + $Arguments)
    if ($run.exitCode -ne 0) { throw "git $($Arguments -join ' '): $($run.output)" }
    return ([string]$run.stdout).Trim()
}
function Get-RemoteCleanupRef {
    param([string]$Directory, [string]$Branch)
    $run = Invoke-FactoryNativeProcess git @('-C', $Directory, 'show-ref', '--verify', "refs/heads/$Branch")
    if ($run.exitCode -ne 0) { return '' }
    return ([string]$run.stdout -split '\s+')[0]
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-remote-branches-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$remote = Join-Path $fixture 'remote.git'
$savedHome = $env:CLAUDE_FACTORY_HOME
$savedPath = $env:PATH
$previousClaudeCommand = $env:CLAUDE_FACTORY_CLAUDE_COMMAND
$previousSessionRegistry = $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE
$savedPull11 = $env:FACTORY_TEST_REMOTE_PR11
$savedPull12 = $env:FACTORY_TEST_REMOTE_PR12
$savedPull13 = $env:FACTORY_TEST_REMOTE_PR13
$savedPull14 = $env:FACTORY_TEST_REMOTE_PR14
$savedPull15 = $env:FACTORY_TEST_REMOTE_PR15
$savedPull16 = $env:FACTORY_TEST_REMOTE_PR16
$savedOpen = $env:FACTORY_TEST_REMOTE_OPEN
$savedRealGit = $env:FACTORY_TEST_REMOTE_REAL_GIT
$savedBare = $env:FACTORY_TEST_REMOTE_BARE
$savedDenyDelete = $env:FACTORY_TEST_REMOTE_DENY_DELETE
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    Set-FactoryTestClaude $fixture
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
    $null = Invoke-RemoteCleanupGit $repository @('init', '-b', 'develop')
    $null = Invoke-RemoteCleanupGit $repository @('config', 'user.name', 'Branch fixture')
    $null = Invoke-RemoteCleanupGit $repository @('config', 'user.email', 'branch@example.test')
    $null = Invoke-RemoteCleanupGit $repository @('config', 'commit.gpgsign', 'false')
    [IO.File]::WriteAllText((Join-Path $repository 'README.md'), "base`n")
    $null = Invoke-RemoteCleanupGit $repository @('add', '.')
    $null = Invoke-RemoteCleanupGit $repository @('commit', '-m', 'base')
    $null = Invoke-RemoteCleanupGit $fixture @('init', '--bare', $remote)
    [IO.File]::WriteAllText((Join-Path $remote 'objects/info/alternates'),
        ((Join-Path $repository '.git/objects').Replace('\', '/') + "`n"))
    $null = Invoke-RemoteCleanupGit $repository @('remote', 'add', 'origin', $remote)
    $base = Invoke-RemoteCleanupGit $repository @('rev-parse', 'HEAD')
    $null = Invoke-RemoteCleanupGit $remote @('update-ref', 'refs/heads/develop', $base)
    $null = Invoke-RemoteCleanupGit $repository @('update-ref', 'refs/remotes/origin/develop', $base)
    $context = (& pwsh -NoProfile -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize) |
        ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.publication.mode = 'pr'
    $config.productionBranch = 'master'
    Write-FactoryJsonAtomic $context.configPath $config

    $branch = 'factory-worker/published-a1'
    $promote = 'factory-promote/published'
    $worktree = Join-Path $context.worktreeRoot 'published'
    $null = Invoke-RemoteCleanupGit $repository @('worktree', 'add', '-b', $branch, $worktree, 'develop')
    [IO.File]::WriteAllText((Join-Path $worktree 'published.txt'), "published`n")
    $null = Invoke-RemoteCleanupGit $worktree @('add', '.')
    $null = Invoke-RemoteCleanupGit $worktree @('commit', '-m', 'published')
    $commit = Invoke-RemoteCleanupGit $worktree @('rev-parse', 'HEAD')
    foreach ($ref in @('develop', 'master', $branch, $promote)) {
        $null = Invoke-RemoteCleanupGit $remote @('update-ref', "refs/heads/$ref", $commit)
    }
    $null = Invoke-RemoteCleanupGit $repository @('update-ref', 'refs/remotes/origin/develop', $commit)
    $null = Invoke-RemoteCleanupGit $repository @('update-ref', 'refs/remotes/origin/master', $commit)

    $slug = 'example/branch-fixture'
    $pulls = @{
        '11' = @{number=11;html_url="https://github.com/$slug/pull/11";state='closed';merged=$true;merged_at=(Get-FactoryUtcTimestamp)
            head=@{sha=$commit;ref=$branch;repo=@{full_name=$slug}};base=@{ref='develop';repo=@{full_name=$slug}}}
        '12' = @{number=12;html_url="https://github.com/$slug/pull/12";state='closed';merged=$true;merged_at=(Get-FactoryUtcTimestamp)
            head=@{sha=$commit;ref=$promote;repo=@{full_name=$slug}};base=@{ref='master';repo=@{full_name=$slug}}}
    }
    $fakeGh = @'
using System;
public static class FakeRemoteBranchGh {
    public static int Main(string[] args) {
        if (args.Length != 6 || args[0] != "api" || args[1] != "--hostname" || args[2] != "github.com" ||
            args[3] != "--method" || args[4] != "GET") return 2;
        string endpoint = args[5];
        if (endpoint.StartsWith("repos/example/branch-fixture/pulls?state=open&head=")) {
            Console.WriteLine(Environment.GetEnvironmentVariable("FACTORY_TEST_REMOTE_OPEN") ?? "[]"); return 0;
        }
        if (!endpoint.StartsWith("repos/example/branch-fixture/pulls/")) return 3;
        string number = endpoint.Substring(endpoint.LastIndexOf('/') + 1);
        string json = Environment.GetEnvironmentVariable("FACTORY_TEST_REMOTE_PR" + number) ?? "";
        if (json.Length == 0) return 4;
        Console.WriteLine(json); return 0;
    }
}
'@
    Build-FactoryTestExecutable -TypeDefinition $fakeGh -OutputAssembly (Join-Path $fixture 'gh.exe')
    $fakeGit = @'
using System;
using System.Diagnostics;
public static class FakeRemoteBranchGit {
    static int Run(string[] args, bool quiet = false) {
        var start = new ProcessStartInfo(Environment.GetEnvironmentVariable("FACTORY_TEST_REMOTE_REAL_GIT"));
        string[] quoted = Array.ConvertAll(args, arg => "\"" + arg.Replace("\\", "\\\\").Replace("\"", "\\\"") + "\"");
        start.Arguments = String.Join(" ", quoted);
        start.UseShellExecute = false; start.RedirectStandardOutput = true; start.RedirectStandardError = true;
        using (var process = Process.Start(start)) {
            string output = process.StandardOutput.ReadToEnd();
            string error = process.StandardError.ReadToEnd();
            process.WaitForExit();
            if (!quiet) { Console.Out.Write(output); Console.Error.Write(error); }
            return process.ExitCode;
        }
    }
    public static int Main(string[] args) {
        int fetch = Array.IndexOf(args, "fetch");
        if (fetch >= 0) return 0;
        int remote = Array.IndexOf(args, "ls-remote");
        if (remote >= 0) {
            string bare = Environment.GetEnvironmentVariable("FACTORY_TEST_REMOTE_BARE");
            string reference = args[args.Length - 1];
            if (Run(new[] { "-C", bare, "show-ref", "--verify", "--quiet", reference }, true) != 0) return 0;
            return Run(new[] { "-C", bare, "show-ref", "--verify", reference });
        }
        int push = Array.IndexOf(args, "push");
        if (push >= 0) {
            if (Environment.GetEnvironmentVariable("FACTORY_TEST_REMOTE_DENY_DELETE") == "1") {
                Console.Error.WriteLine("Synthetic remote deletion failure."); return 9;
            }
            string lease = "";
            foreach (string arg in args) if (arg.StartsWith("--force-with-lease=")) lease = arg.Substring(19);
            string[] parts = lease.Split(':');
            if (parts.Length != 2 || args[args.Length - 1] != ":" + parts[0]) return 7;
            string bare = Environment.GetEnvironmentVariable("FACTORY_TEST_REMOTE_BARE");
            return Run(new[] { "-C", bare, "update-ref", "-d", parts[0], parts[1] });
        }
        return Run(args);
    }
}
'@
    $env:FACTORY_TEST_REMOTE_REAL_GIT = (Get-Command git).Source
    $env:FACTORY_TEST_REMOTE_BARE = $remote
    Build-FactoryTestExecutable -TypeDefinition $fakeGit -OutputAssembly (Join-Path $fixture 'git.exe')
    $env:PATH = "$fixture;$savedPath"
    $env:FACTORY_TEST_REMOTE_PR11 = $pulls['11'] | ConvertTo-Json -Compress -Depth 10
    $env:FACTORY_TEST_REMOTE_PR12 = $pulls['12'] | ConvertTo-Json -Compress -Depth 10
    $env:FACTORY_TEST_REMOTE_OPEN = '[]'
    $null = Invoke-RemoteCleanupGit $repository @('remote', 'set-url', '--push', 'origin', 'git@github.com:example/branch-fixture.git')

    $now = Get-FactoryUtcTimestamp
    $task = [pscustomobject]@{
        id='published';title='Published PR';status='production';branch=$branch;worktree=$worktree;commit=$commit
        publicationMode='pr';backgroundSession=$null;approval=$null;createdAt=$now;updatedAt=$now
        pr=[pscustomobject]@{status='merged';repository=$slug;branch=$branch;base='develop';commit=$commit;number=11;url="https://github.com/$slug/pull/11"}
        integration=[pscustomobject]@{status='published';taskCommit=$commit;mergeCommit=$commit}
        production=[pscustomobject]@{status='published';taskCommit=$commit;sourceCommit=$commit;branch=$promote;prNumber=12;targetBranch='master'}
    }
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @($task)
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
    $run = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/cleanup-task.ps1'),
        '-Repository', $repository, '-TaskId', 'published', '-FinalizePublication') -TimeoutSeconds 120
    Assert-RemoteCleanup ($run.exitCode -eq 0) "Published cleanup failed: $($run.output)"
    $done = Get-FactoryTask (Read-FactoryJson $context.statePath) 'published'
    $cleanupResult = $run.stdout | ConvertFrom-Json -DateKind String
    Assert-RemoteCleanup ($done.status -eq 'done' -and
        @($done.cleanup.artifacts.remoteBranches | Where-Object status -eq 'deleted').Count -eq 2 -and
        @($cleanupResult.remoteBranches | Where-Object status -eq 'deleted').Count -eq 2) 'Published task did not record both remote deletions.'
    Assert-RemoteCleanup (-not (Get-RemoteCleanupRef $remote $branch)) 'Published worker branch remains on remote.'
    Assert-RemoteCleanup (-not (Get-RemoteCleanupRef $remote $promote)) 'Published promotion branch remains on remote.'
    Assert-RemoteCleanup ((Get-RemoteCleanupRef $remote 'develop') -eq $commit -and (Get-RemoteCleanupRef $remote 'master') -eq $commit) 'Configured branches changed.'

    function Add-RejectedFixtureTask {
        param([string]$Id, [int]$Number, [string]$RemoteTip = '')
        $rejectedBranch = "factory-worker/$Id-a1"
        $rejectedWorktree = Join-Path $context.worktreeRoot $Id
        $null = Invoke-RemoteCleanupGit $repository @('worktree', 'add', '-b', $rejectedBranch, $rejectedWorktree, 'develop')
        [IO.File]::WriteAllText((Join-Path $rejectedWorktree 'change.txt'), "$Id`n")
        $null = Invoke-RemoteCleanupGit $rejectedWorktree @('add', '.')
        $null = Invoke-RemoteCleanupGit $rejectedWorktree @('commit', '-m', $Id)
        $rejectedCommit = Invoke-RemoteCleanupGit $rejectedWorktree @('rev-parse', 'HEAD')
        $tip = if ($RemoteTip) { $RemoteTip } else { $rejectedCommit }
        $null = Invoke-RemoteCleanupGit $remote @('update-ref', "refs/heads/$rejectedBranch", $tip)
        $rejectedPull = @{
            number=$Number;html_url="https://github.com/$slug/pull/$Number";state='closed';merged=$false;merged_at=$null
            head=@{sha=$rejectedCommit;ref=$rejectedBranch;repo=@{full_name=$slug}}
            base=@{ref='develop';repo=@{full_name=$slug}}
        }
        [Environment]::SetEnvironmentVariable("FACTORY_TEST_REMOTE_PR$Number", ($rejectedPull | ConvertTo-Json -Compress -Depth 10))
        $rejectedTask = [pscustomobject]@{
            id=$Id;title=$Id;status='blocked';branch=$rejectedBranch;worktree=$rejectedWorktree;commit=$rejectedCommit
            publicationMode='pr';backgroundSession=$null;approval=$null;createdAt=(Get-FactoryUtcTimestamp);updatedAt=(Get-FactoryUtcTimestamp)
            pr=[pscustomobject]@{status='open';repository=$slug;branch=$rejectedBranch;base='develop';commit=$rejectedCommit
                number=$Number;url="https://github.com/$slug/pull/$Number"}
        }
        $taskMutex = Enter-FactoryMutex $context.projectKey
        try {
            $taskState = Read-FactoryJson $context.statePath
            $taskState.tasks = @($taskState.tasks) + @($rejectedTask)
            Write-FactoryJsonAtomic $context.statePath $taskState
        } finally { Exit-FactoryMutex $taskMutex }
        return $rejectedBranch
    }
    function Invoke-RejectedFixtureTask {
        param([string]$Id)
        $rejectRun = Invoke-FactoryNativeProcess pwsh @('-NoProfile', '-File', (Join-Path $PluginRoot 'scripts/reject-task.ps1'),
            '-Repository', $repository, '-TaskId', $Id, '-Yes') -TimeoutSeconds 120
        Assert-RemoteCleanup ($rejectRun.exitCode -eq 0) "Reject $Id failed: $($rejectRun.output)"
        return $rejectRun.stdout | ConvertFrom-Json -DateKind String
    }

    $rejectedBranch = Add-RejectedFixtureTask -Id 'rejected' -Number 13
    $rejected = Invoke-RejectedFixtureTask -Id 'rejected'
    Assert-RemoteCleanup ($rejected.removedFromState -and -not (Get-RemoteCleanupRef $remote $rejectedBranch) -and
        @($rejected.remoteBranches | Where-Object status -eq 'deleted').Count -eq 1) 'Closed rejected PR left its remote worker branch.'

    $openBranch = Add-RejectedFixtureTask -Id 'still-open' -Number 14
    $env:FACTORY_TEST_REMOTE_OPEN = '[{"number":99}]'
    $openResult = Invoke-RejectedFixtureTask -Id 'still-open'
    Assert-RemoteCleanup ((Get-RemoteCleanupRef $remote $openBranch) -and
        @($openResult.remoteBranches | Where-Object status -eq 'skipped').Count -eq 1) 'Branch with another open PR was deleted or not reported.'
    $env:FACTORY_TEST_REMOTE_OPEN = '[]'

    $movedBranch = Add-RejectedFixtureTask -Id 'moved' -Number 15 -RemoteTip $base
    $movedResult = Invoke-RejectedFixtureTask -Id 'moved'
    Assert-RemoteCleanup ((Get-RemoteCleanupRef $remote $movedBranch) -eq $base -and
        @($movedResult.remoteBranches | Where-Object status -eq 'skipped').Count -eq 1) 'Moved remote branch tip was deleted or not reported.'

    $failedBranch = Add-RejectedFixtureTask -Id 'failed-delete' -Number 16
    $env:FACTORY_TEST_REMOTE_DENY_DELETE = '1'
    $failedResult = Invoke-RejectedFixtureTask -Id 'failed-delete'
    Assert-RemoteCleanup ($failedResult.removedFromState -and (Get-RemoteCleanupRef $remote $failedBranch) -and
        @($failedResult.remoteBranches | Where-Object status -eq 'failed').Count -eq 1 -and
        @((Read-FactoryJson $context.statePath).tasks | Where-Object id -eq 'failed-delete').Count -eq 0) 'Failed deletion was not reported as a terminal outcome.'
    $env:FACTORY_TEST_REMOTE_DENY_DELETE = $null
    Assert-RemoteCleanup ((Get-RemoteCleanupRef $remote 'develop') -eq $commit -and (Get-RemoteCleanupRef $remote 'master') -eq $commit) 'Configured branches changed during rejection.'
    Write-Host 'Remote branch cleanup tests passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $savedHome
    $env:PATH = $savedPath
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $previousClaudeCommand
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $previousSessionRegistry
    $env:FACTORY_TEST_REMOTE_PR11 = $savedPull11
    $env:FACTORY_TEST_REMOTE_PR12 = $savedPull12
    $env:FACTORY_TEST_REMOTE_PR13 = $savedPull13
    $env:FACTORY_TEST_REMOTE_PR14 = $savedPull14
    $env:FACTORY_TEST_REMOTE_PR15 = $savedPull15
    $env:FACTORY_TEST_REMOTE_PR16 = $savedPull16
    $env:FACTORY_TEST_REMOTE_OPEN = $savedOpen
    $env:FACTORY_TEST_REMOTE_REAL_GIT = $savedRealGit
    $env:FACTORY_TEST_REMOTE_BARE = $savedBare
    $env:FACTORY_TEST_REMOTE_DENY_DELETE = $savedDenyDelete
    Write-Host "Remote branch fixture: $fixture"
}
