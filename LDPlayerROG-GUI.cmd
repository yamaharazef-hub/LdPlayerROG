@echo off
setlocal EnableExtensions
title LDPlayerROG Dashboard
cd /d "%~dp0"

where powershell.exe >nul 2>nul
if errorlevel 1 (
    echo Windows PowerShell was not found. This tool needs Windows 10/11.
    pause
    exit /b 1
)

start "" powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0gui\LDPlayerROG-GUI.ps1"
exit /b 0
