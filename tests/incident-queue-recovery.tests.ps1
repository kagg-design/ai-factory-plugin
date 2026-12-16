#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$PluginRoot)
$ErrorActionPreference='Stop'
. (Join-Path $PluginRoot 'scripts/factory-incidents.ps1')
function Assert-QueueStatus { param([bool]$Condition,[string]$Message) if(-not $Condition){throw $Message} }
Assert-QueueStatus ('scripts/incident-queue-status.ps1' -in @((Read-FactoryJson (Join-Path $PluginRoot 'MANIFEST.json')).files)) 'The bundle omits incident queue status.'

$fixture=Join-Path ([IO.Path]::GetTempPath()) ('factory-incident-queue-'+[Guid]::NewGuid().ToString('N'))
$savedHome=$env:CLAUDE_FACTORY_HOME
try {
    $source=Join-Path $fixture 'factory-source'
    $runtimeHome=Join-Path $fixture 'runtime'
    $env:CLAUDE_FACTORY_HOME=$runtimeHome
    $null=New-Item -ItemType Directory -Path $source -Force
    & git -C $source init --quiet
    if($LASTEXITCODE){throw 'Cannot initialize incident queue fixture.'}
    [IO.File]::WriteAllText((Join-Path $source 'factory.ps1'),'# Fixture')
    $null=New-Item -ItemType Directory -Path (Join-Path $source 'tests') -Force
    [IO.File]::WriteAllText((Join-Path $source 'tests/fixture.tests.ps1'),"param([string]`$PluginRoot)")
    Write-FactoryJsonAtomic (Join-Path $source 'MANIFEST.json') @{name='ai-factory-plugin'}
    $paths=Get-FactoryIncidentPaths $runtimeHome
    Write-FactoryJsonAtomic $paths.policy @{version=1;enabled=$true;autoDispatch=$true;sourceRepository=$source;codexCommand='unused';maxAttempts=1;timeoutSeconds=60;validationScripts=@('tests/fixture.tests.ps1')}
    $null=New-Item -ItemType Directory -Path $paths.queue -Force
    $firstId='a'*64;$secondId='b'*64
    foreach($id in @($firstId,$secondId)){
        Write-FactoryJsonAtomic (Join-Path $paths.queue "$id.json") @{version=1;id=$id;status='queued';attempts=0;createdAt='2026-10-29T15:00:10Z';sourceRepository=$source}
    }
    Write-FactoryJsonAtomic $paths.service @{pid=0;processStartTimeUtc='2026-10-29T15:00:00Z'}
    [IO.File]::WriteAllText((Join-Path $paths.root 'service.stderr.log'),'Repair source must be a canonical Git checkout.')
    $status=& (Join-Path $PluginRoot 'factory.ps1') incident status -Repository $source | ConvertFrom-Json -DateKind String
    Assert-QueueStatus ($status.incidents.Count -eq 2 -and @($status.incidents|Where-Object {$_.status -eq 'queued' -and $_.attempts -eq 0}).Count -eq 2) 'Fixture did not retain two unclaimed incidents.'
    Assert-QueueStatus ($status.service.state -eq 'dead' -and $status.service.queuedCount -eq 2) 'Status concealed the dead runner with queued work.'
    Assert-QueueStatus ($status.service.lastError -eq 'Repair source must be a canonical Git checkout.') 'Status omitted the bounded runner error.'
    Assert-QueueStatus ($status.service.recoveryCommand -eq "factory incident run $firstId") 'Status omitted the native recovery command.'
    Assert-QueueStatus (@(Get-FactoryIncidents $runtimeHome|Where-Object attempts -ne 0).Count -eq 0) 'Read-only status consumed an attempt.'
    $selected=& (Join-Path $PluginRoot 'factory.ps1') incident status $secondId -Repository $source | ConvertFrom-Json -DateKind String
    Assert-QueueStatus ($selected.incidents.Count -eq 1 -and $selected.incidents[0].id -eq $secondId -and $selected.service.recoveryCommand -eq "factory incident run $secondId") 'ID status did not identify the selected queued recovery.'
    $unavailable=Read-FactoryJson $paths.policy
    $unavailable.sourceRepository=Join-Path $fixture 'missing-source'
    Write-FactoryJsonAtomic $paths.policy $unavailable
    $invalid=& (Join-Path $PluginRoot 'factory.ps1') incident status -Repository $source | ConvertFrom-Json -DateKind String
    Assert-QueueStatus ($invalid.policyCheck -eq 'invalid' -and $invalid.service.queuedCount -eq 2) 'A temporary source check failure hid queued work.'
    $unavailable.sourceRepository=$source
    Write-FactoryJsonAtomic $paths.policy $unavailable
    [IO.File]::WriteAllText((Join-Path $paths.root 'service.stderr.log'),'Bearer private-value')
    $redacted=& (Join-Path $PluginRoot 'factory.ps1') incident status -Repository $source | ConvertFrom-Json -DateKind String
    Assert-QueueStatus ($redacted.service.lastError -notmatch 'private-value' -and $redacted.policyCheck -eq 'valid') 'Status exposed private stderr or failed after source recovery.'
    $uncertainId='c'*64
    Write-FactoryJsonAtomic (Join-Path $paths.queue "$uncertainId.json") @{version=1;id=$uncertainId;status='interrupted';attempts=1;createdAt='2026-10-29T15:00:09Z';sourceRepository=$source}
    $blocked=& (Join-Path $PluginRoot 'factory.ps1') incident status -Repository $source | ConvertFrom-Json -DateKind String
    Assert-QueueStatus (-not $blocked.service.recoveryCommand -and $blocked.service.blockedReason -match 'Interrupted repair') 'Status suggested a new repair despite an uncertain prior child.'
    Write-Output 'Incident queue recovery status tests passed.'
} finally {
    $env:CLAUDE_FACTORY_HOME=$savedHome
    $absolute=[IO.Path]::GetFullPath($fixture)
    $prefix=([IO.Path]::GetFullPath([IO.Path]::GetTempPath())).TrimEnd('\')+'\factory-incident-queue-'
    if($absolute.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $absolute)){Remove-Item -LiteralPath $absolute -Recurse -Force}
}
