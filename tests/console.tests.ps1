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
foreach ($name in @('CLAUDE_FACTORY_CONSOLE_HOME', 'CLAUDE_FACTORY_HOME', 'CLAUDE_FACTORY_CONSOLE_PORT', 'CLAUDE_FACTORY_CONSOLE_TASK_NAME', 'CLAUDE_FACTORY_TAILSCALE')) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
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

    # Phone access: tailscale.json, the printed serve command and the status, with no Tailscale installed.
    Assert-Console ((@(Invoke-FactoryConsoleCommand -Action status) -join "`n") -match 'Tailscale: not configured') 'status says phone access is not configured'
    $set = Invoke-FactoryConsoleCommand -Action tailscale -Options @('set', ' owner@example.test ', 'Laptop.Tail1234.ts.net.') -PluginRoot $PluginRoot
    $phone = Get-Content -LiteralPath $paths.tailscale -Raw | ConvertFrom-Json
    Assert-Console ($phone.ownerLogin -ceq 'owner@example.test' -and $phone.host -ceq 'laptop.tail1234.ts.net' -and $phone.pathSecret -cmatch '^[0-9a-f]{64}$') 'set writes the trimmed owner, the lower-case host and a secret'
    $serve = "tailscale serve --bg --https=443 http://127.0.0.1:$($env:CLAUDE_FACTORY_CONSOLE_PORT)/$($phone.pathSecret)"
    Assert-Console (($set -join "`n").Contains($serve)) "set prints the serve command: $($set -join ' ')"
    Assert-Console ((@(Invoke-FactoryConsoleCommand -Action tailscale -Options @('command')) -join "`n").Contains($serve)) 'command prints the same serve command'
    if ($IsWindows) {
        $rules = @((Get-Acl -LiteralPath $paths.tailscale).Access)
        Assert-Console ($rules.Count -eq 1 -and $rules[0].IdentityReference.Translate([Security.Principal.SecurityIdentifier]) -eq [Security.Principal.WindowsIdentity]::GetCurrent().User) 'only the current user can read tailscale.json'
    }
    $savedTailscale = $env:CLAUDE_FACTORY_TAILSCALE
    $env:CLAUDE_FACTORY_TAILSCALE = Join-Path $root 'missing-tailscale.exe'
    try {
        $phoneStart = Start-FactoryConsole -PluginRoot $PluginRoot
        $phoneText = @(Invoke-FactoryConsoleCommand -Action status) -join "`n"
        Assert-Console ($phoneText -match 'Funnel: unknown' -and $phoneText -match 'Phone access: refused \(serve-state-unknown\)') "an unknown Tailscale state refuses phone access: $phoneText"
        Assert-Console (-not ((Invoke-FactoryConsoleCommand -Action status -Options @('--json')) -match $phone.pathSecret)) 'the secret stays out of status output'
        $forged = try { Invoke-WebRequest -Uri "http://127.0.0.1:$($phoneStart.status.port)/$($phone.pathSecret)/api/health" -Headers @{ Host = 'laptop.tail1234.ts.net'; 'Tailscale-User-Login' = 'owner@example.test'; 'X-Forwarded-For' = '100.64.0.7' } -NoProxy -SkipHttpErrorCheck -TimeoutSec 5 } catch { $null }
        Assert-Console ($null -ne $forged -and $forged.StatusCode -eq 403) 'a proxied request from a local process is refused'
        Assert-Console ((Invoke-RestMethod -Uri "http://127.0.0.1:$($phoneStart.status.port)/api/health" -NoProxy -TimeoutSec 5).ok) 'direct loopback still works'
        Assert-Console ((Invoke-FactoryConsoleTailscale -Arguments @('rotate')).restartNeeded) 'a change while running asks for a restart'
        Assert-Console ((Stop-FactoryConsole).stopped) 'stop the console with phone access'
    } finally { $env:CLAUDE_FACTORY_TAILSCALE = $savedTailscale }
    $rotated = Get-Content -LiteralPath $paths.tailscale -Raw | ConvertFrom-Json
    Assert-Console ($rotated.pathSecret -ne $phone.pathSecret -and $rotated.ownerLogin -ceq $phone.ownerLogin) 'rotate replaces the secret only'
    Assert-Console ((Invoke-FactoryConsoleTailscale -Arguments @('set', 'other@example.test', 'laptop.tail1234.ts.net')).changed -and (Get-Content -LiteralPath $paths.tailscale -Raw | ConvertFrom-Json).pathSecret -ceq $rotated.pathSecret) 'set keeps the secret'
    $leftovers = { @(Get-ChildItem -LiteralPath $paths.directory -File -Force | Where-Object { $_.Name -clike 'tailscale.json?*' }).Count }
    Assert-Console ((& $leftovers) -eq 0) 'no temporary file with the secret is left behind'
    # Owner-only permissions that cannot be applied (FAT, exFAT, a network share): nothing changes, nothing is left behind.
    $ownerOnly = ${function:Test-FactoryConsoleOwnerOnlyFile}
    $before = [IO.File]::ReadAllText($paths.tailscale)
    try {
        ${function:Test-FactoryConsoleOwnerOnlyFile} = { param($Stream) $false }
        $message = try { Invoke-FactoryConsoleTailscale -Arguments @('rotate') | Out-Null; '' } catch { $_.Exception.Message }
        Assert-Console ($message -match 'readable by your account only') "rotate fails closed when tailscale.json cannot be locked down: $message"
    } finally { ${function:Test-FactoryConsoleOwnerOnlyFile} = $ownerOnly }
    Assert-Console ([IO.File]::ReadAllText($paths.tailscale) -ceq $before -and (& $leftovers) -eq 0) 'a refused write keeps tailscale.json and leaves no temporary file'
    $plain = [IO.File]::Open((Join-Path $root 'inherited.txt'), [IO.FileMode]::Create, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try { Assert-Console (-not (Test-FactoryConsoleOwnerOnlyFile -Stream $plain)) 'a file with inherited permissions is not owner-only' } finally { $plain.Dispose() }
    foreach ($bad in @(@('set', 'owner', 'laptop.tail1234.ts.net'), @('set', 'owner@example.test', 'laptop.example.com'), @('set', 'a@b'), @('bogus'), @('command', 'x'))) {
        $threw = $false
        try { Invoke-FactoryConsoleTailscale -Arguments $bad | Out-Null } catch { $threw = $true }
        Assert-Console $threw "invalid tailscale arguments are refused: $($bad -join ' ')"
    }
    Assert-Console ((Invoke-FactoryConsoleTailscale -Arguments @('clear')).changed -and -not (Test-Path -LiteralPath $paths.tailscale)) 'clear removes phone access'
    [IO.File]::WriteAllText($paths.tailscale, '{"schemaVersion":1}')
    Assert-Console ((@(Invoke-FactoryConsoleCommand -Action status) -join ' ') -match 'tailscale\.json is invalid') 'an invalid tailscale.json is reported'
    Remove-Item -LiteralPath $paths.tailscale -Force

    foreach ($bad in @(@('restart'), @('status', '--port', '5000'), @('start', '--port', '80'), @('start', '--bogus'), @('tailscale', '--port', '5000'))) {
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
    Write-Output 'Console checks passed (start/stop/status idempotency, stale PID and lock, 127.0.0.1 bind, phone access configuration, logon task, Node tests).'
} finally {
    try { Stop-FactoryConsole | Out-Null } catch { }
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
