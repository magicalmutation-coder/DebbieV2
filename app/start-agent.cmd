@echo off
rem Double-click launcher for poweragent.
rem
rem The app picks its own port: it tries 7795 and walks upwards if that is
rem already taken by another copy, then opens the browser on whichever port it
rem actually got. Pass a port through if you want a specific one:
rem     start-agent.cmd -Port 7800
setlocal
cd /d "%~dp0"

where pwsh >nul 2>nul
if errorlevel 1 (
  echo.
  echo   PowerShell 7 ^(pwsh^) was not found on PATH.
  echo.
  echo   Install it, then run this again:
  echo     winget install --id Microsoft.PowerShell
  echo.
  pause
  exit /b 1
)

if not exist "%~dp0poweragent.psm1" (
  echo.
  echo   poweragent.psm1 is missing from this folder.
  echo   Keep poweragent.ps1, poweragent.psm1 and ui.html together.
  echo.
  pause
  exit /b 1
)

pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0poweragent.ps1" -Open %*
if errorlevel 1 (
  echo.
  echo   The monitor exited with an error. See the message above.
  pause
)
