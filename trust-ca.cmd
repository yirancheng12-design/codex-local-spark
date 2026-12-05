@echo off
chcp 65001 >nul
title Codex Local Spark - Trust Root CA
cd /d "%~dp0"
where pwsh >nul 2>nul
if %ERRORLEVEL%==0 (
  pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\trust-ca.ps1" %*
) else (
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\trust-ca.ps1" %*
)
pause
