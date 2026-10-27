@echo off
rem Collect build output into the install folder.
rem Usage: pack.cmd [Debug|Release]   (default: Release)
setlocal
cd /d "%~dp0"

set "CONFIG=%~1"
if "%CONFIG%"=="" set "CONFIG=Release"

if not exist "%~dp0install.ps1" (
    echo [ERROR] install.ps1 not found next to pack.cmd.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" -Action Stage -Configuration %CONFIG% -PauseAtEnd
exit /b %errorlevel%
