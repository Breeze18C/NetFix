@echo off
chcp 936 >nul
title NetFix 开机自启
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0netfix-daemon.ps1" -ToggleAutostart
echo.
echo 按任意键关闭窗口……
pause >nul
