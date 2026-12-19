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
