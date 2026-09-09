@echo off
REM Double-click launcher for install.ps1 (bypasses the PowerShell execution policy).
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
echo.
pause
