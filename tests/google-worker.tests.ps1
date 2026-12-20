#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/google-worker.ps1')
. (Join-Path $PluginRoot 'scripts/google-attention.ps1')
. (Join-Path $PluginRoot 'scripts/reviewer.ps1')

function Assert-WorkerDenial([scriptblock]$Action, [string]$Expected) {
    try { $null = & $Action }
    catch {
        if ($_.Exception.Message -notmatch $Expected) { throw }
        return
    }
    throw "Expected a refusal matching $Expected."
}

$config = Get-FactoryProjectConfigDefaults
$config.workerAgent = 'google'
$config.workerModel = 'gemini-4-neon'
$config.googleCloud.projectId = 'factory-synthetic-only'
$config.orchestrator.runtime = 'google'
$config.orchestrator.model = 'gemini-4-neon'
$config.reviewer.runtime = 'google'
$config.reviewer.model = 'gemini-4-carbon'
$config.googleWorker.files = @('src/a.cjs','test/a.test.cjs')
$config.googleWorker.nodeTests = $true
$config.allowedProviders = @('google')
$settings = Get-FactoryGoogleWorkerSettings $config
if ($settings.model -cne $config.workerModel -or (Get-FactoryReviewerSelection $config).model -cne 'gemini-4-carbon') {
    throw 'Worker and reviewer models were not independently resolved.'
}
$compact = Get-FactoryProjectConfigOverrides $config
if ($compact.allowedProviders -isnot [array] -or $compact.allowedProviders.Count -ne 1 -or
    $compact.allowedProviders[0] -cne 'google') { throw 'Private config lost the single-provider policy.' }
foreach ($bad in @('null','[]','"google"','["other"]','["google",null]','[["google"]]','[false]')) {
    $invalid = Expand-FactoryProjectConfig (('{"allowedProviders":' + $bad + '}') | ConvertFrom-Json)
    Assert-WorkerDenial { Get-FactoryRuntimeSelection $invalid -ForStart -Agent google } 'allowedProviders'
}
foreach ($provider in @('codex','claude')) {
    $legacy = Get-FactoryRuntimeSelection ([pscustomobject]@{}) -ForStart -Agent $provider
    if ($legacy.orchestrator -ne $provider -or $legacy.worker -ne $provider) { throw 'Legacy start changed.' }
    Assert-WorkerDenial { Get-FactoryRuntimeSelection $config -ForStart -Agent $provider } 'allowedProviders.*orchestrator'
    $config.workerAgent = $provider
    Assert-WorkerDenial { Get-FactoryRuntimeSelection $config -ForStart } 'allowedProviders.*worker'
    $config.workerAgent = 'google'
    $config.reviewer.runtime = $provider
    Assert-WorkerDenial { Get-FactoryReviewerSelection $config } 'allowedProviders.*reviewer'
    Assert-WorkerDenial { Invoke-FactoryReviewerModel $config $config.reviewer 'never send' 'unused' 'unused' } 'allowedProviders.*reviewer'
    $config.reviewer.runtime = 'google'
    Set-FactoryProperty $config 'activeRuntimes' ([pscustomobject]@{orchestrator=$provider;worker='google'})
    Assert-WorkerDenial { Get-FactoryRuntimeSelection $config } 'allowedProviders.*orchestrator'
    $config.activeRuntimes = [pscustomobject]@{orchestrator='google';worker=$provider}
    Assert-WorkerDenial { Get-FactoryRuntimeSelection $config } 'allowedProviders.*worker'
    if ((Get-FactoryRuntimeSelection $config -ForStart).worker -ne 'google') { throw 'A stale pair blocked a valid new selection.' }
}
$config.activeRuntimes = [pscustomobject]@{orchestrator='google';worker='google'}
$config.allowedProviders = @('claude','codex')
Assert-WorkerDenial { Get-FactoryGoogleWorkerSettings $config } 'allowedProviders'
$config.allowedProviders = @('google')
$config.workerModel = 'inherit'
Assert-WorkerDenial { Get-FactoryGoogleWorkerSettings $config } 'Gemini model ID'
$config.workerModel = 'gemini-4-neon'

$paths = $config.googleWorker.files
foreach ($badPath in @('../a','a/../b','a//b','a\.git','A:/b','aux.txt','a/con','a.','a/.env','a/.git/config','x.pem','FACTORY-DECISIONS.md','src/A.cjs')) {
    $config.googleWorker.files = $paths + @($badPath)
    Assert-WorkerDenial { Get-FactoryGoogleWorkerSettings $config } 'googleWorker.files'
}
$config.googleWorker.files = $paths
$files = [ordered]@{'src/a.cjs'='old'; 'test/a.test.cjs'=$null}
foreach ($badFiles in @(
    '[{"path":"../a","content":"a"}]',
    '[{"path":"other","content":"a"}]',
    '[{"path":"src/a.cjs","content":null}]',
    '[{"path":"src/a.cjs","content":"a"},{"path":"src/a.cjs","content":"b"}]'
)) {
    Assert-WorkerDenial { ConvertFrom-GoogleWorkerProposal ('{"action":"submit","summary":"ok","files":' + $badFiles + '}') $files $false } 'invalid file proposal'
}
$submission = '{"action":"submit","summary":"ok","files":[{"path":"src/a.cjs","content":"new"}]}'
Assert-WorkerDenial { ConvertFrom-GoogleWorkerProposal $submission $files $true } 'read-only plan'
$plan = ConvertFrom-GoogleWorkerProposal '{"action":"plan","summary":"inspect"}' $files $true
if ($plan.action -ne 'plan') { throw 'Interactive Google start failed.' }
& {
    function Invoke-FactoryGoogleModel {
        param($Settings,$Instruction,[switch]$JsonResponse,$Contents)
        $data = $Contents[0].parts[0].text | ConvertFrom-Json
        if (-not $JsonResponse -or $Settings.model -ne 'gemini-4-neon' -or
            $data.files.'src/a.cjs' -cne 'old' -or $data.operatorDecisions -ne 'proceed' -or
            $Contents[0].parts[0].text.Contains('private-path')) { throw 'Unexpected worker payload.' }
        return [pscustomobject]@{parts=@([pscustomobject]@{text=$submission})}
    }
    $task = [pscustomobject]@{title='Fixture';brief='change';acceptanceCriteria=@();sourceNotes=@();worktree='private-path'}
    $proposal = Get-GoogleWorkerProposal $settings $task $files '' 'proceed' $false
    if ($proposal.files[0].content -cne 'new') { throw 'Invalid Google worker proposal.' }
}

# Auto-GO needs an evaluated classification and a readable non-plugin base.
$goFixture = Join-Path ([IO.Path]::GetTempPath()) ('factory-google-go-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $goFixture -Force
& git -C $goFixture init -q
& git -C $goFixture -c user.name=Fixture -c user.email=fixture@example.test -c commit.gpgsign=false commit -q --allow-empty -m base
$goBase = (& git -C $goFixture rev-parse HEAD).Trim()
$state = [pscustomobject]@{active=$true;paused=$false}
$task = [pscustomobject]@{
    status='awaiting-review';startMode='auto';attempts=1;approval=$null;commit=('a'*40);worktree=$goFixture
    review=[pscustomobject]@{verdict='approved';commit=('a'*40);baseCommit=$goBase
        humanCall=[pscustomobject]@{required=$false;reason='';categories=@();plan='';risks=@();rollback='';policyVersion=1}}
    backgroundSession=[pscustomobject]@{id='google';state='done'}
}
$event = [pscustomobject]@{kind='auto-go';aiActionable=$true;humanDecision=$false;reason='test'}
function Assert-GoDecision([string]$Expected) {
    $decision = Get-FactoryGoogleEventDecision $config $state $event $task
    if ($decision.action -ne $Expected) { throw "Expected $Expected, got $($decision.action)." }
}
$config.orchestrator.attentionBridge = $true
Assert-GoDecision 'operator'
$config.orchestrator.autoGoApprovedReviews = $true
Assert-GoDecision 'auto-go'
$task.review.humanCall.required = $true
Assert-GoDecision 'operator'
$task.review.humanCall.required = $false
$task.review.commit = 'b'*40
Assert-GoDecision 'operator'
$task.review.commit = $task.commit
$state.paused = $true
Assert-GoDecision 'operator'
$state.paused = $false
$event.humanDecision = $true
Assert-GoDecision 'operator'
$event.humanDecision = $false
$task.review.humanCall = [pscustomobject]@{required=$false;reason=''}
Assert-GoDecision 'operator'
Remove-Item -LiteralPath $goFixture -Recurse -Force
Write-Output 'Google worker, strict provider selection, proposal boundaries and auto-go gates passed.'
