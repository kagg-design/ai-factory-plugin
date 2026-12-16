Option Explicit

Dim fso, shell, pwsh, scriptPath, command, exitCode
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

pwsh = "C:\Program Files\PowerShell\7\pwsh.exe"
scriptPath = fso.BuildPath(fso.GetParentFolderName(WScript.ScriptFullName), "operator-alert-monitor.ps1")
command = Chr(34) & pwsh & Chr(34) & " -NoProfile -File " & Chr(34) & scriptPath & Chr(34)
exitCode = shell.Run(command, 0, True)
WScript.Quit exitCode
