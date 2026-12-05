@echo off
chcp 65001 >nul
title Codex Local Spark - Baseline Check
cd /d "%~dp0"
where pwsh >nul 2>nul
if %ERRORLEVEL%==0 (
  pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\baseline.ps1" -Action check %*
) else (
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\baseline.ps1" -Action check %*
)
pause
