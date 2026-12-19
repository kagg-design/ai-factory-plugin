#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

# Long-lived children that are another actor never inherit the actor their
# launcher pinned: the shared Codex app-server and the incident runner, whether
# started by the CLI (operator) or the scheduler (factory).
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts\factory-common.ps1')
. (Join-Path $PluginRoot 'scripts\codex-orchestrator.ps1')
. (Join-Path $PluginRoot 'scripts\factory-incidents.ps1')

function Assert-EventActor { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw "EVENT ACTOR: $Message" } }

$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('factory-event-actor-' + [Guid]::NewGuid().ToString('N'))
$savedActor = [Environment]::GetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', 'Process')
$script:launchedActors = [Collections.Generic.List[string]]::new()
try {
    New-Item -ItemType Directory -Path $fixtureRoot -Force | Out-Null

    $env:CLAUDE_FACTORY_EVENT_ACTOR = 'operator'
    $seen = Invoke-FactoryWithoutEventActor { "actor=$env:CLAUDE_FACTORY_EVENT_ACTOR" }
    Assert-EventActor ($seen -ceq 'actor=' -and $env:CLAUDE_FACTORY_EVENT_ACTOR -ceq 'operator') 'The launch saw the actor, or the actor was not restored.'
    try { Invoke-FactoryWithoutEventActor { throw 'launch failed' } } catch {}
    Assert-EventActor ($env:CLAUDE_FACTORY_EVENT_ACTOR -ceq 'operator') 'A failed launch did not restore the actor.'

    # Stand-ins: the real launchers run up to Start-Process, which records the child's environment.
    function Start-Process {
        param([string]$FilePath, $ArgumentList, [string]$WorkingDirectory, [string]$RedirectStandardOutput, [string]$RedirectStandardError, [string]$WindowStyle, [switch]$PassThru)
        $script:launchedActors.Add("actor=$env:CLAUDE_FACTORY_EVENT_ACTOR")
        if ($ArgumentList -match 'app-server') { throw 'fixture app-server launch recorded' }
        return [pscustomobject]@{ Id = 4242; StartTime = [DateTime]::Now }
    }
    function Get-FactoryCodexSharedServerStatus { param($CodexCommand, $RuntimeHome, [switch]$Probe) [pscustomobject]@{ alive = $false; healthy = $false } }
    function Get-FactoryIncidentPolicy { param($RuntimeHome) [pscustomobject]@{ autoDispatch = $true } }
    function Get-FactoryIncidents { param($RuntimeHome) @([pscustomobject]@{ status = 'queued' }) }
    function Get-FactoryIncidentPaths { param($RuntimeHome) [pscustomobject]@{ mutex = 'fixture'; service = (Join-Path $fixtureRoot 'service.json'); root = $fixtureRoot } }
    function Enter-FactoryMutex { param($Name) return $null }
    function Exit-FactoryMutex { param($Mutex) }

    foreach ($launcher in @('operator', 'factory')) {
        $env:CLAUDE_FACTORY_EVENT_ACTOR = $launcher
        $script:launchedActors.Clear()
        try { $null = Start-FactoryCodexSharedServer -CodexCommand (Get-Command pwsh).Source -RuntimeHome $fixtureRoot } catch {
            if ($_.Exception.Message -notmatch 'fixture app-server launch recorded') { throw }
        }
        Start-FactoryIncidentService -RuntimeHome $fixtureRoot
        Assert-EventActor (($script:launchedActors -join ',') -ceq 'actor=,actor=') "A $launcher launcher passed its actor on: $($script:launchedActors -join ',')"
        Assert-EventActor ($env:CLAUDE_FACTORY_EVENT_ACTOR -ceq $launcher) "The $launcher launcher lost its own actor."
        Remove-Item -LiteralPath (Join-Path $fixtureRoot 'service.json') -Force -ErrorAction SilentlyContinue
    }
    Write-Host 'Factory event actor tests passed (app-server and incident runner start without an inherited actor).'
} finally {
    [Environment]::SetEnvironmentVariable('CLAUDE_FACTORY_EVENT_ACTOR', $savedActor, 'Process')
    $fixturePath = [IO.Path]::GetFullPath($fixtureRoot)
    if ([IO.Path]::GetFileName($fixturePath).StartsWith('factory-event-actor-', [StringComparison]::Ordinal) -and (Test-Path -LiteralPath $fixturePath)) {
        Remove-Item -LiteralPath $fixturePath -Recurse -Force
    }
}
