@echo off
rem The everything-installer for poweragent / Omon.
rem
rem Same as install.cmd, plus the optional extras: pdftotext and nuclei (-Tools),
rem Piper speech (-Voice) and the WhatsApp bridge autostart (-Autostart). No
rem prompts. Run it in the unzipped folder, then double-click start-agent.cmd.
setlocal
cd /d "%~dp0"

echo.
echo   poweragent - full install (everything)
echo   ======================================
echo.

where pwsh >nul 2>nul
if errorlevel 1 (
  echo   PowerShell 7 ^(pwsh^) is not installed.
  echo   Install the MSI that came on the share:
  echo     PowerShell-7.6.6-win-x64.msi
  echo   ...or: winget install --id Microsoft.PowerShell
  echo.
  pause
  exit /b 1
)

echo   Installing everything: SQLite, Ollama, Python, both bridges, the extras
echo   (pdftotext, nuclei), Piper voice, WhatsApp autostart.
echo   This downloads from the internet and can take a while.
echo.
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" -All
if errorlevel 1 (
  echo.
  echo   The setup finished with errors - read the messages above.
  echo   Nothing is half-broken: run this again once the cause is fixed.
)
echo.
echo   Next: double-click start-agent.cmd ^(it opens the dashboard^).
echo.
pause
