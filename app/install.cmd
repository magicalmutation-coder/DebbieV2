@echo off
rem Double-click installer for poweragent / Omon.
rem
rem install.ps1 is the installer, but it is a command-line script: on a fresh unzip
rem you had to know to run it before start-agent.cmd, and its output scrolled past in
rem a window that closed. This wraps it so the other machine is: unzip, double-click
rem this, answer the questions, double-click start-agent.cmd.
rem
rem It is deliberately thin - install.ps1 does the work and stays the source of
rem truth. Anything this wrapper needs to say about the machine (no pwsh) it says
rem and stops, rather than half-installing.
setlocal
cd /d "%~dp0"

echo.
echo   poweragent - first run setup
echo   ===========================
echo.

where pwsh >nul 2>nul
if errorlevel 1 (
  echo   PowerShell 7 ^(pwsh^) is not installed, and this app is written in it.
  echo.
  echo   Install it, then run this again:
  echo     winget install --id Microsoft.PowerShell
  echo.
  echo   ^(Windows PowerShell 5.1 will not do: the app targets 7.x.^)
  echo.
  pause
  exit /b 1
)

echo   This checks the machine, then offers every missing piece in turn -
echo   SQLite, Ollama, Python, Git, the Copilot and WhatsApp bridges, Piper
echo   voice, the scanner tools - and you choose y or n for each.
echo   An unattended machine takes: install.ps1 -All   (everything, no prompts)
echo.
echo   Beginning...
echo.
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1"
if errorlevel 1 (
  echo.
  echo   The setup finished with errors - read the messages above.
  echo   Nothing is half-broken: run this again once the cause is fixed.
  echo.
  pause
  exit /b 1
)

echo.
echo   Setup finished.
echo.
echo   Next:
echo     1. double-click start-agent.cmd to run it (it opens the dashboard)
echo     2. Settings ^> Engines: point Ollama at this machine, or a server on your LAN
echo     3. Settings ^> Voice: "test sound" proves the speakers before you blame the voices
echo     4. anything still missing is listed in Settings ^> Dependencies, one button each
echo.
pause
