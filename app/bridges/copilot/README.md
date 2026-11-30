# Copilot bridge (vendored)

This folder is a copy of `C:\Users\use\Windows-Copilot-API` - the
OpenAI-compatible server that talks to Microsoft 365 Copilot through a signed-in
browser session.

It lives here so poweragent can start, watch and stop it like part of itself:
one thing to launch, one place to configure it, one log to read. The code is
unchanged apart from being copied; fixes belong upstream first, then here.

## Why Python

Microsoft's Copilot endpoint is not OpenAI-compatible and is gated by a browser
session token, with its own SignalR protocol. Doing that in PowerShell would
mean reimplementing a browser driver plus the protocol. The bridge is the one
place where Python is the right tool; everything else in poweragent stays
PowerShell.

## Setup (once)

```powershell
pwsh -File .\bridges\copilot\setup.ps1
```

That creates `.venv` here, installs `requirements.txt`, and tells you whether a
Copilot session token is already present. It does **not** sign in: the first
sign-in needs a browser, so run `python -m copilot login` from this folder (or
`refresh-session.bat` in the original project) once, interactively.

Session state lives in a `session\` folder next to the bridge, and it is
git-ignored. Treat it as a password: it is a live Microsoft session.

## Running

Normally you do not run it by hand: Settings → **Copilot** → Enabled +
Start with the dashboard. poweragent starts it on port 8099 (configurable) and
registers it as an OpenAI-compatible engine called `copilot`.

By hand, for debugging:

```powershell
$env:COPILOT_TUI=0; .\.venv\Scripts\python.exe app.py
```

Endpoints: `GET /v1/models`, `POST /v1/chat/completions`, `GET /v1/image`
(image generation comes back on the chat response, not a separate images API).

## Contract with poweragent

- **Port**: `copilot.port` in Settings, default 8099.
- **Python**: `copilot.python` in Settings, else `.venv\Scripts\python.exe`,
  else `python` on PATH.
- **Health**: `GET /v1/models`. Anything else means "starting" or "broken", and
  the reason is in `jobs\copilot-bridge.err.log`.
- **Shutdown**: poweragent stops the pid it started. A bridge started by hand is
  adopted, not killed.
