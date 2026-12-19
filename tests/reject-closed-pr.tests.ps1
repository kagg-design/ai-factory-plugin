#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

. (Join-Path $PSScriptRoot 'test-executable.ps1')
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/completed-archive.ps1')
$ErrorActionPreference = 'Stop'

function Assert-RejectPr { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Invoke-RejectPrGit {
    param([string]$Directory, [string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess git (@('-C', $Directory) + $Arguments)
    if ($run.exitCode -ne 0) { throw $run.output }
    return ([string]$run.stdout).Trim()
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-reject-closed-pr-' + [Guid]::NewGuid().ToString('N'))
$repository = Join-Path $fixture 'repository'
$previousHome = $env:CLAUDE_FACTORY_HOME
$previousPath = $env:PATH
$previousClaudeCommand = $env:CLAUDE_FACTORY_CLAUDE_COMMAND
$previousSessionRegistry = $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE
$previousResponse = $env:FACTORY_TEST_REJECT_PR_RESPONSE
try {
    $null = New-Item -ItemType Directory -Path $repository -Force
    Set-FactoryTestClaude $fixture
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
    $null = Invoke-RejectPrGit $repository @('init', '-b', 'develop')
    $null = Invoke-RejectPrGit $repository @('config', 'user.name', 'Reject fixture')
    $null = Invoke-RejectPrGit $repository @('config', 'user.email', 'reject@example.test')
    $null = Invoke-RejectPrGit $repository @('config', 'commit.gpgsign', 'false')
    [IO.File]::WriteAllText((Join-Path $repository 'README.md'), "fixture`n")
    $null = Invoke-RejectPrGit $repository @('add', '.')
    $null = Invoke-RejectPrGit $repository @('commit', '-m', 'initial')
    $context = (& pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize) |
        ConvertFrom-Json -DateKind String
    $config = Read-FactoryJson $context.configPath
    $config.productionBranch = ''
    Write-FactoryJsonAtomic $context.configPath $config

    $fakeGh = @'
using System;
public static class FakeRejectGh {
    public static int Main(string[] args) {
        if (args.Length != 6 || args[0] != "api" || args[1] != "--hostname" ||
            args[2] != "github.com" || args[3] != "--method" || args[4] != "GET" ||
            args[5] != "repos/example/reject-fixture/pulls/17") return 2;
        string response = Environment.GetEnvironmentVariable("FACTORY_TEST_REJECT_PR_RESPONSE");
        if (String.IsNullOrEmpty(response)) return 3;
        Console.WriteLine(response);
        return 0;
    }
}
'@
    Build-FactoryTestExecutable -TypeDefinition $fakeGh -OutputAssembly (Join-Path $fixture 'gh.exe')
    $env:PATH = "$fixture;$previousPath"

    $base = Invoke-RejectPrGit $repository @('rev-parse', 'HEAD')
    $branch = 'factory-worker/closed-pr'
    $worktree = Join-Path $context.worktreeRoot 'closed-pr'
    $null = Invoke-RejectPrGit $repository @('worktree', 'add', '-b', $branch, $worktree, 'develop')
    [IO.File]::WriteAllText((Join-Path $worktree 'superseded.txt'), "unmerged`n")
    $null = Invoke-RejectPrGit $worktree @('add', '.')
    $null = Invoke-RejectPrGit $worktree @('commit', '-m', 'superseded worker commit')
    $commit = Invoke-RejectPrGit $worktree @('rev-parse', 'HEAD')
    Assert-RejectPr ($commit -cne $base) 'Fixture commit must be unmerged.'

    $task = [pscustomobject]@{
        id = 'closed-pr'; title = 'Closed PR task'; status = 'blocked'; branch = $branch
        worktree = $worktree; commit = $commit; backgroundSession = $null; approval = $null
        pr = [pscustomobject]@{
            status = 'open'; number = 17; repository = 'example/reject-fixture'; branch = $branch
            base = 'develop'; commit = $base; url = 'https://github.com/example/reject-fixture/pull/17'
        }
        createdAt = Get-FactoryUtcTimestamp; updatedAt = Get-FactoryUtcTimestamp
    }
    $state = Read-FactoryJson $context.statePath
    $state.tasks = @($task)
    $mutex = Enter-FactoryMutex $context.projectKey
    try { Write-FactoryJsonAtomic $context.statePath $state }
    finally { Exit-FactoryMutex $mutex }

    $pull = @{
        number = 17; html_url = 'https://github.com/example/reject-fixture/pull/17'
        state = 'open'; merged = $false; merged_at = $null
        head = @{ sha = $base; ref = $branch; repo = @{ full_name = 'example/reject-fixture' } }
        base = @{ ref = 'develop'; repo = @{ full_name = 'example/reject-fixture' } }
    }
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        (Join-Path $PluginRoot 'scripts/reject-task.ps1'), '-Repository', $repository,
        '-TaskId', 'closed-pr', '-Yes')

    $env:FACTORY_TEST_REJECT_PR_RESPONSE = $pull | ConvertTo-Json -Compress -Depth 8
    $open = Invoke-FactoryNativeProcess pwsh $arguments
    Assert-RejectPr ($open.exitCode -ne 0 -and @((Read-FactoryJson $context.statePath).tasks).Count -eq 1) 'Open PR claim was discarded.'

    $pull.state = 'closed'; $pull.merged = $true; $pull.merged_at = Get-FactoryUtcTimestamp
    $env:FACTORY_TEST_REJECT_PR_RESPONSE = $pull | ConvertTo-Json -Compress -Depth 8
    $merged = Invoke-FactoryNativeProcess pwsh $arguments
    Assert-RejectPr ($merged.exitCode -ne 0 -and @((Read-FactoryJson $context.statePath).tasks).Count -eq 1) 'Merged PR claim was discarded.'

    $pull.merged = $false; $pull.merged_at = $null; $pull.head.sha = $commit
    $env:FACTORY_TEST_REJECT_PR_RESPONSE = $pull | ConvertTo-Json -Compress -Depth 8
    $wrongHead = Invoke-FactoryNativeProcess pwsh $arguments
    Assert-RejectPr ($wrongHead.exitCode -ne 0 -and @((Read-FactoryJson $context.statePath).tasks).Count -eq 1) 'PR with a different head SHA was discarded.'

    $pull.head.sha = $base
    $pull.merged = $false; $pull.merged_at = $null; $pull.head.ref = 'factory-worker/other'
    $env:FACTORY_TEST_REJECT_PR_RESPONSE = $pull | ConvertTo-Json -Compress -Depth 8
    $mismatch = Invoke-FactoryNativeProcess pwsh $arguments
    Assert-RejectPr ($mismatch.exitCode -ne 0 -and @((Read-FactoryJson $context.statePath).tasks).Count -eq 1) 'Mismatched PR identity was discarded.'

    $pull.head.ref = $branch
    $env:FACTORY_TEST_REJECT_PR_RESPONSE = ''
    $unavailable = Invoke-FactoryNativeProcess pwsh $arguments
    Assert-RejectPr ($unavailable.exitCode -ne 0 -and @((Read-FactoryJson $context.statePath).tasks).Count -eq 1) 'Unavailable PR verification discarded the task.'

    $env:FACTORY_TEST_REJECT_PR_RESPONSE = $pull | ConvertTo-Json -Compress -Depth 8
    $preview = Invoke-FactoryNativeProcess pwsh $arguments[0..($arguments.Count - 2)]
    Assert-RejectPr ($preview.exitCode -eq 0) "Closed PR preview failed: $($preview.output)"
    $previewResult = $preview.stdout | ConvertFrom-Json -DateKind String
    Assert-RejectPr ($previewResult.confirmationRequired -and $previewResult.retainedPublishedBranch -and
        @((Read-FactoryJson $context.statePath).tasks).Count -eq 1 -and (Test-Path -LiteralPath $worktree)) 'Closed PR preview changed state or omitted branch retention.'
    $closed = Invoke-FactoryNativeProcess pwsh $arguments
    Assert-RejectPr ($closed.exitCode -eq 0) "Closed unmerged PR rejection failed: $($closed.output)"
    $result = $closed.stdout | ConvertFrom-Json -DateKind String
    Assert-RejectPr ($result.removedFromState -and -not $result.deletedBranch -and $result.retainedPublishedBranch) 'Closed PR was not forgotten while retaining its branch.'
    Assert-RejectPr (@((Read-FactoryJson $context.statePath).tasks).Count -eq 0) 'Closed PR task remains active.'
    Assert-RejectPr (-not (Test-Path -LiteralPath $worktree)) 'Closed PR worktree was not removed.'
    $retained = Invoke-RejectPrGit $repository @('rev-parse', "refs/heads/$branch")
    Assert-RejectPr ($retained -ceq $commit) 'Closed PR branch was removed or changed.'
    Assert-RejectPr (@((Read-FactoryCompletedArchive $context).rows | Where-Object { $_.id -eq 'closed-pr' -and $_.outcome -eq 'rejected' }).Count -eq 1) 'Rejection audit was not archived.'
    Write-Host 'Closed PR rejection tests passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
    $env:PATH = $previousPath
    $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $previousClaudeCommand
    $env:CLAUDE_FACTORY_TEST_SESSION_REGISTRY_FILE = $previousSessionRegistry
    $env:FACTORY_TEST_REJECT_PR_RESPONSE = $previousResponse
    Write-Host "Closed PR fixture: $fixture"
}
