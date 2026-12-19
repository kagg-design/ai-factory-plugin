#requires -Version 7.6
# `factory console start|stop|status`: manages the local console service
# (docs/dev/CONSOLE.md). The service is a Node process bound to 127.0.0.1.
# Its own files live in <runtime home>/console; it never touches factory
# state, and no factory or scheduler depends on it.

$script:FactoryConsoleDefaultPort = 47800
$script:FactoryConsoleMinimumNode = [version]'20.11.0'

function Get-FactoryConsolePaths {
    $directory = if ($env:CLAUDE_FACTORY_CONSOLE_HOME) {
        [IO.Path]::GetFullPath($env:CLAUDE_FACTORY_CONSOLE_HOME)
    } else {
        $runtimeHome = if ($env:CLAUDE_FACTORY_HOME) { $env:CLAUDE_FACTORY_HOME }
        elseif ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'ClaudeFactory' }
        else { Join-Path $HOME 'AppData\Local\ClaudeFactory' }
        Join-Path ([IO.Path]::GetFullPath($runtimeHome)) 'console'
    }
    return [pscustomobject]@{
        directory = $directory
        record = Join-Path $directory 'console.json'
        log = Join-Path $directory 'console.log'
    }
}

function Get-FactoryConsolePort {
    param([string]$Requested = '')
    $text = if ($Requested) { $Requested } elseif ($env:CLAUDE_FACTORY_CONSOLE_PORT) { $env:CLAUDE_FACTORY_CONSOLE_PORT } else { [string]$script:FactoryConsoleDefaultPort }
    $port = 0
    if ($text -notmatch '^\d{1,5}$' -or -not [int]::TryParse($text, [ref]$port) -or $port -lt 1024 -or $port -gt 65535) {
        throw 'The console port must be an integer from 1024 to 65535.'
    }
    return $port
}

function Get-FactoryConsoleNode {
    $command = if ($env:CLAUDE_FACTORY_NODE) { $env:CLAUDE_FACTORY_NODE } else { (Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
    if (-not $command) { throw "Node.js $($script:FactoryConsoleMinimumNode) or newer is required for the console; 'node' was not found." }
    $versionText = ((& $command --version) | Out-String).Trim().TrimStart('v')
    $version = $null
    if (-not [version]::TryParse(($versionText -replace '-.*$', ''), [ref]$version) -or $version -lt $script:FactoryConsoleMinimumNode) {
        throw "Node.js $($script:FactoryConsoleMinimumNode) or newer is required for the console; found '$versionText'."
    }
    return $command
}

function Read-FactoryConsoleRecord {
    param($Paths)
    if (-not [IO.File]::Exists($Paths.record)) { return $null }
    try {
        return [IO.File]::ReadAllText($Paths.record) | ConvertFrom-Json -DateKind String
    } catch {
        return [pscustomobject]@{ corrupt = $true }
    }
}

function Write-FactoryConsoleRecord {
    param($Paths, $Record)
    New-Item -ItemType Directory -Path $Paths.directory -Force | Out-Null
    $temporary = "$($Paths.record).$PID.tmp"
    [IO.File]::WriteAllText($temporary, ($Record | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($temporary, $Paths.record, $true)
}

# A recorded PID counts only while the same node process runs: a reused PID
# has another start time.
function Test-FactoryConsoleProcess {
    param($Record)
    if ($null -eq $Record) { return $false }
    $processId = 0
    if (-not [int]::TryParse([string]$Record.PSObject.Properties['pid']?.Value, [ref]$processId) -or $processId -le 0) { return $false }
    try { $process = Get-Process -Id $processId -ErrorAction Stop } catch { return $false }
    if ($process.ProcessName -notmatch '^node') { return $false }
    $expected = [DateTime]::MinValue
    $recordedStart = [string]$Record.PSObject.Properties['processStartTimeUtc']?.Value
    if (-not $recordedStart -or -not [DateTime]::TryParse($recordedStart, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$expected)) { return $false }
    return [Math]::Abs(($process.StartTime.ToUniversalTime() - $expected).TotalSeconds) -lt 1
}

function Get-FactoryConsoleHealth {
    param([int]$Port, [int]$TimeoutSeconds = 2)
    try {
        return Invoke-RestMethod -Uri "http://127.0.0.1:$Port/api/health" -TimeoutSec $TimeoutSeconds -NoProxy -ErrorAction Stop
    } catch {
        return $null
    }
}

function Get-FactoryConsoleStatus {
    $paths = Get-FactoryConsolePaths
    $record = Read-FactoryConsoleRecord -Paths $paths
    $alive = Test-FactoryConsoleProcess -Record $record
    $health = if ($alive) { Get-FactoryConsoleHealth -Port ([int]$record.port) } else { $null }
    $healthy = $null -ne $health -and [string]$health.instanceId -ceq [string]$record.instanceId
    return [ordered]@{
        schemaVersion = 1
        state = if ($alive) { 'running' } else { 'stopped' }
        pid = if ($alive) { [int]$record.pid } else { $null }
        port = if ($alive) { [int]$record.port } else { $null }
        url = if ($alive) { "http://127.0.0.1:$([int]$record.port)/" } else { $null }
        startedAt = if ($alive) { [string]$record.startedAt } else { $null }
        healthy = $healthy
        stale = $null -ne $record -and -not $alive
        logPath = $paths.log
    }
}

function Use-FactoryConsoleLock {
    param([scriptblock]$Action)
    $paths = Get-FactoryConsolePaths
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($paths.directory.ToLowerInvariant()))).Substring(0, 16)
    $mutex = [Threading.Mutex]::new($false, "Local\AIFactoryConsole-$hash")
    $owned = $false
    try {
        # An abandoned lock (a start or stop that was killed) passes to the next caller.
        try { $owned = $mutex.WaitOne([TimeSpan]::FromSeconds(30)) } catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw 'Another console start or stop is still running.' }
        return & $Action
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Start-FactoryConsole {
    param([string]$Port = '', [string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
    Use-FactoryConsoleLock {
        $paths = Get-FactoryConsolePaths
        $current = Get-FactoryConsoleStatus
        if ($current.state -eq 'running') {
            if ($Port -and (Get-FactoryConsolePort -Requested $Port) -ne $current.port) {
                throw "The console already runs on port $($current.port). Run 'factory console stop' before changing the port."
            }
            return [ordered]@{ started = $false; alreadyRunning = $true; staleRemoved = $false; status = $current }
        }
        $staleRemoved = [bool]$current.stale
        if ($staleRemoved) { Remove-Item -LiteralPath $paths.record -Force -ErrorAction SilentlyContinue }
        $portNumber = Get-FactoryConsolePort -Requested $Port
        $node = Get-FactoryConsoleNode
        $main = Join-Path $PluginRoot 'console\server\main.js'
        if (-not [IO.File]::Exists($main)) { throw "The console service is missing: $main" }
        New-Item -ItemType Directory -Path $paths.directory -Force | Out-Null
        $token = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
        $instance = 'c' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
        $childVariables = @{
            CLAUDE_FACTORY_CONSOLE_TOKEN = $token; CLAUDE_FACTORY_CONSOLE_INSTANCE = $instance
            CLAUDE_FACTORY_CONSOLE_PWSH = (Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' }))
            CLAUDE_FACTORY_TASK_ID = $null; CLAUDE_FACTORY_ORCHESTRATOR = $null; CLAUDE_FACTORY_EVENT_ACTOR = $null
        }
        $saved = @{}
        foreach ($name in $childVariables.Keys) { $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
        try {
            foreach ($name in $childVariables.Keys) { [Environment]::SetEnvironmentVariable($name, $childVariables[$name], 'Process') }
            $arguments = @($main, '--port', [string]$portNumber, '--log-file', $paths.log, '--plugin-root', $PluginRoot) |
                ForEach-Object { ConvertTo-FactoryWindowsArgument -Value ([string]$_) }
            # No stdio redirection: it would hand the caller's pipes to the service, and a
            # caller reading `factory console start | ...` would wait for the service to end.
            # The service writes its own log, startup failures included.
            $process = Start-Process -FilePath $node -ArgumentList ($arguments -join ' ') -WorkingDirectory (Split-Path -Parent $main) `
                -WindowStyle Hidden -PassThru
        } finally {
            foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process') }
        }
        $deadline = [DateTime]::UtcNow.AddSeconds(20)
        while ([DateTime]::UtcNow -lt $deadline) {
            if ($process.HasExited) {
                $detail = if ([IO.File]::Exists($paths.log)) { (@(Get-Content -LiteralPath $paths.log -Tail 3) -join ' ').Trim() } else { '' }
                throw "The console exited during startup (code $($process.ExitCode)). $detail"
            }
            $health = Get-FactoryConsoleHealth -Port $portNumber -TimeoutSeconds 1
            if ($null -ne $health -and [string]$health.instanceId -ceq $instance) {
                Write-FactoryConsoleRecord -Paths $paths -Record ([ordered]@{
                    schemaVersion = 1; pid = $process.Id
                    processStartTimeUtc = $process.StartTime.ToUniversalTime().ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                    port = $portNumber; instanceId = $instance; token = $token
                    startedAt = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                    node = $node; pluginRoot = $PluginRoot
                })
                return [ordered]@{ started = $true; alreadyRunning = $false; staleRemoved = $staleRemoved; status = Get-FactoryConsoleStatus }
            }
            Start-Sleep -Milliseconds 150
        }
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        throw "The console did not answer on port $portNumber within 20 seconds; see $($paths.log)."
    }
}

function Stop-FactoryConsole {
    Use-FactoryConsoleLock {
        $paths = Get-FactoryConsolePaths
        $record = Read-FactoryConsoleRecord -Paths $paths
        if ($null -eq $record) { return [ordered]@{ stopped = $false; alreadyStopped = $true; staleRemoved = $false } }
        if (-not (Test-FactoryConsoleProcess -Record $record)) {
            Remove-Item -LiteralPath $paths.record -Force -ErrorAction SilentlyContinue
            return [ordered]@{ stopped = $false; alreadyStopped = $true; staleRemoved = $true }
        }
        $processId = [int]$record.pid
        try {
            Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$([int]$record.port)/api/console/shutdown" -Headers @{ 'X-Console-Token' = [string]$record.token } -TimeoutSec 3 -NoProxy -ErrorAction Stop | Out-Null
        } catch {
            # An unresponsive console is ended below.
        }
        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        while ([DateTime]::UtcNow -lt $deadline -and (Test-FactoryConsoleProcess -Record $record)) { Start-Sleep -Milliseconds 100 }
        $forced = $false
        if (Test-FactoryConsoleProcess -Record $record) {
            Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
            $forced = $true
        }
        Remove-Item -LiteralPath $paths.record -Force -ErrorAction SilentlyContinue
        return [ordered]@{ stopped = $true; alreadyStopped = $false; staleRemoved = $false; forced = $forced; pid = $processId }
    }
}

function Write-FactoryConsoleStatusText {
    param($Status)
    $port = if ($Status.port) { [string]$Status.port } else { "$(Get-FactoryConsolePort) (configured)" }
    Write-Output "Console: $($Status.state)$(if ($Status.state -eq 'running' -and -not $Status.healthy) { ' (not answering)' })"
    Write-Output "PID: $(if ($Status.pid) { $Status.pid } else { '-' })"
    Write-Output "Port: $port"
    Write-Output "URL: $(if ($Status.url) { $Status.url } else { '-' })"
    if ($Status.startedAt) { Write-Output "Started: $($Status.startedAt)" }
    if ($Status.stale) { Write-Output 'A stale console record remains; the next start or stop removes it.' }
    if ($Status.Contains('autostart')) {
        Write-Output "Autostart: $(if ($Status.autostart.installed) { "installed ($($Status.autostart.taskName))" } else { 'not installed' })"
    }
}

# Parses `factory console <action> [--port N] [--json]` and prints the result.
function Invoke-FactoryConsoleCommand {
    param([string]$Action = 'status', [string[]]$Options = @(), [string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
    $usage = 'Use: factory console start|stop|status|install|uninstall [--port N] [--json]'
    $action = if ($Action) { $Action.ToLowerInvariant() } else { 'status' }
    if ($action -notin @('start', 'stop', 'status', 'install', 'uninstall')) { throw $usage }
    $json = $false
    $port = ''
    for ($index = 0; $index -lt $Options.Count; $index++) {
        $option = [string]$Options[$index]
        if ($option -ceq '--json') { $json = $true }
        elseif ($option -ceq '--port' -and $action -in @('start', 'install') -and $index + 1 -lt $Options.Count) { $port = [string]$Options[++$index]; $null = Get-FactoryConsolePort -Requested $port }
        else { throw $usage }
    }
    $result = switch ($action) {
        'start' { Start-FactoryConsole -Port $port -PluginRoot $PluginRoot }
        'stop' { Stop-FactoryConsole }
        'status' { $status = Get-FactoryConsoleStatus; $status.autostart = Get-FactoryConsoleAutostart; $status }
        'install' { Install-FactoryConsoleAutostart -Port $port -PluginRoot $PluginRoot }
        'uninstall' { Uninstall-FactoryConsoleAutostart }
    }
    if ($json) { return ($result | ConvertTo-Json -Depth 6) }
    switch ($action) {
        'status' { Write-FactoryConsoleStatusText -Status $result }
        'start' {
            if ($result.alreadyRunning) { Write-Output 'Console is already running.' }
            else { Write-Output "Console started$(if ($result.staleRemoved) { ' (removed a stale record)' })." }
            Write-FactoryConsoleStatusText -Status $result.status
        }
        'stop' {
            if ($result.alreadyStopped) { Write-Output "Console is already stopped$(if ($result.staleRemoved) { '; removed a stale record' })." }
            else { Write-Output "Console stopped (PID $($result.pid)$(if ($result.forced) { ', ended after the shutdown request timed out' }))." }
        }
        'install' { Write-Output "Autostart $(if ($result.replaced) { 'updated' } else { 'installed' }): '$($result.taskName)' starts the console at logon on port $($result.port) without elevation." }
        'uninstall' { Write-Output $(if ($result.removed) { "Autostart removed: '$($result.taskName)'." } else { "Autostart is not installed." }) }
    }
}
