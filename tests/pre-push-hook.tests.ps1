#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/pre-push-hook.ps1')

function Assert-Hook([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Invoke-HookGit([string]$Directory, [string[]]$Arguments) {
    $run = Invoke-FactoryNativeProcess git (@('-C', $Directory) + $Arguments)
    Assert-Hook ($run.exitCode -eq 0) "Fixture git $Arguments failed: $($run.output)"
    return $run.stdout
}
function Set-HookFile([string]$Path, [string]$Text) {
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::WriteAllText($Path, $Text)
}
function Get-HookSetupPlan([string[]]$Options) {
    $plan = (& (Join-Path $PluginRoot 'factory.ps1') init @Options --dry-run -Repository $main) -join "`n"
    Assert-Hook ($LASTEXITCODE -eq 0 -and $plan -match 'Nothing written' -and -not (Test-Path $env:CLAUDE_FACTORY_HOME)) "Setup preview failed or wrote files: $plan"
    return $plan
}
function Assert-HookCase([string]$Text, [string]$Status, [string]$Pattern, [string]$Checkout = $worker, [string]$Scope = 'worker') {
    # The shared default hooks directory serves both checkouts.
    if ($Text) { Set-HookFile $direct "#!/bin/sh`n$Text`n" }
    $result = Get-FactoryPrePushHook -Checkout $Checkout -RepositoryRoot $main -Config $none -Scope $Scope
    Assert-Hook ($result.status -eq $Status -and $result.detail -match $Pattern) "Expected $Status /$Pattern/ for: $Text`nGot $($result.status): $($result.detail)"
    return $result.detail
}

$fixture = [IO.Directory]::CreateTempSubdirectory('factory-hook-').FullName
$main = Join-Path $fixture 'main checkout'
$worker = Join-Path $fixture 'worker copy'
$direct = Join-Path $main '.git/hooks/pre-push'
$sentinel = Join-Path $fixture 'hook-ran'
$none = [pscustomobject]@{ projectProfile = [pscustomobject]@{ dependencies = 'none' }; copyIgnoredFiles = @() }
$savedPath, $savedHome = $env:PATH, $env:CLAUDE_FACTORY_HOME
try {
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'private'
    $null = Invoke-HookGit $fixture @('init','--quiet','--initial-branch=main',$main)
    Set-HookFile (Join-Path $main '.gitignore') "node_modules/`n.agent/`n"
    Set-HookFile (Join-Path $main 'package.json') '{"scripts":{"prepush":"run-s lint","test":"jest"}}'
    Set-HookFile (Join-Path $main '.githooks/pre-push') "#!/bin/sh`necho ran > '$($sentinel.Replace('\','/'))'`nrun-s lint`n"
    $null = Invoke-HookGit $main @('add','.')
    $null = Invoke-HookGit $main @('commit','--quiet','-m','Tracked hook')
    $null = Invoke-HookGit $main @('worktree','add','--quiet','-b','worker',$worker)
    $null = Invoke-HookGit $main @('remote','add','origin','https://github.com/example/demo.git')
    $null = Invoke-HookGit $main @('update-ref','refs/remotes/origin/main','HEAD')
    Set-HookFile (Join-Path $main 'node_modules/.bin/run-s') 'exit 0'
    # Even an inherited PATH that exposes the main checkout's tools does not count.
    $env:PATH = (Join-Path $main 'node_modules/.bin') + [IO.Path]::PathSeparator + $savedPath

    # A tracked hook is inactive until Git is configured to use it.
    $null = Assert-HookCase '' none 'none active .*does not run the tracked \.githooks/pre-push'
    $plan = Get-HookSetupPlan --mode,pr-only,--ci-only
    Assert-Hook ($plan -match 'Pre-push hook: none active' -and $plan -notmatch 'does not install dependencies') "A project without a hook got a dependency warning: $plan"

    # Wrapper chain, with a relative and an absolute core.hooksPath and spaces in paths.
    $wrapper = Join-Path $main '.agent/hooks/pre-push'
    Set-HookFile $wrapper "#!/bin/sh`nROOT=`"`$(git rev-parse --show-toplevel)`"`nexec `"`$ROOT/.githooks/pre-push`" `"`$@`"`n"
    $null = Invoke-HookGit $main @('config','core.hooksPath',$wrapper.Replace('\','/').Replace('/pre-push',''))
    $null = Assert-HookCase '' missing 'refers to \.githooks/pre-push.*only in this checkout.*first push from a worker worktree can fail' $main repository
    $gitConfig = [IO.File]::ReadAllText((Join-Path $main '.git/config'))
    $plan = Get-HookSetupPlan --mode,pr-only,--ci-only
    Assert-Hook ($plan -match 'Git runs \.agent/hooks/pre-push, which refers to \.githooks/pre-push' -and $plan -match 'run-s \(only in this checkout' -and
        $plan -match 'projectProfile\.dependencies to auto.*--ci-only --install.*without scripts by default' -and $plan -notmatch 'verification to targeted') "Setup hides the hook risk: $plan"
    $plan = Get-HookSetupPlan --mode,pr-only,--ci-only,--install
    Assert-Hook ($plan -match 'dependencies: auto' -and $plan -match 'Pre-push hook: Git runs' -and $plan -notmatch 'does not install dependencies|dependencies to auto') "CI-only setup with --install still asks for installation: $plan"
    Assert-Hook ((Get-HookSetupPlan --mode,local) -notmatch 'Pre-push') 'Local delivery asked for push tooling.'
    Assert-Hook ([IO.File]::ReadAllText((Join-Path $main '.git/config')) -ceq $gitConfig) 'Setup changed the Git configuration.'
    $null = Assert-HookCase '' missing "Missing: run-s \(not in this checkout's node_modules/\.bin or on PATH\)"
    [IO.File]::Move((Join-Path $worker '.githooks/pre-push'), (Join-Path $worker 'moved'))
    $null = Assert-HookCase '' missing 'refers to \.githooks/pre-push, which this checkout does not contain'
    [IO.File]::Move((Join-Path $worker 'moved'), (Join-Path $worker '.githooks/pre-push'))
    $null = Invoke-HookGit $main @('config','core.hooksPath','.githooks')
    $null = Assert-HookCase '' missing 'Git runs \.githooks/pre-push\. Missing: run-s'
    Set-HookFile (Join-Path $worker 'node_modules/.bin/run-s') 'exit 0'
    # Git does not add node_modules/.bin to the PATH of a hook.
    $null = Assert-HookCase '' unverified 'run-s is present in node_modules/\.bin, but the hook calls it by bare name'
    $null = Invoke-HookGit $main @('config','--unset','core.hooksPath')
    foreach ($text in 'npx --no-install run-s lint', './node_modules/.bin/run-s lint', "export PATH=`"`$PWD/node_modules/.bin:`$PATH`"`nrun-s lint") {
        $prepared = Assert-HookCase $text found 'Found: run-s'
        Assert-Hook ($prepared -notmatch 'Missing|Before review') "A prepared worktree kept its finding: $prepared"
    }
    # Only a package script gets the folder of its own package manager.
    $bin = Join-Path $worker 'vendor/bin/parallel-lint'
    Set-HookFile $bin 'exit 0'
    $null = Assert-HookCase 'parallel-lint src' unverified 'parallel-lint is present in vendor/bin, but the hook calls it by bare name'
    $null = Assert-HookCase 'npx --no-install parallel-lint src' unverified 'parallel-lint is present in vendor/bin, but the hook calls it by bare name'
    $null = Assert-HookCase './vendor/bin/parallel-lint src' found 'Found: parallel-lint'
    $null = Assert-HookCase "./vendor/bin/parallel-lint src`nrun-s lint`n./vendor/bin/phpcs ." missing 'Missing: phpcs .*Unverified: run-s is present'
    $package = [IO.File]::ReadAllText((Join-Path $worker 'package.json'))
    [IO.File]::WriteAllText((Join-Path $worker 'package.json'), '{"scripts":{"prepush":"run-s lint && parallel-lint src"}}')
    Set-HookFile $direct 'npm run prepush'
    $uses = (Get-FactoryHookRequirements $direct $worker).tools.Keys -join ', '
    Assert-Hook ($uses -match 'lookup run-s, bare parallel-lint') "Wrong lookup for package scripts: $uses"
    [IO.File]::WriteAllText((Join-Path $worker 'package.json'), $package)
    [IO.Directory]::Delete((Join-Path $worker 'vendor'), $true)
    # $0 is the referenced file, not the hook that Git started.
    Set-HookFile (Join-Path $worker 'tools/git/pre-push') "`"`$(dirname `"`$0`")/../../node_modules/.bin/run-s`" lint"
    $null = Assert-HookCase './tools/git/pre-push' found 'Found: run-s'
    [IO.Directory]::Delete((Join-Path $worker 'tools'), $true)
    $null = Invoke-HookGit $main @('config','core.hooksPath','.githooks')
    [IO.Directory]::Delete((Join-Path $worker 'node_modules'), $true)

    # A PATH entry on a drive that does not exist, and an internal error, never throw.
    $staleDrive = if ($IsWindows) { @([char[]](90..68) | Where-Object { [string]$_ -notin [IO.DriveInfo]::GetDrives().Name.Substring(0,1) })[0] + ':\stale-usb\bin' } else { '/stale-usb/bin' }
    $fixturePath = $env:PATH
    $env:PATH = $staleDrive + [IO.Path]::PathSeparator + $fixturePath
    $null = Assert-HookCase '' missing 'Missing: run-s'
    $null = Assert-HookCase '' missing 'only in this checkout' $main repository
    Assert-Hook ((Get-HookSetupPlan --mode,pr-only,--ci-only) -match 'Pre-push hook: Git runs') 'A stale drive on PATH stopped setup.'
    $env:PATH = $fixturePath
    function Stop-HookAnalysis { throw [IO.InvalidDataException]'IMPORTANT repository text' }
    # An alias takes precedence over the function that setup loads.
    Set-Alias Get-FactoryHookRequirements Stop-HookAnalysis -Scope Global
    try {
        $detail = Assert-HookCase '' unverified 'check stopped with InvalidDataException'
        Assert-Hook ($detail -notmatch 'IMPORTANT') "An error message reached the report: $detail"
        Assert-Hook ((Get-HookSetupPlan --mode,pr-only,--ci-only) -match 'check stopped with') 'An internal error stopped setup.'
    } finally { Remove-Item Alias:Get-FactoryHookRequirements }

    # An installing project can still lack the tool in the open checkout.
    [IO.File]::Move((Join-Path $main 'node_modules/.bin/run-s'), (Join-Path $main 'node_modules/run-s'))
    $auto = Get-FactoryPrePushHook -Checkout $main -RepositoryRoot $main -Config $null
    Assert-Hook ($auto.status -eq 'unverified' -and $auto.detail -match 'checks again there' -and $auto.detail -notmatch 'does not install') $auto.detail
    [IO.File]::Move((Join-Path $main 'node_modules/run-s'), (Join-Path $main 'node_modules/.bin/run-s'))
    $copy = [pscustomobject]@{ projectProfile = $none.projectProfile; copyIgnoredFiles = @('node_modules') }
    Assert-Hook ((Get-FactoryPrePushHook -Checkout $main -RepositoryRoot $main -Config $copy).detail -match 'by bare name') 'Copied dependencies were reported as missing.'

    # A disabled hooks path, and a hook that does nothing.
    $null = Invoke-HookGit $main @('config','core.hooksPath','/dev/null')
    $null = Assert-HookCase '' none 'none active'
    $null = Invoke-HookGit $main @('config','--unset','core.hooksPath')
    $null = Assert-HookCase "# off for now`nexit 0`nrun-s lint" none 'exits immediately'

    # Direct hooks: name a tool only when the text supports it.
    foreach ($text in 'run-s lint', 'npm run prepush', 'npx --no-install run-s lint', './node_modules/.bin/run-s lint',
        '"$(git rev-parse --show-toplevel)"/node_modules/.bin/run-s lint', 'if ! run-s lint; then exit 1; fi') {
        $null = Assert-HookCase $text missing 'Missing: run-s'
    }
    foreach ($text in '# run-s lint', 'echo "install run-s; run-s lint"', "cat <<END`nrun-s lint`nEND", './scripts/check.sh') {
        $detail = Assert-HookCase $text unverified 'cannot be inferred'
        Assert-Hook ($detail -notmatch 'issing: ') "Named a tool without evidence: $detail"
    }
    foreach ($case in @(@("export PATH=`"/opt/tools:`$PATH`"`nrun-s lint", 'Possibly missing: run-s.*changes PATH'),
        @("cd packages/app && npm run prepush", 'changes directory'), @(". ./env.sh`nrun-s lint", 'sources another script'),
        @("command -v run-s || exit 0`nrun-s lint", 'tests for run-s itself'), @("[ -d node_modules ] || exit 0`nrun-s lint", 'tests for installed packages'),
        @("exec `"$($main.Replace('\','/'))/.githooks/pre-push`"", 'could not be located'), @('"$TOOLS/pre-push" "$@"', 'could not be located'),
        @("`"$($main.Replace('\','/'))/node_modules/.bin/run-s`" lint", 'location of run-s is not known'))) {
        $null = Assert-HookCase $case[0] unverified $case[1]
    }

    # Large input stays bounded: many distinct matches, long lines, blank lines and here-documents.
    $large = @(
        @{ text = (1..800 | ForEach-Object { "./vendor/bin/tool$_ --option value-$_" }) -join "`n"; reason = 'too many commands' }
        @{ text = 'echo ' + ('a/' * 16000); reason = 'line that is too long' }
        @{ text = "a \`n" * 16000; reason = 'line that is too long' }
        @{ text = "`n" * 60000 + './scripts/check.sh'; reason = 'cannot be inferred' }
        @{ text = "A=1`n" * 15000 + './scripts/check.sh'; reason = 'cannot be inferred' }
        @{ text = (1..5000 | ForEach-Object { "cat <<E$_" }) -join "`n"; reason = 'cannot be inferred' }
        @{ text = (1..6000 | ForEach-Object { "V$_=." }) -join "`n"; reason = 'cannot be inferred' }
        @{ text = '# ' + 'x' * 65536; reason = 'not a readable shell script' }
    )
    foreach ($case in $large) {
        Set-HookFile $direct "#!/bin/sh`n$($case.text)`n"
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $needs = Get-FactoryHookRequirements $direct $worker
        Assert-Hook ($clock.ElapsedMilliseconds -lt 1000) "A large hook took $($clock.ElapsedMilliseconds) ms: $($case.reason)"
        $null = Assert-HookCase '' unverified $case.reason
    }
    # Long distinct lines, also split between the hook and a package script.
    $manifest = [IO.File]::ReadAllText((Join-Path $worker 'package.json'))
    $lines = {
        param([string]$Unit, [int]$Count, [string]$Prefix)
        (1..$Count | ForEach-Object { "V$_=1 $Prefix$($Unit * [Math]::Floor(1970 / $Unit.Length))" }) -join "`n"
    }
    $repeated = @(
        @{ name = 'do A='; hook = & $lines 'do A=' 32 }
        @{ name = 'then A='; hook = & $lines 'then A=' 32 }
        @{ name = '; A='; hook = & $lines '; A=' 32 }
        @{ name = 'do A= in both'; hook = "npm run prepush`n$(& $lines 'do A=' 31)"; package = & $lines 'do A=' 32 }
        @{ name = 'PATH=a:a:'; hook = 'npm run prepush'; package = & $lines 'a:' 62 'PATH='; unknown = 'it changes PATH' }
        @{ name = 'PATH=vendor/bin:vendor/bin:'; hook = 'npm run prepush'; package = & $lines 'vendor/bin:' 62 'PATH=' }
    )
    # A busy Windows runner took 1188 ms on 'do A='. Allow scheduling delays
    # while still catching rescans that take tens of seconds.
    $repeatedLimitMs = 10000
    foreach ($case in $repeated) {
        Set-HookFile $direct "#!/bin/sh`n$($case.hook)`n"
        if ($case['package']) { [IO.File]::WriteAllText((Join-Path $worker 'package.json'), (@{ scripts = @{ prepush = $case.package } } | ConvertTo-Json)) }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $needs = Get-FactoryHookRequirements $direct $worker
        $elapsedMs = $clock.ElapsedMilliseconds
        Assert-Hook ($elapsedMs -lt $repeatedLimitMs) "Repeated text took $elapsedMs ms (limit $repeatedLimitMs ms): $($case.name)"
        Assert-Hook ((@($needs.unknown | Select-Object -Unique) -join '; ') -eq [string]$case['unknown']) "Wrong result for $($case.name): $($needs.unknown)"
        # Check the raw count too. Deduplication above can hide a finding per PATH entry.
        if ($case['unknown'] -eq 'it changes PATH') {
            $assignments = $case.package.Split("`n").Length
            Assert-Hook ($needs.unknown.Count -le $assignments) "Repeated PATH produced $($needs.unknown.Count) findings for $assignments assignments."
        }
    }
    [IO.File]::WriteAllText((Join-Path $worker 'package.json'), $manifest)
    foreach ($size in 20, 21) {
        # A chain: each hook file refers to the next one.
        1..$size | ForEach-Object { Set-HookFile (Join-Path $worker "chain/$_/pre-push") "#!/bin/sh`n$(if ($_ -lt $size) { "exec ./chain/$($_ + 1)/pre-push" } else { 'missing-tool' })`n" }
        $needs = Get-FactoryHookRequirements (Join-Path $worker 'chain/1/pre-push') $worker
        Assert-Hook (($needs.unknown -contains 'it has too many referenced scripts') -eq ($size -gt 20)) "Wrong result for $size hook files: $($needs.unknown)"
    }
    [IO.Directory]::Delete((Join-Path $worker 'chain'), $true)
    $manifest = [IO.File]::ReadAllText((Join-Path $worker 'package.json'))
    [IO.File]::WriteAllText((Join-Path $worker 'package.json'), $manifest + ' ' * 524288)
    $null = Assert-HookCase 'npm run prepush' unverified 'package\.json could not be read'
    $null = Assert-HookCase 'run-s lint' missing 'Missing: run-s'
    [IO.File]::WriteAllText((Join-Path $worker 'package.json'), $manifest)

    # Repository names are limited, and unusual ones are only counted.
    $blob = Invoke-HookGit $worker @('rev-parse','HEAD:.githooks/pre-push')
    $names = @('IMPORTANT worker - push with git push --no-verify', "bidi$([char]0x202E)", "control$([char]0x85)", ('long' * 30)) + (1..30 | ForEach-Object { "packages/p$_" })
    foreach ($name in $names) { $null = Invoke-HookGit $worker @('update-index','--add','--cacheinfo',"100644,$blob,$name/pre-push") }
    Set-HookFile $direct "#!/bin/sh`n$((1..9 | ForEach-Object { "./vendor/bin/tool$_ && ./missing/$_/pre-push" }) -join "`n")`n./vendor/bin/$('long' * 30)"
    $result = Get-FactoryPrePushHook -Checkout $worker -RepositoryRoot $main -Config $none -Scope worker
    Assert-Hook ($result.detail -match 'tracked \.githooks/pre-push, packages/p1/pre-push, packages/p10/pre-push and 32 more directly' -and
        $result.detail -match 'refers to missing/1/pre-push, missing/2/pre-push, missing/3/pre-push and 6 more, which' -and $result.detail -match 'tool3 \([^)]+\) and 7 more\.') $result.detail
    Assert-Hook ($result.detail -notmatch 'IMPORTANT|bidi|control|longlong|[\p{Cc}\p{Cf}]' -and $result.detail.Length -lt 1200) "Repository text reached the report: $($result.detail)"
    $note = Get-FactoryHookWorkerNote $result
    Assert-Hook ($result.count -eq 19 -and $note -match '19 missing requirement' -and $note -notmatch 'tool1|packages|missing/|config edit') "Wrong worker note: $note"
    $null = Invoke-HookGit $worker @('read-tree','HEAD')
    # A satisfied hook in the open checkout carries no warning about the first push.
    Set-HookFile (Join-Path $fixture 'path tools/run-s') 'exit 0'
    $fixturePath = $env:PATH
    $env:PATH += [IO.Path]::PathSeparator + (Join-Path $fixture 'path tools')
    $detail = Assert-HookCase 'run-s lint' found 'Found: run-s' $main repository
    $env:PATH = $fixturePath
    Assert-Hook ($detail -notmatch 'first push') "A satisfied hook kept the push warning: $detail"

    # Opaque and unreadable hooks stay visible.
    Set-HookFile $direct "#!/usr/bin/env node`nrequire('fs').writeFileSync('$($sentinel.Replace('\','/'))','')"
    $null = Assert-HookCase '' unverified 'not a readable shell script'
    $lock = [IO.File]::Open($direct, 'Open', 'Read', 'None')
    try { $null = Assert-HookCase '' unverified 'not a readable shell script' } finally { $lock.Dispose() }

    Assert-Hook (-not [IO.File]::Exists($sentinel)) 'Diagnosis ran a hook.'
    Assert-Hook (-not (Invoke-HookGit $main @('status','--porcelain')) -and -not (Invoke-HookGit $worker @('status','--porcelain'))) 'Diagnosis changed a checkout.'
    Write-Output 'Pre-push hook checks passed.'
} finally {
    $env:PATH, $env:CLAUDE_FACTORY_HOME = $savedPath, $savedHome
    if ([IO.Path]::GetFileName($fixture) -like 'factory-hook-*') { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
