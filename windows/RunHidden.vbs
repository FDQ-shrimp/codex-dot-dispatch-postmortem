Option Explicit

Dim shell, files, script, mode, powerShell, command
If WScript.Arguments.Count <> 1 Then WScript.Quit 2
mode = WScript.Arguments(0)
Select Case mode
    Case "launch": script = "Start-ChatGPTWithProxy.ps1"
    Case "sync":   script = "Sync-ExecutorPlugin.ps1"
    Case Else:     WScript.Quit 2
End Select

Set shell = CreateObject("WScript.Shell")
Set files = CreateObject("Scripting.FileSystemObject")
script = files.BuildPath(files.GetParentFolderName(WScript.ScriptFullName), script)
powerShell = shell.ExpandEnvironmentStrings("%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe")
command = Chr(34) & powerShell & Chr(34) & " -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File " & Chr(34) & script & Chr(34)
If mode = "launch" Then command = command & " -ShowErrors"

' Request a hidden window at process creation and return the actual script exit code.
WScript.Quit shell.Run(command, 0, True)
