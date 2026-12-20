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
        tailscale = Join-Path $directory 'tailscale.json'
    }
}

# Phone access (docs/dev/CONSOLE-PHONE.md). tailscale.json holds the owner
# login, this machine's ts.net name and the path secret; the console reads it
# at start. The patterns match console/server/config.js.
$script:FactoryConsoleOwnerPattern = '^[^\s@]{1,128}@[^\s@]{1,128}$'
$script:FactoryConsoleHostPattern = '^(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\.ts\.net$'

function Read-FactoryConsoleTailscale {
    param($Paths)
    if (-not [IO.File]::Exists($Paths.tailscale)) { return $null }
    try {
        $document = [IO.File]::ReadAllText($Paths.tailscale) | ConvertFrom-Json -DateKind String
        if ($document.schemaVersion -ne 1 -or [string]$document.pathSecret -cnotmatch '^[0-9a-f]{64}$' -or
            [string]$document.ownerLogin -cnotmatch $script:FactoryConsoleOwnerPattern -or [string]$document.host -cnotmatch $script:FactoryConsoleHostPattern) {
            return [pscustomobject]@{ invalid = $true }
        }
        return $document
    } catch {
        return [pscustomobject]@{ invalid = $true }
    }
}

# True when the open file is the current user's only: on Windows one explicit
# Allow rule for the current user and no inherited rule, elsewhere no group or
# other permission bits. A file system without ACLs (FAT, exFAT, some network
# shares) fails the check.
function Test-FactoryConsoleOwnerOnlyFile {
    param([IO.FileStream]$Stream)
    try {
        if (-not $IsWindows) { return ([int][IO.File]::GetUnixFileMode($Stream.SafeFileHandle) -band 0x3F) -eq 0 }
        $acl = [IO.FileSystemAclExtensions]::GetAccessControl($Stream)
        $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
        return $acl.AreAccessRulesProtected -and $rules.Count -eq 1 -and -not $rules[0].IsInherited -and
            $rules[0].AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
            $rules[0].IdentityReference -eq [Security.Principal.WindowsIdentity]::GetCurrent().User
    } catch {
        return $false
    }
}

# Writes a file for the current user only. The temporary file gets its
# owner-only permissions when it is created, before the secret is written, and
# is removed whatever happens. When they cannot be applied or verified, nothing
# is written, the target stays as it was and $Failure is thrown.
function Write-FactoryConsoleOwnerOnlyFile {
    param($Paths, [string]$Path, [string]$Text, [string]$Failure)
    New-Item -ItemType Directory -Path $Paths.directory -Force | Out-Null
    $temporary = "$Path.$PID.$([Guid]::NewGuid().ToString('N')).tmp"
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Text)
    $stream = $null
    try {
        if ($IsWindows) {
            $acl = [Security.AccessControl.FileSecurity]::new()
            $acl.SetAccessRuleProtection($true, $false)
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl', 'Allow'))
            $stream = [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($temporary), [IO.FileMode]::CreateNew, [Security.AccessControl.FileSystemRights]::FullControl, [IO.FileShare]::None, 4096, [IO.FileOptions]::None, $acl)
        } else {
            $options = [IO.FileStreamOptions]@{ Mode = [IO.FileMode]::CreateNew; Access = [IO.FileAccess]::Write; Share = [IO.FileShare]::None
                UnixCreateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite }
            $stream = [IO.FileStream]::new($temporary, $options)
        }
        if (-not (Test-FactoryConsoleOwnerOnlyFile -Stream $stream)) { throw $Failure }
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
        $stream.Dispose()
        $stream = $null
        [IO.File]::Move($temporary, $Path, $true)
    } finally {
        if ($null -ne $stream) { $stream.Dispose() }
        try { [IO.File]::Delete($temporary) } catch { }
    }
}

function Get-FactoryConsoleOwnerOnlyFailure {
    param($Paths, [string]$Name, [string]$Outcome)
    return "$Name cannot be made readable by your account only in '$($Paths.directory)' (a file system without permissions, such as FAT, exFAT or a network share?). $Outcome; set CLAUDE_FACTORY_CONSOLE_HOME to a folder on an NTFS drive in your profile."
}

# Checks up front, with an empty probe file, that the owner-only writer works in
# the console folder, so a caller can refuse before it changes anything. The
# probe, and the folder when this created it, are removed.
function Assert-FactoryConsoleOwnerOnlyFolder {
    param($Paths, [string]$Name, [string]$Outcome)
    $created = -not [IO.Directory]::Exists($Paths.directory)
    $probe = Join-Path $Paths.directory ".owner-only-probe.$PID.$([Guid]::NewGuid().ToString('N'))"
    try {
        Write-FactoryConsoleOwnerOnlyFile -Paths $Paths -Path $probe -Text '' `
            -Failure (Get-FactoryConsoleOwnerOnlyFailure -Paths $Paths -Name $Name -Outcome $Outcome)
    } finally {
        try { [IO.File]::Delete($probe) } catch { }
        if ($created) { try { [IO.Directory]::Delete($Paths.directory) } catch { } }
    }
}

# tailscale.json holds the path secret: written for the current user only.
function Write-FactoryConsoleTailscale {
    param($Paths, [string]$OwnerLogin, [string]$TailnetHost, [string]$Secret)
    $document = [ordered]@{ schemaVersion = 1; ownerLogin = $OwnerLogin; host = $TailnetHost; pathSecret = $Secret
        changedAt = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture) }
    Write-FactoryConsoleOwnerOnlyFile -Paths $Paths -Path $Paths.tailscale -Text ($document | ConvertTo-Json) `
        -Failure (Get-FactoryConsoleOwnerOnlyFailure -Paths $Paths -Name 'tailscale.json' -Outcome 'Phone access was not changed')
}

function Get-FactoryConsoleServeCommand {
    param([int]$Port, [string]$Secret)
    return "tailscale serve --bg --https=443 http://127.0.0.1:$Port/$Secret"
}

# `factory console tailscale [set <login> <host>|command|rotate|clear]`. It
# never runs tailscale itself: the owner runs the printed serve command.
function Invoke-FactoryConsoleTailscale {
    param([string[]]$Arguments = @())
    $usage = 'Use: factory console tailscale [set <owner-login> <machine>.<tailnet>.ts.net|command|rotate|clear] [--json]'
    $paths = Get-FactoryConsolePaths
    $action = if ($Arguments.Count) { ([string]$Arguments[0]).ToLowerInvariant() } else { 'show' }
    if (($action -eq 'set' -and $Arguments.Count -ne 3) -or ($action -ne 'set' -and $Arguments.Count -gt 1) -or $action -notin @('show', 'set', 'command', 'rotate', 'clear')) { throw $usage }
    $current = Read-FactoryConsoleTailscale -Paths $paths
    $newSecret = { [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant() }
    $changed = $false
    switch ($action) {
        'set' {
            $owner = ([string]$Arguments[1]).Trim()
            $tailnetHost = ([string]$Arguments[2]).Trim().ToLowerInvariant().TrimEnd('.')
            if ($owner -cnotmatch $script:FactoryConsoleOwnerPattern) { throw "The owner login must be one Tailscale login such as 'name@example.test' or 'name@github'." }
            if ($tailnetHost -cnotmatch $script:FactoryConsoleHostPattern) { throw "The host must be this machine's name on the tailnet, '<machine>.<tailnet>.ts.net'." }
            $secret = if ($null -ne $current -and -not $current.PSObject.Properties['invalid']) { [string]$current.pathSecret } else { & $newSecret }
            Write-FactoryConsoleTailscale -Paths $paths -OwnerLogin $owner -TailnetHost $tailnetHost -Secret $secret
            $changed = $true
        }
        'rotate' {
            if ($null -eq $current -or $current.PSObject.Properties['invalid']) { throw "Phone access is not configured; run 'factory console tailscale set <owner-login> <host>' first." }
            Write-FactoryConsoleTailscale -Paths $paths -OwnerLogin ([string]$current.ownerLogin) -TailnetHost ([string]$current.host) -Secret (& $newSecret)
            $changed = $true
        }
        'clear' {
            $changed = [IO.File]::Exists($paths.tailscale)
            Remove-Item -LiteralPath $paths.tailscale -Force -ErrorAction SilentlyContinue
        }
        'command' {
            if ($null -eq $current -or $current.PSObject.Properties['invalid']) { throw "Phone access is not configured; run 'factory console tailscale set <owner-login> <host>' first." }
        }
    }
    $document = Read-FactoryConsoleTailscale -Paths $paths
    $status = Get-FactoryConsoleStatus
    $port = if ($status.port) { [int]$status.port } else { Get-FactoryConsolePort }
    $result = [ordered]@{ action = $action; changed = $changed; state = $status.state; tailscale = $status.tailscale
        restartNeeded = $changed -and $status.state -eq 'running'; serveCommand = $null }
    if ($action -in @('set', 'rotate', 'command') -and $null -ne $document -and -not $document.PSObject.Properties['invalid']) {
        $result.serveCommand = Get-FactoryConsoleServeCommand -Port $port -Secret ([string]$document.pathSecret)
    }
    if ($action -eq 'clear') { $result.serveCommand = 'tailscale serve --https=443 off' }
    return $result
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

# console.json holds the per-start token, which also asks the console for a
# pairing code, so its reader can write as the operator: written for the
# current user only, like tailscale.json.
function Write-FactoryConsoleRecord {
    param($Paths, $Record)
    Write-FactoryConsoleOwnerOnlyFile -Paths $Paths -Path $Paths.record -Text ($Record | ConvertTo-Json -Depth 5) `
        -Failure (Get-FactoryConsoleOwnerOnlyFailure -Paths $Paths -Name 'console.json' -Outcome 'The console was not started')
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
    $document = Read-FactoryConsoleTailscale -Paths $paths
    $invalid = $null -ne $document -and [bool]$document.PSObject.Properties['invalid']
    $configured = $null -ne $document -and -not $invalid
    $tailscale = [ordered]@{
        configured = $configured; invalid = $invalid
        ownerLogin = if ($configured) { [string]$document.ownerLogin } else { $null }
        host = if ($configured) { [string]$document.host } else { $null }
        url = if ($configured) { "https://$([string]$document.host)/" } else { $null }
        # What the running console reports: blocked is null when proxied access works.
        live = if ($healthy) { $health.PSObject.Properties['tailscale']?.Value } else { $null }
    }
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
        tailscale = $tailscale
    }
}

function Get-FactoryConsoleTailscaleText {
    param($Status)
    $tailscale = $Status.tailscale
    if ($tailscale.invalid) { return @("Tailscale: tailscale.json is invalid; run 'factory console tailscale set <owner-login> <host>'.") }
    if (-not $tailscale.configured) { return @('Tailscale: not configured') }
    $lines = @("Tailscale: owner $($tailscale.ownerLogin), $($tailscale.url)")
    $live = $tailscale.live
    if ($Status.state -ne 'running' -or $null -eq $live) { return $lines + @('Phone access: off (the console is not running)') }
    if (-not $live.configured) { return $lines + @("Phone access: off (restart the console to apply tailscale.json)") }
    $funnel = if ($live.blocked -eq 'serve-state-unknown' -or $live.blocked -eq 'configuration' -or $null -eq $live.PSObject.Properties['funnel']) { 'unknown' } elseif ($live.funnel) { 'ON' } else { 'off' }
    $lines += "Funnel: $funnel$(if ($funnel -ne 'off') { ' (proxied requests are refused while Funnel is on or unknown)' })"
    $lines += if ($null -eq $live.blocked) { 'Phone access: ready' } else { "Phone access: refused ($($live.blocked))$(if ($live.PSObject.Properties['error'] -and $live.error) { ": $($live.error)" })" }
    return $lines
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
            $arguments = @($main, '--port', [string]$portNumber, '--log-file', $paths.log, '--plugin-root', $PluginRoot, '--tailscale-file', $paths.tailscale) |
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
                try {
                    Write-FactoryConsoleRecord -Paths $paths -Record ([ordered]@{
                        schemaVersion = 1; pid = $process.Id
                        processStartTimeUtc = $process.StartTime.ToUniversalTime().ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                        port = $portNumber; instanceId = $instance; token = $token
                        startedAt = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                        node = $node; pluginRoot = $PluginRoot
                    })
                } catch {
                    # A token nobody can be kept from reading must not stay live.
                    Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
                    throw
                }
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

# The agent shell this command runs in, or $null: a worker session
# (CLAUDE_FACTORY_TASK_ID, Claude or Codex), an orchestrator started by
# `factory start` (CLAUDE_FACTORY_ORCHESTRATOR, Claude, Codex or Google), or
# any Claude Code session (CLAUDECODE).
function Get-FactoryConsoleAgentShell {
    if ($env:CLAUDE_FACTORY_TASK_ID) { return "a worker session (task $($env:CLAUDE_FACTORY_TASK_ID); CLAUDE_FACTORY_TASK_ID is set)" }
    if ($env:CLAUDE_FACTORY_ORCHESTRATOR) { return 'a Factory orchestrator (CLAUDE_FACTORY_ORCHESTRATOR is set)' }
    if ($env:CLAUDECODE) { return 'a Claude Code session (CLAUDECODE is set)' }
    return $null
}

# `factory console pair [--phone]`: asks the running console for a one-time code
# with the shutdown token and prints the link that pairs a browser for answers,
# GO and reject (docs/dev/CONSOLE.md). With -Phone the code pairs only the
# owner's phone through tailscale serve (docs/dev/CONSOLE-PHONE.md); a phone
# itself can never ask for one. The code lives only in the service's memory.
function Request-FactoryConsolePairing {
    param([switch]$Open, [switch]$Phone)
    # The paired page writes as the operator: an agent must not pair one, or
    # its GO would be recorded as the operator's. No code is even requested.
    $agent = Get-FactoryConsoleAgentShell
    if ($agent) {
        throw "'factory console pair' cannot run in $agent. Run it in your own PowerShell terminal: a browser paired from an agent shell would write as the operator. If no agent runs in this window, open a new PowerShell window."
    }
    $paths = Get-FactoryConsolePaths
    $record = Read-FactoryConsoleRecord -Paths $paths
    if (-not (Test-FactoryConsoleProcess -Record $record)) { throw "The console is not running. Run 'factory console start' first." }
    try {
        $target = if ($Phone) { @{ Body = '{"target":"phone"}'; ContentType = 'application/json' } } else { @{} }
        $issued = Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:$([int]$record.port)/api/console/pairing" -Headers @{ 'X-Console-Token' = [string]$record.token } `
            @target -TimeoutSec 5 -NoProxy -ErrorAction Stop
    } catch {
        throw "The console refused a pairing code: $($_.Exception.Message)$(if ($Phone) { " Phone pairing needs phone access: see 'factory console tailscale'." })"
    }
    $url = [string]$issued.url
    $expected = if ($Phone) { '^https://[a-z0-9-]+(\.[a-z0-9-]+)*\.ts\.net/#/pair\?code=[0-9a-f]{32}$' } else { '^http://127\.0\.0\.1:\d+/#/pair\?code=[0-9a-f]{32}$' }
    if ($url -cnotmatch $expected) { throw 'The console answered with an unexpected pairing link.' }
    if ($Open) { Start-Process -FilePath $url | Out-Null }
    return [ordered]@{ url = $url; target = $(if ($Phone) { 'phone' } else { 'local' }); expiresAt = [string]$issued.expiresAt; ttlSeconds = [int]$issued.ttlSeconds; opened = [bool]$Open }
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
    if ($Status.Contains('tailscale')) { Get-FactoryConsoleTailscaleText -Status $Status | ForEach-Object { Write-Output $_ } }
}

# Parses `factory console <action> [--port N] [--json]` and prints the result.
function Invoke-FactoryConsoleCommand {
    param([string]$Action = 'status', [string[]]$Options = @(), [string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
    $usage = 'Use: factory console start|stop|status|install|uninstall [--port N] [--json], factory console pair [--open|--phone] [--json], or factory console tailscale [set <owner-login> <host>|command|rotate|clear] [--json]'
    $action = if ($Action) { $Action.ToLowerInvariant() } else { 'status' }
    if ($action -notin @('start', 'stop', 'status', 'install', 'uninstall', 'pair', 'tailscale')) { throw $usage }
    $json = $false
    $port = ''
    $open = $false
    $phone = $false
    $tailscaleArguments = [Collections.Generic.List[string]]::new()
    for ($index = 0; $index -lt $Options.Count; $index++) {
        $option = [string]$Options[$index]
        if ($option -ceq '--json') { $json = $true }
        elseif ($option -ceq '--port' -and $action -in @('start', 'install') -and $index + 1 -lt $Options.Count) { $port = [string]$Options[++$index]; $null = Get-FactoryConsolePort -Requested $port }
        elseif ($option -ceq '--open' -and $action -eq 'pair' -and -not $phone) { $open = $true }
        # The phone link is opened on the phone, never in this machine's browser.
        elseif ($option -ceq '--phone' -and $action -eq 'pair' -and -not $open) { $phone = $true }
        elseif ($action -eq 'tailscale' -and -not $option.StartsWith('--', [StringComparison]::Ordinal)) { $tailscaleArguments.Add($option) }
        else { throw $usage }
    }
    $result = switch ($action) {
        'pair' { Request-FactoryConsolePairing -Open:$open -Phone:$phone }
        'tailscale' { Invoke-FactoryConsoleTailscale -Arguments @($tailscaleArguments) }
        'start' { Start-FactoryConsole -Port $port -PluginRoot $PluginRoot }
        'stop' { Stop-FactoryConsole }
        'status' { $status = Get-FactoryConsoleStatus; $status.autostart = Get-FactoryConsoleAutostart; $status }
        'install' { Install-FactoryConsoleAutostart -Port $port -PluginRoot $PluginRoot }
        'uninstall' { Uninstall-FactoryConsoleAutostart }
    }
    if ($json) { return ($result | ConvertTo-Json -Depth 6) }
    switch ($action) {
        'pair' {
            if ($result.target -eq 'phone') { Write-Output "Open this link on your phone, with Tailscale on, to pair it with the console. It works once, within $($result.ttlSeconds) seconds, and only on your phone:" }
            else { Write-Output "Open this link in the browser to pair it with the console. It works once, within $($result.ttlSeconds) seconds:" }
            Write-Output $result.url
            if ($result.opened) { Write-Output 'Opened it in the default browser.' }
        }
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
        'tailscale' {
            switch ($result.action) {
                'set' { Write-Output 'Phone access configured.' }
                'rotate' { Write-Output 'Path secret replaced: the old serve command no longer works.' }
                'clear' { Write-Output $(if ($result.changed) { 'Phone access removed.' } else { 'Phone access was not configured.' }) }
            }
            Get-FactoryConsoleTailscaleText -Status $result | ForEach-Object { Write-Output $_ }
            if ($result.restartNeeded) { Write-Output "Restart the console to apply: factory console stop, then factory console start." }
            if ($result.serveCommand) {
                Write-Output $(if ($result.action -eq 'clear') { 'To stop serving the console on the tailnet, run:' } else { 'Run this once on this machine (it keeps working across restarts; never use tailscale funnel):' })
                Write-Output "  $($result.serveCommand)"
            }
        }
    }
}
