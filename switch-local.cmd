@echo off
chcp 65001 >nul
title Codex Local Spark - Switch to Local Owner Lane
cd /d "%~dp0"
where pwsh >nul 2>nul
if %ERRORLEVEL%==0 (
  pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\switch-model.ps1" -Action local %*
) else (
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\switch-model.ps1" -Action local %*
)
pause
