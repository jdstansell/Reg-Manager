@echo off
rem Runs RegManager.ps1 without needing a PowerShell execution-policy change.
rem No arguments (or double-click) opens the interactive editor.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0RegManager.ps1" %*
if "%~1"=="" pause
