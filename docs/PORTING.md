# Porting status: Windows → single Linux container

## Module source

`app/modules/*` was synced from poweragent commit **df794ba** (2026-11-30), which
is the other session's papy port: archive, calc, csvjson, db, devutils, notes and
webcrawl are Python apps (each folder carries `app.py`, `module.json` and
`papyapp.py`). Games' watch link was taken too. Local Linux changes to those
files are re-applied after each sync and listed below.

Ported Python modules running in the container: archive, calc, csvjson, daybook,
db, devutils, invest-lab, notes, ops, pensive, rss, tank, watchtower, weather,
webcrawl.

This file is the work ledger. Each Windows-specific call site is listed with
its disposition. Update it in the same change that touches the call site.

## Already fine on Linux

- `agent/58-store.ps1` — `Get-SqliteExe` prefers the vendored `sqlite3.exe`, but
  falls back to `sqlite3` on PATH. The apt package supplies it. **No change.**
- `sandbox.psm1` — `Start-SandboxedProcess` uses the current process path before
  the `pwsh.exe` fallback, so it resolves to the real `pwsh`. **No change.**
- `HttpListener` — works in .NET on Linux; the `netsh http add urlacl` step is
  Windows-only and should be guarded.
- PowerShell language itself — app requires PS7, already cross-platform.

## To port

| Site | Issue | Plan / status |
|---|---|---|
| `agent/50-system.ps1`, `core/40-hardware.ps1` | 4× `Get-CimInstance Win32_*` | `linux-compat.psm1` shims reading `/proc`, `df`, `/proc/stat` — **done** |
| `poweragent.ps1` line 118 | `Get-CimInstance Win32_Process` | same shim — **done** |
| `modules/eventlog` | `Get-WinEvent` | stub returning empty with an explanatory message — **done** (shim) |
| `modules/games/games.psm1`, `import-atlas.ps1` | hardcoded `vendor\sqlite\sqlite3.exe` | fall back to `sqlite3` on PATH — **done** |
| all `$env:TEMP` call sites | unset in Linux containers | entrypoint sets `TEMP`/`TMP`/`TMPDIR` to `/tmp` — **done** |
| `agent/deps.psm1` | `Get-NetTCPConnection` | shim over `ss -ltnp` — **done** |
| `bridges.psm1` | `Test-NetConnection -InformationLevel Quiet` | shim using `TcpClient` — **done** |
| `modules/browser/cdp.psm1`, `agent/67-research.ps1` | hardcoded `msedge.exe` paths under `$env:ProgramFiles` | Chromium/Chrome from PATH first, Windows paths after — **done** |
| `poweragent.ps1` | `netsh http add urlacl` hint | guarded with `$IsWindows` — **done** |
| `core/88-auth-users.ps1` | `WindowsIdentity` | guarded with `$IsWindows`, else `$env:USER` — **done** |
| `core/90-auth.ps1` | `$PSHOME\pwsh.exe`, `-WindowStyle Normal` | PATH-aware, Windows-style arg removed — **done** |
| `agent/45-shell-net.ps1` | `Docker Desktop.exe`, `C:\work`, `WDAGUtilityAccount` | `shell_sandbox` uses `docker` on PATH; `shell_winbox` disabled — pending |
| voice/TTS | Windows voices + `.venv-piper` (Windows venv) | Linux Piper install + voice download at build/run — pending |
| routines/scheduling | `schtasks` | systemd/cron equivalent or in-container scheduler — pending |
| toasts | Windows notification APIs | no-op / log-only — pending |
| settings | `ollamamon.settings.json` contained API keys, a password and a TOTP secret | scrubbed; keys cleared at startup unless supplied — **done** |
| `users.json` | password hash, salt and TOTP secret | emptied; V2 requires creating users — **done** |
| `app/bridges/copilot/session` | full Windows Edge profile with cookies | removed from repo; session comes from the Docker volume — **done** |

## Container-specific fixes

| Issue | Fix |
|---|---|
| `$env:TEMP` unset on Linux | entrypoint exports `TEMP`/`TMP`/`TMPDIR` |
| Playwright browser build missing | `python -m playwright install chromium` in the image |
| Ollama used to be a second service | Ollama runtime is copied from the official image into this one; models live in `/data/ollama/models` |
| Ollama could not find its runners | binary must be `/usr/bin/ollama` so it resolves `/usr/lib/ollama`; CUDA/ROCm trees trimmed, CPU + Vulkan kept |
| App read `engine.ollamaHost` as `127.0.0.1` | `apply-env.py` writes both `hosts.ollama` and `config["engine.ollamaHost"]` from `PA_OLLAMA_HOST` |
| `sqlite3` vendored binary absent | `games.psm1` and `import-atlas.ps1` fall back to PATH |
| `python-apps.psm1` looked for `python.exe` | Linux branch resolves `python3`; image also symlinks `python` |
| `taskkill` / `Win32_Process` in app reaping | Linux branch scans `/proc` and uses `kill -9` |
| `Start-Process -WindowStyle` in app launch | argument removed (invalid on Linux) |
| `PYTHONPATH` joined with `;` | `:` on Linux |
| Copilot sign-in needs a display | Xvfb + x11vnc + noVNC, started by the Settings > Copilot "connect" button and stopped by a watcher when the sign-in finishes. `PA_VNC=0` normally, so port 6080 is closed. |
| `bridges.psm1` probed `$env:ProgramFiles` / `$env:LOCALAPPDATA` | Linux branch resolves `python3` and Playwright's Chromium under `PLAYWRIGHT_BROWSERS_PATH` |
| Bridge ran from an older extracted copy | runs `app/bridges/copilot` (the current one: cached token → HTTP refresh → headless profile → interactive login) |
| `graph.psm1` / `profile.psm1` used DPAPI | `secrets.psm1`: DPAPI on Windows (same base64 format), AES-256-GCM on Linux with `data/secrets.key` (0600, inside the volume). Verified round-trip through both modules. |
| M365 device code refused | Was `AADSTS70002` on the confidential client. Fixed by registering **PowerAgent Public** (`caf92bad-…`, no secret, public client flows) and pointing `graph.clientId` at it with `graph.clientSecret` empty. |
| Device-code pending lost between requests | The pending state was in-memory; handlers run in different worker runspaces. Now persisted to `jobs/graph-pending.json` (the same file the auth-code flow uses). |
| Device token exchange used the wrong authority | `Complete-GraphDeviceCode` now exchanges at `$script:GraphAuthority` (the endpoint that issued the code), so a personal account's `/consumers` grant is not sent to `/common`. |
| Public client inherited the old client secret | `Save-GraphTokenStore` only carries a secret forward when the client id is unchanged. |
| M365 session migrated | `scripts/migrate-graph-token.ps1` decrypts the Windows DPAPI refresh token and re-encrypts it with the volume key. Done for `you@example.com`; `/api/modules/graph/me` returns the real profile. |

## M365 / Copilot session notes

- Graph now signs in with **device code** against `PowerAgent Public` (public
  client, no secret): Settings → Microsoft 365 → connect shows a code, the
  operator enters it at `microsoft.com/device`. No browser in the container.
  The refresh token renews over plain HTTP; verified across a restart.
- The old confidential registration (`5a87e8dd-…`) is no longer used. The token
  migration script remains as a fallback for an existing Windows session.
- Both the Windows install and the container can hold a copy of the same
  refresh token. Microsoft may rotate it; if one side stops refreshing, copy a
  fresh token across again. Do not run both against the same account long-term
  if you see unexpected sign-outs.

## Deliberately out of scope

- **Windows Sandbox tool (`shell_winbox`)** — needs Hyper-V and a Windows
  kernel. Cannot exist in this container. `shell_sandbox` remains available.
- **Windows event log as a first-class source** — replace with journal files or
  accept that V2 runs on Linux where that log does not exist.
