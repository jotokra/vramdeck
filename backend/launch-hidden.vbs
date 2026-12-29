' VramDeck Windowless PowerShell Launcher
' Starts detached background servers (llama-swap, ComfyUI) without flashing a
' console window so closing VramDeck never stops running AI services.
If WScript.Arguments.Count < 1 Then WScript.Quit 1
Dim scriptPath, shell, cmd
scriptPath = WScript.Arguments(0)
Set shell = CreateObject("WScript.Shell")
cmd = "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & scriptPath & """"
shell.Run cmd, 0, False
