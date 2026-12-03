@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0BKQL-Boot.ps1" -Action Install %*
echo.
pause
