#requires -Version 7.6
Set-StrictMode -Version 2.0

function Resolve-GoogleWorkerPhp {
    param($Unit)
    $command = Get-Command -Name $Unit.php -CommandType Application -ErrorAction Stop | Select-Object -First 1
    if ([IO.Path]::GetFileName($command.Source) -notin @('php.exe','php')) {
        throw 'Google worker: configure a native PHP executable.'
    }
    return $command.Source
}

function Get-GoogleWorkerDatabaseEnvironment {
    param($Context, $Task, [string]$Root)
    if (-not $Context -or -not $Task -or -not (Test-FactorySamePath $Root $Task.worktree) -or
        -not (Test-FactoryPathInsideRoot $Root $Context.worktreeRoot)) {
        throw 'Google worker: test checkout mismatch.'
    }
    $config = Read-FactoryJson $Context.configPath
    Assert-FactoryProviderAllowed $config 'google' 'worker verification'
    $settings = Get-FactoryTestDatabaseSettings $config $Context.repositoryRoot
    $assigned = [string](Get-FactoryNestedValue $Task 'testDatabase')
    if ($null -eq $settings -and -not $assigned) { return @{} }
    if ($null -eq $settings -or -not (Test-FactoryWorkerTestDatabaseName $settings $Task.id $assigned)) {
        throw 'Google worker: missing or mismatched isolated test database.'
    }
    $current = Get-FactoryTask (Read-FactoryJson $Context.statePath) $Task.id
    if ($current.testDatabase -cne $assigned -or $current.attempts -ne $Task.attempts -or
        $current.backgroundSession.sessionId -cne $Task.backgroundSession.sessionId -or
        -not (Test-FactorySamePath $Root $current.worktree) -or $current.status -ne 'running') {
        throw 'Google worker: stale database assignment.'
    }
    $names = @($settings.databaseEnvironmentVariable, $settings.hostEnvironmentVariable, $settings.portEnvironmentVariable,
        $settings.usernameEnvironmentVariable, $settings.passwordEnvironmentVariable)
    if (@($names | Sort-Object -Unique).Count -ne 5 -or
        @($names | Where-Object { $_ -notmatch '\A[A-Z_][A-Z0-9_]*\z' -or
            $_ -match '^(PATH|PHPRC|PHP_INI_SCAN_DIR|SYSTEMROOT|WINDIR|TEMP|TMP|DB_CONNECTION)$' }).Count) {
        throw 'Google worker: invalid database environment variable names.'
    }
    $environment = Get-FactoryTestDatabaseProcessEnvironment $settings $assigned
    if (-not $environment[$settings.usernameEnvironmentVariable]) { throw 'Google worker: missing test database user.' }
    if (-not $environment[$settings.hostEnvironmentVariable]) { $environment[$settings.hostEnvironmentVariable] = '127.0.0.1' }
    if (-not $environment[$settings.portEnvironmentVariable]) { $environment[$settings.portEnvironmentVariable] = '5432' }
    $environment['DB_CONNECTION'] = 'pgsql'
    return $environment
}

function Invoke-GoogleWorkerPhpUnit {
    param([string]$Root, $Worker, [string[]]$Paths, $Context, $Task, [string]$FocusedTest = '')
    $unit = $Worker.phpUnit
    $php = Resolve-GoogleWorkerPhp $unit
    $base = $Root
    if ($unit.runner -cin @('vendor/bin/phpunit','vendor/bin/pest')) {
        $runner = Join-Path $Root $unit.runner
    } else {
        $runner = $unit.runner
        $base += [IO.Path]::PathSeparator + $runner
    }
    if ($Root.Contains([IO.Path]::PathSeparator) -or $runner.Contains([IO.Path]::PathSeparator) -or
        -not (Test-Path -LiteralPath $runner -PathType Leaf) -or -not (Test-Path -LiteralPath (Join-Path $Root $unit.target))) {
        throw 'Google worker: PHPUnit runner or test target unavailable.'
    }
    # Only the operator's fixed test target is executable. The worker cannot
    # supply PHP options, a test command, bootstrap, environment or shell text.
    $clean = @{}
    foreach ($name in [Environment]::GetEnvironmentVariables().Keys) {
        if ($name -notin @('SystemRoot','WINDIR','TEMP','TMP')) { $clean[$name] = $null }
    }
    $options = @('-d',('open_basedir="' + $base + '"'),'-d','allow_url_fopen=0','-d','allow_url_include=0',
        '-d','disable_functions=exec,system,passthru,shell_exec,proc_open,popen,fsockopen,pfsockopen,stream_socket_client,stream_socket_server,curl_exec,curl_multi_exec,mail,putenv')
    $common = @{Command=$php;Environment=$clean;WorkingDirectory=$Root;TimeoutSeconds=120;KillProcessTreeOnTimeout=$true}
    $phpFiles = @($Paths -cmatch '\.php$')
    foreach ($path in $phpFiles) {
        if (-not (Test-GoogleWorkerPath $path)) { throw 'Google worker: invalid PHP file path.' }
        $lint = Invoke-FactoryNativeProcess @common -Arguments ($options + @('-l',$path))
        if ($lint.exitCode -ne 0) {
            $line = if ($lint.output -match 'on line (\d+)') { $Matches[1] } else { 'unknown' }
            return @{ok=$false;feedback="PHP syntax check failed in $path at line $line."}
        }
    }
    # Keep database credentials out of the model, metadata, argv and linter.
    $database = Get-GoogleWorkerDatabaseEnvironment $Context $Task $Root
    $laravel = Get-FactoryNestedValue $Worker 'laravel'
    $testOptions = @('--colors=never','--do-not-cache-result')
    if (Get-FactoryNestedValue $laravel 'enabled' $false) {
        Initialize-GoogleWorkerLaravel $Root $clean $database
        $options += @('-d',('sys_temp_dir='+$clean.TMP),'-d','error_log=','-d','log_errors=0')
        # Application XML may force a different DB or run a custom bootstrap.
        $testOptions += @('--no-configuration','--bootstrap','vendor/autoload.php')
    }
    foreach ($entry in $database.GetEnumerator()) { $clean[$entry.Key] = $entry.Value }
    $common.TimeoutSeconds = Get-FactoryNestedValue $unit 'timeoutSeconds' 120
    $tests = @()
    if ($phpFiles.Count) { $tests += [ordered]@{command='php -l';status='passed';summary="$($phpFiles.Count) PHP files."} }
    foreach ($target in @($FocusedTest,$unit.target)) {
        if (-not $target) { continue }
        $check = Invoke-GoogleWorkerTestTarget $common $options $runner $target $phpFiles $testOptions
        if (-not $check.ok) { return $check }
        $tests += $check.tests
        Write-Host "Google worker $($check.tests[0].command) passed ($($check.tests[0].summary))"
    }
    if (Get-FactoryNestedValue $laravel 'enabled' $false) {
        $extra = Invoke-GoogleWorkerLaravelChecks $laravel $common $options $phpFiles
        if (-not $extra.ok) { return $extra }
        $tests += $extra.tests
    }
    return @{ok=$true;tests=$tests}
}

function Invoke-GoogleWorkerTestTarget {
    param($Common, $Options, $Runner, $Target, $PhpFiles, $TestOptions)
    $name = if ([IO.Path]::GetFileName($Runner) -ceq 'pest') { 'pest' } else { 'phpunit' }
    $run = Invoke-FactoryNativeProcess @Common -Arguments ($Options + @($Runner) + $TestOptions + @($Target))
    $summary = if ($run.exitCode -eq 0) { Get-GoogleWorkerTestSummary $run.stdout $name }
    if (-not $summary) {
        # Return identifiers and source locations only. Raw output may contain
        # test data, environment values or an application's exception text.
        $identifiers = @([regex]::Matches($run.output,'(?m)^\d+\) ([a-zA-Z0-9_\\]+::[a-zA-Z0-9_]+)') |
            Select-Object -First 5 | ForEach-Object { $_.Groups[1].Value })
        $locations = @()
        foreach ($path in $phpFiles) {
            $pattern = [regex]::Escape($path) + ':(\d+)'
            if ($run.output.Replace('\','/') -match $pattern) { $locations += "$path line $($Matches[1])" }
        }
        $feedback = "$name failed or no successful tests were reported. " + (($identifiers + $locations) -join ', ')
        return @{ok=$false;feedback=$feedback.Substring(0,[Math]::Min(800,$feedback.Length))}
    }
    return @{ok=$true;tests=@([ordered]@{command="$name $Target";status='passed';summary=$summary})}
}

function Invoke-GoogleWorkerTrial {
    param($Context, $Task, $Worker, $Proposal, [scriptblock]$Guard)
    $root = $Task.worktree
    $leaseScript = Join-Path $PSScriptRoot 'test-lease.ps1'
    $lease = & $leaseScript -Repository $Context.repositoryRoot -TaskId $Task.id -Action acquire -Phase verify -OwnerPid $PID | ConvertFrom-Json
    if (-not $lease.acquired) { throw 'Google worker: missing verification lease.' }
    $writes = [Collections.Generic.List[object]]::new()
    $success = $false
    try {
        & $Guard
        $paths = @($Proposal.files | ForEach-Object { $_.path })
        $null = Get-GoogleWorkerFiles $root $paths
        foreach ($change in $Proposal.files) {
            $destination = Join-Path $root $change.path
            $original = $null
            if (Test-Path -LiteralPath $destination) { $original = [IO.File]::ReadAllBytes($destination) }
            $bytes = [Text.Encoding]::UTF8.GetBytes($change.content)
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
            [IO.File]::WriteAllBytes($destination,$bytes)
            $writes.Add(@{path=$destination;original=$original;hash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))})
        }
        $check = Invoke-GoogleWorkerPhpUnit $root $Worker $paths $Context $Task (Get-FactoryNestedValue $Proposal 'focusedTest')
        $success = [bool]$check.ok
        return $check
    } finally {
        try {
            # Never overwrite concurrent edits during a failed trial. On
            # success leave the verified files for exact-path staging.
            $changed = $false
            foreach ($write in $writes) {
                if (-not (Test-Path -LiteralPath $write.path -PathType Leaf) -or
                    (Get-Item -LiteralPath $write.path -Force).LinkType -or
                    (Get-FactoryFileSha256 -Path $write.path) -ne $write.hash) {
                    $changed = $true
                    continue
                }
                if (-not $success) {
                    if ($null -eq $write.original) { [IO.File]::Delete($write.path) }
                    else { [IO.File]::WriteAllBytes($write.path,$write.original) }
                }
            }
            if ($changed) { throw 'Google worker: file changed during PHP verification.' }
        } finally {
            $null = & $leaseScript -Action release -Repository $Context.repositoryRoot -TaskId $Task.id -Token $lease.token
        }
    }
}
