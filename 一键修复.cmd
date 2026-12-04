@echo off
title Ò»¼üÐÞ¸´
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0netfix.ps1"
pause >nul
