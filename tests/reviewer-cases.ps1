#requires -Version 7.6
# Reuse the native Google test's closed worker, exact commit and private runtime.
param([string]$PluginRoot, $Context, [string]$Root, [string]$TaskId)
$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/reviewer.ps1')

$baseline = Read-FactoryJson $Context.statePath
$original = Read-FactoryJson $Context.configPath
$state = Read-FactoryJson $Context.statePath
$config = Read-FactoryJson $Context.configPath
$task = Get-FactoryTask $state $TaskId
$commit = $task.commit
$fake = Join-Path $Root 'fixture-reviewer.exe'
$envBefore = $env:FACTORY_TEST_VERDICT
try {
    Assert-GooglePilot ($null -eq (Get-FactoryReviewerSelection $config)) 'Legacy project opted into automatic review.'
    $config.reviewer.runtime = 'claude'
    $invalid = $false
    try { $null = Get-FactoryReviewerSelection $config } catch { $invalid = $true }
    Assert-GooglePilot $invalid 'An incomplete reviewer setting was accepted.'
    $config.reviewer.model = 'independent-test-model'
    $config.autoPushDevelopment = $true
    $config.integrationTestCommands = @('git diff --check')
    Write-FactoryJsonAtomic $Context.configPath $config
    Assert-GooglePilot (-not (Test-FactoryPendingReview $task)) 'An existing task was exported retroactively.'
    $state.active = $true
    Set-FactoryProperty $task 'reviewer' (Get-FactoryReviewerSelection $config)
    $state.paused = $true
    $refused = $false
    try { $null = Assert-FactoryReviewReady $Context $config $state $task $true } catch { $refused = $true }
    Assert-GooglePilot $refused 'Paused project allowed automatic review.'
    $state.paused = $false
    $task.backgroundSession.state = 'working'
    Assert-GooglePilot (-not (Test-FactoryReviewWorkerClosed $task)) 'A still-working worker was reviewed.'
    $task.backgroundSession.state = 'done'
    Write-GoogleFixtureState $Context $state
    $evidence = Get-FactoryReviewEvidence $Context $config $task
    Assert-GooglePilot ($evidence.payload.Contains('Updated fixture README') -and -not $evidence.payload.Contains($Root)) 'Review lacks the exact diff or contains private routing metadata.'
    # The reviewer sees the recorded skip, not a worker's claimed pass.
    $checked = $task | ConvertTo-Json -Depth 40 | ConvertFrom-Json -DateKind String
    $unit = [pscustomobject]@{ command = 'phpunit tests/SecurityTest.php'; status = 'passed'; summary = 'ok' }
    $checked.workerResult.tests = @($unit, [pscustomobject]@{ command = 'security-check.ps1'; status = 'passed'; summary = 'claimed-pass-text' })
    Set-FactoryProperty $checked.workerResult 'prDescription' ([pscustomobject]@{ summary = 'Public change text.' })
    $sentinel = 'raw-scanner-sentinel-do-not-relay'
    $scanConfig = $config | ConvertTo-Json -Depth 40 | ConvertFrom-Json -DateKind String
    Set-FactoryProperty $scanConfig 'repo' 'reviewer-fixture'
    # Record each outcome with the real check, then build the real review input.
    $scan = { param([string]$Command)
        Set-FactoryProperty $scanConfig 'repos' ([pscustomobject]@{ 'reviewer-fixture' = [pscustomobject]@{ securityCommand = $Command } })
        Write-FactoryJsonAtomic $Context.configPath $scanConfig
        $null = Invoke-FactoryNativeProcess pwsh @('-NoProfile','-File',(Join-Path $PluginRoot 'scripts/security-check.ps1'),'-Repository',$Context.repositoryRoot,'-TaskId',$TaskId)
        Set-FactoryProperty $checked 'security' (Get-FactoryTask (Read-FactoryJson $Context.statePath) $TaskId).security
    }
    foreach ($case in @(@{ exit = 0; status = 'passed' }, @{ exit = 7; status = 'failed' })) {
        & $scan "Write-Output '$sentinel'; Write-Output 'Summary: scanned'; exit $($case.exit)"
        $payload = (Get-FactoryReviewEvidence $Context $config $checked).payload
        $seen = $payload | ConvertFrom-Json -DateKind String
        Assert-GooglePilot ($seen.factorySecurity.status -eq $case.status -and $seen.factorySecurity.scope -eq 'current' -and
            $seen.factorySecurity.summary -ceq 'Summary: scanned' -and -not $payload.Contains($sentinel)) "The reviewer lost a $($case.status) scan or received raw scanner output."
    }
    & $scan ''
    Write-FactoryJsonAtomic $Context.configPath $config
    Write-GoogleFixtureState $Context $state
    $payload = (Get-FactoryReviewEvidence $Context $config $checked).payload
    $seen = $payload | ConvertFrom-Json -DateKind String
    Assert-GooglePilot ($seen.workerPrDescription.summary -ceq 'Public change text.') 'The reviewer lost the worker text.'
    Assert-GooglePilot ($null -eq $seen.PSObject.Properties['publishedPrText']) 'Direct delivery offered PR text for review.'
    $delivery = $checked | ConvertTo-Json -Depth 40 | ConvertFrom-Json -DateKind String
    Set-FactoryProperty $delivery 'publicationMode' 'pr-only'
    $delivery.workerResult.prDescription.summary = 'Asked @octocat, fixes #9. Verified in Chrome.'
    $public = ((Get-FactoryReviewEvidence $Context $config $delivery).payload | ConvertFrom-Json -DateKind String).publishedPrText
    Assert-GooglePilot ($public.Summary.StartsWith('Asked @ octocat, fixes No. 9. Verified in Chrome.') -and $public.Title -and
        $public.'Completed checks'.Contains('phpunit tests/SecurityTest.php') -and $public.'Not verified' -and $public.Record.Contains("Reviewed commit: $commit")) 'The reviewer did not see the text that Factory publishes.'
    Assert-GooglePilot ($seen.factorySecurity.status -eq 'skipped' -and $seen.factorySecurity.scope -eq 'current' -and
        @($seen.workerTests).Count -eq 1 -and $seen.workerTests[0].command -ceq $unit.command -and
        @($seen.workerSecurityClaims).Count -eq 1 -and $seen.workerSecurityClaims[0].status -ceq 'passed' -and
        $seen.workerSecurityClaims[0].command -ceq 'security-check.ps1' -and -not $payload.Contains('claimed-pass-text')) 'Review evidence presented a skipped security check as passed.'
    $wrapped = $checked | ConvertTo-Json -Depth 40 | ConvertFrom-Json -DateKind String
    $wrapped.workerResult.tests = @($unit, [pscustomobject]@{ command = 'pwsh -File scripts/security-check.ps1 | tail -5'; status = 'passed'; summary = 'ok'; passCredit = $true })
    $seen = (Get-FactoryReviewEvidence $Context $config $wrapped).payload | ConvertFrom-Json -DateKind String
    Assert-GooglePilot (@($seen.workerTests).Count -eq 2 -and $null -eq $seen.workerTests[0].PSObject.Properties['passCredit'] -and
        $seen.workerTests[1].passCredit -eq $false -and $seen.workerTests[1].status -ceq 'passed') 'The reviewer saw a wrapped security scan as a plain pass.'
    $good = [ordered]@{
        commit = $commit; verdict = 'approved'; summary = 'Synthetic independent review.'; riskNotes = @()
        humanCall = @{ required = $true; reason = 'A human decision is required.'; categories = @('uncertain')
            plan = 'Publish after operator approval.'; risks = @('Synthetic risk.'); rollback = 'Revert the task commit.' }
        integrationTestCommands = @('unsafe-model-command'); releaseTestCommands = @('unsafe-release-command')
    }
    $json = $good | ConvertTo-Json -Compress
    foreach ($bad in @($json.Replace($commit, ('f' * 40)), $json.Replace('"approved"','"go"'), $json.Replace('"required":true','"required":"false"'), 'garbage')) {
        $rejected = $false
        try { $null = ConvertFrom-FactoryReviewerDecision $bad $commit $true } catch { $rejected = $true }
        Assert-GooglePilot $rejected 'An invalid model verdict was accepted.'
    }
    foreach ($negative in @('blocked','changes-required')) {
        $result = ConvertFrom-FactoryReviewerDecision ($json.Replace('approved',$negative)) $commit $true
        Assert-GooglePilot ($result.verdict -eq $negative -and $null -eq $result.humanCall) 'Negative verdict changed.'
    }

    Build-FactoryTestExecutable -OutputAssembly $fake -TypeDefinition @'
using System;
using System.IO;
using System.Text;
class TestReview {
    public static int Main(string[] args) {
        Console.InputEncoding = new UTF8Encoding(false);
        string data = Console.In.ReadToEnd();
        if (!data.Contains("Updated fixture README") || String.Join(" ",args).Contains("fixture README")) return 1;
        if (Array.IndexOf(args,"independent-test-model") < 0) return 2;
        string json = Environment.GetEnvironmentVariable("FACTORY_TEST_VERDICT");
        if (args[0] == "exec") {
            if (Array.IndexOf(args,"read-only") < 0 || Array.IndexOf(args,"--ephemeral") < 0) return 3;
            File.WriteAllText(args[Array.IndexOf(args,"--output-last-message")+1],json);
        } else {
            if (Array.IndexOf(args,"--tools") < 0 || args[Array.IndexOf(args,"--tools")+1] != "") return 4;
            Console.WriteLine(json);
        }
        return 0;
    }
}
'@
    $cli = @{ Repository = $Context.repositoryRoot; TaskId = $TaskId; ClaudeCommand = $fake; CodexCommand = $fake }
    $runner = Join-Path $PluginRoot 'scripts/run-review.ps1'
    $env:FACTORY_TEST_VERDICT = $json.Replace($commit, ('f' * 40))
    $failed = & $runner @cli -Automatic 1 | ConvertFrom-Json
    $after = Get-FactoryTask (Read-FactoryJson $Context.statePath) $TaskId
    Assert-GooglePilot ($failed.verdict -eq 'not-recorded' -and $after.reviewFailure.commit -eq $commit -and $null -eq $after.review -and -not (Test-FactoryPendingReview $after)) 'Invalid SHA did not fail closed.'
    $env:FACTORY_TEST_VERDICT = $json
    $terminal = Invoke-FactoryNativeProcess 'pwsh' @(
        '-NoProfile','-File',(Join-Path $PluginRoot 'factory.ps1'),'review',$TaskId,
        '-Repository',$Context.repositoryRoot,'-ClaudeCommand',$fake,'-CodexCommand',$fake,'-NoReconcile'
    ) -TimeoutSeconds 60 -KillProcessTreeOnTimeout
    $after = Get-FactoryTask (Read-FactoryJson $Context.statePath) $TaskId
    Assert-GooglePilot ($terminal.exitCode -eq 0 -and $terminal.stdout -match 'MY CALL' -and $after.review.verdict -eq 'approved' -and $after.review.runtime -eq 'claude' -and $null -eq $after.approval -and $after.review.humanCall.required) "Independent CLI review lost approval separation: $($terminal.output)"
    Assert-GooglePilot (($after.review.integrationPlan.integrationTestCommands -join ',') -ceq 'git diff --check') 'Model command reached the publication plan.'

    $config.reviewer.runtime = 'codex'
    Write-FactoryJsonAtomic $Context.configPath $config
    $refused = $false
    try { $null = Assert-FactoryReviewReady $Context $config $state $task $true } catch { $refused = $true }
    Assert-GooglePilot $refused 'Automatic review silently switched providers.'
    Set-FactoryProperty $task 'reviewer' (Get-FactoryReviewerSelection $config)
    Write-GoogleFixtureState $Context $state
    $decision = & $runner @cli -Automatic 1 | ConvertFrom-Json
    $after = Get-FactoryTask (Read-FactoryJson $Context.statePath) $TaskId
    Assert-GooglePilot ($decision.verdict -eq 'approved' -and $after.review.runtime -eq 'codex' -and $after.review.automatic -and -not (Test-FactoryPendingReview $after)) 'Codex reviewer result missing or repeated.'
    Write-Output 'Independent review passed (Claude and Codex fixtures, exact SHA, trusted commands, human gate, failure and retry).'
} finally {
    $env:FACTORY_TEST_VERDICT = $envBefore
    Write-FactoryJsonAtomic $Context.configPath $original
    Write-GoogleFixtureState $Context $baseline
}
