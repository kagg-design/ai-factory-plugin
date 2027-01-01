#requires -Version 7.6
[CmdletBinding()]
param(
    [ValidateRange(1, 64)][int]$Parallel = [Math]::Max(1, [Math]::Min(4, [Environment]::ProcessorCount - 1)),
    [switch]$Serial,
    [string[]]$Only,
    [ValidateSet('runtime','a','b')][string]$CiGroup,
    [string]$ResultsDirectory,
    [switch]$KeepTemp,
    [switch]$LedgerOnly,
    [switch]$NativeLedgerRace,
    [switch]$ArchiveOnly,
    [switch]$ArchiveBaseline,
    [switch]$RuntimeOnly
)

$ErrorActionPreference = 'Stop'
$clock = [Diagnostics.Stopwatch]::StartNew()
$pluginRoot = Split-Path -Parent $PSScriptRoot
$pwsh = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })
if ($Serial) { $Parallel = 1 }
if (@($RuntimeOnly,$LedgerOnly,$ArchiveOnly,$CiGroup,$PSBoundParameters.ContainsKey('Only') | Where-Object { $_ }).Count -gt 1) {
    throw 'Select only one of -Only, -RuntimeOnly, -LedgerOnly, -ArchiveOnly or -CiGroup.'
}

# Do not let a nested command fall through to the operator's Claude installation.
# Tests that need a client supply their own executable after this isolation step.
$testPath = @(foreach ($entry in (@($PSHOME) + $env:PATH.Split([IO.Path]::PathSeparator))) {
    $dir = $entry.Trim('"')
    if (-not $dir) { continue }
    $hasClaude = $false
    foreach ($file in 'claude','claude.exe','claude.cmd','claude.bat','claude.ps1','claude.com') {
        if ([IO.File]::Exists([IO.Path]::Combine($dir,$file))) { $hasClaude = $true; break }
    }
    if (-not $hasClaude) { $entry }
}) -join [IO.Path]::PathSeparator

# These fixtures assert short timing bounds under intentional lock contention.
$exclusive = @('scheduler-tick-contention','record-review-lock')
$live = @{
    'worker-environment-live' = 'Requires real Claude turns, a local daemon and configured databases.'
    'worker-reply-origin-live' = 'Consumes real Claude turns in two native sessions.'
}
# Preserve the legacy suite selectors, including their common prerequisites.
$runtimeChecks = @('package-portability','project-config','rework-coding-slots','scheduler-idle-race',
    'held-worker-launch','worker-launch','test-database-cleanup','phpstorm-worktree-project','project-context-output')
$ledgerChecks = $runtimeChecks + @('powershell7-runtime','scheduler-stop-race','scheduler-tick-contention',
    'scheduler-log-rotation','rock-change-monitor','atomic-json-sharing')
$names = @()
if ($RuntimeOnly) { $names = $runtimeChecks + 'runtime' }
elseif ($ArchiveOnly) { $names = $ledgerChecks + 'completed-archive' }
elseif ($LedgerOnly) {
    $names = $ledgerChecks + @('state-ledger','factory-event-log','factory-event-ledger','factory-event-replay','factory-event-actor')
    if (-not $NativeLedgerRace) { $names += 'scheduler-ledger' }
}
elseif ($PSBoundParameters.ContainsKey('Only')) {
    $names = @($Only -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() -replace '^(?:tests[\\/])?(.+?)(?:\.tests(?:\.ps1)?)?$','$1' } | Select-Object -Unique)
    if (-not $names.Count -or '' -in $names) { throw 'Pass at least one test name to -Only.' }
}

# Each runtime group owns a full sandbox and consumes one slot in this pool.
# Keep the original single-project sequence for serial runs. Named groups
# remain selectable on their own, including for a serial failure replay.
$runtimeGroups = @('runtime-orchestration','runtime-worker','runtime-publication')
$splitRuntime = $Parallel -gt 1 -or @($names | Where-Object { $_ -in $runtimeGroups }).Count -gt 0
$runtimeCases = if ($splitRuntime) { $runtimeGroups } else { 'runtime' }
if ($splitRuntime -and 'runtime' -in $names) {
    $names = @(foreach ($name in $names) {
        if ($name -eq 'runtime') { $runtimeGroups } else { $name }
    })
}

# Honor explicit subset order. For full runs, start the longest files first.
$priority = @($runtimeCases) + @('publication-base-advance','publication-ci-pipeline','claude-orchestrator-lifecycle',
    'rework-sync-conflict','open-task-pr','pr-push-recovery','rock-publication','local-file-intake','worker-chat-attention-amend','factory-event-replay',
    'commit-series','reviewer-pipeline','project-profile','worker-environment-guard','sync-reconciliation-recovery','scheduler-ledger')
if ($Only) { $priority = $names }
$files = @(Get-ChildItem -LiteralPath $PSScriptRoot -File -Filter '*.tests.ps1' | Sort-Object Name)
$cases = @(foreach ($file in $files) {
    $name = $file.Name -replace '\.tests\.ps1$',''
    if ($name -notmatch '^[a-z0-9][a-z0-9_.-]*$') { throw "Invalid test name '$name'." }
    $options = @()
    if ($name -eq 'runtime') {
        if ($KeepTemp) { $options += '-KeepTemp' }
        if ($splitRuntime) {
            foreach ($group in $runtimeGroups) {
                [pscustomobject]@{
                    name=$group; file=$file; options=$options + @('-RuntimeGroup', $group.Substring('runtime-'.Length))
                    skip=''; alone=$false
                }
            }
            continue
        }
    }
    if ($name -eq 'state-ledger' -and $NativeLedgerRace) { $options += '-NativeRace' }
    if ($name -eq 'completed-archive' -and $ArchiveBaseline) { $options += '-ObserveBaseline' }
    $reason = $live[$name]
    if ($name -like '*-live' -and -not $reason) { $reason = 'Live operator probe. Run separately with explicit approval.' }
    [pscustomobject]@{ name=$name; file=$file; options=$options; skip=$reason; alone=($name -in $exclusive) }
    if ($name -eq 'rock-scheduler-compat') {
        [pscustomobject]@{ name="$name-inherited-pipe"; file=$file; options=@('-InjectInheritedPipe'); skip=''; alone=$false }
    }
})
foreach ($name in $names) {
    if ($name -notin $cases.name) { throw "Unknown test '$name'. Specify a test file or its short name." }
}
if ($names.Count) { $cases = @($cases | Where-Object { $_.name -in $names }) }
if (-not $cases.Count) { throw 'No tests selected.' }
if ($ResultsDirectory) {
    $ResultsDirectory = [IO.Path]::GetFullPath($ResultsDirectory)
    $null = [IO.Directory]::CreateDirectory($ResultsDirectory)
    if (Get-ChildItem -Force -LiteralPath $ResultsDirectory | Select-Object -First 1) { throw "Results directory must be empty: $ResultsDirectory" }
} else {
    $ResultsDirectory = [IO.Directory]::CreateTempSubdirectory('factory-results-').FullName
}
$summaryPath = Join-Path $ResultsDirectory 'summary.json'
$results = [Collections.Generic.List[object]]::new()
$active = [Collections.Generic.List[object]]::new()
$peak = 0
$pending = @($cases | Sort-Object @{Expression={$_.alone}}, @{Expression={
    $index = [Array]::IndexOf($priority,$_.name.ToLowerInvariant())
    if ($index -lt 0) { $priority.Count } else { $index }
}}, name)
if ($CiGroup -eq 'runtime') {
    $pending = @($pending | Where-Object { $_.name -in $runtimeCases })
} elseif ($CiGroup) {
    # Alternate the ordered cases, including negative controls and the exclusive
    # tail. New tests join the matrix automatically and run on just one machine.
    $pool = @($pending | Where-Object { $_.name -notin $runtimeCases })
    $pending = @(for ($i = [int]($CiGroup -eq 'b'); $i -lt $pool.Count; $i += 2) { $pool[$i] })
}
if (-not $pending.Count) { throw "No tests in CI group '$CiGroup'." }

function Start-TestFile($Case) {
    $work = [IO.Directory]::CreateTempSubdirectory('ft-').FullName
    $homeDir = [IO.Directory]::CreateDirectory((Join-Path $work 'home')).FullName
    $gitConfig = Join-Path $work 'gitconfig'
    [IO.File]::WriteAllLines($gitConfig,@('[user]','name = Factory Tests','email = tests@example.invalid',
        '[commit]','gpgSign = false','[core]','longpaths = true','autocrlf = false'))
    $info = [Diagnostics.ProcessStartInfo]::new($pwsh)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.WorkingDirectory = $pluginRoot
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.RedirectStandardInput = $true
    foreach ($arg in @('-NoLogo','-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$Case.file.FullName,'-PluginRoot',$pluginRoot) + $Case.options) {
        $info.ArgumentList.Add($arg)
    }
    # Never edit the parent's environment. An absent Git variable differs from
    # an empty allow-list, especially when creating local bare repositories.
    foreach ($key in @($info.Environment.Keys)) {
        if ($key -match '^(CLAUDE|FACTORY_|CODEX_|ASANA_|GIT_|GITHUB_|ACTIONS_|GH_TOKEN$|OPENAI_API_KEY$|ANTHROPIC_API_KEY$)') {
            [void]$info.Environment.Remove($key)
        }
    }
    foreach ($key in 'TMP','TEMP','TMPDIR') { $info.Environment[$key] = $work }
    $info.Environment['CLAUDE_FACTORY_HOME'] = $homeDir
    $info.Environment['GIT_CONFIG_GLOBAL'] = $gitConfig
    $info.Environment['GIT_TERMINAL_PROMPT'] = '0'
    $info.Environment['GCM_INTERACTIVE'] = 'Never'
    $info.Environment['PATH'] = $testPath
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $log = Join-Path $ResultsDirectory "$($Case.name).log"
    $stdout = [IO.File]::Open($log,'CreateNew','Write','Read')
    $stderr = [IO.File]::Open("$log.err",'CreateNew','Write','Read')
    try {
        if (-not $process.Start()) { throw "Failed to start $($Case.name)." }
        $process.StandardInput.Close()
        return [pscustomobject]@{
            case=$Case; process=$process; work=$work; watch=$watch; log=$log; stdout=$stdout; stderr=$stderr
            drain=[Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@(
                $process.StandardOutput.BaseStream.CopyToAsync($stdout), $process.StandardError.BaseStream.CopyToAsync($stderr)
            ))
        }
    } catch {
        $stdout.Dispose(); $stderr.Dispose(); $process.Dispose()
        throw
    }
}

function Save-TestResult($Case, [string]$Status, [double]$Seconds, $ExitCode, [string]$Reason = '') {
    $results.Add([pscustomobject][ordered]@{
        name=$Case.name; file=$Case.file.Name; status=$Status; seconds=[Math]::Round($Seconds,2)
        exitCode=$ExitCode; log="$($Case.name).log"; reason=$Reason; exclusive=$Case.alone
    })
    $label = if ($Case.name -in $runtimeGroups) { $Case.name } else { "$($Case.name).tests.ps1" }
    Write-Host ('{0,-7} {1,8:N2}s  {2} {3}' -f $Status.ToUpperInvariant(),$Seconds,$label,$Reason)
}

function Complete-TestFile($Job) {
    $exitCode = $Job.process.ExitCode
    $Job.watch.Stop()
    $reason = ''
    try {
        if (-not $Job.drain.Wait(5000)) { $reason = 'A descendant kept the output pipe open.' }
    } catch { $reason = 'Could not capture test output.' }
    finally { $Job.stdout.Dispose(); $Job.stderr.Dispose(); $Job.process.Dispose() }
    $errors = [IO.File]::ReadAllText("$($Job.log).err")
    if ($errors) { [IO.File]::AppendAllText($Job.log, [Environment]::NewLine + $errors) }
    Remove-Item -LiteralPath "$($Job.log).err"
    if ($reason) { [IO.File]::AppendAllText($Job.log, [Environment]::NewLine + $reason) }
    if ($KeepTemp) { [IO.File]::AppendAllText($Job.log, [Environment]::NewLine + "Kept test directory: $($Job.work)") }
    else {
        $dir = [IO.DirectoryInfo]::new($Job.work)
        $parent = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())
        if ($dir.Parent.FullName -ne $parent -or $dir.Name -notlike 'ft-*' -or $dir.LinkTarget) { throw 'Unexpected test sandbox path.' }
        try { Remove-Item -LiteralPath $dir.FullName -Recurse -Force }
        catch { [IO.File]::AppendAllText($Job.log, [Environment]::NewLine + "Temporary files retained at $($Job.work)") }
    }
    $status = if ($exitCode -or $reason) { 'failed' } else { 'passed' }
    Save-TestResult $Job.case $status $Job.watch.Elapsed.TotalSeconds $exitCode $reason
}

Write-Host "Running $($pending.Count) cases with up to $Parallel processes. Results: $ResultsDirectory"
try {
    $next = 0
    while ($next -lt $pending.Count -or $active.Count) {
        while ($next -lt $pending.Count -and $active.Count -lt $Parallel) {
            $case = $pending[$next]
            if ($case.alone -and $active.Count) { break }
            $next++
            if ($case.skip) {
                [IO.File]::WriteAllText((Join-Path $ResultsDirectory "$($case.name).log"),$case.skip)
                Save-TestResult $case 'skipped' 0 $null $case.skip
                continue
            }
            $active.Add((Start-TestFile $case))
            $peak = [Math]::Max($peak,$active.Count)
        }
        foreach ($job in $active.ToArray()) {
            if ($job.process.HasExited) {
                Complete-TestFile $job
                [void]$active.Remove($job)
            }
        }
        if ($active.Count) { Start-Sleep -Milliseconds 100 }
    }
} finally {
    foreach ($job in $active) {
        try { if (-not $job.process.HasExited) { $job.process.Kill($true) } } catch {}
        $job.stdout.Dispose(); $job.stderr.Dispose(); $job.process.Dispose()
    }
    $failed = @($results | Where-Object status -eq 'failed')
    $skipped = @($results | Where-Object status -eq 'skipped')
    $summary = [ordered]@{
        parallel=$Parallel; peak=$peak; total=$pending.Count; passed=$results.Count-$failed.Count-$skipped.Count
        failed=$failed.Count; skipped=$skipped.Count; seconds=[Math]::Round($clock.Elapsed.TotalSeconds,2)
        complete=($results.Count -eq $pending.Count); tests=$results.ToArray()
    }
    [IO.File]::WriteAllText($summaryPath, ($summary | ConvertTo-Json -Depth 6))
    Write-Host "$($summary.passed) passed, $($summary.failed) failed, $($summary.skipped) skipped in $($summary.seconds)s. Summary: $summaryPath"
    foreach ($item in $failed) { Write-Host "Failed: $($item.file) ($($item.log))" }
}
if ($failed.Count -or -not $summary.complete) { exit 1 }
