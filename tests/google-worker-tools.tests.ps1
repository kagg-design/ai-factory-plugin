#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/google-worker.ps1')

function Assert-ToolsRefused([scriptblock]$Action, [string]$Expected) {
    try { $null = & $Action }
    catch {
        if ($_.Exception.Message -notmatch $Expected) { throw }
        return
    }
    throw "Expected Google worker refusal matching $Expected."
}

$config = Get-FactoryProjectConfigDefaults
$config.googleCloud.projectId = 'factory-synthetic-only'
$config.workerModel = 'gemini-4-neon'
$config.allowedProviders = @('google')
$worker = $config.googleWorker
$worker.writeRoots = @('src','tests')
$worker.readRoots = @('contracts')
$worker.phpUnit.runner = 'vendor/bin/phpunit'
$settings = Get-FactoryGoogleWorkerSettings $config
foreach ($bad in @('.','../src','C:/src','src/.git','src/vendor','src/aux','src/*','src/','src/../tests','node_modules')) {
    $worker.readRoots = @($bad)
    Assert-ToolsRefused { Get-FactoryGoogleWorkerSettings $config } 'readRoots'
}
$worker.readRoots = @('contracts')
$worker.phpUnit.runner = 'cmd /c echo bogus'
Assert-ToolsRefused { Get-FactoryGoogleWorkerSettings $config } 'phpUnit'
$worker.phpUnit.runner = 'vendor/bin/phpunit'
$worker.phpUnit.target = '--filter'
Assert-ToolsRefused { Get-FactoryGoogleWorkerSettings $config } 'phpUnit'
$worker.phpUnit.target = 'tests'
foreach ($key in @('maxTurns','maxProposals','maxHistoryBytes','timeoutSeconds')) {
    $section = if ($key -eq 'timeoutSeconds') { $worker.phpUnit } else { $worker }
    $saved = $section.$key
    foreach ($bad in @(-1,0,2.25,'24',$null,$true,2000001)) {
        $section.$key=$bad
        Assert-ToolsRefused { Get-FactoryGoogleWorkerSettings $config } $key
    }
    $section.$key=$saved
}
$worker.maxTurns = 32
$worker.maxProposals = 5
$worker.phpUnit.timeoutSeconds = 600
$null = Get-FactoryGoogleWorkerSettings $config

& {
    $probe = $config | ConvertTo-Json -Depth 40 | ConvertFrom-Json
    $probe.googleWorker.laravel.enabled=$true
    Assert-ToolsRefused { Get-FactoryGoogleWorkerSettings $probe } 'testDatabaseIsolation'
    $probe.testDatabaseIsolation.enabled=$true
    Assert-ToolsRefused { Get-FactoryGoogleWorkerSettings $probe } 'copyIgnoredFiles'
    $probe.copyIgnoredFiles=@('vendor')
    $probe.googleWorker.phpUnit.runner='vendor/bin/pest'
    $null=Get-FactoryGoogleWorkerSettings $probe
    foreach ($bad in @('migrate','migrate:fresh','tinker','db:wipe','route:list --env=production','route:list; exit','foo')) {
        $probe.googleWorker.laravel.artisanChecks=@($bad)
        Assert-ToolsRefused { Get-FactoryGoogleWorkerSettings $probe } 'artisanChecks'
    }
    $probe.googleWorker.laravel.artisanChecks=@('route:list','route:list')
    Assert-ToolsRefused { Get-FactoryGoogleWorkerSettings $probe } 'artisanChecks'
    $probe.googleWorker.laravel.artisanChecks=@('route:list','migrate:status')
    $probe.googleWorker.laravel.phpStanLevel=11
    Assert-ToolsRefused { Get-FactoryGoogleWorkerSettings $probe } 'phpStanLevel'
    $probe.googleWorker.laravel.phpStanLevel=1
    $null=Get-FactoryGoogleWorkerSettings $probe
    $probe.googleWorker.laravel.enabled='false'
    Assert-ToolsRefused { Get-FactoryGoogleWorkerSettings $probe } 'enabled must be boolean'
    $probe.googleWorker.PSObject.Properties.Remove('laravel')
    $null=Get-FactoryGoogleWorkerSettings $probe
    $success='{"tool":"pest","result":"passed","tests":2,"passed":2,"assertions":5}'
    $prefix='OK (1 test, 1 assertion)' + [Environment]::NewLine
    if ((Get-GoogleWorkerTestSummary ($prefix+$success) 'pest') -ne '2 tests, 5 assertions.') { throw 'Incorrect Pest summary.' }
    foreach ($bad in @($success.Replace('passed":2','passed":1'),$success.Replace('pest','phpunit'),
        $success.Replace('passed','failed'),$success.Replace(':2',':0'),$success.Replace(':2',':"2"'),'{','extra output')) {
        if (Get-GoogleWorkerTestSummary ($prefix+$bad) 'pest') { throw 'Accepted an incomplete or misleading test summary.' }
    }
}

& {
    $script:turns = 0
    function Start-Sleep { param($Seconds) }
    function Invoke-FactoryGoogleModel {
        param($Settings, $Instruction, $Contents, [switch]$JsonResponse)
        $script:turns++
        if ($script:turns -eq 1) { throw 'Google Cloud returned no complete response (NO_COMPLETE_RESPONSE).' }
        if ($script:turns -eq 2) { return [pscustomobject]@{parts=@([pscustomobject]@{text='{"action":"list"}'})} }
        throw 'Google Cloud returned no complete response (SAFETY).'
    }
    if ((Invoke-GoogleWorkerTurn $settings 'fixture' @() {}).payload.action -ne 'list' -or $script:turns -ne 2) { throw 'Incomplete response was not retried.' }
    Assert-ToolsRefused { Invoke-GoogleWorkerTurn $settings 'fixture' @() {} } 'SAFETY'
    if ($script:turns -ne 3) { throw 'A policy refusal was retried.' }
}

& {
    foreach ($invalid in @('', '{', 'null', '[]', '[{"action":"list"}]', '{}', '{"action":["list"]}',
        '{"action":"other"}', '{"action":"read"}', '{"action":"definition","path":"src/A.php","line":2}',
        '{"action":"usages"}', '{"action":"plan"}', '{"action":"submit","summary":"incomplete"}',
        '{"action":"submit","summary":"no change","files":[]}',
        '{"action":"submit","summary":"missing body","files":[{"path":"src/A.php"}]}',
        '{"action":"submit","summary":"ambiguous","files":[{"path":"src/A.php","edits":[],"content":"hi"}]}')) {
        if (ConvertFrom-GoogleWorkerAction $invalid) { throw 'Malformed action reached the dispatcher.' }
    }
    $script:responses = 0
    function Invoke-FactoryGoogleModel {
        param($Settings, $Instruction, $Contents, [switch]$JsonResponse, $ResponseSchema)
        $script:responses++
        if ($script:responses -gt 1 -and $null -eq $ResponseSchema) { throw 'Expected schema on recovery.' }
        if ($Instruction -match 'SECRET_MARKER' -or ($Contents | ConvertTo-Json -Depth 20) -match 'SECRET_MARKER') {
            throw 'Rejected text was replayed.'
        }
        $text = switch ($script:responses) {
            1 { '{"action":"SECRET_MARKER"}' }
            2 { '{"action":"read","path":"src/A.php"}' }
            default { 'invalid SECRET_MARKER' }
        }
        return [pscustomobject]@{parts=@([pscustomobject]@{text=$text})}
    }
    $history = @(@{role='user';parts=@(@{text='test'})})
    $reply = Invoke-GoogleWorkerTurn $settings 'fixture' $history {}
    if ($reply.payload.path -cne 'src/A.php' -or $script:responses -ne 2) { throw 'Failed to recover the same turn.' }
    Assert-ToolsRefused { Invoke-GoogleWorkerTurn $settings 'fixture' $history {} -StructuredActions } 'invalid JSON action'
    if ($script:responses -ne 5) { throw 'Invalid actions bypassed the request limit.' }
}

& {
    $script:lookups = 0
    function Invoke-FactoryGoogleModel {
        param($Settings, $Instruction, $Contents, [switch]$JsonResponse, $ResponseSchema)
        $script:lookups++
        if ($script:lookups -eq 1) {
            $value='{"action":"definition","query":"SECRET_MARKER"}'
        } else {
            if (($ResponseSchema.required -join ',') -ne 'action,path,line,column' -or
                ($ResponseSchema.properties.action.enum -join ',') -ne 'definition' -or
                $Instruction -match 'SECRET_MARKER') { throw 'Wrong repair for incomplete definition.' }
            $value='{"action":"definition","path":"src/A.php","line":2,"column":3}'
        }
        return [pscustomobject]@{parts=@([pscustomobject]@{text=$value})}
    }
    $history = @(@{role='user';parts=@(@{text='lookup'})})
    $outcome=Invoke-GoogleWorkerTurn $settings 'fixture' $history {} -StructuredActions -Planning
    if ($outcome.payload.column -ne 3 -or $script:lookups -ne 2) { throw 'Definition recovery failed.' }
}

& {
    $script:submissions = 0
    function Invoke-FactoryGoogleModel {
        param($Settings, $Instruction, $Contents, [switch]$JsonResponse, $ResponseSchema)
        $script:submissions++
        if ($script:submissions -eq 1) {
            if ($ResponseSchema.required -contains 'files') { throw 'Read-only operations must remain available.' }
            $text = '{"action":"submit","summary":"SECRET_MARKER"}'
        } else {
            if (($ResponseSchema.required -join ',') -cne 'action,summary,files' -or
                ($ResponseSchema.properties.action.enum -join ',') -cne 'submit' -or
                $Instruction -match 'SECRET_MARKER' -or ($Contents | ConvertTo-Json -Depth 20) -match 'SECRET_MARKER') {
                throw 'Expected a fresh submission request with required files.'
            }
            $text = '{"action":"submit","summary":"done","files":[{"path":"src/A.php","content":"<?php"}]}'
        }
        return [pscustomobject]@{parts=@([pscustomobject]@{text=$text})}
    }
    $reply = Invoke-GoogleWorkerTurn $settings 'fixture' @() {} -StructuredActions
    if ($reply.payload.files.Count -ne 1 -or $script:submissions -ne 2) { throw 'Missing file recovery failed.' }
    $script:planTurns = 0
    function Invoke-FactoryGoogleModel {
        param($Settings, $Instruction, $Contents, [switch]$JsonResponse, $ResponseSchema)
        if ($ResponseSchema.required -contains 'files') { throw 'A planning retry requested a write.' }
        $script:planTurns++
        $text = if ($script:planTurns -eq 1) { '{"action":"submit"}' } else { '{"action":"plan","summary":"inspect"}' }
        return [pscustomobject]@{parts=@([pscustomobject]@{text=$text})}
    }
    $reply = Invoke-GoogleWorkerTurn $settings 'fixture' @() {} -StructuredActions -Planning
    if ($reply.payload.action -ne 'plan' -or $script:planTurns -ne 2) { throw 'Plan recovery failed.' }
}

& {
    # Exercise the serialized REST body, including a retry after an invalid tool call.
    $requests = [Collections.Generic.List[object]]::new()
    $script:guardCalls = 0
    function Start-Sleep { param($Seconds) }
    function Get-FactoryGoogleAccessToken { param($AuthMode) return 'synthetic-only' }
    function Invoke-RestMethod {
        param($Uri,$Method,$Headers,$ContentType,$Body,$TimeoutSec)
        if ($Uri -cne $settings.uri) { throw 'Worker changed model on retry.' }
        $requests.Add(($Body | ConvertFrom-Json -DateKind String -Depth 40))
        $reason = switch ($requests.Count) {
            1 { 'MALFORMED_FUNCTION_CALL' }
            2 { 'UNEXPECTED_TOOL_CALL' }
            default { 'STOP' }
        }
        return [pscustomobject]@{
            candidates=@([pscustomobject]@{
                finishReason=$reason
                content=[pscustomobject]@{parts=@([pscustomobject]@{text='{"action":"list"}'})}
            })
        }
    }
    $history = @(@{role='user';parts=@(@{text='fixture'})})
    $guard = { $script:guardCalls++ }
    $result = Invoke-GoogleWorkerTurn $settings 'fixture instruction' $history $guard
    if ($result.text -cne '{"action":"list"}' -or $requests.Count -ne 3 -or $script:guardCalls -ne 4) {
        throw 'Retry skipped validation or exceeded the retry limit.'
    }
    $null = Invoke-GoogleWorkerTurn $settings 'fixture instruction' $history $guard
    foreach ($index in @(0,3)) {
        if ($requests[$index].generationConfig.PSObject.Properties['responseSchema'] -or
            $requests[$index].systemInstruction.parts[0].text -cne 'fixture instruction') {
            throw 'Recovery modified an unrelated turn.'
        }
    }
    foreach ($request in $requests) {
        if ($request.PSObject.Properties['tools'] -or $request.contents.Count -ne 1 -or
            $request.contents[0].parts[0].text -cne 'fixture' -or
            $request.generationConfig.responseMimeType -cne 'application/json') {
            throw 'Retry changed history or enabled native function calls.'
        }
    }
    foreach ($index in @(1,2)) {
        $schema = $requests[$index].generationConfig.responseSchema
        $names = $schema.properties.action.enum
        if (($schema.required -join ',') -cne 'action' -or
            ($names -join ',') -cne 'list,search,symbol,usages,definition,read,plan,blocked,submit' -or
            ($schema.properties.files.items.properties.edits.items.required -join ',') -cne 'old,new' -or
            $schema.properties.test.type -cne 'STRING' -or
            [regex]::Matches($requests[$index].systemInstruction.parts[0].text,'No function calls').Count -ne 1) {
            throw 'Expected a bounded JSON action on recovery.'
        }
    }
    Assert-ToolsRefused {
        Invoke-FactoryGoogleModel -Settings $settings -Contents $history -Instruction 'fixture' -JsonResponse -Tools @(@{}) -ResponseSchema @{}
    } 'without function declarations'
}

$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\','/')
$testRoot = Join-Path $temp ('factory-google-php-' + [Guid]::NewGuid().ToString('N'))
$repo = Join-Path $testRoot 'fixture with spaces'
$priorHome = $env:CLAUDE_FACTORY_HOME
$heartbeatProcesses = [Collections.Generic.List[object]]::new()
try {
    $env:CLAUDE_FACTORY_HOME = Join-Path $testRoot 'isolated'
    foreach ($directory in @('src','src/vendor','src/.hidden','contracts','tests','src2')) {
        $null = New-Item -ItemType Directory -Path (Join-Path $repo $directory) -Force
    }
    & git init -q -b develop $repo
    & git -C $repo config core.autocrlf false
    & git -C $repo config core.hooksPath .git/nohooks
    $source = Join-Path $repo 'src/Example.php'
    $original = "<?php" + [Environment]::NewLine + 'function fixtureValue() { return 1; }' + [Environment]::NewLine
    [IO.File]::WriteAllText($source,$original)
    foreach ($path in @('src/vendor/Private.php','src/.hidden/Hidden.php','src2/Private.php','src/credentials.php','src/more.txt')) {
        [IO.File]::WriteAllText((Join-Path $repo $path),'fixtureValue SECRET_MARKER')
    }
    [IO.File]::WriteAllText((Join-Path $repo 'contracts/Api.php'),'<?php // fixtureValue contract')
    [IO.File]::WriteAllText((Join-Path $repo 'tests/ExampleTest.php'),('<?php' + [Environment]::NewLine + ('// number' + [Environment]::NewLine) * 212))
    & git -C $repo add -f src src2 contracts tests
    & git -C $repo -c user.name=Tester -c user.email=test@example.invalid -c commit.gpgsign=false commit -qm 'Synthetic sources'
    if ($LASTEXITCODE) { throw 'Fixture setup failed.' }
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize | ConvertFrom-Json -DateKind String
    & {
        foreach ($path in @('storage/framework/cache','bootstrap/cache','vendor')) {
            $null=New-Item -ItemType Directory -Path (Join-Path $repo $path) -Force
        }
        foreach ($path in @('artisan','vendor/autoload.php')) { [IO.File]::WriteAllText((Join-Path $repo $path),'fixture') }
        $db=@{DB_HOST='localhost';DB_PORT='5400';DB_DATABASE='fixture_worker_test';DB_USERNAME='tester';DB_CONNECTION='pgsql'}
        $clean=@{}
        Initialize-GoogleWorkerLaravel $repo $clean $db
        $extra = $db.Clone()
        $extra['DB_URL']='untrusted'
        Assert-ToolsRefused { Initialize-GoogleWorkerLaravel $repo $clean $extra } 'assigned PostgreSQL'
        if ($clean.APP_ENV -ne 'testing' -or $clean.APP_KEY -notmatch '^base64:' -or $clean.CACHE_STORE -ne 'array' -or
            $clean.MAIL_MAILER -ne 'array' -or $clean.ContainsKey('DB_DATABASE')) { throw 'Unsafe Laravel settings.' }
        foreach ($path in @('.env','.env.testing','bootstrap/cache/config.php')) {
            $file=Join-Path $repo $path
            [IO.File]::WriteAllText($file,'fixture')
            Assert-ToolsRefused { Initialize-GoogleWorkerLaravel $repo $clean $db } 'environment file or config cache'
            [IO.File]::Delete($file)
        }
        foreach ($path in @('artisan','vendor/autoload.php')) { [IO.File]::Delete((Join-Path $repo $path)) }
    }
    $testConfig = Read-FactoryJson $context.configPath
    $testConfig.testLease.heartbeatSeconds = 1
    Write-FactoryJsonAtomic $context.configPath $testConfig
    & {
        $runnerDirectory = Join-Path $repo 'vendor/bin'
        $null = New-Item -ItemType Directory -Path $runnerDirectory -Force
        $runnerFile = Join-Path $runnerDirectory 'phpunit'
        [IO.File]::WriteAllText($runnerFile,'fixture')
        function Resolve-GoogleWorkerPhp { return 'fake-php.exe' }
        function Get-GoogleWorkerDatabaseEnvironment {
            return @{DB_DATABASE='assigned_fixture';DB_PASSWORD='test_password'}
        }
        function Invoke-FactoryNativeProcess {
            param($Command,$Arguments,$WorkingDirectory,$Environment,$TimeoutSeconds,[switch]$KillProcessTreeOnTimeout)
            if ($Command -ne 'fake-php.exe' -or $WorkingDirectory -ne $repo) { throw 'Unexpected PHP invocation.' }
            if ($Arguments -contains '-l') {
                if ($Environment['DB_DATABASE'] -or $Environment['DB_PASSWORD']) { throw 'Linter received database credentials.' }
                return @{exitCode=0;output='OK'}
            }
            if ($Environment['DB_DATABASE'] -ne 'assigned_fixture' -or $Environment['DB_PASSWORD'] -ne 'test_password' -or
                ($Arguments -join ' ') -match 'test_password|assigned_fixture') { throw 'Unexpected PHPUnit environment.' }
            if ($Arguments[-1] -ne 'tests' -or $Arguments -notcontains $runnerFile) { throw 'Unexpected PHPUnit command.' }
            return @{exitCode=1;output=("1) ExampleTest::testValue" + [Environment]::NewLine + "SECRET_MARKER $source" + ':12')}
        }
        $failed = Invoke-GoogleWorkerPhpUnit $repo $worker @('src/Example.php')
        if ($failed.ok -or $failed.feedback -notmatch 'ExampleTest::testValue' -or
            $failed.feedback -notmatch 'src/Example.php line 12' -or $failed.feedback -match 'SECRET_MARKER|fixture with spaces') {
            throw 'Unexpected PHPUnit failure disclosure.'
        }
        $targets = [Collections.Generic.List[string]]::new()
        function Invoke-FactoryNativeProcess {
            param($Command,$Arguments,$WorkingDirectory,$Environment,$TimeoutSeconds,[switch]$KillProcessTreeOnTimeout)
            if ($TimeoutSeconds -ne 600 -or -not $KillProcessTreeOnTimeout) { throw 'Wrong test deadline.' }
            $targets.Add($Arguments[-1])
            if ($Arguments[-1] -eq 'tests') { return @{exitCode=1;output='full suite failed'} }
            return @{exitCode=0;stdout='OK (1 test, 1 assertion)'}
        }
        $fullFailed = Invoke-GoogleWorkerPhpUnit $repo $worker @() $null $null 'tests/ExampleTest.php'
        if ($fullFailed.ok -or ($targets -join ',') -cne 'tests/ExampleTest.php,tests') {
            throw 'Focused pass bypassed the full target.'
        }
        Remove-Item -LiteralPath $runnerFile
    }
    & {
        $profile = [pscustomobject]@{pint=$true;phpStanLevel=0;artisanChecks=@('route:list','migrate:status')}
        $common = @{WorkingDirectory=$repo;Command='php.exe';Environment=@{DB_PASSWORD='test_password';APP_KEY='temporary'}}
        foreach ($tool in @('phpstan','pint')) { [IO.File]::WriteAllText((Join-Path $repo "vendor/bin/$tool"),'fixture') }
        $actions=[Collections.Generic.List[string]]::new()
        function Invoke-FactoryNativeProcess($Command,$WorkingDirectory,$Environment,$Arguments) {
            if ($Arguments -contains 'artisan') {
                if ($Environment.DB_PASSWORD -ne 'test_password') { throw 'Missing test credentials.' }
                $actions.Add($Arguments[3])
            } else {
                if ($Environment.DB_PASSWORD -or $Environment.APP_KEY -or $Arguments[-1] -ne 'src/Example.php') {
                    throw 'Unexpected analysis scope or credentials.'
                }
                $actions.Add([IO.Path]::GetFileName($Arguments[2]))
            }
            return @{exitCode=0}
        }
        $outcome=Invoke-GoogleWorkerLaravelChecks $profile $common @('-d','open_basedir=test') @('src/Example.php')
        if (-not $outcome.ok -or $outcome.tests.Count -ne 4 -or ($actions -join ',') -cne 'pint,phpstan,route:list,migrate:status') {
            throw 'Unexpected Laravel checks.'
        }
        $report=@{error_details=@{$source=@(@{line=19;identifier='variable.undefined';message='SECRET_MARKER'})};instructions='SECRET_MARKER'}
        $feedback=Get-GoogleWorkerRuleFeedback 'phpstan' ($report|ConvertTo-Json -Compress -Depth 6) $repo @('src/Example.php')
        if ($feedback -notmatch 'variable.undefined' -or $feedback -match 'SECRET_MARKER') { throw 'Unexpected analyzer feedback.' }
        $report='{"files":[{"path":"src/Example.php","fixers":["class_definition"]},{"path":"other/Private.php","fixers":["secret"]}]}'
        $feedback=Get-GoogleWorkerRuleFeedback 'pint' $report $repo @('src/Example.php')
        if ($feedback -notmatch 'class_definition' -or $feedback -match 'Private|secret') { throw 'Unexpected formatter feedback.' }
        foreach ($tool in @('phpstan','pint')) { [IO.File]::Delete((Join-Path $repo "vendor/bin/$tool")) }
    }
    $head = Invoke-GoogleWorkerGit $repo @('rev-parse','HEAD')
    $roots = @($worker.readRoots) + @($worker.writeRoots)
    $scope = @{
        sources=[ordered]@{};pages=@{};full=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        catalog=Get-GoogleWorkerCatalog $repo $head $roots;root=$repo;roots=$roots;head=$head
        explicit=@();writeRoots=$worker.writeRoots
    }
    if ($scope.catalog.Count -ne 3 -or (Find-GoogleWorkerPaths $scope 'fixtureValue').count -ne 2 -or
        (Find-GoogleWorkerPaths $scope 'SECRET_MARKER').count -ne 0 -or
        (Find-GoogleWorkerPaths $scope '--help').count -ne 0) { throw 'Unexpected search results.' }
    if ((Read-GoogleWorkerPage $scope 'tests/ExampleTest.php').lastLine -ne 200 -or
        (Read-GoogleWorkerPage $scope 'tests/ExampleTest.php' 201).line -ne 201) { throw 'Incorrect pagination.' }
    Assert-ToolsRefused { Read-GoogleWorkerPage $scope 'src2/Private.php' } 'outside'
    Assert-ToolsRefused { Read-GoogleWorkerPage $scope 'src/../contracts/Api.php' } 'outside'
    $proposed = [pscustomobject]@{files=@([pscustomobject]@{path='tests/NewTest.php'})}
    foreach ($good in @('tests/NewTest.php','tests/ExampleTest.php')) {
        if ((Resolve-GoogleWorkerFocusedTest $scope $proposed 'tests' $good) -cne $good) { throw 'Wrong test.' }
    }
    foreach ($bad in @('tests/UnknownTest.php','tests/../XTest.php','testsX/FakeTest.php','tests/-XTest.php','--help','src/Example.php')) {
        Assert-ToolsRefused { Resolve-GoogleWorkerFocusedTest $scope $proposed 'tests' $bad } 'invalid focused test'
    }
    foreach ($path in @('src/Example.php','contracts/Api.php','tests/ExampleTest.php','src2/New.php','src/vendor/New.php','src/New.php.txt','../src/x.php')) {
        $bad = [pscustomobject]@{summary='no';files=@([pscustomobject]@{path=$path;content='bogus'})}
        Assert-ToolsRefused { ConvertTo-GoogleWorkerChanges $scope $bad } 'read a tracked|write scope|partially read'
    }
    $task = [pscustomobject]@{id='google-php-test';worktree=$repo;title='fixture';brief='change';acceptanceCriteria=@();sourceNotes=@()}
    $guard = { if ((Invoke-GoogleWorkerGit $repo @('status','--porcelain'))) { throw 'Failed proposal left a dirty worktree.' } }
    $script:checks = 0
    $expectedEdit = $original.Replace('return 1','return 2')
    $worker.laravel.enabled = $true
    $worker.laravel.pint = $true
    $worker.laravel.phpStanLevel = 1
    $worker.laravel.artisanChecks = @('route:list')
    $worker.laravel | Add-Member -NotePropertyName extraSetting -NotePropertyValue 'SECRET_MARKER'
    $worker.phpUnit.runner = 'vendor/bin/pest'
    function Invoke-GoogleWorkerPhpUnit {
        param($Root, $Worker, $Paths)
        $holder = (Read-FactoryJson $context.testLeasePath).holder
        if ($holder.taskId -ne $task.id -or $holder.phase -ne 'verify') { throw 'PHP verification ran without a task lease.' }
        $heartbeatProcesses.Add((Get-Process -Id $holder.heartbeatPid))
        $script:checks++
        if ($script:checks -eq 1) {
            if (-not (Test-Path -LiteralPath (Join-Path $Root 'src/New.php'))) { throw 'New source was not tested.' }
            return @{ok=$false;feedback='PHPUnit failed: ExampleTest::testValue'}
        }
        if ([IO.File]::ReadAllText($source) -cne $expectedEdit) { throw 'Literal edit or line ending mismatch.' }
        return @{ok=$true}
    }
    function Invoke-FactoryGoogleModel {
        param($Settings, $Instruction, $Contents, [switch]$JsonResponse, $ResponseSchema)
        if (-not $JsonResponse -or $ResponseSchema.properties.action.enum -cnotcontains 'submit') {
            throw 'Missing Laravel action schema.'
        }
        if (($Contents | ConvertTo-Json -Depth 20) -match 'SECRET_MARKER') { throw 'Out-of-scope data in worker payload.' }
        $reply = switch ($Contents.Count) {
            1 {
                $inputData = $Contents[0].parts[0].text | ConvertFrom-Json
                if ($inputData.maxTurns -ne 32 -or $inputData.testTarget -ne 'tests') { throw 'Missing tool limits.' }
                if ($inputData.laravel.runner -cne 'pest' -or -not $inputData.laravel.pint -or
                    $inputData.laravel.phpStanLevel -ne 1 -or $inputData.laravel.artisanChecks[0] -cne 'route:list') {
                    throw 'Missing Laravel verification settings.'
                }
                '{"action":"search","query":"fixtureValue"}'
            }
            3 { '{"action":"read","path":"src2/Private.php"}' }
            5 {
                if ($Contents[-1].parts[0].text -notmatch 'Path unavailable') { throw 'Missing read denial.' }
                '{"action":"submit","summary":"trial","files":[{"path":"src/New.php","content":"<?php"},{"path":"src/Example.php","edits":[{"old":"return 1","new":"return 3"}]}]}'
            }
            7 {
                if (($Contents[-1].parts[0].text | ConvertFrom-Json).remainingProposals -ne 4 -or
                    $Contents[-1].parts[0].text -notmatch 'ExampleTest::testValue' -or [IO.File]::ReadAllText($source) -cne $original) {
                    throw 'Missing failure feedback or incomplete restoration.'
                }
                '{"action":"submit","summary":"corrected","files":[{"path":"src/Example.php","edits":[{"old":"return 1","new":"return 2"}]}]}'
            }
            default { throw 'Unexpected worker turn.' }
        }
        return [pscustomobject]@{parts=@([pscustomobject]@{text=$reply})}
    }
    $proposal = Invoke-GoogleWorkerTools $context $task $settings $worker ([ordered]@{}) $head '' '' $false $guard
    if ($proposal.summary -ne 'corrected' -or $script:checks -ne 2 -or (Test-Path -LiteralPath (Join-Path $repo 'src/New.php'))) { throw 'Repair loop failed.' }
    $leaseState = Read-FactoryJson $context.testLeasePath
    if ($leaseState.holder) { throw 'Trial retained the test lease.' }
    [IO.File]::WriteAllText($source,$original)
    Assert-ToolsRefused { Invoke-GoogleWorkerTools $context $task $settings $worker ([ordered]@{}) $head '' '' $true $guard } 'read-only plan'
    & $guard
} finally {
    $env:CLAUDE_FACTORY_HOME = $priorHome
    foreach ($heartbeat in $heartbeatProcesses) { $null = $heartbeat.WaitForExit(8000) }
    $resolved = [IO.Path]::GetFullPath($testRoot)
    if ([IO.Path]::GetDirectoryName($resolved) -eq $temp -and
        [IO.Path]::GetFileName($resolved) -cmatch '^factory-google-php-[a-f0-9]{32}$' -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
Write-Output 'Google PHP scope, search, paged reads, pre-commit verification, repair and read-only planning passed.'
