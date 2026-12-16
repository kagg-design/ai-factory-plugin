#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{12}$')][string]$BatchId,
    [Parameter(Mandatory)][string]$Directory
)
$ErrorActionPreference = 'Stop'
$directoryInfo = Get-Item -LiteralPath $Directory
if (-not $directoryInfo.PSIsContainer -or $directoryInfo.PSProvider.Name -ne 'FileSystem') {
    throw 'Use the existing output directory of this conversation.'
}
$template = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '../resources/factory-notice.html'))
$html = $template.Replace('__BATCH__', $BatchId)
$path = Join-Path $directoryInfo.FullName "factory-notice-$BatchId.html"
if ([IO.File]::Exists($path)) {
    if ([IO.File]::ReadAllText($path) -cne $html) { throw 'A different file already exists at the form path.' }
} else {
    $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try { $stream.Write([Text.Encoding]::UTF8.GetBytes($html)) } finally { $stream.Dispose() }
}
'visualize' + (@{path=$path.Replace('\','/')} | ConvertTo-Json -Compress) + ''
