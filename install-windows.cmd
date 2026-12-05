@echo off
chcp 65001 >nul
title Codex Local Spark - Install
cd /d "%~dp0"
where pwsh >nul 2>nul
if %ERRORLEVEL%==0 (
  pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\install.ps1" %*
) else (
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\install.ps1" %*
)
echo.
echo Done. Run selftest-windows.cmd to verify all 9 Responses checks.
pause
