@echo off
rem Live quiz relay server launcher (Windows). Uses the built-in Windows PowerShell.
rem Messages in Japanese are printed by live_quiz_server.ps1.
setlocal
cd /d "%~dp0"
title Live Quiz Server
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0live_quiz_server.ps1" %*
echo.
pause
