#requires -Version 7.6
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot 'orchestrator-name.ps1')
. (Join-Path $PSScriptRoot 'production-report.ps1')

# Keep ownership across repeated dot-sourcing; nested acquisitions are counted.
if (-not (Get-Variable -Name FactoryStateMutexOwnership -Scope Global -ErrorAction SilentlyContinue)) {
    $global:FactoryStateMutexOwnership = @{}
}

$script:FactoryUtf8NoBom = New-Object Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot 'factory-events.ps1')

function Get-FactoryFileVersion {
    param([Parameter(Mandatory = $true)][string]$Path)

    # Metadata only: the large state file stays closed while nothing changes.
    $file = [IO.FileInfo]::new($Path)
    $file.Refresh()
    if (-not $file.Exists) { return 'missing' }
    return "$($file.LastWriteTimeUtc.Ticks):$($file.Length)"
}

function Get-FactoryPowerShellCommand {
    if ($PSVersionTable.PSVersion -lt [version]'7.6') {
        throw 'Factory requires PowerShell 7.6 or newer. Run it with pwsh; Windows PowerShell is not supported.'
    }
    $name = if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' }
    $path = Join-Path $PSHOME $name
    if (-not [IO.File]::Exists($path)) { throw "Factory cannot find its PowerShell 7 executable: $path" }
    return $path
}
try {
    # Claude Code and Git emit UTF-8. Keep native output decoding explicit.
    [Console]::InputEncoding = $script:FactoryUtf8NoBom
    [Console]::OutputEncoding = $script:FactoryUtf8NoBom
    $OutputEncoding = $script:FactoryUtf8NoBom
} catch {
    # Explicit ProcessStartInfo encodings below still protect captured output.
}

function ConvertTo-FactoryWindowsArgument {
    param([AllowEmptyString()][string]$Value)

    if ($Value -and $Value -notmatch '[\s"]') { return $Value }

    $builder = New-Object Text.StringBuilder
    [void]$builder.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') {
            $backslashes++
            continue
        }
        if ($character -eq '"') {
            [void]$builder.Append(('\' * (($backslashes * 2) + 1)))
            [void]$builder.Append('"')
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) {
            [void]$builder.Append(('\' * $backslashes))
            $backslashes = 0
        }
        [void]$builder.Append($character)
    }
    if ($backslashes -gt 0) {
        [void]$builder.Append(('\' * ($backslashes * 2)))
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Get-FactoryClaudeExecutable {
    # Selects the program behind every Claude call. An explicit command never
    # falls back to discovery, and neither accepts a script shim. Windows runs
    # .cmd and .bat through cmd.exe, which would execute parts of the prompt.
    param([AllowEmptyString()][string]$ClaudeCommand = '', [bool]$OnWindows = $IsWindows)

    $requested = $ClaudeCommand.Trim().Trim('"')
    $source = 'explicit Claude command'
    # Factory commands pass the default name on, so a plain 'claude' is no choice.
    if ($requested -in @('', 'claude')) {
        $requested = ([string]$env:CLAUDE_FACTORY_CLAUDE_COMMAND).Trim().Trim('"')
        $source = 'CLAUDE_FACTORY_CLAUDE_COMMAND'
    }
    $explicit = $requested -notin @('', 'claude')
    if (-not $explicit) { $requested = 'claude'; $source = 'PATH' }
    $program = if ($OnWindows) { 'claude.exe' } else { 'claude' }
    $remedy = "To select a native executable, set `$env:CLAUDE_FACTORY_CLAUDE_COMMAND to the full path of $program, or pass that path with -ClaudeCommand."
    if (-not $OnWindows) {
        $path = @(Get-Command $requested -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Source }) | Select-Object -First 1
        if ($path) { return [pscustomobject]@{ path = $path; source = $source; skippedShims = @() } }
        if ($explicit) { throw "The selected Claude command '$requested' ($source) is not an executable file. No other installation was tried. $remedy" }
        throw "Claude Code was not found on PATH. Install native Claude Code if it is missing. $remedy"
    }

    if ($explicit -and $requested -match '[\\/]') {
        $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($requested)
        if (-not [IO.Path]::GetExtension($path) -and [IO.File]::Exists("$path.exe")) { $path += '.exe' }
        if (-not [IO.File]::Exists($path)) {
            throw "The selected Claude executable does not exist: $path ($source). No other installation was tried. $remedy"
        }
        if ([IO.Path]::GetExtension($path) -ne '.exe') {
            throw "Factory requires a native Claude executable (.exe), not a command shim: $path ($source). No other installation was tried. $remedy"
        }
        return [pscustomobject]@{ path = $path; source = $source; skippedShims = @() }
    }

    # A relative entry would select a program from the current folder, which can
    # be an untrusted repository. Get-Command follows such entries, so walk PATH.
    $directories = @(([string]$env:PATH).Split([IO.Path]::PathSeparator) | ForEach-Object { $_.Trim().Trim('"') } |
        Where-Object { [IO.Path]::IsPathFullyQualified($_) })
    if ($explicit) {
        $name = if ([IO.Path]::HasExtension($requested)) { $requested } else { "$requested.exe" }
        if ([IO.Path]::GetExtension($name) -eq '.exe') {
            foreach ($directory in $directories) {
                # Join keeps the folder even for a drive-relative name such as C:claude.exe.
                $path = [IO.Path]::Join($directory, $name)
                if ([IO.File]::Exists($path)) { return [pscustomobject]@{ path = $path; source = $source; skippedShims = @() } }
            }
        }
        throw "The selected Claude command '$requested' ($source) is not on PATH as a native executable (.exe). No other installation was tried. $remedy"
    }

    $shims = [Collections.Generic.List[string]]::new()
    foreach ($directory in $directories) {
        $path = [IO.Path]::Combine($directory, 'claude.exe')
        if ([IO.File]::Exists($path)) {
            return [pscustomobject]@{ path = $path; source = $source; skippedShims = $shims.ToArray() }
        }
        foreach ($name in 'claude.ps1', 'claude.cmd', 'claude.bat', 'claude') {
            $shim = [IO.Path]::Combine($directory, $name)
            if ([IO.File]::Exists($shim)) { $shims.Add($shim); break }
        }
    }
    if ($shims.Count) {
        throw "PATH has no claude.exe, only a script shim that Factory does not run: $($shims -join ', '). Install native Claude Code if it is missing. $remedy"
    }
    throw "Claude Code was not found: PATH has no claude.exe. Install native Claude Code if it is missing. $remedy"
}

function Invoke-FactoryNativeProcess {
    param(
        [Parameter(Mandatory = $true)][string]$Command,
        [switch]$Claude,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory = "",
        [hashtable]$Environment = @{},
        [ValidateRange(0, 3600)][int]$TimeoutSeconds = 0,
        [switch]$KillProcessTreeOnTimeout,
        [switch]$ReturnOnTimeout,
        [string]$StandardInputText,
        [string]$ProcessRecordPath
    )

    if ($Command -in @('pwsh', 'pwsh.exe')) { $Command = Get-FactoryPowerShellCommand }
    $executable = if ($Claude) {
        (Get-FactoryClaudeExecutable $Command).path
    } else {
        $resolvedCommand = Get-Command $Command -ErrorAction Stop
        if ([string]$resolvedCommand.Source) { [string]$resolvedCommand.Source } else { [string]$resolvedCommand.Path }
    }
    if (-not $executable) { throw "Could not resolve executable '$Command'." }

    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $executable
    $startInfo.Arguments = (@($Arguments | ForEach-Object {
        ConvertTo-FactoryWindowsArgument -Value ([string]$_)
    }) -join ' ')
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    if ($StandardInputText) { $startInfo.StandardInputEncoding = $script:FactoryUtf8NoBom }
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    if ($null -ne $startInfo.PSObject.Properties["StandardOutputEncoding"]) {
        $startInfo.StandardOutputEncoding = $script:FactoryUtf8NoBom
    }
    if ($null -ne $startInfo.PSObject.Properties["StandardErrorEncoding"]) {
        $startInfo.StandardErrorEncoding = $script:FactoryUtf8NoBom
    }
    if ($WorkingDirectory) {
        $startInfo.WorkingDirectory = [IO.Path]::GetFullPath($WorkingDirectory)
    }
    foreach ($entry in $Environment.GetEnumerator()) {
        if ($null -eq $entry.Value) {
            $startInfo.EnvironmentVariables.Remove([string]$entry.Key)
        } else {
            $startInfo.EnvironmentVariables[[string]$entry.Key] = [string]$entry.Value
        }
    }

    $process = New-Object Diagnostics.Process
    $process.StartInfo = $startInfo
    try {
        $elapsed = [Diagnostics.Stopwatch]::StartNew()
        if (-not $process.Start()) { throw "Failed to start '$executable'." }
        if ($ProcessRecordPath) {
            try {
                Write-FactoryJsonAtomic $ProcessRecordPath @{
                    pid=$process.Id; processStartTimeUtc=$process.StartTime.ToUniversalTime().ToString('o')
                }
            } catch {
                if (-not $process.HasExited) { $process.Kill($true) }
                throw
            }
        }
        if (-not $StandardInputText) { $process.StandardInput.Close() }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        # Never put review material in argv. Drain both streams while writing.
        if ($StandardInputText) {
            $write = $process.StandardInput.WriteAsync($StandardInputText)
            if (-not $write.Wait([Math]::Max(1, $TimeoutSeconds) * 1000)) {
                try { $process.Kill([bool]$KillProcessTreeOnTimeout) } catch {}
                throw 'Native command timed out while reading input.'
            }
            $process.StandardInput.Close()
        }
        $timeoutStage = ''
        $outputCaptureIncomplete = $false
        if ($TimeoutSeconds -gt 0) {
            if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
                try { $process.Kill([bool]$KillProcessTreeOnTimeout) } catch { }
                if (-not $ReturnOnTimeout) { throw "Native command '$Command' timed out after $TimeoutSeconds seconds." }
                $timeoutStage = 'process-exit'
                $null = $process.WaitForExit(5000)
            }
        } else { $process.WaitForExit() }
        if (-not $timeoutStage -and $KillProcessTreeOnTimeout -and $TimeoutSeconds -gt 0) {
            $remaining = [Math]::Max(1,($TimeoutSeconds * 1000)-[int]$elapsed.ElapsedMilliseconds)
            # A completed process can leave a descendant holding its redirected
            # streams open. Do not spend the entire command deadline waiting for
            # that descendant when callers explicitly accept a partial capture.
            $captureWait = if ($ReturnOnTimeout) { [Math]::Min($remaining,5000) } else { $remaining }
            $capture = [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@($stdoutTask,$stderrTask))
            if (-not $capture.Wait($captureWait)) {
                if ($ReturnOnTimeout) {
                    # Stop the descendant. The output already written then becomes readable.
                    $outputCaptureIncomplete = $true
                    try { $process.Kill($true); $null = $capture.Wait(1000) } catch { }
                } else {
                    try { $process.Kill($true) } catch { }
                    throw "Native command '$Command' output capture timed out; inspect the retained isolated job."
                }
            }
        }
        $stdout = if ((-not $timeoutStage -and -not $outputCaptureIncomplete) -or $stdoutTask.IsCompletedSuccessfully) { $stdoutTask.Result.TrimEnd("`r", "`n") } else { '' }
        $stderr = if ((-not $timeoutStage -and -not $outputCaptureIncomplete) -or $stderrTask.IsCompletedSuccessfully) { $stderrTask.Result.TrimEnd("`r", "`n") } else { '' }
        $combined = @($stdout, $stderr) | Where-Object { $_ } | ForEach-Object { [string]$_ }
        return [pscustomobject]@{
            exitCode = $(if ($timeoutStage) { $null } else { $process.ExitCode })
            timedOut = [bool]$timeoutStage
            timeoutStage = $timeoutStage
            outputCaptureIncomplete = $outputCaptureIncomplete
            timeoutSeconds = $TimeoutSeconds
            stdout = $stdout
            stderr = $stderr
            output = ($combined -join [Environment]::NewLine)
        }
    } finally {
        $process.Dispose()
    }
}

function Remove-FactoryAnsiSequences {
    param([AllowNull()][string]$Value)

    if (-not $Value) { return "" }
    $withoutOsc = [regex]::Replace($Value, '\x1B\][^\x07]*(?:\x07|\x1B\\)', "")
    $withoutCsi = [regex]::Replace($withoutOsc, '\x1B\[[0-?]*[ -/]*[@-~]', "")
    return [regex]::Replace($withoutCsi, '\x1B[@-_]', "")
}

function ConvertTo-FactoryReportText {
    param($Text, [int]$MaximumLength = 400, [switch]$KeepSitePaths)
    # Text leaves the machine: redact secrets, internal hosts and local paths.
    $value = ([string]$Text) -replace '\s+', ' '
    $value = [regex]::Replace($value, '(?i)((?:\b(?:Set-)?Cookie["'']?\s*:\s*|--cookie[ =]+)["'']?)[^\s;"''`]+(?:(?<==)"[^"]*")?(?:;\s*[^\s;="''`]+=(?:"[^"]*"|[^\s;"''`]*))*', '$1[redacted]')
    $value = [regex]::Replace($value, '(?i)\b(gh[pousr]_[A-Za-z0-9]{16,}|github_pat_\w{16,}|xox[abprs]-[A-Za-z0-9-]{8,}|sk-[A-Za-z0-9_-]{16,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{30,}|eyJ[\w-]{10,}\.[\w-]{10,}\.[\w-]{10,}|[12]/\d+(?:/\d+)?:[0-9a-f]{32})\b', '[redacted]')
    # An AWS secret key has no prefix. Its mixed case and digits set it apart from a commit SHA.
    $value = [regex]::Replace($value, '(?<![\w/+.-])(?=[^A-Z\s]{0,39}[A-Z])(?=[^a-z\s]{0,39}[a-z])(?=\D{0,39}\d)[A-Za-z0-9/+]{40}(?![\w/+=-]|\.\w)', '[redacted]')
    $value = [regex]::Replace($value, '(?i)\b(password|passwd|secret|token|api[_-]?key|private[_-]?key|credential)(s?\s*[:=]\s*)\S+', '$1$2[redacted]')
    # An SSH remote, a GitHub noreply address and a retina image name no person.
    $value = [regex]::Replace($value, '(?i)(?<![\w.+%-])(?!git@github\.com\b|noreply@github\.com\b|[\w.+-]+@users\.noreply\.github\.com\b)[\w.+%-]+(?:@|%40)(?!\d+\.\d|\d+x\.(?:png|jpe?g|gif|webp|avif|svg)\b)(?:[\w-]+\.)+\p{L}{2,}', '[email]')
    # Internal hosts and their URLs: localhost, private IPv4, local-only
    # suffixes, staging hosts, private hosting, Asana and Slack workspaces.
    # Public hosts such as github.com and api.slack.com stay.
    $value = [regex]::Replace($value, '(?i)(?<![\w.-])(?:[a-z][a-z0-9+.-]*://)?(?:[\w-]+@)?(?:localhost|127(?:\.\d{1,3}){3}|10(?:\.\d{1,3}){3}|192\.168(?:\.\d{1,3}){2}|172\.(?:1[6-9]|2\d|3[01])(?:\.\d{1,3}){2}|(?:[\w-]+\.)+(?:local|localhost|internal|intranet|corp|lan|home\.arpa|test)|(?:[\w-]+\.)*[\w-]*staging[\w-]*(?:\.[\w-]+)+|app\.asana\.com|(?!(?:api|docs|status|www)\.slack\.)(?:[\w-]+\.)+slack\.com|(?:[\w-]+\.)+(?:rapydapps|rapyd)\.cloud)(?::\d+)?(?![\w-]|\.[\w-])(?:[/?#][^\s''"`<>|]*)?', '[internal]')
    # A path can contain spaces if it is quoted, has a later backslash, or ends in a user's full name.
    $start = '(?:file:/*)?(?:[a-z]:[\\/]|(?:~|%\w+%)\\)'
    $value = [regex]::Replace($value, "(?i)([`"'])(?:$start|\\\\)[^`"']*\1", '[path]')
    $value = [regex]::Replace($value, '(?i)(?<![\w/])(?:file:/*)?[a-z]:[\\/]Users[\\/][^\s\\/"''`<>|]+(?:(?:\s+(?-i:\p{Lu})[\p{L}''-]*){1,3}|\s+[\p{L}''-]+(?=$|[.,;:)]))(?![\p{L}\\/''-])', '[path]')
    $value = [regex]::Replace($value, "(?i)(?<![\w/])$start[^\s`"'``<>|]*(?:\s+[^\s`"'``<>|\\]+\\[^\s`"'``<>|]*)*", '[path]')
    $value = [regex]::Replace($value, '\\\\[^\s''"`<>|]+', '[path]')
    # Steps for a person can name a site path such as /wp-admin/edit.php.
    $folders = if ($KeepSitePaths) { '(?:~/|/(?:home|Users|Volumes|root|tmp|var|etc|opt|mnt|usr|srv|private|app|github|workspace|builds|__w|[a-z])/)(?:[\w.@-]+/)*' } else { '~?/(?:[\w.@-]+/)+' }
    $value = [regex]::Replace($value, "(?<![\w.:/~-])$folders[\w.@-]*", '[path]')
    $value = $value.Trim()
    if ($value.Length -gt $MaximumLength) { $value = $value.Substring(0, $MaximumLength - 3).TrimEnd() + '...' }
    return $value
}

function ConvertFrom-FactoryProjectContextOutput {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline = $true)][AllowNull()]$InputObject)

    begin { $lines = [Collections.Generic.List[string]]::new() }
    process { if ($null -ne $InputObject) { $lines.Add([string]$InputObject) } }
    end {
        $output = (Remove-FactoryAnsiSequences -Value ($lines -join [Environment]::NewLine)).Trim()
        if (-not $output) { throw 'Factory project context returned no data.' }
        foreach ($match in [regex]::Matches($output, '(?m)^[ \t]*\{')) {
            $candidate = $output.Substring($match.Index).Trim()
            try { $context = $candidate | ConvertFrom-Json -DateKind String -ErrorAction Stop }
            catch { continue }
            if (-not $context -or
                $null -eq $context.PSObject.Properties['repositoryRoot'] -or
                $null -eq $context.PSObject.Properties['projectKey'] -or
                $null -eq $context.PSObject.Properties['configPath']) { continue }
            $prefix = $output.Substring(0, $match.Index).Trim()
            if ($prefix) {
                $diagnostic = $prefix -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', '?'
                if ($diagnostic.Length -gt 1024) { $diagnostic = $diagnostic.Substring(0, 1024) + ' [truncated]' }
                [Console]::Error.WriteLine("Factory project context discarded prefix: $diagnostic")
            }
            return $context
        }
        throw 'Factory project context returned no valid JSON object.'
    }
}

function Get-FactoryBoundedTextTail {
    param(
        [AllowNull()][string]$Value,
        [int]$MaximumLength = 8192,
        [string]$OmissionMarker = '[... earlier output omitted; full output is in outputPath ...]'
    )

    if ($MaximumLength -lt 128) { throw "MaximumLength must be at least 128 characters." }
    $text = [string]$Value
    if ($text.Length -le $MaximumLength) { return $text }
    $marker = $OmissionMarker + [Environment]::NewLine
    $tailLength = $MaximumLength - $marker.Length
    if ($tailLength -lt 1) { return $text.Substring($text.Length - $MaximumLength) }
    return $marker + $text.Substring($text.Length - $tailLength)
}

function Get-FactoryBoundedAttentionReason {
    param([AllowNull()][string]$Value)

    $text = [string]$Value
    if ($text.Length -le 4096) { return $text }
    $headLength = 768
    $marker = [Environment]::NewLine + '[... middle of reason omitted ...]' + [Environment]::NewLine
    return $text.Substring(0, $headLength) + $marker + $text.Substring($text.Length - (4096 - $headLength - $marker.Length))
}

function Test-FactoryProjectConfigPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    if ([IO.Path]::GetFileName($Path) -ine 'config.json') { return $false }
    $projectDirectory = Split-Path -Parent $Path
    return (Split-Path -Leaf (Split-Path -Parent $projectDirectory)) -ieq 'projects'
}

function Get-FactoryProjectConfigDefaults {
    $path = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.default.json'
    return [IO.File]::ReadAllText($path, $script:FactoryUtf8NoBom) | ConvertFrom-Json -DateKind String
}

function Expand-FactoryProjectConfig {
    param([Parameter(Mandatory = $true)]$Config)

    # Preserve the pre-v9 concurrency setting before filling in newer defaults.
    if ($null -eq $Config.PSObject.Properties['codingConcurrency'] -and
        $null -ne $Config.PSObject.Properties['concurrency']) {
        Set-FactoryProperty -Target $Config -Name 'codingConcurrency' -Value ([int]$Config.concurrency)
    }
    if ($null -eq $Config.PSObject.Properties['metricsReporterNames'] -or $null -eq $Config.metricsReporterNames) {
        Set-FactoryProperty -Target $Config -Name 'metricsReporterNames' -Value @()
    }
    Add-MissingFactoryProperties -Target $Config -Defaults (Get-FactoryProjectConfigDefaults)
    return $Config
}

function Remove-FactoryDefaultConfigValues {
    param($Target, $Defaults, [string]$Prefix = '', [bool]$ProductionEnabled = $false)

    foreach ($property in @($Target.PSObject.Properties)) {
        $path = if ($Prefix) { "$Prefix.$($property.Name)" } else { $property.Name }
        if ($path -eq 'version' -or ($ProductionEnabled -and $path -in @(
            'developmentBranch', 'productionMode', 'allowUnrelatedDevelopCommitsToProduction', 'publication.mode'
        ))) { continue }
        $default = $Defaults.PSObject.Properties[$property.Name]
        if ($null -eq $default) { continue }
        if ($property.Value -is [pscustomobject] -and $default.Value -is [pscustomobject]) {
            Remove-FactoryDefaultConfigValues -Target $property.Value -Defaults $default.Value -Prefix $path -ProductionEnabled $ProductionEnabled
            if (@($property.Value.PSObject.Properties).Count -eq 0) {
                [void]$Target.PSObject.Properties.Remove($property.Name)
            }
        } elseif (($property.Value | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 -Compress) -ceq
                  ($default.Value | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 -Compress)) {
            [void]$Target.PSObject.Properties.Remove($property.Name)
        }
    }
}

function Get-FactoryProjectConfigOverrides {
    param([Parameter(Mandatory = $true)]$Config)

    $compact = $Config | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100 | ConvertFrom-Json -DateKind String
    foreach ($name in @('concurrency', 'pollCron')) { [void]$compact.PSObject.Properties.Remove($name) }
    if ($null -ne $compact.PSObject.Properties['launcher'] -and $null -ne $compact.launcher) {
        foreach ($name in @('configPaths', 'epicGids')) { [void]$compact.launcher.PSObject.Properties.Remove($name) }
    }
    if ($null -eq $compact.PSObject.Properties['metricsReporterNames'] -or $null -eq $compact.metricsReporterNames) {
        Set-FactoryProperty -Target $compact -Name 'metricsReporterNames' -Value @()
    }
    $ownRepo = (([string](Get-FactoryNestedValue -Target $compact -Name 'repo' -Default '') -split '/')[-1] -replace '\.git$', '').ToLowerInvariant()
    if ($ownRepo -and $null -ne $compact.PSObject.Properties['repos'] -and $null -ne $compact.repos) {
        foreach ($profile in @($compact.repos.PSObject.Properties)) {
            if ($profile.Name -ine $ownRepo -or $null -eq $profile.Value -or
                -not [string](Get-FactoryNestedValue -Target $profile.Value -Name 'securityCommand' -Default '')) {
                [void]$compact.repos.PSObject.Properties.Remove($profile.Name)
            }
        }
    }
    $defaults = Get-FactoryProjectConfigDefaults
    Remove-FactoryDefaultConfigValues -Target $compact -Defaults $defaults -ProductionEnabled ([bool](Get-FactoryNestedValue -Target $compact -Name 'productionBranch' -Default ''))
    return $compact
}

function Read-FactoryJson {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$RetryCount = 6,
        [int]$RetryDelayMilliseconds = 25
    )

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $fullPath = [IO.Path]::GetFullPath($Path)
    for ($attempt = 1; $attempt -le $RetryCount; $attempt++) {
        try {
            $value = [IO.File]::ReadAllText($fullPath, $utf8) | ConvertFrom-Json -DateKind String
            if (Test-FactoryProjectConfigPath -Path $fullPath) {
                return Expand-FactoryProjectConfig -Config $value
            }
            return $value
        } catch {
            if ($attempt -ge $RetryCount) {
                $message = "Could not read valid JSON from '$fullPath' after $RetryCount attempt(s): $($_.Exception.Message)"
                $cause = $_.Exception.GetBaseException()
                # Preserve Windows sharing and lock violations without relying on localized error text.
                if ($cause -is [IO.IOException] -and $cause.HResult -in 0x80070020, 0x80070021) {
                    $busy = [System.Management.Automation.RuntimeException]::new($message, $cause)
                    $busy.Data['FactoryJsonBusyPath'] = $fullPath
                    throw $busy
                }
                throw $message
            }
            Start-Sleep -Milliseconds $RetryDelayMilliseconds
        }
    }
}

function Read-FactoryStateJson {
    param([Parameter(Mandatory = $true)][string]$Path, [switch]$WaitIfBusy)

    if (-not $WaitIfBusy) { return Read-FactoryJson -Path $Path }

    # Scheduler startup has no resident loop to retry a skipped read. Keep
    # the normal JSON retries, then back off only for this file's busy signal.
    $fullPath = [IO.Path]::GetFullPath($Path)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $delay = 50
    $options = @{}
    while ($true) {
        try { return Read-FactoryJson -Path $fullPath @options }
        catch {
            if ($_.Exception.Data['FactoryJsonBusyPath'] -cne $fullPath) { throw }
            $remaining = 3000 - [int]$clock.ElapsedMilliseconds
            if ($remaining -le 0) {
                $timeout = [TimeoutException]::new("Factory state file '$fullPath' remained busy for 3 seconds.", $_.Exception)
                $timeout.Data['FactoryJsonBusyPath'] = $fullPath
                throw $timeout
            }
            Start-Sleep -Milliseconds ([Math]::Min($delay, $remaining))
            $delay = [Math]::Min(250, $delay * 2)
            $options.RetryCount = 1
        }
    }
}

function Compact-FactoryLegacyDependencyErrors {
    param([Parameter(Mandatory = $true)]$State, [Parameter(Mandatory = $true)][string]$StatePath)

    foreach ($task in @((Get-FactoryNestedValue $State 'tasks' @()))) {
        $errorText = [string](Get-FactoryNestedValue $task 'error' '')
        if ($errorText.Length -le 8192 -or -not $errorText.StartsWith('Dependency command failed in ', [StringComparison]::Ordinal)) { continue }
        $logPath = ''
        try {
            $logDirectory = Join-Path (Split-Path -Parent $StatePath) 'sessions/dependency-logs'
            New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
            $logPath = Join-Path $logDirectory ("dependency-legacy-$([Guid]::NewGuid().ToString('N')).log")
            [IO.File]::WriteAllText($logPath, $errorText, $script:FactoryUtf8NoBom)
        } catch { continue }
        $head = $errorText.Substring(0, [Math]::Min(512, $errorText.Length))
        $tail = $errorText.Substring($errorText.Length - 4096)
        Set-FactoryProperty $task 'error' "$head`n[... middle omitted; full legacy failure: $logPath ...]`n$tail"
    }
}

function Write-FactoryJsonAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value,
        [string[]]$RemovedTaskIds = @()
    )

    $directory = Split-Path -Parent $Path
    if ($directory) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }

    $fullPath = [IO.Path]::GetFullPath($Path)
    $isState = [IO.Path]::GetFileName($fullPath) -ieq "state.json"
    if ($isState) {
        $ownershipKey = "$([Threading.Thread]::CurrentThread.ManagedThreadId):$fullPath"
        if (-not $global:FactoryStateMutexOwnership.ContainsKey($ownershipKey)) {
            Stop-FactoryStateWrite -Path $fullPath -Reason "The project mutex is not held by this thread."
        }
        Compact-FactoryLegacyDependencyErrors -State $Value -StatePath $fullPath
        $previousLedger = if ([IO.File]::Exists($fullPath)) { Read-FactoryJson -Path $fullPath } else { $null }
        # Events and their sequence numbers are reserved in the same replacement as the change.
        $eventPlan = New-FactoryLedgerEventPlan -StatePath $fullPath -Previous $previousLedger -Current $Value -RemovedTaskIds $RemovedTaskIds
    }
    $temporaryPath = "$fullPath.$([Guid]::NewGuid().ToString('N')).tmp"
    $backupPath = if ($isState) { "$fullPath.previous.bak" } else { "$fullPath.$([Guid]::NewGuid().ToString('N')).bak" }
    $persistedValue = if (Test-FactoryProjectConfigPath -Path $fullPath) {
        Get-FactoryProjectConfigOverrides -Config $Value
    } else { $Value }
    $json = $persistedValue | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 100
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($temporaryPath, $json + [Environment]::NewLine, $utf8)

    try {
        $validated = Read-FactoryJson -Path $temporaryPath
        if ($isState) {
            if ($null -eq $validated -or $null -eq $validated.PSObject.Properties["tasks"]) {
                Stop-FactoryStateWrite -Path $fullPath -Reason "The replacement is not a task ledger."
            }
            if ([IO.File]::Exists($fullPath)) {
                $previous = if ($null -ne $previousLedger) { $previousLedger } else { Read-FactoryJson -Path $fullPath }
                $newIds = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
                foreach ($task in @($validated.tasks)) { [void]$newIds.Add([string]$task.id) }
                $declaredIds = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
                foreach ($id in $RemovedTaskIds) { [void]$declaredIds.Add($id) }
                $missingIds = @($previous.tasks | ForEach-Object {
                    $id = [string]$_.id
                    if (-not $newIds.Contains($id) -and -not $declaredIds.Contains($id)) { $id }
                })
                if ($missingIds.Count -gt 0) {
                    Stop-FactoryStateWrite -Path $fullPath -Reason "Undeclared removal of task IDs: $($missingIds -join ', ')."
                }
            } elseif ([IO.File]::Exists($backupPath)) {
                Stop-FactoryStateWrite -Path $fullPath -Reason "The ledger is missing but a recovery copy exists at '$backupPath'; restore it before initializing."
            }
        }
        $replaced = $false
        # Readers and backup scanners can briefly deny Windows replacement.
        # Allow a few seconds for the handle to close before failing the write.
        $replacementAttempts = 16
        for ($attempt = 1; $attempt -le $replacementAttempts -and -not $replaced; $attempt++) {
            try {
                if ([IO.File]::Exists($fullPath)) {
                    [IO.File]::Replace($temporaryPath, $fullPath, $backupPath, $true)
                } else {
                    [IO.File]::Move($temporaryPath, $fullPath)
                    # The initial version is its own recovery copy. Subsequent
                    # replacements retain exactly the preceding on-disk version.
                    if ($isState) { [IO.File]::Copy($fullPath, $backupPath, $false) }
                }
                $replaced = $true
            } catch [IO.IOException] {
                if ($attempt -ge $replacementAttempts) { throw }
                Start-Sleep -Milliseconds (25 * $attempt)
            } catch [UnauthorizedAccessException] {
                if ($attempt -ge $replacementAttempts) { throw }
                Start-Sleep -Milliseconds (25 * $attempt)
            }
        }
        if (-not $replaced) { throw "Could not atomically replace '$fullPath'." }
        # The ledger commit point: append the reserved events while the project mutex is still held.
        if ($isState) { Write-FactoryLedgerTransitionEvents -Plan $eventPlan }
    } finally {
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -Force
        }
        if (-not $isState -and (Test-Path -LiteralPath $backupPath)) {
            Remove-Item -LiteralPath $backupPath -Force
        }
    }
}

function Stop-FactoryStateWrite {
    param([string]$Path, [string]$Reason)

    $message = "Refused factory state write to '$Path': $Reason"
    $entry = [ordered]@{
        timestamp = Get-FactoryUtcTimestamp; event = "state-write-refused"
        pid = $PID; caller = Get-FactoryMutexCaller; error = $message
    }
    $logPath = Join-Path (Split-Path -Parent $Path) "scheduler.stderr.log"
    try {
        [IO.File]::AppendAllText($logPath, ($entry | ConvertTo-Json -EscapeHandling EscapeHtml -Compress) + [Environment]::NewLine, $script:FactoryUtf8NoBom)
    } catch {
        [Console]::Error.WriteLine("Could not log state-write refusal: $($_.Exception.Message)")
    }
    throw $message
}

function Add-MissingFactoryProperties {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [Parameter(Mandatory = $true)]$Defaults
    )

    foreach ($defaultProperty in $Defaults.PSObject.Properties) {
        $existingProperty = $Target.PSObject.Properties[$defaultProperty.Name]
        if ($null -eq $existingProperty) {
            $copy = ConvertTo-Json -InputObject $defaultProperty.Value -EscapeHandling EscapeHtml -Depth 100 |
                ConvertFrom-Json -DateKind String -NoEnumerate
            if ($copy -is [Array]) {
                # Windows PowerShell 5.1 can attach collection-adapter metadata
                # to a JSON array returned from the pipeline. If that wrapped
                # value is added directly as a note property, ConvertTo-Json
                # later emits { value, Count } instead of the JSON array.
                $copy = @($copy | ForEach-Object { $_ })
            }
            $Target | Add-Member -NotePropertyName $defaultProperty.Name -NotePropertyValue $copy
            continue
        }

        $existingValue = $existingProperty.Value
        $defaultValue = $defaultProperty.Value
        if ($null -eq $existingValue -and $defaultValue -is [Array]) {
            Set-FactoryProperty -Target $Target -Name $defaultProperty.Name -Value @()
            continue
        }
        if (
            $null -ne $existingValue -and
            $null -ne $defaultValue -and
            $existingValue -is [PSCustomObject] -and
            $defaultValue -is [PSCustomObject]
        ) {
            Add-MissingFactoryProperties -Target $existingValue -Defaults $defaultValue
        }
    }
}

function Set-FactoryProperty {
    param(
        [Parameter(Mandatory = $true)]$Target,
        [Parameter(Mandatory = $true)][string]$Name,
        $Value
    )

    if ($null -eq $Target.PSObject.Properties[$Name]) {
        $Target | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    } else {
        $Target.$Name = $Value
    }
}

function Get-FactoryCodingConcurrency {
    param([Parameter(Mandatory = $true)]$Config)

    if ($null -ne $Config.PSObject.Properties["codingConcurrency"]) {
        return [int]$Config.codingConcurrency
    }
    if ($null -ne $Config.PSObject.Properties["concurrency"]) {
        return [int]$Config.concurrency
    }
    return 8
}

function Get-FactoryCodingConcurrencySource {
    param([Parameter(Mandatory = $true)]$Config)

    if ($null -ne $Config.PSObject.Properties["codingConcurrency"]) {
        if ($null -ne $Config.PSObject.Properties["concurrency"]) {
            return "codingConcurrency (deprecated concurrency is present but ignored)"
        }
        return "codingConcurrency"
    }
    if ($null -ne $Config.PSObject.Properties["concurrency"]) {
        return "deprecated concurrency alias"
    }
    return "default"
}

function Get-FactoryLaunchedWorkerCount {
    param([Parameter(Mandatory = $true)]$State)

    # A task state is not proof that a worker exists. In particular, a launcher
    # can be terminated after writing `starting` but before recording a session.
    # Count only recorded, non-terminal sessions so an orphaned launch cannot
    # permanently consume capacity. A validated worker result releases its slot
    # even when the runtime keeps the completed conversation resident.
    return @(
        $State.tasks | Where-Object {
            [string]$_.status -in @("starting", "planning", "awaiting-input", "running", "awaiting-review") -and
            (Test-FactoryTaskHasActiveSession -Task $_)
        }
    ).Count
}

function Test-FactoryTaskHasRecordedSession {
    param([Parameter(Mandatory = $true)]$Task)

    $session = Get-FactoryNestedValue -Target $Task -Name "backgroundSession"
    return $null -ne $session -and [string](Get-FactoryNestedValue -Target $session -Name "id" -Default "")
}

function Test-FactoryTaskHasValidatedResult {
    param([Parameter(Mandatory = $true)]$Task)

    $commit = [string](Get-FactoryNestedValue -Target $Task -Name "commit" -Default "")
    $workerResult = Get-FactoryNestedValue -Target $Task -Name "workerResult"
    return (
        [bool]$commit -and
        $null -ne $workerResult -and
        [string](Get-FactoryNestedValue -Target $workerResult -Name "commit" -Default "") -eq $commit
    )
}

function Test-FactorySecurityCheckCommand {
    param([AllowEmptyString()][string]$Command)

    # The whole row must be one invocation of the native script. A compound
    # command, a prose label, a linter or test that takes the script as an
    # argument, and another project's scanner keep their own result.
    $text = $Command.Trim()
    $value = '(?:"[^"]*"|''[^'']*''|[^\s"'';|&]+)'
    $launcher = '(?:&\s*)?(?:"[^"]*[\\/](?:pwsh|powershell)(?:\.exe)?"|(?:[^\s"'';|&]*[\\/])?(?:pwsh|powershell)(?:\.exe)?)' +
        "(?:\s+-(?:nop[a-z]*|nol[a-z]*|noni[a-z]*|noe[a-z]*|sta|mta|f|file)|\s+-(?:ex[a-z]*|ep|w[a-z]*)\s+$value)*"
    # Entering a directory runs no check. A quoted -Command holds the real row.
    for ($depth = 0; $depth -lt 3; $depth++) {
        $text = $text -replace "(?i)^(?:cd|Set-Location)\s+$value\s*(?:&&|;)\s*", ''
        if ($text -notmatch "(?is)^$launcher\s+-c(?:ommand)?\s+(?:`"(?<inner>(?:\\`"|[^`"])*)`"|'(?<inner>[^']*)')$") { break }
        $text = $Matches['inner'].Replace('\"', '"').Trim()
    }
    $root = '(?:[a-z]:[\\/]|[\\/]|~[\\/]|(?:\.\.[\\/])+|\$\{?[\w:]+\}?[\\/]|%\w+%[\\/])'
    $tail = 'scripts[\\/]security-check\.ps1'
    # An unquoted path may contain spaces, but not another script or option.
    $spaced = "[a-z]:[\\/](?:(?!\s-|\s\.{1,2}[\\/]|\.(?:ps1|psm1|cmd|bat|exe|sh|php|phar|js|py)\s)[^`"';|&:<>\r\n])*?(?<=[\\/])$tail"
    $path = "(?:`"(?<path>(?:$root(?:[^`"]*[\\/])?|\.[\\/])?$tail)`"|'(?<path>(?:$root(?:[^']*[\\/])?|\.[\\/])?$tail)'|" +
        "(?<path>(?:$root(?:[^\s`"';|&]*[\\/])?|\.[\\/])?$tail|$spaced)|[`"']?(?:\.[\\/])?security-check\.ps1[`"']?|\`$?\{?securityScript\}?)"
    $arguments = '(?<arguments>(?:\s+(?:"[^"]*"|''[^'']*''|\([^()]*\)|[^\s"'';|&()<>]+))*)(?:\s+2>&1)?'
    if ($text -notmatch "(?is)^(?:$launcher(?:\s+-c(?:ommand)?)?\s+)?(?:&\s*|\.\s+)?$path$arguments$") { return $false }
    $script = [string]$Matches['path']
    $given = [string]$Matches['arguments']
    if ($script -notmatch "(?i)^$root") { return $true }
    # A path outside the checkout is Factory's own script, or carries the
    # parameters that only Factory's script requires.
    return $script.Replace('\', '/') -eq (Join-Path $PSScriptRoot 'security-check.ps1').Replace('\', '/') -or
        $given -match '(?i)(?:^|\s)-(?:Repository|TaskId)\b'
}

function Test-FactorySecurityCheckMention {
    param($Row)

    # Wider than the claim rule on purpose. A wrapped, piped or quoted run of
    # the native script proves nothing by its exit code, so any row that names
    # the script earns no pass. This can only cost a pass, never hide a failure.
    # Only a plain folder name other than scripts, such as tests/, shows that a
    # row means the repository's own file of that name. A shell joins quoted
    # pieces (scr""ipts) and Windows drops a trailing dot (scripts.), so compare
    # the folder as they resolve it. A backslash before a quote is a separator
    # (C:\p\"scripts") or an escape (scr\"\"ipts), so no reading may name scripts.
    # An 8.3 short name (SECURI~1.PS1) hides the script, so it earns no pass.
    foreach ($field in 'command', 'name') {
        $text = [string](Get-FactoryNestedValue $Row $field)
        if ($text -match '\bsecurityScript\b') { return $true }
        foreach ($quote in '["''`]', '\\"|["''`]', '\\?["''`]') {
            $joined = $text -replace $quote, ''
            if ($joined -match 'securi~\d') { return $true }
            foreach ($match in [regex]::Matches($joined, '(?i)(?:(?<parent>[^\\/\s=&(,;|]+)[\\/]+)?security-check\.ps1')) {
                $parent = $match.Groups['parent'].Value.TrimEnd('.')
                if ($parent -notmatch '^\w[\w.-]*$' -or $parent -eq 'scripts') { return $true }
            }
        }
    }
    return $false
}

function Test-FactorySecurityFailureOpen {
    param($Record, [string]$Scope = '')

    # A clean scan that followed a failure clears it only for the commit it is
    # bound to. A scan of the base or of a commit before a sync proves nothing.
    return [string](Get-FactoryNestedValue $Record 'status') -ceq 'failed' -or
        [bool](Get-FactoryNestedValue $Record 'unresolvedFailure' $false) -or
        ([bool](Get-FactoryNestedValue $Record 'clearedFailure' $false) -and $Scope -notin @('current', 'pending'))
}

function Get-FactorySecurityOutcome {
    param($Task, [string]$Commit = '')

    # Only Factory writes task.security. Its status counts as evidence for the
    # delivered result when both the checked commit and the attempt match.
    # -Commit names a candidate that is not recorded as the task commit yet.
    $record = Get-FactoryNestedValue $Task 'security'
    $status = [string](Get-FactoryNestedValue $record 'status')
    if ($status -cnotin @('passed','failed','skipped')) { $status = 'not-recorded' }
    $summary = [string](Get-FactoryNestedValue $record 'summary')
    $checkedCommit = [string](Get-FactoryNestedValue $record 'commit')
    $attempt = Get-FactoryNestedValue $record 'attempt'
    $reason = [string](Get-FactoryNestedValue $record 'reason')
    if (-not $reason -and $status -eq 'skipped') {
        $reason = switch ($summary) {
            'not configured for this repo' { 'not-configured' }
            'command not present yet' { 'command-not-present' }
        }
    }
    $taskCommit = if ($Commit) { $Commit } else { [string](Get-FactoryNestedValue $Task 'commit') }
    $scope = if ($status -eq 'not-recorded') { 'missing' }
        elseif (-not $checkedCommit -or $null -eq $attempt) { 'unbound' }
        elseif ([int]$attempt -ne [int](Get-FactoryNestedValue $Task 'attempts' 0)) { 'stale' }
        elseif ($checkedCommit -ceq $taskCommit) { 'current' }
        elseif (-not $taskCommit -or (-not $Commit -and (Get-FactoryNestedValue $Task 'reworkRequestedAt') -and
            [string](Get-FactoryNestedValue $Task 'status') -ne 'queued')) { 'pending' }
        else { 'stale' }
    return [pscustomobject][ordered]@{
        status = $status; reason = [string]$reason; summary = $summary; scope = $scope; commit = $checkedCommit; attempt = $attempt
        unresolvedFailure = Test-FactorySecurityFailureOpen $record $scope
    }
}

function Format-FactorySecurityOutcome {
    param([Parameter(Mandatory = $true)]$Outcome)

    if ($Outcome.scope -eq 'missing') { return 'not recorded (no Factory security check for this task)' }
    $target = if ($Outcome.commit) { "commit $($Outcome.commit.Substring(0, [Math]::Min(8, $Outcome.commit.Length))), attempt $($Outcome.attempt)" }
    $open = if ($Outcome.unresolvedFailure -and $Outcome.status -ne 'failed') { '; an earlier failed scan is not cleared' }
    switch ($Outcome.scope) {
        'current' { return "$($Outcome.status) - $($Outcome.summary) ($target)" }
        'pending' { return "$($Outcome.status) - $($Outcome.summary) ($target; worker result not accepted yet)" }
        'stale' { return "stale - the '$($Outcome.status)' result for $target does not cover the current commit and attempt$open" }
        default {
            return "$($Outcome.status) - $($Outcome.summary) (unbound record: not tied to an exact commit and attempt$open)"
        }
    }
}

function Get-FactorySecurityFailureText {
    param([Parameter(Mandatory = $true)]$Outcome)

    # A clean scan bound to another commit, such as the one before an amend or a
    # sync, asks for a new scan, not for another fix.
    if ($Outcome.status -ne 'failed' -and $Outcome.scope -eq 'stale') {
        return 'an earlier failed Factory security check was cleared only for another commit or attempt; the current commit needs a new scan in the clean worktree'
    }
    return 'the last Factory security check failed; commit the fix and run it again in the clean worktree'
}

function Get-FactoryCheckEvidence {
    param($Task, [object[]]$Tests = @(), [string]$Commit = '')

    # A worker's row for the native script is a claim. Count the recorded
    # Factory outcome in its place, so exit zero from a skip is never a pass.
    # A failed row always stays a failed check, whatever Factory recorded:
    # recognizing a claim can take away a pass but never hide a failure.
    # Reconciliation accepts any status text, so an unknown or empty one fails.
    $rows = @($Tests | Where-Object { $null -ne $_ })
    $isFailed = { param($Row) [string](Get-FactoryNestedValue $Row 'status') -notin @('passed', 'skipped') }
    $claims = @($rows | Where-Object { Test-FactorySecurityCheckCommand ([string](Get-FactoryNestedValue $_ 'command')) })
    $checks = @($rows | Where-Object {
        (& $isFailed $_) -or
        -not (Test-FactorySecurityCheckCommand ([string](Get-FactoryNestedValue $_ 'command')))
    })
    $security = Get-FactorySecurityOutcome $Task -Commit $Commit
    $workerPassed = @($checks | Where-Object {
        [string](Get-FactoryNestedValue $_ 'status') -eq 'passed' -and -not (Test-FactorySecurityCheckMention $_)
    }).Count
    return [pscustomobject]@{
        security = $security
        checks = $checks
        securityClaims = $claims
        # A failure stays in force until a newer scan of the delivered commit
        # replaces the record. A later commit or attempt makes it stale, not fixed.
        securityFailed = $security.unresolvedFailure
        failed = @($checks | Where-Object { & $isFailed $_ }).Count
        workerPassed = $workerPassed
        passed = $workerPassed + [int]($security.scope -eq 'current' -and $security.status -eq 'passed')
    }
}

function Test-FactoryTaskHasCurrentWorkerResult {
    param([Parameter(Mandatory = $true)]$Task)

    # Rework retains the validated Git result from the previous delivery.
    # Reconciliation clears reworkRequestedAt when it accepts the new one.
    if (Get-FactoryNestedValue $Task 'reworkRequestedAt') { return $false }
    return Test-FactoryTaskHasValidatedResult $Task
}

function Test-FactoryWorkerReplyCanContinue {
    param($Reply, $Task)

    if ([int](Get-FactoryNestedValue -Target $Reply -Name "version" -Default 0) -ne 2 -or
        [string](Get-FactoryNestedValue -Target $Reply -Name "origin") -ne "operator" -or
        -not [string](Get-FactoryNestedValue -Target $Reply -Name "messageId") -or
        [int](Get-FactoryNestedValue -Target $Reply -Name "attempt" -Default -1) -ne
            [int](Get-FactoryNestedValue -Target $Task -Name "attempts" -Default 1)) { return $false }
    $consumed = Get-FactoryNestedValue -Target $Task -Name "inSessionReply"
    if ([string](Get-FactoryNestedValue -Target $consumed -Name "messageId") -eq [string]$Reply.messageId) { return $false }
    $runtime = [string](Get-FactoryNestedValue -Target $Task.backgroundSession -Name "runtime" -Default "claude")
    $source = [string](Get-FactoryNestedValue -Target $Reply -Name "source")
    $inputSource = [string](Get-FactoryNestedValue -Target $Reply -Name "inputSource")
    switch ([string](Get-FactoryNestedValue -Target $Reply -Name "authorization")) {
        "runtime-user-source" { return $runtime -eq "claude" -and $source -eq "UserPromptSubmit" -and $inputSource -ceq "user" }
        "explicit-worker-command" {
            return $runtime -eq "claude" -and $source -eq "UserPromptExpansion" -and $inputSource -in @("", "user") -and
                [string](Get-FactoryNestedValue -Target $Reply -Name "commandName") -in @("factory", "factory:factory")
        }
        "factory-codex-resume" { return $runtime -eq "codex" -and $source -eq "codex-resume" }
        default { return $false }
    }
}

function Get-FactoryReplyAfterWait {
    param($Task, $Directory, [DateTime]$WaitingTime)

    $replyPath = Join-Path $Directory 'latest-reply.json'
    if (-not (Test-Path -LiteralPath $replyPath -PathType Leaf)) { return }
    $reply = Read-FactoryJson $replyPath
    $session = $Task.backgroundSession
    if ($reply.kind -ne 'reply' -or $reply.sessionId -cne $session.sessionId -or $reply.taskId -cne $Task.id -or
        -not (Test-FactoryWorkerReplyCanContinue $reply $Task)) { return }
    $replyTime = ConvertFrom-FactoryRoundtripTimestamp $reply.capturedAt
    $started = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $session 'startedAt')
    if (-not $replyTime.success -or -not $started.success -or
        $replyTime.value -le $started.value -or $replyTime.value -le $WaitingTime) { return }
    foreach ($name in @('reworkRequestedAt', 'planRecordedAt', 'markerErrorRecordedAt', 'resultRecordedAt')) {
        $boundary = Get-FactoryNestedValue $Task $name
        if (-not $boundary) { continue }
        $parsed = ConvertFrom-FactoryRoundtripTimestamp $boundary
        if (-not $parsed.success -or $replyTime.value -le $parsed.value) { return }
    }
    return $reply
}

function Test-FactoryToolInterruptionWait {
    param($Task)

    if ((Get-FactoryNestedValue $Task 'status') -ne 'awaiting-input') { return $false }
    $wait = Get-FactoryNestedValue $Task 'inSessionWaiting'
    $session = Get-FactoryNestedValue $Task 'backgroundSession'
    return (Get-FactoryNestedValue $wait 'kind') -eq 'tool-interruption' -and (Get-FactoryNestedValue $wait 'sessionId') -and
        (Get-FactoryNestedValue $session 'runtime' 'claude') -eq 'claude' -and
        $wait.sessionId -ceq (Get-FactoryNestedValue $session 'sessionId')
}

function Get-FactoryAnswerBlocker {
    # Status previews the same checks that answer-task repeats under the project mutex.
    param($Task, [switch]$LocalCli, [switch]$SameQueuedAnswer)

    $status = [string](Get-FactoryNestedValue $Task 'status')
    $question = Get-FactoryNestedValue $Task 'asanaQuestion'
    $waiting = $status -in @('blocked', 'held', 'awaiting-input')
    if ($LocalCli) {
        if ($null -ne $question -or (-not $waiting -and -not $SameQueuedAnswer)) {
            return "Task '$($Task.id)' is not waiting for a local answer."
        }
        if (Test-FactoryToolInterruptionWait $Task) {
            return "Continue the interrupted session with factory chat $($Task.id)."
        }
    }

    $commit = [string](Get-FactoryNestedValue $Task 'commit')
    $result = Get-FactoryNestedValue $Task 'workerResult'
    $isActiveRework = (Get-FactoryNestedValue $Task 'reworkRequestedAt') -and
        $status -in @('queued', 'starting', 'planning', 'running', 'awaiting-input', 'blocked', 'failed', 'held')
    # A blocked result has no validated deliverable. Allow replay while the answer is queued.
    $resumableBlockedResult = -not $commit -and (Get-FactoryNestedValue $result 'status') -eq 'blocked' -and
        ($waiting -or ($status -eq 'queued' -and $null -eq $question))
    if (($commit -or $null -ne $result) -and -not $isActiveRework -and -not $resumableBlockedResult) {
        return "Task '$($Task.id)' already has a validated result or commit."
    }
    $worktree = [string](Get-FactoryNestedValue $Task 'worktree')
    if (-not $worktree -or -not (Test-Path -LiteralPath $worktree -PathType Container)) {
        return "Task '$($Task.id)' has no usable retained worktree."
    }
    return ''
}

function Resume-FactoryTaskFromInSessionReply {
    # Caller owns the project state mutex. Only a detector-created wait can
    # end on runtime evidence alone. A working row is never operator input.
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)]$Task,
        $SessionRow = $null,
        [switch]$LookupSession
    )

    $fromStatus = [string]$Task.status
    if ($fromStatus -notin @("awaiting-input", "blocked") -or
        (Test-FactoryTaskHasCurrentWorkerResult -Task $Task) -or
        [string](Get-FactoryNestedValue -Target $Task -Name "pendingInstructions") -or
        $null -ne (Get-FactoryNestedValue -Target $Task -Name "asanaQuestion")) { return $false }
    $session = Get-FactoryNestedValue -Target $Task -Name "backgroundSession"
    $sessionId = [string](Get-FactoryNestedValue -Target $session -Name "sessionId")
    if (-not $sessionId -or (-not $LookupSession -and $null -eq $SessionRow)) { return $false }
    $directory = Join-Path ([string]$Context.eventsPath) (ConvertTo-FactoryTaskArtifactName -TaskId ([string]$Task.id))

    $waiting = Get-FactoryNestedValue -Target $Task -Name "inSessionWaiting"
    if ($null -eq $waiting) {
        # Older tasks predate inSessionWaiting; require a matching captured marker.
        $file = if ($fromStatus -eq "blocked") { "latest-result.json" } else { "latest.json" }
        $path = Join-Path $directory $file
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $candidate = Read-FactoryJson -Path $path
            $kind = [string](Get-FactoryNestedValue -Target $candidate -Name "kind")
            if (($fromStatus -eq "awaiting-input" -and $kind -in @("plan", "invalid-marker")) -or
                ($fromStatus -eq "blocked" -and $kind -eq "result" -and [string]$candidate.payload.status -eq "blocked")) {
                $waiting = $candidate
            }
        }
    }
    $reason = Get-FactoryNestedValue $Task 'holdReason'
    $timeout = $reason -like 'Worker session remained blocked for at least *'
    $recovery = Get-FactoryNestedValue $Task 'permissionPromptRecovery'
    $exhausted = (Get-FactoryNestedValue $recovery 'state') -eq 'exhausted' -and
        (Get-FactoryNestedValue $recovery 'sessionId') -ceq $session.id
    if ($null -eq $waiting -and $fromStatus -eq 'blocked') {
        if ($timeout) {
            $waiting = [pscustomobject]@{ sessionId = $sessionId; capturedAt = Get-FactoryNestedValue $Task 'updatedAt'; kind = 'blocked-timeout' }
        } elseif ($exhausted) {
            $waiting = [pscustomobject]@{ sessionId = $sessionId; capturedAt = Get-FactoryNestedValue $recovery 'detectedAt'; kind = 'permission-prompt' }
        }
    }
    if ($null -eq $waiting -or [string]$waiting.sessionId -cne $sessionId) { return $false }
    $waitingKind = [string](Get-FactoryNestedValue -Target $waiting -Name "kind")
    $waitingTime = ConvertFrom-FactoryRoundtripTimestamp -Value $waiting.capturedAt
    if (-not $waitingTime.success) { return $false }
    $runtimeWait = $fromStatus -eq 'blocked' -and (Get-FactoryNestedValue $session 'runtime' 'claude') -eq 'claude' -and
        (($waitingKind -eq 'blocked-timeout' -and $timeout) -or ($waitingKind -eq 'permission-prompt' -and $exhausted))
    $toolWait = Test-FactoryToolInterruptionWait $Task
    if ($runtimeWait -or $toolWait) {
        # Older detector records have the conversation UUID and timestamp,
        # but no attempt number. The wait must belong to this launch.
        $attempt = Get-FactoryNestedValue $Task 'attempts' 1
        $started = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $session 'startedAt')
        if (-not $started.success -or $waitingTime.value -lt $started.value -or
            (Get-FactoryNestedValue $waiting 'attempt' $attempt) -ne $attempt -or
            (Get-FactoryNestedValue $waiting 'backgroundId' $session.id) -cne $session.id -or
            ($reason -and (Get-FactoryNestedValue $Task 'error' $reason) -cne $reason) -or
            (Get-FactoryNestedValue $Task 'approval') -or
            (Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'integration') 'status') -eq 'published' -or
            (Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'workerResult') 'status') -in @('blocked', 'failed')) { return $false }
        $rework = Get-FactoryNestedValue $Task 'reworkRequestedAt'
        if ($rework) {
            $requested = ConvertFrom-FactoryRoundtripTimestamp $rework
            if (-not $requested.success -or $started.value -lt $requested.value) { return $false }
        }
    } elseif ((Test-FactoryTaskHasValidatedResult $Task) -or
        ($fromStatus -eq "awaiting-input" -and $waitingKind -notin @("plan", "invalid-marker", "message")) -or
        ($fromStatus -eq "blocked" -and $waitingKind -notin @("result", "blocked-timeout"))) { return $false }

    $reply = Get-FactoryReplyAfterWait $Task $directory $waitingTime.value
    # Agent View can still say working after rejection. Only a verified
    # reply can end a tool interruption, including on a delivered rework.
    if (-not $reply -and -not $runtimeWait) { return $false }
    $cutoff = if ($reply) { ConvertTo-FactoryUtcDateTime $reply.capturedAt } else { $waitingTime.value }
    # A later Stop supersedes the wait or reply.
    $latestPath = Join-Path $directory "latest.json"
    if (Test-Path -LiteralPath $latestPath -PathType Leaf) {
        $latest = Read-FactoryJson -Path $latestPath
        $latestTime = ConvertFrom-FactoryRoundtripTimestamp -Value $latest.capturedAt
        if ([string]$latest.sessionId -eq $sessionId -and $latestTime.success -and $latestTime.value -gt $cutoff) { return $false }
    }
    if ($LookupSession) {
        $policyPath = Get-FactoryNestedValue $Context 'configPath'
        if ($policyPath -and -not (Test-FactoryProviderAllowed (Read-FactoryJson $policyPath) (Get-FactoryNestedValue $session 'runtime' 'claude'))) {
            return $false
        }
        if ([string](Get-FactoryNestedValue -Target $session -Name "runtime") -eq "codex") {
            if ($null -eq (Get-Command Get-FactoryCodexSessionSnapshot -ErrorAction SilentlyContinue)) { . (Join-Path $PSScriptRoot "codex-runtime.ps1") }
            $SessionRow = Get-FactoryCodexSessionSnapshot -Session $session
        } elseif ((Get-FactoryNestedValue $session 'runtime') -eq 'google') {
            $SessionRow = Get-FactoryGoogleSessionSnapshot $session
        } else {
            $claudeCommand = if ($env:CLAUDE_FACTORY_CLAUDE_COMMAND) { $env:CLAUDE_FACTORY_CLAUDE_COMMAND } else { "claude" }
            try {
                $SessionRow = @(Get-FactoryClaudeAgentRows -ClaudeCommand $claudeCommand | Where-Object {
                    [string](Get-FactoryNestedValue -Target $_ -Name "id") -eq [string]$session.id -or
                    [string](Get-FactoryNestedValue -Target $_ -Name "sessionId") -eq $sessionId
                } | Select-Object -First 1) | Select-Object -First 1
            } catch { return $false }
        }
    }
    if ($null -eq $SessionRow) { return $false }
    $rowId = [string](Get-FactoryNestedValue -Target $SessionRow -Name "id")
    $rowSessionId = [string](Get-FactoryNestedValue -Target $SessionRow -Name "sessionId")
    if (($rowId -ne [string]$session.id -and $rowSessionId -ne $sessionId) -or
        ($rowSessionId -and $rowSessionId -ne $sessionId)) { return $false }
    if ($runtimeWait -or $toolWait) {
        $rowState = Get-FactoryNestedValue $SessionRow 'state' (Get-FactoryNestedValue $SessionRow 'status')
        $cwd = Get-FactoryNestedValue $SessionRow 'cwd'
        $worktree = Get-FactoryNestedValue $Task 'worktree'
        # A verified answer can precede Agent View catching up on a timeout.
        # A permission prompt must actually clear before retiring its recovery.
        $answeredWait = $reply -and ($waitingKind -eq 'blocked-timeout' -or $toolWait) -and $rowState -eq 'blocked'
        if (-not $rowId -or $rowId -cne $session.id -or $rowSessionId -cne $sessionId -or
            ($cwd -and (-not $worktree -or -not (Test-FactorySamePath $cwd $worktree))) -or
            ($rowState -ne 'working' -and -not $answeredWait) -or
            (Get-FactoryNestedValue $SessionRow 'status') -in @('stopped','failed','done')) { return $false }
        Set-FactoryProperty $session 'state' $rowState
        if ($rowState -eq 'working') {
            foreach ($name in @('blockedAt','blockedReason','blockedOnPermission')) { Set-FactoryProperty $session $name $null }
        }
        # A delayed blocked row can predate the verified continuation. Keep the
        # reply time as activity so that poll cannot immediately time out sync.
        if ($reply) {
            $activity = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $session 'lastActivityAt')
            if (-not $activity.success -or $cutoff -gt $activity.value) {
                Set-FactoryProperty $session 'lastActivityAt' (ConvertTo-FactoryRoundtripTimestamp $cutoff)
            }
        }
        Set-FactoryProperty $Task 'inSessionWaiting' $null
        if ($waitingKind -eq 'permission-prompt') { Set-FactoryProperty $Task 'permissionPromptRecovery' $null }
    }
    Set-FactoryProperty -Target $Task -Name "status" -Value "running"
    if ($reply) {
        Set-FactoryProperty -Target $Task -Name "inSessionReply" -Value ([pscustomobject]@{
            sessionId = $sessionId; capturedAt = ConvertTo-FactoryRoundtripTimestamp -Value $reply.capturedAt; fromStatus = $fromStatus
            messageId = $reply.messageId; attempt = $reply.attempt; origin = $reply.origin; authorization = $reply.authorization
        })
    }
    Set-FactoryProperty -Target $Task -Name "error" -Value $null
    Set-FactoryProperty -Target $Task -Name "holdReason" -Value $null
    if ([string](Get-FactoryNestedValue -Target $session -Name "state") -eq "blocked") {
        Set-FactoryProperty -Target $session -Name "blockedAt" -Value (ConvertTo-FactoryRoundtripTimestamp -Value $reply.capturedAt)
    }
    if ([string](Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $Task -Name "workerResult") -Name "status") -eq "blocked") {
        Set-FactoryProperty -Target $Task -Name "workerResult" -Value $null
    }
    Set-FactoryProperty -Target $Task -Name "updatedAt" -Value (Get-FactoryUtcTimestamp)
    return $true
}

function Test-FactoryTaskHasActiveSession {
    param([Parameter(Mandatory = $true)]$Task)

    if (Test-FactoryTaskHasCurrentWorkerResult -Task $Task) { return $false }
    if (-not (Test-FactoryTaskHasRecordedSession -Task $Task)) { return $false }
    $session = Get-FactoryNestedValue -Target $Task -Name "backgroundSession"
    $sessionState = [string](Get-FactoryNestedValue -Target $session -Name "state" -Default (
        Get-FactoryNestedValue -Target $session -Name "status" -Default ""
    ))
    # Claude may retain an idle "blocked" Agent View row after Factory has
    # captured the blocked result for a ROCK question. That turn has finished;
    # a later, genuinely working turn must still count as active.
    $question = Get-FactoryNestedValue -Target $Task -Name 'asanaQuestion'
    $resultAt = [string](Get-FactoryNestedValue -Target $Task -Name 'resultRecordedAt' -Default '')
    $startedAt = [string](Get-FactoryNestedValue -Target $session -Name 'startedAt' -Default '')
    if ($sessionState -eq 'blocked' -and [string]$Task.status -eq 'blocked' -and
        [string](Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $Task -Name 'workerResult') -Name 'status') -eq 'blocked' -and
        [string](Get-FactoryNestedValue -Target $question -Name 'channel') -eq 'rock' -and
        [int](Get-FactoryNestedValue -Target $question -Name 'attempt' -Default -1) -eq [int]$Task.attempts -and
        $resultAt -and $startedAt) {
        try {
            if ((ConvertTo-FactoryUtcDateTime -Value $resultAt) -ge (ConvertTo-FactoryUtcDateTime -Value $startedAt)) { return $false }
        } catch { }
    }
    return $sessionState -notin @("done", "stopped", "failed")
}

function Test-FactoryTaskHasCurrentApprovedReview {
    param([Parameter(Mandatory = $true)]$Task)

    $commit = [string](Get-FactoryNestedValue -Target $Task -Name "commit" -Default "")
    $review = Get-FactoryNestedValue -Target $Task -Name "review"
    $approval = Get-FactoryNestedValue -Target $Task -Name "approval"
    if (-not $commit -or $null -eq $review -or $null -ne $approval) { return $false }
    return (
        [string](Get-FactoryNestedValue -Target $review -Name "commit" -Default "") -eq $commit -and
        [string](Get-FactoryNestedValue -Target $review -Name "verdict" -Default "") -eq "approved"
    )
}

function Get-FactoryHumanCallReason {
    param($Review)

    $humanCall = Get-FactoryNestedValue -Target $Review -Name "humanCall"
    $required = Get-FactoryNestedValue -Target $humanCall -Name "required"
    $reason = ([string](Get-FactoryNestedValue -Target $humanCall -Name "reason" -Default "")).Trim()
    if ($required -is [bool] -and -not $required -and -not $reason) { return "" }
    if ($reason) { return $reason }
    return "This review has no explicit My Call classification; the operator must decide before publication."
}

# resources/my-call-policy.json is the single source of the high-risk list.
# The reviewer prompt, validation, docs checks and tests all read it.
function Get-FactoryMyCallPolicy {
    $path = Join-Path (Split-Path -Parent $PSScriptRoot) 'resources/my-call-policy.json'
    return [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json -DateKind String
}

function Get-FactoryHumanCallField {
    param($HumanCall, [string]$Name, $Default)
    # Read the raw JSON value; Get-FactoryNestedValue would unroll arrays.
    $property = if ($null -ne $HumanCall) { $HumanCall.PSObject.Properties[$Name] } else { $null }
    if ($null -eq $property -or $null -eq $property.Value) { return ,$Default }
    return ,$property.Value
}

function Get-FactoryHumanCallText {
    param($HumanCall, [string]$Name, [int]$MaximumLength = 2000)
    $value = Get-FactoryHumanCallField $HumanCall $Name ''
    if ($value -isnot [string]) { throw "humanCall.$Name must be a string." }
    $value = $value.Trim()
    if ($value.Length -gt $MaximumLength) { throw "humanCall.$Name exceeds $MaximumLength characters." }
    return $value
}

function Get-FactoryHumanCallList {
    param($HumanCall, [string]$Name)
    $value = Get-FactoryHumanCallField $HumanCall $Name @()
    if ($value -isnot [array] -or @($value | Where-Object { $_ -isnot [string] }).Count -or @($value).Count -gt 20) {
        throw "humanCall.$Name must be an array of at most 20 strings."
    }
    return @($value | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

# Validates a new approved-review classification. Existing review records keep
# their legacy {required, reason} shape and are read by Get-FactoryHumanCallReason.
function ConvertTo-FactoryHumanCall {
    param($HumanCall)
    $required = Get-FactoryNestedValue -Target $HumanCall -Name 'required'
    if ($required -isnot [bool]) { throw 'Approved review must explicitly set humanCall.required to true or false.' }
    $reason = Get-FactoryHumanCallText $HumanCall 'reason'
    $plan = Get-FactoryHumanCallText $HumanCall 'plan'
    $rollback = Get-FactoryHumanCallText $HumanCall 'rollback'
    $risks = @(Get-FactoryHumanCallList $HumanCall 'risks')
    $categories = @(Get-FactoryHumanCallList $HumanCall 'categories' | Select-Object -Unique)
    if ($required) {
        if (-not $reason) { throw 'My Call review requires a non-empty humanCall.reason.' }
        $known = @((Get-FactoryMyCallPolicy).categories | ForEach-Object { [string]$_.id })
        if (-not $categories.Count) { throw 'My Call review requires humanCall.categories from resources/my-call-policy.json.' }
        foreach ($category in $categories) {
            if ($known -cnotcontains $category) { throw "Unknown My Call category '$category'." }
        }
        if (-not $plan) { throw 'My Call review requires a non-empty humanCall.plan.' }
        if (-not $risks.Count) { throw 'My Call review requires at least one humanCall.risks entry.' }
        if (-not $rollback) { throw 'My Call review requires a non-empty humanCall.rollback.' }
    } elseif ($reason) {
        throw 'An approved review with humanCall.required=false must leave humanCall.reason empty.'
    } elseif ($categories.Count -or $plan -or $risks.Count -or $rollback) {
        throw 'An approved review with humanCall.required=false must leave humanCall categories, plan, risks and rollback empty.'
    }
    # A low-risk answer counts as evaluated against the current list only when
    # it explicitly returned the categories array. Legacy-shaped answers stay
    # legacy-shaped and never qualify for auto-GO.
    if (-not $required -and (Get-FactoryHumanCallField $HumanCall 'categories' $null) -isnot [array]) {
        return [pscustomobject][ordered]@{ required = $false; reason = '' }
    }
    return [pscustomobject][ordered]@{
        required = $required; reason = $reason; categories = @($categories)
        plan = $plan; risks = @($risks); rollback = $rollback
        policyVersion = [int](Get-FactoryMyCallPolicy).version
    }
}

function Test-FactoryPluginManifestText {
    param([string]$Text)
    try { return [string]($Text | ConvertFrom-Json -DateKind String).name -ceq 'ai-factory-plugin' } catch { return $false }
}

# Decide from the project identity, never from the reviewed worker tree: the
# running plugin root, the main checkout and the review base commit. A worker
# commit can rename files only in its own tree. An unreadable base fails closed.
function Test-FactoryPluginRepository {
    param([Parameter(Mandatory = $true)][string]$RepositoryRoot, [string]$BaseCommit = '')
    $root = [IO.Path]::GetFullPath($RepositoryRoot).TrimEnd('\', '/')
    $pluginRoot = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot)).TrimEnd('\', '/')
    if ($root.Equals($pluginRoot, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    $manifest = Join-Path $root 'MANIFEST.json'
    if ((Test-Path -LiteralPath $manifest -PathType Leaf) -and
        (Test-FactoryPluginManifestText ([IO.File]::ReadAllText($manifest)))) { return $true }
    if (-not $BaseCommit) { return $false }
    if ($BaseCommit -cnotmatch '^[0-9a-f]{40}$') { return $true }
    # No '^{commit}' peel: a git.cmd shim on PATH would pass it through cmd.exe,
    # which drops the caret and turns a known base into an unknown one.
    # A git timeout or launch failure must not break status or attention for
    # the project: fail closed and treat it as the plugin.
    try {
        $exists = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $root, 'cat-file', '-t', $BaseCommit) -TimeoutSeconds 30
        if ($exists.exitCode -ne 0 -or ([string]$exists.stdout).Trim() -cne 'commit') { return $true }
        $show = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $root, 'show', "$($BaseCommit):MANIFEST.json") -TimeoutSeconds 30
        return $show.exitCode -eq 0 -and (Test-FactoryPluginManifestText ([string]$show.stdout))
    } catch { return $true }
}

# Auto-GO is opt-in per owning project. Only a literal JSON true enables it.
function Test-FactoryAutoGoEnabled {
    param($Config)
    $value = Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $Config -Name 'orchestrator') -Name 'autoGoApprovedReviews' -Default $false
    return $value -is [bool] -and $value
}

# The single auto-GO gate for the attention edge, factory go --auto-go and the
# Google consumer. Legacy or unevaluated classifications wait for a human.
function Test-FactoryAutoGoEligible {
    param($Config, $Task, [string]$RepositoryRoot = '')
    if (-not (Test-FactoryAutoGoEnabled $Config)) { return $false }
    $commit = [string](Get-FactoryNestedValue -Target $Task -Name 'commit' -Default '')
    $review = Get-FactoryNestedValue -Target $Task -Name 'review'
    if ($commit -cnotmatch '^[0-9a-f]{40}$' -or
        [string](Get-FactoryNestedValue -Target $review -Name 'verdict' -Default '') -cne 'approved' -or
        [string](Get-FactoryNestedValue -Target $review -Name 'commit' -Default '') -cne $commit -or
        [string](Get-FactoryNestedValue -Target $review -Name 'mode' -Default 'ai') -ne 'ai' -or
        (Get-FactoryHumanCallReason -Review $review)) { return $false }
    $humanCall = Get-FactoryNestedValue -Target $review -Name 'humanCall'
    $required = Get-FactoryNestedValue -Target $humanCall -Name 'required'
    $version = Get-FactoryHumanCallField $humanCall 'policyVersion' $null
    $categories = Get-FactoryHumanCallField $humanCall 'categories' $null
    if ($required -isnot [bool] -or $required -or $version -isnot [ValueType] -or $version -is [bool] -or
        [long]$version -ne [long](Get-FactoryMyCallPolicy).version -or $categories -isnot [array] -or @($categories).Count) { return $false }
    $base = [string](Get-FactoryNestedValue -Target $review -Name 'baseCommit' -Default '')
    $root = if ($RepositoryRoot) { $RepositoryRoot } else { [string](Get-FactoryNestedValue -Target $Task -Name 'worktree' -Default '') }
    if ($base -cnotmatch '^[0-9a-f]{40}$' -or -not $root -or -not (Test-Path -LiteralPath $root -PathType Container)) { return $false }
    return -not (Test-FactoryPluginRepository -RepositoryRoot $root -BaseCommit $base)
}

function Test-FactoryRecoverableFailedReworkLaunch {
    param([Parameter(Mandatory = $true)]$Task)

    $commit = [string](Get-FactoryNestedValue -Target $Task -Name "commit" -Default "")
    $result = Get-FactoryNestedValue -Target $Task -Name "workerResult"
    return (
        [string](Get-FactoryNestedValue -Target $Task -Name "status" -Default "") -eq "failed" -and
        -not (Test-FactoryTaskHasRecordedSession -Task $Task) -and
        [bool]$commit -and
        $null -ne $result -and
        [string](Get-FactoryNestedValue -Target $result -Name "commit" -Default "") -eq $commit -and
        [bool][string](Get-FactoryNestedValue -Target $Task -Name "reworkRequestedAt" -Default "") -and
        [bool][string](Get-FactoryNestedValue -Target $Task -Name "pendingInstructions" -Default "") -and
        [bool][string](Get-FactoryNestedValue -Target $Task -Name "launchFailedAt" -Default "")
    )
}

function Get-FactoryLaunchStallInfo {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [int]$TimeoutSeconds = 300,
        [DateTime]$NowUtc = [DateTime]::UtcNow
    )

    $status = [string](Get-FactoryNestedValue -Target $Task -Name "status" -Default "")
    $eligible = $status -in @("starting", "planning") -and -not (Test-FactoryTaskHasRecordedSession -Task $Task)
    $startedAt = Get-FactoryNestedValue -Target $Task -Name "launchStartedAt"
    if ($null -eq $startedAt) { $startedAt = Get-FactoryNestedValue -Target $Task -Name "updatedAt" }
    $parsed = ConvertFrom-FactoryRoundtripTimestamp -Value $startedAt
    $ageSeconds = if ([bool]$parsed.success) {
        [Math]::Max(0, [int]($NowUtc.ToUniversalTime() - ([DateTime]$parsed.value)).TotalSeconds)
    } else { 0 }
    return [pscustomobject][ordered]@{
        eligible = $eligible
        stalled = $eligible -and [bool]$parsed.success -and $ageSeconds -ge [Math]::Max(1, $TimeoutSeconds)
        ageSeconds = $ageSeconds
        timeoutSeconds = [Math]::Max(1, $TimeoutSeconds)
        startedAt = if ([bool]$parsed.success) { ConvertTo-FactoryRoundtripTimestamp -Value $parsed.value } else { $null }
        timestampReadable = [bool]$parsed.success
        timestampError = if ([bool]$parsed.success) { $null } else { [string]$parsed.error }
    }
}

function Test-FactoryRecordedProcess {
    param($ProcessRecord)

    if ($null -eq $ProcessRecord) { return $false }
    $processId = [int](Get-FactoryNestedValue -Target $ProcessRecord -Name "pid" -Default 0)
    if ($processId -le 0) { return $false }
    try {
        $process = Get-Process -Id $processId -ErrorAction Stop
        $expectedStart = Get-FactoryNestedValue -Target $ProcessRecord -Name "processStartTimeUtc"
        if ($null -eq $expectedStart -or -not [string]$expectedStart) { return $true }
        $parsed = ConvertFrom-FactoryRoundtripTimestamp -Value $expectedStart
        if (-not [bool]$parsed.success) { return $false }
        return [Math]::Abs(($process.StartTime.ToUniversalTime() - ([DateTime]$parsed.value)).TotalSeconds) -lt 1
    } catch {
        return $false
    }
}

function Test-FactoryTaskLauncherActive {
    param([Parameter(Mandatory = $true)]$Task)

    return Test-FactoryRecordedProcess -ProcessRecord ([pscustomobject]@{
        pid = Get-FactoryNestedValue -Target $Task -Name 'launchProcessId' -Default 0
        processStartTimeUtc = Get-FactoryNestedValue -Target $Task -Name 'launchProcessStartTimeUtc'
    })
}

function Test-FactoryTaskMergeGatePending {
    param($Task)
    $gate = Get-FactoryNestedValue -Target $Task -Name 'mergeGate'
    return $null -ne $gate -and [string](Get-FactoryNestedValue $gate 'commit') -eq [string](Get-FactoryNestedValue $Task 'commit') -and
        -not (Get-FactoryNestedValue $gate 'confirmedAt') -and [string](Get-FactoryNestedValue $Task 'status') -eq 'approved'
}

function Get-FactoryPendingSourceCompletion {
    param($Task, $Config)
    if ([string](Get-FactoryNestedValue $Task 'status') -cne 'done' -or [bool](Get-FactoryNestedValue $Task 'asanaMode' $false) -or [string](Get-FactoryNestedValue $Task 'rockId') -or (Test-FactoryTaskHasLiveSession $Task)) { return $null }
    $source = Get-FactoryNestedValue $Task 'source'
    $id = [string](Get-FactoryNestedValue $Task 'id')
    if ([string](Get-FactoryNestedValue $source 'adapter') -cne 'asana' -or $id -cnotmatch '^\d+$' -or [string](Get-FactoryNestedValue $source 'id') -cne $id) { return $null }
    try { $resolved = Resolve-FactoryAsanaTaskUrl -Url ([string](Get-FactoryNestedValue $Task 'url' (Get-FactoryNestedValue $source 'url'))); if ([string]$resolved.taskId -cne $id) { return $null } } catch { return $null }
    $commit = [string](Get-FactoryNestedValue $Task 'commit')
    $integration = Get-FactoryNestedValue $Task 'integration'
    if ($commit -cnotmatch '^[0-9a-f]{40}$' -or [string](Get-FactoryNestedValue $integration 'status') -cne 'published' -or [string](Get-FactoryNestedValue $integration 'taskCommit') -cne $commit) { return $null }
    $runId = [string](Get-FactoryNestedValue $Task 'runId')
    $attempts = [int](Get-FactoryNestedValue $Task 'attempts' 0)
    $fingerprint = Get-FactoryTextSha256 "$id/$runId/$attempts/$commit/$($resolved.canonicalUrl)"
    $receipt = Get-FactoryNestedValue $Task 'sourceCompletion'
    if ([string](Get-FactoryNestedValue $receipt 'fingerprint') -ceq $fingerprint) { return $null }
    if ($null -eq $receipt -and [string](Get-FactoryNestedValue $Task 'asanaSyncedState') -ieq 'Done') { return $null }
    if ([bool](Get-FactoryNestedValue (Get-FactoryNestedValue $Config 'rocks') 'enabled' $false)) {
        . (Join-Path $PSScriptRoot 'rock-common.ps1')
        $rock = Get-FactoryRockConfiguration -Config $Config
        if ($null -ne $rock) { foreach ($goal in @($rock.orchestrators)) { if (@((Get-FactoryNestedValue $goal 'ownedTasks' @()) | Where-Object { [string]$_.taskId -ceq $id }).Count) { return $null } } }
    }
    return [pscustomobject]@{ taskId=$id; title=[string](Get-FactoryNestedValue $Task 'title'); url=[string]$resolved.canonicalUrl; commit=$commit; runId=$runId; attempts=$attempts; fingerprint=$fingerprint }
}

function Get-FactoryOperatorActionEvents {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)]$Config,
        [DateTime]$NowUtc = [DateTime]::UtcNow,
        $Context = $null,
        [string]$StatePath = '',
        # Lets the attention journal identify the owning project for auto-GO
        # without passing a Context, which would add Claude health events.
        [string]$RepositoryRoot = ''
    )

    if (-not $RepositoryRoot) { $RepositoryRoot = [string](Get-FactoryNestedValue -Target $Context -Name 'repositoryRoot' -Default '') }
    $events = New-Object Collections.Generic.List[object]
    if (-not [bool](Get-FactoryNestedValue $State 'paused' $false)) {
        foreach ($sourceTask in @($State.tasks)) {
            $productionReport = Get-FactoryPendingProductionReport $sourceTask $Config
            if ($null -ne $productionReport) {
                $events.Add([pscustomobject]@{kind='production-report';taskId=$productionReport.taskId;title=$productionReport.title;status='awaiting-production-report';identity=$productionReport.fingerprint;audience='orchestrator';aiActionable=$true;humanDecision=$false;includeInDefaultWait=$true;reason="A low-risk auto-GO task reached production. Through this orchestrator's existing authorized ticket access, look for $($productionReport.marker) on the exact ticket; post the report text from factory source reports only if it is absent. Then record the observed comment with factory source report TASK_ID --file RECEIPT. Add nothing else.";occurredAt=[string](Get-FactoryNestedValue $sourceTask 'updatedAt');command='factory source reports'})
            }
            $completion = Get-FactoryPendingSourceCompletion $sourceTask $Config
            if ($null -ne $completion) {
                $events.Add([pscustomobject]@{kind='source-completion';taskId=$completion.taskId;title=$completion.title;status='awaiting-source-completion';identity=$completion.fingerprint;audience='orchestrator';aiActionable=$true;humanDecision=$false;includeInDefaultWait=$true;reason='Native work is successfully done. Use this orchestrator existing authorized Asana access to complete the exact source, then record freshly observed completion with factory source confirm. Codex uses the browser; do not add a connector or API/token fallback. Do not enable Asana worker mode. No machine comment is required.';occurredAt=[string](Get-FactoryNestedValue $sourceTask 'updatedAt');command='factory source list'})
            }
        }
    }
    $launchTimeout = [Math]::Max(1, [int](Get-FactoryNestedValue -Target $Config -Name "workerLaunchTimeoutSeconds" -Default 300))
    foreach ($task in @($State.tasks)) {
        $status = [string](Get-FactoryNestedValue -Target $task -Name "status" -Default "")
        $taskId = [string](Get-FactoryNestedValue -Target $task -Name "id" -Default "")
        $title = [string](Get-FactoryNestedValue -Target $task -Name "title" -Default "Untitled task")
        $occurredAt = [string](Get-FactoryNestedValue -Target $task -Name "updatedAt" -Default "")
        if ($status -in @('local-ready','pr-ready','pr-failed')) {
            $reason = switch ($status) {
                'local-ready' { "Reviewed branch retained locally: $($task.branch)" }
                'pr-ready' {
                    $testGap = [string](Get-FactoryNestedValue (Get-FactoryNestedValue $task.pr 'checks') 'testGap')
                    "GitHub checks passed. $(if ($testGap) { "$testGap " })Team owns merge: $($task.pr.url)"
                }
                'pr-failed' { "PR needs attention: $($task.error)" }
            }
            $events.Add([pscustomobject][ordered]@{
                kind=$status;taskId=$taskId;title=$title;status=$status;identity=[string]$task.commit
                audience='human';aiActionable=$false;humanDecision=$true;includeInDefaultWait=$true
                reason=$reason;occurredAt=$occurredAt;command="factory inspect $taskId"
            })
            continue
        }
        if ($status -eq 'awaiting-review' -and (Get-FactoryPublicationMode -Config $Config -Task $task) -in @('pr','pr-only') -and
            -not (Test-FactoryTaskRequiresFreshReview -Task $task) -and
            (Test-FactoryTaskHasCurrentApprovedReview -Task $task)) {
            $pr = Get-FactoryNestedValue $task 'pr'
            if ([string](Get-FactoryNestedValue $pr 'status') -ne 'open' -or [string](Get-FactoryNestedValue $pr 'commit') -cne [string]$task.commit) {
                $events.Add([pscustomobject][ordered]@{
                    kind='pr-opening';taskId=$taskId;title=$title;status=$status;identity=[string]$task.commit
                    audience='orchestrator';aiActionable=$true;humanDecision=$false;includeInDefaultWait=$true
                    reason='The approved review is recorded; the scheduler will open or update its worker PR.'
                    occurredAt=$occurredAt;command="factory tick"
                })
                continue
            }
        }
        if (Test-FactoryTaskMergeGatePending -Task $task) {
            $gate = Get-FactoryNestedValue $task 'mergeGate'
            $events.Add([pscustomobject][ordered]@{
                kind = 'merge-gate'; taskId = $taskId; title = $title; status = $status; identity = [string]$gate.commit
                audience = 'human'; aiActionable = $false; humanDecision = $true; includeInDefaultWait = $true
                reason = if ([string](Get-FactoryNestedValue $task 'rockId')) { 'Merge gate waits for the operator: confirm with factory merge in the terminal.' } else { 'Merge gate waits for the operator: confirm in the terminal or comment /merge on Asana.' }
                occurredAt = [string]$gate.requestedAt; command = "factory merge $taskId --yes"
            })
            continue
        }
        $stall = Get-FactoryLaunchStallInfo -Task $task -TimeoutSeconds $launchTimeout -NowUtc $NowUtc
        if ([bool]$stall.stalled) {
            $events.Add([pscustomobject][ordered]@{
                kind = "stalled-launch"; taskId = $taskId; title = $title; status = $status
                audience = "orchestrator"; aiActionable = $true; humanDecision = $false; includeInDefaultWait = $true
                reason = "Worker launch has no recorded session after $([int]$stall.ageSeconds) second(s)."
                occurredAt = [string]$stall.startedAt; command = "factory retry $taskId"
            })
            continue
        }
        $asanaQuestion = Get-FactoryNestedValue -Target $task -Name "asanaQuestion"
        if (([bool](Get-FactoryNestedValue -Target $task -Name "asanaMode" -Default $false) -or
            [string](Get-FactoryNestedValue $asanaQuestion 'channel') -eq 'rock') -and
            $null -ne $asanaQuestion -and $status -in @("blocked", "held", "awaiting-input")) {
            if ([string](Get-FactoryNestedValue $asanaQuestion 'channel') -eq 'rock' -and
                -not [bool](Get-FactoryNestedValue $asanaQuestion 'requiresHuman' $false)) { continue }
            $events.Add([pscustomobject][ordered]@{
                kind = "asana-question"; taskId = $taskId; title = $title; status = $status
                identity = [string](Get-FactoryNestedValue -Target $asanaQuestion -Name "storyGid" -Default "")
                audience = "human"; aiActionable = $false; humanDecision = $true; includeInDefaultWait = $true
                reason = [string](Get-FactoryNestedValue -Target $asanaQuestion -Name "text" -Default "Worker needs an answer.")
                occurredAt = [string](Get-FactoryNestedValue -Target $asanaQuestion -Name "askedAt" -Default $occurredAt)
                command = "factory answer $taskId --text `"YOUR ANSWER`""
            })
            continue
        }
        if ($status -in @('starting', 'planning', 'running')) {
            $session = Get-FactoryNestedValue $task 'backgroundSession'
            $sessionState = [string](Get-FactoryNestedValue $session 'state' (Get-FactoryNestedValue $session 'status'))
            $sessionId = [string](Get-FactoryNestedValue $session 'id' (Get-FactoryNestedValue $session 'sessionId'))
            $promptStall = Get-FactoryNestedValue $session 'promptStall'
            if ($sessionId -and $promptStall -and $sessionState -in @('working', 'blocked')) {
                # Only the operator can answer a startup dialog such as MCP consent.
                $events.Add([pscustomobject][ordered]@{
                    kind = 'prompt-stall'; taskId = $taskId; title = $title; status = $status; identity = $sessionId
                    audience = 'human'; aiActionable = $false; humanDecision = $true; includeInDefaultWait = $true
                    reason = $promptStall.reason; occurredAt = $promptStall.detectedAt; command = "factory chat $taskId"
                })
                continue
            }
            if ($sessionId -and $sessionState -eq 'blocked') {
                $blockedReason = [string](Get-FactoryNestedValue $session 'blockedReason' 'The runtime did not report a reason.')
                # Older state may only have the reason recorded from the runtime's waitingFor field.
                $permissionPrompt = [bool](Get-FactoryNestedValue $session 'blockedOnPermission' ($blockedReason -match '^waitingFor:.*\bpermission prompt\b'))
                $claudeRework = -not $permissionPrompt -and (Get-FactoryNestedValue $session 'runtime' 'claude') -eq 'claude'
                $events.Add([pscustomobject][ordered]@{
                    kind = 'worker-session-blocked'; taskId = $taskId; title = $title; status = 'blocked'; identity = $sessionId
                    audience = if ($permissionPrompt) { 'human' } else { 'orchestrator' }
                    aiActionable = -not $permissionPrompt; humanDecision = $permissionPrompt; includeInDefaultWait = $true
                    reason = if ($permissionPrompt) { "Worker session $sessionId is waiting for operator approval. $blockedReason" }
                        elseif ($claudeRework) { "Worker session $sessionId is blocked. $blockedReason Provide rework instructions through the orchestrator to resume in the retained worktree." }
                        else { "Worker session $sessionId is blocked. $blockedReason" }
                    occurredAt = Get-FactoryNestedValue $session 'blockedAt' $occurredAt
                    command = if ($permissionPrompt) { "factory chat $taskId" }
                        elseif ($claudeRework) { "factory rework $taskId" }
                        else { "factory inspect $taskId" }
                })
                continue
            }
        }
        if ($status -eq "awaiting-input") {
            $events.Add([pscustomobject][ordered]@{
                kind = "awaiting-input"; taskId = $taskId; title = $title; status = $status
                audience = "human"; aiActionable = $false; humanDecision = $true; includeInDefaultWait = $true
                reason = if (Test-FactoryToolInterruptionWait $task) { $task.error } else { "Worker needs operator input." }
                occurredAt = $occurredAt; command = "factory chat $taskId"
            })
        } elseif ($status -eq "awaiting-review" -and -not (Test-FactoryTaskHasActiveSession -Task $task)) {
            if (Test-FactoryPendingReview $task) { continue }
            $review = Get-FactoryNestedValue $task 'review'
            $reviewFailure = Get-FactoryNestedValue $task 'reviewFailure'
            $hasReviewer = [bool](Get-FactoryNestedValue $review 'runtime') -and $review.commit -ceq $task.commit
            if (($reviewFailure -and $reviewFailure.commit -ceq $task.commit) -or
                ($hasReviewer -and $review.verdict -in @('blocked','changes-required'))) {
                $events.Add([pscustomobject]@{
                    kind = if ($reviewFailure) { 'review-failed' } else { "review-$($review.verdict)" }
                    taskId = $taskId; title = $title; status = $status; identity = $task.commit
                    audience = 'human'; aiActionable = $false; humanDecision = $true; includeInDefaultWait = $true
                    reason = if ($reviewFailure) { $reviewFailure.message } else { Get-FactoryBoundedAttentionReason "$($review.model): $($review.summary)" }
                    occurredAt = $occurredAt
                    command = if ($reviewFailure) { "factory review $taskId" } else { "factory inspect $taskId" }
                })
                continue
            }
            if (Test-FactoryTaskRequiresFreshReview -Task $task) {
                $events.Add([pscustomobject][ordered]@{
                    kind = 'awaiting-review'; taskId = $taskId; title = $title; status = $status
                    identity = [string]$task.commit
                    audience = 'orchestrator'; aiActionable = $true; humanDecision = $false; includeInDefaultWait = $true
                    reason = 'The previous publication attempt failed. Record a fresh review before go.'
                    occurredAt = $occurredAt; command = "factory review $taskId"
                })
                continue
            }
            if (Test-FactoryTaskHasCurrentApprovedReview -Task $task) {
                $humanCallReason = Get-FactoryHumanCallReason -Review (Get-FactoryNestedValue -Target $task -Name "review")
                $myCall = [bool]$humanCallReason
                $autoGo = -not $myCall -and (Test-FactoryAutoGoEligible -Config $Config -Task $task -RepositoryRoot $RepositoryRoot)
                $credit = if ($hasReviewer) { "Reviewer $($review.runtime)/$($review.model) approved $($task.commit). " } else { '' }
                $events.Add([pscustomobject][ordered]@{
                    kind = if ($myCall) { "my-call" } elseif ($autoGo) { "auto-go" } else { "awaiting-approval" }; taskId = $taskId; title = $title; status = $status
                    identity = if ($autoGo) { "$([string]$task.commit)/$([string](Get-FactoryNestedValue (Get-FactoryNestedValue $review 'integrationPlan') 'planHash'))" } else { '' }
                    audience = if ($autoGo) { "orchestrator" } else { "human" }
                    aiActionable = $autoGo; humanDecision = -not $autoGo; includeInDefaultWait = $myCall
                    reason = if ($myCall) { "${credit}My Call: $humanCallReason" } elseif ($autoGo) { "${credit}The current approved review is covered by the explicit persisted auto-go policy." } else { "${credit}The current commit has an approved review and is waiting for the operator's go decision." }
                    occurredAt = $occurredAt; command = "factory go $taskId"
                })
            } else {
                $events.Add([pscustomobject][ordered]@{
                    kind = "awaiting-review"; taskId = $taskId; title = $title; status = $status
                    audience = "orchestrator"; aiActionable = $true; humanDecision = $false; includeInDefaultWait = $true
                    reason = "Validated result is ready and the worker session is closed."; occurredAt = $occurredAt; command = "factory inspect $taskId"
                })
            }
        } elseif ($status -eq 'held' -and [string](Get-FactoryNestedValue $task 'holdReason') -ne 'held by operator') {
            if ([string](Get-FactoryNestedValue $task 'holdReason') -ceq 'background session stopped without a FACTORY_RESULT' -and
                (Get-FactoryRuntimeSelection $Config).orchestrator -eq 'google') {
                $events.Add([pscustomobject]@{
                    kind = 'worker-stopped'; taskId = $taskId; title = $title; status = $status
                    audience = 'orchestrator'; aiActionable = $true; humanDecision = $false; includeInDefaultWait = $true
                    reason = $task.holdReason; occurredAt = $occurredAt; command = "factory inspect $taskId"
                })
                continue
            }
            # PR publication records the observed remote tip in the hold error.
            # The local tracking ref may still point to the reviewed base.
            $reason = [string](Get-FactoryNestedValue $task 'error')
            $command = "factory sync $taskId"
            $pattern = '\A(?:Development|Production) moved from reviewed base (?<reviewed>[0-9a-f]{40}) to (?<current>[0-9a-f]{40})\. Run ' +
                [regex]::Escape($command) + ' and review again\.\z'
            if ($reason -cmatch $pattern -and $Matches.current -cne $Matches.reviewed) {
                $events.Add([pscustomobject][ordered]@{
                    kind = 'sync-required'; taskId = $taskId; title = $title; status = $status; identity = $Matches.current
                    audience = 'orchestrator'; aiActionable = $true; humanDecision = $false; includeInDefaultWait = $true
                    reason = $reason; occurredAt = $occurredAt; command = $command
                })
            }
        } elseif ($status -in @("blocked", "failed")) {
            $reason = Get-FactoryBoundedAttentionReason ([string](Get-FactoryNestedValue -Target $task -Name "error" -Default (
                Get-FactoryNestedValue -Target $task -Name "holdReason" -Default "Operator inspection is required."
            )))
            $permissionRecovery = Get-FactoryNestedValue -Target $task -Name 'permissionPromptRecovery'
            $permissionExhausted = $status -eq 'blocked' -and
                [string](Get-FactoryNestedValue -Target $permissionRecovery -Name 'state' -Default '') -eq 'exhausted'
            $events.Add([pscustomobject][ordered]@{
                kind = $(if ($permissionExhausted) { 'permission-prompt-exhausted' } else { $status }); taskId = $taskId; title = $title; status = $status
                audience = $(if ($permissionExhausted) { 'human' } else { 'orchestrator' })
                aiActionable = -not $permissionExhausted; humanDecision = $permissionExhausted; includeInDefaultWait = $true
                reason = $reason; occurredAt = $occurredAt
                command = if (Test-FactoryRecoverableFailedReworkLaunch -Task $task) { "factory retry $taskId" } else { "factory inspect $taskId" }
            })
        } elseif ($status -eq "cleaning") {
            $cleanup = Get-FactoryNestedValue -Target $task -Name "cleanup"
            if (-not (Test-FactoryRecordedProcess -ProcessRecord $cleanup)) {
                # The owner may finish after the caller read State and before
                # this liveness check. Confirm the task is still cleaning from
                # the persisted state before publishing an interrupted edge.
                $statePath = if ($StatePath) { $StatePath } else {
                    [string](Get-FactoryNestedValue -Target $Context -Name 'statePath' -Default '')
                }
                if ($statePath) {
                    $freshState = Read-FactoryJson -Path $statePath
                    $freshTask = @($freshState.tasks | Where-Object {
                        [string](Get-FactoryNestedValue -Target $_ -Name 'id' -Default '') -eq $taskId
                    } | Select-Object -First 1)
                    if ($freshTask.Count -eq 0 -or [string]$freshTask[0].status -ne 'cleaning') { continue }
                    $cleanup = Get-FactoryNestedValue -Target $freshTask[0] -Name 'cleanup'
                    if ([string](Get-FactoryNestedValue -Target $cleanup -Name 'status' -Default '') -eq 'completed') { continue }
                    if (Test-FactoryRecordedProcess -ProcessRecord $cleanup) { continue }
                }
                $events.Add([pscustomobject][ordered]@{
                    kind = "cleanup-interrupted"; taskId = $taskId; title = $title; status = $status
                    audience = "orchestrator"; aiActionable = $true; humanDecision = $false; includeInDefaultWait = $true
                    reason = "Cleanup has no live owner and must be resumed."
                    occurredAt = [string](Get-FactoryNestedValue -Target $cleanup -Name "startedAt" -Default $occurredAt)
                    command = "factory cleanup $taskId"
                })
            }
        }
    }

    $scheduler = Get-FactoryNestedValue -Target $State -Name "scheduler"
    $schedulerStatus = [string](Get-FactoryNestedValue -Target $scheduler -Name "status" -Default "stopped")
    $runnable = @($State.tasks | Where-Object {
        [string](Get-FactoryNestedValue -Target $_ -Name "status" -Default "") -in
            @("queued", "starting", "planning", "running", "approved", "integrating", "production", "pr-checks") -or (Test-FactoryPendingReview $_) -or
        ([string](Get-FactoryNestedValue -Target $_ -Name "status" -Default "") -eq "awaiting-review" -and
            (Test-FactoryTaskHasActiveSession -Task $_))
    }).Count
    $schedulerAlive = Test-FactoryRecordedProcess -ProcessRecord $scheduler
    $paused = [bool](Get-FactoryNestedValue -Target $State -Name "paused" -Default $false)
    if ($schedulerAlive -and -not $paused -and (Test-FactoryPersistentSchedulerFailure -Scheduler $scheduler -NowUtc $NowUtc)) {
        $events.Add([pscustomobject][ordered]@{
            kind = "scheduler-tick"; taskId = $null; title = "Native scheduler"; status = "failed"
            identity = "consecutive-tick-failure"
            audience = "orchestrator"; aiActionable = $true; humanDecision = $false; includeInDefaultWait = $true
            reason = "Native scheduler ticks keep failing: $([string](Get-FactoryNestedValue -Target $scheduler -Name 'lastError' -Default 'unknown error'))"
            occurredAt = [string](Get-FactoryNestedValue -Target $scheduler -Name "lastFailureAt" -Default "")
            command = "factory scheduler status"
        })
    }
    if ($runnable -gt 0 -and ($paused -or -not $schedulerAlive)) {
        $reason = [string](Get-FactoryNestedValue -Target $scheduler -Name "lastError" -Default "")
        if (-not $reason) { $reason = "Runnable work exists, but the native scheduler process is not running." }
        $events.Add([pscustomobject][ordered]@{
            kind = "scheduler"; taskId = $null; title = "Native scheduler"; status = if ($paused) { "paused" } elseif ($schedulerAlive) { $schedulerStatus } else { "stopped" }
            audience = "orchestrator"; aiActionable = $true; humanDecision = $false; includeInDefaultWait = $true
            reason = $reason
            occurredAt = [string](Get-FactoryNestedValue -Target $scheduler -Name "lastFailureAt" -Default (
                Get-FactoryNestedValue -Target $scheduler -Name "heartbeatAt" -Default ""
            ))
            command = if ($paused) { "factory resume" } else { "factory scheduler start" }
        })
    }
    if ($null -ne $Context) {
        $health = Get-FactoryClaudeAttentionHealth -Context $Context -Config $Config -NowUtc $NowUtc
        if ($health.needsAction) {
            $events.Add([pscustomobject][ordered]@{
                kind = "orchestrator-attention"; taskId = $null; title = "Claude attention consumer"; status = "stopped"
                audience = "human"; aiActionable = $false; humanDecision = $true; includeInDefaultWait = $true
                reason = $health.reason
                occurredAt = $health.oldestPendingAt; command = "factory restart"
            })
        }
    }
    return @($events.ToArray())
}

function Test-FactoryProviderAllowed {
    param($Config, [string]$Provider)
    if ($null -eq $Config) { throw 'Missing project config for provider policy.' }
    $known = @('claude','codex','google')
    $property = $Config.PSObject.Properties['allowedProviders']
    if ($null -eq $property) { return $Provider -in $known }
    $allowed = $property.Value
    if ($allowed -isnot [array] -or -not $allowed.Count) { throw 'allowedProviders must be a non-empty array.' }
    foreach ($entry in $allowed) {
        if ($entry -isnot [string] -or $entry -cnotin $known) { throw 'Invalid allowedProviders entry. Use google, claude or codex.' }
    }
    return $Provider -in $allowed
}

function Assert-FactoryProviderAllowed {
    param($Config, [string]$Provider, [string]$Role = 'runtime')
    if (-not (Test-FactoryProviderAllowed $Config $Provider)) {
        throw "Project allowedProviders forbids '$Provider' for $Role."
    }
}

function Get-FactoryGoogleSessionSnapshot {
    param($Session)
    $record = [pscustomobject]@{pid=$Session.processId; processStartTimeUtc=$Session.processStartTimeUtc}
    $alive = $record.processStartTimeUtc -and (Test-FactoryRecordedProcess $record)
    return [pscustomobject]@{
        id=$Session.id; sessionId=$Session.sessionId; name=$Session.name; processAlive=$alive
        state=if ($alive) { 'working' } else { 'done' }
    }
}

function Get-FactoryReviewerSelection {
    param($Config)
    $role = Get-FactoryNestedValue $Config 'reviewer'
    $runtime = [string](Get-FactoryNestedValue $role 'runtime')
    $model = [string](Get-FactoryNestedValue $role 'model')
    if (-not $runtime -and -not $model) { return $null }
    if ($runtime -cnotin @('google','claude','codex') -or $model -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,127}$' -or $model -eq 'inherit') {
        throw 'Set both reviewer.runtime (google, claude or codex) and an explicit reviewer.model, or leave both empty.'
    }
    Assert-FactoryProviderAllowed $Config $runtime 'reviewer'
    $selection = [ordered]@{ runtime = $runtime; model = $model }
    if ($runtime -eq 'google') {
        . (Join-Path $PSScriptRoot 'google-model.ps1')
        $settings = Get-FactoryGoogleSettings $Config $model
        $selection.projectId = $settings.projectId
        $selection.location = [string](Get-FactoryNestedValue $Config.googleCloud 'location' 'global')
        $selection.authMode = $settings.authMode
    }
    return [pscustomobject]$selection
}

function Get-FactoryReviewRoute {
    param($Config)
    # One wording for setup and doctor: who reviews, what leaves the project
    # and what an approved review starts.
    $reviewer = Get-FactoryReviewerSelection $Config
    $mode = $modeError = ''
    # An invalid delivery mode is not a reviewer problem. Report it on its own line.
    try { $mode = Get-FactoryPublicationMode $Config } catch { $modeError = $_.Exception.Message }
    if ($reviewer) {
        $provider = switch ($reviewer.runtime) {
            'claude' { 'the provider configured for the Claude CLI' }
            'codex' { 'OpenAI through the Codex CLI' }
            'google' { "Google Vertex AI in project $($reviewer.projectId)" }
        }
        $who = "independent review by $($reviewer.runtime)/$($reviewer.model). The scheduler reviews each new task once its worker closes."
        $evidence = "requirements, acceptance criteria, plan, worker notes, reported tests, commit history and the full diff go to $provider. GitHub tasks include the issue discussion."
    } else {
        $who = 'in-session review by the orchestrator. No independent reviewer is configured, so the scheduler starts no review.'
        $evidence = "nothing goes to a separate reviewer. The orchestrator session reads the evidence through its own provider."
    }
    $trigger = if ($reviewer) { 'an approved review opens the PR without a chat instruction.' } else { 'an approved review opens the PR.' }
    $go = {
        param($Action)
        if (Test-FactoryAutoGoEnabled $Config) {
            "Auto-GO is on: an eligible approval without MY CALL issues GO, so the $Action needs no operator step unless the task has a merge gate. Any other approval waits for GO."
        } else { "GO still controls the $Action." }
    }
    $publication = switch ($mode) {
        '' { "the delivery mode is invalid. $modeError" }
        'local' { 'an approved review keeps the local branch. No PR and no push.' }
        'pr-only' { "$trigger Only the team merges." }
        'pr' { "$trigger $(& $go 'merge')" }
        'direct' { "an approved review opens no PR. $(& $go 'push')" }
    }
    return [pscustomobject]@{ reviewer = $reviewer; who = $who; evidence = $evidence; publication = $publication }
}

function Test-FactoryPendingReview {
    param($Task)
    if (-not (Get-FactoryNestedValue $Task 'reviewer') -or $Task.status -ne 'awaiting-review') { return $false }
    return (Test-FactoryTaskHasCurrentWorkerResult $Task) -and
        -not (Get-FactoryNestedValue $Task 'approval') -and
        (Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'review') 'commit') -cne $Task.commit -and
        (Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'reviewFailure') 'commit') -cne $Task.commit
}

function Test-FactoryReviewWorkerClosed {
    param($Task)
    if (-not (Test-FactoryTaskHasRecordedSession $Task)) { return $true }
    return (Get-FactoryNestedValue $Task.backgroundSession 'state' (Get-FactoryNestedValue $Task.backgroundSession 'status')) -in @('done','stopped','failed')
}

function Get-FactoryRuntimeSelection {
    param($Config, [switch]$ForStart, [string]$Agent = "")
    $pair = Resolve-FactoryRuntimePair @PSBoundParameters
    Assert-FactoryProviderAllowed $Config $pair.orchestrator 'orchestrator'
    Assert-FactoryProviderAllowed $Config $pair.worker 'worker'
    return $pair
}

function Resolve-FactoryRuntimePair {
    param($Config, [switch]$ForStart, [string]$Agent = "")

    $worker = [string](Get-FactoryNestedValue -Target $Config -Name "workerAgent" -Default "claude")
    if (-not $worker) { $worker = "claude" }
    if ($ForStart) {
        if ($Agent) { return [pscustomobject]@{ orchestrator = $Agent; worker = $Agent } }
        $settings = Get-FactoryNestedValue -Target $Config -Name "orchestrator"
        $configured = [string](Get-FactoryNestedValue -Target $settings -Name "runtime")
        if ($configured) { return [pscustomobject]@{ orchestrator = $configured; worker = $worker } }
        return [pscustomobject]@{ orchestrator = "claude"; worker = "claude" }
    }

    $active = Get-FactoryNestedValue -Target $Config -Name "activeRuntimes"
    $orchestrator = [string](Get-FactoryNestedValue -Target $active -Name "orchestrator")
    $activeWorker = [string](Get-FactoryNestedValue -Target $active -Name "worker")
    if ($orchestrator -and $activeWorker) {
        return [pscustomobject]@{ orchestrator = $orchestrator; worker = $activeWorker }
    }
    # Before the first split launch, legacy config is still the active pair.
    return [pscustomobject]@{ orchestrator = $worker; worker = $worker }
}

function Get-FactoryClaudeAttentionHealth {
    param($Context, $Config, [DateTime]$NowUtc = [DateTime]::UtcNow)
    $health = [pscustomobject]@{ enabled = $false; alive = $false; consumer = $null; needsAction = $false; oldestPendingAt = $null; staleClaim = $false; reason = '' }
    if ((Get-FactoryRuntimeSelection -Config $Config).orchestrator -ne "claude" -or
        -not [bool](Get-FactoryNestedValue -Target (Get-FactoryNestedValue -Target $Config -Name "orchestrator") -Name "attentionBridge" -Default $true)) { return $health }
    $health.enabled = $true
    $path = Join-Path ([string]$Context.projectData) "orchestrator-attention.json"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $health }
    $attention = Read-FactoryJson -Path $path
    $health.consumer = Get-FactoryNestedValue -Target $attention -Name "claudeConsumer"
    $health.alive = Test-FactoryClaudeAttentionConsumer -Consumer $health.consumer -NowUtc $NowUtc
    $cursor = [long](Get-FactoryNestedValue -Target $attention -Name "orchestratorAcknowledgedRevision" -Default 0)
    $active = @(Get-FactoryNestedValue -Target $attention -Name "activeKeys" -Default @())
    $pending = @($attention.events | Where-Object {
        [long]$_.revision -gt $cursor -and $active -contains [string]$_.key -and
        ([bool]$_.aiActionable -or ([bool]$_.humanDecision -and [bool]$_.includeInDefaultWait))
    })
    $claim = Get-FactoryNestedValue -Target $attention -Name "claudeClaim"
    if ($null -ne $claim -and [string]$claim.status -eq "delivered") {
        $pending += @($claim.events)
        $delivered = ConvertFrom-FactoryRoundtripTimestamp -Value (Get-FactoryNestedValue $claim 'deliveredAt')
        $timeout = [Math]::Max(60, [int](Get-FactoryNestedValue (Get-FactoryNestedValue $Config 'orchestrator') 'attentionClaimTimeoutSeconds' 300))
        if (-not $delivered.success -or ($NowUtc.ToUniversalTime() - $delivered.value).TotalSeconds -ge $timeout) {
            $health.staleClaim = $true
            $health.needsAction = $true
            $health.reason = "Claude attention claim has remained delivered beyond $timeout seconds without acknowledgement. Exit the orchestrator TUI, then run factory restart in PowerShell to redeliver it."
        }
    }
    foreach ($event in $pending) {
        $detected = ConvertFrom-FactoryRoundtripTimestamp -Value (Get-FactoryNestedValue -Target $event -Name "detectedAt")
        if (-not $detected.success) { continue }
        if (-not $health.oldestPendingAt -or $detected.value -lt (ConvertTo-FactoryUtcDateTime $health.oldestPendingAt)) {
            $health.oldestPendingAt = ConvertTo-FactoryRoundtripTimestamp -Value $detected.value
        }
        if (-not $health.alive -and ($NowUtc.ToUniversalTime() - $detected.value).TotalSeconds -ge 60) {
            $health.needsAction = $true
            if (-not $health.reason) { $health.reason = 'Deliverable attention is older than 60 seconds and no live Claude consumer exists. Exit the orchestrator TUI, then run factory restart in PowerShell.' }
        }
    }
    return $health
}

function Test-FactoryClaudeAttentionConsumer {
    param($Consumer, [DateTime]$NowUtc = [DateTime]::UtcNow)
    if (-not (Test-FactoryRecordedProcess -ProcessRecord $Consumer)) { return $false }
    $heartbeat = ConvertFrom-FactoryRoundtripTimestamp -Value (Get-FactoryNestedValue -Target $Consumer -Name "heartbeatAt")
    if (-not $heartbeat.success -or ($NowUtc.ToUniversalTime() - $heartbeat.value).TotalSeconds -gt 60) { return $false }
    $hostProcess = Get-FactoryNestedValue -Target $Consumer -Name "hostProcess"
    return $null -eq $hostProcess -or (Test-FactoryRecordedProcess -ProcessRecord $hostProcess)
}

function Get-FactoryClaudeHookHostProcess {
    # A rewake child can survive Claude's stop/respawn. Bind the lease to the
    # owning Claude process as well as the child, without querying other chats.
    try {
        $ancestors = @{}
        foreach ($row in @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name -ErrorAction Stop)) {
            $ancestors[[int]$row.ProcessId] = $row
        }
    } catch { return $null }
    $ancestorId = $PID
    for ($depth = 0; $depth -lt 12 -and $ancestorId -gt 0; $depth++) {
        try {
            $ancestor = $ancestors[$ancestorId]
            if ($null -eq $ancestor) { return $null }
            if ([string]$ancestor.Name -ieq "claude.exe") {
                $process = Get-Process -Id $ancestorId -ErrorAction Stop
                return [pscustomobject]@{ pid = $ancestorId; processStartTimeUtc = $process.StartTime.ToUniversalTime().ToString("o") }
            }
            $ancestorId = [int]$ancestor.ParentProcessId
        } catch { return $null }
    }
    return $null
}

function Test-FactoryPersistentSchedulerFailure {
    param($Scheduler, [DateTime]$NowUtc = [DateTime]::UtcNow)

    # A retry changes status to busy/running before it can clear the prior failure.
    # The error remains current until a successful tick resets it and the count.
    if (-not [string](Get-FactoryNestedValue -Target $Scheduler -Name "lastError" -Default "")) { return $false }
    if ([int](Get-FactoryNestedValue -Target $Scheduler -Name "failureCount" -Default 0) -ge 3) { return $true }
    $failedAt = ConvertFrom-FactoryRoundtripTimestamp -Value (Get-FactoryNestedValue -Target $Scheduler -Name "lastFailureAt")
    return [bool]$failedAt.success -and ($NowUtc.ToUniversalTime() - ([DateTime]$failedAt.value)).TotalMinutes -ge 5
}

function Get-FactoryMutexDiagnosticPaths {
    param([Parameter(Mandatory = $true)][string]$ProjectKey)

    try {
        $pluginRoot = Split-Path -Parent $PSScriptRoot
        $runtimeHome = if ($env:CLAUDE_FACTORY_HOME) {
            [IO.Path]::GetFullPath($env:CLAUDE_FACTORY_HOME)
        } else {
            $legacyRuntimeHome = [IO.Path]::GetFullPath((Join-Path $pluginRoot "runtime"))
            $recommendedRuntimeHome = if ($env:LOCALAPPDATA) {
                [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA "ClaudeFactory"))
            } elseif ($env:USERPROFILE) {
                [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE "AppData\Local\ClaudeFactory"))
            } else {
                $legacyRuntimeHome
            }
            $recommendedProjectData = Join-Path (Join-Path $recommendedRuntimeHome "projects") $ProjectKey
            $legacyProjectData = Join-Path (Join-Path $legacyRuntimeHome "projects") $ProjectKey
            if (Test-Path -LiteralPath $recommendedProjectData -PathType Container) {
                $recommendedRuntimeHome
            } elseif (Test-Path -LiteralPath $legacyProjectData -PathType Container) {
                $legacyRuntimeHome
            } else {
                $recommendedRuntimeHome
            }
        }
        $projectData = Join-Path (Join-Path $runtimeHome "projects") $ProjectKey
        if (-not (Test-Path -LiteralPath $projectData -PathType Container)) { return $null }
        return [pscustomobject]@{
            owner = Join-Path $projectData "factory-lock-owner.json"
            events = Join-Path $projectData "factory-locks.jsonl"
        }
    } catch {
        return $null
    }
}

function Get-FactoryMutexCaller {
    try {
        $frames = @(Get-PSCallStack)
        $frame = @($frames | Where-Object { [string]$_.ScriptName -and -not ([string]$_.ScriptName).EndsWith("factory-common.ps1", [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
        if ($frame.Count -eq 0) { return "process:$PID" }
        return "$([IO.Path]::GetFileName([string]$frame[0].ScriptName)):$([int]$frame[0].ScriptLineNumber)"
    } catch {
        return "process:$PID"
    }
}

function Write-FactoryMutexDiagnosticEvent {
    param($Paths, [Parameter(Mandatory = $true)]$Event)

    if ($null -eq $Paths) { return }
    try {
        $line = ($Event | ConvertTo-Json -EscapeHandling EscapeHtml -Depth 10 -Compress) + [Environment]::NewLine
        [IO.File]::AppendAllText([string]$Paths.events, $line, (New-Object Text.UTF8Encoding($false)))
    } catch {
        # Lock diagnostics must never become a new factory failure mode.
    }
}

function Enter-FactoryMutex {
    param(
        [Parameter(Mandatory = $true)][string]$ProjectKey,
        [int]$TimeoutMilliseconds = 30000,
        $DiagnosticPaths,
        [string]$Operation
    )

    $safeKey = $ProjectKey -replace '[^A-Za-z0-9_.-]', '-'
    $mutex = New-Object System.Threading.Mutex($false, "Local\ClaudeFactory-$safeKey")
    $waitStartedAt = [DateTime]::UtcNow
    $ownsMutex = $false
    try {
        try {
            $ownsMutex = $mutex.WaitOne($TimeoutMilliseconds)
        } catch [System.Threading.AbandonedMutexException] {
            # Ownership is granted when the previous process abandoned the mutex.
            $ownsMutex = $true
        }
    } catch {
        $mutex.Dispose()
        throw
    }
    $paths = if ($DiagnosticPaths) { $DiagnosticPaths } else { Get-FactoryMutexDiagnosticPaths -ProjectKey $ProjectKey }
    $waitMilliseconds = [int]([DateTime]::UtcNow - $waitStartedAt).TotalMilliseconds
    $caller = if ($Operation) { $Operation } else { Get-FactoryMutexCaller }
    if (-not $ownsMutex) {
        $ownerDetail = ""
        $holder = $null
        if ($null -ne $paths -and (Test-Path -LiteralPath ([string]$paths.owner) -PathType Leaf)) {
            try {
                $owner = Read-FactoryJson -Path ([string]$paths.owner)
                $holder = @{ pid=$owner.pid; caller=$owner.caller; acquiredAt=$owner.acquiredAt }
                $ownerDetail = " Current holder: PID $([int]$owner.pid), $([string]$owner.caller), acquired $([string]$owner.acquiredAt)."
            } catch {}
        }
        Write-FactoryMutexDiagnosticEvent -Paths $paths -Event ([ordered]@{
            event = "timeout"; timestamp = Get-FactoryUtcTimestamp; pid = $PID; caller = $caller
            owner = $holder
            waitedMilliseconds = $waitMilliseconds; timeoutMilliseconds = $TimeoutMilliseconds
        })
        $mutex.Dispose()
        $timeout = [TimeoutException]::new("Timed out waiting for the factory state lock for '$ProjectKey'.$ownerDetail")
        $timeout.Data["FactoryMutexProjectKey"] = $ProjectKey
        throw $timeout
    }

    $acquiredAt = Get-FactoryUtcTimestamp
    $token = [Guid]::NewGuid().ToString("N")
    $mutex | Add-Member -NotePropertyName FactoryDiagnosticPaths -NotePropertyValue $paths -Force
    $mutex | Add-Member -NotePropertyName FactoryDiagnosticToken -NotePropertyValue $token -Force
    $mutex | Add-Member -NotePropertyName FactoryAcquiredAtUtc -NotePropertyValue ([DateTime]::UtcNow) -Force
    $mutex | Add-Member -NotePropertyName FactoryWaitMilliseconds -NotePropertyValue $waitMilliseconds -Force
    $mutex | Add-Member -NotePropertyName FactoryCaller -NotePropertyValue $caller -Force
    if ($null -ne $paths -and -not $DiagnosticPaths) {
        $statePath = [IO.Path]::GetFullPath((Join-Path (Split-Path -Parent ([string]$paths.owner)) "state.json"))
        $ownershipKey = "$([Threading.Thread]::CurrentThread.ManagedThreadId):$statePath"
        $global:FactoryStateMutexOwnership[$ownershipKey] = 1 + [int]$global:FactoryStateMutexOwnership[$ownershipKey]
        $mutex | Add-Member -NotePropertyName FactoryOwnershipKey -NotePropertyValue $ownershipKey -Force
    }
    if ($null -ne $paths) {
        try {
            Write-FactoryJsonAtomic -Path ([string]$paths.owner) -Value ([ordered]@{
                token = $token; projectKey = $ProjectKey; pid = $PID
                processStartTimeUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString("o", [Globalization.CultureInfo]::InvariantCulture)
                caller = $caller; acquiredAt = $acquiredAt; waitMilliseconds = $waitMilliseconds
            })
        } catch {
            # Lock diagnostics must never become a new factory failure mode.
        }
    }
    return $mutex
}

function Exit-FactoryMutex {
    param($Mutex)

    if ($null -eq $Mutex) { return }
    $paths = Get-FactoryNestedValue -Target $Mutex -Name "FactoryDiagnosticPaths"
    $token = [string](Get-FactoryNestedValue -Target $Mutex -Name "FactoryDiagnosticToken" -Default "")
    $acquiredAtUtc = Get-FactoryNestedValue -Target $Mutex -Name "FactoryAcquiredAtUtc"
    $caller = [string](Get-FactoryNestedValue -Target $Mutex -Name "FactoryCaller" -Default "process:$PID")
    $waitMilliseconds = [int](Get-FactoryNestedValue -Target $Mutex -Name "FactoryWaitMilliseconds" -Default 0)
    $holdMilliseconds = if ($null -ne $acquiredAtUtc) { [int]([DateTime]::UtcNow - ([DateTime]$acquiredAtUtc)).TotalMilliseconds } else { 0 }
    if ($null -ne $paths -and $token -and (Test-Path -LiteralPath ([string]$paths.owner) -PathType Leaf)) {
        try {
            $owner = Read-FactoryJson -Path ([string]$paths.owner)
            if ([string]$owner.token -eq $token) { Remove-Item -LiteralPath ([string]$paths.owner) -Force }
        } catch {}
    }
    try {
        $Mutex.ReleaseMutex()
    } catch {
        # The caller may be unwinding before it acquired ownership.
    } finally {
        $ownershipKey = [string](Get-FactoryNestedValue -Target $Mutex -Name "FactoryOwnershipKey" -Default "")
        if ($ownershipKey -and $global:FactoryStateMutexOwnership.ContainsKey($ownershipKey)) {
            $global:FactoryStateMutexOwnership[$ownershipKey]--
            if ($global:FactoryStateMutexOwnership[$ownershipKey] -le 0) { $global:FactoryStateMutexOwnership.Remove($ownershipKey) }
        }
        $Mutex.Dispose()
    }
    $slowThresholdMilliseconds = 1000
    $configuredThreshold = 0
    if ([int]::TryParse([string]$env:CLAUDE_FACTORY_LOCK_SLOW_MILLISECONDS, [ref]$configuredThreshold)) {
        $slowThresholdMilliseconds = $configuredThreshold
    }
    $slowThresholdMilliseconds = [Math]::Max(1, $slowThresholdMilliseconds)
    if ($holdMilliseconds -ge $slowThresholdMilliseconds -or $waitMilliseconds -ge $slowThresholdMilliseconds) {
        Write-FactoryMutexDiagnosticEvent -Paths $paths -Event ([ordered]@{
            event = "released"; timestamp = Get-FactoryUtcTimestamp; pid = $PID; caller = $caller
            waitedMilliseconds = $waitMilliseconds; heldMilliseconds = $holdMilliseconds
        })
    }
}

function Get-FactoryTask {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$TaskId
    )

    $matches = @($State.tasks | Where-Object { [string]$_.id -eq $TaskId })
    if ($matches.Count -ne 1) {
        throw "Expected exactly one factory task with ID '$TaskId'; found $($matches.Count)."
    }
    return $matches[0]
}

function Get-FactoryProjectKey {
    param([Parameter(Mandatory = $true)][string]$RepositoryRoot)

    # The runtime directory name of a canonical main-worktree path.
    $normalized = $RepositoryRoot.TrimEnd([IO.Path]::DirectorySeparatorChar).ToLowerInvariant()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($normalized)
        $hash = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant().Substring(0, 8)
    } finally {
        $sha.Dispose()
    }
    $safeRepoName = ((Split-Path $RepositoryRoot -Leaf) -replace '[^A-Za-z0-9._-]', '-').Trim('-')
    if (-not $safeRepoName) { $safeRepoName = "repository" }
    return "$safeRepoName-$hash"
}

function Get-FactoryUtcTimestamp {
    return [DateTime]::UtcNow.ToString("o", [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-FactoryUtcDateTime {
    param(
        [AllowNull()]$Value,
        [switch]$AllowNull
    )

    if ($null -eq $Value -or ($Value -is [string] -and [string]::IsNullOrWhiteSpace([string]$Value))) {
        if ($AllowNull) { return $null }
        throw "timestamp is null or empty"
    }
    if ($Value -is [DateTime]) {
        return ([DateTime]$Value).ToUniversalTime()
    }
    if ($Value -is [DateTimeOffset]) {
        return ([DateTimeOffset]$Value).UtcDateTime
    }
    if ($Value -is [string]) {
        return [DateTime]::Parse(
            [string]$Value,
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind
        ).ToUniversalTime()
    }
    throw "timestamp has unsupported type '$($Value.GetType().FullName)'"
}

function ConvertFrom-FactoryRoundtripTimestamp {
    param($Value)

    try {
        $parsed = ConvertTo-FactoryUtcDateTime -Value $Value
        return [pscustomobject]@{ success = $true; value = $parsed; error = "" }
    } catch {
        return [pscustomobject]@{
            success = $false
            value = $null
            error = $_.Exception.Message
        }
    }
}

function ConvertTo-FactoryRoundtripTimestamp {
    param($Value)

    return (ConvertTo-FactoryUtcDateTime -Value $Value).ToString("o", [Globalization.CultureInfo]::InvariantCulture)
}

function Get-FactoryFileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)

    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [IO.File]::ReadAllBytes([IO.Path]::GetFullPath($Path))
        return ([BitConverter]::ToString($algorithm.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant()
    } finally {
        $algorithm.Dispose()
    }
}

function Get-FactoryTextSha256 {
    param([AllowEmptyString()][string]$Value)

    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($Value)
        return ([BitConverter]::ToString($algorithm.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant()
    } finally {
        $algorithm.Dispose()
    }
}

function Get-FactoryComposerPackageFingerprint {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$Installed
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return "" }
    # Composer metadata can contain distinct aliases such as PDF and Pdf.
    # A PSObject cannot preserve both, even when we need only package versions.
    $document = [IO.File]::ReadAllText($Path) | ConvertFrom-Json -AsHashtable -NoEnumerate -DateKind String
    if ($Installed -and $document -is [array]) {
        # Composer 1 stored the installed package array at the top level.
        $packages = $document
    } else {
        if ($document -isnot [Collections.IDictionary] -or $document['packages'] -isnot [array]) { return '' }
        $packages = $document['packages']
        if (-not $Installed -and $document.Contains('packages-dev')) {
            if ($document['packages-dev'] -isnot [array]) { return '' }
            $packages += $document['packages-dev']
        }
    }
    $entries = @(
        foreach ($package in $packages) {
            if ($package -isnot [Collections.IDictionary]) { return '' }
            $name = [string]$package['name']
            $version = [string]$package['version']
            if (-not $name -or -not $version) { return '' }
            $sourceReference = [string]($package['source']?['reference'])
            $distReference = [string]($package['dist']?['reference'])
            "$name|$version|$sourceReference|$distReference"
        }
    )
    if (-not $entries.Count) { return '' }
    return Get-FactoryTextSha256 -Value (($entries | Sort-Object -CaseSensitive) -join "`n")
}

function Test-FactoryTaskHasLiveSession {
    param($Task)

    if ($null -eq $Task) { return $false }
    $session = Get-FactoryNestedValue -Target $Task -Name "backgroundSession"
    if ($null -eq $session) { return $false }
    return [string](Get-FactoryNestedValue -Target $session -Name "state" -Default "") -in @("working", "blocked")
}

function Get-FactoryGitHubSlug {
    param([string]$Url)
    if ($Url -match '^(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([a-z0-9_.-]+/[a-z0-9_.-]+?)(?:\.git)?/?$') {
        return $Matches[1].ToLowerInvariant()
    }
    return ''
}

function Assert-FactoryProjectCheck {
    param([string]$Command)
    if (-not $Command.Trim() -or $Command.Length -gt 4096 -or $Command -match '[\r\n]' -or
        $Command -match '^\s*(?:composer\s+(?:install|i)|npm\s+(?:ci|install|i)|yarn\s+install|pnpm\s+(?:install|i))(?:\s|$)') {
        throw 'Supply a single-line test or lint command. Dependency installation belongs to --install.'
    }
}

function Get-FactoryProjectProfile {
    param($Config)
    $profile = Get-FactoryNestedValue $Config 'projectProfile'
    if ($null -eq $profile) { return $null }
    if ($profile.version -ne 1 -or $profile.stack -notin @('generic','laravel','wordpress') -or
        $profile.verification -notin @('ci','targeted') -or $profile.dependencies -notin @('auto','none') -or
        $profile.checks -isnot [array]) { throw 'Invalid projectProfile settings. See factory help init.' }
    if ((Get-FactoryNestedValue $profile 'installScripts' $false) -isnot [bool]) { throw 'projectProfile.installScripts must be true or false.' }
    if ($profile.verification -eq 'ci' -and ($profile.checks.Count -or
        (Get-FactoryPublicationMode $Config) -notin @('pr','pr-only'))) { throw 'CI-only verification requires PR delivery without local commands.' }
    foreach ($check in $profile.checks) { Assert-FactoryProjectCheck $check }
    return $profile
}

function Read-FactoryDependencyManifest {
    param([string]$Path)
    try { $document = [IO.File]::ReadAllText($Path) | ConvertFrom-Json -AsHashtable -NoEnumerate -DateKind String }
    catch { throw "Cannot prepare dependencies: '$Path' is not valid JSON." }
    if ($document -isnot [Collections.IDictionary]) { throw "Cannot prepare dependencies: '$Path' is not a JSON object." }
    return $document
}

function Resolve-FactoryDependencyPath {
    param([string]$Worktree, [string]$Value, [string]$Setting, [string]$Hint = "Use a directory inside the project such as '.vendor'.")

    # Composer expands ~, $VAR, %VAR% and {$key}. Accept only literal subdirectories.
    $relative = $Value.Replace('\', '/') -replace '^(?:\./)+', '' -replace '/$', ''
    $segments = $relative.Split('/')
    $device = @($segments -match '^(?:CON|PRN|AUX|NUL|(?:COM|LPT)[1-9\u00b9\u00b2\u00b3]) *(?:\.|$)')
    if ($device.Count) { $Hint = "'$($device[0])' is a reserved Windows device name. $Hint" }
    $unsafe = $device.Count -or @($segments -match '^$|^\.git$|[. ]$').Count -or $relative -match '[:~$%{}*?"<>|\x00-\x1f]'
    $path = if (-not $unsafe) { [IO.Path]::GetFullPath((Join-Path $Worktree $relative)) }
    if ($unsafe -or -not (Test-FactoryPathInsideRoot $path $Worktree)) {
        throw "Unsafe $Setting '$Value' in '$Worktree'. $Hint Nothing was installed."
    }
    return $path
}

function Get-FactoryComposerInstallerDirectories {
    param([string]$Worktree, $Extra)

    # composer/installers and the WordPress core installers place packages
    # outside vendor-dir. Return the fixed part of each configured path.
    # Call get_Keys(): .Keys returns the entry when JSON contains that name.
    if ($Extra -isnot [Collections.IDictionary]) { return }
    $hint = "Use a directory inside the project such as 'wp-content/plugins/{`$name}/'."
    $paths = $Extra['installer-paths']
    if ($paths -is [Collections.IDictionary]) {
        foreach ($value in $paths.get_Keys()) {
            $sample = $value
            foreach ($name in '{$name}', '{$vendor}', '{$type}') { $sample = $sample.Replace($name, 'package') }
            $null = Resolve-FactoryDependencyPath $Worktree $sample "Composer installer-paths entry '$value', resolved as" $hint
            $fixed = ($value.Replace('\', '/') -split '\{\$', 2)[0]
            if ($fixed -ne $value.Replace('\', '/')) { $fixed = $fixed.Substring(0, $fixed.LastIndexOf('/') + 1) }
            if ($fixed -in '', './') { $Worktree } else { Resolve-FactoryDependencyPath $Worktree $fixed 'Composer installer-paths entry' $hint }
        }
    }
    $core = $Extra['wordpress-install-dir']
    foreach ($value in @($(if ($core -is [Collections.IDictionary]) { $core.get_Values() } else { $core }) | Where-Object { $_ })) {
        Resolve-FactoryDependencyPath $Worktree $value 'Composer wordpress-install-dir' "Use a directory inside the project such as 'wordpress'."
    }
}

function Assert-FactoryComposerPackageNames {
    param([string]$Worktree, [string]$LockPath)

    # Composer appends the name from the lock file to vendor-dir without a check.
    $lock = Read-FactoryDependencyManifest $LockPath
    foreach ($package in @($lock['packages']) + @($lock['packages-dev'])) {
        if ($package -isnot [Collections.IDictionary]) { continue }
        $null = Resolve-FactoryDependencyPath $Worktree ([string]$package['name']) 'composer.lock package name' 'Recreate the lock file with Composer.'
    }
}

function Get-FactoryDependencyLink {
    param([string]$Worktree, [string[]]$Paths)

    # Return the first link on the way from the worktree to a destination.
    foreach ($path in $Paths) {
        $current = $Worktree
        foreach ($part in [IO.Path]::GetRelativePath($Worktree, $path).Split([IO.Path]::DirectorySeparatorChar)) {
            $current = Join-Path $current $part
            try { $attributes = [IO.File]::GetAttributes($current) }
            catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { break }
            if ($attributes -band [IO.FileAttributes]::ReparsePoint) { return $current }
        }
    }
    return ''
}

function Get-FactoryLinkType {
    param([string]$Path)

    # HardLink, SymbolicLink or Junction. A file counts as a hard link when it
    # has another name anywhere on the volume.
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item) { return [string]$item.LinkType }
    return ''
}

function Assert-FactoryDependencyLink {
    param([string]$Worktree, [string]$Link, [switch]$Installed)
    if ($Link -and $Installed) {
        throw "The package manager created the link '$Link' to a location outside '$Worktree', for example for a Composer path repository. Use a package from a registry or a directory inside the project, then retry."
    }
    if ($Link) {
        throw "Refusing to prepare dependencies in '$Worktree' through the link '$Link'. Stop a running preview or remove the link itself, then retry. Factory installs a separate copy in each worktree."
    }
}

function Assert-FactoryDependencyTree {
    param([string]$Worktree, [string[]]$Directories, [switch]$Installed)

    # Links between packages of one worktree are normal. A link to another
    # checkout would let the package manager write there.
    $pending = [Collections.Generic.Stack[string]]::new()
    foreach ($directory in $Directories) { $pending.Push($directory) }
    while ($pending.Count) {
        $directory = $pending.Pop()
        if (-not [IO.Directory]::Exists($directory)) { continue }
        foreach ($entry in [IO.DirectoryInfo]::new($directory).EnumerateFileSystemInfos()) {
            if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                $target = try { $entry.ResolveLinkTarget($true) } catch { $null }
                if (-not $target -or -not (Test-FactoryPathInsideRoot $target.FullName $Worktree) -or
                    (Get-FactoryDependencyLink $Worktree $target.FullName)) {
                    Assert-FactoryDependencyLink $Worktree $entry.FullName -Installed:$Installed
                }
            } elseif ($entry -is [IO.DirectoryInfo]) { $pending.Push($entry.FullName) }
        }
    }
}

function Get-FactoryNpmDirectories {
    param([string]$Worktree, [string]$LockPath)

    # npm also replaces node_modules in each workspace and linked package.
    $directories = [Collections.Generic.List[string]]::new()
    $directories.Add((Join-Path $Worktree 'node_modules'))
    $packages = (Read-FactoryDependencyManifest $LockPath)['packages']
    if ($packages -is [Collections.IDictionary]) {
        $hint = 'Each package must stay inside the project. Fix package.json and recreate the lock file.'
        $setting = "$(Split-Path $LockPath -Leaf) package path"
        # npm also installs in the target of a link, which needs no key of its own.
        $paths = @(foreach ($key in $packages.get_Keys()) {
            $key
            $package = $packages[$key]
            if ($package -is [Collections.IDictionary] -and $package.Contains('link') -and ($package['link'] -isnot [bool] -or $package['link'])) { [string]$package['resolved'] }
        }) | Where-Object { $_ } | ForEach-Object { $_.Replace('\', '/') }
        # Check the complete path. The location below ends at its first node_modules.
        foreach ($path in $paths) {
            if (@($path.Split('/') -match '^$|[. ]$|:').Count) { throw "Unsafe $setting '$path' in '$Worktree'. $hint Nothing was installed." }
        }
        $locations = @($paths -replace '(?:^|/)node_modules(?:/.*)?$', '' | Where-Object { $_ } | Sort-Object -Unique)
        foreach ($location in $locations) {
            $directories.Add((Join-Path (Resolve-FactoryDependencyPath $Worktree $location $setting $hint) 'node_modules'))
        }
    }
    return $directories.ToArray()
}

function Test-FactoryNpmInstallation {
    param([string]$Worktree, [string]$LockPath)

    # npm records what it installed in the format of package-lock.json.
    $recordPath = Join-Path $Worktree 'node_modules/.package-lock.json'
    if (-not [IO.File]::Exists($recordPath)) { return $false }
    try {
        $locked = (Read-FactoryDependencyManifest $LockPath)['packages']
        $installed = (Read-FactoryDependencyManifest $recordPath)['packages']
    } catch { return $false }
    if ($locked -isnot [Collections.IDictionary] -or $installed -isnot [Collections.IDictionary]) { return $false }
    foreach ($key in $installed.get_Keys()) { if (-not $locked.Contains($key)) { return $false } }
    foreach ($key in $locked.get_Keys()) {
        if (-not $key) { continue }
        if ($locked[$key] -isnot [Collections.IDictionary]) { return $false }
        # npm leaves out optional packages for other platforms.
        $optional = [bool]$locked[$key]['optional']
        if (-not $installed.Contains($key)) { if ($optional) { continue } else { return $false } }
        if ($installed[$key] -isnot [Collections.IDictionary]) { return $false }
        foreach ($name in 'version', 'resolved', 'integrity', 'link') {
            if ([string]$locked[$key][$name] -cne [string]$installed[$key][$name]) { return $false }
        }
        if (-not $optional -and -not [IO.Directory]::Exists((Join-Path $Worktree $key))) { return $false }
    }
    return $true
}

function Read-FactoryDependencyStamp {
    param([string]$Path, [bool]$Scripts)

    # ' no-scripts' marks packages whose scripts and plugins never ran. They are
    # not reusable after the operator turns scripts on.
    $text = if ([IO.File]::Exists($Path)) { [IO.File]::ReadAllText($Path).Trim() } else { '' }
    $marked = $text -clike '* no-scripts'
    return [pscustomobject]@{
        hash = $text -creplace ' no-scripts$', ''
        suffix = if ($marked) { ' no-scripts' } else { '' }
        reusable = $text -cne 'incomplete' -and -not ($Scripts -and $marked)
    }
}

function Set-FactoryDependencyIncomplete {
    param([string]$Worktree, [string]$StampPath)

    # Package metadata can match a lock although an installation stopped halfway
    # or a lifecycle script failed. This stamp disables the metadata comparison.
    if ([IO.Directory]::Exists((Split-Path $StampPath -Parent)) -and -not (Get-FactoryDependencyLink $Worktree $StampPath)) {
        [IO.File]::WriteAllText($StampPath, 'incomplete', $script:FactoryUtf8NoBom)
    }
}

function Test-FactoryNpmGitSource {
    param([string]$Value)

    # Accept only what npm cannot read as a Git source: versions, ranges, tags,
    # local paths and plain web addresses. 'user/name' means GitHub.
    if ($Value -notmatch '[/:]' -or $Value -match '^(?:file:|npm:|workspace:|~?/|\.|\\)') { return $false }
    if ($Value -notmatch '^https?://(?:[^/?#\s\\]*@)?([a-z0-9.-]+)(?::[0-9]*)?(/[^?#\s\\]*)?(?:[?#]\S*)?\z') { return $true }
    $location = ($Matches[1] -replace '^www\.', '') + $Matches[2]
    if ($location -notmatch '^(?:github\.com|gitlab\.com|bitbucket\.org|gist\.github\.com|git\.sr\.ht)(?:/|\z)') { return $false }
    # npm clones a repository address of these hosts, but downloads an archive.
    return $location -match '/\.|%2e' -or $location -notmatch ('^(?:github\.com/[^/]+/[^/]+/(?:archive|releases)/|gitlab\.com/.+/(?:-/|archive\.tar\.gz)|' +
        'bitbucket\.org/[^/]+/[^/]+/get/|gist\.github\.com/[^/]+/[^/]+/raw/|git\.sr\.ht/[^/]+/[^/]+/archive/)')
}

function Get-FactoryNpmGitPackages {
    param([string]$Name, $Package)

    # Name every package that a package.json, a lock file or an entry takes from
    # Git. Omit the address: it can contain a password. The path of a link is
    # checked with the destinations.
    foreach ($field in @('version') + @(if ($Package['link'] -isnot [bool] -or -not $Package['link']) { 'resolved' })) {
        if (Test-FactoryNpmGitSource ([string]$Package[$field])) { $Name }
    }
    foreach ($section in 'packages', 'dependencies', 'devDependencies', 'optionalDependencies', 'peerDependencies', 'overrides') {
        $entries = $Package[$section]
        if ($entries -isnot [Collections.IDictionary]) { continue }
        foreach ($key in $entries.get_Keys()) {
            $entry = $entries[$key]
            if ($entry -isnot [Collections.IDictionary]) {
                if (Test-FactoryNpmGitSource ([string]$entry)) { $key }
            } elseif ($section -eq 'overrides') { Get-FactoryNpmGitPackages $key @{overrides=$entry} } else { Get-FactoryNpmGitPackages $key $entry }
        }
    }
}

function Get-FactoryNpmManifests {
    param([string]$Worktree, [string[]]$Directories)
    foreach ($directory in $Directories) { [IO.Path]::GetRelativePath($Worktree, (Join-Path (Split-Path $directory -Parent) 'package.json')).Replace('\', '/') }
}

function Assert-FactoryNpmSources {
    param([string]$Worktree, [string[]]$Files)

    # For a Git package npm can start a second installation that runs scripts
    # despite --ignore-scripts. npm even fetches one that only package.json
    # names, before it reports that the lock file is out of date.
    foreach ($file in $Files) {
        $path = Join-Path $Worktree $file
        if (-not [IO.File]::Exists($path)) { continue }
        $found = @(Get-FactoryNpmGitPackages $file (Read-FactoryDependencyManifest $path))
        if ($found.Count) {
            throw "Refusing to install npm packages in '$Worktree': $file takes '$($found[0])' from Git. CI-only projects do not install packages from Git. Nothing was installed. Use a registry version or an archive address, or let an operator install by hand. Steps: docs/dev/PROJECT-CONFIG.md, 'Install scripts changed by a task'."
        }
    }
}

function Get-FactoryInstallDeclarations {
    param([string]$File, [string]$Json)

    # Map each declaration that makes an installation run code to its value.
    $found = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    $document = if ($Json.Trim()) { $Json.TrimStart([char]0xfeff) | ConvertFrom-Json -AsHashtable -NoEnumerate -DateKind String }
    if ($document -isnot [Collections.IDictionary]) { return $found }
    $name = ($File -split '/')[-1]
    if ($name -in 'package.json', 'composer.json' -and $document['scripts'] -is [Collections.IDictionary]) {
        foreach ($script in $document['scripts'].get_Keys()) { $found["$File script '$script'"] = ConvertTo-Json $document['scripts'][$script] -Depth 20 -Compress }
    }
    if ($name -eq 'composer.json') {
        # Without the setting, Composer allows every plugin for an older lock file.
        $settings = $document['config']
        $found["$File config.allow-plugins"] = if ($settings -is [Collections.IDictionary] -and $settings.Contains('allow-plugins')) { ConvertTo-Json $settings['allow-plugins'] -Depth 20 -Compress } else { '' }
    }
    if ($name -eq 'composer.lock') {
        # Composer reads a missing version as 1.1.0. Newer versions are all equal here.
        $api = [string]($document['plugin-api-version'] ?? '1.1.0')
        $version = if ($api -match '^[0-9]+\.[0-9]+\.[0-9]+\z') { $api -as [version] }
        $found["$File plugin-api-version below 2.2.0"] = if (-not $version -or $version -lt [version]'2.2.0') { $api } else { '' }
        foreach ($package in @($document['packages']) + @($document['packages-dev'])) {
            if ($package -and $package['type'] -in 'composer-plugin', 'composer-installer') { $found["$File plugin '$($package['name'])'"] = ConvertTo-Json $package -Depth 100 -Compress }
        }
    }
    if ($name -in 'package-lock.json', 'npm-shrinkwrap.json' -and $document['packages'] -is [Collections.IDictionary]) {
        foreach ($key in $document['packages'].get_Keys()) {
            $package = $document['packages'][$key]
            if ($key -and $package -is [Collections.IDictionary] -and $package['hasInstallScript']) { $found["$File install script of '$key'"] = "$($package['version'])|$($package['resolved'])|$($package['integrity'])" }
        }
    }
    return $found
}

function Get-FactoryInstallSettings {
    param([string]$Manager)

    # These settings matter without scripts too: a proxy receives the tokens of the operator.
    # auth.json can hold any Composer setting, not only credentials.
    if ($Manager -eq 'npm') { '.npmrc', '.yarnrc', '.yarnrc.yml' } else { 'auth.json' }
}

function Assert-FactoryCopiedSettings {
    param([string]$Worktree, $Config, [string]$RepositoryRoot, $Operations)

    # The operator can have Factory copy a settings file into each worktree. The
    # worker can edit that copy, and sync does not copy it again. Only the private
    # configuration decides which files are copies: a worker can change what Git
    # ignores and what the base contains. Return the files that match their source.
    $copies = @(Get-FactoryNestedValue $Config 'copyIgnoredFiles' @() | Where-Object { $_ })
    foreach ($operation in $Operations) {
        foreach ($file in @(Get-FactoryInstallSettings $operation.manager)) {
            $source = Join-Path $RepositoryRoot $file
            if (-not @($copies | Where-Object { Test-FactorySamePath (Join-Path $RepositoryRoot $_) $source }).Count) { continue }
            $path = Join-Path $Worktree $file
            $refusal = "Refusing to run '$($operation.displayCommand)' in '$Worktree'"
            # Through a link an edit of the copy also changes the source, so that both stay the same.
            foreach ($item in $path, $source) {
                $type = Get-FactoryLinkType $item
                if ($type) { throw "${refusal}: '$item' is a link ($type), not a separate file. An edit through a link also changes its target. Nothing was installed. Review '$source', replace the link with a regular file, then retry." }
            }
            $copy, $original = foreach ($item in $path, $source) { if ([IO.File]::Exists($item)) { Get-FactoryFileSha256 $item } else { '' } }
            if ($copy -cne $original) {
                throw "${refusal}: $file is not the same as '$source', from which Factory copies it. One of the two was changed or removed. Nothing was installed. Review both files, make them the same, then retry. If Git tracks $file, remove it from copyIgnoredFiles instead."
            }
            if ($copy) { $file }
        }
    }
}

function Assert-FactoryTaskInstallChanges {
    param([string]$Worktree, [string]$BaseRef, $Operations, [bool]$Scripts, [string[]]$CopiedFiles)

    # Factory installs outside the permission mode of the worker. Do not run
    # there what the task itself added or changed. Changes from the base are fine.
    $git = @('-C', $Worktree, '--no-replace-objects')
    $base = Invoke-FactoryNativeProcess git ($git + @('merge-base', 'HEAD', $BaseRef)) -TimeoutSeconds 30
    if ($base.exitCode) { throw "Cannot compare install scripts in '$Worktree' with '$BaseRef': $($base.output)" }
    foreach ($operation in $Operations) {
        $files = if ($operation.manager -eq 'composer') { 'composer.json', 'composer.lock' } else {
            $operation.lockFile
            Get-FactoryNpmManifests $Worktree $operation.directories
        }
        $changed = @(foreach ($file in @(Get-FactoryInstallSettings $operation.manager | Where-Object { $_ -notin $CopiedFiles })) {
            $path = Join-Path $Worktree $file
            $current = if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) }
            $read = Invoke-FactoryNativeProcess git ($git + @('show', "$($base.stdout.Trim()):$file")) -TimeoutSeconds 30
            $before = if (-not $read.exitCode) { $read.stdout.TrimStart([char]0xfeff) }
            if (($null -eq $current) -ne ($null -eq $before) -or
                "$current".Replace("`r`n", "`n").TrimEnd("`n") -cne "$before".Replace("`r`n", "`n").TrimEnd("`n")) { $file }
        }) + @(foreach ($file in @(if ($Scripts) { $files })) {
            $path = Join-Path $Worktree $file
            if (-not [IO.File]::Exists($path)) { continue }
            $current = Get-FactoryInstallDeclarations $file ([IO.File]::ReadAllText($path))
            # A file that is absent from the base has only new declarations.
            $read = Invoke-FactoryNativeProcess git ($git + @('show', "$($base.stdout.Trim()):$file")) -TimeoutSeconds 30
            $before = Get-FactoryInstallDeclarations $file $(if (-not $read.exitCode) { $read.stdout })
            foreach ($name in $current.get_Keys()) { if ($current[$name] -cne [string]$before[$name]) { $name } }
        })
        if ($changed.Count) {
            $list = ($changed | Select-Object -First 5) -join ', '
            if ($changed.Count -gt 5) { $list += " and $($changed.Count - 5) more" }
            throw "Refusing to run '$($operation.displayCommand)' in '$Worktree': this task changes code or settings that the installation can use: $list. Nothing was installed. An operator can review the change and install it by hand. Steps: docs/dev/PROJECT-CONFIG.md, 'Install scripts changed by a task'."
        }
    }
}

function Get-FactoryInstallVariables {
    param($Config)

    # The operator names further variables for the installers in the private configuration.
    if ($null -eq $Config -or $null -eq $Config.PSObject.Properties['installEnvironment']) { return }
    $invalid = "Invalid installEnvironment in the project configuration. Fix it with 'factory config edit'."
    if ($Config.installEnvironment -isnot [array]) { throw "$invalid It must be a list of variable names." }
    $protected = 'PATH', 'NODE_OPTIONS', 'NoDefaultCurrentDirectoryInExePath', 'COREPACK_ENV_FILE', 'COMPOSER', 'COMPOSER_VENDOR_DIR', 'COMPOSER_BIN_DIR',
        'npm_config_prefix', 'npm_config_node_options', 'npm_config_ignore_scripts', 'npm_config_allow_git', 'npm_config_script_shell', 'npm_config_git'
    foreach ($name in $Config.installEnvironment) {
        # Do not repeat the entry: it can be a complete assignment with a secret.
        if ($name -isnot [string] -or $name -notmatch '\A[^=\s*?\x00-\x1f]+\z') { throw "$invalid Each entry must be the name of one variable, without a value or wildcard." }
        # npm reads '-' and '_' in the name of a setting alike.
        if ($name.Replace('-', '_') -in $protected) { throw "$invalid Factory controls '$name' during an installation." }
        $name
    }
}

function Get-FactoryInstallEnvironment {
    param([string[]]$Names)

    # npm replaces ${NAME} in .npmrc, and a task can write that file. Pass only
    # what the installers need, so that no token of Factory can reach a server.
    $keep = 'SystemRoot', 'SystemDrive', 'windir', 'ComSpec', 'PATHEXT', 'OS', 'TEMP', 'TMP', 'NUMBER_OF_PROCESSORS',
        'PROCESSOR_ARCHITECTURE', 'PROCESSOR_ARCHITEW6432', 'APPDATA', 'LOCALAPPDATA', 'ProgramData', 'ALLUSERSPROFILE', 'USERPROFILE', 'HOME',
        'HOMEDRIVE', 'HOMEPATH', 'USERNAME', 'ProgramFiles', 'ProgramFiles(x86)', 'ProgramW6432', 'CommonProgramFiles',
        'CommonProgramFiles(x86)', 'CommonProgramW6432', 'COMPOSER_HOME', 'COMPOSER_CACHE_DIR', 'PHPRC', 'PHP_INI_SCAN_DIR',
        'NODE_EXTRA_CA_CERTS', 'SSL_CERT_FILE', 'SSL_CERT_DIR'
    $environment = @{}
    foreach ($entry in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
        # A proxy address can contain a password.
        $proxy = $entry.Key -in 'HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY' -and $entry.Value -notmatch '@'
        if ($entry.Key -notin $keep -and $entry.Key -notin $Names -and -not $proxy) { $environment[$entry.Key] = $null }
    }
    # cmd.exe would run an npm.cmd or composer.bat from the worktree first.
    # Relative PATH entries resolve there too.
    $environment.NoDefaultCurrentDirectoryInExePath = '1'
    $environment.PATH = @($env:PATH.Split([IO.Path]::PathSeparator) | Where-Object { [IO.Path]::IsPathFullyQualified($_.Trim('"')) }) -join [IO.Path]::PathSeparator
    # npm turns node-options of .npmrc into NODE_OPTIONS for its child processes.
    # The environment overrides .npmrc, but npm ignores an empty value there.
    $environment.npm_config_node_options = '--no-deprecation'
    # Corepack would read its settings from .corepack.env in the worktree.
    $environment.COREPACK_ENV_FILE = '0'
    return $environment
}

function Get-FactoryNpmPrefix {
    param([hashtable]$Environment)

    # npm.cmd runs the npm that it finds below the configured prefix. Read the
    # prefix of the operator where no .npmrc of a project applies.
    $query = $Environment.Clone()
    $query.Remove('npm_config_prefix')
    $run = Invoke-FactoryNativeProcess (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') @('/d', '/s', '/c', 'npm prefix --global') `
        -WorkingDirectory ([Environment]::SystemDirectory) -Environment $query -TimeoutSeconds 60 -KillProcessTreeOnTimeout
    $prefix = ([string]$run.stdout).Trim()
    if ($run.exitCode -or $prefix -match '[\r\n]' -or -not [IO.Path]::IsPathFullyQualified($prefix)) {
        throw "Cannot read the global npm prefix. Nothing was installed. Run 'npm prefix --global' outside a project and fix npm. Output: $(Get-FactoryBoundedTextTail $run.output 1024)"
    }
    return $prefix
}

function Sync-FactoryWorktreeDependencies {
    param(
        [Parameter(Mandatory = $true)][string]$Worktree,
        $Task = $null,
        [switch]$AllowTaskOwnedSession,
        [scriptblock]$Invoker = $null,
        [string]$LogDirectory = '',
        $Config = $null,
        [string]$BaseRef = '',
        # The checkout from which Factory copied the ignored files.
        [string]$RepositoryRoot = ''
    )

    $profile = Get-FactoryProjectProfile $Config
    if ($profile -and $profile.dependencies -eq 'none') { return @() }
    $installVariables = @(Get-FactoryInstallVariables $Config)
    $resolvedWorktree = [IO.Path]::GetFullPath($Worktree)
    if (-not (Test-Path -LiteralPath $resolvedWorktree -PathType Container)) {
        throw "Cannot install dependencies because worktree does not exist: $resolvedWorktree"
    }
    $operations = New-Object Collections.Generic.List[object]
    # With CI-only verification these packages serve Git hooks. No local check
    # would report an incomplete installation, so refuse instead of skipping.
    $strict = $profile -and $profile.verification -eq 'ci'
    # Unchanged install code can run a file or read a setting that the task
    # changed. Only the operator can turn that code on for a CI-only project.
    $scripts = -not $strict -or (Get-FactoryNestedValue $profile 'installScripts' $false)
    $newSuffix = if ($scripts) { '' } else { ' no-scripts' }
    $missingLock = "{0} declares dependencies but {1} is missing. Commit the lock file ('{2}' creates it), or set projectProfile.dependencies to none with 'factory config edit'. Worktree: "

    $composerManifest = Join-Path $resolvedWorktree "composer.json"
    $composerLock = Join-Path $resolvedWorktree "composer.lock"
    if (
        (Test-Path -LiteralPath $composerManifest -PathType Leaf) -and
        (Test-Path -LiteralPath $composerLock -PathType Leaf)
    ) {
        $manifest = Read-FactoryDependencyManifest $composerManifest
        $settings = $manifest['config']
        if ($settings -isnot [Collections.IDictionary]) { $settings = @{} }
        $vendor = [string]($settings['vendor-dir'] ?? 'vendor')
        $vendorPath = Resolve-FactoryDependencyPath $resolvedWorktree $vendor 'Composer vendor-dir'
        $bin = ([string]($settings['bin-dir'] ?? '{$vendor-dir}/bin')).Replace('{$vendor-dir}', $vendor.TrimEnd('/', '\'))
        $binPath = Resolve-FactoryDependencyPath $resolvedWorktree $bin 'Composer bin-dir'
        $installedJson = Join-Path $vendorPath 'composer/installed.json'
        $stampPath = Join-Path $vendorPath 'composer/.factory-composer-lock.sha256'
        $directories = @($vendorPath, $binPath) + @(if ($strict -and $scripts) { Get-FactoryComposerInstallerDirectories $resolvedWorktree $manifest['extra'] })
        $link = Get-FactoryDependencyLink $resolvedWorktree (@($stampPath, $installedJson) + $directories)
        if ($strict) { Assert-FactoryDependencyLink $resolvedWorktree $link }
        if ($strict) { Assert-FactoryComposerPackageNames $resolvedWorktree $composerLock }
        $lockHash = Get-FactoryFileSha256 -Path $composerLock
        $stamp = Read-FactoryDependencyStamp $stampPath $scripts
        $current = $stamp.reusable -and $stamp.hash -eq $lockHash -and (Test-Path -LiteralPath $installedJson -PathType Leaf)
        if (-not $current -and $stamp.reusable -and (Test-Path -LiteralPath $installedJson -PathType Leaf)) {
            try {
                $lockedPackages = Get-FactoryComposerPackageFingerprint -Path $composerLock
                $installedPackages = Get-FactoryComposerPackageFingerprint -Path $installedJson -Installed
                $current = $lockedPackages -and $lockedPackages -eq $installedPackages
                if ($current -and -not $link) {
                    [IO.File]::WriteAllText($stampPath, $lockHash + $stamp.suffix + [Environment]::NewLine, $script:FactoryUtf8NoBom)
                }
            } catch {
                # Missing or malformed metadata must never skip installation.
                $current = $false
            }
        }
        if (-not $current) {
            Assert-FactoryDependencyLink $resolvedWorktree $link
            $arguments = @('install', '--no-interaction', '--no-progress') + @(if (-not $scripts) { '--no-scripts', '--no-plugins' })
            $operations.Add([pscustomobject]@{
                manager = "composer"
                command = "composer"
                arguments = $arguments
                displayCommand = "composer $arguments"
                stampPath = $stampPath
                sourceHash = $lockHash + $newSuffix
                installedPath = $installedJson
                directories = $directories
            })
        }
    } elseif ($strict -and (Test-Path -LiteralPath $composerManifest -PathType Leaf)) {
        # Platform requirements such as php and ext-json need no installation.
        $manifest = Read-FactoryDependencyManifest $composerManifest
        $required = @(foreach ($name in 'require', 'require-dev') { if ($manifest[$name] -is [Collections.IDictionary]) { $manifest[$name].get_Keys() } })
        if (@($required | Where-Object { $_ -like '*/*' }).Count) { throw (($missingLock -f 'composer.json', 'composer.lock', 'composer update --no-install') + $resolvedWorktree) }
    }

    # npm ci reads npm-shrinkwrap.json instead of package-lock.json when both exist.
    $npmLockName = if ($strict -and (Test-Path -LiteralPath (Join-Path $resolvedWorktree 'npm-shrinkwrap.json'))) { 'npm-shrinkwrap.json' } else { 'package-lock.json' }
    $npmLock = Join-Path $resolvedWorktree $npmLockName
    $npmNeeded = Test-Path -LiteralPath $npmLock -PathType Leaf
    if ($strict) {
        $npmManifest = Join-Path $resolvedWorktree 'package.json'
        if (Test-Path -LiteralPath $npmManifest -PathType Leaf) {
            $manifest = Read-FactoryDependencyManifest $npmManifest
            $declared = @('dependencies', 'devDependencies', 'optionalDependencies', 'workspaces' | Where-Object { $manifest[$_] -and $manifest[$_].Count }).Count
            if ($declared -and -not $npmNeeded) { throw (($missingLock -f 'package.json', 'package-lock.json', 'npm install --package-lock-only') + $resolvedWorktree) }
            $npmNeeded = [bool]$declared
        } elseif ($npmNeeded) {
            # npm would search parent directories for a project to install.
            throw "'$npmLock' has no package.json next to it. Restore package.json or remove the lock file."
        }
    }
    if ($npmNeeded) {
        $nodeModules = Join-Path $resolvedWorktree "node_modules"
        $stampPath = Join-Path $nodeModules ".factory-package-lock.sha256"
        $directories = if ($strict) { @(Get-FactoryNpmDirectories $resolvedWorktree $npmLock) } else { @($nodeModules) }
        $link = Get-FactoryDependencyLink $resolvedWorktree (@($stampPath) + $directories)
        if ($strict) { Assert-FactoryDependencyLink $resolvedWorktree $link }
        $lockHash = Get-FactoryFileSha256 -Path $npmLock
        $stamp = Read-FactoryDependencyStamp $stampPath $scripts
        $current = $stamp.reusable -and $stamp.hash -eq $lockHash -and (Test-Path -LiteralPath $nodeModules -PathType Container)
        if (-not $current -and $stamp.reusable -and (Test-FactoryNpmInstallation $resolvedWorktree $npmLock)) {
            $current = $true
            if (-not $link) { [IO.File]::WriteAllText($stampPath, $lockHash + $stamp.suffix + [Environment]::NewLine, $script:FactoryUtf8NoBom) }
        }
        if (-not $current) {
            Assert-FactoryDependencyLink $resolvedWorktree $link
            if ($strict) { Assert-FactoryNpmSources $resolvedWorktree (@($npmLockName) + (Get-FactoryNpmManifests $resolvedWorktree $directories)) }
            $arguments = @('ci') + @(if (-not $scripts) { '--ignore-scripts' })
            $operations.Add([pscustomobject]@{
                manager = "npm"
                command = "npm"
                lockFile = $npmLockName
                arguments = $arguments
                displayCommand = "npm $arguments"
                stampPath = $stampPath
                sourceHash = $lockHash + $newSuffix
                installedPath = $nodeModules
                directories = $directories
            })
        }
    }

    if ($operations.Count -gt 0 -and (Test-FactoryTaskHasLiveSession -Task $Task) -and -not $AllowTaskOwnedSession) {
        $taskId = [string](Get-FactoryNestedValue -Target $Task -Name "id" -Default "unknown")
        throw "Refusing dependency installation in '$resolvedWorktree' because task '$taskId' has a live worker session. Install only as part of that task's sanctioned create or sync operation."
    }

    if ($strict) {
        $copied = @(if ($RepositoryRoot) { Assert-FactoryCopiedSettings $resolvedWorktree $Config $RepositoryRoot $operations })
        if ($BaseRef -and $operations.Count) { Assert-FactoryTaskInstallChanges $resolvedWorktree $BaseRef $operations $scripts $copied }
        foreach ($operation in $operations) { Assert-FactoryDependencyTree $resolvedWorktree $operation.directories }
    }

    $installEnvironment = Get-FactoryInstallEnvironment $installVariables
    if ($null -eq $Invoker -and @($operations | Where-Object manager -eq 'npm').Count) {
        $installEnvironment.npm_config_prefix = Get-FactoryNpmPrefix $installEnvironment
    }
    if ($strict) { $installEnvironment.npm_config_allow_git = 'none' }
    if (-not $scripts) {
        # Some npm versions run 'prepare' of a Git dependency despite --ignore-scripts,
        # and .npmrc can name the Git command.
        # A shell that does not exist stops such an installation with this name.
        $installEnvironment.npm_config_script_shell = Join-Path ([Environment]::SystemDirectory) 'factory-install-scripts-disabled'
        $installEnvironment.npm_config_git = 'git'
    }
    $results = New-Object Collections.Generic.List[object]
    foreach ($operation in $operations) {
        # Repeat this afterwards: npm ci replaces node_modules with the stamp.
        Set-FactoryDependencyIncomplete $resolvedWorktree $operation.stampPath
        $run = if ($null -ne $Invoker) {
            & $Invoker `
                -Command ([string]$operation.command) `
                -Arguments @($operation.arguments) `
                -WorkingDirectory $resolvedWorktree
        } else {
            Invoke-FactoryNativeProcess `
                -Command (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') `
                -Arguments @("/d", "/s", "/c", [string]$operation.displayCommand) `
                -WorkingDirectory $resolvedWorktree `
                -Environment $installEnvironment
        }
        Set-FactoryDependencyIncomplete $resolvedWorktree $operation.stampPath
        if ([int]$run.exitCode -ne 0) {
            $output = [string]$run.output
            $logRoot = if ($LogDirectory) { [IO.Path]::GetFullPath($LogDirectory) } else { Join-Path $resolvedWorktree '.factory-dependency-logs' }
            $logPath = ''
            $logFailure = ''
            try {
                New-Item -ItemType Directory -Path $logRoot -Force | Out-Null
                $logPath = Join-Path $logRoot ("dependency-$($operation.manager)-$([Guid]::NewGuid().ToString('N')).log")
                [IO.File]::WriteAllText($logPath, $output, $script:FactoryUtf8NoBom)
            } catch {
                $logPath = ''
                $logFailure = ' Full output could not be saved.'
            }
            $tail = Get-FactoryBoundedTextTail -Value $output -MaximumLength 6144 -OmissionMarker '[... earlier output omitted ...]'
            $diagnostics = @($tail -split '[\r\n]+' | Where-Object {
                $_ -match '(?i)Composer detected issues in your platform|Your Composer dependencies require|You are running|npm ERR!|(^|\s)(error|fatal)(:|\s)'
            } | Select-Object -Last 4)
            $detail = (@($diagnostics) + @($tail) -join [Environment]::NewLine).Trim()
            if ($detail.Length -gt 8192) { $detail = $detail.Substring(0, 8192) }
            $logReference = if ($logPath) { " Full output: $logPath." } else { $logFailure }
            throw "Dependency command failed in '$resolvedWorktree' (exit code $([int]$run.exitCode)): $($operation.displayCommand).$logReference If it needs another environment variable, such as a registry token, add the name to installEnvironment with 'factory config edit'. $detail"
        }
        if (-not (Test-Path -LiteralPath ([string]$operation.installedPath))) {
            throw "Dependency command succeeded but did not create '$($operation.installedPath)': $($operation.displayCommand)"
        }
        if ($strict) {
            Assert-FactoryDependencyLink $resolvedWorktree (Get-FactoryDependencyLink $resolvedWorktree (@($operation.stampPath) + $operation.directories)) -Installed
            Assert-FactoryDependencyTree $resolvedWorktree $operation.directories -Installed
        }
        $stampParent = Split-Path -Parent ([string]$operation.stampPath)
        if ($stampParent) { New-Item -ItemType Directory -Path $stampParent -Force | Out-Null }
        [IO.File]::WriteAllText(
            [string]$operation.stampPath,
            [string]$operation.sourceHash + [Environment]::NewLine,
            (New-Object Text.UTF8Encoding($false))
        )
        $results.Add([pscustomobject]@{
            manager = [string]$operation.manager
            command = [string]$operation.displayCommand
            installed = $true
        })
    }
    return @($results | ForEach-Object { $_ })
}

function Resolve-FactoryAsanaTaskUrl {
    param([Parameter(Mandatory = $true)][string]$Url)

    $trimmed = $Url.Trim()
    $uri = $null
    if (-not [Uri]::TryCreate($trimmed, [UriKind]::Absolute, [ref]$uri)) {
        throw "Invalid Asana task URL: $Url"
    }
    if ($uri.Scheme -notin @("http", "https") -or $uri.Host -ne "app.asana.com") {
        throw "Asana task URL must use app.asana.com."
    }
    if ($uri.UserInfo) { throw "Asana task URL must not contain credentials." }

    $path = $uri.AbsolutePath.TrimEnd('/')
    $taskId = ""
    if ($path -match '(?i)/task/(\d+)(?:/|$)') {
        $taskId = [string]$matches[1]
    } elseif ($path -match '^/0/\d+/(\d+)(?:/|$)') {
        $taskId = [string]$matches[1]
    }
    if (-not $taskId) {
        throw "Could not extract a numeric Asana task ID from '$Url'."
    }

    return [pscustomobject]@{
        source = "asana"
        taskId = $taskId
        canonicalUrl = "https://app.asana.com/0/0/$taskId"
        suppliedUrl = $trimmed
    }
}

function Get-FactoryInferredReviewCommands {
    param([string]$RepositoryRoot = "")

    if (-not $RepositoryRoot -or -not (Test-Path -LiteralPath $RepositoryRoot -PathType Container)) {
        return @()
    }
    $commands = New-Object Collections.Generic.List[string]
    if (Test-Path -LiteralPath (Join-Path $RepositoryRoot "composer.json") -PathType Leaf) {
        $commands.Add("composer install --no-interaction --no-progress")
    }
    if (Test-Path -LiteralPath (Join-Path $RepositoryRoot "package-lock.json") -PathType Leaf) {
        $commands.Add("npm ci")
    }
    if (Test-Path -LiteralPath (Join-Path $RepositoryRoot "vendor\bin\pint") -PathType Leaf) {
        $commands.Add("vendor/bin/pint --test")
    }
    if (Test-Path -LiteralPath (Join-Path $RepositoryRoot "artisan") -PathType Leaf) {
        $processes = [Math]::Max(1, [Math]::Min(5, [int][Math]::Ceiling([Environment]::ProcessorCount / 2.0)))
        $commands.Add("php artisan test --parallel --processes=$processes")
    }
    return @($commands.ToArray())
}

function Resolve-FactoryReviewCommands {
    param($InputValue = @(), $ConfigValue = @(), $SavedValue = @(), [string]$RepositoryRoot = "")

    $commands = @($InputValue | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ } | Where-Object { $_.Trim() })
    if ($commands.Count -eq 0) {
        $commands = @($ConfigValue | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ } | Where-Object { $_.Trim() })
    }
    if ($commands.Count -eq 0) {
        $commands = @($SavedValue | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ } | Where-Object { $_.Trim() })
    }
    if ($commands.Count -eq 0) {
        $commands = @(Get-FactoryInferredReviewCommands -RepositoryRoot $RepositoryRoot)
    }
    foreach ($command in $commands) {
        if ($command.Length -gt 4096 -or $command -match '[\r\n]') {
            throw "Review test commands must be single-line strings no longer than 4096 characters."
        }
    }
    return @($commands)
}

function Get-FactoryPublicationReadiness {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)]$State,
        [string]$RepositoryRoot = ""
    )

    $blockers = New-Object System.Collections.Generic.List[string]
    $mode = Get-FactoryPublicationMode $Config
    $profile = Get-FactoryProjectProfile $Config
    if ($mode -in @('local','pr-only') -or ($profile -and $mode -eq 'pr')) {
        if (-not (Get-FactoryNestedValue $Config 'developmentBranch')) { $blockers.Add('developmentBranch is not configured') }
        if ($mode -in @('local','pr-only') -and (Get-FactoryNestedValue $Config 'productionBranch')) {
            $blockers.Add("$mode does not support a production branch")
        }
        return [pscustomobject]@{
            ready = $blockers.Count -eq 0; blockers = @($blockers); developmentOnly = -not (Get-FactoryNestedValue $Config 'productionBranch')
            integrationTestCommands = @(); releaseTestCommands = @()
        }
    }
    if (-not [bool](Get-FactoryNestedValue -Target $Config -Name "autoPushDevelopment" -Default $false)) {
        $blockers.Add("autoPushDevelopment=false")
    }
    $developmentBranch = ([string](Get-FactoryNestedValue -Target $Config -Name "developmentBranch" -Default "")).Trim()
    $productionBranch = ([string](Get-FactoryNestedValue -Target $Config -Name "productionBranch" -Default "")).Trim()
    $developmentOnly = -not [bool]$productionBranch
    if (-not $developmentBranch) { $blockers.Add("developmentBranch is not configured") }
    if (-not $developmentOnly -and -not [bool](Get-FactoryNestedValue -Target $Config -Name "autoPromoteToProduction" -Default $false)) {
        $blockers.Add("autoPromoteToProduction=false")
    }
    if (-not $developmentOnly -and $developmentBranch.Equals($productionBranch, [StringComparison]::OrdinalIgnoreCase)) {
        $blockers.Add("developmentBranch and productionBranch must be different; leave productionBranch empty for development-only publication")
    }

    $productionMode = [string](Get-FactoryNestedValue -Target $Config -Name "productionMode" -Default "merge-develop")
    $allowsUnrelatedDevelopment = [bool](Get-FactoryNestedValue -Target $Config -Name "allowUnrelatedDevelopCommitsToProduction" -Default $false)
    if (-not $developmentOnly) {
        if ($productionMode -notin @("merge-develop", "task-only")) {
            $blockers.Add("productionMode '$productionMode' is unsupported")
        } elseif (($productionMode -eq "merge-develop") -ne $allowsUnrelatedDevelopment) {
            $blockers.Add("productionMode '$productionMode' conflicts with allowUnrelatedDevelopCommitsToProduction=$allowsUnrelatedDevelopment")
        }
    }

    if ($profile) { $RepositoryRoot = '' }
    $savedCommands = if (-not $profile) { Get-FactoryNestedValue -Target $State -Name "resolvedCommands" }
    $integrationCommands = @()
    $releaseCommands = @()
    try {
        $integrationCommands = @(Resolve-FactoryReviewCommands `
            -ConfigValue (Get-FactoryNestedValue -Target $Config -Name "integrationTestCommands" -Default @()) `
            -SavedValue (Get-FactoryNestedValue -Target $savedCommands -Name "integration" -Default @()) `
            -RepositoryRoot $RepositoryRoot)
        if ($profile) { foreach ($command in $integrationCommands) { Assert-FactoryProjectCheck $command } }
        if ($integrationCommands.Count -eq 0) {
            $blockers.Add("no trusted integration test commands are configured or saved")
        }
        if (-not $developmentOnly) {
            $releaseCommands = @(Resolve-FactoryReviewCommands `
                -ConfigValue (Get-FactoryNestedValue -Target $Config -Name "releaseTestCommands" -Default @()) `
                -SavedValue (Get-FactoryNestedValue -Target $savedCommands -Name "release" -Default @()) `
                -RepositoryRoot $RepositoryRoot)
            if ($profile) { foreach ($command in $releaseCommands) { Assert-FactoryProjectCheck $command } }
            if ($releaseCommands.Count -eq 0 -and $integrationCommands.Count -gt 0) {
                $releaseCommands = @($integrationCommands)
            }
        }
    } catch {
        $blockers.Add($_.Exception.Message)
    }

    return [pscustomobject]@{
        ready = ($blockers.Count -eq 0)
        blockers = @($blockers | ForEach-Object { $_ })
        developmentOnly = $developmentOnly
        integrationTestCommands = @($integrationCommands)
        releaseTestCommands = @($releaseCommands)
    }
}

function Test-FactoryTaskRequiresFreshReview {
    param([Parameter(Mandatory = $true)]$Task)

    foreach ($stageName in @("integration", "production")) {
        $stage = Get-FactoryNestedValue -Target $Task -Name $stageName
        if ([string](Get-FactoryNestedValue -Target $stage -Name "status" -Default "") -eq "failed") {
            return $true
        }
    }
    return $false
}

function Get-FactoryPublicSnapshotChecker {
    param([string]$Repository, [string]$Commit)

    if ($Commit -cnotmatch '^[0-9a-f]{40}$') { throw 'Public mirror requires an exact Git commit.' }
    $read = Invoke-FactoryNativeProcess git @('-C', $Repository, '--no-replace-objects', 'ls-tree',
        $Commit, '--', 'maintenance/public_snapshot.py') -TimeoutSeconds 20
    if ($read.exitCode) { throw 'Git could not inspect maintenance/public_snapshot.py for the Public mirror check.' }
    if (-not $read.stdout) { return '' }
    if ($read.stdout -cnotmatch '^100644 blob ([0-9a-f]{40})\tmaintenance/public_snapshot\.py$') {
        throw 'Restore maintenance/public_snapshot.py as a regular file before checking the Public mirror.'
    }
    return $Matches[1]
}

function Get-FactoryPythonPath {
    # Read the pin from this installation, never from a candidate worktree.
    $pin = Join-Path $PSScriptRoot '../maintenance/.python-version'
    $name = if ($IsWindows) { 'python.exe' } else { 'python3' }
    if (-not [IO.File]::Exists($pin)) {
        # Public packages omit the private maintenance tools.
        $app = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($app) { return $app.Source }
        throw "Public mirror validation requires Python 3.11 or newer. Make '$name' available on PATH."
    }

    $version = [version]([IO.File]::ReadAllText($pin).Trim())
    $series = $version.ToString(2)
    $alternate = if ($IsWindows) { 'py.exe' } else { "python$series" }
    $probe = 'import sys; print(sys.executable if sys.version.split()[0] == sys.argv[1] else "")'
    foreach ($command in $name, $alternate) {
        $app = Get-Command $command -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $app) { continue }
        $arguments = @('-I', '-S', '-X', 'utf8', '-c', $probe, $version.ToString())
        if ($command -eq 'py.exe') { $arguments = @("-$series") + $arguments }
        $result = Invoke-FactoryNativeProcess $app.Source $arguments -TimeoutSeconds 10 -KillProcessTreeOnTimeout
        if ($result.exitCode -eq 0 -and $result.stdout) { return $result.stdout }
    }
    throw "Factory maintenance requires Python $version. Install it or make it available on PATH."
}

function Get-FactoryGitleaksPath {
    # Resolve before entering the candidate repository. Never search its
    # working directory for a scanner or accept its scanner configuration.
    if ($env:GITLEAKS_BIN) {
        if (-not [IO.Path]::IsPathFullyQualified($env:GITLEAKS_BIN) -or -not [IO.File]::Exists($env:GITLEAKS_BIN)) {
            throw 'Gitleaks requires an absolute executable path in GITLEAKS_BIN.'
        }
        return $env:GITLEAKS_BIN
    }
    $name = if ($IsWindows) { 'gitleaks.exe' } else { 'gitleaks' }
    $app = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($app) { return $app.Source }
    # A running Windows scheduler may predate the WinGet PATH update.
    if ($IsWindows -and $env:LOCALAPPDATA) {
        $package = Join-Path $env:LOCALAPPDATA 'Microsoft/WinGet/Packages/Gitleaks.Gitleaks_Microsoft.Winget.Source_8wekyb3d8bbwe/gitleaks.exe'
        if ([IO.File]::Exists($package)) { return $package }
    }
    return ''
}

# Only a policy denial is a worker validation failure. All other failures
# require operator attention and must leave the worker's result retryable.
function Assert-FactoryPublicSnapshot {
    param([string]$Repository, [string]$BaseCommit, [string]$Commit)

    $trusted = Get-FactoryPublicSnapshotChecker $Repository $BaseCommit
    $candidate = Get-FactoryPublicSnapshotChecker $Repository $Commit
    if ($trusted -cne $candidate) {
        throw 'Restore maintenance/public_snapshot.py from the base commit. Changes to the Public mirror checker require a Factory incident or manual review outside task publication.'
    }
    if (-not $trusted) { return }
    $python = Get-FactoryPythonPath
    $scanner = Get-FactoryGitleaksPath
    # Run the base checker against the candidate policy and committed blobs.
    # Without a scanner we can still enforce the path and text rules.
    $loader = @'
from pathlib import Path
import json, os, re, runpy, subprocess, sys, tempfile, unicodedata

oid, commit, scanner = sys.argv[1:]
repo = Path.cwd()
findings = []

def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args], stderr=subprocess.PIPE)

def deny(reason):
    print(reason, file=sys.stderr)
    sys.exit(3)

def scan_with_locations(root, scanner):
    try:
        trusted_scan(root, scanner)
    except ValueError as error:
        if not str(error).startswith("Gitleaks flagged"):
            sys.exit(4)
        # The CI checker discards scanner output. Only after a denial, ask
        # for locations on the same export. Never forward a match or stderr.
        details = []
        try:
            paths = {p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file()}
            report = subprocess.run([scanner, "dir", str(root), "--no-banner", "--redact=100",
                                     "--ignore-gitleaks-allow", "--max-decode-depth=2", "--exit-code=64",
                                     "--report-format=json", "--report-path=-"], cwd=root.parent,
                                    env={k: v for k, v in os.environ.items() if not k.startswith("GITLEAKS_")},
                                    capture_output=True, timeout=30)
            if report.returncode == 64:
                for row in json.loads(report.stdout)[:40]:
                    path = (root / row["File"]).relative_to(root).as_posix()
                    line, rule = row["StartLine"], row["RuleID"]
                    if path in paths and type(line) is int and line > 0 and re.fullmatch(r"[a-z0-9_-]{1,80}", rule):
                        details.append(f"{path}:{line} {rule}")
        except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
            pass
        deny("Gitleaks flagged the export (redacted).\n" + "\n".join(details) if details else str(error))

def collect(path, data, rules):
    # The trusted checker decides whether the file passes. Expand only its
    # failures, using its own compiled rules and never printing matched text.
    try:
        check_text(path, data, rules)
        return
    except UnicodeDecodeError:
        findings.append(f"{path}:1 Invalid UTF-8.")
        return
    except ValueError as error:
        first = str(error)
    if first.startswith("Binary data or LFS pointer"):
        findings.append(f"{path}:1 Binary data or LFS pointer.")
        return
    before = len(findings)
    text = data.decode("utf-8-sig")
    notice = mirror["NOTICES"].get(path)
    if notice and text.splitlines().count(notice) == 1:
        text = text.replace(notice, "", 1)
    elif notice:
        findings.append(f"{path}:1 Required copyright notice missing or duplicated.")
    text = unicodedata.normalize("NFKC", text)
    for number, line in enumerate(text.split("\n"), 1):
        if any(unicodedata.category(c) in {"Cf", "Cc"} and c not in "\r\t" for c in line):
            findings.append(f"{path}:{number} Unexpected control character.")
        if path.endswith(".md") and mirror["DOC_ID"].search(line):
            findings.append(f"{path}:{number} Review session or commit identifier.")
        for host in re.findall(r"\bhttps?://([\w.-]+)", line.replace(r"\.", "."), re.I):
            if host.lower() not in mirror["PUBLIC_HOSTS"]:
                findings.append(f"{path}:{number} Unreviewed URL host.")
    for rule, pattern in rules:
        if pattern.search(path):
            findings.append(f"Filename denied by policy line {rule}.")
        for hit in pattern.finditer(text):
            number = text.count("\n", 0, hit.start()) + 1
            findings.append(f"{path}:{number} denied by policy line {rule}.")
    if len(findings) == before:
        findings.append(first)

with tempfile.TemporaryDirectory(prefix="factory-mirror-") as directory:
    checker = Path(directory) / "public_snapshot.py"
    checker.write_bytes(git("cat-file", "blob", oid))
    for name in ("public-files.txt", "publish-denylist.txt"):
        path = "maintenance/" + name
        if not git("ls-tree", commit, "--", path).startswith(b"100644 blob "):
            deny(f"Missing or unsafe mirror policy file: {path}.")
        (checker.parent / name).write_bytes(git("cat-file", "blob", commit + ":" + path))
    mirror = runpy.run_path(str(checker))
    build = mirror["build"]
    if scanner:
        trusted_scan = mirror["scan"]
        build.__globals__["scan"] = scan_with_locations
    try:
        build(repo, commit, scanner, check_only=not scanner)
    except ValueError as error:
        # A second pass only expands an existing denial. It can never turn
        # a failure into success, even if the checker's diagnostics change.
        first = str(error) if type(error) is ValueError else "Invalid public file encoding."
        try:
            check_text = mirror["check_text"]
            build.__globals__["check_text"] = collect
            build(repo, commit, None, check_only=True)
        except (ValueError, KeyError):
            deny(first)
        deny("\n".join(findings) or first)
'@
    $check = Invoke-FactoryNativeProcess $python @('-I', '-B', '-c', $loader, $trusted, $Commit, $scanner) `
        -WorkingDirectory $Repository -TimeoutSeconds 600 -KillProcessTreeOnTimeout
    if ($check.exitCode -eq 3) {
        $detail = [string]$check.stderr
        if ($detail.Length -gt 3500) { $detail = $detail.Substring(0, 3500) + '...' }
        throw [IO.InvalidDataException]::new("Public mirror snapshot validation failed: $detail")
    }
    if ($check.exitCode -eq 4) {
        throw 'Gitleaks could not scan the Public mirror export. Verify the scanner and retry.'
    }
    if ($check.exitCode) {
        throw "Public mirror check could not run (exit $($check.exitCode)). Verify Python, Git and the committed maintenance policy files."
    }
    [pscustomobject]@{
        command = 'gitleaks dir (Public mirror)'
        commit = $Commit
        status = if ($scanner) { 'passed' } else { 'skipped' }
        summary = if ($scanner) { 'Gitleaks passed on the public export.' }
                  else { 'Gitleaks unavailable. Paths and text passed. Scan deferred to CI.' }
    }
}

function Get-FactoryTaskCommitSeries {
    param(
        [Parameter(Mandatory = $true)][string]$Worktree,
        [Parameter(Mandatory = $true)][string]$Commit,
        [Parameter(Mandatory = $true)][string]$BaseRef
    )

    $baseRead = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $Worktree, 'merge-base', $BaseRef, $Commit) -TimeoutSeconds 20
    if ($baseRead.exitCode -ne 0) { throw "Cannot find the task base shared by '$BaseRef' and '$Commit'." }
    $baseCommit = ([string]$baseRead.stdout).Trim()
    if ($baseCommit -cnotmatch '^[a-f0-9]{40}$' -or $baseCommit -ceq $Commit) {
        throw "Task branch contains no commits above '$BaseRef'."
    }
    $history = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $Worktree, 'rev-list', '--reverse', '--parents', "$baseCommit..$Commit") -TimeoutSeconds 20
    if ($history.exitCode -ne 0) { throw "Cannot read task commits above '$baseCommit'." }
    $commits = New-Object 'Collections.Generic.List[string]'
    $expectedParent = $baseCommit
    foreach ($line in @(([string]$history.stdout) -split "`r?`n" | Where-Object { $_ })) {
        $parts = @($line.Trim() -split '\s+')
        if ($parts.Count -ne 2 -or $parts[1] -cne $expectedParent) {
            throw "Task history from '$baseCommit' to '$Commit' is not a linear series of single-parent commits."
        }
        $commits.Add([string]$parts[0])
        $expectedParent = [string]$parts[0]
    }
    if ($commits.Count -eq 0 -or $expectedParent -cne $Commit) {
        throw "Task history does not end at '$Commit'."
    }
    return [pscustomobject]@{
        baseCommit = $baseCommit
        commits = $commits.ToArray()
        head = $Commit
    }
}

function Test-FactoryCiReworkAtPrHead {
    param($Task)

    $pr = Get-FactoryNestedValue $Task 'pr'
    return (
        (Get-FactoryNestedValue $Task 'reworkRequestedAt') -and
        [string](Get-FactoryNestedValue $Task 'reworkCause') -eq 'pr-ci-failure' -and
        [string](Get-FactoryNestedValue $Task 'publicationMode') -eq 'pr' -and
        [string](Get-FactoryNestedValue $pr 'status') -eq 'open' -and
        [string](Get-FactoryNestedValue $pr 'commit') -ceq [string]$Task.commit
    )
}

function Test-FactoryReworkRetainsHistory {
    param(
        [Parameter(Mandatory = $true)]$Task,
        [Parameter(Mandatory = $true)]$Series
    )

    $worktree = [string]$Task.worktree
    $retainedCommit = [string]$Task.commit
    $previousResult = Get-FactoryNestedValue $Task 'workerResult'
    $retainedBase = [string](Get-FactoryNestedValue $previousResult 'baseCommit')
    if ([string](Get-FactoryNestedValue $previousResult 'commit') -cne $retainedCommit -or -not $retainedBase) {
        $retainedBase = [string]$Series.baseCommit
    }
    try {
        $retained = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $retainedCommit -BaseRef $retainedBase
    } catch {
        return $false
    }
    if ($Series.commits.Count -lt $retained.commits.Count) { return $false }
    if ($Series.commits.Count -eq $retained.commits.Count) {
        # CI rework may report the unchanged PR head. After a base advance,
        # require the same validated series and prove every replay below.
        if ($Series.baseCommit -ceq $retained.baseCommit -or
            -not (Test-FactoryCiReworkAtPrHead $Task) -or
            [string](Get-FactoryNestedValue $previousResult 'status') -ne 'completed' -or
            [string](Get-FactoryNestedValue $previousResult 'commit') -cne $retainedCommit -or
            [string](Get-FactoryNestedValue $previousResult 'baseCommit') -cne $retained.baseCommit) {
            return $false
        }
    }
    if ($Series.baseCommit -ceq $retained.baseCommit) {
        return $Series.commits[$retained.commits.Count - 1] -ceq $retainedCommit
    }

    $oldParent = [string]$retained.baseCommit
    $newParent = [string]$Series.baseCommit
    $baseAncestry = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $worktree, 'merge-base', '--is-ancestor', $oldParent, $newParent) -TimeoutSeconds 10
    if ($baseAncestry.exitCode -ne 0) { return $false }
    # Replay each retained change onto its new parent and compare exact trees.
    # Comparing every intermediate tree preserves commit order even when the final trees match.
    for ($i = 0; $i -lt $retained.commits.Count; $i++) {
        $oldCommit = $retained.commits[$i]
        $newCommit = $Series.commits[$i]
        $replay = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $worktree, 'merge-tree', '--write-tree', '--merge-base', $oldParent, $newParent, $oldCommit) -TimeoutSeconds 20
        if ($replay.exitCode -ne 0) { return $false }
        $replayedTree = ([string]$replay.stdout).Split("`n", 2)[0].Trim()
        $tree = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $worktree, 'rev-parse', "$newCommit^{tree}") -TimeoutSeconds 10
        if ($tree.exitCode -ne 0 -or ([string]$tree.stdout).Trim() -cne $replayedTree) { return $false }
        $oldParent = $oldCommit
        $newParent = $newCommit
    }
    return $true
}

function Get-FactoryChangedFiles {
    param(
        [Parameter(Mandatory = $true)][string]$Worktree,
        [Parameter(Mandatory = $true)][string]$Commit,
        [string]$BaseCommit = ''
    )

    if (-not $BaseCommit) {
        $baseRead = Invoke-FactoryNativeProcess -Command git -Arguments @('-C', $Worktree, 'rev-parse', "$Commit^") -TimeoutSeconds 10
        if ($baseRead.exitCode -ne 0) { throw "Cannot resolve parent of '$Commit'." }
        $BaseCommit = ([string]$baseRead.stdout).Trim()
    }
    return @(
        & git -C $Worktree diff --no-renames --name-only $BaseCommit $Commit -- 2>$null |
            Where-Object { $_ } |
            Sort-Object -Unique
    )
}

function Test-FactoryReworkBaseConflict {
    param([string]$Worktree, [string]$RetainedCommit, [string]$BaseCommit)

    if ($RetainedCommit -cnotmatch '^[a-f0-9]{40}$') { return $false }
    try {
        $retained = Get-FactoryTaskCommitSeries -Worktree $Worktree -Commit $RetainedCommit -BaseRef $BaseCommit
    } catch {
        return $false
    }
    if ($retained.baseCommit -ceq $BaseCommit) { return $false }
    $replay = Invoke-FactoryNativeProcess -Command git -Arguments @(
        '-C', $Worktree, 'merge-tree', '--write-tree', '--merge-base', ([string]$retained.baseCommit), $BaseCommit, $RetainedCommit
    ) -TimeoutSeconds 20
    return $replay.exitCode -eq 1 -and [string]$replay.stdout -match '(?m)^CONFLICT '
}

function Get-FactoryConflictDiffPaths {
    param([string]$Worktree, [string]$From, [string]$To)

    # Match the name-only format used for syncConflict and changedFiles.
    # Git can quote paths, so passing those names back as pathspecs is unsafe.
    $comparison = Invoke-FactoryNativeProcess -Command git -Arguments @(
        '-C', $Worktree, 'diff', '--name-only', '--no-renames', '--no-ext-diff',
        '--ignore-submodules=none', $From, $To, '--'
    ) -TimeoutSeconds 20
    if ($comparison.exitCode -ne 0) { throw "Cannot compare conflict recovery trees '$From' and '$To'." }
    return @(([string]$comparison.stdout) -split "`r?`n" | Where-Object { $_ })
}

function Get-FactoryUnexplainedConflictRecoveryFiles {
    param(
        [string]$Worktree,
        [string]$PreviousBaseCommit,
        [string]$BaseCommit,
        [string[]]$Commits,
        [string[]]$PreviousCommits,
        [string[]]$PreviousFiles,
        [string[]]$DerivedFiles
    )

    $previousHead = [string]$PreviousCommits[-1]
    $replacementHead = [string]$Commits[-1]
    $missing = @($PreviousFiles | Where-Object { $DerivedFiles -cnotcontains $_ })
    if ($missing.Count -eq 0) { return @() }
    # Exclude exact task results already absorbed by the new development base.
    $changedSinceTask = @(Get-FactoryConflictDiffPaths $Worktree $previousHead $replacementHead)
    $missing = @($missing | Where-Object { $changedSinceTask -ccontains $_ })
    if ($missing.Count -eq 0) { return @() }

    $changedByCommit = @{}
    $messages = @{}
    $operations = New-Object 'Collections.Generic.List[object]'
    $reverts = New-Object 'Collections.Generic.List[object]'
    if ($PreviousBaseCommit -cne $BaseCommit) {
        # Follow development renames before applying the replacement series' operations.
        # A deletion on development alone does not show that the task edit was preserved.
        $baseDiff = Invoke-FactoryNativeProcess -Command git -Arguments @(
            '-C', $Worktree, 'diff', '--name-status', '-M', '--diff-filter=R', $PreviousBaseCommit, $BaseCommit, '--'
        ) -TimeoutSeconds 20
        if ($baseDiff.exitCode -ne 0) { throw "Cannot inspect renames between task bases '$PreviousBaseCommit' and '$BaseCommit'." }
        foreach ($line in ([string]$baseDiff.stdout -split "`r?`n")) {
            $parts = @($line -split "`t")
            if ($parts.Count -eq 3 -and $parts[0] -match '^R\d{3}$') {
                $operations.Add([pscustomobject]@{ kind = 'rename'; old = $parts[1]; new = $parts[2] })
            }
        }
    }
    foreach ($commit in $Commits) {
        $diff = Invoke-FactoryNativeProcess -Command git -Arguments @(
            '-C', $Worktree, 'show', '--format=', '--name-status', '-M', $commit, '--'
        ) -TimeoutSeconds 20
        if ($diff.exitCode -ne 0) { throw "Cannot inspect task commit '$commit'." }
        $paths = New-Object 'Collections.Generic.List[string]'
        foreach ($line in @(([string]$diff.stdout) -split "`r?`n" | Where-Object { $_ })) {
            $parts = @($line -split "`t")
            if ($parts.Count -eq 3 -and $parts[0] -match '^R\d{3}$') {
                $paths.Add($parts[1])
                $paths.Add($parts[2])
                $operations.Add([pscustomobject]@{ kind = 'rename'; old = $parts[1]; new = $parts[2] })
            } elseif ($parts.Count -eq 2) {
                $paths.Add($parts[1])
                if ($parts[0] -ceq 'D') {
                    $operations.Add([pscustomobject]@{ kind = 'delete'; path = $parts[1] })
                }
            }
        }
        $changedByCommit[$commit] = $paths.ToArray()

        $message = Invoke-FactoryNativeProcess -Command git -Arguments @(
            '-C', $Worktree, 'show', '-s', '--format=%B', $commit
        ) -TimeoutSeconds 10
        if ($message.exitCode -ne 0) { throw "Cannot inspect task commit '$commit'." }
        $messages[$commit] = [string]$message.stdout
        $reference = [regex]::Match([string]$message.stdout, '(?m)^This reverts commit ([a-fA-F0-9]{7,40})(?![a-fA-F0-9])')
        if ($reference.Success) {
            $reverts.Add([pscustomobject]@{ commit = $commit; reference = $reference.Groups[1].Value })
        }
    }

    $previousChanged = @{}
    $previousSubjects = @{}
    foreach ($commit in $PreviousCommits) {
        $diff = Invoke-FactoryNativeProcess -Command git -Arguments @(
            '-C', $Worktree, 'show', '--format=', '--name-status', '-M', $commit, '--'
        ) -TimeoutSeconds 20
        $subject = Invoke-FactoryNativeProcess -Command git -Arguments @(
            '-C', $Worktree, 'show', '-s', '--format=%s', $commit
        ) -TimeoutSeconds 10
        if ($diff.exitCode -ne 0 -or $subject.exitCode -ne 0) { throw "Cannot inspect retained task commit '$commit'." }
        $paths = New-Object 'Collections.Generic.List[string]'
        foreach ($line in @(([string]$diff.stdout) -split "`r?`n" | Where-Object { $_ })) {
            $parts = @($line -split "`t")
            if ($parts.Count -eq 3 -and $parts[0] -match '^R\d{3}$') {
                $paths.Add($parts[1]); $paths.Add($parts[2])
            } elseif ($parts.Count -eq 2) { $paths.Add($parts[1]) }
        }
        $previousChanged[$commit] = $paths.ToArray()
        $previousSubjects[$commit] = ([string]$subject.stdout).Trim()
    }

    $revertedPaths = New-Object 'Collections.Generic.List[string]'
    foreach ($revert in $reverts) {
        $resolved = Invoke-FactoryNativeProcess -Command git -Arguments @(
            '-C', $Worktree, 'rev-parse', '--verify', "$($revert.reference)^{commit}"
        ) -TimeoutSeconds 10
        if ($resolved.exitCode -ne 0) { continue }
        $target = ([string]$resolved.stdout).Trim()
        $targetIndex = [Array]::IndexOf($Commits, $target)
        if ($targetIndex -lt 0 -or $targetIndex -ge [Array]::IndexOf($Commits, [string]$revert.commit)) { continue }
        $targetMessage = [string]$messages[$target]
        $provenance = [regex]::Match($targetMessage, '(?im)^\(cherry picked from commit ([a-fA-F0-9]{40})\)\s*$')
        $original = ''
        if ($provenance.Success) {
            $candidate = $provenance.Groups[1].Value.ToLowerInvariant()
            if ($PreviousCommits -ccontains $candidate) { $original = $candidate }
        } else {
            $targetSubject = @($targetMessage -split "`r?`n")[0]
            $sameSubject = @($PreviousCommits | Where-Object { [string]$previousSubjects[$_] -ceq $targetSubject })
            if ($sameSubject.Count -eq 1) { $original = [string]$sameSubject[0] }
        }
        foreach ($path in $missing) {
            if ($changedByCommit[$target] -ccontains $path -and
                $changedByCommit[[string]$revert.commit] -ccontains $path) {
                $revertedPaths.Add($path)
            } elseif ($original -and $previousChanged[$original] -ccontains $path) {
                # The replay kept develop's side, so neither replay nor revert
                # mentions this old-series path. Its derived net diff is zero.
                $revertedPaths.Add($path)
            }
        }
    }

    return @($missing | Where-Object {
        $path = $_
        if ($revertedPaths -ccontains $path) { return $false }
        $destination = $path
        $deleted = $false
        foreach ($operation in $operations) {
            if ($operation.kind -eq 'rename' -and [string]$operation.old -ceq $destination) {
                $destination = [string]$operation.new
            } elseif ($operation.kind -eq 'delete' -and [string]$operation.path -ceq $destination) {
                $deleted = $true
            }
        }
        -not $deleted -and ($destination -ceq $path -or $DerivedFiles -cnotcontains $destination)
    })
}

function Get-FactoryLaterReworkConflicts {
    param([string]$Worktree, $PreviousSeries, [string]$BaseCommit, [string[]]$RecordedPaths)

    # Prepare aborts at the first conflict. Find that stop in the retained
    # prefixes, then check the net task change against the same development
    # base. Later edits can remove the first conflict from the final tree.
    $foundStop = $false
    foreach ($commit in $PreviousSeries.commits) {
        if ($foundStop -and $commit -cne $PreviousSeries.head) { continue }
        # Match the Git-quoted names in syncConflict and changedFiles.
        $probe = Invoke-FactoryNativeProcess -Command git -Arguments @(
            '-C', $Worktree, 'merge-tree', '--write-tree', '--name-only', '--no-messages',
            '--merge-base', $PreviousSeries.baseCommit, $BaseCommit, $commit
        ) -TimeoutSeconds 20
        if ($probe.exitCode -eq 0) { continue }
        $tree, $paths = ([string]$probe.stdout) -split "`r?`n"
        if ($probe.exitCode -ne 1 -or $tree -cnotmatch '^[a-f0-9]{40}$') { return }
        if ($foundStop) { return $paths }
        if (-not ($paths | Where-Object { $RecordedPaths -ccontains $_ })) { return }
        $foundStop = $true
    }
}

function Assert-FactoryReworkConflictFiles {
    param($Task, $Series, [string[]]$DerivedFiles, $UnrecordedConflict, $Config)

    $worktree = [string]$Task.worktree
    $retainedCommit = [string]$Task.commit
    $baseCommit = [string]$Series.baseCommit
    $reworkRequestedAt = [string](Get-FactoryNestedValue $Task 'reworkRequestedAt')
    $previousResult = Get-FactoryNestedValue -Target $Task -Name 'workerResult'
    $previousFiles = @((Get-FactoryNestedValue -Target $previousResult -Name 'changedFiles' -Default @()) | ForEach-Object { [string]$_ })
    $previousSeriesHead = $retainedCommit
    $previousSeries = $null
    if ($null -ne $UnrecordedConflict) {
        $previousSeriesHead = [string]$UnrecordedConflict.unrecordedHead
        $previousSeries = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $previousSeriesHead -BaseRef ([string]$UnrecordedConflict.baseCommit)
        $previousFiles = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $previousSeriesHead -BaseCommit ([string]$previousSeries.baseCommit))
    } elseif ([string](Get-FactoryNestedValue -Target $previousResult -Name 'status') -cne 'completed' -or
        [string](Get-FactoryNestedValue -Target $previousResult -Name 'commit') -cne $retainedCommit -or
        $previousFiles.Count -eq 0) {
        $oldSeries = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $retainedCommit -BaseRef $baseCommit
        $previousFiles = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $retainedCommit -BaseCommit ([string]$oldSeries.baseCommit))
        # A blocked question can replace workerResult after the worker
        # has committed more work. Find the last retained descendant of
        # task.commit before rework, even if a later reset is the newest
        # reflog entry. Only a linear descendant on the old base counts.
        $reflog = Invoke-FactoryNativeProcess -Command git -Arguments @(
            '-C', $worktree, 'log', '-g', '--format=%H',
            "--before=$reworkRequestedAt", "refs/heads/$([string]$Task.branch)"
        ) -TimeoutSeconds 20
        if ($reflog.exitCode -ne 0) { throw 'Cannot inspect retained task branch history.' }
        foreach ($candidate in @(([string]$reflog.stdout) -split "`r?`n" | Where-Object { $_ })) {
            if ($candidate -cnotmatch '^[a-fA-F0-9]{40}$' -or $candidate -ceq $retainedCommit) { continue }
            $oldAncestry = Invoke-FactoryNativeProcess -Command git -Arguments @(
                '-C', $worktree, 'merge-base', '--is-ancestor', $retainedCommit, $candidate
            ) -TimeoutSeconds 10
            if ($oldAncestry.exitCode -ne 0) { continue }
            $retainedSeries = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $candidate -BaseRef ([string]$oldSeries.baseCommit)
            if ([string]$retainedSeries.baseCommit -cne [string]$oldSeries.baseCommit) { continue }
            $retainedFiles = @(Get-FactoryChangedFiles -Worktree $worktree -Commit $candidate -BaseCommit ([string]$oldSeries.baseCommit))
            $previousFiles = @($previousFiles + $retainedFiles)
            $previousSeriesHead = $candidate
            break
        }
    }
    if ($previousFiles.Count -eq 0) {
        throw 'Conflict recovery dropped a task-changed file.'
    }
    if ($null -eq $previousSeries) {
        $previousSeries = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $previousSeriesHead -BaseRef $baseCommit
    }
    $unexplainedFiles = @(Get-FactoryUnexplainedConflictRecoveryFiles `
        -Worktree $worktree `
        -PreviousBaseCommit ([string]$previousSeries.baseCommit) `
        -BaseCommit $baseCommit `
        -Commits @($Series.commits) `
        -PreviousCommits @($previousSeries.commits) `
        -PreviousFiles $previousFiles `
        -DerivedFiles $derivedFiles)
    if (-not $unexplainedFiles.Count) { return }

    # A recorded conflict can explain an omitted hunk, but cannot by itself
    # justify replacing the entire task with unrelated work.
    $conflict = Get-FactoryReworkSyncConflict -Task $Task -Config $Config
    if ($unexplainedFiles.Count -eq $previousFiles.Count -or
        $null -eq $conflict -or $conflict.baseCommit -cne $baseCommit) {
        throw 'Conflict recovery dropped a task-changed file.'
    }
    $baseChanges = @(Get-FactoryConflictDiffPaths $worktree $previousSeries.baseCommit $baseCommit)
    $replacementChanges = @(Get-FactoryConflictDiffPaths $worktree $baseCommit $Series.head)
    $laterConflicts = $null
    foreach ($path in $unexplainedFiles) {
        if ($baseChanges -cnotcontains $path -or $replacementChanges -ccontains $path) {
            throw 'Conflict recovery dropped a task-changed file.'
        }
        if ($conflict.conflicts -ccontains $path) { continue }

        if ($null -eq $laterConflicts) {
            $laterConflicts = @(Get-FactoryLaterReworkConflicts $worktree $previousSeries $baseCommit $conflict.conflicts)
        }
        if ($laterConflicts -cnotcontains $path) {
            throw 'Conflict recovery dropped a task-changed file.'
        }
    }
    # Only paths that needed this exception belong in the review evidence.
    return $unexplainedFiles | Sort-Object -CaseSensitive -Unique
}

function Get-FactoryCommitSizePolicy {
    param($Config)

    $settings = Get-FactoryNestedValue $Config 'commitSize'
    return [pscustomobject]@{
        target = [int](Get-FactoryNestedValue $settings 'target' 250)
        limit = [int](Get-FactoryNestedValue $settings 'limit' 300)
        enforce = (Get-FactoryNestedValue $settings 'enforce' $true) -ne $false
        excludeGlobs = @('*.lock', 'package-lock.json', 'pnpm-lock.yaml', 'yarn.lock') +
            @(Get-FactoryNestedValue $settings 'excludeGlobs' @() | Where-Object { $_ })
    }
}

function Get-FactoryTaskCommitSizes {
    param(
        [Parameter(Mandatory = $true)][string]$Worktree,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Commits,
        $Policy = (Get-FactoryCommitSizePolicy)
    )

    $exclusions = @($Policy.excludeGlobs | ForEach-Object {
        $glob = ([string]$_).Replace('\', '/')
        [pscustomobject]@{ fullPath = $glob.Contains('/'); pattern = [WildcardPattern]::new($glob) }
    })
    return @($Commits | ForEach-Object {
        $commit = [string]$_
        $diff = Invoke-FactoryNativeProcess -Command git -Arguments @(
            '-C', $Worktree, 'diff-tree', '--root', '--no-commit-id', '--numstat', '-z', '-r',
            '--no-renames', '--no-ext-diff', '--no-textconv', $commit, '--'
        ) -TimeoutSeconds 20
        if ($diff.exitCode -ne 0) { throw "Cannot measure task commit '$commit'." }
        $added = 0
        $deleted = 0
        $binaryFiles = 0
        $measured = 0
        foreach ($entry in ([string]$diff.stdout).Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
            $insertions, $deletions, $path = $entry -split "`t", 3
            if ($insertions -eq '-') {
                $binaryFiles++
                continue
            }
            $added += [int]$insertions
            $deleted += [int]$deletions
            $name = $path.Substring($path.LastIndexOf('/') + 1)
            $excluded = $false
            foreach ($exclusion in $exclusions) {
                $candidate = if ($exclusion.fullPath) { $path } else { $name }
                if ($exclusion.pattern.IsMatch($candidate)) { $excluded = $true; break }
            }
            if (-not $excluded) { $measured += [int]$insertions + [int]$deletions }
        }
        [pscustomobject]@{
            commit = $commit
            added = $added
            deleted = $deleted
            changed = $added + $deleted
            measured = $measured
            binaryFiles = $binaryFiles
            aboveTarget = $measured -gt $Policy.target
            aboveLimit = $measured -gt $Policy.limit
        }
    })
}

function Get-FactoryRetainedCommitSizes {
    param($Task)

    if ($null -ne $Task.PSObject.Properties['retainedCommitSizes']) { return $Task.retainedCommitSizes }
    return Get-FactoryNestedValue (Get-FactoryNestedValue $Task 'workerResult') 'commitSizes' @()
}

function Get-FactoryCommitOversizeReasons {
    param($Report)

    $reasons = @{}
    foreach ($note in @(Get-FactoryNestedValue $Report 'commitNotes' @())) {
        $commit = Get-FactoryNestedValue $note 'commit'
        $reason = Get-FactoryNestedValue $note 'oversizeReason'
        if ($commit -isnot [string] -or $commit -notmatch '^[a-f0-9]{40}$' -or $reason -isnot [string]) { continue }
        $reason = $reason.Trim()
        if ($reason.Length -ge 20 -and $reason.Length -le 500) { $reasons[$commit] = $reason }
    }
    return $reasons
}

function Get-FactoryCommitSizeResult {
    param($Task, $Series, $Policy, $Report, [hashtable]$RetainedReplays = @{})

    $worktree = [string]$Task.worktree
    $retained = [string]$Task.commit
    $verification = Get-FactoryNestedValue $Task 'verificationSync'
    $preparedRetained = [string](Get-FactoryNestedValue $verification 'retainedCommit')
    $hasPreparation = [string](Get-FactoryNestedValue $verification 'baseCommit') -ceq $Series.baseCommit -and
        ($Series.commits -ccontains $preparedRetained -or $Series.baseCommit -ceq $preparedRetained) -and
        [string](Get-FactoryNestedValue $verification 'previousRetainedCommit') -ceq $retained

    $known = @{}
    $previousSizes = @(Get-FactoryRetainedCommitSizes $Task)
    foreach ($size in $previousSizes) { $known[[string]$size.commit] = $size }
    if ($hasPreparation) {
        foreach ($size in @(Get-FactoryNestedValue $verification 'commitSizes' @())) { $known[[string]$size.commit] = $size }
        $retained = $preparedRetained
    }
    $retainedCount = [Array]::IndexOf($Series.commits, $retained) + 1
    if ($retained -and -not $retainedCount -and $retained -cne $Series.baseCommit -and
        (Test-FactoryReworkRetainsHistory -Task $Task -Series $Series)) {
        $oldSeries = Get-FactoryTaskCommitSeries -Worktree $worktree -Commit $retained -BaseRef $Series.baseCommit
        $retainedCount = $oldSeries.commits.Count
        for ($i = 0; $i -lt $retainedCount; $i++) {
            $oldSize = $known[[string]$oldSeries.commits[$i]]
            if ($null -eq $oldSize) { continue }
            $newCommit = [string]$Series.commits[$i]
            $known[$newCommit] = $oldSize.PSObject.Copy()
            $known[$newCommit].commit = $newCommit
        }
    }

    foreach ($newCommit in $RetainedReplays.Keys) {
        $oldSize = $known[$RetainedReplays[$newCommit]]
        if ($null -ne $oldSize) {
            $known[$newCommit] = $oldSize.PSObject.Copy()
            $known[$newCommit].commit = $newCommit
        }
    }
    while ($retainedCount -lt $Series.commits.Count -and $RetainedReplays.ContainsKey($Series.commits[$retainedCount])) {
        $retainedCount++
    }
    $reasons = Get-FactoryCommitOversizeReasons $Report
    $newCommits = @($Series.commits | Select-Object -Skip $retainedCount | Where-Object { -not $RetainedReplays.ContainsKey($_) })
    $missing = @($newCommits | Where-Object { -not $known.ContainsKey($_) })
    foreach ($size in @(Get-FactoryTaskCommitSizes -Worktree $worktree -Commits $missing -Policy $Policy)) { $known[$size.commit] = $size }
    $violations = @($newCommits | ForEach-Object {
        $size = $known[$_] = $known[$_].PSObject.Copy()
        $size.aboveTarget = $size.measured -gt $Policy.target
        $size.aboveLimit = $size.measured -gt $Policy.limit
        Set-FactoryProperty $size 'oversizeReason' $reasons[$_]
        if ($Policy.enforce -and $size.aboveLimit -and -not $size.oversizeReason) { $size }
    })
    $resetTo = if ($retainedCount) { $Series.commits[$retainedCount - 1] } else { $Series.baseCommit }
    return [pscustomobject]@{
        sizes = @($Series.commits | ForEach-Object { if ($known.ContainsKey($_)) { $known[$_] } })
        violations = $violations
        resetTo = $resetTo
    }
}

function Format-FactoryCommitSizeCorrection {
    param($SizeResult, $Policy)

    $commits = @($SizeResult.violations | ForEach-Object { "$($_.commit) ($($_.measured) measured lines)" }) -join ', '
    return "Factory commit size limit is $($Policy.limit) measured lines per commit. Oversized commits: $commits. " +
        "Split them into coherent, buildable commits of at most $($Policy.limit) measured lines, with tests in the same commit as their code. " +
        "From the worker worktree, run 'git reset $($SizeResult.resetTo)' to leave your unaccepted changes unstaged. " +
        "Alternatively, run 'git reset --soft $($SizeResult.resetTo)' to keep them staged, then use 'git restore --staged .' before staging each slice. " +
        "Recommit one slice at a time, rerun verification, and emit a fresh FACTORY_RESULT. " +
        "If a commit cannot be split, include its full SHA and a 20-500 character oversizeReason in commitNotes in the new FACTORY_RESULT."
}

function Get-FactoryReworkSyncConflict {
    param($Task, $Config, [DateTime]$AsOf = [DateTime]::UtcNow)

    $conflict = Get-FactoryNestedValue $Task 'syncConflict'
    $failedAt = ConvertFrom-FactoryRoundtripTimestamp (Get-FactoryNestedValue $conflict 'failedAt')
    $remote = [string](Get-FactoryNestedValue $Config 'remote' 'origin')
    $development = [string](Get-FactoryNestedValue $Config 'developmentBranch' 'develop')
    $recordedCommit = [string]$Task.commit
    $conflictHead = if ($recordedCommit) { $recordedCommit } else { [string](Get-FactoryNestedValue $conflict 'unrecordedHead') }
    if ([string](Get-FactoryNestedValue $Task 'reworkRequestedAt') -and
        [string](Get-FactoryNestedValue $Task 'reworkCause') -ne 'pr-ci-failure' -and
        $conflictHead -cmatch '^[a-f0-9]{40}$' -and
        [string](Get-FactoryNestedValue $conflict 'retainedCommit' $recordedCommit) -ceq $recordedCommit -and
        [string](Get-FactoryNestedValue $conflict 'baseRef') -ceq "$remote/$development" -and
        [string](Get-FactoryNestedValue $conflict 'baseCommit') -cmatch '^[a-f0-9]{40}$' -and
        @(Get-FactoryNestedValue $conflict 'conflicts' | Where-Object { $_ }).Count -gt 0 -and
        $failedAt.success -and $failedAt.value -le $AsOf) {
        return $conflict
    }
}

function Get-FactoryWorkerSyncConflict {
    param($Task, $Config)

    if ([string]$Task.status -in @('starting', 'planning', 'running')) {
        Get-FactoryReworkSyncConflict $Task $Config
    }
}

function Assert-FactoryWorkerReset {
    param($Task, $Config, [string[]]$Arguments, [string]$Git = 'git')

    if ($Arguments.Count -eq 0 -or $Arguments[0] -ceq '--') { return }
    $worktree = [string]$Task.worktree
    if ($Arguments[0] -ceq '--hard') {
        $conflict = Get-FactoryWorkerSyncConflict $Task $Config
        if ($Arguments.Count -ne 2 -or $null -eq $conflict -or $Arguments[1] -cne [string]$conflict.baseCommit) {
            throw 'A hard reset during rework requires the exact SHA from a recorded sync conflict.'
        }
        $tip = Invoke-FactoryNativeProcess $Git @('-C', $worktree, 'rev-parse', '--verify', "refs/remotes/$($conflict.baseRef)^{commit}") -TimeoutSeconds 10
        if ($tip.exitCode -ne 0 -or $tip.stdout -cne $Arguments[1]) {
            throw 'The sync conflict base is no longer the current development tip. Run sync prepare again.'
        }
        $status = Invoke-FactoryNativeProcess $Git @('-C', $worktree, 'status', '--porcelain', '--untracked-files=all', '--ignore-submodules=none') -TimeoutSeconds 10
        if ($status.exitCode -ne 0 -or $status.stdout) {
            throw 'A conflict recovery reset requires a clean worker worktree.'
        }
        return
    }

    $target = if ($Arguments.Count -eq 1) { $Arguments[0] }
        elseif ($Arguments.Count -eq 2 -and $Arguments[0] -cin @('--soft', '--mixed')) { $Arguments[1] }
    if (-not $target -or $target.StartsWith('-')) {
        throw 'Use git reset [--soft|--mixed] <commit> to split unaccepted work, or git restore --staged to unstage files.'
    }
    if ([string]$Task.status -notin @('starting', 'planning', 'running')) { throw 'A worker can reset only during implementation.' }

    $head = Invoke-FactoryNativeProcess -Command $Git -Arguments @('-C', $worktree, 'rev-parse', 'HEAD') -TimeoutSeconds 10
    $resolved = Invoke-FactoryNativeProcess -Command $Git -Arguments @('-C', $worktree, 'rev-parse', '--verify', '--end-of-options', "$target^{commit}") -TimeoutSeconds 10
    if ($head.exitCode -ne 0 -or $resolved.exitCode -ne 0) { throw 'Cannot verify the worker reset target.' }

    $boundary = [string]$Task.commit
    if ($boundary) {
        $original = $boundary
        $verification = Get-FactoryNestedValue $Task 'verificationSync'
        if ([string](Get-FactoryNestedValue $verification 'previousRetainedCommit') -ceq $original) {
            $candidate = [string](Get-FactoryNestedValue $verification 'retainedCommit')
            $ancestry = Invoke-FactoryNativeProcess -Command $Git -Arguments @('-C', $worktree, 'merge-base', '--is-ancestor', $candidate, $head.stdout) -TimeoutSeconds 10
            if ($ancestry.exitCode -eq 0) { $boundary = $candidate }
        }
        $correction = Get-FactoryNestedValue $Task 'commitSizeCorrection'
        $session = Get-FactoryNestedValue $Task 'backgroundSession'
        # A verified conflict replacement can have a different reset boundary.
        # Its previous accepted tip must already be absent from this HEAD.
        if ($boundary -ceq $original -and [string](Get-FactoryNestedValue $correction 'head') -ceq $head.stdout -and
            [string](Get-FactoryNestedValue $correction 'sessionId') -ceq [string](Get-FactoryNestedValue $session 'sessionId')) {
            $oldTip = Invoke-FactoryNativeProcess -Command $Git -Arguments @('-C', $worktree, 'merge-base', '--is-ancestor', $original, $head.stdout) -TimeoutSeconds 10
            if ($oldTip.exitCode -eq 1) { $boundary = [string]$correction.resetTo }
        }
    } else {
        $remote = [string](Get-FactoryNestedValue $Config 'remote' 'origin')
        $development = [string](Get-FactoryNestedValue $Config 'developmentBranch' 'develop')
        $base = Invoke-FactoryNativeProcess -Command $Git -Arguments @('-C', $worktree, 'merge-base', "$remote/$development", $head.stdout) -TimeoutSeconds 10
        if ($base.exitCode -ne 0) { throw 'Cannot verify the worker task base.' }
        $boundary = [string]$base.stdout
    }
    $afterBoundary = Invoke-FactoryNativeProcess -Command $Git -Arguments @('-C', $worktree, 'merge-base', '--is-ancestor', $boundary, $resolved.stdout) -TimeoutSeconds 10
    $beforeHead = Invoke-FactoryNativeProcess -Command $Git -Arguments @('-C', $worktree, 'merge-base', '--is-ancestor', $resolved.stdout, $head.stdout) -TimeoutSeconds 10
    if ($afterBoundary.exitCode -ne 0 -or $beforeHead.exitCode -ne 0) {
        throw "Reset must stay between the retained task boundary '$boundary' and the current HEAD."
    }
}

function Format-FactoryPathDifference {
    param(
        [AllowEmptyCollection()][string[]]$Paths = @(),
        [int]$MaximumPaths = 5
    )

    $items = @($Paths)
    if ($items.Count -eq 0) { return "none" }
    $shown = @($items | Select-Object -First $MaximumPaths | ForEach-Object { "'$_'" })
    $tail = if ($items.Count -gt $MaximumPaths) { " (+$($items.Count - $MaximumPaths) more)" } else { "" }
    return ($shown -join ", ") + $tail
}

function Get-FactoryChangedFilesDiagnostic {
    param(
        [AllowEmptyCollection()][string[]]$DerivedFiles = @(),
        [AllowEmptyCollection()][string[]]$ReportedFiles = @()
    )

    $derived = @($DerivedFiles | ForEach-Object { [string]$_ } | Where-Object { $_ } | Sort-Object -Unique)
    $reported = @($ReportedFiles | ForEach-Object { [string]$_ } | Where-Object { $_ } | Sort-Object -Unique)
    $missing = @($derived | Where-Object { $reported -cnotcontains $_ })
    $extra = @($reported | Where-Object { $derived -cnotcontains $_ })
    $matches = $missing.Count -eq 0 -and $extra.Count -eq 0
    return [pscustomobject][ordered]@{
        matches = $matches
        reported = $reported
        derived = $derived
        missingFromReport = $missing
        extraInReport = $extra
        error = if ($matches) {
            $null
        } else {
            "Reported changedFiles differ from the validated commit. Missing from report: $(Format-FactoryPathDifference -Paths $missing). Extra in report: $(Format-FactoryPathDifference -Paths $extra)."
        }
    }
}

function Get-FactoryDirectApprovalReadiness {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)]$Task,
        [string]$RepositoryRoot = ""
    )

    $publication = Get-FactoryPublicationReadiness -Config $Config -State $State -RepositoryRoot $RepositoryRoot
    $blockers = New-Object System.Collections.Generic.List[string]
    foreach ($blocker in @($publication.blockers)) { $blockers.Add([string]$blocker) }
    if ((Get-FactoryPublicationMode -Config $Config -Task $Task) -ne 'direct') {
        $blockers.Add('Non-direct publication requires a formal review; --direct is unavailable')
    }

    $taskId = [string](Get-FactoryNestedValue -Target $Task -Name "id" -Default "unknown")
    $status = [string](Get-FactoryNestedValue -Target $Task -Name "status" -Default "")
    if ($status -notin @("awaiting-review", "held")) {
        $blockers.Add("task '$taskId' is '$status', not awaiting review")
    }
    if (Test-FactoryTaskRequiresFreshReview -Task $Task) {
        $blockers.Add("the previous publication attempt failed; run a fresh review first")
    }

    $commit = ([string](Get-FactoryNestedValue -Target $Task -Name "commit" -Default "")).ToLowerInvariant()
    if ($commit -notmatch '^[0-9a-f]{40}$') {
        $blockers.Add("task '$taskId' has no validated 40-character worker commit")
    }
    $workerResult = Get-FactoryNestedValue -Target $Task -Name "workerResult"
    $workerCommit = ([string](Get-FactoryNestedValue -Target $workerResult -Name "commit" -Default "")).ToLowerInvariant()
    if ($commit -match '^[0-9a-f]{40}$' -and $workerCommit -ne $commit) {
        $blockers.Add("the validated worker result does not match commit '$commit'")
    }

    $evidence = Get-FactoryCheckEvidence -Task $Task -Tests @(Get-FactoryNestedValue -Target $workerResult -Name "tests" -Default @())
    if ($evidence.securityFailed) { $blockers.Add((Get-FactorySecurityFailureText $evidence.security)) }
    if ($evidence.failed -gt 0) {
        $blockers.Add("the worker result contains failed checks")
    } elseif ($evidence.passed -eq 0) {
        $blockers.Add("the worker result contains no passed checks")
    }

    $review = Get-FactoryNestedValue -Target $Task -Name "review"
    $reviewCommit = [string](Get-FactoryNestedValue -Target $review -Name "commit" -Default "")
    $reviewVerdict = [string](Get-FactoryNestedValue -Target $review -Name "verdict" -Default "")
    if ($reviewCommit -eq $commit -and $reviewVerdict -in @("changes-required", "blocked")) {
        $blockers.Add("the existing '$reviewVerdict' review must be resolved first")
    }

    $backgroundSession = Get-FactoryNestedValue -Target $Task -Name "backgroundSession"
    if ([string](Get-FactoryNestedValue -Target $backgroundSession -Name "state" -Default "") -eq "working") {
        $blockers.Add("the worker session is still working")
    }

    return [pscustomobject]@{
        ready = ($blockers.Count -eq 0)
        blockers = @($blockers | ForEach-Object { $_ })
        publication = $publication
    }
}

function Get-FactoryIntegrationPlanCanonicalValue {
    param([Parameter(Mandatory = $true)]$Plan)

    $canonical = [ordered]@{
        version = [int](Get-FactoryNestedValue -Target $Plan -Name "version" -Default 1)
        taskId = [string](Get-FactoryNestedValue -Target $Plan -Name "taskId" -Default "")
        taskCommit = [string](Get-FactoryNestedValue -Target $Plan -Name "taskCommit" -Default "")
        remote = [string](Get-FactoryNestedValue -Target $Plan -Name "remote" -Default "")
        developmentBranch = [string](Get-FactoryNestedValue -Target $Plan -Name "developmentBranch" -Default "")
        developmentBase = [string](Get-FactoryNestedValue -Target $Plan -Name "developmentBase" -Default "")
        productionBranch = [string](Get-FactoryNestedValue -Target $Plan -Name "productionBranch" -Default "")
        productionBase = [string](Get-FactoryNestedValue -Target $Plan -Name "productionBase" -Default "")
        productionMode = [string](Get-FactoryNestedValue -Target $Plan -Name "productionMode" -Default "")
        allowUnrelatedDevelopCommitsToProduction = [bool](Get-FactoryNestedValue -Target $Plan -Name "allowUnrelatedDevelopCommitsToProduction" -Default $false)
        integrationTestCommands = @((Get-FactoryNestedValue -Target $Plan -Name "integrationTestCommands" -Default @()) | ForEach-Object { [string]$_ })
        releaseTestCommands = @((Get-FactoryNestedValue -Target $Plan -Name "releaseTestCommands" -Default @()) | ForEach-Object { [string]$_ })
        autoPushDevelopment = [bool](Get-FactoryNestedValue -Target $Plan -Name "autoPushDevelopment" -Default $false)
        autoPromoteToProduction = [bool](Get-FactoryNestedValue -Target $Plan -Name "autoPromoteToProduction" -Default $false)
        createdAt = [string](Get-FactoryNestedValue -Target $Plan -Name "createdAt" -Default "")
    }
    if ([int]$canonical.version -in @(2, 3)) {
        $canonical['publicationMode'] = [string](Get-FactoryNestedValue $Plan 'publicationMode' '')
        $canonical['developmentChecks'] = @((Get-FactoryNestedValue $Plan 'developmentChecks' @()) | ForEach-Object { [string]$_ })
        $canonical['productionChecks'] = @((Get-FactoryNestedValue $Plan 'productionChecks' @()) | ForEach-Object { [string]$_ })
        if ($null -ne $Plan.PSObject.Properties['developmentPostMergeChecks']) {
            $canonical['developmentPostMergeChecks'] = @((Get-FactoryNestedValue $Plan 'developmentPostMergeChecks' @()) | ForEach-Object { [string]$_ })
        }
    }
    if ($null -ne $Plan.PSObject.Properties['taskCommits']) {
        $canonical['taskCommits'] = @((Get-FactoryNestedValue $Plan 'taskCommits' @()) | ForEach-Object { [string]$_ })
    }
    return $canonical
}

function Get-FactoryPublicationMode {
    param($Config, $Task = $null)
    $mode = if ($null -ne $Task) { [string](Get-FactoryNestedValue $Task 'publicationMode' 'direct') }
        else { [string](Get-FactoryNestedValue (Get-FactoryNestedValue $Config 'publication') 'mode' 'direct') }
    if ($mode -eq 'pr-merge') { return 'pr' }
    if ($mode -notin @('local', 'pr-only', 'direct', 'pr')) { throw "Unsupported factory publication mode '$mode'." }
    return $mode
}

function Get-FactoryIntegrationPlanHash {
    param([Parameter(Mandatory = $true)]$Plan, [switch]$LegacyPowerShell7)

    $canonical = Get-FactoryIntegrationPlanCanonicalValue -Plan $Plan
    # Preserve the established on-disk identity without requiring the old host.
    # A few directly invoked PS7 reviews used its former default escaping.
    $escaping = if ($LegacyPowerShell7) { 'Default' } else { 'EscapeHtml' }
    $json = $canonical | ConvertTo-Json -EscapeHandling $escaping -Depth 30 -Compress
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($json)
        return ([BitConverter]::ToString($algorithm.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant()
    } finally {
        $algorithm.Dispose()
    }
}

function Test-FactorySourcePublicationTarget {
    param($Context, $Target)

    if (([string](Get-FactoryNestedValue $Target 'developmentBranch')).Trim() -cne 'main') { return $false }
    $root = [string](Get-FactoryNestedValue $Context 'repositoryRoot')
    if (-not $root) { return $false }
    $plugin = [string](Get-FactoryNestedValue $Context 'pluginRoot')
    if (-not $plugin -or -not (Test-FactorySamePath $root $plugin)) {
        # An installed copy can also manage the Factory source repository.
        $manifest = Join-Path $root 'MANIFEST.json'
        if (-not [IO.File]::Exists((Join-Path $root 'factory.ps1')) -or -not [IO.File]::Exists($manifest)) { return $false }
        try { if ((Read-FactoryJson $manifest).name -cne 'ai-factory-plugin') { return $false } }
        catch { return $false }
    }
    return (Get-FactoryPublicationMode $Target) -eq 'direct'
}

function Sync-FactorySourceCheckout {
    param($Context, $Target, [string]$PublishedCommit)

    if (-not (Test-FactorySourcePublicationTarget $Context $Target)) { return }
    $root = [string]$Context.repositoryRoot
    $checkout = [pscustomobject]@{ status = 'pending'; previousCommit = ''; reason = 'Could not verify local Factory main.' }
    function Invoke-CheckoutGit {
        param([string[]]$Arguments)
        $result = Invoke-FactoryNativeProcess git (@('-C', $root) + $Arguments) -TimeoutSeconds 120 -Environment @{ GIT_NO_LAZY_FETCH = '1' }
        if ($result.exitCode -ne 0) { throw $checkout.reason }
        return [string]$result.stdout
    }

    # Publication is already verified. Any local failure is operator work and
    # must not turn a successful push into a failed or retryable publication.
    try {
        if ($PublishedCommit -cnotmatch '^[a-f0-9]{40}$') { return $checkout }
        $checkout.previousCommit = Invoke-CheckoutGit @('rev-parse', '--verify', 'refs/heads/main')
        if ($checkout.previousCommit -cnotmatch '^[a-f0-9]{40}$') { return $checkout }
        $checkout.reason = 'Factory could not confirm a fast-forward from local main.'
        $null = Invoke-CheckoutGit @('merge-base', '--is-ancestor', $checkout.previousCommit, $PublishedCommit)
        $checkout.reason = 'Factory found local changes or could not check for them.'
        if (Invoke-CheckoutGit @('status', '--porcelain=v1', '--untracked-files=normal', '--ignore-submodules=none')) { return $checkout }
        $checkout.reason = 'Factory could not confirm that main was checked out.'
        if ((Invoke-CheckoutGit @('branch', '--show-current')) -cne 'main') { return $checkout }
        if ($checkout.previousCommit -ceq $PublishedCommit) {
            $checkout.status = 'current'
        } else {
            $checkout.reason = 'Could not fast-forward the Factory checkout to the verified publication.'
            $null = Invoke-CheckoutGit @('merge', '--ff-only', '--no-squash', '--no-autostash', '--no-overwrite-ignore', $PublishedCommit)
            if ((Invoke-CheckoutGit @('rev-parse', '--verify', 'HEAD')) -cne $PublishedCommit -or
                (Invoke-CheckoutGit @('branch', '--show-current')) -cne 'main') { return $checkout }
            $checkout.status = 'fast-forwarded'
        }
    } catch {
        # Preserve the failed step without exposing raw Git output.
        return $checkout
    }
    $checkout.reason = ''
    return $checkout
}

function Get-FactorySourcePublicationIssue {
    param($Context, $Target, [string]$BaseCommit = '', $State = $null)

    if (-not (Test-FactorySourcePublicationTarget $Context $Target)) { return }
    $root = [string]$Context.repositoryRoot

    # Only attention/status supply state. A skipped checkout update must never
    # become a new publication gate or fire during the push/verification window.
    if ($null -ne $State) {
        $latest = $null
        foreach ($task in $State.tasks) {
            $audit = Get-FactoryNestedValue $task 'integration'
            if (-not (Get-FactoryNestedValue $audit 'sourceCheckout') -or $audit.status -ne 'published') { continue }
            if ($null -eq $latest -or $audit.publishedAt -gt $latest.publishedAt) { $latest = $audit }
        }
        if ($latest -and $latest.sourceCheckout.status -eq 'pending' -and $latest.mergeCommit -cmatch '^[a-f0-9]{40}$') {
            $sha = [string]$latest.mergeCommit
            try {
                $included = Invoke-FactoryNativeProcess git @('-C', $root, 'merge-base', '--is-ancestor', $sha, 'refs/heads/main') `
                    -TimeoutSeconds 5 -Environment @{ GIT_NO_LAZY_FETCH = '1' }
            } catch { $included = $null }
            if ($null -eq $included -or $included.exitCode -ne 0) {
                return [pscustomobject]@{
                    kind = 'factory-source-publication'; taskId = $null; title = 'Factory source checkout'
                    status = 'checkout-pending'; identity = $sha; audience = 'orchestrator'; occurredAt = $latest.publishedAt
                    aiActionable = $true; humanDecision = $true; includeInDefaultWait = $true
                    reason = "$($latest.sourceCheckout.reason) Review local changes and reconcile any divergence first. Only the operator may run git merge --ff-only $sha on a clean Factory main checkout."
                    command = 'git status --short --branch'
                }
            }
        }
    }

    # Attention uses the local tracking ref. Publication compares the exact
    # fetched base, including when a repair lands during candidate checks.
    $remote = [string](Get-FactoryNestedValue $Target 'remote' 'origin')
    $namedRemote = $remote -cmatch '\A[A-Za-z0-9_][A-Za-z0-9_./-]*\z'
    $ref = if ($namedRemote) { "$remote/main" } else { 'the configured remote main' }
    $other = if ($BaseCommit) { $BaseCommit } elseif ($namedRemote) { "refs/remotes/$ref" } else { return }
    try {
        $comparison = Invoke-FactoryNativeProcess git @('-C', $root, 'rev-list', '--left-right', '--count', "refs/heads/main...$other", '--') `
            -TimeoutSeconds 5 -Environment @{ GIT_NO_LAZY_FETCH = '1' }
    } catch { $comparison = $null }
    if ($null -eq $comparison -or $comparison.exitCode -ne 0 -or $comparison.stdout -notmatch '^(\d+)\s+(\d+)$') {
        if (-not $BaseCommit) { return } # No tracking ref in a local-only checkout.
        $status = 'unknown'
        $reason = "Cannot verify that $ref contains local Factory main. Inspect both refs before publication."
    } elseif ($Matches[1] -eq '0') {
        return
    } elseif ($Matches[2] -ne '0') {
        $status = 'diverged'
        $reason = "Local Factory main and $ref have diverged. Direct publication waits for the operator to reconcile both histories."
        if ($namedRemote -and (Get-Command Get-FactoryIncidentRuntimeHome -ErrorAction SilentlyContinue)) {
            try {
                $incidentHome = Get-FactoryIncidentRuntimeHome $Context
                $policy = Get-FactoryIncidentPolicy $incidentHome
                if ((Get-FactoryNestedValue $policy 'autoPush' $false) -and (Test-FactorySamePath $policy.sourceRepository $root)) {
                    $reason += " Only after reconciling and reviewing the result, the operator may run git push $remote refs/heads/main:refs/heads/main"
                }
            } catch { } # A missing incident policy must not suppress the divergence warning.
        }
    } else {
        $status = 'ahead'
        $reason = "Local Factory main is ahead of $ref. Direct publication is waiting. Notify the operator to review all unpublished commits."
        if ($namedRemote) { $reason += " Only the operator may run git push $remote refs/heads/main:refs/heads/main" }
    }
    [pscustomobject]@{
        kind = 'factory-source-publication'; taskId = $null; title = 'Factory source publication'
        status = $status; identity = $ref; audience = 'orchestrator'; occurredAt = ''
        aiActionable = $true; humanDecision = $true; includeInDefaultWait = $true
        reason = $reason; command = 'git status --short --branch'
    }
}

function Get-FactoryPublicationReviewHash {
    param($Task)

    # Bind a new direct GO to its reviewer, review and worker evidence without
    # changing the established plan hash or rewriting an existing approval.
    $binding = [ordered]@{
        review = $Task.review
        reviewer = Get-FactoryNestedValue $Task 'reviewer'
        runId = Get-FactoryNestedValue $Task 'runId'
        changedFiles = @(Get-FactoryNestedValue $Task.workerResult 'changedFiles' @())
    }
    return Get-FactoryTextSha256 ($binding | ConvertTo-Json -Depth 50 -Compress -EscapeHandling EscapeHtml)
}

function Get-FactoryPublicationAdvance {
    param([string]$RepositoryRoot, $Task, $Plan, [string]$Branch, [string]$ApprovedBase,
        [string]$ActualBase, [string]$PreviousBase = $ApprovedBase)

    $advance = [pscustomobject][ordered]@{
        branch = $Branch; approvedBase = $ApprovedBase; actualBase = $ActualBase
        taskCommit = $Plan.taskCommit; planHash = $Plan.planHash
        commits = @(); overlapChecked = $false; overlappingPaths = @()
        approvalCarriedForward = $false; reason = ''
    }
    function Read-AdvanceGit([string[]]$Arguments) {
        $run = Invoke-FactoryNativeProcess git (@('-C', $RepositoryRoot, '--no-replace-objects') + $Arguments) -TimeoutSeconds 30
        if ($run.exitCode -ne 0) { throw "Cannot verify the publication history for '$Branch'." }
        return [string]$run.stdout
    }
    foreach ($sha in $ApprovedBase,$PreviousBase,$ActualBase,$Plan.developmentBase,$Plan.taskCommit) {
        if ($sha -cnotmatch '^[a-f0-9]{40}$') { throw "Invalid publication revision for '$Branch'." }
    }
    # Check every observed transition, including a rewind back to the approved base.
    foreach ($base in @($ApprovedBase, $PreviousBase | Select-Object -Unique)) {
        $ancestor = Invoke-FactoryNativeProcess git @('-C',$RepositoryRoot,'--no-replace-objects','merge-base','--is-ancestor',$base,$ActualBase) -TimeoutSeconds 15
        if ($ancestor.exitCode -ne 0) {
            $advance.reason = if ($ancestor.exitCode -eq 1) { "base rewritten on $Branch ($base -> $ActualBase)" } else { "cannot verify ancestry on $Branch" }
            return $advance
        }
    }
    $range = "$ApprovedBase..$ActualBase"
    $history = Read-AdvanceGit @('rev-list','--reverse','--topo-order',$range,'--')
    if (-not $history) { throw "Cannot identify advance commits on '$Branch'." }
    $advance.commits = @($history -split '\r?\n')
    # NUL delimiters preserve literal path names. Disabling rename detection
    # exposes both sides of a rename even if the worker reported only one.
    $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in @(Get-FactoryNestedValue $Task.workerResult 'changedFiles' @())) {
        if ($file) { [void]$paths.Add(([string]$file).Replace('\','/')) }
    }
    $names = Read-AdvanceGit @('diff','--no-renames','--name-only','-z',$Plan.developmentBase,$Plan.taskCommit,'--')
    foreach ($file in $names.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) { [void]$paths.Add($file) }
    if (-not $paths.Count) { throw 'Cannot verify the paths changed by the approved task.' }
    # Walk the whole range, including merged side branches, reverts, and the
    # changes a merge itself made relative to its first parent.
    $touched = Read-AdvanceGit @('log','--format=','--name-only','-z','--no-renames','--diff-merges=first-parent','--root',$range,'--')
    $advance.overlappingPaths = @($touched.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries) |
        Where-Object { $paths.Contains($_) } | Sort-Object -Unique)
    $advance.overlapChecked = $true
    if ($advance.overlappingPaths.Count) { $advance.reason = "advance touches $($advance.overlappingPaths -join ', ')" }
    return $advance
}

function Get-FactoryKnownReviewBase {
    param([string]$RepositoryRoot, $Plan, $Task = $null)

    $remote = [string](Get-FactoryNestedValue -Target $Plan -Name 'remote' -Default '')
    $branch = [string](Get-FactoryNestedValue -Target $Plan -Name 'developmentBranch' -Default '')
    $reviewedBase = [string](Get-FactoryNestedValue -Target $Plan -Name 'developmentBase' -Default '')
    $result = [pscustomobject]@{ known = $false; stale = $false; ref = ''; reviewedBase = $reviewedBase; currentBase = ''; advance = $null }
    if (-not $RepositoryRoot -or -not $remote -or -not $branch -or -not $reviewedBase) { return $result }

    $result.ref = "refs/remotes/$remote/$branch"
    $tip = Invoke-FactoryNativeProcess git @('-C', $RepositoryRoot, 'rev-parse', '--verify', "$($result.ref)^{commit}") -TimeoutSeconds 10
    if ($tip.exitCode -ne 0 -or [string]$tip.stdout -cnotmatch '^[a-f0-9]{40}$') { return $result }
    $result.known = $true
    $result.currentBase = [string]$tip.stdout
    $result.stale = $result.currentBase -ine $reviewedBase
    if ($result.stale -and $Task -and (Get-FactoryNestedValue $Plan 'version') -eq 1 -and
        $Plan.taskCommit -ceq $Task.commit -and (Get-FactoryPublicationMode $null $Task) -eq 'direct') {
        try {
            $result.advance = Get-FactoryPublicationAdvance $RepositoryRoot $Task $Plan $branch $reviewedBase $result.currentBase
            $result.stale = [bool]$result.advance.reason
        } catch { $result.stale = $true } # Unknown history still requires sync.
    }
    return $result
}

function Assert-FactoryIntegrationPlan {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][string]$TaskId,
        [Parameter(Mandatory = $true)][string]$Commit
    )

    $version = [int](Get-FactoryNestedValue -Target $Plan -Name "version" -Default 0)
    if ($version -notin @(1, 2, 3)) {
        throw "Task '$TaskId' has an unsupported integration plan version. Run review again."
    }
    if ($version -eq 2 -and [string](Get-FactoryNestedValue $Plan 'publicationMode') -cne 'pr') {
        throw "Task '$TaskId' has an invalid PR publication plan. Run review again."
    }
    if ([string](Get-FactoryNestedValue -Target $Plan -Name "taskId" -Default "") -ne $TaskId) {
        throw "Task '$TaskId' has an integration plan for a different task. Run review again."
    }
    if ([string](Get-FactoryNestedValue -Target $Plan -Name "taskCommit" -Default "") -ne $Commit) {
        throw "Task '$TaskId' integration plan does not pin commit '$Commit'. Run review again."
    }
    if ($null -ne $Plan.PSObject.Properties['taskCommits']) {
        $taskCommits = @(Get-FactoryNestedValue -Target $Plan -Name 'taskCommits' -Default @())
        if ($taskCommits.Count -eq 0 -or [string]$taskCommits[-1] -cne $Commit -or
            @($taskCommits | Where-Object { [string]$_ -cnotmatch '^[a-f0-9]{40}$' }).Count -gt 0) {
            throw "Task '$TaskId' integration plan has an invalid task commit series. Run review again."
        }
    }
    $savedHash = [string](Get-FactoryNestedValue -Target $Plan -Name "planHash" -Default "")
    $computedHash = Get-FactoryIntegrationPlanHash -Plan $Plan
    if (-not $savedHash -or ($savedHash -cne $computedHash -and $savedHash -cne (Get-FactoryIntegrationPlanHash -Plan $Plan -LegacyPowerShell7))) {
        throw "Task '$TaskId' integration plan hash is invalid. Run review again."
    }
    if ($version -eq 1 -and @(Get-FactoryNestedValue -Target $Plan -Name "integrationTestCommands" -Default @()).Count -eq 0) {
        throw "Task '$TaskId' integration plan has no integration checks. Run review again."
    }
    if ($version -eq 3) {
        if ($Plan.publicationMode -cnotin @('local','pr-only') -or $Plan.autoPushDevelopment -or $Plan.autoPromoteToProduction -or
            $Plan.productionBranch -or $Plan.productionBase -or $Plan.productionMode -ne 'development-only' -or
            -not $Plan.remote -or -not $Plan.developmentBranch -or $Plan.developmentBase -cnotmatch '^[a-f0-9]{40}$' -or
            $Plan.integrationTestCommands.Count -or $Plan.releaseTestCommands.Count -or $Plan.productionChecks.Count) {
            throw "Task '$TaskId' has an invalid handoff plan."
        }
        return $savedHash
    }
    if (-not [bool](Get-FactoryNestedValue -Target $Plan -Name "autoPushDevelopment" -Default $false)) {
        throw "Task '$TaskId' integration plan does not authorize the development push. Run review again."
    }
    $remote = ([string](Get-FactoryNestedValue -Target $Plan -Name "remote" -Default "")).Trim()
    $developmentBranch = ([string](Get-FactoryNestedValue -Target $Plan -Name "developmentBranch" -Default "")).Trim()
    $developmentBase = ([string](Get-FactoryNestedValue -Target $Plan -Name "developmentBase" -Default "")).Trim()
    if (-not $remote -or -not $developmentBranch -or -not $developmentBase) {
        throw "Task '$TaskId' integration plan has an incomplete development target. Run review again."
    }
    $productionBranch = ([string](Get-FactoryNestedValue -Target $Plan -Name "productionBranch" -Default "")).Trim()
    $productionMode = ([string](Get-FactoryNestedValue -Target $Plan -Name "productionMode" -Default "")).Trim()
    $allowsUnrelatedDevelopment = [bool](Get-FactoryNestedValue -Target $Plan -Name "allowUnrelatedDevelopCommitsToProduction" -Default $false)
    if ($productionBranch) {
        if ($developmentBranch.Equals($productionBranch, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Task '$TaskId' integration plan targets the same development and production branch. Run review again."
        }
        if (-not [bool](Get-FactoryNestedValue -Target $Plan -Name "autoPromoteToProduction" -Default $false)) {
            throw "Task '$TaskId' integration plan does not authorize the production push. Run review again."
        }
        if (-not ([string](Get-FactoryNestedValue -Target $Plan -Name "productionBase" -Default "")).Trim()) {
            throw "Task '$TaskId' integration plan has no production base. Run review again."
        }
        if ($version -eq 1 -and @(Get-FactoryNestedValue -Target $Plan -Name "releaseTestCommands" -Default @()).Count -eq 0) {
            throw "Task '$TaskId' integration plan has no release checks. Run review again."
        }
        if ($productionMode -notin @("merge-develop", "task-only") -or (($productionMode -eq "merge-develop") -ne $allowsUnrelatedDevelopment)) {
            throw "Task '$TaskId' integration plan has inconsistent production settings. Run review again."
        }
    } elseif (
        ([string](Get-FactoryNestedValue -Target $Plan -Name "productionBase" -Default "")).Trim() -or
        @(Get-FactoryNestedValue -Target $Plan -Name "releaseTestCommands" -Default @()).Count -gt 0 -or
        [bool](Get-FactoryNestedValue -Target $Plan -Name "autoPromoteToProduction" -Default $false) -or
        $productionMode -ne "development-only" -or
        $allowsUnrelatedDevelopment
    ) {
        throw "Task '$TaskId' development-only plan contains production inputs. Run review again."
    }
    # Keep an existing approval bound to the very same stored plan identity.
    return $savedHash
}

function ConvertTo-FactorySafeName {
    param(
        [Parameter(Mandatory = $true)][string]$Value,
        [string]$Fallback = "task"
    )

    $safe = ($Value.ToLowerInvariant() -replace '[^a-z0-9._-]', '-')
    $safe = ($safe -replace '-+', '-').Trim('-', '.')
    if (-not $safe) { return $Fallback }
    return $safe
}

function ConvertTo-FactoryTaskArtifactName {
    param([Parameter(Mandatory = $true)][string]$TaskId)

    $safe = ConvertTo-FactorySafeName -Value $TaskId
    if ($safe -ceq $TaskId.ToLowerInvariant() -and $safe.Length -le 80) { return $safe }

    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($TaskId)
        $suffix = ([BitConverter]::ToString($algorithm.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant().Substring(0, 12)
    } finally {
        $algorithm.Dispose()
    }
    $maximumPrefixLength = 67
    $prefix = if ($safe.Length -gt $maximumPrefixLength) { $safe.Substring(0, $maximumPrefixLength).TrimEnd("-", ".") } else { $safe }
    if (-not $prefix) { $prefix = "task" }
    return "$prefix-$suffix"
}

function Get-FactoryWorkerSessionName {
    param(
        [Parameter(Mandatory = $true)][string]$TaskId,
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)]$Context
    )

    $alias = Get-FactoryOrchestratorAlias -Config $Config -Context $Context
    $separator = ' ' + [char]0x00B7 + ' '
    $prefix = $alias + $separator
    $localMatch = [regex]::Match($TaskId, '^local:(\d{8})-(\d{6})-([0-9a-f]{8})$', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $identity = if ($localMatch.Success) {
        $localMatch.Groups[3].Value.ToLowerInvariant()
    } else {
        ConvertTo-FactoryTaskArtifactName -TaskId $TaskId
    }
    # Keep the full owner label and normal task identity, even when a long
    # repository folder exceeds the display budget. Shorten the title first;
    # only unusually long nonstandard task IDs need compacting.
    $identityBudget = [Math]::Max(16, 64 - $prefix.Length)
    if ($identity.Length -gt $identityBudget) {
        $identity = '~' + $identity.Substring($identity.Length - ($identityBudget - 1))
    }
    $name = $prefix + $identity
    $titleSlug = ($Title.ToLowerInvariant() -replace '[^\p{L}\p{Nd}._-]', '-')
    $titleSlug = ($titleSlug -replace '-+', '-').Trim('-', '.')
    if (-not $titleSlug) { $titleSlug = "task" }
    $titleBudget = [Math]::Min(28, 64 - $name.Length - $separator.Length)
    if ($titleBudget -gt 0) {
        if ($titleSlug.Length -gt $titleBudget) { $titleSlug = $titleSlug.Substring(0, $titleBudget).TrimEnd('-', '.') }
        if ($titleSlug) { $name += $separator + $titleSlug }
    }
    return $name
}

function Get-FactoryNestedValue {
    param(
        $Target,
        [Parameter(Mandatory = $true)][string]$Name,
        $Default = $null
    )

    if ($null -eq $Target -or $null -eq $Target.PSObject.Properties[$Name]) {
        return $Default
    }
    $value = $Target.$Name
    if ($null -eq $value -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value))) {
        return $Default
    }
    return $value
}

function Read-FactoryEnvironmentFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Test database connection environment file not found: $Path"
    }

    $values = @{}
    foreach ($line in [IO.File]::ReadAllLines([IO.Path]::GetFullPath($Path))) {
        if ($line -notmatch '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') { continue }
        $name = [string]$matches[1]
        $value = [string]$matches[2]
        if (
            $value.Length -ge 2 -and
            (($value.StartsWith('"') -and $value.EndsWith('"')) -or
             ($value.StartsWith("'") -and $value.EndsWith("'")))
        ) {
            $value = $value.Substring(1, $value.Length - 2)
        } elseif ($value -match '^(.*?)\s+#.*$') {
            $value = [string]$matches[1]
        }
        $values[$name] = $value.Trim()
    }
    return $values
}

function Get-FactoryIsolatedTestSetupSettings {
    param([Parameter(Mandatory = $true)]$Config)

    $section = Get-FactoryNestedValue -Target $Config -Name "isolatedTestSetup"
    if ($null -eq $section -or -not [bool](Get-FactoryNestedValue -Target $section -Name "enabled" -Default $false)) {
        return $null
    }
    $command = ([string](Get-FactoryNestedValue -Target $section -Name "command" -Default "")).Trim()
    $arguments = @((Get-FactoryNestedValue -Target $section -Name "arguments" -Default @()) | ForEach-Object { [string]$_ })
    if (-not $command) { throw "isolatedTestSetup.command is required when the hook is enabled." }
    if ($arguments.Count -eq 0 -or @($arguments | Where-Object { $_ -match '\{resultPath\}' }).Count -eq 0) {
        throw "isolatedTestSetup.arguments must include {resultPath} so Factory can verify the hook result."
    }
    foreach ($argument in $arguments) {
        if ($argument.Length -gt 4096 -or $argument -match '[\r\n]') {
            throw "isolatedTestSetup arguments must be single-line strings no longer than 4096 characters."
        }
        foreach ($placeholder in @([regex]::Matches($argument, '\{[^}]+\}') | ForEach-Object { [string]$_.Value })) {
            if ($placeholder -notin @("{repository}", "{worktree}", "{scope}", "{taskId}", "{commit}", "{resultPath}")) {
                throw "isolatedTestSetup argument uses unsupported placeholder '$placeholder'."
            }
        }
    }
    return [pscustomobject]@{ command = $command; arguments = $arguments }
}

function Invoke-FactoryIsolatedTestSetup {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$RepositoryRoot,
        [Parameter(Mandatory = $true)][string]$Worktree,
        [Parameter(Mandatory = $true)][ValidateSet("integrator", "release", "worker", "sync", "review")][string]$Scope,
        [Parameter(Mandatory = $true)][string]$TaskId,
        [Parameter(Mandatory = $true)][string]$ResultPath
    )

    $settings = Get-FactoryIsolatedTestSetupSettings -Config $Config
    if ($null -eq $settings) { return $null }
    $repositoryPath = [IO.Path]::GetFullPath($RepositoryRoot)
    $worktreePath = [IO.Path]::GetFullPath($Worktree)
    $resultFullPath = [IO.Path]::GetFullPath($ResultPath)
    $headResult = Invoke-FactoryNativeProcess -Command "git" -Arguments @("-C", $worktreePath, "rev-parse", "HEAD")
    if ([int]$headResult.exitCode -ne 0 -or -not [string]$headResult.stdout) {
        throw "Cannot resolve the $Scope candidate commit before isolated test setup."
    }
    $candidateCommit = ([string]$headResult.stdout).Trim()
    Remove-Item -LiteralPath $resultFullPath -Force -ErrorAction SilentlyContinue
    $values = @{
        "{repository}" = $repositoryPath
        "{worktree}" = $worktreePath
        "{scope}" = $Scope
        "{taskId}" = $TaskId
        "{commit}" = $candidateCommit
        "{resultPath}" = $resultFullPath
    }
    $arguments = @($settings.arguments | ForEach-Object {
        $value = [string]$_
        foreach ($entry in $values.GetEnumerator()) { $value = $value.Replace([string]$entry.Key, [string]$entry.Value) }
        $value
    })
    $run = Invoke-FactoryNativeProcess -Command ([string]$settings.command) -Arguments $arguments -WorkingDirectory $worktreePath
    if ([int]$run.exitCode -ne 0) {
        $detail = (Get-FactoryBoundedTextTail -Value (Remove-FactoryAnsiSequences -Value ([string]$run.output)) -MaximumLength 8192).Trim()
        throw "Isolated $Scope test setup failed: $detail"
    }
    if (-not (Test-Path -LiteralPath $resultFullPath -PathType Leaf)) {
        throw "Isolated $Scope test setup returned successfully without its required result file: $resultFullPath"
    }
    $result = Read-FactoryJson -Path $resultFullPath
    if ([int](Get-FactoryNestedValue -Target $result -Name "version" -Default 0) -ne 1) {
        throw "Isolated $Scope test setup returned an unsupported result version."
    }
    $reportedWorktreeText = [string](Get-FactoryNestedValue -Target $result -Name "candidateWorktree" -Default "")
    $reportedCommit = [string](Get-FactoryNestedValue -Target $result -Name "candidateCommit" -Default "")
    $wordpressRootText = [string](Get-FactoryNestedValue -Target $result -Name "wordpressRoot" -Default "")
    $wordpressConfigText = [string](Get-FactoryNestedValue -Target $result -Name "wordpressConfigPath" -Default "")
    $loadedCodePathText = [string](Get-FactoryNestedValue -Target $result -Name "loadedCodePath" -Default "")
    if (-not $reportedWorktreeText -or -not $reportedCommit -or -not $wordpressRootText -or -not $wordpressConfigText -or -not $loadedCodePathText) {
        throw "Isolated $Scope test setup must report candidateWorktree, candidateCommit, wordpressRoot, wordpressConfigPath, and loadedCodePath."
    }
    $reportedWorktree = [IO.Path]::GetFullPath($reportedWorktreeText)
    $wordpressRoot = [IO.Path]::GetFullPath($wordpressRootText)
    $wordpressConfigPath = [IO.Path]::GetFullPath($wordpressConfigText)
    $loadedCodePath = [IO.Path]::GetFullPath($loadedCodePathText)
    if (-not (Test-FactorySamePath -Left $reportedWorktree -Right $worktreePath) -or $reportedCommit -ne $candidateCommit) {
        throw "Isolated $Scope test setup did not attest the exact candidate worktree and commit."
    }
    if (-not (Test-Path -LiteralPath $wordpressRoot -PathType Container)) {
        throw "Isolated $Scope test setup reported a missing WordPress root: $wordpressRoot"
    }
    $wordpressRootPrefix = $wordpressRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (
        -not (Test-Path -LiteralPath $wordpressConfigPath -PathType Leaf) -or
        -not $wordpressConfigPath.StartsWith($wordpressRootPrefix, [StringComparison]::OrdinalIgnoreCase)
    ) {
        throw "Isolated $Scope test setup did not provide a config file inside its WordPress root: $wordpressConfigPath"
    }
    $worktreePrefix = $worktreePath.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not (Test-FactorySamePath -Left $loadedCodePath -Right $worktreePath) -and
        -not $loadedCodePath.StartsWith($worktreePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Isolated $Scope tests would load code outside the candidate worktree: $loadedCodePath"
    }
    if (-not (Test-Path -LiteralPath $loadedCodePath)) {
        throw "Isolated $Scope test setup reported a missing candidate code path: $loadedCodePath"
    }
    if (Test-FactorySamePath -Left $wordpressRoot -Right $repositoryPath) {
        throw "Isolated $Scope test setup reused the shared repository as its WordPress root."
    }
    $reportedEnvironment = Get-FactoryNestedValue -Target $result -Name "environment"
    $verifiedEnvironment = [ordered]@{}
    if ($null -ne $reportedEnvironment) {
        foreach ($property in @($reportedEnvironment.PSObject.Properties)) {
            $name = [string]$property.Name
            $value = [string]$property.Value
            if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$' -or $name -match '^(?i:PATH|PATHEXT|SystemRoot|ComSpec|CLAUDE_FACTORY_.+)$') {
                throw "Isolated $Scope test setup returned unsafe environment variable '$name'."
            }
            if ($value.Length -gt 8192 -or $value.IndexOf([char]0) -ge 0) {
                throw "Isolated $Scope test setup returned an unsafe value for '$name'."
            }
            $verifiedEnvironment[$name] = $value
        }
    }
    if ($verifiedEnvironment.Count -eq 0) {
        throw "Isolated $Scope test setup must return environment variables that bind test commands to the candidate-specific WordPress root and config."
    }
    return [pscustomobject][ordered]@{
        enabled = $true
        scope = $Scope
        candidateWorktree = $worktreePath
        candidateCommit = $candidateCommit
        wordpressRoot = $wordpressRoot
        wordpressConfigPath = $wordpressConfigPath
        loadedCodePath = $loadedCodePath
        environment = [pscustomobject]$verifiedEnvironment
        summary = [string](Get-FactoryNestedValue -Target $result -Name "summary" -Default "Candidate-specific test environment verified.")
    }
}

function Get-FactoryTestDatabaseSettings {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$RepositoryRoot
    )

    $section = Get-FactoryNestedValue -Target $Config -Name "testDatabaseIsolation"
    if ($null -eq $section -or -not [bool](Get-FactoryNestedValue -Target $section -Name "enabled" -Default $false)) {
        return $null
    }

    $provider = ([string](Get-FactoryNestedValue -Target $section -Name "provider" -Default "postgresql")).ToLowerInvariant()
    if ($provider -notin @("postgresql", "postgres")) {
        throw "Unsupported test database isolation provider '$provider'. Only PostgreSQL is currently supported."
    }

    $prefix = ([string](Get-FactoryNestedValue -Target $section -Name "databasePrefix" -Default "")).ToLowerInvariant()
    $prefix = ($prefix -replace '[^a-z0-9_]', '_') -replace '_+', '_'
    $prefix = $prefix.Trim('_')
    if (-not $prefix) { throw "testDatabaseIsolation.databasePrefix is required when isolation is enabled." }
    if ($prefix[0] -match '[0-9]') { $prefix = "factory_$prefix" }

    $repositoryFull = [IO.Path]::GetFullPath($RepositoryRoot).TrimEnd('\', '/')
    $environmentFile = [string](Get-FactoryNestedValue -Target $section -Name "connectionEnvironmentFile" -Default ".env")
    $environmentPath = [IO.Path]::GetFullPath((Join-Path $repositoryFull $environmentFile))
    $repositoryPrefix = $repositoryFull + [IO.Path]::DirectorySeparatorChar
    if (
        -not $environmentPath.Equals($repositoryFull, [StringComparison]::OrdinalIgnoreCase) -and
        -not $environmentPath.StartsWith($repositoryPrefix, [StringComparison]::OrdinalIgnoreCase)
    ) {
        throw "Test database connection environment file must stay inside the repository: $environmentFile"
    }

    $maintenanceFile = [string](Get-FactoryNestedValue $section 'maintenanceEnvironmentFile' '')
    $maintenancePath = $environmentPath
    if ($maintenanceFile) {
        $maintenancePath = [IO.Path]::GetFullPath((Join-Path $repositoryFull $maintenanceFile))
        if (-not $maintenancePath.StartsWith($repositoryPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Test database maintenance environment file must stay inside the repository.'
        }
        foreach ($relative in @(Get-FactoryNestedValue $Config 'copyIgnoredFiles' @())) {
            if (-not $relative) { continue }
            $copyPath = Join-Path $repositoryFull $relative
            if ((Test-FactorySamePath $maintenancePath $copyPath) -or (Test-FactoryPathInsideRoot $maintenancePath $copyPath)) {
                throw 'Keep test database maintenance credentials outside copyIgnoredFiles.'
            }
        }
    }

    return [pscustomobject]@{
        enabled = $true
        provider = "postgresql"
        databasePrefix = $prefix
        connectionEnvironmentPath = $environmentPath
        maintenanceEnvironmentPath = $maintenancePath
        databaseEnvironmentVariable = [string](Get-FactoryNestedValue -Target $section -Name "databaseEnvironmentVariable" -Default "DB_DATABASE")
        hostEnvironmentVariable = [string](Get-FactoryNestedValue -Target $section -Name "hostEnvironmentVariable" -Default "DB_HOST")
        portEnvironmentVariable = [string](Get-FactoryNestedValue -Target $section -Name "portEnvironmentVariable" -Default "DB_PORT")
        usernameEnvironmentVariable = [string](Get-FactoryNestedValue -Target $section -Name "usernameEnvironmentVariable" -Default "DB_USERNAME")
        passwordEnvironmentVariable = [string](Get-FactoryNestedValue -Target $section -Name "passwordEnvironmentVariable" -Default "DB_PASSWORD")
        maintenanceDatabase = [string](Get-FactoryNestedValue -Target $section -Name "maintenanceDatabase" -Default "postgres")
        clientCommand = [string](Get-FactoryNestedValue -Target $section -Name "clientCommand" -Default "psql")
    }
}

function Get-FactoryTestDatabaseName {
    param(
        [Parameter(Mandatory = $true)]$Settings,
        [ValidateSet("worker", "integrator", "release")][string]$Scope,
        [string]$TaskId = "",
        [switch]$LegacyWorkerLength
    )

    $suffix = switch ($Scope) {
        "worker" {
            if (-not $TaskId) { throw "TaskId is required for worker test database isolation." }
            $safeTask = ($TaskId.ToLowerInvariant() -replace '[^a-z0-9]', '_') -replace '_+', '_'
            $safeTask = $safeTask.Trim('_')
            if (-not $safeTask) { throw "TaskId '$TaskId' cannot produce a safe PostgreSQL database name." }
            "worker_$safeTask"
            break
        }
        default { $Scope }
    }

    $candidate = "$([string]$Settings.databasePrefix)_$suffix"
    # Leave room for Laravel's _test_9999 parallel-process suffix. The legacy
    # length is accepted only when cleaning up databases assigned before this cap.
    $maximumLength = if ($Scope -eq "worker" -and -not $LegacyWorkerLength) { 53 } else { 63 }
    if ($candidate.Length -le $maximumLength) { return $candidate }

    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($candidate)
        $hash = ([BitConverter]::ToString($algorithm.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant().Substring(0, 10)
    } finally {
        $algorithm.Dispose()
    }
    return $candidate.Substring(0, ($maximumLength - 11)).TrimEnd('_') + "_" + $hash
}

function Test-FactoryWorkerTestDatabaseName {
    param($Settings, [string]$TaskId, [string]$DatabaseName)
    if (-not $DatabaseName) { return $false }
    $current = Get-FactoryTestDatabaseName -Settings $Settings -Scope worker -TaskId $TaskId
    $legacy = Get-FactoryTestDatabaseName -Settings $Settings -Scope worker -TaskId $TaskId -LegacyWorkerLength
    return $DatabaseName -ceq $current -or $DatabaseName -ceq $legacy
}

function Invoke-FactoryPostgresMaintenance {
    param(
        [Parameter(Mandatory = $true)]$Settings,
        [Parameter(Mandatory = $true)][string]$Sql
    )

    $values = Read-FactoryEnvironmentFile -Path ([string]$Settings.connectionEnvironmentPath)
    $hostName = [string]$values[[string]$Settings.hostEnvironmentVariable]
    if (-not $hostName) { $hostName = "127.0.0.1" }
    $port = [string]$values[[string]$Settings.portEnvironmentVariable]
    if (-not $port) { $port = "5432" }
    # Optional provisioning identity. Only the local psql maintenance process
    # uses it. Both identities always target the same host and port.
    $maintenancePath = Get-FactoryNestedValue $Settings 'maintenanceEnvironmentPath' $Settings.connectionEnvironmentPath
    if ($maintenancePath -cne $Settings.connectionEnvironmentPath) {
        $values = Read-FactoryEnvironmentFile -Path $maintenancePath
    }
    $username = [string]$values[[string]$Settings.usernameEnvironmentVariable]
    if (-not $username) {
        throw "Test database connection file has no $($Settings.usernameEnvironmentVariable)."
    }
    $password = [string]$values[[string]$Settings.passwordEnvironmentVariable]

    $processEnvironment = @{
        PGPASSWORD = $password
        PGCONNECT_TIMEOUT = "10"
        PGAPPNAME = "claude-factory"
    }
    $result = Invoke-FactoryNativeProcess `
        -Command ([string]$Settings.clientCommand) `
        -Arguments @(
            "-X", "-q", "-v", "ON_ERROR_STOP=1",
            "-h", $hostName,
            "-p", $port,
            "-U", $username,
            "-d", ([string]$Settings.maintenanceDatabase),
            "-tAc", $Sql
        ) `
        -Environment $processEnvironment
    if ([int]$result.exitCode -ne 0) {
        throw "PostgreSQL test database command failed: $($result.output)"
    }
    return $result
}

function New-FactoryWorkerEnvironment {
    param($Context, $Task, [string]$Worktree, [string]$PromptPath, $DatabaseSettings = $null, [string]$DatabaseName = "")

    # Null entries remove inherited values from the child's private environment.
    # Never mutate the launcher environment while preparing another worker.
    $environment = @{}
    foreach ($name in [Environment]::GetEnvironmentVariables("Process").Keys) {
        if ([string]$name -match '^(DB_|PG)|^DATABASE_URL$|^CLAUDE_FACTORY_(PROMPT_PATH|TASK_ID|WORKTREE|ORCHESTRATOR|REAL_GIT|EXPECTED_)') {
            $environment[[string]$name] = $null
        }
    }
    if ($null -ne $DatabaseSettings) {
        foreach ($property in @("databaseEnvironmentVariable", "hostEnvironmentVariable", "portEnvironmentVariable", "usernameEnvironmentVariable", "passwordEnvironmentVariable")) {
            $name = [string]$DatabaseSettings.$property
            if ($name) { $environment[$name] = $null }
        }
        if (-not $DatabaseName) { throw "Worker '$($Task.id)' has no assigned isolated test database." }
        if (-not (Test-FactoryWorkerTestDatabaseName -Settings $DatabaseSettings -TaskId ([string]$Task.id) -DatabaseName $DatabaseName)) {
            throw "Worker '$($Task.id)' has a mismatched isolated test database."
        }
        foreach ($entry in (Get-FactoryTestDatabaseProcessEnvironment -Settings $DatabaseSettings -DatabaseName $DatabaseName).GetEnumerator()) {
            $environment[[string]$entry.Key] = [string]$entry.Value
        }
    }
    $environment.CLAUDE_FACTORY_TASK_ID = [string]$Task.id
    $environment.CLAUDE_FACTORY_WORKTREE = [IO.Path]::GetFullPath($Worktree)
    $environment.CLAUDE_FACTORY_PROMPT_PATH = [IO.Path]::GetFullPath($PromptPath)
    $environment.CLAUDE_FACTORY_REPOSITORY = [string]$Context.repositoryRoot
    $environment.CLAUDE_FACTORY_PLUGIN_ROOT = [string]$Context.pluginRoot
    $environment.CLAUDE_FACTORY_HOME = [string]$Context.runtimeHome
    $environment.CLAUDE_FACTORY_EVENT_ACTOR = 'worker'
    return $environment
}

function Format-FactoryWorkerGuardDiagnostic {
    param([string]$Expected, [AllowNull()][AllowEmptyString()][string]$Actual, [string]$Source)

    $parentId = '<unavailable>'
    try { $parentId = [string](Get-CimInstance Win32_Process -Filter "ProcessId = $PID" -ErrorAction Stop).ParentProcessId }
    catch {
        # Diagnostic capture must survive an unavailable CIM module. Read WMI
        # through .NET as a fallback, without relying on module autoload.
        try {
            Add-Type -AssemblyName System.Management
            $processInfo = New-Object System.Management.ManagementObject("Win32_Process.Handle='$PID'")
            try { $parentId = [string]$processInfo.GetPropertyValue('ParentProcessId') }
            finally { $processInfo.Dispose() }
        } catch {}
    }
    $display = if ([string]::IsNullOrEmpty($Actual)) { '<empty>' } else { $Actual.Replace("`r", '\r').Replace("`n", '\n').Replace("'", "''") }
    return "Expected: '$Expected'`nActual ($Source): '$display'`nProcess: guard PID=$PID; parent PID=$parentId (not proof of the daemon environment donor)."
}

function Assert-FactoryWorkerEnvironment {
    param($Task, $DatabaseSettings)

    if ($null -ne $DatabaseSettings) {
        $expected = [string]$Task.testDatabase
        if (-not (Test-FactoryWorkerTestDatabaseName -Settings $DatabaseSettings -TaskId ([string]$Task.id) -DatabaseName $expected)) {
            $expected = Get-FactoryTestDatabaseName -Settings $DatabaseSettings -Scope worker -TaskId ([string]$Task.id)
        }
        $variable = [string]$DatabaseSettings.databaseEnvironmentVariable
        $actual = [Environment]::GetEnvironmentVariable($variable, "Process")
        if ([string]$Task.testDatabase -cne $expected) {
            throw ("Factory worker environment mismatch for task '$($Task.id)': $variable must be its assigned isolated database '$expected'. Relaunch this worker before running tests.`n" +
                (Format-FactoryWorkerGuardDiagnostic -Expected $expected -Actual ([string]$Task.testDatabase) -Source 'ledger task.testDatabase'))
        }
        # Claude's daemon, not the --bg client, supplies the worker environment.
        # Absence asserts nothing. An explicitly foreign database is still unsafe.
        if ($actual -and $actual -cne $expected) {
            throw ("Factory worker environment mismatch for task '$($Task.id)': $variable carries a foreign database. Stop and report this; do not overwrite inherited values to bypass the guard.`n" +
                (Format-FactoryWorkerGuardDiagnostic -Expected $expected -Actual $actual -Source "process environment $variable"))
        }
    }
    if ($env:CLAUDE_FACTORY_TASK_ID -and $env:CLAUDE_FACTORY_TASK_ID -ne [string]$Task.id) {
        throw ("Factory worker environment belongs to another task. Relaunch worker '$($Task.id)'.`n" +
            (Format-FactoryWorkerGuardDiagnostic -Expected ([string]$Task.id) -Actual $env:CLAUDE_FACTORY_TASK_ID -Source 'process environment CLAUDE_FACTORY_TASK_ID'))
    }
}

function Get-FactoryTestDatabaseProcessEnvironment {
    param(
        [Parameter(Mandatory = $true)]$Settings,
        [Parameter(Mandatory = $true)][string]$DatabaseName
    )

    $values = Read-FactoryEnvironmentFile -Path ([string]$Settings.connectionEnvironmentPath)
    $environment = @{}
    foreach ($property in @(
        "hostEnvironmentVariable",
        "portEnvironmentVariable",
        "usernameEnvironmentVariable",
        "passwordEnvironmentVariable"
    )) {
        $variableName = [string]$Settings.$property
        if ($variableName -and $values.ContainsKey($variableName)) {
            $environment[$variableName] = [string]$values[$variableName]
        }
    }
    $environment[[string]$Settings.databaseEnvironmentVariable] = $DatabaseName
    return $environment
}

function Initialize-FactoryTestDatabase {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$RepositoryRoot,
        [ValidateSet("worker", "integrator", "release")][string]$Scope,
        [string]$TaskId = "",
        [string]$DatabaseName = ""
    )

    $settings = Get-FactoryTestDatabaseSettings -Config $Config -RepositoryRoot $RepositoryRoot
    if ($null -eq $settings) {
        return [pscustomobject]@{ enabled = $false; name = $null; environmentVariable = $null; created = $false }
    }

    $name = Get-FactoryTestDatabaseName -Settings $settings -Scope $Scope -TaskId $TaskId
    if ($DatabaseName) {
        if ($Scope -eq "worker") {
            if (-not (Test-FactoryWorkerTestDatabaseName -Settings $settings -TaskId $TaskId -DatabaseName $DatabaseName)) {
                throw "Refusing to initialize unexpected worker test database '$DatabaseName'."
            }
        } elseif ($DatabaseName -cne $name) {
            throw "Refusing to initialize unexpected test database '$DatabaseName'."
        }
        $name = $DatabaseName
    }
    $exists = Invoke-FactoryPostgresMaintenance -Settings $settings -Sql "SELECT 1 FROM pg_database WHERE datname = '$name'"
    $created = $false
    if (-not ([string]$exists.stdout).Trim()) {
        try {
            $null = Invoke-FactoryPostgresMaintenance -Settings $settings -Sql "CREATE DATABASE $name"
            $created = $true
        } catch {
            # A concurrent idempotent initializer may win the create race.
            $recheck = Invoke-FactoryPostgresMaintenance -Settings $settings -Sql "SELECT 1 FROM pg_database WHERE datname = '$name'"
            if (-not ([string]$recheck.stdout).Trim()) { throw }
        }
    }

    return [pscustomobject]@{
        enabled = $true
        name = $name
        environmentVariable = [string]$settings.databaseEnvironmentVariable
        created = $created
    }
}

function Remove-FactoryTestDatabase {
    param(
        [Parameter(Mandatory = $true)]$Config,
        [Parameter(Mandatory = $true)][string]$RepositoryRoot,
        [ValidateSet("worker", "integrator", "release")][string]$Scope,
        [string]$TaskId = "",
        [string]$DatabaseName = ""
    )

    $settings = Get-FactoryTestDatabaseSettings -Config $Config -RepositoryRoot $RepositoryRoot
    if ($null -eq $settings) {
        if ($DatabaseName) {
            throw "Task records isolated test database '$DatabaseName', but testDatabaseIsolation is disabled. Re-enable its configuration before cleanup."
        }
        return [pscustomobject]@{ enabled = $false; name = $null; removed = $false; removedNames = @() }
    }
    if (-not $DatabaseName) {
        return [pscustomobject]@{ enabled = $true; name = $null; removed = $false; removedNames = @() }
    }

    $expected = Get-FactoryTestDatabaseName -Settings $settings -Scope $Scope -TaskId $TaskId
    $legacyExpected = if ($Scope -eq "worker") {
        Get-FactoryTestDatabaseName -Settings $settings -Scope worker -TaskId $TaskId -LegacyWorkerLength
    } else { $expected }
    if ($DatabaseName -cne $expected -and $DatabaseName -cne $legacyExpected) {
        throw "Refusing to drop unexpected test database '$DatabaseName'; expected '$expected'."
    }

    $removedNames = New-Object System.Collections.Generic.List[string]
    if ($Scope -eq "worker") {
        $escapedBase = [regex]::Escape($DatabaseName)
        $siblings = Invoke-FactoryPostgresMaintenance -Settings $settings -Sql "SELECT datname FROM pg_database WHERE datname ~ '^${escapedBase}_test_[0-9]+$' ORDER BY datname"
        foreach ($sibling in @(([string]$siblings.stdout) -split '[\r\n]+' | Where-Object { $_ })) {
            $name = ([string]$sibling).Trim()
            if ($name -cnotmatch "^${escapedBase}_test_[0-9]+$") {
                throw "PostgreSQL returned an unexpected parallel test database '$name'."
            }
            $null = Invoke-FactoryPostgresMaintenance -Settings $settings -Sql "DROP DATABASE $name WITH (FORCE)"
            $removedNames.Add($name)
        }
    }

    $exists = Invoke-FactoryPostgresMaintenance -Settings $settings -Sql "SELECT 1 FROM pg_database WHERE datname = '$DatabaseName'"
    if (([string]$exists.stdout).Trim()) {
        $null = Invoke-FactoryPostgresMaintenance -Settings $settings -Sql "DROP DATABASE $DatabaseName WITH (FORCE)"
        $removedNames.Add($DatabaseName)
    }
    return [pscustomobject]@{
        enabled = $true
        name = $DatabaseName
        removed = $removedNames.Count -gt 0
        removedNames = @($removedNames.ToArray())
    }
}

function Get-FactoryOrphanedWorkerTestDatabases {
    param(
        [Parameter(Mandatory = $true)]$Settings,
        [object[]]$Tasks = @()
    )

    $escapedPrefix = [regex]::Escape([string]$Settings.databasePrefix)
    # Catalog OIDs provide a useful creation-order approximation; PostgreSQL
    # does not record a database creation timestamp.
    $listed = Invoke-FactoryPostgresMaintenance -Settings $Settings -Sql "SELECT datname FROM pg_database WHERE datname ~ '^${escapedPrefix}_worker_[a-z0-9_]+$' ORDER BY oid, datname"
    $activeBases = New-Object System.Collections.Generic.List[string]
    foreach ($task in $Tasks) {
        if ([string]$task.status -in @("done", "rejected")) { continue }
        $taskId = [string]$task.id
        if (-not $taskId) { continue }
        $current = Get-FactoryTestDatabaseName -Settings $Settings -Scope worker -TaskId $taskId
        $activeBases.Add($current)
        $legacy = Get-FactoryTestDatabaseName -Settings $Settings -Scope worker -TaskId $taskId -LegacyWorkerLength
        if ($legacy -cne $current) { $activeBases.Add($legacy) }
    }
    $orphans = New-Object System.Collections.Generic.List[string]
    foreach ($line in @(([string]$listed.stdout) -split '[\r\n]+' | Where-Object { $_ })) {
        $name = ([string]$line).Trim()
        if ($name -cnotmatch "^${escapedPrefix}_worker_[a-z0-9_]+$") {
            throw "PostgreSQL returned an unexpected worker database '$name'."
        }
        $owned = $false
        foreach ($base in $activeBases) {
            if ($name -cmatch "^$([regex]::Escape($base))(?:_test_[0-9]+)?$") {
                $owned = $true
                break
            }
        }
        if (-not $owned) { $orphans.Add($name) }
    }
    return $orphans.ToArray()
}

function Test-FactorySamePath {
    param(
        [Parameter(Mandatory = $true)][string]$Left,
        [Parameter(Mandatory = $true)][string]$Right
    )

    try {
        $leftFull = [IO.Path]::GetFullPath($Left).TrimEnd('\', '/')
        $rightFull = [IO.Path]::GetFullPath($Right).TrimEnd('\', '/')
        return $leftFull.Equals($rightFull, [StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Test-FactoryPathWithin {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Parent
    )

    try {
        $pathFull = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
        $parentFull = [IO.Path]::GetFullPath($Parent).TrimEnd('\', '/')
        $prefix = $parentFull + [IO.Path]::DirectorySeparatorChar
        return $pathFull.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Test-FactoryTerminalAgentRow {
    param([Parameter(Mandatory = $true)]$Row)

    # Claude can report a completed turn (done/idle) while its background
    # process still owns the conversation. A reported PID must be stopped or
    # attached through Claude before attempting to resume that conversation.
    if ($null -ne $Row.PSObject.Properties["pid"] -and [long]$Row.pid -gt 0) {
        return $false
    }
    $terminal = @("done", "stopped", "failed")
    $state = if ($null -ne $Row.PSObject.Properties["state"]) { [string]$Row.state } else { "" }
    $status = if ($null -ne $Row.PSObject.Properties["status"]) { [string]$Row.status } else { "" }
    return $state -in $terminal -or $status -in $terminal
}

function Get-FactoryClaudeAgentRows {
    param([Parameter(Mandatory = $true)][string]$ClaudeCommand)

    $result = Invoke-FactoryNativeProcess -Claude -Command $ClaudeCommand -Arguments @("agents", "--json", "--all")
    if ($result.exitCode -ne 0) {
        throw "Failed to query Claude background sessions: $($result.output)"
    }
    if (-not $result.stdout) { return @() }
    return @(($result.stdout | ConvertFrom-Json -DateKind String) | ForEach-Object { $_ })
}

function Stop-FactoryClaudeSessionAndWait {
    param(
        [Parameter(Mandatory = $true)][string]$ClaudeCommand,
        [Parameter(Mandatory = $true)][string]$BackgroundId,
        [int]$TimeoutMilliseconds = 5000
    )

    $stopResult = Invoke-FactoryNativeProcess -Claude -Command $ClaudeCommand -Arguments @("stop", $BackgroundId)
    if ($stopResult.exitCode -ne 0) {
        throw "Failed to stop background session '$BackgroundId': $($stopResult.output)"
    }

    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMilliseconds)
    do {
        $rows = @(Get-FactoryClaudeAgentRows -ClaudeCommand $ClaudeCommand)
        $row = @($rows | Where-Object {
            $null -ne $_.PSObject.Properties["id"] -and
            [string]$_.id -eq $BackgroundId
        } | Select-Object -First 1)
        if ($row.Count -eq 0) { return }
        $hasPid = (
            $null -ne $row[0].PSObject.Properties["pid"] -and
            [long]$row[0].pid -gt 0
        )
        if (-not $hasPid -and (Test-FactoryTerminalAgentRow -Row $row[0])) { return }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $deadline)

    throw "Background session '$BackgroundId' is still live after $TimeoutMilliseconds ms and may still hold its worktree."
}

function Remove-FactoryAgentSessionRow {
    param(
        [Parameter(Mandatory = $true)][string]$ClaudeCommand,
        [Parameter(Mandatory = $true)][string]$BackgroundId
    )

    $removeResult = Invoke-FactoryNativeProcess -Claude -Command $ClaudeCommand -Arguments @("rm", $BackgroundId)
    if ($removeResult.exitCode -eq 0) {
        return [pscustomobject]@{ id = $BackgroundId; removed = $true; alreadyGone = $false; warning = $null }
    }

    try {
        $stillPresent = @(
            Get-FactoryClaudeAgentRows -ClaudeCommand $ClaudeCommand |
                Where-Object {
                    $null -ne $_.PSObject.Properties["id"] -and
                    [string]$_.id -eq $BackgroundId
                }
        ).Count -gt 0
        if (-not $stillPresent) {
            return [pscustomobject]@{ id = $BackgroundId; removed = $true; alreadyGone = $true; warning = $null }
        }
    } catch {
        # Preserve the original rm failure below; the verification query is best effort.
    }

    $detail = if ($removeResult.output) { $removeResult.output } else { "exit code $($removeResult.exitCode)" }
    return [pscustomobject]@{
        id = $BackgroundId
        removed = $false
        alreadyGone = $false
        warning = "Agent View session '$BackgroundId' could not be removed: $detail"
    }
}

function Remove-FactoryTaskAgentSessions {
    <#
    Removes only background Agent View rows owned by one factory task. `claude
    rm` removes the Agent View index row but, as verified with Claude Code
    2.1.228, leaves the JSONL transcript under ~/.claude/projects intact.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ClaudeCommand,
        [Parameter(Mandatory = $true)][string]$TaskId,
        [string]$Worktree = "",
        [string]$KeepId = "",
        [AllowNull()]$Session = $null
    )

    $recordedId = [string](Get-FactoryNestedValue $Session 'id' '')
    $recordedSessionId = [string](Get-FactoryNestedValue $Session 'sessionId' '')
    $safeTaskId = ConvertTo-FactoryTaskArtifactName -TaskId $TaskId
    $attemptLeafPattern = '^worker-' + [regex]::Escape($safeTaskId) + '-a[1-9][0-9]*$'
    $worktreeParent = if ($Worktree) { [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($Worktree).TrimEnd('\', '/')) } else { '' }
    $separator = ' ' + [char]0x00B7 + ' '
    $orchestratorPattern = '^(?:Claude Factory Orchestrator|Factory(?: |' + [regex]::Escape($separator) +
        ')[A-Za-z][A-Za-z0-9_-]{0,31})(?: \([1-9][0-9]*\))?$'
    $candidates = @()
    foreach ($row in @(Get-FactoryClaudeAgentRows -ClaudeCommand $ClaudeCommand)) {
        $kind = if ($null -ne $row.PSObject.Properties["kind"]) { [string]$row.kind } else { "" }
        if ($kind -ne "background") { continue }
        if ($null -eq $row.PSObject.Properties["id"] -or -not [string]$row.id) { continue }

        $rowId = [string]$row.id
        if ($KeepId -and $rowId -eq $KeepId) { continue }
        $rowName = if ($null -ne $row.PSObject.Properties["name"]) { [string]$row.name } else { "" }
        if ($rowName -cmatch $orchestratorPattern) { continue }
        $rowCwd = if ($null -ne $row.PSObject.Properties["cwd"]) { [string]$row.cwd } else { "" }
        $matchesWorktree = [bool]($Worktree -and $rowCwd -and (Test-FactorySamePath -Left $rowCwd -Right $Worktree))
        $matchesPreviousAttempt = $false
        if ($worktreeParent -and $rowCwd -and -not $matchesWorktree) {
            $rowPath = [IO.Path]::GetFullPath($rowCwd).TrimEnd('\', '/')
            $rowParent = [IO.Path]::GetDirectoryName($rowPath)
            $matchesPreviousAttempt = $rowParent -and
                (Test-FactorySamePath -Left $rowParent -Right $worktreeParent) -and
                [IO.Path]::GetFileName($rowPath) -cmatch $attemptLeafPattern
        }
        $rowSessionId = [string](Get-FactoryNestedValue $row 'sessionId' '')
        $matchesIdentity = ($recordedId -and $rowId -eq $recordedId) -or
            ($recordedSessionId -and $rowSessionId -eq $recordedSessionId)
        # Labels and task IDs can repeat across factories. A display-name
        # match alone must never authorize stopping a different repository's
        # worker. Path comparison works even after the worktree is removed.
        if ($Worktree -and $rowCwd -and -not $matchesWorktree -and -not $matchesPreviousAttempt) { continue }
        if ($matchesWorktree -or $matchesPreviousAttempt -or $matchesIdentity) { $candidates += $row }
    }

    $stopped = @()
    $removed = @()
    $alreadyGone = @()
    $stopFailures = @()
    $removeFailures = @()

    # Stop every live process before removing any Agent View row. If a process
    # survives, callers can abort before touching the worktree.
    foreach ($row in @($candidates)) {
        $hasPid = $null -ne $row.PSObject.Properties["pid"] -and [long]$row.pid -gt 0
        if (-not $hasPid -and (Test-FactoryTerminalAgentRow -Row $row)) { continue }
        $rowId = [string]$row.id
        try {
            Stop-FactoryClaudeSessionAndWait -ClaudeCommand $ClaudeCommand -BackgroundId $rowId
            $stopped += $rowId
        } catch {
            $stopFailures += [pscustomobject]@{ id = $rowId; warning = $_.Exception.Message }
        }
    }

    if ($stopFailures.Count -eq 0) {
        foreach ($row in @($candidates)) {
            $rowId = [string]$row.id
            $result = Remove-FactoryAgentSessionRow -ClaudeCommand $ClaudeCommand -BackgroundId $rowId
            if ($result.removed) {
                $removed += $rowId
                if ($result.alreadyGone) { $alreadyGone += $rowId }
            } else {
                $removeFailures += [pscustomobject]@{ id = $rowId; warning = [string]$result.warning }
            }
        }
    }

    return [pscustomobject]@{
        matchedAgentSessions = @($candidates | ForEach-Object { [string]$_.id })
        stoppedAgentSessions = @($stopped)
        removedAgentSessions = @($removed)
        alreadyGoneAgentSessions = @($alreadyGone)
        stopFailures = @($stopFailures)
        removeFailures = @($removeFailures)
        warnings = @(@($stopFailures) + @($removeFailures) | ForEach-Object { [string]$_.warning })
    }
}

function Test-FactoryPathInsideRoot {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Root
    )

    $fullPath = [IO.Path]::GetFullPath($Path).TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )
    $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd(
        [IO.Path]::DirectorySeparatorChar,
        [IO.Path]::AltDirectorySeparatorChar
    )
    return $fullPath.StartsWith(
        $fullRoot + [IO.Path]::DirectorySeparatorChar,
        [StringComparison]::OrdinalIgnoreCase
    )
}

function Assert-FactoryWorkerLocation {
    param($Context, [string]$TaskId, [string]$Worktree, [string]$Branch)

    if ($Branch -and $Branch -cnotlike 'factory-worker/?*') {
        throw "Task '$TaskId' uses unsafe branch '$Branch'."
    }
    if ($Worktree -and -not (Test-FactoryPathInsideRoot $Worktree $Context.worktreeRoot)) {
        throw "Worker path '$Worktree' is outside '$($Context.worktreeRoot)'. Run 'factory inspect $TaskId' and restore the worktree under the current project root before retrying."
    }
}

function Test-FactoryRegisteredWorktree {
    param([string]$RepositoryRoot, [string]$Worktree, [string]$Branch)

    # NUL framing keeps quoted, non-ASCII and whitespace-containing paths literal.
    $list = @(& git -C $RepositoryRoot worktree list --porcelain -z)
    if ($LASTEXITCODE -ne 0 -or -not $list.Count -or -not $list[0].StartsWith('worktree ')) {
        throw 'Cannot verify the Git worktree registry.'
    }
    foreach ($record in (($list -join "`n") -split "`0`0")) {
        if (-not $record) { continue }
        $fields = $record.Split("`0")
        if (-not $fields[0].StartsWith('worktree ')) { throw 'Cannot parse the Git worktree registry.' }
        if (-not (Test-FactorySamePath $fields[0].Substring(9) $Worktree)) { continue }
        if ($Branch -and $fields -cnotcontains "branch refs/heads/$Branch") {
            throw "Worker path '$Worktree' is not registered on recorded branch '$Branch'."
        }
        return $true
    }
    return $false
}

function Test-FactoryWorkerDirectory {
    param($Context, [string]$Worktree)

    # Inspect path components from the container down. A junction must not
    # turn an in-root residue check or a new checkout into access elsewhere.
    $path = [string]$Context.worktreeContainer
    if (-not (Test-FactoryPathInsideRoot $Worktree $path)) { throw "Worker path '$Worktree' is outside '$path'." }
    $relative = [IO.Path]::GetRelativePath($path, $Worktree)
    foreach ($part in @('') + $relative.Split([IO.Path]::DirectorySeparatorChar)) {
        if ($part) { $path = [IO.Path]::Combine($path, $part) }
        try { $attributes = [IO.File]::GetAttributes($path) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return $false }
        if (($attributes -band [IO.FileAttributes]::ReparsePoint) -or -not ($attributes -band [IO.FileAttributes]::Directory)) {
            throw "Worker path '$path' is a reparse point or not a directory."
        }
    }
    return $true
}

function Test-FactoryWorkerWorktree {
    param($Context, [string]$TaskId, [string]$Worktree, [string]$Branch,
        [switch]$AllowCreation, [switch]$ForRemoval, [switch]$AllowResidue)

    Assert-FactoryWorkerLocation $Context $TaskId $Worktree $Branch
    if (-not $Worktree) {
        if ($AllowCreation -or $ForRemoval) { return $false }
        throw "Task '$TaskId' has no usable retained worktree."
    }
    $registered = Test-FactoryRegisteredWorktree $Context.repositoryRoot $Worktree $Branch
    if (-not (Test-FactoryWorkerDirectory $Context $Worktree)) {
        if ($ForRemoval -or ($AllowCreation -and -not $registered)) { return $registered }
        throw "Task '$TaskId' has no usable retained worktree at '$Worktree'."
    }
    if (-not $registered) {
        # Only an interrupted cleanup or a final discard can remove a leftover
        # directory. Never treat another Git checkout as residue.
        if ($ForRemoval -and $AllowResidue -and -not (Test-Path -LiteralPath (Join-Path $Worktree '.git'))) {
            return $false
        }
        throw "Worker path '$Worktree' is not a registered Git worktree. Run 'factory inspect $TaskId'."
    }

    # The registered directory could have been replaced since Git recorded it.
    $common = & git -C $Context.repositoryRoot rev-parse --path-format=absolute --git-common-dir
    if ($LASTEXITCODE -ne 0) { throw 'Cannot verify repository ownership.' }
    $checkout = @(& git -C $Worktree rev-parse --path-format=absolute --show-toplevel --git-common-dir --symbolic-full-name HEAD)
    if ($LASTEXITCODE -ne 0 -or $checkout.Count -ne 3 -or
        -not (Test-FactorySamePath $checkout[0] $Worktree) -or -not (Test-FactorySamePath $checkout[1] $common) -or
        $checkout[2] -cne "refs/heads/$Branch") {
        throw "Cannot verify worker worktree '$Worktree' on recorded branch '$Branch'. Run 'factory inspect $TaskId'."
    }
    return $true
}

function Test-FactoryWorkerBranchExists {
    param([string]$RepositoryRoot, [string]$Branch)

    if (-not $Branch) { return $false }
    & git -C $RepositoryRoot show-ref --verify --quiet "refs/heads/$Branch"
    if ($LASTEXITCODE -notin @(0, 1)) { throw "Cannot verify worker branch '$Branch'." }
    return $LASTEXITCODE -eq 0
}

function Get-FactoryWorkerHistoryBlock {
    param($Context, $Config, [string]$TaskId, [string]$Branch, [switch]$AllowLocalBase)

    $remote = if ($Config.remote) { $Config.remote } else { 'origin' }
    $development = if ($Config.developmentBranch) { $Config.developmentBranch } else { 'develop' }
    $base = "refs/remotes/$remote/$development"
    if ($AllowLocalBase) {
        # Retry is local. Launch repeats the check against the freshly fetched ref.
        & git -C $Context.repositoryRoot show-ref --verify --quiet $base
        if ($LASTEXITCODE -eq 1) { $base = "refs/heads/$development" }
        elseif ($LASTEXITCODE -ne 0) { throw "Cannot verify development ref '$base'." }
    }
    $mergeBase = Invoke-FactoryNativeProcess git @('-C', $Context.repositoryRoot, 'merge-base', "refs/heads/$Branch", $base) -TimeoutSeconds 10
    if ($mergeBase.exitCode -eq 1 -and -not $mergeBase.stdout) {
        return "Worker branch '$Branch' has no common ancestor with development branch '$base'. Inspect the history break before discarding with 'factory reject $TaskId --yes'."
    }
    if ($mergeBase.exitCode -ne 0 -or -not $mergeBase.stdout) {
        throw "Cannot verify shared history between '$Branch' and '$base'. Run 'factory inspect $TaskId'."
    }
}

function Resolve-FactorySyncGit {
    $candidate = ([string]$env:CLAUDE_FACTORY_REAL_GIT).Trim()
    if ($candidate) {
        $candidate = [IO.Path]::GetFullPath($candidate)
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            throw "CLAUDE_FACTORY_REAL_GIT does not identify an existing file: $candidate"
        }
    } else {
        $commandName = if ($env:OS -eq "Windows_NT") { "git.exe" } else { "git" }
        $resolved = Get-Command $commandName -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $candidate = if ([string]$resolved.Source) { [string]$resolved.Source } else { [string]$resolved.Path }
    }
    if (-not $candidate -or ($env:OS -eq "Windows_NT" -and [IO.Path]::GetExtension($candidate) -ne ".exe")) {
        throw "Authorized sync requires a real Git executable, not a command shim."
    }
    $version = Invoke-FactoryNativeProcess -Command $candidate -Arguments @("--version")
    if ([int]$version.exitCode -ne 0 -or [string]$version.stdout -notmatch '^git version\s+') {
        throw "Authorized sync could not verify the configured Git executable '$candidate'."
    }
    return [IO.Path]::GetFullPath($candidate)
}
