@echo off
setlocal EnableExtensions
title LDPlayerROG Optimizer - ROG Ally / Ally X
cd /d "%~dp0"

rem ---------------------------------------------------------------
rem  One-click optimize. Right-click > Run as administrator if
rem  ADB or process priority changes are refused.
rem ---------------------------------------------------------------

where powershell.exe >nul 2>nul
if errorlevel 1 (
    echo Windows PowerShell was not found. This tool needs Windows 10/11.
    pause
    exit /b 1
)

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0LDPlayerROG.ps1" %*
set RC=%ERRORLEVEL%

echo.
if "%RC%"=="0" (
    echo Finished. Press any key to close this window.
) else (
    echo Finished with code %RC%. Check the log under %%LOCALAPPDATA%%\LDPlayerROG\logs
)
pause >nul
exit /b %RC%
