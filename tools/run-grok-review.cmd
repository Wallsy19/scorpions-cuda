@echo off
rem Double-click wrapper for run-grok-review.ps1. Bypasses the ExecutionPolicy
rem for this one call; nothing on the system is permanently changed.
setlocal
set "HERE=%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%HERE%run-grok-review.ps1"
if errorlevel 1 pause
endlocal
