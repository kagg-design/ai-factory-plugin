#requires -Version 7.6
# `factory console install|uninstall`: a per-user Windows scheduled task that
# starts the console at logon (docs/dev/CONSOLE.md). It runs with the user's
# limited token; registering a task for your own account needs no elevation.

$script:FactoryConsoleTaskName = 'AI Factory Console'

function Get-FactoryConsoleTaskName {
    if ($env:CLAUDE_FACTORY_CONSOLE_TASK_NAME) { return $env:CLAUDE_FACTORY_CONSOLE_TASK_NAME }
    return $script:FactoryConsoleTaskName
}

function Get-FactoryConsoleAutostart {
    $name = Get-FactoryConsoleTaskName
    if (-not $IsWindows) { return [ordered]@{ installed = $false; taskName = $name; state = $null } }
    try {
        $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    } catch {
        $task = $null
    }
    return [ordered]@{ installed = $null -ne $task; taskName = $name; state = if ($task) { [string]$task.State } else { $null } }
}

# The task's program, arguments and user, as install registers them.
function Get-FactoryConsoleAutostartDefinition {
    param([string]$Port = '', [string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
    $portNumber = Get-FactoryConsolePort -Requested $Port
    $launcher = Join-Path $PluginRoot 'scripts\console-logon.vbs'
    $entry = Join-Path $PluginRoot 'factory.ps1'
    foreach ($path in @($launcher, $entry)) { if (-not [IO.File]::Exists($path)) { throw "Console autostart file is missing: $path" } }
    # wscript runs pwsh without a window: //B batch mode, then the launcher's own arguments.
    $arguments = @('//B', '//Nologo', $launcher, (Join-Path $PSHOME 'pwsh.exe'), $entry, [string]$portNumber) |
        ForEach-Object { ConvertTo-FactoryWindowsArgument -Value ([string]$_) }
    return [ordered]@{
        taskName = Get-FactoryConsoleTaskName; port = $portNumber; execute = Join-Path $env:SystemRoot 'System32\wscript.exe'
        argument = $arguments -join ' '; user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    }
}

function Install-FactoryConsoleAutostart {
    param([string]$Port = '', [string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
    if (-not $IsWindows) { throw 'Console autostart uses the Windows Task Scheduler.' }
    $definition = Get-FactoryConsoleAutostartDefinition -Port $Port -PluginRoot $PluginRoot
    $name = $definition.taskName
    $portNumber = $definition.port
    $user = $definition.user
    $replaced = $null -ne (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue)
    $action = New-ScheduledTaskAction -Execute $definition.execute -Argument $definition.argument
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
    Register-ScheduledTask -TaskName $name -Description 'Starts the local AI Factory console (127.0.0.1 only) at logon. Remove with: factory console uninstall' `
        -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    return [ordered]@{ installed = $true; replaced = $replaced; taskName = $name; port = $portNumber; user = $user }
}

function Uninstall-FactoryConsoleAutostart {
    if (-not $IsWindows) { throw 'Console autostart uses the Windows Task Scheduler.' }
    $name = Get-FactoryConsoleTaskName
    $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    if ($null -eq $task) { return [ordered]@{ removed = $false; taskName = $name } }
    Unregister-ScheduledTask -TaskName $name -Confirm:$false
    return [ordered]@{ removed = $true; taskName = $name }
}
