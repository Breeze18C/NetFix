@echo off
title Ò»¼üÌå¼ì
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0netfix.ps1" -Check
pause >nul
