@echo off
rem Diagnose environment and registration state without changing anything.
setlocal
cd /d "%~dp0"

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" -Action Check -PauseAtEnd
exit /b %errorlevel%
