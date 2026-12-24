#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$Repository, [Parameter(Mandatory = $true)][string]$TaskId, [switch]$Json)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-common.ps1')
. (Join-Path $PSScriptRoot 'quality-gates.ps1')
$context = & (Join-Path $PSScriptRoot 'project-context.ps1') -Repository $Repository | ConvertFrom-Json -DateKind String
$config = Read-FactoryJson -Path $context.configPath
$task = Get-FactoryTask -State (Read-FactoryJson -Path $context.statePath) -TaskId $TaskId
$security = Invoke-FactoryTaskSecurityCheck -Context $context -Config $config -Task $task
# The exit code cannot tell a skip from a pass. -Json prints the saved outcome;
# the default text and both exit codes stay the same for existing callers.
if ($Json) { [ordered]@{ version = 1; taskId = $TaskId; security = $security } | ConvertTo-Json -Compress -Depth 4 }
else { Write-Output "Security: $($security.summary)" }
if ($security.exitCode -ne 0) { exit 1 }
