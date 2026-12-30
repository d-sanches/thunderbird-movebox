@echo off
setlocal
cd /d "%~dp0"
title Thunderbird MBOX Mover - Made by Douglas Sanches
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Thunderbird_MBOX_Mover_Windows.ps1"
if errorlevel 1 (
    echo.
    echo The app reported an error. Review the message above.
    pause
)
endlocal
