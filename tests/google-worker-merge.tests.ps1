#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. "$PluginRoot/scripts/factory-common.ps1"
. "$PluginRoot/scripts/google-worker.ps1"
. "$PluginRoot/scripts/google-worker-merge.ps1"

$source = @'
<?php

final class Inventory
{
    public function count(): int
    {
        return 2;
    }
}
'@
$ancestor=$source.Replace([string][char]13,'')+[char]10
$prefix=$ancestor.Substring(0,$ancestor.Length-2)
$ending='}'+[char]10
$left=$ancestor.Substring($ancestor.IndexOf('    public')).Replace('count()', 'left()')
$left=[char]10+$left.Substring(0,$left.Length-2)
$right=$left.Replace('left()', 'right()').Replace('return 2;', 'return 1;')
$dev=$prefix+$left+$ending
$taskVersion=$prefix+$right+$ending

$script:modelCalls = 0
function Invoke-FactoryGoogleModel {
    param($Settings, $Contents, $Instruction, [switch]$JsonResponse, $ResponseSchema)
    $script:modelCalls++
    $payload = $Contents[0].parts[0].text | ConvertFrom-Json
    if (-not $JsonResponse -or ($ResponseSchema.properties.order.enum -join ',') -cne 'developmentFirst,workerFirst,manual' -or
        $payload.original -cne $ancestor -or $payload.development -cne $dev -or $payload.task -cne $taskVersion) {
        throw 'Unexpected conflict payload.'
    }
    return [pscustomobject]@{parts=@([pscustomobject]@{text=$script:answerText})}
}

foreach ($invalid in @(
    $dev,
    $dev.Replace('left()', 'LEFT()'),
    $dev.Replace('left()', 'count()'),
    $taskVersion.Replace('return 2;', 'return 3;'),
    $taskVersion.Replace('    public function right', '    // missing declaration'),
    ($prefix + $left + $right + $ending),
    $taskVersion.Replace('return 1;', '<<<<<<<'),
    ($taskVersion + [char]0)
)) {
    if (Select-GoogleWorkerMerge @{} $ancestor $dev $invalid) { throw 'Accepted overlapping changes.' }
}
if ($script:modelCalls) { throw 'Unsupported conflict reached the model.' }

foreach ($choice in @('developmentFirst','workerFirst')) {
    $script:answerText=@{order=$choice} | ConvertTo-Json
    $resolved=Select-GoogleWorkerMerge @{} $ancestor $dev $taskVersion
    $expected=if ($choice -eq 'developmentFirst') { $left+$right } else { $right+$left }
    if ($resolved.content -cne ($prefix+$expected+$ending) -or $resolved.order -cne $choice) {
        throw 'Resolution did not preserve both methods literally.'
    }
}
foreach ($invalid in @('{"order":"manual"}','{"order":"developmentFirst","code":"unexpected"}',
    '{"order":"invented"}','[{"order":"workerFirst"}]','{"order":["workerFirst"]}')) {
    $script:answerText=$invalid
    if (Select-GoogleWorkerMerge @{} $ancestor $dev $taskVersion) { throw 'Accepted an unsafe decision.' }
}
Write-Host 'Google PHP merge decisions preserve both independent additions and reject ambiguous input.'
