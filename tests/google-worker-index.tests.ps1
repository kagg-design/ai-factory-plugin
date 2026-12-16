#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/google-worker.ps1')

function Assert-WorkerRefusal([scriptblock]$Action, [string]$Expected) {
    try { $null = & $Action }
    catch {
        if ($_.Exception.Message -notmatch $Expected) { throw }
        return
    }
    throw "Expected refusal matching $Expected."
}

# No IDE, database, network, user config or running factory required.
$container = Join-Path ([IO.Path]::GetTempPath()) 'factory-index-container'
$ctx = [pscustomobject]@{
    projectKey='example-1122'; worktreeContainer=$container
    worktreeRoot=Join-Path $container 'example-1122'
    repositoryRoot=Join-Path $container 'repo'
    configPath='test-config'; statePath='test-state'
}
$root = Join-Path $ctx.worktreeRoot 'worker-one'
$roots = @('src','tests')
$cfg = Get-FactoryProjectConfigDefaults
$cfg.allowedProviders = @('google')
$cfg.googleWorker.writeRoots = $roots
if ($cfg.googleWorker.phpStormPort -ne 0 -or (New-GoogleWorkerIndex $ctx $root $roots 0)) { throw 'Index must be opt-in.' }
foreach ($bad in @(-1,1,1023,65536,'64586',1.25,$true)) {
    $cfg.googleWorker.phpStormPort=$bad
    Assert-WorkerRefusal { Assert-GoogleWorkerToolConfig $cfg.googleWorker } 'phpStormPort'
}
$cfg.googleWorker.phpStormPort=64586
Assert-GoogleWorkerToolConfig $cfg.googleWorker
Assert-WorkerRefusal { New-GoogleWorkerIndex $ctx (Join-Path $container 'other/worker-one') $roots 64586 } 'index scope'
Assert-WorkerRefusal { New-GoogleWorkerIndex $ctx $root @('../src') 64586 } 'index directory'

$catalog = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$catalog.UnionWith([string[]]@('src/Example.php','tests/ExampleTest.php'))
$session = @{
    catalog=$catalog; roots=$roots; root=$root; head='0123456'
    index=New-GoogleWorkerIndex $ctx $root $roots 64586
}
& {
    # Exercise JSON and event-stream decoding, session propagation and close.
    $steps = [Collections.Generic.List[string]]::new()
    function Invoke-WebRequest {
        param($Method,$Uri,$Headers,[switch]$NoProxy,$MaximumRedirection,$TimeoutSec,$ContentType,$Body,[switch]$SkipHttpErrorCheck)
        if ($Uri -ne 'http://127.0.0.1:64586/stream' -or -not $NoProxy -or $MaximumRedirection -ne 0) { throw 'Unexpected transport.' }
        if ($Method -eq 'Delete') {
            if ($Headers['Mcp-Session-Id'] -eq 'fixture') { $steps.Add('close') }
            return
        }
        $call = $Body | ConvertFrom-Json
        $steps.Add($call.method)
        if ($call.method -eq 'initialize') {
            return @{
                Headers=@{'Content-Type'='application/json';'Mcp-Session-Id'=@('fixture')}
                Content='{"id":1,"result":{"serverInfo":{"name":"PhpStorm MCP Server"},"protocolVersion":"2025-06-18"}}'
            }
        }
        if ($Headers['Mcp-Session-Id'] -ne 'fixture' -or $Headers['MCP-Protocol-Version'] -ne '2025-06-18') { throw 'Missing session.' }
        if ($call.method -eq 'notifications/initialized') { return @{Headers=@{}} }
        return @{
            Headers=@{'Content-Type'='text/event-stream'}
            Content=[Text.Encoding]::UTF8.GetBytes('data: {"id":2,"result":{"structuredContent":{"items":[{"filePath":"example-1122/worker-one/src/Example.php"}]}}}')
        }
    }
    $response = Invoke-PhpStormWorkerSearch $session.index 'search_symbol' 'Example'
    if ($response.items.Count -ne 1 -or ($steps -join ',') -cne 'initialize,notifications/initialized,tools/call,close') {
        throw 'Unexpected PhpStorm MCP session lifecycle.'
    }
}
$script:responseMode = 'full'
$script:requests = @()
$script:greps = 0
function Invoke-PhpStormWorkerRpc($Client, $Method, $Parameters, $Id) {
    if ($Client.uri -cne 'http://127.0.0.1:64586/stream') { throw 'Wrong endpoint.' }
    switch ($Method) {
        'initialize' { return @{serverInfo=@{name='PhpStorm MCP Server'};protocolVersion='2025-06-18'} }
        'notifications/initialized' { return }
        'tools/call' {
            $script:requests += $Parameters
            if ($Parameters.name -eq 'get_symbol_info') {
                if ($script:responseMode -eq 'noDefinition') { return [pscustomobject]@{isError=$true} }
                if ($script:responseMode -in @('docs','ambiguous')) {
                    return [pscustomobject]@{structuredContent=[pscustomobject]@{documentation='private IDE documentation'}}
                }
                $info = [pscustomobject]@{
                    declarationFile=$script:declaration; declarationLine=13
                    declarationText='private declaration'; documentation='private documentation'
                }
                if ($script:responseMode -eq 'flat') { return [pscustomobject]@{structuredContent=$info} }
                return [pscustomobject]@{structuredContent=[pscustomobject]@{symbolInfo=$info}}
            }
            if ($Parameters.name -eq 'search_symbol') {
                if ($script:responseMode -eq 'partialSymbol') {
                    return [pscustomobject]@{structuredContent=[pscustomobject]@{items=@();partialResultReason='indexing'}}
                }
                if ($script:responseMode -eq 'missing') { return [pscustomobject]@{isError=$true;content='private diagnostic'} }
                if ($script:responseMode -eq 'offline') { throw 'private transport diagnostic' }
                if ($script:responseMode -in @('empty','cold')) {
                    return [pscustomobject]@{structuredContent=[pscustomobject]@{items=@()}}
                }
            }
            if ($script:responseMode -eq 'noText') { return [pscustomobject]@{isError=$true} }
            if ($script:responseMode -eq 'cold') {
                return [pscustomobject]@{structuredContent=[pscustomobject]@{items=@()}}
            }
            $items = @(
                @{filePath='example-1122/worker-two/tests/ExampleTest.php'}
                @{filePath='example-1122/worker-one-more/tests/ExampleTest.php'}
                @{filePath='example-1122/worker-one/../worker-two/tests/ExampleTest.php'}
                @{filePath='example-1122/worker-one/src/Untracked.php'}
                @{filePath='example-1122/worker-one/src/example.php'}
                @{filePath='example-1122/worker-one/config/Private.php'}
            )
            if ($script:responseMode -ne 'foreign') {
                $items += [pscustomobject]@{filePath='example-1122/worker-one/src/Example.php';lineText='private IDE excerpt';startLine=8;startColumn=5}
                $items += @{filePath='example-1122\worker-one\src\Example.php'}
                if ($script:responseMode -eq 'ambiguous') {
                    $items += [pscustomobject]@{filePath='example-1122/worker-one/tests/ExampleTest.php';startLine=2;startColumn=5}
                }
            }
            return [pscustomobject]@{structuredContent=[pscustomobject]@{items=$items;more=$script:responseMode -eq 'partial'}}
        }
        default { throw 'Unexpected operation.' }
    }
}
function Invoke-FactoryNativeProcess($Command,$Arguments,$WorkingDirectory,$TimeoutSeconds,[switch]$KillProcessTreeOnTimeout,$Environment) {
    if ($Command -eq 'git' -and $Arguments -contains 'grep' -and $Arguments -contains '0123456' -and $WorkingDirectory -ceq $root) {
        $script:greps++
        return @{exitCode=0;stdout="0123456:tests/ExampleTest.php" + [char]0}
    }
    if ($Command -eq 'psql' -and $Arguments -contains 'provision' -and $Arguments -contains '5555' -and
        $Arguments -notcontains 'maintenance-value' -and $Environment.PGPASSWORD -ceq 'maintenance-value') {
        return @{exitCode=0;stdout='1'}
    }
    throw 'Unexpected process or arguments.'
}

foreach ($symbol in @($true,$false)) {
    $response = Find-GoogleWorkerPaths $session 'Example' -Symbol:$symbol
    if ($response.locations.Count -ne 1 -or $response.locations[0].line -ne 8 -or
        $response.locations[0].column -ne 5 -or $response.locations[0].path -cne 'src/Example.php') {
        throw 'Missing indexed location.'
    }
    if ($response.count -ne 1 -or $response.paths[0] -cne 'src/Example.php' -or
        ($response | ConvertTo-Json) -match 'private IDE excerpt') { throw 'Search leaked unscoped results.' }
    $call = $script:requests[-1]
    if ($call.arguments.projectPath -cne $container -or
        ($call.arguments.paths -join ',') -cne 'example-1122/worker-one/src/**,example-1122/worker-one/tests/**' -or
        ($symbol -and ($call.name -ne 'search_symbol' -or $call.arguments.include_external -ne $false)) -or
        (-not $symbol -and $call.name -ne 'search_text')) { throw 'Incorrect IDE search scope.' }
}
if ($script:greps -or $session.index.hits -ne 2) { throw 'Unexpected Git fallback.' }
foreach ($mode in @('foreign','partial')) {
    $script:responseMode = $mode
    $response = Find-GoogleWorkerPaths $session 'Example' -Symbol
    if ($response.paths[0] -cne 'tests/ExampleTest.php') { throw 'Missing Git fallback.' }
}
if ($script:greps -ne 2 -or $script:requests.Count -ne 5 -or -not $session.index.available) {
    throw 'Partial results must use Git for this query without disabling subsequent lookups.'
}

$session.index.available=$true
foreach ($invalid in @('other/Source.php','../src/Example.php','src/Untracked.php')) {
    $result = Find-GoogleWorkerDeclaration $session $invalid 8 5
    if (-not $result.error -or $script:requests.Count -ne 5) { throw 'Out-of-scope declaration lookup.' }
}
foreach ($decl in @('other/worker-one/src/Example.php','example-1122/worker-two/src/Example.php','example-1122/worker-one/vendor/Private.php')) {
    $script:declaration=$decl
    $result = Find-GoogleWorkerDeclaration $session 'tests/ExampleTest.php' 8 5
    if (-not $result.error -or ($result|ConvertTo-Json) -match 'private|other/|worker-two') { throw 'Out-of-scope declaration returned.' }
}
$script:declaration='example-1122\worker-one\src\Example.php'
$result = Find-GoogleWorkerDeclaration $session 'tests/ExampleTest.php' 8 5
$request = $script:requests[-1]
if ($result.Count -ne 2 -or $result.path -cne 'src/Example.php' -or $result.line -ne 13 -or
    $request.name -ne 'get_symbol_info' -or $request.arguments.filePath -cne 'example-1122/worker-one/tests/ExampleTest.php' -or
    $request.arguments.line -ne 8 -or $request.arguments.column -ne 5) { throw 'Wrong definition location.' }

$script:responseMode='flat'
$flat = Find-GoogleWorkerDeclaration $session 'tests/ExampleTest.php' 8 5
if ($flat.Count -ne 2 -or $flat.path -cne 'src/Example.php' -or $flat.line -ne 13) {
    throw 'Flat declaration did not pass through the same filter.'
}
foreach ($mode in @('empty','cold','partialSymbol','missing')) {
    $script:responseMode=$mode
    $script:requests=@()
    $session.index=New-GoogleWorkerIndex $ctx $root $roots 64586
    $match=Find-GoogleWorkerPaths $session 'Example' -Symbol
    if (($script:requests.name -join ',') -cne 'search_symbol,search_text') { throw 'Expected both IDE lookups.' }
    foreach ($req in $script:requests) {
        if ($req.arguments.q -cne 'Example' -or $req.arguments.projectPath -cne $container -or
            ($req.arguments.paths -join ',') -cne 'example-1122/worker-one/src/**,example-1122/worker-one/tests/**') {
            throw 'Scope changed on the text fallback.'
        }
    }
    if ($mode -eq 'cold') {
        if ($match.paths[0] -cne 'tests/ExampleTest.php' -or $session.index.fallbacks -ne 1 -or
            -not $session.index.available) { throw 'Cold index did not allow Git or a later IDE search.' }
    } elseif ($match.source -cne 'search_text' -or $match.locations.Count -ne 1 -or
        $match.paths[0] -cne 'src/Example.php' -or $match.count -ne 1 -or ($match | ConvertTo-Json) -match 'private') {
        throw 'Incorrect scoped text fallback.'
    }
    $script:responseMode='full'
    $next=Find-GoogleWorkerPaths $session 'Example' -Symbol
    $expected=if ($mode -eq 'missing') { 'search_text' } else { 'search_symbol' }
    if ($next.source -cne $expected -or $script:requests.Count -ne 3) {
        throw 'A missing symbol tool must be skipped, an empty result may recover.'
    }
}

& {
    $script:responseMode='docs'
    $session.index=New-GoogleWorkerIndex $ctx $root $roots 64586
    $session.sources=[ordered]@{
        'tests/ExampleTest.php'='$a->lookup();'
        'src/Example.php'=("`n"*7)+'    public function lookup(): int'
    }
    $found=Find-GoogleWorkerDeclaration $session 'tests/ExampleTest.php' 1 6
    if (-not $found.candidate -or $found.path -cne 'src/Example.php' -or
        $found.line -ne 8 -or ($found | ConvertTo-Json) -match 'private' -or
        $script:requests[-1].arguments.q -cne 'lookup') { throw 'Missing local declaration candidate.' }
    $script:responseMode='ambiguous'
    $ambiguous=Find-GoogleWorkerDeclaration $session 'tests/ExampleTest.php' 1 6
    if (-not $ambiguous.error) { throw 'Ambiguous name lookup picked a declaration.' }
    $script:responseMode='noDefinition'
    $first=Find-GoogleWorkerDeclaration $session 'tests/ExampleTest.php' 1 6
    $before=$script:requests.Count
    $second=Find-GoogleWorkerDeclaration $session 'tests/ExampleTest.php' 1 6
    if (-not $first.candidate -or -not $second.candidate -or $script:requests.Count -ne $before+1) {
        throw 'Missing definition tool should allow independent symbol lookups.'
    }
    $script:responseMode='docs'
    $session.sources['src/Example.php']=("`n"*7)+'    public function lookupAnother(): int'
    $stale=Find-GoogleWorkerDeclaration $session 'tests/ExampleTest.php' 1 6
    if (-not $stale.error) { throw 'A stale prefix match became a declaration.' }
    $count=$script:requests.Count
    $unknown=Find-GoogleWorkerDeclaration $session 'tests/ExampleTest.php' 1 99
    if (-not $unknown.error -or $script:requests.Count -ne $count) { throw 'Invalid location triggered a name search.' }
}

$script:responseMode='noText'
$session.index=New-GoogleWorkerIndex $ctx $root $roots 64586
$session.full=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$unread=Find-GoogleWorkerPaths $session 'lookup'
if ($unread.locations.Count) { throw 'Reported locations in an unread file.' }
$null=$session.full.Add('tests/ExampleTest.php')
$session.sources['tests/ExampleTest.php']="head`r`n    lookup(LOOKUP());"
$before=$script:requests.Count
$literal=Find-GoogleWorkerPaths $session 'lookup'
if ($literal.source -ne 'git' -or ($literal.locations.column -join ',') -ne '5,12' -or
    $literal.locations[0].line -ne 2 -or $script:requests.Count -ne $before) {
    throw 'Missing text provider must use already read locations without another RPC.'
}
$script:responseMode='full'
$healthy=Find-GoogleWorkerPaths $session 'Example' -Symbol
if ($healthy.source -cne 'search_symbol') { throw 'Unavailable text tool disabled symbol search.' }

$script:responseMode='offline'
$script:requests=@()
$session.index=New-GoogleWorkerIndex $ctx $root $roots 64586
$messages=@(Find-GoogleWorkerPaths $session 'Example' -Symbol 6>&1)
$retry=Find-GoogleWorkerPaths $session 'Example'
if ($script:requests.Count -ne 1 -or $session.index.available -or
    ($messages -join ' ') -match 'private' -or $retry.paths[0] -cne 'tests/ExampleTest.php') {
    throw 'Transport failure leaked diagnostics or retried the same unavailable service.'
}

$cfg.testDatabaseIsolation.enabled = $true
$cfg.testDatabaseIsolation.databasePrefix = 'scratch'
$cfg.testDatabaseIsolation.connectionEnvironmentFile = '.git/test.env'
$cfg.testDatabaseIsolation.maintenanceEnvironmentFile = '../outside.env'
Assert-WorkerRefusal { Get-FactoryTestDatabaseSettings $cfg $ctx.repositoryRoot } 'maintenance environment file'
$cfg.testDatabaseIsolation.maintenanceEnvironmentFile = '.env.local'
Assert-WorkerRefusal { Get-FactoryTestDatabaseSettings $cfg $ctx.repositoryRoot } 'copyIgnoredFiles'
$cfg.copyIgnoredFiles = @('private')
$cfg.testDatabaseIsolation.maintenanceEnvironmentFile = 'private/maintenance.env'
Assert-WorkerRefusal { Get-FactoryTestDatabaseSettings $cfg $ctx.repositoryRoot } 'copyIgnoredFiles'
$cfg.copyIgnoredFiles = @()
$cfg.testDatabaseIsolation.maintenanceEnvironmentFile = '.git/maintenance.env'
$dbSettings = Get-FactoryTestDatabaseSettings $cfg $ctx.repositoryRoot
$assignedName = Get-FactoryTestDatabaseName $dbSettings 'worker' 'local:one'
$taskRecord = [pscustomobject]@{
    id='local:one';attempts=1;status='running';worktree=$root;testDatabase=$assignedName
    backgroundSession=[pscustomobject]@{sessionId='session-one'}
}
$live = $taskRecord.PSObject.Copy()
function Read-FactoryJson($Path) {
    if ($Path -ceq 'test-config') { return $cfg }
    if ($Path -ceq 'test-state') { return [pscustomobject]@{tasks=@($live)} }
    throw 'Unexpected file.'
}
function Read-FactoryEnvironmentFile($Path) {
    if ($Path -ceq $dbSettings.connectionEnvironmentPath) {
        return @{DB_USERNAME='tester';DB_PASSWORD='test-value';DB_DATABASE='control';DB_HOST='127.0.0.1';DB_PORT='5555';EXTRA='private'}
    }
    if ($Path -ceq $dbSettings.maintenanceEnvironmentPath) {
        return @{DB_USERNAME='provision';DB_PASSWORD='maintenance-value';DB_PORT='9999'}
    }
    throw 'Unexpected environment file.'
}
$null = Invoke-FactoryPostgresMaintenance $dbSettings 'SELECT 1'
Assert-WorkerRefusal { Get-GoogleWorkerDatabaseEnvironment $null $null $root } 'checkout mismatch'
$database = Get-GoogleWorkerDatabaseEnvironment $ctx $taskRecord $root
if ($database.Count -ne 6 -or $database.DB_DATABASE -cne $assignedName -or $database.DB_CONNECTION -ne 'pgsql' -or
    $database.DB_USERNAME -ne 'tester' -or $database.DB_PASSWORD -ne 'test-value' -or $database.DB_PORT -ne '5555') {
    throw 'Incorrect test database environment.'
}
Assert-WorkerRefusal { Get-GoogleWorkerDatabaseEnvironment $ctx $taskRecord (Join-Path $ctx.worktreeRoot 'worker-two') } 'checkout mismatch'
$live.attempts++
Assert-WorkerRefusal { Get-GoogleWorkerDatabaseEnvironment $ctx $taskRecord $root } 'stale database'
$live.attempts--
$taskRecord.testDatabase = 'control'
Assert-WorkerRefusal { Get-GoogleWorkerDatabaseEnvironment $ctx $taskRecord $root } 'mismatched isolated'
$taskRecord.testDatabase = ''
Assert-WorkerRefusal { Get-GoogleWorkerDatabaseEnvironment $ctx $taskRecord $root } 'mismatched isolated'
$cfg.testDatabaseIsolation.enabled = $false
if ((Get-GoogleWorkerDatabaseEnvironment $ctx $taskRecord $root).Count) { throw 'Unexpected database environment.' }
Write-Host 'Google worker index scope, Git fallback and database role checks passed.'
