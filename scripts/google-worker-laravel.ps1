#requires -Version 7.6
Set-StrictMode -Version 2.0

function Assert-GoogleWorkerLaravelConfig {
    param($Config, $Worker)
    $section = $Worker.PSObject.Properties['laravel']
    if (-not $section) { return }
    $profile = $section.Value
    if ($profile -isnot [pscustomobject] -or -not $profile.PSObject.Properties['enabled'] -or $profile.enabled -isnot [bool]) {
        throw 'googleWorker.laravel.enabled must be boolean.'
    }
    if ($profile.PSObject.Properties['pint'] -and $profile.pint -isnot [bool]) {
        throw 'googleWorker.laravel.pint must be boolean.'
    }
    Assert-GoogleWorkerLimit $profile 'phpStanLevel' -1 10
    $checks = $profile.PSObject.Properties['artisanChecks']
    if ($checks -and ($checks.Value -isnot [array] -or $checks.Value.Count -gt 2 -or
        @($checks.Value | Where-Object { $_ -isnot [string] -or $_ -cnotin @('route:list','migrate:status') }).Count -or
        @($checks.Value | Sort-Object -Unique).Count -ne $checks.Value.Count)) {
        throw 'googleWorker.laravel.artisanChecks accepts route:list and migrate:status once each.'
    }
    if (-not $profile.enabled) {
        if ((Get-FactoryNestedValue $profile 'pint' $false) -or (Get-FactoryNestedValue $profile 'phpStanLevel' -1) -ge 0 -or
            ($checks -and $checks.Value.Count)) { throw 'Enable googleWorker.laravel before requesting checks.' }
        return
    }
    if (-not (Test-GoogleWorkerPhpUnit $Worker) -or $Config.testDatabaseIsolation.enabled -isnot [bool] -or
        -not $Config.testDatabaseIsolation.enabled -or $Config.testDatabaseIsolation.provider -ne 'postgresql') {
        throw 'Google worker: Laravel requires a configured test runner and PostgreSQL testDatabaseIsolation.'
    }
    foreach ($path in @(Get-FactoryNestedValue $Config 'copyIgnoredFiles' @())) {
        if ($path -match '(^|[\\/])\.env($|\.)') {
            throw 'Google worker: remove environment files from copyIgnoredFiles before enabling Laravel.'
        }
    }
}

function Initialize-GoogleWorkerLaravel {
    param([string]$Root, $Environment, $Database)
    foreach ($name in @('DB_HOST','DB_PORT','DB_DATABASE','DB_USERNAME')) {
        if (-not $Database[$name]) { throw 'Google worker: Laravel requires standard DB_* settings.' }
    }
    $keys = @('DB_CONNECTION','DB_HOST','DB_PORT','DB_DATABASE','DB_USERNAME','DB_PASSWORD')
    if ($Database['DB_CONNECTION'] -cne 'pgsql' -or @($Database.Keys | Where-Object { $_ -cnotin $keys }).Count) {
        throw 'Google worker: Laravel requires an assigned PostgreSQL connection.'
    }
    foreach ($path in @('.env','.env.testing','.env.local','.env.testing.local','bootstrap/cache/config.php')) {
        if (Test-Path -LiteralPath (Join-Path $Root $path)) { throw 'Google worker: unexpected Laravel environment file or config cache.' }
    }
    foreach ($path in @('artisan','vendor','vendor/autoload.php','bootstrap','bootstrap/cache','storage','storage/framework','storage/framework/cache')) {
        $item = Get-Item -LiteralPath (Join-Path $Root $path) -Force -ErrorAction SilentlyContinue
        if (-not $item -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Google worker: Laravel needs local dependencies and framework directories.'
        }
    }
    $Environment.APP_ENV='testing'
    $Environment.APP_KEY='base64:'+ [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $Environment.APP_URL='http://localhost'
    $Environment.LOG_CHANNEL='null'
    $Environment.MAIL_MAILER='array'
    $Environment.CACHE_STORE='array'
    $Environment.CACHE_DRIVER='array'
    $Environment.SESSION_DRIVER='array'
    $Environment.QUEUE_CONNECTION='sync'
    $Environment.BROADCAST_CONNECTION='null'
    $Environment.FILESYSTEM_DISK='local'
    $Environment.BCRYPT_ROUNDS='4'
    $Environment.AI_AGENT='factory-google-worker'
    $Environment.TEMP=$Environment.TMP=Join-Path $Root 'storage/framework/cache'
}

function Get-GoogleWorkerRuleFeedback {
    param([string]$Tool, [string]$Output, [string]$Root, [string[]]$Paths)
    # Never relay messages, stack traces, tool instructions or unscoped paths.
    $locations = [Collections.Generic.List[string]]::new()
    try {
        $line = ($Output -split '\r?\n' | Where-Object { $_.StartsWith('{') } | Select-Object -Last 1)
        $report = $line | ConvertFrom-Json -AsHashtable -DateKind String -Depth 15
        foreach ($path in $Paths) {
            if ($Tool -eq 'pint') {
                foreach ($file in $report['files']) {
                    if ($file['path'].Replace('\','/') -cne $path) { continue }
                    $rules = @($file['fixers'] | Where-Object { $_ -cmatch '\A[a-z_]{1,60}\z' } | Select-Object -First 8)
                    if ($rules.Count) { $locations.Add("$path ($($rules -join ', '))") }
                }
            } elseif ($Tool -eq 'phpstan') {
                foreach ($problem in $report['error_details'][(Join-Path $Root $path)]) {
                    if ($problem['line'] -is [long] -and $problem['identifier'] -cmatch '\A[a-zA-Z.]{1,80}\z') {
                        $locations.Add("$path line $($problem['line']) ($($problem['identifier']))")
                    }
                }
            }
        }
    } catch { $locations.Clear() }
    $message = "$Tool failed. " + (($locations | Select-Object -First 6) -join ', ')
    return $message.Substring(0,[Math]::Min(800,$message.Length))
}

function Invoke-GoogleWorkerLaravelChecks {
    param($Profile, $Common, $Options, [string[]]$Paths)
    $results = @()
    $root = $Common.WorkingDirectory
    $level = Get-FactoryNestedValue $Profile 'phpStanLevel' -1
    $tools = @(
        if ($Paths.Count -and (Get-FactoryNestedValue $Profile 'pint' $false)) { 'pint' }
        if ($Paths.Count -and $level -ge 0) { 'phpstan' }
        Get-FactoryNestedValue $Profile 'artisanChecks' @()
    )
    foreach ($tool in $tools) {
        $process = $Common.Clone()
        $flags = $Options.Clone()
        if ($tool -in @('pint','phpstan')) {
            $process.Environment = $Common.Environment.Clone()
            foreach ($key in @($process.Environment.Keys)) {
                if ($key -match '^DB_|^PG|^APP_KEY$|^DATABASE_URL$') { $process.Environment[$key]=$null }
            }
            $runner = Join-Path $root "vendor/bin/$tool"
            if (-not (Test-Path -LiteralPath $runner -PathType Leaf)) { throw "Google worker: missing vendor/bin/$tool." }
            $command = $tool
            if ($tool -eq 'pint') {
                $arguments = @($runner,'--test','--no-ansi','--format=json') + $Paths
            } else {
                # PHPStan checks the PHP binary and uses one process in debug mode.
                $flags[1] = 'open_basedir="' + $root + [IO.Path]::PathSeparator + $Common.Command + '"'
                $arguments = @($runner,'analyse',"--level=$level",'--no-progress','--no-ansi','--debug','--error-format=json') + $Paths
            }
        } elseif ($tool -cin @('route:list','migrate:status')) {
            $command = "artisan $tool"
            $arguments = @('artisan',$tool,'--no-interaction','--no-ansi')
        } else { throw 'Google worker: unsupported Laravel check.' }
        $run = Invoke-FactoryNativeProcess @process -Arguments ($flags + $arguments)
        if ($run.exitCode -ne 0) {
            return @{ok=$false;feedback=Get-GoogleWorkerRuleFeedback $command $run.output $root $Paths}
        }
        Write-Host "Google worker $command passed"
        $results += [ordered]@{command=$command;status='passed';summary='Configured Laravel check passed.'}
    }
    return @{ok=$true;tests=$results}
}

function Get-GoogleWorkerTestSummary {
    param([string]$Output, [string]$Tool)
    # Laravel's agent output can replace or follow the regular PHPUnit summary.
    # Require all tests to pass. Never forward JSON diagnostics or stack traces.
    $last = ($Output.TrimEnd() -split '\r?\n')[-1]
    if ($last.StartsWith('{')) {
        try {
            $result = $last | ConvertFrom-Json -DateKind String -Depth 20 -NoEnumerate
            if ($result.tool -cne $Tool -or $result.result -cne 'passed') { return }
            foreach ($value in @($result.tests,$result.passed,$result.assertions)) {
                if (($value -isnot [long] -and $value -isnot [int]) -or $value -lt 0) { return }
            }
            if ($result.tests -gt 0 -and $result.tests -eq $result.passed) {
                return "$($result.tests) tests, $($result.assertions) assertions."
            }
        } catch { return }
    } elseif ($last -cmatch '^OK \(([1-9]\d*) tests?, (\d+) assertions?\)$') {
        return "$($Matches[1]) tests, $($Matches[2]) assertions."
    }
}
