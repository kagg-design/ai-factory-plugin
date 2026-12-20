#requires -Version 7.6
[CmdletBinding()]
param(
    [string]$PluginRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$PluginRoot = [IO.Path]::GetFullPath($PluginRoot)
$manifest = Get-Content -LiteralPath (Join-Path $PluginRoot 'MANIFEST.json') -Raw | ConvertFrom-Json -DateKind String
if ($manifest.name -cne 'ai-factory-plugin') { throw 'Unexpected package identity.' }

$topLevel = (& git -C $PluginRoot rev-parse --show-toplevel).Trim()
if ($LASTEXITCODE -ne 0 -or -not [IO.Path]::GetFullPath($topLevel).Equals($PluginRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Build from the root of a Factory Git checkout.'
}
if (@(& git -C $PluginRoot status --porcelain --untracked-files=no).Count) {
    throw 'Commit tracked changes before building a distribution.'
}

# Only committed runtime files and the reviewed reader guides are distributed.
# A positive list keeps ignored runtime state, private configuration, tests,
# historical task records, and the Git history out of the archive.
$rootFiles = @(
    'README.md', 'LICENSE', 'config.default.json', 'rock-cycle.example.json',
    'factory', 'factory.ps1', 'start-factory.ps1', 'factory-metrics.ps1',
    'show-project-paths.ps1', 'edit-project-config.ps1', 'cleanup-project.ps1',
    'install-factory-metrics-task.ps1', 'install-rock-cycle-task.ps1',
    'uninstall-rock-cycle-task.ps1',
    'docs/ASANA-INTEGRATION.md', 'docs/completed-task-archive.md',
    'docs/state-ledger-safety.md', 'docs/status-json.md', 'docs/dev/FACTORY-INCIDENT-HANDOFF.md',
    'docs/dev/POWERSHELL7-RUNTIME.md', 'docs/dev/PROJECT-CONFIG.md',
    'docs/dev/FACTORY-OPERATIONS.md', 'docs/dev/SESSION-INDEX.md', 'docs/dev/CONSOLE.md',
    'docs/dev/CONSOLE-INSTALL.md', 'docs/dev/CONSOLE-PHONE.md',
    'console/package.json', 'console/package-lock.json'
)
$runtimePrefixes = @('.claude-plugin/', '.codex-plugin/', 'agents/', 'hooks/',
    'resources/', 'scripts/', 'skills/', 'standalone/', 'console/server/', 'console/dist/')
$tracked = @(& git -C $PluginRoot ls-files --cached --full-name)
if ($LASTEXITCODE -ne 0) { throw 'Cannot list tracked package files.' }
$paths = [Collections.Generic.List[string]]::new()
foreach ($relative in $tracked) {
    $included = $relative -cin $rootFiles
    if (-not $included) {
        foreach ($prefix in $runtimePrefixes) {
            if ($relative.StartsWith($prefix, [StringComparison]::Ordinal)) { $included = $true; break }
        }
    }
    if (-not $included -or $relative -ceq 'scripts/build-distribution.ps1') { continue }
    if ($relative -match '(^|/)\.\.(/|$)' -or [IO.Path]::IsPathRooted($relative)) {
        throw "Unsafe tracked path: $relative"
    }
    $source = [IO.Path]::GetFullPath((Join-Path $PluginRoot $relative))
    if (-not $source.StartsWith(($PluginRoot.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase)) {
        throw "Package path escapes checkout: $relative"
    }
    $item = Get-Item -LiteralPath $source -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Package file is not a regular file: $relative"
    }
    $paths.Add($relative)
}
foreach ($required in $rootFiles) {
    if ($required -cnotin $paths) { throw "Required package file is missing: $required" }
}
if (-not @($paths | Where-Object { $_ -clike 'scripts/*' }).Count) { throw 'Package has no runtime scripts.' }
$sorted = $paths.ToArray()
[Array]::Sort($sorted, [StringComparer]::Ordinal)

$packageManifest = [ordered]@{
    name = [string]$manifest.name
    version = [string]$manifest.version
    loading = [string]$manifest.loading
    target_repository_files_created = [bool]$manifest.target_repository_files_created
    command = [string]$manifest.command
    files = @($sorted) + @('MANIFEST.json')
}
$manifestBytes = [Text.UTF8Encoding]::new($false).GetBytes((($packageManifest | ConvertTo-Json -Depth 5) -replace "`r`n", "`n") + "`n")

if (-not $OutputPath) { $OutputPath = Join-Path $PluginRoot "dist/ai-factory-plugin-$($manifest.version).zip" }
$OutputPath = [IO.Path]::GetFullPath($OutputPath)
if (Test-Path -LiteralPath $OutputPath) { throw "Output already exists: $OutputPath" }
$parent = Split-Path -Parent $OutputPath
$null = New-Item -ItemType Directory -Path $parent -Force
$partial = "$OutputPath.partial-$([Guid]::NewGuid().ToString('N'))"
$timestamp = [DateTimeOffset]::new(2020, 1, 1, 0, 0, 0, [TimeSpan]::Zero)

try {
    $stream = [IO.File]::Open($partial, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create, $false)
        try {
            foreach ($relative in $sorted) {
                $entry = $zip.CreateEntry("ai-factory-plugin/$relative", [IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = $timestamp
                $input = [IO.File]::OpenRead((Join-Path $PluginRoot $relative))
                try {
                    $output = $entry.Open()
                    try { $input.CopyTo($output) } finally { $output.Dispose() }
                } finally { $input.Dispose() }
            }
            $entry = $zip.CreateEntry('ai-factory-plugin/MANIFEST.json', [IO.Compression.CompressionLevel]::Optimal)
            $entry.LastWriteTime = $timestamp
            $output = $entry.Open()
            try { $output.Write($manifestBytes, 0, $manifestBytes.Length) } finally { $output.Dispose() }
        } finally { $zip.Dispose() }
    } finally { $stream.Dispose() }
    [IO.File]::Move($partial, $OutputPath)
} finally {
    if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
}

[pscustomobject]@{
    path = $OutputPath
    sha256 = (Get-FileHash -LiteralPath $OutputPath -Algorithm SHA256).Hash.ToLowerInvariant()
    fileCount = $sorted.Length + 1
    version = [string]$manifest.version
}
