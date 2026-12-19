#requires -Version 7.6
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/google-worker-merge.helpers.ps1" -PluginRoot $PluginRoot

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
