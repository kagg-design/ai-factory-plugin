#requires -Version 7.6
param(
    [Parameter(Mandatory=$true)][string]$Repository,
    [string]$RuntimeHome = ""
)
$ErrorActionPreference = "Stop"
$pluginRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $pluginRoot 'scripts/factory-common.ps1')
if ($RuntimeHome) { $env:CLAUDE_FACTORY_HOME = [IO.Path]::GetFullPath($RuntimeHome) }
$context = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $pluginRoot "scripts\project-context.ps1") -Repository $Repository -Initialize |
    ConvertFrom-FactoryProjectContextOutput
if (Get-Command code -ErrorAction SilentlyContinue) {
    & code $context.configPath
} else {
    & notepad.exe $context.configPath
}
