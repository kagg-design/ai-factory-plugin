Option Explicit
' Starts the local AI Factory console at logon without a console window.
' Registered by `factory console install`; see docs/dev/CONSOLE.md.
' Arguments: <pwsh.exe> <factory.ps1> <port>

Dim shell, args, command
Set shell = CreateObject("WScript.Shell")
Set args = WScript.Arguments
If args.Count <> 3 Then WScript.Quit 2
Dim environment
Set environment = shell.Environment("PROCESS")
environment("CLAUDE_FACTORY_CONSOLE_LOGON") = "1"

command = Chr(34) & args(0) & Chr(34) & " -NoProfile -NonInteractive -ExecutionPolicy Bypass -File " & _
    Chr(34) & args(1) & Chr(34) & " console start --port " & args(2)
WScript.Quit shell.Run(command, 0, True)
