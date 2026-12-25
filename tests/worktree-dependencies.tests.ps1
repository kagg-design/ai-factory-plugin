#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'worker-worktree-fixture.ps1')
. (Join-Path $PluginRoot 'scripts/quality-gates.ps1')
function Assert-Dependencies([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }

$temp = [IO.Directory]::CreateTempSubdirectory('factory-worktree-deps-').FullName
$previous = @{}
$secrets = 'FACTORY_TEST_VALUE','GH_TOKEN','TEST_API_KEY','AWS_SECRET_ACCESS_KEY','CLAUDE_TEST','npm_config__authToken','COMPOSER_AUTH','NODE_OPTIONS','HTTPS_PROXY'
foreach ($key in @('PATH','COMPOSER_VENDOR_DIR','COMPOSER_BIN_DIR','COMPOSER_HOME','HTTP_PROXY','npm_config_prefix','NoDefaultCurrentDirectoryInExePath') + $secrets) { $previous[$key] = [Environment]::GetEnvironmentVariable($key) }
$calls = [Collections.Generic.List[string]]::new()
$installer = {
    param($Command, $Arguments, $WorkingDirectory)
    $calls.Add("$(Split-Path $WorkingDirectory -Leaf):$Command")
    if ($Command -eq 'npm') {
        $null = [IO.Directory]::CreateDirectory((Join-Path $WorkingDirectory 'node_modules/.bin'))
    } else {
        $settings = (Get-Content (Join-Path $WorkingDirectory 'composer.json') -Raw | ConvertFrom-Json -AsHashtable)['config']
        $metadata = Join-Path $WorkingDirectory "$(${settings}?['vendor-dir'] ?? 'vendor')/composer"
        $null = [IO.Directory]::CreateDirectory($metadata)
        [IO.File]::WriteAllText((Join-Path $metadata 'installed.json'), '{"packages":[]}')
    }
    [pscustomobject]@{exitCode=0;output=''}
}
function New-DependencyProject([string]$Name, [string]$Composer = '{"config":{"vendor-dir":".vendor"},"require-dev":{"a/b":"1"}}') {
    $path = [IO.Directory]::CreateDirectory((Join-Path $temp $Name)).FullName
    [IO.File]::WriteAllText((Join-Path $path 'composer.json'), $Composer)
    [IO.File]::WriteAllText((Join-Path $path 'composer.lock'), '{"packages":[{"name":"a/b","version":"1"}]}')
    [IO.File]::WriteAllText((Join-Path $path 'package.json'), '{"devDependencies":{"npm-run-all":"4"},"workspaces":["packages/*"]}')
    [IO.File]::WriteAllText((Join-Path $path 'package-lock.json'), '{"lockfileVersion":3,"packages":{"":{},"packages/a":{},"node_modules/a":{"resolved":"packages/a","link":true}}}')
    return $path
}
function Get-DependencyFailure([string]$Path, $Settings = $config, [scriptblock]$Run = $installer, [string]$BaseRef = '', [string]$Root = '') {
    try { $null = @(Sync-FactoryWorktreeDependencies $Path -Config $Settings -Invoker $Run -BaseRef $BaseRef -RepositoryRoot $Root); return '' }
    catch { return $_.Exception.Message }
}
function New-TaskProject([string]$File, [string]$Content, [string]$BaseContent = '', [string]$Ignore = '') {
    # The base commit is on main, the change of the task on the branch task.
    $path = New-DependencyProject "task$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
    $null = [IO.Directory]::CreateDirectory("$path/packages/a")
    [IO.File]::WriteAllText("$path/.gitignore", "/node_modules/`n/.vendor/`n$Ignore`n")
    if ($BaseContent) { [IO.File]::WriteAllText("$path/$File", $BaseContent) }
    foreach ($step in 'init -q -b main', 'add .', 'commit -qm Base', 'checkout -qb task', '', 'add .', 'commit -qm Task --allow-empty') {
        if (-not $step) { if ($Content) { [IO.File]::WriteAllText("$path/$File", $Content) } else { [IO.File]::Delete("$path/$File") }; continue }
        $run = Invoke-FactoryNativeProcess git (@('-C',$path,'-c','user.name=Test','-c','user.email=test@example.test','-c','core.autocrlf=false') + $step.Split(' '))
        Assert-Dependencies (-not $run.exitCode) $run.output
    }
    return $path
}
function Assert-Refused([string]$Path, [string]$Pattern, $Settings = $config, [string]$BaseRef = '', [string]$Root = '') {
    $before = $calls.Count
    $failure = Get-DependencyFailure $Path $Settings -BaseRef $BaseRef -Root $Root
    Assert-Dependencies ($failure -match $Pattern) "Expected '$Pattern' for '$Path', got: $failure"
    Assert-Dependencies ($calls.Count -eq $before) "An installer ran before '$Path' was refused."
}

try {
    $config = [pscustomobject]@{
        publication = [pscustomobject]@{mode='pr-only'}
        projectProfile = [pscustomobject]@{version=1;stack='wordpress';verification='ci';dependencies='auto';checks=@()}
    }
    $optIn = $config | ConvertTo-Json -Depth 5 | ConvertFrom-Json
    Set-FactoryProperty $optIn.projectProfile 'installScripts' $true
    $primary = New-DependencyProject 'primary'
    $sentry = Join-Path ([IO.Directory]::CreateDirectory((Join-Path $primary '.vendor/composer')).FullName) 'installed.json'
    [IO.File]::WriteAllText($sentry, 'primary checkout')
    $primaryFiles = { @(Get-ChildItem $primary -Recurse -Force | ForEach-Object { "$($_.FullName)|$(if (-not $_.PSIsContainer) { [IO.File]::ReadAllText($_.FullName) })" }) -join "`n" }
    $untouched = & $primaryFiles

    # A hard link exercises file cleanup even without permission to create symlinks.
    $links = [IO.Directory]::CreateDirectory("$temp/cleanup-links").FullName
    $null = New-Item -ItemType HardLink -Path "$links/hard" -Target "$primary/package.json"
    $null = New-Item -ItemType Junction -Path "$links/junction" -Target $primary
    $symbolic = @()
    try {
        $null = New-Item -ItemType SymbolicLink -Path "$links/symbolic" -Target "$primary/package.json" -ErrorAction Stop
        $symbolic = @('SymbolicLink')
    } catch [UnauthorizedAccessException] {
        if ($_.FullyQualifiedErrorId -notlike 'NewItemSymbolicLinkElevationRequired,*') { throw }
        Write-Output 'SKIPPED: the symbolic link checks. This process cannot create symbolic links.'
    }
    if ($symbolic) { $null = New-Item -ItemType SymbolicLink -Path "$links/directory" -Target $primary }
    Get-ChildItem -LiteralPath $links -Force | Remove-WorktreeFixtureLink
    Assert-Dependencies (@(Get-ChildItem -LiteralPath $links -Force).Count -eq 0 -and (& $primaryFiles) -ceq $untouched) 'Cleanup kept a link or changed its target.'

    # Each worktree gets its own packages. Only a changed lock runs that manager again.
    $one = New-DependencyProject 'one'
    $two = New-DependencyProject 'two'
    foreach ($path in $one, $two, $one) { Assert-Dependencies (-not (Get-DependencyFailure $path)) (Get-DependencyFailure $path) }
    Assert-Dependencies (($calls -join ',') -ceq 'one:composer,one:npm,two:composer,two:npm') "Unexpected installs: $calls"
    Assert-Dependencies ((Test-Path "$one/.vendor/composer/installed.json") -and -not (Test-Path "$one/vendor")) 'The custom vendor-dir was not used.'
    [IO.File]::AppendAllText("$one/package-lock.json", "`n")
    $null = Get-DependencyFailure $one
    Assert-Dependencies ($calls.Count -eq 5 -and $calls[-1] -ceq 'one:npm') 'A changed npm lock was not honored on its own.'

    # A failed install can leave a mix of versions. Restoring the old lock must install again.
    $oldLock = [IO.File]::ReadAllText("$one/composer.lock")
    [IO.File]::WriteAllText("$one/composer.lock", '{"packages":[{"name":"a/b","version":"2"}]}')
    $failure = Get-DependencyFailure $one -Run { [pscustomobject]@{exitCode=9;output='npm ERR! registry offline'} }
    Assert-Dependencies ($failure -match 'exit code 9.*composer install.*installEnvironment' -and $failure -match 'registry offline') $failure
    [IO.File]::WriteAllText("$one/composer.lock", $oldLock)
    $null = Get-DependencyFailure $one
    Assert-Dependencies ($calls.Count -eq 6 -and $calls[-1] -ceq 'one:composer') 'A failed install left a reusable stamp.'

    # Metadata of the old lock does not prove that a failed installation left its files alone.
    foreach ($settings in $config, $null) {
        $path = New-DependencyProject "half$([bool]$settings)"
        $records = {
            [IO.File]::WriteAllText("$path/.vendor/composer/installed.json", '{"packages":[{"name":"a/b","version":"1"}]}')
            [IO.File]::WriteAllText("$path/node_modules/.package-lock.json", '{"packages":{"packages/a":{},"node_modules/a":{"resolved":"packages/a","link":true}}}')
        }
        foreach ($directory in 'packages/a', 'node_modules/a') { $null = [IO.Directory]::CreateDirectory("$path/$directory") }
        Assert-Dependencies (-not (Get-DependencyFailure $path $settings)) 'The first installation failed.'
        foreach ($case in @(@('composer.lock', 'composer', '{"packages":[]}'), @('package-lock.json', 'npm', '{"packages":{"node_modules/b":{}}}'))) {
            & $records
            $oldLock = [IO.File]::ReadAllText("$path/$($case[0])")
            [IO.File]::WriteAllText("$path/$($case[0])", $case[2])
            # npm ci removes node_modules, installs, then runs the scripts of the project.
            $failure = Get-DependencyFailure $path $settings -Run { [IO.File]::Delete("$path/node_modules/.factory-package-lock.sha256"); [pscustomobject]@{exitCode=1;output=''} }
            Assert-Dependencies ($failure -match 'exit code 1') $failure
            [IO.File]::WriteAllText("$path/$($case[0])", $oldLock)
            $before = $calls.Count
            $failure = Get-DependencyFailure $path $settings
            Assert-Dependencies (-not $failure -and $calls.Count -eq $before + 1 -and $calls[-1] -like "*:$($case[1])") "A failed $($case[1]) installation was reused: $failure"
        }
    }

    # Unsafe manifest paths, before either package manager starts.
    $index = 0
    foreach ($directory in '../primary/.vendor', '.', '', 'a/../../primary', '/tmp/vendor', 'C:/vendor', 'C:vendor', '\\host\share', '~/vendor', '$HOME/vendor', '%TEMP%/vendor', '.git/vendor', 'NUL', 'a/com1.txt') {
        foreach ($setting in 'vendor-dir', 'bin-dir') {
            $path = New-DependencyProject "unsafe$((++$index))" (@{config=@{$setting=$directory}} | ConvertTo-Json)
            Assert-Refused $path "Unsafe Composer $setting"
        }
    }
    Assert-Refused (New-DependencyProject 'device' '{"config":{"vendor-dir":"aux"}}') "'aux' is a reserved Windows device name"
    foreach ($key in '../primary', '../primary/node_modules/x', 'node_modules/../../primary', 'packages/a/node_modules/../../../../primary',
        '/primary', 'C:/primary', 'node_modules//x', 'node_modules/.. /x') {
        $path = New-DependencyProject "lock-key$((++$index))"
        [IO.File]::WriteAllText("$path/package-lock.json", (@{packages=@{''=@{};Keys=@{};$key=@{}}} | ConvertTo-Json))
        Assert-Refused $path '^Unsafe package-lock.json package path(?!.*\.vendor)'
        # The target of a link needs no key of its own.
        if ($key -like 'node_modules/*') { continue }
        [IO.File]::WriteAllText("$path/package-lock.json", (@{packages=@{'node_modules/x'=@{resolved=$key;link=$true}}} | ConvertTo-Json -Depth 5))
        Assert-Refused $path '^Unsafe package-lock.json package path'
    }
    $path = New-DependencyProject 'link-target'
    [IO.File]::WriteAllText("$path/package-lock.json", '{"packages":{"node_modules/x":{"resolved":"local/x","link":true}}}')
    $null = [IO.Directory]::CreateDirectory("$path/local/x")
    $null = New-Item -ItemType Junction -Path "$path/local/x/node_modules" -Target $primary
    Assert-Refused $path 'through the link'

    # npm ci prefers npm-shrinkwrap.json. Check that file and reinstall when it changes.
    $path = New-DependencyProject 'shrinkwrap'
    foreach ($content in '{"packages":{"node_modules/../../primary":{}}}', '') {
        [IO.File]::WriteAllText("$path/npm-shrinkwrap.json", $content)
        Assert-Refused $path 'npm-shrinkwrap.json'
    }
    foreach ($content in '{"packages":{}}', '{"packages":{"node_modules/a":{}}}') {
        [IO.File]::WriteAllText("$path/npm-shrinkwrap.json", $content)
        $failure = Get-DependencyFailure $path
        Assert-Dependencies (-not $failure -and $calls[-1] -ceq 'shrinkwrap:npm') "npm-shrinkwrap.json was not used as the lock: $failure"
        $before = $calls.Count
        Assert-Dependencies (-not (Get-DependencyFailure $path) -and $calls.Count -eq $before) 'An unchanged npm-shrinkwrap.json was installed again.'
        [IO.File]::WriteAllText("$path/node_modules/.package-lock.json", '{"packages":{}}')
    }
    # A malformed entry means that the installation cannot be compared, not an internal error.
    foreach ($pair in @(@('null', '{}'), @('{}', 'null'), @('"x"', '{}'))) {
        [IO.File]::WriteAllText("$path/npm-shrinkwrap.json", "{`"packages`":{`"node_modules/a`":$($pair[0])}}")
        [IO.File]::WriteAllText("$path/node_modules/.package-lock.json", "{`"packages`":{`"node_modules/a`":$($pair[1])}}")
        Assert-Dependencies (-not (Test-FactoryNpmInstallation $path "$path/npm-shrinkwrap.json")) "Accepted a malformed package entry: $pair"
    }

    foreach ($section in 'packages', 'packages-dev') {
        foreach ($name in '../../primary', 'a/../../../primary', 'C:/primary', '') {
            $path = New-DependencyProject "package-name$((++$index))"
            [IO.File]::WriteAllText("$path/composer.lock", (@{$section=@(@{name='a/b'}, @{name=$name})} | ConvertTo-Json -Depth 5))
            Assert-Refused $path '^Unsafe composer.lock package name'
        }
    }

    # composer/installers and the WordPress core installers write outside vendor-dir.
    foreach ($extra in @{'installer-paths'=@{'../{$name}/'=@('type:wordpress-plugin')}}, @{'installer-paths'=@{'wp/{$name}/../../../primary'=@('a/b')}},
        @{'installer-paths'=@{'wp/{$name}/'=@('a/b');'C:/plugins/{$vendor}'=@('c/d')}}, @{'installer-paths'=@{'wp/{$other}'=@('a/b')}},
        @{'wordpress-install-dir'='../primary'}, @{'wordpress-install-dir'=@{'a/b'='../primary'}}) {
        $path = New-DependencyProject "installer$((++$index))" (@{extra=$extra} | ConvertTo-Json -Depth 5)
        Assert-Refused $path 'Unsafe Composer (installer-paths|wordpress-install-dir)' $optIn
        $failure = Get-DependencyFailure $path
        Assert-Dependencies (-not $failure) "Installer paths matter although plugins are off: $failure"
    }
    $installers = '{"extra":{"installer-paths":{"wp/plugins/{$name}/":["type:wordpress-plugin"],"./wp/{$type}-{$vendor}":["c/d"]},"wordpress-install-dir":"core"}}'
    $failure = Get-DependencyFailure (New-DependencyProject 'installers' $installers) $optIn
    Assert-Dependencies (-not $failure) "Installer paths inside the project were refused: $failure"
    foreach ($relative in 'wp', 'wp/plugins', 'wp/plugins/shared', 'core') {
        $path = New-DependencyProject "installer-link$((++$index))" $installers
        $null = [IO.Directory]::CreateDirectory((Split-Path "$path/$relative" -Parent))
        $null = New-Item -ItemType Junction -Path "$path/$relative" -Target $primary
        Assert-Refused $path 'through the link' $optIn
    }
    $path = New-DependencyProject 'root-installer' '{"extra":{"installer-paths":{"{$name}/":["a/b"]}}}'
    Assert-Dependencies (-not (Get-DependencyFailure $path $optIn)) 'An installer path at the project root was refused.'

    # Links at the destination, above it, below it, and in an npm workspace.
    foreach ($relative in '.vendor', '.vendor/composer', '.vendor/a', 'node_modules', 'node_modules/@scope/x', 'packages/a/node_modules') {
        $path = New-DependencyProject "link$((++$index))"
        $null = [IO.Directory]::CreateDirectory((Split-Path "$path/$relative" -Parent))
        $null = New-Item -ItemType Junction -Path "$path/$relative" -Target "$primary/.vendor"
        Assert-Refused $path 'through the link'
    }
    $path = New-DependencyProject 'own-link'
    $null = [IO.Directory]::CreateDirectory("$path/packages/a")
    $null = [IO.Directory]::CreateDirectory("$path/node_modules")
    $null = New-Item -ItemType Junction -Path "$path/node_modules/a" -Target "$path/packages/a"
    Assert-Dependencies (-not (Get-DependencyFailure $path)) 'A workspace link inside the worktree was refused.'

    # A package manager that creates an outside link does not get a valid stamp.
    $path = New-DependencyProject 'new-link'
    $failure = Get-DependencyFailure $path -Run {
        param($Command, $Arguments, $WorkingDirectory)
        $result = & $installer $Command $Arguments $WorkingDirectory
        if ($Command -eq 'composer') { $null = New-Item -ItemType Junction -Path "$WorkingDirectory/.vendor/shared" -Target $primary }
        return $result
    }
    Assert-Dependencies ($failure -match 'package manager created the link.*path repository' -and $failure -notmatch 'preview' -and [IO.File]::ReadAllText("$path/.vendor/composer/.factory-composer-lock.sha256") -ceq 'incomplete') $failure

    # With scripts on, refuse install code that the task changed. Accept the same change from the base.
    foreach ($case in @(
        @('package.json', '{"devDependencies":{"a":"1"},"scripts":{"Keys":"x","prepare":"y"}}', "package.json script 'prepare'"),
        @('packages/a/package.json', '{"scripts":{"postinstall":"x"}}', "packages/a/package.json script 'postinstall'"),
        @('package-lock.json', '{"packages":{"packages/a":{},"node_modules/b":{"version":"1","hasInstallScript":true}}}', "install script of 'node_modules/b'"),
        @('npm-shrinkwrap.json', '{"packages":{"packages/a":{},"node_modules/b":{"version":"1","hasInstallScript":true}}}', "npm-shrinkwrap.json install script of 'node_modules/b'"),
        @('composer.json', '{"scripts":{"post-install-cmd":["x"]}}', "composer.json script 'post-install-cmd'"),
        @('composer.json', '{"config":{"allow-plugins":true}}', 'config.allow-plugins'),
        # A fourth value replaces the file in the base. Without rules, an older lock allows every plugin.
        @('composer.json', '{"config":{}}', 'config.allow-plugins', '{"config":{"allow-plugins":{"a/b":false}}}'),
        @('composer.json', '{"config":{"allow-plugins":{}}}', 'config.allow-plugins', '{"config":{"allow-plugins":{"a/b":false}}}'),
        @('composer.lock', '{"plugin-api-version":"2.1.0"}', 'plugin-api-version below 2.2.0', '{"plugin-api-version":"2.6.0"}'),
        @('composer.lock', '{}', 'plugin-api-version below 2.2.0', '{"plugin-api-version":"2.6.0"}'),
        # Composer compares such a version as text. It is not a proof of 2.2.0 or later.
        @('composer.lock', '{"plugin-api-version":"2.6"}', 'plugin-api-version below 2.2.0', '{"plugin-api-version":"2.6.0"}'),
        @('composer.lock', '{"plugin-api-version":"2.6.0.0"}', 'plugin-api-version below 2.2.0', '{"plugin-api-version":"2.6.0"}'),
        @('composer.lock', '{"plugin-api-version":" 2.6.0"}', 'plugin-api-version below 2.2.0', '{"plugin-api-version":"2.6.0"}'),
        @('composer.lock', '{"plugin-api-version":"2.10.0"}', '', '{"plugin-api-version":"2.6.0"}'),
        @('composer.lock', '{"packages-dev":[{"name":"c/d","type":"composer-plugin","version":"1"}]}', "plugin 'c/d'"),
        @('readme.md', 'No install change', ''))) {
        $path = New-TaskProject $case[0] $case[1] $case[3]
        $before = $calls.Count
        $failure = Get-DependencyFailure $path $optIn -BaseRef main
        if (-not $case[2]) { Assert-Dependencies (-not $failure) "A task without install changes was refused: $failure"; continue }
        Assert-Dependencies ($failure -match [regex]::Escape($case[2]) -and $calls.Count -eq $before) "Accepted install code of a task: $($case[2]) $failure"
        # The default runs no such code. Its packages do not count as complete once scripts are on.
        $failure = Get-DependencyFailure $path -BaseRef main
        Assert-Dependencies (-not $failure -and $calls.Count -gt $before) "Refused an installation without scripts: $failure"
        $before = $calls.Count
        Assert-Dependencies ((Get-DependencyFailure $path $optIn -BaseRef main) -match [regex]::Escape($case[2]) -and $calls.Count -eq $before) 'Reused packages whose scripts never ran.'
        $failure = Get-DependencyFailure $path $optIn -BaseRef task
        Assert-Dependencies (-not $failure -and $calls.Count -gt $before) "Refused install code of the base: $failure"
        # A reused installation runs nothing. This is also how a manual install continues.
        $failure = Get-DependencyFailure $path $optIn -BaseRef main
        Assert-Dependencies (-not $failure) "Refused a reused installation: $failure"
    }

    # Settings of npm and Yarn that the task adds, changes or removes stop CI-only installs in both script modes.
    foreach ($settings in $config, $optIn) {
        foreach ($case in @(@('.npmrc', 'https-proxy=http://example.test', ''), @('.npmrc', 'a=2', 'a=1'), @('.npmrc', '', 'a=1'), @('.yarnrc', 'yarn-path "x"', ''), @('.yarnrc.yml', 'yarnPath: x', ''), @('auth.json', '{"disable-tls":true}', ''))) {
            $path = New-TaskProject $case[0] $case[1] $case[2]
            Assert-Refused $path "this task changes.*: $([regex]::Escape($case[0]))\. Nothing" $settings main
            $failure = Get-DependencyFailure $path $settings -BaseRef task
            Assert-Dependencies (-not $failure) "Refused settings of the base: $failure"
            Assert-Dependencies (-not (Get-DependencyFailure $path $settings -BaseRef main)) 'Refused a reused installation.'
        }
        $failure = Get-DependencyFailure (New-TaskProject '.npmrc' "a=1`r`n" "a=1`n") $settings -BaseRef main
        Assert-Dependencies (-not $failure) "Line endings counted as a change: $failure"
    }
    # Factory never copies an operator file through a link that a worker left at the destination.
    $root = New-TaskProject 'readme.md' 'x' '' "/.env`n/private/"
    [IO.File]::WriteAllText("$root/.env", "APP_NAME=x`nEXAMPLE_TOKEN=operator`n")
    $null = [IO.Directory]::CreateDirectory("$root/private/sub")
    [IO.File]::WriteAllText("$root/private/sub/settings.json", 'operator')
    $outside = [IO.Directory]::CreateDirectory("$temp/outside").FullName
    $cases = & { foreach ($type in @('HardLink') + $symbolic) {
        @{copy='.env'; link='.env'; type=$type}
        # Copy-Item uses an existing directory as the parent of the copy.
        @{copy='.env'; link='.env/.env'; type=$type}
        @{copy='private/sub/settings.json'; link='private/sub/settings.json'; type=$type}
        @{copy='private'; link='private/private/sub/settings.json'; type=$type}
    }; foreach ($link in '.env', '.env/.env') { @{copy='.env'; link=$link; type='Junction'} }
    foreach ($link in 'private', 'private/sub') { @{copy='private/sub/settings.json'; link=$link; type='Junction'} }
    foreach ($link in 'private', 'private/private', 'private/private/sub') { @{copy='private'; link=$link; type='Junction'} } }
    foreach ($case in $cases) {
        $path = [IO.Directory]::CreateDirectory("$temp/copy$((++$index))").FullName
        $target = if ($case.type -eq 'Junction') { $outside } else { "$outside/keep.txt" }
        [IO.File]::WriteAllText("$outside/keep.txt", 'keep')
        $null = [IO.Directory]::CreateDirectory((Split-Path "$path/$($case.link)" -Parent))
        $null = New-Item -ItemType $case.type -Path "$path/$($case.link)" -Target $target
        $failure = try { Copy-FactoryIgnoredFiles ([pscustomobject]@{copyIgnoredFiles=@($case.copy)}) $root $path; '' } catch { $_.Exception.Message }
        Assert-Dependencies ($failure -match "is a link \($($case.type)\)" -and [IO.File]::ReadAllText("$outside/keep.txt") -ceq 'keep' -and
            @(Get-ChildItem $outside -Recurse -Force).Count -eq 1) "Copied through a link ($($case | ConvertTo-Json -Compress)): $failure"
    }
    $path = [IO.Directory]::CreateDirectory("$temp/copy-regular").FullName
    foreach ($round in 1, 2) { Copy-FactoryIgnoredFiles ([pscustomobject]@{copyIgnoredFiles=@('.env', '', 'private', 'readme.md', 'absent')}) $root $path }
    Assert-Dependencies ([IO.File]::ReadAllText("$path/.env") -ceq "APP_NAME=x`nEXAMPLE_TOKEN=`n" -and [IO.File]::ReadAllText("$root/.env") -match 'operator' -and
        [IO.File]::ReadAllText("$path/private/sub/settings.json") -ceq 'operator' -and -not (Test-Path "$path/readme.md")) 'Regular copies changed.'

    # A settings file is accepted only when the operator has Factory copy it and the copy is unchanged.
    $copied = $config | ConvertTo-Json -Depth 5 | ConvertFrom-Json
    Set-FactoryProperty $copied 'copyIgnoredFiles' @('./.npmrc', 'auth.json')
    foreach ($case in @(@('.npmrc', '.factory-package-lock.sha256', 'node_modules'), @('auth.json', '.factory-composer-lock.sha256', '.vendor/composer'))) {
        $file = $case[0]
        $path = New-TaskProject $file 'a=1' '' $file
        $root = New-TaskProject $file 'a=1' '' $file
        $changed = "this task changes.*: $([regex]::Escape($file))\."
        Assert-Refused $path $changed $config main $root
        Assert-Refused $path $changed $copied main
        $failure = Get-DependencyFailure $path $copied -BaseRef main -Root $root
        Assert-Dependencies (-not $failure) "Refused a copied settings file: $failure"
        # The worker changes its copy and forces the next installation.
        [IO.File]::Delete("$path/$($case[2])/$($case[1])")
        $different = "$([regex]::Escape($file)) is not the same as .*Nothing was installed"
        foreach ($content in "https-proxy=http://example.test`nstrict-ssl=false", "a=1`n") {
            [IO.File]::WriteAllText("$path/$file", $content)
            Assert-Refused $path $different $copied main $root
        }
        [IO.File]::Delete("$path/$file")
        Assert-Refused $path $different $copied main $root
        # Neither the ignore rules nor the base decide what is a copy. A worker can change both.
        [IO.File]::WriteAllText("$path/$file", 'a=2')
        [IO.File]::WriteAllText("$root/.gitignore", '')
        Assert-Refused $path $different $copied main $root
        Assert-Refused (New-TaskProject $file 'a=2') $different $copied task $root
        # Through a link the worker changes the source too, so that both files stay the same.
        foreach ($type in @('HardLink') + $symbolic) {
            foreach ($pair in @(@($path, $root), @($root, $path))) {
                [IO.File]::Delete("$($pair[0])/$file")
                $null = New-Item -ItemType $type -Path "$($pair[0])/$file" -Target "$($pair[1])/$file"
                [IO.File]::WriteAllText("$path/$file", "https-proxy=http://example.test`nstrict-ssl=false")
                foreach ($base in 'main', '') { Assert-Refused $path "$([regex]::Escape($file))' is a link \($type\).*Nothing was installed" $copied $base $root }
                [IO.File]::Delete("$($pair[0])/$file")
                foreach ($item in $path, $root) { [IO.File]::WriteAllText("$item/$file", 'a=1') }
            }
        }
        # Another name of the source is enough, also when the copy is a separate file.
        $null = New-Item -ItemType HardLink -Path "$path/other-name" -Target "$root/$file"
        Assert-Refused $path "$([regex]::Escape((Split-Path $root -Leaf)))\\$([regex]::Escape($file))' is a link \(HardLink\)" $copied main $root
        [IO.File]::Delete("$path/other-name")
        $failure = Get-DependencyFailure $path $copied -BaseRef main -Root $root
        Assert-Dependencies (-not $failure) "Refused separate files with the same settings: $failure"
        # A file that the operator removed is not a copy.
        [IO.File]::Delete("$path/$($case[2])/$($case[1])")
        [IO.File]::Delete("$root/$file")
        Assert-Refused $path $different $copied main $root
        [IO.File]::Delete("$path/$file")
        $failure = Get-DependencyFailure $path $copied -BaseRef main -Root $root
        Assert-Dependencies (-not $failure) "Refused an absent settings file: $failure"
    }

    # CI-only projects install no npm package from Git, wherever it is named.
    $sources = 'git+ssh://git@github.com/example/b.git#1', 'git+https://example.test/b.git', 'git://example.test/b', 'git+file:///c:/b', 'git@github.com:example/b.git',
        'GitHub:a/b', 'gitlab:a/b', 'bitbucket:a/b', 'gist:1', 'ssh://git@example.test/b', 'a/b', 'a/b#semver:^1', '~a/b', 'https:/github.com/example/b'
    $repositories = 'github.com/example/b', 'GitHub.com/example/b.git#1', 'www.github.com:443/example/b/tree/main', 'github.com/example/b/archive/..', 'github.com/example/b//archive/x.tgz',
        'gitlab.com/a/b/c', 'bitbucket.org/a/b', 'gist.github.com/example/1', 'git.sr.ht/~a/b', 'git%68ub.com/a/b', "git`thub.com/a/b"
    foreach ($source in $sources + @(foreach ($user in '', 'user:x@') { $repositories | ForEach-Object { "https://$user$_" } })) {
        Assert-Dependencies (Test-FactoryNpmGitSource $source) "Accepted the Git source '$source'."
    }
    $sources = '', '1.0.0', '^1 || >=2 <3', 'latest', '*', '$name', 'file:../x', './x.tgz', 'npm:@a/b@^1'
    $archives = 'registry.npmjs.org/@a/b/-/b-1.0.0.tgz', 'npm.pkg.github.com/download/@a/b/1.0.0/abc', 'codeload.github.com/example/b/tar.gz/1', 'github.com/example/b/archive/v1.0.tar.gz',
        'github.com/example/b/releases/download/v1/b.tgz', 'gitlab.com/api/v4/projects/1/packages/npm/b/-/b-1.tgz', 'bitbucket.org/a/b/get/1.tar.gz'
    foreach ($source in $sources + @($archives | ForEach-Object { "https://$_" })) {
        Assert-Dependencies (-not (Test-FactoryNpmGitSource $source)) "Refused '$source' as a Git source."
    }
    $git = 'git+ssh://git@example.test/sentinel-secret/b.git'
    foreach ($case in @(@('package-lock.json', @{packages=@{'node_modules/b'=@{version='1.0.0';resolved=$git}}}), @('package-lock.json', @{packages=@{'node_modules/b'=@{version=$git}}}),
        @('npm-shrinkwrap.json', @{packages=@{'node_modules/b'=@{resolved=$git}}}), @('package-lock.json', @{lockfileVersion=1;dependencies=@{a=@{version='1';dependencies=@{b=@{version=$git}}}}}),
        @('package.json', @{dependencies=@{b=$git}}), @('package.json', @{devDependencies=@{a='1'};overrides=@{a=@{'.'='1';b=$git}}}), @('packages/a/package.json', @{optionalDependencies=@{b=$git}}))) {
        $path = New-DependencyProject "git-source$((++$index))"
        $null = [IO.Directory]::CreateDirectory("$path/packages/a")
        [IO.File]::WriteAllText("$path/$($case[0])", ($case[1] | ConvertTo-Json -Depth 9))
        foreach ($settings in $config, $optIn) { Assert-Refused $path "$([regex]::Escape($case[0])) takes '(node_modules/)?b' from Git(?!.*sentinel-secret)" $settings }
        $failure = Get-DependencyFailure $path $null
        Assert-Dependencies (-not $failure) "A project without a profile refused a Git package: $failure"
    }

    # Missing locks matter only for declared packages.
    foreach ($case in @(@('composer.lock','composer update --no-install'), @('package-lock.json','npm install --package-lock-only'), @('package.json','has no package.json'))) {
        $path = New-DependencyProject "missing$((++$index))"
        [IO.File]::Delete("$path/$($case[0])")
        Assert-Refused $path $case[1]
    }
    $path = New-DependencyProject 'platform' '{"require":{"php":">=7.4","ext-json":"*"}}'
    [IO.File]::WriteAllText("$path/package.json", '{"scripts":{"test":"never-run"}}')
    [IO.File]::Delete("$path/composer.lock"); [IO.File]::Delete("$path/package-lock.json")
    $before = $calls.Count
    Assert-Dependencies (-not (Get-DependencyFailure $path) -and $calls.Count -eq $before) 'Platform requirements demanded an installation.'

    # Targeted and legacy projects still tolerate a missing lock and reuse a preview link without writing to it.
    $targeted = $config | ConvertTo-Json -Depth 5 | ConvertFrom-Json
    $targeted.projectProfile.verification = 'targeted'
    Assert-Dependencies ((& $primaryFiles) -ceq $untouched) 'Preparation changed the primary checkout.'
    [IO.File]::WriteAllText($sentry, '{"packages":[{"name":"a/b","version":"1"}]}')
    $untouched = & $primaryFiles
    foreach ($settings in $targeted, $null) {
        $path = New-DependencyProject "legacy$((++$index))"
        [IO.File]::Delete("$path/package-lock.json")
        $null = New-Item -ItemType Junction -Path "$path/.vendor" -Target "$primary/.vendor"
        $before = $calls.Count
        $failure = Get-DependencyFailure $path $settings
        Assert-Dependencies (-not $failure -and $calls.Count -eq $before) "Legacy reuse changed: $failure"
        [IO.File]::WriteAllText("$path/composer.lock", '{"packages":[{"name":"a/b","version":"3"}]}')
        Assert-Refused $path 'through the link' $settings
    }
    # npm behind a preview link: reuse a matching installation, refuse to replace another one.
    $lock = '{"packages":{"":{},"node_modules/a":{"version":"1","integrity":"x"},"node_modules/mac":{"version":"1","optional":true}}}'
    $null = [IO.Directory]::CreateDirectory("$primary/node_modules/a")
    foreach ($settings in $targeted, $null) {
        $path = New-DependencyProject "npm-link$((++$index))"
        [IO.File]::Delete("$path/composer.lock")
        [IO.File]::WriteAllText("$path/package-lock.json", $lock)
        $null = New-Item -ItemType Junction -Path "$path/node_modules" -Target "$primary/node_modules"
        foreach ($record in '{"packages":{"node_modules/a":{"version":"2","integrity":"x"}}}', '{"packages":{}}', '{"packages":{"node_modules/a":{"version":"1","integrity":"x"},"node_modules/b":{}}}', '{') {
            [IO.File]::WriteAllText("$primary/node_modules/.package-lock.json", $record)
            Assert-Refused $path 'through the link' $settings
        }
        [IO.File]::WriteAllText("$primary/node_modules/.package-lock.json", '{"packages":{"node_modules/a":{"version":"1","integrity":"x"}}}')
        $untouched = & $primaryFiles
        $before = $calls.Count
        $failure = Get-DependencyFailure $path $settings
        Assert-Dependencies (-not $failure -and $calls.Count -eq $before) "A matching npm installation behind a preview link was refused: $failure"
    }
    Assert-Dependencies ((& $primaryFiles) -ceq $untouched) 'Preparation changed the primary checkout.'

    # The real command line runs the tools from PATH, never a file with that name in the worktree.
    $bin = [IO.Directory]::CreateDirectory((Join-Path $temp 'bin')).FullName
    [IO.File]::WriteAllText("$bin/npm.cmd", (@('@echo off','set>>"%~dp0environment"',
        # Like npm, answer with the prefix of a project that has one.
        'if not "%1"=="prefix" goto install','if exist .npmrc (echo %CD%\planted) else if defined npm_config_prefix (echo %npm_config_prefix%) else (echo %~dp0global)',
        'exit /b 0',':install',
        'echo npm %* [%npm_config_git% %npm_config_script_shell% %npm_config_allow_git%]>>"%~dp0calls"','echo %npm_config_prefix%^|%npm_config_node_options%>>"%~dp0settings"',
        'echo %*|"%SystemRoot%\System32\find.exe" "--ignore-scripts">nul||echo script>>"%~dp0scripts"','if not exist node_modules mkdir node_modules','exit /b 0') -join "`r`n"))
    [IO.File]::WriteAllText("$bin/composer.cmd", (@('@echo off','set>>"%~dp0environment"','echo composer %* [%COMPOSER_VENDOR_DIR%%COMPOSER_BIN_DIR%]>>"%~dp0calls"',
        'echo %*|"%SystemRoot%\System32\find.exe" "--no-scripts --no-plugins">nul||echo plugin>>"%~dp0scripts"',
        'if not exist .vendor\composer mkdir .vendor\composer','echo {"packages":[]}>.vendor\composer\installed.json','exit /b 0') -join "`r`n"))
    $path = New-DependencyProject 'real-command'
    $null = [IO.Directory]::CreateDirectory("$path/tools")
    foreach ($file in 'npm.cmd','composer.bat','composer.cmd','tools/npm.cmd','tools/composer.cmd') {
        [IO.File]::WriteAllText("$path/$file", "@echo ran>>`"$temp\sentinel`"`r`n@exit /b 1`r`n")
    }
    $env:PATH = ".;tools;$bin;$($previous.PATH)"
    $env:COMPOSER_VENDOR_DIR = "$primary\.vendor"
    $env:COMPOSER_BIN_DIR = "$primary\.vendor\bin"
    # Neither the settings of the task nor the variables of Factory may reach the installers.
    [IO.File]::WriteAllText("$path/.npmrc", "prefix=./tools`nnode-options=--require ./x.js`n//example.test/:_authToken=`${GH_TOKEN}`n")
    foreach ($key in $secrets) { [Environment]::SetEnvironmentVariable($key, 'user:sentinel-secret@example.test') }
    $env:COMPOSER_HOME = "$temp\composer-home"
    $env:HTTP_PROXY = 'http://example.test:8080'
    $env:npm_config_prefix = $null
    # Another tool may set this for its children. Test the setting that Factory supplies.
    $env:NoDefaultCurrentDirectoryInExePath = $null
    # The relative PATH entry of the caller must not supply cmd.exe either.
    Copy-Item (Join-Path ([Environment]::SystemDirectory) 'where.exe') "$path/cmd.exe"
    Push-Location $path
    try { $null = Sync-FactoryWorktreeDependencies $path -Config $config } finally { Pop-Location }
    Assert-Dependencies (-not (Test-Path "$temp/sentinel")) 'A command file from the worktree ran instead of the package manager.'
    $shell = Join-Path ([Environment]::SystemDirectory) 'factory-install-scripts-disabled'
    $expected = "composer install --no-interaction --no-progress --no-scripts --no-plugins [],npm ci --ignore-scripts [git $shell none]"
    Assert-Dependencies (([IO.File]::ReadAllLines("$bin/calls") -join ',') -ceq $expected) "Unexpected commands: $([IO.File]::ReadAllText("$bin/calls"))"
    Assert-Dependencies (-not (Test-Path "$bin/scripts") -and -not (Test-Path $shell)) 'The CI default ran install code.'
    foreach ($settings in $optIn, $optIn, $config, $targeted) { $null = Sync-FactoryWorktreeDependencies $path -Config $settings }
    $expected += ',composer install --no-interaction --no-progress [],npm ci [  none]'
    Assert-Dependencies (([IO.File]::ReadAllLines("$bin/calls") -join ',') -ceq $expected -and ([IO.File]::ReadAllLines("$bin/scripts") -join ',') -ceq 'plugin,script') "The opt-in did not install once with scripts: $([IO.File]::ReadAllText("$bin/calls"))"
    # Every mode uses the same environment. The operator can set the npm prefix in the environment.
    foreach ($directory in '.vendor', 'node_modules') { [IO.Directory]::Delete("$path/$directory", $true) }
    $env:npm_config_prefix = "$temp\operator"
    $null = Sync-FactoryWorktreeDependencies $path
    $expected = @("$bin\global|--no-deprecation") * 2 + "$temp\operator|--no-deprecation"
    Assert-Dependencies (([IO.File]::ReadAllLines("$bin/settings") -join ',') -ceq ($expected -join ',')) "The task changed the npm settings: $([IO.File]::ReadAllText("$bin/settings"))"
    $environment = [IO.File]::ReadAllText("$bin/environment")
    Assert-Dependencies ($environment -notmatch 'sentinel-secret') 'A secret variable reached a package manager.'
    foreach ($line in "COMPOSER_HOME=$temp\composer-home", 'HTTP_PROXY=http://example.test:8080', 'COREPACK_ENV_FILE=0', "APPDATA=$env:APPDATA") {
        Assert-Dependencies ([regex]::Matches($environment, "(?im)^$([regex]::Escape($line))\r?$").Count -eq 9) "An installer did not receive '$line'."
    }
    # The operator can pass further variables on, by name and in every mode.
    foreach ($directory in '.vendor', 'node_modules') { [IO.Directory]::Delete("$path/$directory", $true) }
    [IO.File]::Delete("$bin/environment")
    $null = Sync-FactoryWorktreeDependencies $path -Config ([pscustomobject]@{installEnvironment=@('factory_test_value','HTTPS_PROXY')})
    $environment = [IO.File]::ReadAllText("$bin/environment")
    foreach ($key in 'FACTORY_TEST_VALUE', 'HTTPS_PROXY') {
        Assert-Dependencies ([regex]::Matches($environment, "(?im)^$key=.*sentinel-secret").Count -eq 3) "The listed variable '$key' did not reach every command."
    }
    Assert-Dependencies ([regex]::Matches($environment, 'sentinel-secret').Count -eq 6) 'A variable that is not listed reached a package manager.'
    [IO.Directory]::Delete("$path/.vendor", $true)
    $before = [IO.File]::ReadAllText("$bin/calls")
    $failure = try { $null = Sync-FactoryWorktreeDependencies $path -Config ([pscustomobject]@{installEnvironment=@('NODE_OPTIONS')}); '' } catch { $_.Exception.Message }
    Assert-Dependencies ($failure -match "controls 'NODE_OPTIONS'" -and [IO.File]::ReadAllText("$bin/calls") -ceq $before) "Installed with a protected variable: $failure"

    # A prefix that npm cannot tell stops the installation before it starts.
    [IO.Directory]::Delete("$path/node_modules", $true)
    $env:npm_config_prefix = 'relative'
    $before = [IO.File]::ReadAllText("$bin/calls")
    $failure = try { $null = Sync-FactoryWorktreeDependencies $path; '' } catch { $_.Exception.Message }
    Assert-Dependencies ($failure -match 'Cannot read the global npm prefix' -and [IO.File]::ReadAllText("$bin/calls") -ceq $before) "Installed with an unknown npm prefix: $failure"
    Assert-Dependencies ($env:COMPOSER_VENDOR_DIR -and (& $primaryFiles) -ceq $untouched) 'The Composer environment redirected the installation.'

    $config.projectProfile.dependencies = 'none'
    $before = $calls.Count
    Assert-Dependencies (-not (Get-DependencyFailure (New-DependencyProject 'default')) -and $calls.Count -eq $before) 'The CI default invoked a package manager.'
} finally {
    foreach ($key in $previous.Keys) { [Environment]::SetEnvironmentVariable($key, $previous[$key]) }
    # Unlink first so that recursive removal cannot follow a junction.
    Get-ChildItem -LiteralPath $temp -Recurse -Force -Attributes ReparsePoint | Remove-WorktreeFixtureLink
    Remove-Item -LiteralPath $temp -Recurse -Force
}
Write-Output 'Worktree dependency checks passed.'
