#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
. (Join-Path $PluginRoot 'scripts/factory-common.ps1')
. (Join-Path $PluginRoot 'scripts/reviewer.ps1')

function Assert-MyCall { param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$policy = Get-FactoryMyCallPolicy
$ids = @($policy.categories | ForEach-Object { [string]$_.id })
Assert-MyCall ($ids.Count -eq 6) 'The My Call policy must keep exactly the six operator categories.'
foreach ($id in @('access','security','sensitive-data','irreversible-data','factory-plugin','uncertain')) {
    Assert-MyCall ($ids -ccontains $id) "The My Call policy lacks '$id'."
}
$schemaPath = Join-Path $PluginRoot 'resources/review.schema.json'
$schema = Get-Content -LiteralPath $schemaPath -Raw | ConvertFrom-Json -DateKind String
$schemaIds = @($schema.properties.humanCall.properties.categories.items.enum)
Assert-MyCall ((($schemaIds | Sort-Object) -join ',') -ceq (($ids | Sort-Object) -join ',')) 'The review schema categories differ from the My Call policy.'

$instruction = Get-FactoryReviewerInstruction
foreach ($category in $policy.categories) {
    Assert-MyCall ($instruction.Contains("- $($category.id): $($category.label)")) "The reviewer prompt omits '$($category.label)'."
}
Assert-MyCall ($instruction -match 'If unsure' -and $instruction -match 'category uncertain') 'The reviewer prompt does not treat uncertainty as high-risk.'

Assert-MyCall ($instruction -match 'deferred\s+until the PR exists' -and $instruction -match 'not test\s+execution' -and
    $instruction -notmatch 'run on GitHub after PR creation') 'The reviewer prompt presents deferred tests as executed.'

foreach ($relative in @('README.md', 'docs/dev/FACTORY-OPERATIONS.md', 'standalone/.claude/skills/factory/SKILL.md')) {
    $document = Get-Content -LiteralPath (Join-Path $PluginRoot $relative) -Raw
    foreach ($category in $policy.categories) {
        Assert-MyCall ($document.Contains("- $($category.label)")) "$relative does not list '$($category.label)' from the My Call policy."
    }
}

$commit = 'c' * 40
function New-MyCallDecision { param($HumanCall)
    [ordered]@{ commit = $commit; verdict = 'approved'; summary = 'Synthetic review.'; riskNotes = @(); humanCall = $HumanCall } |
        ConvertTo-Json -Depth 5 -Compress
}
foreach ($id in $ids) {
    $call = [ordered]@{ required = $true; reason = "Touches $id."; categories = @($id); plan = 'Publish after operator approval.'
        risks = @("Regression in $id."); rollback = 'Revert the task commits.' }
    $decision = ConvertFrom-FactoryReviewerDecision (New-MyCallDecision $call) $commit $true
    Assert-MyCall ($decision.humanCall.required -and @($decision.humanCall.categories) -ceq $id -and
        $decision.humanCall.plan -and @($decision.humanCall.risks).Count -eq 1 -and $decision.humanCall.rollback) "Category '$id' did not keep a complete My Call."
    Assert-MyCall (Test-Json -Json (New-MyCallDecision $call) -SchemaFile $schemaPath) "The schema rejected a complete '$id' My Call."
    $call.required = $false
    $refused = $false
    try { $null = ConvertFrom-FactoryReviewerDecision (New-MyCallDecision $call) $commit $true } catch { $refused = $true }
    Assert-MyCall $refused "Category '$id' was accepted as low-risk."
}

$complete = [ordered]@{ required = $true; reason = 'Changes secrets handling.'; categories = @('security')
    plan = 'Publish after operator approval.'; risks = @('Credential exposure.'); rollback = 'Revert the task commits.' }
foreach ($field in @('plan','risks','rollback','categories')) {
    $partial = [ordered]@{}
    foreach ($key in $complete.Keys) { if ($key -cne $field) { $partial[$key] = $complete[$key] } }
    $json = New-MyCallDecision $partial
    Assert-MyCall (-not (Test-Json -Json $json -SchemaFile $schemaPath -ErrorAction SilentlyContinue)) "The schema accepted a high-risk approval without $field."
    $refused = $false
    try { $null = ConvertFrom-FactoryReviewerDecision $json $commit $true } catch { $refused = $_.Exception.Message -match $field }
    Assert-MyCall $refused "The reviewer accepted a high-risk approval without $field."
}
$unknown = [ordered]@{} + $complete; $unknown.categories = @('cosmetic')
$refused = $false
try { $null = ConvertFrom-FactoryReviewerDecision (New-MyCallDecision $unknown) $commit $true } catch { $refused = $true }
Assert-MyCall $refused 'An unknown My Call category was accepted.'
$low = ConvertFrom-FactoryReviewerDecision (New-MyCallDecision ([ordered]@{ required = $false; reason = '' })) $commit $true
Assert-MyCall (-not $low.humanCall.required -and -not $low.humanCall.PSObject.Properties['policyVersion']) 'A legacy-shaped low-risk decision was refused or marked evaluated.'
$evaluated = ConvertFrom-FactoryReviewerDecision (New-MyCallDecision ([ordered]@{ required = $false; reason = ''; categories = @() })) $commit $true
Assert-MyCall (-not $evaluated.humanCall.required -and $evaluated.humanCall.policyVersion -eq $policy.version -and
    $evaluated.humanCall.categories -is [array]) 'An explicit low-risk classification was not stamped with the policy version.'
$again = ConvertTo-FactoryHumanCall ($evaluated.humanCall | ConvertTo-Json -Depth 5 | ConvertFrom-Json -DateKind String)
Assert-MyCall ($again.policyVersion -eq $policy.version) 'Re-validating an evaluated classification lost its stamp.'
Assert-MyCall (Test-Json -Json (New-MyCallDecision ([ordered]@{ required = $false; reason = '' })) -SchemaFile $schemaPath) 'The schema rejected a legacy low-risk approval.'
$legacy = [pscustomobject]@{ humanCall = [pscustomobject]@{ required = $true; reason = 'Legacy record.' } }
Assert-MyCall ((Get-FactoryHumanCallReason $legacy) -ceq 'Legacy record.') 'A legacy My Call record lost its reason.'
Assert-MyCall ((Test-FactoryPluginRepository $PluginRoot) -and -not (Test-FactoryPluginRepository ([IO.Path]::GetTempPath()))) 'The Factory plugin repository was not identified.'

Write-Output 'My Call policy, reviewer contract and schema checks passed.'
