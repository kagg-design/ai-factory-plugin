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
foreach ($relative in @('config.default.json', 'rock-cycle.example.json', 'scripts/metrics-common.ps1')) {
    $content = Get-Content -LiteralPath (Join-Path $PluginRoot $relative) -Raw
    Assert-Portable ($content -notmatch '(?i)(?<![a-z])[a-z]:\\|(?<!\d)1\d{15}(?!\d)') "Absolute local path or Asana-style ID remains in $relative."
}
Write-Output 'Package portability checks passed (identity, private configuration, and safe defaults).'
