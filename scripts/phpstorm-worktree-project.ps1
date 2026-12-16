#requires -Version 7.6

function Get-FactoryPhpStormProject {
    param([Parameter(Mandatory = $true)][string]$ProjectPath)

    $projectPath = [IO.Path]::GetFullPath($ProjectPath)
    $idea = Join-Path $projectPath '.idea'
    if (-not (Test-Path -LiteralPath $idea -PathType Container)) { return $null }
    $namePath = Join-Path $idea '.name'
    $name = if (Test-Path -LiteralPath $namePath -PathType Leaf) {
        [IO.File]::ReadAllText($namePath).Trim()
    } else { '' }
    if (-not $name) { $name = Split-Path $projectPath -Leaf }
    return [pscustomobject]@{ path = $projectPath; name = $name }
}

function Get-FactoryPhpStormWorkerInstructions {
    param(
        [bool]$Enabled,
        [Parameter(Mandatory = $true)][string]$ContainerPath,
        [Parameter(Mandatory = $true)][string]$Worktree
    )

    if (-not $Enabled) { return '' }
    $project = Get-FactoryPhpStormProject -ProjectPath $ContainerPath
    if ($null -eq $project) { return '' }
    $relative = [IO.Path]::GetRelativePath([string]$project.path, [IO.Path]::GetFullPath($Worktree)).Replace('\', '/')
    if ($relative -eq '.' -or $relative -eq '..' -or $relative.StartsWith('../', [StringComparison]::Ordinal)) { return '' }
    $searchPath = "$relative/**"
    return @"
PHPSTORM_WORKTREE_SEARCH
PhpStorm project "$($project.name)" covers every worker copy under $($project.path).
Pass projectPath = $Worktree to PhpStorm MCP.
On every search_* and analyze_calls call, pass paths: ["$searchPath"].
Do not search the code with shell tools: no grep -r, rg, find, Select-String or Get-ChildItem -Recurse over the tree. Use search_text / search_regex / search_file / search_symbol with the paths above. grep on a single named file, or on command output, is fine.
If analyze_calls does not accept paths, use a filtered search_* call instead.
Result paths and get_file_problems paths carry the same $relative/ prefix.
Read and edit files only inside this worktree: $Worktree.
vendor and node_modules are not indexed in this project.
Confirm index access with one search_file call: q = "composer.json", projectPath = $Worktree, paths = ["$searchPath"].
Do not use get_repositories to decide whether the project is open: roots: [] means this project IS open and has no VCS mappings.
Only an error saying projectPath "doesn't correspond to any open project" means it is not open; then use your own tools.
"@
}

function Get-FactoryPhpStormTopLevelWindowTitles {
    param([Parameter(Mandatory = $true)][int[]]$ProcessIds)

    if (-not ('FactoryPhpStormWindows' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class FactoryPhpStormWindows {
    private delegate bool EnumWindowsProc(IntPtr window, IntPtr parameter);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr parameter);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr window, StringBuilder title, int capacity);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);

    public static string[] Titles(int[] processIds) {
        var ids = new HashSet<int>(processIds);
        var titles = new List<string>();
        if (!EnumWindows((window, parameter) => {
            if (!IsWindowVisible(window)) return true;
            uint id;
            GetWindowThreadProcessId(window, out id);
            if (!ids.Contains((int)id)) return true;
            var title = new StringBuilder(1024);
            if (GetWindowText(window, title, title.Capacity) > 0) titles.Add(title.ToString());
            return true;
        }, IntPtr.Zero)) throw new InvalidOperationException("Could not enumerate PhpStorm windows.");
        return titles.ToArray();
    }
}
'@
    }
    return [FactoryPhpStormWindows]::Titles($ProcessIds)
}

function Get-FactoryPhpStormProjectLockKey {
    param([Parameter(Mandatory = $true)][string]$ProjectPath)

    $normalized = [IO.Path]::GetFullPath($ProjectPath).TrimEnd('\', '/').ToLowerInvariant()
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($normalized)))).Replace('-', '').Substring(0, 16)
    } finally {
        $sha.Dispose()
    }
    return "phpstorm-project-$hash"
}

function Invoke-FactoryPhpStormProjectOpen {
    param(
        [bool]$Enabled,
        [Parameter(Mandatory = $true)][string]$ProjectPath,
        [scriptblock]$ProcessLookup = { @(Get-Process -Name phpstorm64 -ErrorAction SilentlyContinue) },
        [scriptblock]$WindowLookup = { param($ids) @(Get-FactoryPhpStormTopLevelWindowTitles -ProcessIds $ids) },
        [scriptblock]$Launcher = { param($path, $container) Start-Process -FilePath $path -ArgumentList (ConvertTo-FactoryWindowsArgument $container) | Out-Null },
        [scriptblock]$Log = { param($line) [Console]::Error.WriteLine($line) }
    )

    if (-not $Enabled) { return $false }
    $mutex = $null
    $failure = ''
    try {
        # Factories for sibling repositories share this container. Lock by the
        # project path so two different factories cannot launch it together.
        $mutex = Enter-FactoryMutex -ProjectKey (Get-FactoryPhpStormProjectLockKey $ProjectPath) -TimeoutMilliseconds 0
        $project = Get-FactoryPhpStormProject -ProjectPath $ProjectPath
        if ($null -eq $project) { return $false }
        $processes = @(& $ProcessLookup)
        if ($processes.Count -eq 0) { return $false }
        $ids = @($processes | ForEach-Object { [int]$_.Id })
        foreach ($title in @(& $WindowLookup $ids)) {
            if ([string]$title -and ([string]$title).StartsWith([string]$project.name, [StringComparison]::OrdinalIgnoreCase)) {
                return $false
            }
        }
        $running = @($processes | Where-Object { [string]$_.Path } | Select-Object -First 1)
        if ($running.Count -eq 0) { throw 'Running phpstorm64 process has no executable Path.' }
        & $Launcher ([string]$running[0].Path) ([string]$project.path)
        return $true
    } catch {
        $failure = $_.Exception.Message
        return $false
    } finally {
        if ($null -ne $mutex) {
            try { Exit-FactoryMutex -Mutex $mutex }
            catch {
                if (-not $failure) { $failure = $_.Exception.Message }
            }
        }
        if ($failure) {
            $message = ($failure -replace '[\r\n]+', ' ').Trim()
            try { & $Log "PhpStorm project open skipped: $message" } catch {}
        }
    }
}

function Invoke-FactoryPhpStormStartupProjects {
    param(
        [Parameter(Mandatory = $true)]$Context,
        [Parameter(Mandatory = $true)]$Config,
        [scriptblock]$ProcessLookup = { @(Get-Process -Name phpstorm64 -ErrorAction SilentlyContinue) },
        [scriptblock]$WindowLookup = { param($ids) @(Get-FactoryPhpStormTopLevelWindowTitles -ProcessIds $ids) },
        [scriptblock]$Launcher = { param($path, $project) Start-Process -FilePath $path -ArgumentList (ConvertTo-FactoryWindowsArgument $project) | Out-Null },
        [scriptblock]$Log = { param($line) [Console]::Error.WriteLine($line) }
    )

    try {
        $enabled = [bool](Get-FactoryNestedValue (Get-FactoryNestedValue $Config 'ide') 'phpstormWorktreeProject' $true)
        if (-not $enabled) { return }
        foreach ($projectPath in @([string]$Context.repositoryRoot, [string]$Context.worktreeContainer)) {
            $null = Invoke-FactoryPhpStormProjectOpen -Enabled $true -ProjectPath $projectPath `
                -ProcessLookup $ProcessLookup `
                -WindowLookup $WindowLookup -Launcher $Launcher -Log $Log
        }
    } catch {
        $message = ($_.Exception.Message -replace '[\r\n]+', ' ').Trim()
        try { & $Log "PhpStorm startup project check skipped: $message" } catch {}
    }
}
