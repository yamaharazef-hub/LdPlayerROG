@echo off
setlocal EnableExtensions
title LDPlayerROG - Restore settings
cd /d "%~dp0"

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0LDPlayerROG.ps1" -Action restore -Yes
echo.
if errorlevel 1 (
    echo Restore reported an error. See %%LOCALAPPDATA%%\LDPlayerROG\logs
) else (
    echo Settings restored. Relaunch the LDPlayer instance.
)
pause >nul
