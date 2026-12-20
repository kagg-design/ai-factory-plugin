#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')

function Assert-ContextOutput([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$json = '{"repositoryRoot":"fixture","projectKey":"fixture-key","configPath":"fixture.json"}'
$cases = @(
    @{ name = 'clean JSON'; text = $json },
    @{ name = 'plain diagnostic'; text = "Getting project status`n$json" },
    @{ name = 'colored warning'; text = "`e[33mWARNING: fixture warning`e[0m`n$json" },
    @{ name = 'ANSI-wrapped JSON'; text = "`e[33m$json`e[0m" },
    @{ name = 'warning and ANSI-wrapped JSON'; text = "Getting project status`n`e[33m$json`e[0m" }
)

foreach ($case in $cases) {
    $context = $case.text | ConvertFrom-FactoryProjectContextOutput
    Assert-ContextOutput ($context.projectKey -eq 'fixture-key') "Project context parser failed for $($case.name)."
}

foreach ($bad in @('Getting project status', "Getting project status`n{not json}", '{"other":"json"}', "$json`ntrailing text")) {
    $rejected = $false
    try { $null = $bad | ConvertFrom-FactoryProjectContextOutput } catch { $rejected = $true }
    Assert-ContextOutput $rejected 'Project context parser accepted missing or unrelated JSON.'
}

# Exercise the actual project-context boundary with diagnostics emitted during
# initialization. This fixture contains only copied plugin files and a new repo.
$root = Join-Path ([IO.Path]::GetTempPath()) ('factory-context-output-' + [Guid]::NewGuid().ToString('N'))
try {
    $scripts = Join-Path $root 'plugin/scripts'
    $resources = Join-Path $root 'plugin/resources'
    $repository = Join-Path $root 'repository'
    New-Item -ItemType Directory -Path $scripts, $resources, $repository -Force | Out-Null
    foreach ($name in @('project-context.ps1', 'factory-common.ps1', 'asana-common.ps1', 'orchestrator-name.ps1', 'factory-events.ps1', 'production-report.ps1')) {
        Copy-Item -LiteralPath (Join-Path $PluginRoot "scripts/$name") -Destination (Join-Path $scripts $name)
    }
    Copy-Item -LiteralPath (Join-Path $PluginRoot 'config.default.json') -Destination (Join-Path $root 'plugin/config.default.json')
    Copy-Item -LiteralPath (Join-Path $PluginRoot 'resources/state.template.json') -Destination (Join-Path $resources 'state.template.json')
    & git -C $repository init -q
    if ($LASTEXITCODE -ne 0) { throw 'Could not create project context output fixture repository.' }

    $contextScript = Join-Path $scripts 'project-context.ps1'
    $source = [IO.File]::ReadAllText($contextScript)
    $needle = 'function Resolve-FactoryProjectContext {'
    Assert-ContextOutput ($source.Contains($needle)) 'Project context fixture injection point was not found.'
    $injection = $needle + "`nWrite-Output 'Getting project status'`n" +
        "Write-Output ([char]27 + '[33mWARNING: fixture warning' + [char]27 + '[0m')`n" +
        "Write-Output ('X' * 1500)"
    [IO.File]::WriteAllText($contextScript, $source.Replace($needle, $injection))

    $run = Invoke-FactoryNativeProcess -Command pwsh -Arguments @('-NoProfile', '-File', $contextScript, '-Repository', $repository, '-Initialize') `
        -Environment @{ CLAUDE_FACTORY_HOME = (Join-Path $root 'runtime') }
    Assert-ContextOutput ($run.exitCode -eq 0) "Project context fixture failed: $($run.stderr)"
    $parsed = $run.stdout | ConvertFrom-Json -DateKind String
    Assert-ContextOutput ($parsed.projectKey -and $parsed.repositoryRoot -eq $repository) 'Project context emitted diagnostics on stdout.'
    Assert-ContextOutput ($run.stderr.Contains('Getting project status') -and $run.stderr.Contains('WARNING: fixture warning')) 'Discarded context prefix was not recorded.'
    Assert-ContextOutput ($run.stderr.Contains('[truncated]') -and $run.stderr.Length -lt 1200) 'Discarded context prefix was not bounded.'
} finally {
    $resolved = [IO.Path]::GetFullPath($root)
    $tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)
    if ($resolved.StartsWith($tempBase + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $resolved) -like 'factory-context-output-*' -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}

Write-Output 'Project context output regressions passed.'
