@echo off
rem Launcher for whisper-serve.py. Copy to the per-user Startup folder
rem (%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\) so the
rem transcriber survives logoff/reboot without a scheduled task.
rem %HERE% must be the folder that contains .venv and whisper-serve.py.
set HERE=%~dp0
set PATH=%HERE%.venv\Lib\site-packages\nvidia\cublas\bin;%HERE%.venv\Lib\site-packages\nvidia\cudnn\bin;%PATH%
cd /d %HERE%
start "" /b cmd /c ".venv\Scripts\pythonw.exe whisper-serve.py >> serve.log 2>&1"
