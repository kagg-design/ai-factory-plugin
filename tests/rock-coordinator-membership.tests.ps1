#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$PluginRoot)
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/rock-common.ps1')
function Assert-Membership { param([bool]$Value, [string]$Message) if (-not $Value) { throw $Message } }
$fixture = Join-Path ([IO.Path]::GetTempPath()) "factory-rock-membership-$([Guid]::NewGuid().ToString('N'))"
$previousHome = $env:CLAUDE_FACTORY_HOME
try {
    $env:CLAUDE_FACTORY_HOME = Join-Path $fixture 'runtime'
    $repo = Join-Path $fixture 'repo'
    $null = New-Item -ItemType Directory -Path $repo -Force
    & git -C $repo init --quiet
    if ($LASTEXITCODE) { throw 'Could not initialize disposable repository.' }
    $context = & (Join-Path $PluginRoot 'scripts/project-context.ps1') -Repository $repo -Initialize | ConvertFrom-Json -DateKind String
    $reviewed = Join-Path $fixture 'reviewed.json'
    $goals = @(
        @{name='alpha';epicGid='100';epicUrl='https://app.asana.com/0/0/100';repoPath=$repo;extraDirs=@();ownedTasks=@(@{taskId='501';repository=$repo});watchedTasks=@()},
        @{name='beta';epicGid='200';epicUrl='https://app.asana.com/0/0/200';repoPath=$repo;extraDirs=@();ownedTasks=@(@{taskId='601';repository=$repo});watchedTasks=@()},
        @{name='phase2';epicGid='300';epicUrl='https://app.asana.com/0/0/300';repoPath=$repo;extraDirs=@();ownedTasks=@(@{taskId='701';repository=$repo});watchedTasks=@()}
    )
    $candidate = @{claudePath='must-never-run';timeoutMinutes=1;direct=@{enabled=$true;coordinatorId='membership';memoryDir=(Join-Path $fixture 'rocks')};orchestrators=@($goals[0],$goals[1])}
    Write-FactoryJsonAtomic $reviewed $candidate
    $initial = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'factory.ps1') rock configure -Repository $repo -File $reviewed
    Assert-Membership ($LASTEXITCODE -eq 0 -and ($initial | ConvertFrom-Json -DateKind String).configured) "Initial configure failed: $initial"
    $rock = Get-FactoryRockConfiguration -ConfigPath $reviewed
    $shared = Update-FactoryRockCoordinatorMemory $rock { param($memory) $memory.paused=$true; $memory.summary='Retain shared decisions'; $memory.decisions=@('existing decision'); $memory.appliedEvents=@('existing event') }
    $oldRevision = [long]$shared.revision
    $goalBefore = @{}
    foreach ($gid in @('100','200')) {
        $null = Update-FactoryRockMemory $rock $gid { param($memory) $memory.summary='Retain goal memory' }
        $goalBefore[$gid] = [IO.File]::ReadAllText((Get-FactoryRockPaths $rock $gid).memory)
    }
    $newGoalPath = (Get-FactoryRockPaths $rock '300').memory
    Assert-Membership (-not (Test-Path -LiteralPath $newGoalPath)) 'New goal memory exists before addition.'

    $candidate.orchestrators = @($goals)
    Write-FactoryJsonAtomic $reviewed $candidate
    $added = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'factory.ps1') rock configure -Repository $repo -File $reviewed
    Assert-Membership ($LASTEXITCODE -eq 0 -and ($added | ConvertFrom-Json -DateKind String).configured) "Adding a goal failed: $added"
    $installedPath = [string](Read-FactoryJson $context.configPath).rocks.configPath
    $expanded = Get-FactoryRockConfiguration -ConfigPath $installedPath
    $after = Read-FactoryRockCoordinatorMemory $expanded
    Assert-Membership ((@($after.goalIds | Sort-Object) -join ',') -ceq '100,200,300') 'Coordinator membership did not include new goal.'
    Assert-Membership ($after.revision -eq ($oldRevision + 1) -and $after.paused -and $after.summary -ceq 'Retain shared decisions' -and @($after.decisions).Count -eq 1 -and @($after.appliedEvents).Count -eq 1) 'Adding a goal altered shared history or pause state.'
    foreach ($gid in @('100','200')) { Assert-Membership ([IO.File]::ReadAllText((Get-FactoryRockPaths $expanded $gid).memory) -ceq $goalBefore[$gid]) "Existing goal $gid changed." }
    Assert-Membership (-not (Test-Path -LiteralPath $newGoalPath)) 'Configure created new goal memory or dispatched work.'
    $fresh = Read-FactoryRockMemory $expanded '300'
    Assert-Membership ($fresh.revision -eq 0 -and -not $fresh.summary -and -not $fresh.paused) 'New goal did not start with empty memory.'
    $cycle = Invoke-FactoryRockCoordinatorCycle $expanded -ModelInvoker { throw 'Paused coordinator must not call a model.' }
    Assert-Membership ($cycle.paused -and $cycle.processed -eq 0) 'The next coordinator cycle rejected the added membership or ran while paused.'

    $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'factory.ps1') rock configure -Repository $repo -File $reviewed
    Assert-Membership ($LASTEXITCODE -eq 0 -and (Read-FactoryRockCoordinatorMemory $expanded).revision -eq $after.revision) 'Identical configure changed coordinator memory.'
    $installedBefore = [IO.File]::ReadAllText($installedPath)
    $projectBefore = [IO.File]::ReadAllText($context.configPath)
    $candidate.orchestrators = @($goals[0],$goals[1])
    Write-FactoryJsonAtomic $reviewed $candidate
    $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PluginRoot 'factory.ps1') rock configure -Repository $repo -File $reviewed 2>&1
    Assert-Membership ($LASTEXITCODE -ne 0 -and [IO.File]::ReadAllText($installedPath) -ceq $installedBefore -and [IO.File]::ReadAllText($context.configPath) -ceq $projectBefore) 'Removal replaced the working config or project settings.'
    Assert-Membership ((@((Read-FactoryRockCoordinatorMemory $expanded).goalIds) -join ',') -ceq '100,200,300') 'Rejected removal changed coordinator membership.'
    Write-Output 'ROCK coordinator membership tests passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME = $previousHome
    $absolute = [IO.Path]::GetFullPath($fixture)
    $prefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\factory-rock-membership-'
    if ($absolute.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)) { Remove-Item -LiteralPath $absolute -Recurse -Force }
}
