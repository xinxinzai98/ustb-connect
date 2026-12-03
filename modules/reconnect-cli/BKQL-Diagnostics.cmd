@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0BKQL-Boot.ps1" -Action Diagnose
pause
