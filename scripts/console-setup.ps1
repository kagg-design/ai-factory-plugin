#requires -Version 7.6
# `factory console setup [--port N] [--json]`: installs or updates the console
# from this checkout or runtime ZIP in one step (docs/dev/CONSOLE-INSTALL.md).
# It checks the prerequisites before changing anything, registers or replaces
# the logon task through `factory console install`, starts the console or
# restarts it when it runs other code, and prints the next Tailscale steps.
# It never runs tailscale, never prints the path secret, refuses to run
# elevated, needs no npm or network, and touches only the current user's
# console directory.

# The service and the launcher; the shipped console/server and console/dist
# files come from MANIFEST.json, which lists what the build and the ZIP hold.
$script:FactoryConsoleSetupFiles = @('MANIFEST.json', 'factory.ps1', 'scripts/console-logon.vbs', 'scripts/console-bridge.ps1',
    'start-factory.ps1', 'scripts/console-launch.ps1', 'scripts/console-tray.ps1')

# The code a running console loaded: the service, the built interface, and the
# scripts its long-lived read bridges dot-source (console/server/sources.js).
function Get-FactoryConsoleFingerprint {
    param([string]$PluginRoot)
    $hash = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
        $files = @(foreach ($folder in @('console/server', 'console/dist', 'scripts')) {
            Get-ChildItem -LiteralPath (Join-Path $PluginRoot $folder) -File -Recurse | ForEach-Object FullName
        }) + @(Join-Path $PluginRoot 'MANIFEST.json') | ForEach-Object {
            [pscustomobject]@{ name = [IO.Path]::GetRelativePath($PluginRoot, $_).Replace('\', '/').ToLowerInvariant(); path = $_ }
        }
        foreach ($file in @($files | Sort-Object name)) {
            $bytes = [IO.File]::ReadAllBytes($file.path)
            $hash.AppendData([Text.Encoding]::UTF8.GetBytes("$($file.name)`n$($bytes.Length)`n"))
            $hash.AppendData($bytes)
        }
        return [Convert]::ToHexString($hash.GetHashAndReset()).ToLowerInvariant()
    } finally { $hash.Dispose() }
}

function Get-FactoryConsoleSetupPath { return Join-Path (Get-FactoryConsolePaths).directory 'setup.json' }

# A missing, unreadable or wrongly shaped setup.json counts as absent.
function Read-FactoryConsoleSetup {
    $path = Get-FactoryConsoleSetupPath
    if (-not [IO.File]::Exists($path)) { return $null }
    try { $document = [IO.File]::ReadAllText($path) | ConvertFrom-Json -DateKind String } catch { return $null }
    if ($document -isnot [Management.Automation.PSCustomObject]) { return $null }
    $values = [ordered]@{}
    foreach ($name in @('pluginRoot', 'port', 'fingerprint', 'instanceId', 'recordedAt')) {
        $value = $document.PSObject.Properties[$name]?.Value
        $values[$name] = if ($value -is [string] -or $value -is [long] -or $value -is [int]) { [string]$value } else { '' }
    }
    if ($values.fingerprint -cnotmatch '^[0-9a-f]{64}$') { return $null }
    return [pscustomobject]$values
}

function Test-FactoryConsoleSetupElevated {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Every check runs before the first change, so a failure changes nothing.
function Test-FactoryConsoleSetupPrerequisites {
    param([string]$PluginRoot)
    $unchanged = 'Nothing was changed.'
    if (-not $IsWindows) { throw "factory console setup needs Windows: the console starts at logon through the Windows Task Scheduler. $unchanged" }
    if (Test-FactoryConsoleSetupElevated) {
        throw "factory console setup must not run elevated: the console would run with the administrator token. Run it from a normal PowerShell window; only 'factory console install --port N' may ever run elevated. $unchanged"
    }
    $required = [Collections.Generic.List[string]]::new([string[]]$script:FactoryConsoleSetupFiles)
    $manifestPath = Join-Path $PluginRoot 'MANIFEST.json'
    if ([IO.File]::Exists($manifestPath)) {
        try { $shipped = @(([IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json -DateKind String).files) } catch { $shipped = @() }
        foreach ($folder in @('console/server/', 'console/dist/')) {
            $listed = @($shipped | Where-Object { $_ -is [string] -and $_.StartsWith($folder, [StringComparison]::Ordinal) })
            if ($listed.Count) { $required.AddRange([string[]]$listed) } else { $required.Add("$folder (MANIFEST.json lists none of its files)") }
        }
    }
    $missing = @($required | Where-Object { -not [IO.File]::Exists((Join-Path $PluginRoot $_)) })
    if ($missing.Count) {
        throw "The console files are missing from '$PluginRoot': $($missing -join ', '). Use a complete checkout or runtime ZIP; setup does not build the interface or run npm. $unchanged"
    }
    $minimum = $script:FactoryConsoleMinimumNode
    $advice = "Install it from the Node.js website or set CLAUDE_FACTORY_NODE, then run setup again. $unchanged"
    $node = if ($env:CLAUDE_FACTORY_NODE) {
        if (-not [IO.File]::Exists($env:CLAUDE_FACTORY_NODE)) { throw "Node.js $minimum or newer is required for the console; CLAUDE_FACTORY_NODE names a missing file. $advice" }
        $env:CLAUDE_FACTORY_NODE
    } else {
        # First match only; an empty result is $null, not an index error under strict mode.
        Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
    }
    if (-not $node) { throw "Node.js $minimum or newer is required for the console; 'node' was not found on PATH. $advice" }
    try { $versionText = ((& $node --version) | Out-String).Trim() } catch { $versionText = '' }
    $version = $null
    if (-not [version]::TryParse(($versionText.TrimStart('v') -replace '-.*$', ''), [ref]$version) -or $version -lt $minimum) {
        throw "Node.js $minimum or newer is required for the console; found '$($versionText.TrimStart('v'))'. $advice"
    }
    return [pscustomobject]@{ node = $node; nodeVersion = $versionText }
}

# Why the running console must be restarted, or $null when it already runs
# this checkout's code on the requested port with the current tailscale.json.
function Get-FactoryConsoleRestartReason {
    param($Status, $Record, $Setup, [string]$PluginRoot, [int]$Port, [string]$Fingerprint)
    if (-not $Status.healthy) { return 'it does not answer' }
    if ([int]$Status.port -ne $Port) { return "it runs on port $($Status.port)" }
    $recordedRoot = [string]$Record.PSObject.Properties['pluginRoot']?.Value
    if (-not $recordedRoot -or [IO.Path]::GetFullPath($recordedRoot).TrimEnd('\') -ne [IO.Path]::GetFullPath($PluginRoot).TrimEnd('\')) { return 'it runs from another folder' }
    $startedAt = [DateTime]::MinValue
    if (-not [DateTime]::TryParse([string]$Record.PSObject.Properties['startedAt']?.Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$startedAt)) { return 'its start time is unknown' }
    if ($null -eq $Setup) { return 'it was not started by setup, so its version is unknown' }
    $setupAt = [DateTime]::MinValue
    $known = $Setup.fingerprint -ceq $Fingerprint -and
        ($Setup.instanceId -ceq [string]$Record.PSObject.Properties['instanceId']?.Value -or
         ([DateTime]::TryParse($Setup.recordedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$setupAt) -and $startedAt -gt $setupAt))
    if (-not $known) { return 'the console files changed' }
    $tailscale = (Get-FactoryConsolePaths).tailscale
    if ([IO.File]::Exists($tailscale) -and [IO.File]::GetLastWriteTimeUtc($tailscale) -gt $startedAt) { return 'tailscale.json changed' }
    if (-not [IO.File]::Exists($tailscale) -and $Status.tailscale.live -and $Status.tailscale.live.configured) { return 'tailscale.json was removed' }
    return $null
}

function Test-FactoryConsolePortFree {
    param([int]$Port)
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
    try { $listener.Start(); return $true } catch { return $false } finally { $listener.Stop() }
}

# Registers the logon task through install unless the same task is already
# there. A task registered elevated may refuse the update: setup warns and
# goes on, since the console itself can still start.
function Update-FactoryConsoleSetupAutostart {
    param([int]$Port, [string]$PluginRoot)
    $definition = Get-FactoryConsoleAutostartDefinition -Port ([string]$Port) -PluginRoot $PluginRoot
    $result = [ordered]@{ installed = $true; replaced = $false; unchanged = $false; taskName = $definition.taskName; port = $Port; warning = $null }
    try { $task = Get-ScheduledTask -TaskName $definition.taskName -ErrorAction SilentlyContinue } catch { $task = $null }
    $actions = @(if ($task) { $task.Actions })
    $userId = if ($task) { [string]$task.Principal.UserId } else { '' }
    if ($actions.Count -eq 1 -and [string]$actions[0].Execute -ieq $definition.execute -and [string]$actions[0].Arguments -ceq $definition.argument -and
        ($userId -ieq $definition.user -or $userId -ieq ($definition.user -split '\\')[-1]) -and
        [string]$task.Principal.RunLevel -eq 'Limited' -and [string]$task.Principal.LogonType -eq 'Interactive') {
        $result.unchanged = $true
        return $result
    }
    try {
        $installed = Install-FactoryConsoleAutostart -Port ([string]$Port) -PluginRoot $PluginRoot
        $result.replaced = [bool]$installed.replaced
    } catch {
        $exception = $_.Exception
        if (-not $task -or -not ($exception -is [UnauthorizedAccessException] -or $exception.HResult -eq -2147024891 -or $exception.Message -match 'Access is denied|0x80070005')) { throw }
        $result.warning = "The logon task '$($definition.taskName)' could not be updated: Access is denied. It was probably registered from an elevated session. Run 'factory console install --port $Port' once from an elevated PowerShell (that command only, never setup), or delete the task in Task Scheduler and run setup again."
    }
    return $result
}

function Invoke-FactoryConsoleSetup {
    param([string]$Port = '', [string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
    $PluginRoot = [IO.Path]::GetFullPath($PluginRoot)
    $setup = Read-FactoryConsoleSetup
    # The port of the last setup is kept unless --port changes it; it overrides CLAUDE_FACTORY_CONSOLE_PORT.
    $portNumber = if ($Port) { Get-FactoryConsolePort -Requested $Port }
        elseif ($setup -and $setup.port -match '^\d{4,5}$') { Get-FactoryConsolePort -Requested $setup.port }
        else { Get-FactoryConsolePort }
    $prerequisites = Test-FactoryConsoleSetupPrerequisites -PluginRoot $PluginRoot
    $fingerprint = Get-FactoryConsoleFingerprint -PluginRoot $PluginRoot
    $paths = Get-FactoryConsolePaths
    $status = Get-FactoryConsoleStatus
    $reason = if ($status.state -eq 'running') {
        Get-FactoryConsoleRestartReason -Status $status -Record (Read-FactoryConsoleRecord -Paths $paths) -Setup $setup `
            -PluginRoot $PluginRoot -Port $portNumber -Fingerprint $fingerprint
    }
    # A busy new port is refused before the task or the running console changes.
    if (($status.state -ne 'running' -or [int]$status.port -ne $portNumber) -and -not (Test-FactoryConsolePortFree -Port $portNumber)) {
        throw "Port $portNumber is in use by another program. Pick another with 'factory console setup --port N'. Nothing was changed."
    }
    # A start writes console.json for the owner only and fails when it cannot:
    # that is refused here too, before the task or the running console changes.
    if ($status.state -ne 'running' -or $reason) {
        Assert-FactoryConsoleOwnerOnlyFolder -Paths $paths -Name 'console.json' -Outcome 'Nothing was changed'
    }

    $autostart = Update-FactoryConsoleSetupAutostart -Port $portNumber -PluginRoot $PluginRoot
    if ($reason) { Stop-FactoryConsole | Out-Null }
    $action = if ($status.state -ne 'running') { 'started' } elseif ($reason) { 'restarted' } else { 'unchanged' }
    if ($action -ne 'unchanged') { $null = Start-FactoryConsole -Port ([string]$portNumber) -PluginRoot $PluginRoot }
    $record = Read-FactoryConsoleRecord -Paths $paths
    if ($action -ne 'unchanged' -or $null -eq $setup -or $setup.fingerprint -cne $fingerprint) {
        $document = [ordered]@{ schemaVersion = 1; pluginRoot = $PluginRoot; port = $portNumber; fingerprint = $fingerprint
            instanceId = [string]$record.instanceId; recordedAt = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture) }
        $path = Get-FactoryConsoleSetupPath
        $temporary = "$path.$PID.tmp"
        [IO.File]::WriteAllText($temporary, ($document | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temporary, $path, $true)
    }
    $status = Get-FactoryConsoleStatus
    $status.autostart = Get-FactoryConsoleAutostart
    $onPath = Get-Command factory.ps1 -CommandType ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
    return [ordered]@{
        schemaVersion = 1; pluginRoot = $PluginRoot; node = $prerequisites.node; nodeVersion = $prerequisites.nodeVersion
        autostart = $autostart; console = [ordered]@{ action = $action; reason = $reason }
        factoryOnPath = $null -ne $onPath -and [IO.Path]::GetFullPath((Split-Path -Parent $onPath)).TrimEnd('\') -eq $PluginRoot.TrimEnd('\')
        status = $status
    }
}

function Write-FactoryConsoleSetupText {
    param($Result)
    $console = $Result.console
    $autostart = $Result.autostart
    Write-Output "Console setup from $($Result.pluginRoot) (Node $($Result.nodeVersion))."
    if ($autostart.warning) { Write-Output "Warning: $($autostart.warning)" }
    else {
        $verb = if ($autostart.unchanged) { 'unchanged' } elseif ($autostart.replaced) { 'updated' } else { 'installed' }
        Write-Output "Autostart $($verb): '$($autostart.taskName)' starts the console at logon on port $($autostart.port) without elevation."
    }
    Write-Output $(switch ($console.action) { 'started' { 'Console started.' } 'restarted' { "Console restarted: $($console.reason)." } default { 'Console already runs this version; left running.' } })
    if (-not $Result.factoryOnPath) { Write-Output "Note: 'factory' on PATH is not this folder. Add $($Result.pluginRoot) to PATH so 'factory' runs this version." }
    Write-FactoryConsoleStatusText -Status $Result.status
    Write-Output ''
    $tailscale = $Result.status.tailscale
    $live = $tailscale.live
    $portMoved = [string]$console.reason -like 'it runs on port *'
    if ($tailscale.configured -and $live -and $live.configured -and $null -eq $live.PSObject.Properties['blocked']?.Value -and -not $portMoved) {
        Write-Output "Phone access is ready. After 'factory console tailscale rotate' or a port change, run 'factory console tailscale command' in your own terminal, not through an AI agent, and the serve command it prints."
        return
    }
    Write-Output 'Next steps for phone access (docs/dev/CONSOLE-PHONE.md). Run them in your own terminal, not through an AI agent: they print the path secret.'
    $step = 1
    if (-not $tailscale.configured) {
        Write-Output "  $step. factory console tailscale set <owner-login> <machine>.<tailnet>.ts.net   then factory console setup again to apply it."
        $step++
    }
    Write-Output "  $step. factory console tailscale command   then run the tailscale serve command it prints (never tailscale funnel)."
    Write-Output "  $($step + 1). factory console status   shows 'Funnel: off' and 'Phone access: ready'."
}

# Parses `factory console setup [--port N] [--json]` and prints the result.
function Invoke-FactoryConsoleSetupCommand {
    param([string[]]$Options = @(), [string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
    $json = $false
    $port = ''
    for ($index = 0; $index -lt $Options.Count; $index++) {
        $option = [string]$Options[$index]
        if ($option -ceq '--json') { $json = $true }
        elseif ($option -ceq '--port' -and $index + 1 -lt $Options.Count) { $port = [string]$Options[++$index]; $null = Get-FactoryConsolePort -Requested $port }
        else { throw 'Use: factory console setup [--port N] [--json]' }
    }
    $result = Invoke-FactoryConsoleSetup -Port $port -PluginRoot $PluginRoot
    if ($json) { return ($result | ConvertTo-Json -Depth 6) }
    Write-FactoryConsoleSetupText -Result $result
}
