@echo off
rem ZipInfoShell unregistration wrapper.
setlocal
cd /d "%~dp0"

if not exist "%~dp0install.ps1" (
    echo [ERROR] install.ps1 not found next to unreg.cmd.
    pause
    exit /b 1
)

where powershell.exe >nul 2>&1
if errorlevel 1 (
    echo [ERROR] Windows PowerShell not found. Windows 7 SP1 or later is required.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" -Action Unregister %*
set "RC=%errorlevel%"

if not "%RC%"=="0" (
    echo.
    echo Unregistration failed with exit code %RC%.
    pause
)

exit /b %RC%
