#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')

# Load the production master-check functions without running the publication
# command or touching a real Factory project.
$source = Get-Content -LiteralPath (Join-Path $PluginRoot 'scripts/integrate-pr-task.ps1') -Raw
$start = $source.IndexOf('function Get-PrMasterSnapshot {', [StringComparison]::Ordinal)
$end = $source.IndexOf('function Set-PrTaskState {', $start, [StringComparison]::Ordinal)
if ($start -lt 0 -or $end -le $start) { throw 'Master-check functions could not be isolated.' }
Invoke-Expression $source.Substring($start, $end - $start)

function Assert-PathFilter { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Invoke-FixtureGit { param([string[]]$Arguments)
    $run = Invoke-FactoryNativeProcess git (@('-C', $script:repo) + $Arguments) -TimeoutSeconds 30
    if ($run.exitCode -ne 0) { throw $run.output }
    return ([string]$run.stdout).Trim()
}
function Invoke-PrGit { param([string[]]$Arguments)
    return Invoke-FixtureGit $Arguments
}
function Invoke-PrApi { param([string]$Method, [string]$Endpoint)
    if ($Method -ne 'GET') { throw "Unexpected API method $Method" }
    if ($Endpoint -eq 'repos/fixture/project/actions/workflows/43') {
        return [pscustomobject]@{ id=43; path=$script:workflowPath }
    }
    if ($Endpoint -match '^repos/fixture/project/commits/([a-f0-9]{40})/status\?') {
        return [pscustomobject]@{ total_count=1; statuses=@([pscustomobject]@{
            context='deploy/pipeline/Deploy to Prod';state='success';updated_at='2026-01-01T00:00:00Z';id=1
        }) }
    }
    if ($Endpoint -match '^repos/fixture/project/actions/runs\?head_sha=([a-f0-9]{40})&') {
        $sha = $Matches[1]
        $runs = @([pscustomobject]@{
            name='Tag the release';workflow_id=42;status='completed';conclusion='success'
            head_sha=$sha;head_branch='master';event='push';id=1
        })
        if ($sha -eq $script:base) {
            $runs += [pscustomobject]@{
                name='CI';workflow_id=43;status='completed';conclusion='success'
                head_sha=$sha;head_branch='master';event='push';id=2
            }
        }
        return [pscustomobject]@{ total_count=$runs.Count;workflow_runs=$runs }
    }
    throw "Unexpected API endpoint $Endpoint"
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-pr-path-filter-' + [Guid]::NewGuid().ToString('N'))
$script:repo = Join-Path $fixture 'repository'
$script:context = [pscustomobject]@{ repositoryRoot=$script:repo }
$script:workflowPath = '.github/workflows/ci.yml'
try {
    $null = New-Item -ItemType Directory -Path (Join-Path $script:repo '.github/workflows') -Force
    $null = New-Item -ItemType Directory -Path (Join-Path $script:repo 'docs') -Force
    $null = Invoke-FixtureGit @('init', '-b', 'master')
    $null = Invoke-FixtureGit @('config', 'user.name', 'Factory fixture')
    $null = Invoke-FixtureGit @('config', 'user.email', 'fixture@example.test')
    $null = Invoke-FixtureGit @('config', 'commit.gpgsign', 'false')
    [IO.File]::WriteAllText((Join-Path $script:repo $script:workflowPath), @'
name: CI
on:
  push:
    branches: [master]
    paths:
      - '**/*.php'
      - 'composer.*'
      - 'app/**'
      - '.github/workflows/**'
jobs:
  test:
    runs-on: ubuntu-latest
    steps: []
'@)
    [IO.File]::WriteAllText((Join-Path $script:repo 'docs/help.md'), "Old help`n")
    $null = Invoke-FixtureGit @('add', '.')
    $null = Invoke-FixtureGit @('commit', '-m', 'fixture base')
    $script:base = Invoke-FixtureGit @('rev-parse', 'HEAD')
    [IO.File]::WriteAllText((Join-Path $script:repo 'docs/help.md'), "New help`n")
    $null = Invoke-FixtureGit @('add', '.')
    $null = Invoke-FixtureGit @('commit', '-m', 'docs only')
    $docsHead = Invoke-FixtureGit @('rev-parse', 'HEAD')
    $verification = New-PrMasterVerification 'fixture/project' $script:base
    $verification.startedAt = [DateTime]::UtcNow.AddMinutes(-11).ToString('o')
    $decision = Get-PrMasterDecision 'fixture/project' $docsHead $verification $script:base
    Assert-PathFilter ($decision.status -eq 'ready') "Docs-only promotion was blocked by an absent path-filtered CI run: $($decision.reason)"

    $null = New-Item -ItemType Directory -Path (Join-Path $script:repo 'app') -Force
    [IO.File]::WriteAllText((Join-Path $script:repo 'app/index.php'), "<?php echo 'changed';`n")
    $null = Invoke-FixtureGit @('add', '.')
    $null = Invoke-FixtureGit @('commit', '-m', 'code change')
    $codeHead = Invoke-FixtureGit @('rev-parse', 'HEAD')
    $decision = Get-PrMasterDecision 'fixture/project' $codeHead $verification $script:base
    Assert-PathFilter ($decision.status -eq 'failed' -and $decision.reason -match 'not reported') 'A missing workflow for an included code path was waived.'

    $script:workflowPath = 'unexpected/path.yml'
    $decision = Get-PrMasterDecision 'fixture/project' $docsHead $verification $script:base
    Assert-PathFilter ($decision.status -eq 'failed' -and $decision.reason -match 'not reported') 'Unknown workflow metadata waived a missing check.'
    Assert-PathFilter (@(Get-PrPushPaths "on:`n  push:`n    paths-ignore:`n      - 'docs/**'").Count -eq 0) `
        'An unsupported paths-ignore filter was treated as proof of exclusion.'
    Write-Output 'Master path-filter verification passed.'
} finally {
    $resolved = [IO.Path]::GetFullPath($fixture)
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $resolved.StartsWith($temp + 'factory-pr-path-filter-', [StringComparison]::OrdinalIgnoreCase)) {
        throw "Unsafe fixture cleanup path: $resolved"
    }
    if (Test-Path -LiteralPath $resolved) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
