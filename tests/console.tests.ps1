#requires -Version 7.6
# factory console start|stop|status (idempotency, stale records, an abandoned
# lock), the logon task with a mocked Task Scheduler, and the Node unit tests.
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot), [switch]$SkipNode)

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/console-control.ps1')
. (Join-Path $PluginRoot 'scripts/console-autostart.ps1')

function Assert-Console { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "Console test failed: $Message" } }
function Get-FreePort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start(); try { return ([Net.IPEndPoint]$listener.LocalEndpoint).Port } finally { $listener.Stop() }
}

$saved = @{}
foreach ($name in @('CLAUDE_FACTORY_CONSOLE_HOME', 'CLAUDE_FACTORY_HOME', 'CLAUDE_FACTORY_CONSOLE_PORT', 'CLAUDE_FACTORY_CONSOLE_TASK_NAME')) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
$root = Join-Path ([IO.Path]::GetTempPath()) "factory-console-$([Guid]::NewGuid().ToString('N'))"
$env:CLAUDE_FACTORY_HOME = Join-Path $root 'runtime'
$env:CLAUDE_FACTORY_CONSOLE_HOME = Join-Path $root 'console'
$env:CLAUDE_FACTORY_CONSOLE_PORT = [string](Get-FreePort)
$env:CLAUDE_FACTORY_CONSOLE_TASK_NAME = "AI Factory Console test $([Guid]::NewGuid().ToString('N'))"
$paths = Get-FactoryConsolePaths
try {
    Assert-Console ((Get-FactoryConsoleStatus).state -eq 'stopped') 'a fresh home reports stopped'
    $stop = Stop-FactoryConsole
    Assert-Console ($stop.alreadyStopped -and -not $stop.staleRemoved) 'stop without a console is a no-op'

    $first = Start-FactoryConsole -PluginRoot $PluginRoot
    Assert-Console ($first.started -and $first.status.state -eq 'running' -and $first.status.healthy) 'start runs a healthy console'
    Assert-Console ($first.status.port -eq [int]$env:CLAUDE_FACTORY_CONSOLE_PORT -and $first.status.url -eq "http://127.0.0.1:$($first.status.port)/") 'status reports the port and URL'
    $second = Start-FactoryConsole -PluginRoot $PluginRoot
    Assert-Console ($second.alreadyRunning -and $second.status.pid -eq $first.status.pid) 'a second start is idempotent'
    $other = [string](Get-FreePort)
    $refused = $false
    try { Start-FactoryConsole -Port $other -PluginRoot $PluginRoot | Out-Null } catch { $refused = $_.Exception.Message -match 'already runs on port' }
    Assert-Console $refused 'a running console refuses a different port'
    $listening = @(Get-NetTCPConnection -State Listen -OwningProcess $first.status.pid -ErrorAction SilentlyContinue)
    Assert-Console ($listening.Count -ge 1 -and @($listening | Where-Object LocalAddress -ne '127.0.0.1').Count -eq 0) 'the service listens on 127.0.0.1 only'
    $record = Get-Content -LiteralPath $paths.record -Raw | ConvertFrom-Json -DateKind String
    Assert-Console ($record.token.Length -eq 64 -and -not ((Invoke-FactoryConsoleCommand -Action status -Options @('--json')) -match $record.token)) 'the token stays out of status output'

    $text = @(Invoke-FactoryConsoleCommand -Action status) -join "`n"
    Assert-Console ($text -match 'Console: running' -and $text -match "PID: $($first.status.pid)" -and $text -match 'URL: http://127\.0\.0\.1:') 'text status names state, PID, port and URL'
    $json = Invoke-FactoryConsoleCommand -Action status -Options @('--json') | ConvertFrom-Json
    Assert-Console ($json.schemaVersion -eq 1 -and $json.state -eq 'running' -and $json.autostart.installed -eq $false) 'JSON status'

    $stopped = Stop-FactoryConsole
    Assert-Console ($stopped.stopped -and -not $stopped.forced) 'stop shuts the console down through its token'
    Assert-Console ($null -eq (Get-Process -Id $first.status.pid -ErrorAction SilentlyContinue)) 'the console process ended'
    Assert-Console (-not (Test-Path -LiteralPath $paths.record)) 'stop removes the record'
    Assert-Console ((Stop-FactoryConsole).alreadyStopped) 'a second stop is idempotent'

    # A dead PID, a reused PID (another process) and a corrupt record are all stale.
    $dead = Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') -ArgumentList '-NoProfile -Command exit' -PassThru -WindowStyle Hidden
    $dead.WaitForExit()
    $self = Get-Process -Id $PID
    foreach ($stale in @(
        [ordered]@{ pid = $dead.Id; processStartTimeUtc = '2026-01-01T00:00:00.0000000Z'; port = 1; instanceId = 'x'; token = 't' },
        [ordered]@{ pid = $PID; processStartTimeUtc = $self.StartTime.ToUniversalTime().ToString('o'); port = 1; instanceId = 'x'; token = 't' },
        'not json')) {
        New-Item -ItemType Directory -Path $paths.directory -Force | Out-Null
        $content = if ($stale -is [string]) { $stale } else { $stale | ConvertTo-Json }
        [IO.File]::WriteAllText($paths.record, $content)
        $status = Get-FactoryConsoleStatus
        Assert-Console ($status.state -eq 'stopped' -and $status.stale) "a stale record reads as stopped: $content"
        Assert-Console (@(Invoke-FactoryConsoleCommand -Action status) -join ' ' -match 'stale console record') 'text status mentions the stale record'
        $result = Stop-FactoryConsole
        Assert-Console ($result.alreadyStopped -and $result.staleRemoved -and -not (Test-Path -LiteralPath $paths.record)) 'stop removes a stale record'
        Assert-Console ($null -ne (Get-Process -Id $PID -ErrorAction SilentlyContinue)) 'a reused PID is never ended'
    }

    # A start or stop killed while holding the lock leaves an abandoned mutex.
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($paths.directory.ToLowerInvariant()))).Substring(0, 16)
    & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -Command "`$m = [Threading.Mutex]::new(`$false, 'Local\AIFactoryConsole-$hash'); [void]`$m.WaitOne(); [Environment]::Exit(0)"
    [IO.File]::WriteAllText($paths.record, ([ordered]@{ pid = $dead.Id; processStartTimeUtc = '2026-01-01T00:00:00Z'; port = 1 } | ConvertTo-Json))
    $restart = Start-FactoryConsole -PluginRoot $PluginRoot
    Assert-Console ($restart.started -and $restart.staleRemoved) 'start passes an abandoned lock and replaces a stale record'
    Assert-Console ((Stop-FactoryConsole).stopped) 'stop after the abandoned lock'

    # A port held by another program fails the start visibly.
    $blocker = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, [int]$env:CLAUDE_FACTORY_CONSOLE_PORT)
    $blocker.Start()
    try {
        $message = ''
        try { Start-FactoryConsole -PluginRoot $PluginRoot | Out-Null } catch { $message = $_.Exception.Message }
        Assert-Console ($message -match 'exited during startup' -and $message -match 'in use') "a busy port is reported: $message"
        Assert-Console ((Get-FactoryConsoleStatus).state -eq 'stopped') 'a failed start leaves the console stopped'
    } finally { $blocker.Stop() }

    foreach ($bad in @(@('restart'), @('status', '--port', '5000'), @('start', '--port', '80'), @('start', '--bogus'))) {
        $threw = $false
        try { Invoke-FactoryConsoleCommand -Action $bad[0] -Options @($bad | Select-Object -Skip 1) | Out-Null } catch { $threw = $true }
        Assert-Console $threw "invalid console arguments are refused: $($bad -join ' ')"
    }

    # The logon task, with the Task Scheduler mocked.
    $script:registered = @{}
    function Get-ScheduledTask { param([string]$TaskName, $ErrorAction) if ($script:registered.ContainsKey($TaskName)) { [pscustomobject]@{ TaskName = $TaskName; State = 'Ready' } } }
    function New-ScheduledTaskAction { param($Execute, $Argument) [pscustomobject]@{ Execute = $Execute; Argument = $Argument } }
    function New-ScheduledTaskTrigger { param([switch]$AtLogOn, $User) [pscustomobject]@{ AtLogOn = [bool]$AtLogOn; User = $User } }
    function New-ScheduledTaskPrincipal { param($UserId, $LogonType, $RunLevel) [pscustomobject]@{ UserId = $UserId; LogonType = $LogonType; RunLevel = $RunLevel } }
    function New-ScheduledTaskSettingsSet { param([switch]$StartWhenAvailable, $MultipleInstances, [switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, $ExecutionTimeLimit) [pscustomobject]@{ MultipleInstances = $MultipleInstances } }
    function Register-ScheduledTask { param($TaskName, $Description, $Action, $Trigger, $Principal, $Settings, [switch]$Force) $script:registered[$TaskName] = [pscustomobject]@{ Action = $Action; Trigger = $Trigger; Principal = $Principal; Settings = $Settings } }
    function Unregister-ScheduledTask { param($TaskName, $Confirm) $script:registered.Remove($TaskName) }

    $name = $env:CLAUDE_FACTORY_CONSOLE_TASK_NAME
    $installed = Install-FactoryConsoleAutostart -Port '48123' -PluginRoot $PluginRoot
    $task = $script:registered[$name]
    Assert-Console ($installed.installed -and -not $installed.replaced -and $installed.port -eq 48123) 'install registers the logon task'
    Assert-Console ($task.Trigger.AtLogOn -and $task.Trigger.User -eq [Security.Principal.WindowsIdentity]::GetCurrent().Name) 'the task starts at the current user logon'
    Assert-Console ($task.Principal.RunLevel -eq 'Limited' -and $task.Principal.LogonType -eq 'Interactive') 'the task never runs elevated'
    Assert-Console ($task.Action.Execute -like '*\wscript.exe' -and $task.Action.Argument -match 'console-logon\.vbs' -and $task.Action.Argument -match 'factory\.ps1' -and $task.Action.Argument -match ' 48123$') 'the action runs the windowless launcher with the port'
    Assert-Console ((Get-FactoryConsoleAutostart).installed) 'status sees the installed task'
    Assert-Console ((Install-FactoryConsoleAutostart -PluginRoot $PluginRoot).replaced) 'a second install replaces the task'
    Assert-Console ((@(Invoke-FactoryConsoleCommand -Action status) -join ' ') -match 'Autostart: installed') 'text status shows autostart'
    Assert-Console ((Uninstall-FactoryConsoleAutostart).removed -and -not $script:registered.ContainsKey($name)) 'uninstall removes the task'
    Assert-Console (-not (Uninstall-FactoryConsoleAutostart).removed) 'a second uninstall is a no-op'
    $vbs = Get-Content -LiteralPath (Join-Path $PluginRoot 'scripts/console-logon.vbs') -Raw
    Assert-Console ($vbs -match 'console start --port' -and $vbs -match 'shell\.Run\(command, 0, True\)') 'the launcher starts the console hidden'

    if (-not $SkipNode) {
        $node = Get-FactoryConsoleNode
        Push-Location (Join-Path $PluginRoot 'console')
        try {
            $tests = @(Get-ChildItem -LiteralPath 'test' -Filter '*.test.js' | Sort-Object Name | ForEach-Object { "test/$($_.Name)" })
            $output = & $node --test @tests 2>&1
            Assert-Console ($LASTEXITCODE -eq 0) "Node console tests failed:`n$($output -join "`n")"
            Write-Output (@($output | Where-Object { $_ -match '^. (tests|pass|fail) ' }) -join '; ')
        } finally { Pop-Location }
    }
    Write-Output 'Console checks passed (start/stop/status idempotency, stale PID and lock, 127.0.0.1 bind, logon task, Node tests).'
} finally {
    try { Stop-FactoryConsole | Out-Null } catch { }
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
