#requires -Version 7.6
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')

function Assert-WorktreeFixture {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Remove-WorktreeFixtureLink {
    param([Parameter(Mandatory, ValueFromPipeline)][IO.FileSystemInfo]$Link)
    process {
        # Delete only the link name, never recurse into a directory target.
        if ($Link.Attributes -band [IO.FileAttributes]::Directory) {
            [IO.Directory]::Delete($Link.FullName, $false)
        } else {
            [IO.File]::Delete($Link.FullName)
        }
    }
}

function Invoke-WorktreeGit {
    param([string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess git (@('-C', $repository) + $Arguments)
    if ($run.exitCode -ne 0) { throw $run.output }
    return $run.stdout
}

function Invoke-WorktreeScript {
    param([string]$Name, [string]$Id, [string[]]$Arguments = @())
    Invoke-FactoryNativeProcess pwsh (@('-NoProfile', '-File', (Join-Path $PluginRoot "scripts/$Name.ps1"),
        '-Repository', $repository, '-TaskId', $Id) + $Arguments) -TimeoutSeconds 60
}

function New-WorktreeTask {
    param([string]$Id, [string]$Root = $context.worktreeRoot)
    [pscustomobject]@{
        id = $Id; title = $Id; brief = 'Fixture'; url = ''; acceptanceCriteria = @(); sourceNotes = @()
        status = 'blocked'; attempts = 1; backgroundSession = $null; holdReason = $null
        worktree = Join-Path $Root "worker-$Id"; branch = "factory-worker/$Id"
        commit = $null; workerResult = $null; createdAt = Get-FactoryUtcTimestamp; updatedAt = Get-FactoryUtcTimestamp
    }
}

function Save-WorktreeTasks {
    param([object[]]$Tasks)
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $state.tasks = @($state.tasks) + $Tasks
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
}

function Invoke-WorktreeFixture {
    param([scriptblock]$Test)
    $fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-worker-root-' + [Guid]::NewGuid().ToString('N'))
    $repository = Join-Path $fixture 'repository'
    $savedHome = $env:CLAUDE_FACTORY_HOME
    $savedClaude = $env:CLAUDE_FACTORY_CLAUDE_COMMAND
    try {
        $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'private-home'
        $env:CLAUDE_FACTORY_CLAUDE_COMMAND = Join-Path $fixture 'stub.exe'
        $null = New-Item -ItemType Directory -Path $repository -Force
        Build-FactoryTestExecutable -OutputAssembly $env:CLAUDE_FACTORY_CLAUDE_COMMAND -TypeDefinition @'
using System;
public static class WorktreeStub {
    public static int Main(string[] args) {
        if (args.Length == 1 && args[0] == "--version") { Console.WriteLine("2.1.200"); return 0; }
        if (args.Length == 3 && args[0] == "agents") { Console.WriteLine("[]"); return 0; }
        Console.Error.WriteLine("Unexpected worker launch"); return 99;
    }
}
'@
        $null = Invoke-WorktreeGit @('init', '-b', 'main')
        $null = Invoke-WorktreeGit @('config', 'user.name', 'Fixture')
        $null = Invoke-WorktreeGit @('config', 'user.email', 'fixture@example.test')
        $null = Invoke-WorktreeGit @('config', 'commit.gpgsign', 'false')
        $tree = Invoke-WorktreeGit @('write-tree')
        $tip = Invoke-WorktreeGit @('commit-tree', $tree, '-m', 'development')
        $null = Invoke-WorktreeGit @('update-ref', 'refs/heads/main', $tip)
        # A local bundle exercises the launch/cleanup fetch without a server or a push.
        $bundle = Join-Path $fixture 'development.bundle'
        $null = Invoke-WorktreeGit @('bundle', 'create', $bundle, 'refs/heads/main')
        $null = Invoke-WorktreeGit @('remote', 'add', 'offline', $bundle)
        $null = Invoke-WorktreeGit @('fetch', 'offline', 'main')
        $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repository -Initialize |
            ConvertFrom-Json -DateKind String
        $legacy = Join-Path $context.worktreeContainer 'old-project-12345678'
        $config = Read-FactoryJson $context.configPath
        $config.remote = 'offline'
        $config.developmentBranch = 'main'
        $config.ide.phpstormWorktreeProject = $false
        $config.copyIgnoredFiles = @('fixture-marker')
        Write-FactoryJsonAtomic $context.configPath $config
        & $Test
    } finally {
        $env:CLAUDE_FACTORY_HOME = $savedHome
        $env:CLAUDE_FACTORY_CLAUDE_COMMAND = $savedClaude
        Write-Host "Worker fixture: $fixture"
    }
}
