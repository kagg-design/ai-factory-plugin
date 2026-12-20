#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
function Assert-Portable { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }

$manifest = Get-Content -LiteralPath (Join-Path $PluginRoot 'MANIFEST.json') -Raw | ConvertFrom-Json -DateKind String
$codex = Get-Content -LiteralPath (Join-Path $PluginRoot '.codex-plugin/plugin.json') -Raw | ConvertFrom-Json -DateKind String
$defaults = Get-Content -LiteralPath (Join-Path $PluginRoot 'config.default.json') -Raw | ConvertFrom-Json -DateKind String
$rock = Get-Content -LiteralPath (Join-Path $PluginRoot 'rock-cycle.example.json') -Raw | ConvertFrom-Json -DateKind String

Assert-Portable ($manifest.name -ceq 'ai-factory-plugin' -and $codex.name -ceq $manifest.name) 'Public package identities differ.'
Assert-Portable (-not $defaults.defaultRepo -and -not $defaults.metricsTaskGid -and @($defaults.repos.PSObject.Properties).Count -eq 0) 'Default configuration contains project-specific data.'
Assert-Portable (-not $defaults.productionBranch -and -not $defaults.autoPushDevelopment -and -not $defaults.autoPromoteToProduction) 'Default configuration enables publication.'
Assert-Portable (-not $defaults.asana.workspace -and -not $defaults.asana.project -and -not $defaults.asana.operatorGid) 'Default configuration contains Asana account data.'
Assert-Portable (@($defaults.archiveSeed.recoveryFiles).Count -eq 0 -and @($defaults.archiveSeed.excludedCommits).Count -eq 0) 'Default configuration contains project-specific archive recovery data.'
Assert-Portable (@($defaults.asana.fields.PSObject.Properties | Where-Object { [string]$_.Value }).Count -eq 0) 'Default configuration contains Asana field IDs.'
Assert-Portable (@($defaults.asana.sections.PSObject.Properties | Where-Object { [string]$_.Value }).Count -eq 0) 'Default configuration contains Asana section IDs.'
Assert-Portable (-not $rock.operatorGid -and @($rock.orchestrators).Count -eq 0) 'ROCK example contains a personal operator or repository binding.'
Assert-Portable ('rock-cycle.example.json' -in @($manifest.files)) 'ROCK example is missing from the package manifest.'

# Include helpers and opt-in tests that run-tests.ps1 never invokes.
if (Test-Path -LiteralPath (Join-Path $PluginRoot '.git')) {
    $testScripts = @(& git -C $PluginRoot ls-files -- 'tests/*.ps1')
    Assert-Portable ($LASTEXITCODE -eq 0) 'Could not list tracked test scripts.'
} else {
    # Source archives have no Git index. Check the scripts shipped in the archive.
    $testScripts = @(Get-ChildItem -LiteralPath (Join-Path $PluginRoot 'tests') -File -Recurse -Filter '*.ps1' |
        ForEach-Object { [IO.Path]::GetRelativePath($PluginRoot, $_.FullName).Replace('\', '/') })
}
$missingTests = @($testScripts | Where-Object { $_ -cnotin $manifest.files })
Assert-Portable ($missingTests.Count -eq 0) "Test scripts missing from MANIFEST.json: $($missingTests -join ', ')"

foreach ($relative in @('config.default.json', 'rock-cycle.example.json', 'scripts/factory-event-metrics.ps1')) {
    $content = Get-Content -LiteralPath (Join-Path $PluginRoot $relative) -Raw
    Assert-Portable ($content -notmatch '(?i)(?<![a-z])[a-z]:\\|(?<!\d)1\d{15}(?!\d)') "Absolute local path or Asana-style ID remains in $relative."
}
Write-Output 'Package portability checks passed (identity, private configuration, and safe defaults).'

# Incident validation runs before the patch is committed. Scan the candidate
# bytes of the public package, excluding incident files and private tooling.
if ((Test-Path -LiteralPath (Join-Path $PluginRoot 'maintenance/public_snapshot.py')) -and
    (Test-Path -LiteralPath (Join-Path $PluginRoot '.git'))) {
    . (Join-Path $PluginRoot 'scripts/factory-common.ps1')
    $scanner = Get-FactoryGitleaksPath
    if (-not $scanner) {
        Write-Output 'Public mirror scan skipped. Gitleaks unavailable. Scan deferred to CI.'
        return
    }
    $python = if ($IsWindows) { 'python' } else { 'python3' }
    $scanPackage = @'
from pathlib import Path
import runpy, shutil, sys, tempfile

repo = Path.cwd().resolve()
mirror = runpy.run_path("maintenance/public_snapshot.py")
allow = set((mirror["HERE"] / "public-files.txt").read_text(encoding="utf-8").splitlines())
selected = mirror["entries"](repo, "HEAD", allow)
with tempfile.TemporaryDirectory(prefix="factory-package-") as directory:
    root = Path(directory) / "tree"
    for path in selected:
        source = repo / path
        if source.resolve(strict=True) != source or not source.is_file():
            sys.exit("Unsafe public package input.")
        target = root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)
    mirror["scan"](root, sys.argv[1])
print(f"Gitleaks passed on {len(selected)} public package files.")
'@
    $scan = Invoke-FactoryNativeProcess $python @('-I','-B','-c',$scanPackage,$scanner) -WorkingDirectory $PluginRoot -TimeoutSeconds 600 -KillProcessTreeOnTimeout
    if ($scan.exitCode -and $scan.stderr.Contains('Gitleaks flagged')) { throw 'Gitleaks flagged the public package. Inspect locally with redaction enabled.' }
    Assert-Portable ($scan.exitCode -eq 0) 'Could not scan the public package. Verify Git, Python, the file list and Gitleaks.'
    Write-Output $scan.stdout
}
