# Shared fixture: a reviewed PR-only task and fake GitHub responses read from files.
# The caller creates $temp and restores the environment.
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')
function Assert-PrEvidence([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Invoke-EvidenceGit([string]$Directory, [string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess git (@('-C', $Directory) + $Arguments)
    if ($run.exitCode) { throw $run.output }
    return $run.stdout.Trim()
}
function Set-GitHubResponse([string]$Name, $Value) {
    [IO.File]::WriteAllText((Join-Path $github "$Name.json"), (ConvertTo-Json -InputObject $Value -Depth 9 -Compress))
}
function Set-TestArtifact([int]$Id, [System.Collections.IDictionary]$Entries) {
    # The archive GitHub returns for actions/artifacts/ID/zip.
    $path = Join-Path $github "actions_artifacts_${Id}_zip.bin"
    [IO.File]::Delete($path)
    $zip = [IO.Compression.ZipFile]::Open($path, 'Create')
    try {
        foreach ($name in $Entries.Keys) {
            $writer = [IO.StreamWriter]::new($zip.CreateEntry($name).Open())
            try { $writer.Write([string]$Entries[$name]) } finally { $writer.Dispose() }
        }
    } finally { $zip.Dispose() }
}
function Set-CheckRun([string]$Sha, [object[]]$Runs) {
    Set-GitHubResponse "commits_${Sha}_check-runs" @{ total_count = $Runs.Count; check_runs = $Runs }
    Set-GitHubResponse "commits_${Sha}_statuses" @()
}
function Set-EvidenceTask([scriptblock]$Change = {}) {
    # Every scenario starts from the reviewed record, without an observation.
    $mutex = Enter-FactoryMutex $context.projectKey
    try {
        $state = Read-FactoryJson $context.statePath
        $task = $template | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String
        . $Change
        $task.review.integrationPlan.planHash = Get-FactoryIntegrationPlanHash $task.review.integrationPlan
        $state.tasks = @($task)
        Write-FactoryJsonAtomic $context.statePath $state
    } finally { Exit-FactoryMutex $mutex }
}
function Invoke-Observation([string]$Expected) {
    $result = Invoke-FactoryWithoutEventActor {
        & (Join-Path $PluginRoot 'scripts/integrate-pr-task.ps1') -Repository $repo -TaskId 'evidence' -PrAction observe | ConvertFrom-Json -DateKind String
    }
    $saved = (Read-FactoryJson $context.statePath).tasks[0]
    Assert-PrEvidence ($result.status -eq $Expected -and $saved.status -eq $Expected) "Expected $Expected, got $($result | ConvertTo-Json -Compress)"
    return $saved
}
function Read-FactoryView([string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess pwsh (@('-NoProfile', '-File', (Join-Path $PluginRoot 'factory.ps1')) + $Arguments + @('-Repository', $repo, '-NoReconcile')) -TimeoutSeconds 60
    if ($run.exitCode) { throw $run.output }
    return $run.stdout -replace "\s*[\r\n]+[$([char]0x2502)\s]*", ' '
}

$env:CLAUDE_FACTORY_HOME = Join-Path $temp 'private'
$repo = Join-Path $temp 'demo'
$github = $env:FACTORY_TEST_GITHUB = [IO.Directory]::CreateDirectory((Join-Path $temp 'github')).FullName
$null = Invoke-EvidenceGit $temp @('init', '-q', '-b', 'main', $repo)
$null = Invoke-EvidenceGit $repo @('config', 'user.name', 'PR evidence')
$null = Invoke-EvidenceGit $repo @('config', 'user.email', 'pr@example.test')
$null = Invoke-EvidenceGit $repo @('commit', '--allow-empty', '-qm', 'base')
$base = Invoke-EvidenceGit $repo @('rev-parse', 'HEAD')
$branch = 'factory-worker/evidence'
$media = 'tests/integration/MediaLibraryAttachmentTest.php'
$null = Invoke-EvidenceGit $repo @('checkout', '-qb', $branch)
$null = [IO.Directory]::CreateDirectory((Join-Path $repo 'tests/integration'))
[IO.File]::WriteAllText((Join-Path $repo $media), '<?php')
$null = Invoke-EvidenceGit $repo @('add', '.')
$null = Invoke-EvidenceGit $repo @('commit', '-qm', 'change')
$commit = Invoke-EvidenceGit $repo @('rev-parse', 'HEAD')
$null = Invoke-EvidenceGit $repo @('checkout', '-q', 'main')
$context = & pwsh -NoProfile -File (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize | ConvertFrom-Json -DateKind String

Build-FactoryTestExecutable -OutputAssembly (Join-Path $temp 'gh.exe') -TypeDefinition @'
using System;
using System.IO;
public static class EvidenceGitHub {
    public static int Main(string[] args) {
        string root = Environment.GetEnvironmentVariable("FACTORY_TEST_GITHUB");
        File.AppendAllText(Path.Combine(root, "requests"), String.Join(" ", args) + "\n");
        string name = "";
        if (args[0] == "pr" && args[1] == "checks") name = "checks";
        else foreach (string arg in args)
            if (arg.StartsWith("repos/example/demo/")) name = arg.Substring(19).Split('?')[0].Replace('/', '_');
        string archive = Path.Combine(root, name + ".bin");
        if (File.Exists(archive)) {
            byte[] bytes = File.ReadAllBytes(archive);
            using (Stream output = Console.OpenStandardOutput()) output.Write(bytes, 0, bytes.Length);
            return 0;
        }
        string path = Path.Combine(root, name + ".json");
        if (!File.Exists(path)) { Console.Error.WriteLine("HTTP 404: " + name); return 1; }
        Console.WriteLine(File.ReadAllText(path));
        return 0;
    }
}
'@
$env:PATH = "$temp;$previousPath"
$merge = 'a' * 40
$pull = @{ number = 7; html_url = 'https://github.com/example/demo/pull/7'; state = 'open'; merge_commit_sha = $merge
    head = @{ sha = $commit; ref = $branch; repo = @{ full_name = 'example/demo' } }
    base = @{ ref = 'main'; repo = @{ full_name = 'example/demo' } } }
Set-GitHubResponse 'pulls_7' $pull
$now = Get-FactoryUtcTimestamp
$plan = [pscustomobject]@{ version = 3; taskId = 'evidence'; taskCommit = $commit; remote = 'origin'; developmentBranch = 'main'; developmentBase = $base
    productionBranch = ''; productionBase = ''; productionMode = 'development-only'; allowUnrelatedDevelopCommitsToProduction = $false
    integrationTestCommands = @(); releaseTestCommands = @(); autoPushDevelopment = $false; autoPromoteToProduction = $false
    publicationMode = 'pr-only'; developmentChecks = @(); productionChecks = @(); createdAt = $now; planHash = '' }
$template = [pscustomobject]@{ id = 'evidence'; title = 'Evidence'; brief = ''; sourceNotes = @(); status = 'pr-checks'; url = $null; branch = $branch
    worktree = $repo; commit = $commit; approval = $null; publicationMode = 'pr-only'; backgroundSession = $null; error = $null
    workerResult = [pscustomobject]@{ commit = $commit; status = 'completed'; tests = @(); changedFiles = @($media) }
    review = [pscustomobject]@{ verdict = 'approved'; commit = $commit; summary = 'ok'; riskNotes = @(); humanCall = [pscustomobject]@{ required = $false; reason = '' }
        changedTests = @($media); integrationPlan = $plan }
    pr = [pscustomobject]@{ status = 'open'; repository = 'example/demo'; branch = $branch; base = 'main'; commit = $commit; number = 7
        url = $pull.html_url; openedAt = $now; error = '' }
    createdAt = $now; updatedAt = $now }
