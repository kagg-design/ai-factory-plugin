#requires -Version 7.6
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$taskName='AI Factory Operator Alerts'
$existing=Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if($existing){throw "Scheduled task '$taskName' already exists; inspect it before replacing it."}

$pwsh='C:\Program Files\PowerShell\7\pwsh.exe'
if(-not (Test-Path -LiteralPath $pwsh)){throw 'A stable PowerShell 7 installation is required for the operator monitor.'}
$wscript=Join-Path $env:SystemRoot 'System32\wscript.exe'
if(-not (Test-Path -LiteralPath $wscript)){throw 'Windows Script Host is required for the windowless operator monitor.'}
$launcher=Join-Path $PSScriptRoot 'operator-alert-monitor.vbs'
$action=New-ScheduledTaskAction -Execute $wscript -Argument "//B //Nologo `"$launcher`""
$trigger=New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
$principal=New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
$settings=New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew -StartWhenAvailable
Register-ScheduledTask -TaskName $taskName -Description 'Publish actionable Factory and critical Windows alerts to the operator chat; no empty chat turns.' -Action $action -Trigger $trigger -Principal $principal -Settings $settings | Out-Null
Get-ScheduledTask -TaskName $taskName | Select-Object TaskName,State
