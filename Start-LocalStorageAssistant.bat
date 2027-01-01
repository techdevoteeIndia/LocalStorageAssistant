@echo off
setlocal
cd /d "%~dp0"
echo Starting Local Storage Assistant in the background...
start "" /min powershell.exe -NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0Start-LocalStorageAssistant.ps1"
endlocal
