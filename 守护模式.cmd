@echo off
title ÊØ»¤Ä£Ê½
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0netfix.ps1" -Watch
pause >nul
