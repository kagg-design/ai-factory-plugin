#requires -Version 7.6
# Build disposable native test clients without launching an older PowerShell.
if (-not (Get-Command Invoke-FactoryNativeProcess -ErrorAction SilentlyContinue)) {
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts/factory-common.ps1')
}

function Build-FactoryTestExecutable {
    [CmdletBinding(DefaultParameterSetName='File')]
    param(
        [Parameter(Mandatory=$true,ParameterSetName='File')][string]$Path,
        [Parameter(Mandatory=$true,ParameterSetName='Text')][string]$TypeDefinition,
        [Parameter(Mandatory=$true)][string]$OutputAssembly
    )
    $compiler = Join-Path $env:SystemRoot 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
    if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) {
        throw 'The Windows test fixtures require the installed .NET Framework C# compiler; PowerShell 5.1 is not used.'
    }
    $destination = [IO.Path]::GetFullPath($OutputAssembly)
    $temporarySource = ''
    try {
        if ($PSCmdlet.ParameterSetName -eq 'Text') {
            $temporarySource = $destination+'.'+[Guid]::NewGuid().ToString('N')+'.cs'
            [IO.File]::WriteAllText($temporarySource,$TypeDefinition,(New-Object Text.UTF8Encoding($false)))
            $Path = $temporarySource
        }
        $arguments = @('/nologo','/target:exe','/codepage:65001',('/out:'+$destination),'/reference:System.Core.dll','/reference:System.Runtime.Serialization.dll',[IO.Path]::GetFullPath($Path))
        $result = Invoke-FactoryNativeProcess $compiler $arguments -TimeoutSeconds 60
        if ($result.exitCode -ne 0 -or -not (Test-Path -LiteralPath $destination)) {
            throw "Could not build native test fixture: $($result.output)"
        }
    } finally {
        if ($temporarySource -and [IO.File]::Exists($temporarySource)) { [IO.File]::Delete($temporarySource) }
    }
}
