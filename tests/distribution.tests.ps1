#requires -Version 7.6
[CmdletBinding()]
param([string]$PluginRoot = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
function Assert-Distribution { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
$builder = Join-Path $PluginRoot 'scripts/build-distribution.ps1'
$firstPath = Join-Path ([IO.Path]::GetTempPath()) "ai-factory-distribution-$([Guid]::NewGuid().ToString('N')).zip"
$secondPath = Join-Path ([IO.Path]::GetTempPath()) "ai-factory-distribution-$([Guid]::NewGuid().ToString('N')).zip"
$source = [IO.Directory]::CreateTempSubdirectory('factory-distribution-').FullName

try {
    # The release builder requires a clean commit. Exercise current edits too,
    # without staging anything in the operator's checkout or copying live state.
    $files = if (Test-Path -LiteralPath (Join-Path $PluginRoot '.git')) {
        & git -C $PluginRoot ls-files --cached
        if ($LASTEXITCODE) { throw 'Cannot enumerate distribution fixture files.' }
    } else {
        (Get-Content (Join-Path $PluginRoot 'MANIFEST.json') -Raw | ConvertFrom-Json).files
    }
    foreach ($file in $files) {
        if ($file -match '(^|[\\/])(\.\.?|\.git|runtime)([\\/]|$)' -or [IO.Path]::IsPathRooted($file)) {
            throw "Unexpected distribution fixture path: $file"
        }
        $target = Join-Path $source $file
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        [IO.File]::Copy((Join-Path $PluginRoot $file),$target)
    }
    & git -C $source init -q
    if ($LASTEXITCODE) { throw 'Cannot initialize distribution fixture.' }
    & git -C $source add -f -- .
    if ($LASTEXITCODE) { throw 'Cannot stage distribution fixture.' }
    & git -C $source -c user.name=Fixture -c user.email=fixture@example.invalid commit --no-gpg-sign -qm 'Distribution fixture'
    if ($LASTEXITCODE) { throw 'Cannot commit distribution fixture.' }

    $first = & $builder -PluginRoot $source -OutputPath $firstPath
    Assert-Distribution ($first.path -ceq $firstPath) 'Builder returned the wrong output path.'
    $archive = [IO.Compression.ZipFile]::OpenRead($firstPath)
    try {
        $names = @($archive.Entries | ForEach-Object FullName)
        Assert-Distribution ($names.Count -gt 100) 'Runtime package is unexpectedly small.'
        foreach ($file in @('scripts/init-project.ps1','scripts/project-checks.ps1','scripts/github-issue.ps1',
                'scripts/open-task-pr.ps1','scripts/integrate-pr-task.ps1','docs/dev/PROJECT-CONFIG.md','docs/dev/FACTORY-OPERATIONS.md',
                'console/server/main.js','console/dist/index.html','console/dist/assets/console.js','scripts/console-control.ps1','docs/dev/CONSOLE.md',
                'docs/dev/CONSOLE-INSTALL.md','docs/dev/CONSOLE-PHONE.md','scripts/console-setup.ps1')) {
            Assert-Distribution ("ai-factory-plugin/$file" -cin $names) "Setup or PR handoff file missing: $file"
        }
        Assert-Distribution (@($names | Where-Object { $_ -notlike 'ai-factory-plugin/*' }).Count -eq 0) 'Archive root differs from the package name.'
        Assert-Distribution (@($names | Where-Object { $_ -match '(^|/)(runtime|tests|tasks|\.git)(/|$)|(^|/)rock-cycle\.json$|build-distribution\.ps1$' }).Count -eq 0) 'Archive contains state, tests, history, or build tooling.'

        $manifestEntry = $archive.GetEntry('ai-factory-plugin/MANIFEST.json')
        Assert-Distribution ($null -ne $manifestEntry) 'Package manifest is missing.'
        $reader = [IO.StreamReader]::new($manifestEntry.Open())
        try { $packageManifest = $reader.ReadToEnd() | ConvertFrom-Json -DateKind String } finally { $reader.Dispose() }
        Assert-Distribution ($packageManifest.name -ceq 'ai-factory-plugin') 'Package identity differs from public plugin identity.'
        Assert-Distribution (@($packageManifest.files).Count -eq $names.Count) 'Package manifest file count differs from archive.'
        foreach ($relative in @($packageManifest.files)) {
            Assert-Distribution ("ai-factory-plugin/$relative" -cin $names) "Manifest lists a missing file: $relative"
        }
        foreach ($entry in $archive.Entries) {
            $reader = [IO.StreamReader]::new($entry.Open())
            try { $content = $reader.ReadToEnd() } finally { $reader.Dispose() }
            Assert-Distribution ($content -notmatch '(?i)[a-z]:[\\/]Users[\\/]|claude-factory-plugin|(?<!\d)1\d{15}(?!\d)') "Private path or identifier in $($entry.FullName)."
        }
    } finally { $archive.Dispose() }

    $second = & $builder -PluginRoot $source -OutputPath $secondPath
    Assert-Distribution ($first.sha256 -ceq $second.sha256) 'Identical source produced different ZIP bytes.'
    Write-Output "Distribution archive checks passed ($($first.fileCount) files, reproducible SHA-256)."
} finally {
    $temp = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())
    if ([IO.Path]::GetDirectoryName($source) -eq $temp -and [IO.Path]::GetFileName($source) -like 'factory-distribution-*') {
        Remove-Item -LiteralPath $source -Recurse -Force
    }
    foreach ($path in @($firstPath, $secondPath)) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
}
