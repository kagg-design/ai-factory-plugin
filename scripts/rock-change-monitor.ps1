#requires -Version 7.6
# A resident, metadata-free signal for ROCK memory stored outside projectData.
if (-not ('ClaudeFactory.RockChangeMonitor' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Threading;

namespace ClaudeFactory
{
    public sealed class RockChangeMonitor : IDisposable
    {
        private readonly FileSystemWatcher watcher;
        private long revision;
        private volatile bool healthy = true;

        public RockChangeMonitor(string path)
        {
            watcher = new FileSystemWatcher(path);
            watcher.IncludeSubdirectories = true;
            watcher.NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName |
                                   NotifyFilters.LastWrite | NotifyFilters.Size;
            watcher.Changed += (sender, args) => MarkChanged();
            watcher.Created += (sender, args) => MarkChanged();
            watcher.Deleted += (sender, args) => MarkChanged();
            watcher.Renamed += (sender, args) => MarkChanged();
            watcher.Error += (sender, args) => { healthy = false; MarkChanged(); };
            watcher.EnableRaisingEvents = true;
        }

        public long Revision { get { return Interlocked.Read(ref revision); } }
        public bool Healthy { get { return healthy; } }

        private void MarkChanged() { Interlocked.Increment(ref revision); }
        public void Dispose() { watcher.Dispose(); }
    }
}
'@
}

function New-FactoryRockChangeMonitor {
    param($Config)
    $rock = Get-FactoryRockConfiguration -Config $Config
    if ($null -eq $rock) { return $null }
    $memoryDir = [string]$rock.direct.memoryDir
    if (-not [IO.Directory]::Exists($memoryDir)) { return $null }
    return [ClaudeFactory.RockChangeMonitor]::new($memoryDir)
}
