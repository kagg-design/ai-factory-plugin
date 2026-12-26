#requires -Version 7.6
# One notification icon per console process. No HTTP token is passed to the tray.
param([Parameter(Mandatory)][ValidateRange(1024,65535)][int]$Port, [Parameter(Mandatory)][int]$ParentId)
$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or -not [Environment]::UserInteractive) { return }
$parent = [Diagnostics.Process]::GetProcessById($ParentId)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
$tray = [Windows.Forms.NotifyIcon]::new()
$menu = [Windows.Forms.ContextMenuStrip]::new()
$timer = [Windows.Forms.Timer]::new()
$bitmap = [Drawing.Bitmap]::new(32,32)
$canvas = [Drawing.Graphics]::FromImage($bitmap)
try {
    $canvas.Clear([Drawing.Color]::FromArgb(24,78,186))
    $canvas.FillPolygon([Drawing.Brushes]::White, [Drawing.Point[]]@(
        [Drawing.Point]::new(6,25),[Drawing.Point]::new(6,12),[Drawing.Point]::new(13,16),
        [Drawing.Point]::new(13,12),[Drawing.Point]::new(20,16),[Drawing.Point]::new(20,6),
        [Drawing.Point]::new(25,6),[Drawing.Point]::new(25,25)))
    $tray.Icon = [Drawing.Icon]::FromHandle($bitmap.GetHicon())
    $tray.Text = "Factory Console - 127.0.0.1:$Port"
    $open = { Start-Process -FilePath "http://127.0.0.1:$Port/" }
    $tray.add_DoubleClick($open)
    $menu.Items.Add('Open Factory Console').add_Click($open)
    $menu.Items.Add('Start favorites').add_Click({ [Console]::WriteLine('favorites') })
    $menu.Items.Add('Pair and open browser').add_Click({
        try {
            $entry = Join-Path (Split-Path -Parent $PSScriptRoot) 'factory.ps1'
            & $entry console pair --open *> $null
            if ($LASTEXITCODE) { throw 'Pairing failed' }
        } catch { $tray.ShowBalloonTip(5000, 'Factory Console', 'Run factory console pair --open from PowerShell.', 'Warning') }
    })
    $tray.ContextMenuStrip = $menu
    $tray.Visible = $true
    $timer.Interval = 1500
    $timer.add_Tick({ if ($parent.HasExited) { [Windows.Forms.Application]::ExitThread() } })
    $timer.Start()
    [Windows.Forms.Application]::Run()
} finally {
    $tray.Visible = $false
    $tray.Dispose()
    $menu.Dispose()
    $timer.Dispose()
    $canvas.Dispose()
    $bitmap.Dispose()
    $parent.Dispose()
}
