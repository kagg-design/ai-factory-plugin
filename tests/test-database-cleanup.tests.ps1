#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PSScriptRoot 'test-executable.ps1')

function Assert-DatabaseTest([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

$tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
$testRoot = Join-Path $tempBase ('factory-database-cleanup-test-' + [Guid]::NewGuid().ToString('N'))
$previousRegistry = $env:CLAUDE_FACTORY_TEST_PSQL_REGISTRY_FILE
try {
    New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
    $fakePsql = Join-Path $testRoot 'psql-fake.exe'
    Build-FactoryTestExecutable -Path (Join-Path $PSScriptRoot 'FakePsql.cs') -OutputAssembly $fakePsql
    [IO.File]::WriteAllText((Join-Path $testRoot '.env'), "DB_USERNAME=factory_test`nDB_PASSWORD=fixture`n", [Text.UTF8Encoding]::new($false))
    $env:CLAUDE_FACTORY_TEST_PSQL_REGISTRY_FILE = Join-Path $testRoot 'databases.txt'
    $config = [pscustomobject]@{ testDatabaseIsolation = [pscustomobject]@{
        enabled = $true
        databasePrefix = 'factory_test'
        clientCommand = $fakePsql
    } }
    $settings = Get-FactoryTestDatabaseSettings -Config $config -RepositoryRoot $testRoot
    $base = Get-FactoryTestDatabaseName -Settings $settings -Scope worker -TaskId 'alpha'
    $null = Initialize-FactoryTestDatabase -Config $config -RepositoryRoot $testRoot -Scope worker -TaskId 'alpha'
    foreach ($name in @("${base}_test_1", "${base}_test_12", "${base}x_test_1", 'factory_test_worker_beta_test_1', 'factory_test_integrator_test_1', 'factory_test_release')) {
        $null = Invoke-FactoryPostgresMaintenance $settings "CREATE DATABASE $name"
    }
    $result = Remove-FactoryTestDatabase -Config $config -RepositoryRoot $testRoot -Scope worker -TaskId 'alpha' -DatabaseName $base
    Assert-DatabaseTest ($result.removed -and @($result.removedNames).Count -eq 3) 'Worker cleanup did not remove and report exactly the base plus two siblings.'
    foreach ($name in @("${base}_test_1", "${base}_test_12", $base)) {
        Assert-DatabaseTest (@($result.removedNames) -ccontains $name) "Worker cleanup did not report $name."
    }
    foreach ($name in @("${base}x_test_1", 'factory_test_worker_beta_test_1', 'factory_test_integrator_test_1', 'factory_test_release')) {
        $present = Invoke-FactoryPostgresMaintenance $settings "SELECT 1 FROM pg_database WHERE datname = '$name'"
        Assert-DatabaseTest (([string]$present.stdout).Trim() -eq '1') "Worker cleanup touched unrelated database $name."
    }
    $empty = Remove-FactoryTestDatabase -Config $config -RepositoryRoot $testRoot -Scope worker -TaskId 'alpha' -DatabaseName $base
    Assert-DatabaseTest (-not $empty.removed -and @($empty.removedNames).Count -eq 0) 'An empty cleanup did not remain idempotent.'
    $null = Invoke-FactoryPostgresMaintenance $settings "CREATE DATABASE ${base}_test_1"
    $siblingOnly = Remove-FactoryTestDatabase -Config $config -RepositoryRoot $testRoot -Scope worker -TaskId 'alpha' -DatabaseName $base
    Assert-DatabaseTest ($siblingOnly.removed -and @($siblingOnly.removedNames).Count -eq 1) 'Cleanup skipped a sibling whose base was absent.'
    $rejected = $false
    try {
        $null = Remove-FactoryTestDatabase -Config $config -RepositoryRoot $testRoot -Scope worker -TaskId 'alpha' -DatabaseName "${base}.*"
    } catch { $rejected = $_.Exception.Message -like '*unexpected test database*' }
    Assert-DatabaseTest $rejected 'Cleanup accepted a regex-bearing database name.'

    $longId = 'local:20261106:very-long-task-identifier-that-would-exceed-postgresql-identifier-limit'
    $current = Get-FactoryTestDatabaseName -Settings $settings -Scope worker -TaskId $longId
    $legacy = Get-FactoryTestDatabaseName -Settings $settings -Scope worker -TaskId $longId -LegacyWorkerLength
    Assert-DatabaseTest ($current.Length -le 53 -and ($current + '_test_9999').Length -le 63 -and $legacy.Length -eq 63) 'Long worker names exceed PostgreSQL limits or do not exercise the legacy case.'
    $null = Initialize-FactoryTestDatabase -Config $config -RepositoryRoot $testRoot -Scope worker -TaskId $longId -DatabaseName $legacy
    $legacyTask = [pscustomobject]@{ id = $longId; testDatabase = $legacy }
    $workerContext = [pscustomobject]@{ repositoryRoot = $testRoot; pluginRoot = $PluginRoot; runtimeHome = $testRoot }
    $workerEnvironment = New-FactoryWorkerEnvironment -Context $workerContext -Task $legacyTask -Worktree $testRoot -PromptPath (Join-Path $testRoot 'prompt.txt') -DatabaseSettings $settings -DatabaseName $legacy
    Assert-DatabaseTest ($workerEnvironment.DB_DATABASE -ceq $legacy) 'A worker relaunch lost its assigned legacy database.'
    $previousDatabase = $env:DB_DATABASE
    try {
        Remove-Item Env:\DB_DATABASE -ErrorAction SilentlyContinue
        Assert-FactoryWorkerEnvironment -Task $legacyTask -DatabaseSettings $settings
        $legacyTask.testDatabase = 'wrong_database'
        $refused = $false
        try { Assert-FactoryWorkerEnvironment -Task $legacyTask -DatabaseSettings $settings }
        catch { $refused = $_.Exception.Message -like '*ledger task.testDatabase*' }
        Assert-DatabaseTest $refused 'Worker guard accepted an unrelated recorded database.'
    } finally {
        $env:DB_DATABASE = $previousDatabase
    }
    $legacyRemoval = Remove-FactoryTestDatabase -Config $config -RepositoryRoot $testRoot -Scope worker -TaskId $longId -DatabaseName $legacy
    Assert-DatabaseTest ($legacyRemoval.removed -and @($legacyRemoval.removedNames) -ccontains $legacy) 'Cleanup could not remove a previously assigned 63-character worker database.'
    foreach ($name in @("${base}x_test_1", 'factory_test_worker_beta_test_1')) {
        $null = Invoke-FactoryPostgresMaintenance $settings "DROP DATABASE $name WITH (FORCE)"
    }
    $activeBase = Get-FactoryTestDatabaseName -Settings $settings -Scope worker -TaskId 'held-task'
    $orphanBase = Get-FactoryTestDatabaseName -Settings $settings -Scope worker -TaskId 'old-task'
    foreach ($name in @($activeBase, "${activeBase}_test_1", $orphanBase, "${orphanBase}_test_12")) {
        $null = Invoke-FactoryPostgresMaintenance $settings "CREATE DATABASE $name"
    }
    $orphans = @(Get-FactoryOrphanedWorkerTestDatabases -Settings $settings -Tasks @([pscustomobject]@{ id = 'held-task'; status = 'held' }))
    Assert-DatabaseTest ($orphans.Count -eq 2 -and $orphans[0] -ceq $orphanBase -and $orphans[1] -ceq "${orphanBase}_test_12") 'Doctor orphan detection included an active task or missed an old base or sibling.'
    Write-Output 'Worker parallel database cleanup checks passed.'
} finally {
    $env:CLAUDE_FACTORY_TEST_PSQL_REGISTRY_FILE = $previousRegistry
    $resolved = [IO.Path]::GetFullPath($testRoot)
    if ($resolved.StartsWith($tempBase + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $resolved) -like 'factory-database-cleanup-test-*' -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
