#requires -Version 7.6
# factory console setup: prerequisite failures that change nothing, a fresh
# install with zero factories, re-runs that keep the logon task and keep
# console.json and tailscale.json, restarts for each reason, an elevated task
# that refuses the update, and no secret in its output. The Task Scheduler is
# mocked; the console itself really starts.
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/console-control.ps1')
. (Join-Path $PluginRoot 'scripts/console-autostart.ps1')
. (Join-Path $PluginRoot 'scripts/console-setup.ps1')

function Assert-Setup { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "Console setup test failed: $Message" } }
function Get-FreePort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start(); try { return ([Net.IPEndPoint]$listener.LocalEndpoint).Port } finally { $listener.Stop() }
}
function Invoke-Setup { param([string[]]$Options = @(), [string]$Root = $PluginRoot) @(Invoke-FactoryConsoleSetupCommand -Options $Options -PluginRoot $Root) -join "`n" }
function Get-SetupFailure { param([scriptblock]$Action) try { & $Action | Out-Null; '' } catch { $_.Exception.Message } }
function Get-ConsoleFiles { if (Test-Path -LiteralPath $paths.directory) { @(Get-ChildItem -LiteralPath $paths.directory -File | ForEach-Object { "$($_.Name)=$([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($_.FullName))))" }) -join ';' } else { '' } }
function Copy-PluginPart { param([string]$Target, [string[]]$Parts) foreach ($part in $Parts) {
    $destination = Join-Path $Target $part
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
    Copy-Item -LiteralPath (Join-Path $PluginRoot $part) -Destination $destination -Recurse -Force } }

# The Task Scheduler, mocked: these functions take precedence over the cmdlets.
$script:registered = @{}
$script:registrations = 0
$script:denyRegistration = $false
$script:elevated = $false
function Test-FactoryConsoleSetupElevated { $script:elevated }
function Get-ScheduledTask { param([string]$TaskName, $ErrorAction) $script:registered[$TaskName] }
function New-ScheduledTaskAction { param($Execute, $Argument) [pscustomobject]@{ Execute = $Execute; Arguments = $Argument } }
function New-ScheduledTaskTrigger { param([switch]$AtLogOn, $User) [pscustomobject]@{ AtLogOn = [bool]$AtLogOn; User = $User } }
function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) [pscustomobject]@{ UserId = ($UserId -split '\\')[-1]; LogonType = $LogonType; RunLevel = $RunLevel } }
function New-ScheduledTaskSettingsSet { param([switch]$StartWhenAvailable, $MultipleInstances, [switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, $ExecutionTimeLimit) [pscustomobject]@{ MultipleInstances = $MultipleInstances } }
function Register-ScheduledTask {
    param($TaskName, $Description, $Action, $Trigger, $Principal, $Settings, [switch]$Force)
    if ($script:registered.ContainsKey($TaskName) -and -not $Force) { throw "The task '$TaskName' already exists." }
    if ($script:denyRegistration) { throw [UnauthorizedAccessException]::new('Access is denied.') }
    $script:registrations++
    $script:registered[$TaskName] = [pscustomobject]@{ TaskName = $TaskName; State = 'Ready'; Actions = @($Action); Principal = $Principal }
}
function Unregister-ScheduledTask { param($TaskName, $Confirm) $script:registered.Remove($TaskName) }

$saved = @{ CLAUDE_FACTORY_CONSOLE_NO_TRAY = $env:CLAUDE_FACTORY_CONSOLE_NO_TRAY }
$env:CLAUDE_FACTORY_CONSOLE_NO_TRAY = '1'
foreach ($name in @('CLAUDE_FACTORY_CONSOLE_HOME', 'CLAUDE_FACTORY_HOME', 'CLAUDE_FACTORY_CONSOLE_PORT', 'CLAUDE_FACTORY_CONSOLE_TASK_NAME', 'CLAUDE_FACTORY_TAILSCALE', 'CLAUDE_FACTORY_NODE', 'PATH')) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
$root = Join-Path ([IO.Path]::GetTempPath()) "factory-console-setup-$([Guid]::NewGuid().ToString('N'))"
$env:CLAUDE_FACTORY_HOME = Join-Path $root 'runtime'
$env:CLAUDE_FACTORY_CONSOLE_HOME = Join-Path $root 'console'
$env:CLAUDE_FACTORY_CONSOLE_PORT = [string](Get-FreePort)
$env:CLAUDE_FACTORY_CONSOLE_TASK_NAME = "AI Factory Console test $([Guid]::NewGuid().ToString('N'))"
$env:CLAUDE_FACTORY_TAILSCALE = Join-Path $root 'missing-tailscale.exe'
# As on the CI runners, no 'factory' is on PATH, whatever this machine has.
$basePath = @($saved.PATH -split [IO.Path]::PathSeparator | Where-Object { $_ -and -not [IO.File]::Exists((Join-Path $_ 'factory.ps1')) }) -join [IO.Path]::PathSeparator
$env:PATH = $basePath
$paths = Get-FactoryConsolePaths
$taskName = $env:CLAUDE_FACTORY_CONSOLE_TASK_NAME
$tools = [IO.Directory]::CreateDirectory((Join-Path $root 'tools')).FullName
$oldNode = Join-Path $tools 'node.cmd'
[IO.File]::WriteAllText($oldNode, "@echo v18.19.0`r`n")
$empty = [IO.Directory]::CreateDirectory((Join-Path $root 'empty')).FullName
$incomplete = [IO.Directory]::CreateDirectory((Join-Path $root 'incomplete')).FullName
$noDist = Join-Path $root 'no-dist'
Copy-PluginPart $noDist ($script:FactoryConsoleSetupFiles + 'console/server')
$copy = Join-Path $root 'copy'
Copy-PluginPart $copy @('MANIFEST.json', 'factory.ps1', 'start-factory.ps1', 'config.default.json', 'scripts', 'console/server', 'console/dist')
$busy = $null
try {
    # Prerequisites and a busy port fail before anything changes: no task, no console, no files.
    $busyPort = Get-FreePort
    $failures = [ordered]@{
        'a missing CLAUDE_FACTORY_NODE' = @{ node = (Join-Path $tools 'missing-node.exe'); path = $basePath; root = $PluginRoot; pattern = 'Node\.js 20\.11\.0 or newer.*CLAUDE_FACTORY_NODE names a missing file' }
        'node not on PATH' = @{ node = $null; path = $empty; root = $PluginRoot; pattern = "'node' was not found" }
        'a too-old Node' = @{ node = $oldNode; path = $basePath; root = $PluginRoot; pattern = "Node\.js 20\.11\.0 or newer.*found '18\.19\.0'" }
        'an incomplete folder' = @{ node = $saved.CLAUDE_FACTORY_NODE; path = $basePath; root = $incomplete; pattern = 'console files are missing.*MANIFEST\.json.*does not build the interface' }
        'only console/dist missing' = @{ node = $saved.CLAUDE_FACTORY_NODE; path = $basePath; root = $noDist; pattern = "console files are missing from '[^']+': console/dist/[^,]+(, console/dist/[^,]+)*\. Use" }
        'an elevated session' = @{ node = $saved.CLAUDE_FACTORY_NODE; path = $basePath; root = $PluginRoot; elevated = $true; pattern = "must not run elevated.*only 'factory console install --port N' may ever run elevated" }
        'a busy port' = @{ node = $saved.CLAUDE_FACTORY_NODE; path = $basePath; root = $PluginRoot; options = @('--port', [string]$busyPort); pattern = "Port $busyPort is in use" }
    }
    $busy = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $busyPort)
    $busy.Start()
    foreach ($case in $failures.GetEnumerator()) {
        $env:CLAUDE_FACTORY_NODE = $case.Value.node
        $env:PATH = $case.Value.path
        $script:elevated = [bool]$case.Value['elevated']
        # Under the strictest mode an empty lookup must not turn into an index error.
        try { $message = Get-SetupFailure { Set-StrictMode -Version Latest; Invoke-Setup -Options @($case.Value['options'] | Where-Object { $_ }) -Root $case.Value.root } }
        finally { $env:PATH = $basePath; $env:CLAUDE_FACTORY_NODE = $saved.CLAUDE_FACTORY_NODE; $script:elevated = $false }
        Assert-Setup ($message -match $case.Value.pattern -and $message -match 'Nothing was changed\.') "$($case.Key) fails clearly: $message"
        Assert-Setup ($script:registrations -eq 0 -and -not (Test-Path -LiteralPath $paths.directory)) "$($case.Key) registers no task and writes no console file"
    }

    # A fresh install with zero factories on the machine.
    $port = [int]$env:CLAUDE_FACTORY_CONSOLE_PORT
    $fresh = Invoke-Setup
    $status = Get-FactoryConsoleStatus
    $task = $script:registered[$taskName]
    Assert-Setup ($script:registrations -eq 1 -and $task.Principal.RunLevel -eq 'Limited' -and $task.Actions[0].Arguments -match " $port$") 'a fresh install registers one limited logon task on the port'
    Assert-Setup ($status.state -eq 'running' -and $status.healthy -and $status.port -eq $port) 'a fresh install starts the console'
    Assert-Setup ($fresh -match 'Autostart installed' -and $fresh -match 'Console started\.' -and $fresh -match 'Tailscale: not configured') "fresh install output: $fresh"
    Assert-Setup ($fresh -match "Note: 'factory' on PATH is not this folder") "a factory missing from PATH is noted: $fresh"
    Assert-Setup ($fresh.Contains('factory console tailscale set <owner-login> <machine>.<tailnet>.ts.net') -and $fresh.Contains('factory console tailscale command') -and
        $fresh.Contains("factory console status   shows 'Funnel: off' and 'Phone access: ready'") -and $fresh -match 'not through an AI agent') 'the next Tailscale steps are printed'
    Assert-Setup ($fresh -notmatch 'tailscale serve --bg|tailscale funnel --') 'setup prints no serve command'
    $overview = Invoke-RestMethod -Uri "$($status.url)api/factories" -NoProxy -TimeoutSec 90
    Assert-Setup ($overview.document.schemaVersion -eq 1 -and @($overview.document.projects).Count -eq 0) "zero factories are shown: $($overview | ConvertTo-Json -Depth 3 -Compress)"

    # Phone access configured after the first run: the next run applies it with a restart.
    $null = Invoke-FactoryConsoleTailscale -Arguments @('set', 'owner@example.test', 'laptop.tail1234.ts.net')
    $secret = (Get-Content -LiteralPath $paths.tailscale -Raw | ConvertFrom-Json).pathSecret
    $applied = Invoke-Setup
    Assert-Setup ($applied -match 'Console restarted: tailscale\.json changed' -and (Get-FactoryConsoleStatus).pid -ne $status.pid) "a changed tailscale.json restarts the console: $applied"
    Assert-Setup ($applied -match 'Autostart unchanged' -and $script:registrations -eq 1 -and $applied -notmatch 'tailscale set <owner-login>' -and $applied -match 'Tailscale: owner owner@example\.test') 'a configured owner skips the set step; the same task is kept'

    # A re-run with nothing changed keeps the one task and every file byte for byte.
    $before = @{}
    foreach ($file in @($paths.record, $paths.tailscale, (Get-FactoryConsoleSetupPath))) { $before[$file] = [IO.File]::ReadAllBytes($file) }
    $running = (Get-FactoryConsoleStatus).pid
    $again = Invoke-Setup
    $json = Invoke-Setup -Options @('--json') | ConvertFrom-Json
    Assert-Setup ($again -match 'left running' -and $json.console.action -eq 'unchanged' -and (Get-FactoryConsoleStatus).pid -eq $running) "a re-run leaves the console running: $again"
    Assert-Setup ($script:registrations -eq 1 -and $script:registered.Count -eq 1 -and $json.autostart.unchanged) 'a re-run keeps the one matching task'
    foreach ($file in $before.Keys) { Assert-Setup ([Linq.Enumerable]::SequenceEqual([byte[]]$before[$file], [IO.File]::ReadAllBytes($file))) "a re-run keeps $(Split-Path -Leaf $file) byte for byte" }
    $token = (Get-Content -LiteralPath $paths.record -Raw | ConvertFrom-Json).token
    foreach ($output in @($fresh, $applied, $again, ($json | ConvertTo-Json -Depth 6))) {
        Assert-Setup (-not $output.Contains($secret) -and -not $output.Contains($token)) 'no path secret or token appears in setup output'
    }

    # A failure after the install still changes nothing.
    $files = Get-ConsoleFiles
    $message = Get-SetupFailure { Invoke-Setup -Root $incomplete }
    Assert-Setup ($message -match 'console files are missing' -and $script:registrations -eq 1 -and (Get-ConsoleFiles) -eq $files -and (Get-FactoryConsoleStatus).pid -eq $running) 'a failed update keeps the task, the files and the running console'

    # Another folder replaces the task and restarts; a changed bridge script changes the fingerprint and restarts.
    $moved = Invoke-Setup -Root $copy
    Assert-Setup ($moved -match 'Console restarted: it runs from another folder' -and $moved -match 'Autostart updated' -and $script:registrations -eq 2 -and
        $script:registered[$taskName].Actions[0].Arguments.Contains($copy)) "another folder replaces the task and restarts: $moved"
    $fingerprint = Get-FactoryConsoleFingerprint -PluginRoot $copy
    [IO.File]::AppendAllText((Join-Path $copy 'scripts/console-bridge.ps1'), "`n# changed by the setup test`n")
    Assert-Setup ((Get-FactoryConsoleFingerprint -PluginRoot $copy) -cne $fingerprint) 'a changed bridge script changes the fingerprint'
    $running = (Get-FactoryConsoleStatus).pid
    $updated = Invoke-Setup -Root $copy
    Assert-Setup ($updated -match 'Console restarted: the console files changed' -and (Get-FactoryConsoleStatus).pid -ne $running) "a changed bridge script restarts the console: $updated"
    Assert-Setup ((Get-Content -LiteralPath (Get-FactoryConsoleSetupPath) -Raw | ConvertFrom-Json).fingerprint -ceq (Get-FactoryConsoleFingerprint -PluginRoot $copy)) 'setup records the new fingerprint'

    # --port moves the console and the task; later runs keep the port; a busy port changes nothing.
    $newPort = Get-FreePort
    $portMoved = Invoke-Setup -Root $copy -Options @('--port', [string]$newPort)
    Assert-Setup ($portMoved -match "Console restarted: it runs on port $port\." -and (Get-FactoryConsoleStatus).port -eq $newPort -and
        $script:registered[$taskName].Actions[0].Arguments -match " $newPort$" -and $portMoved -match 'factory console tailscale command') "--port moves the console and the task: $portMoved"
    $kept = Invoke-Setup -Root $copy -Options @('--json') | ConvertFrom-Json
    Assert-Setup ($kept.console.action -eq 'unchanged' -and $kept.autostart.port -eq $newPort -and $kept.status.port -eq $newPort) 'a later run without --port keeps the port'
    $running = (Get-FactoryConsoleStatus).pid
    $message = Get-SetupFailure { Invoke-Setup -Root $copy -Options @('--port', [string]$busyPort) }
    Assert-Setup ($message -match "Port $busyPort is in use.*Nothing was changed" -and (Get-FactoryConsoleStatus).pid -eq $running -and
        $script:registered[$taskName].Actions[0].Arguments -match " $newPort$") "a busy new port keeps the running console and the task: $message"

    # Removing tailscale.json, a missing or wrongly shaped setup.json: each restarts with its own reason.
    $null = Invoke-FactoryConsoleTailscale -Arguments @('clear')
    $cleared = Invoke-Setup -Root $copy
    Assert-Setup ($cleared -match 'Console restarted: tailscale\.json was removed') "a cleared tailscale.json restarts the console: $cleared"
    foreach ($content in @($null, '{}', '[]', '{"fingerprint": 7}')) {
        if ($null -eq $content) { Remove-Item -LiteralPath (Get-FactoryConsoleSetupPath) } else { [IO.File]::WriteAllText((Get-FactoryConsoleSetupPath), $content) }
        $result = & { Set-StrictMode -Version Latest; Invoke-Setup -Root $copy -Options @('--json', '--port', [string]$newPort) } | ConvertFrom-Json
        Assert-Setup ($result.console.reason -eq 'it was not started by setup, so its version is unknown' -and $result.status.port -eq $newPort) "setup.json '$content' counts as absent: $($result.console.reason)"
    }

    # A task registered elevated refuses the update: setup warns and still starts the console.
    $script:registered[$taskName].Principal.RunLevel = 'Highest'
    $script:denyRegistration = $true
    $null = Stop-FactoryConsole
    try { $denied = Invoke-Setup -Root $copy } finally { $script:denyRegistration = $false }
    Assert-Setup ($denied -match "Warning: The logon task '[^']+' could not be updated: Access is denied" -and $denied -match "factory console install --port $newPort' once from an elevated PowerShell" -and
        $denied -match 'Console started\.' -and (Get-FactoryConsoleStatus).healthy) "an elevated task warns and the console still starts: $denied"

    # A console folder where console.json cannot be made owner-only: refused before the task or the running console changes.
    $running = (Get-FactoryConsoleStatus).pid
    $registrations = $script:registrations
    $files = Get-ConsoleFiles
    $ownerOnly = ${function:Test-FactoryConsoleOwnerOnlyFile}
    try {
        ${function:Test-FactoryConsoleOwnerOnlyFile} = { param($Stream) $false }
        $message = Get-SetupFailure { Invoke-Setup -Root $copy -Options @('--port', [string](Get-FreePort)) }
    } finally { ${function:Test-FactoryConsoleOwnerOnlyFile} = $ownerOnly }
    Assert-Setup ($message -match 'console\.json cannot be made readable by your account only' -and $message -match 'Nothing was changed' -and
        $script:registrations -eq $registrations -and $script:registered[$taskName].Actions[0].Arguments -match " $newPort$" -and
        (Get-FactoryConsoleStatus).pid -eq $running -and (Get-ConsoleFiles) -eq $files) "a console.json that cannot be locked down changes nothing: $message"

    # Phone access already ready: no serve step is repeated.
    $ready = Get-FactoryConsoleStatus
    $ready.autostart = Get-FactoryConsoleAutostart
    $ready.tailscale = [ordered]@{ configured = $true; invalid = $false; ownerLogin = 'owner@example.test'; host = 'laptop.tail1234.ts.net'; url = 'https://example.test/'
        live = [pscustomobject]@{ configured = $true; blocked = $null; funnel = $false } }
    $text = @(Write-FactoryConsoleSetupText -Result ([ordered]@{ pluginRoot = $copy; nodeVersion = 'v20.11.0'; factoryOnPath = $true; status = $ready
        autostart = [ordered]@{ unchanged = $true; taskName = $taskName; port = $port; warning = $null }; console = [ordered]@{ action = 'unchanged'; reason = $null } })) -join "`n"
    Assert-Setup ($text -match 'Phone access: ready' -and $text -match 'Phone access is ready' -and $text -notmatch 'run the tailscale serve command') "ready phone access prints no serve step: $text"

    foreach ($bad in @(@('--bogus'), @('--port', '80'), @('--port'))) {
        Assert-Setup ((Get-SetupFailure { Invoke-Setup -Options $bad }) -ne '') "invalid setup arguments are refused: $($bad -join ' ')"
    }
    # Through the CLI: refused before any scheduler or console change; the usage lists setup.
    $registrations = $script:registrations
    $cli = @(& pwsh -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') console setup --bogus 2>&1) -join "`n"
    Assert-Setup ($LASTEXITCODE -ne 0 -and $cli -match 'Use: factory console setup \[--port N\] \[--json\]') "the CLI refuses an unknown setup option: $cli"
    $cli = @(& pwsh -NoProfile -File (Join-Path $PluginRoot 'factory.ps1') console bogus 2>&1) -join "`n"
    Assert-Setup ($LASTEXITCODE -ne 0 -and $cli -match 'Use: factory console setup\|start\|stop\|status\|install\|uninstall') "the console usage lists setup: $cli"
    Assert-Setup ($script:registrations -eq $registrations -and (Get-FactoryConsoleStatus).healthy) 'refused CLI calls change nothing'
    Write-Output 'Console setup checks passed (prerequisite and busy-port failures change nothing, fresh install, zero factories, task kept or replaced, elevated task warning, file preservation, restarts for each reason, no secret in output, CLI usage).'
} finally {
    if ($busy) { $busy.Stop() }
    try { Stop-FactoryConsole | Out-Null } catch { }
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
