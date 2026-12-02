@echo off
rem Self-test for the live quiz relay server. Start start_windows.bat first.
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0selftest.ps1" %*
echo.
pause
