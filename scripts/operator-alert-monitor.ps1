#requires -Version 7.6
[CmdletBinding()]
param([string]$RuntimeHome = '')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'factory-incidents.ps1')

if(-not $RuntimeHome){
    $RuntimeHome=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'ClaudeFactory'
}

$result=Publish-FactoryIncidentCodexNotifications ([IO.Path]::GetFullPath($RuntimeHome))
$errorText=[string](Get-FactoryNestedValue $result 'error' '')
if($errorText){throw $errorText}
