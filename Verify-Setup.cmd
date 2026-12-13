@echo off
setlocal EnableExtensions
title LDPlayerROG - Verify setup
cd /d "%~dp0"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Verify-Install.ps1"
echo.
pause >nul
