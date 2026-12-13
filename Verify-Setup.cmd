@echo off
setlocal EnableExtensions
title LDPlayerROG - Verify setup
cd /d "%~dp0"

rem Optional: pass a custom LDPlayer folder, e.g.
rem   Verify-Setup.cmd "D:\LDPlayer\LDPlayer9"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Verify-Install.ps1" %*

echo.
if /I "%LDROG_NOPAUSE%"=="1" exit /b %ERRORLEVEL%
pause >nul
exit /b %ERRORLEVEL%
