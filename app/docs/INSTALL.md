# Installing the character / poweragent on another machine

Short version: **unzip, `install.cmd`, `start-agent.cmd`.** Everything else is
created on first run.

## From the packaged zip (no git, no terminal)

```
Expand-Archive poweragent-<hash>-<date>.zip -DestinationPath D:\apps\poweragent
```

then in that folder **double-click `install.cmd`** and, when it finishes,
**double-click `start-agent.cmd`**. `install.cmd` is a thin wrapper around
`install.ps1`: it checks for PowerShell 7, shows what is already present, and
installs the missing pieces (SQLite, Ollama, the Copilot and WhatsApp bridge venvs)
without closing the window before you can read it. It stops with a plain message if
`pwsh` is missing rather than half-installing.

Piper voices are **not** installed by that wrapper - it is a separate ~170 MB
download - so if the machine should talk:

```
pwsh -File .\install.ps1 -Voice
```

### The package is signed

Every build writes two files beside the zip: **`.sha256`** (the hash) and **`.sig`**
(an HMAC of that hash with this machine's `packaging.key`). They prove different
things, and it is worth knowing which:

```
pwsh -File .\verify-package.ps1 -Zip .\poweragent-<hash>-<date>.zip
```

- **the hash** matches the bytes - catches a truncated or corrupted download. Anyone
  can produce a hash, so it says nothing about who built it;
- **the signature** matches *this machine's* key - only a build here can produce it.
  The key is generated on first build, git-ignored, and never travels, so on the other
  machine you can only check the hash; that is still the check that matters for a
  copy that crossed a network.

## From git (or if you prefer the terminal)

```powershell
git clone https://github.com/magicalmutation-coder/Omon.git
cd Omon
pwsh -File .\install.ps1            # folders + a default settings file
.\start-agent.cmd                   # or: pwsh -File .\poweragent.ps1 -Open
```

`install.ps1` on its own only creates the folders and a default settings file; add
`-Deps` for the tools, `-Bridge` for the bridge venvs, `-Voice` for Piper, `-Check`
to report without changing anything, and `-Autostart` to start the WhatsApp bridge at
logon. `-Tools` adds pdftotext and nuclei.

## Reaching it from another device (Tailscale)

Two ways. The first needs no configuration at all, and is the one to use: the app
has no port forwarding and no TLS of its own, so put the machine on a tailnet and
let Tailscale terminate the certificate.

```powershell
tailscale serve --bg 7795          # https://<machine>.<tailnet>.ts.net/ -> 127.0.0.1:7795
tailscale serve status             # what is being proxied
tailscale serve --https=443 off    # undo it
```

That gives real TLS from a public CA, keeps the app on loopback (nothing new is
listening on a LAN interface), needs no `netsh http add urlacl`, and survives a
reboot because tailscaled owns the config. **Turn on HTTPS certificates for the
tailnet first** (admin console -> DNS -> HTTPS certificates); without it
`tailscale serve` refuses and prints the link to that page.

The second way binds the app to the network yourself:

```powershell
pwsh -File .\poweragent.ps1 -BindAddress 0.0.0.0
```

A non-loopback bind needs a one-off `netsh http add urlacl` as administrator, and
it serves plain http, so use it only inside a tailnet.

**Either way, create a user first**, because a remote browser always signs in
however the settings look:

1. On the machine itself, open **Settings > Security** and add a user (10+ character
   password).
2. Press **set up authenticator**, add the secret or the `otpauth://` URI to an
   authenticator app, and confirm with a six-digit code.
3. From the other device, open `https://<machine>.<tailnet>.ts.net/` (or
   `http://<tailscale-name>:7795/` if you bound it yourself) and sign in with the
   user, the password and the code.

Notes that matter:

- **A local browser skips sign-in** (`auth.localOpen`, default on). Remote never does.
  Turning it off makes loopback sign in too - and if you have no user yet, the app
  keeps loopback open anyway, because that is the only way back in.
- **A request that arrives through `tailscale serve` counts as remote.** The proxy
  connects to the app over loopback, so the app reads `X-Forwarded-For` - but only
  from a loopback peer, which is what stops a direct connection from claiming to be
  local by sending the header itself. Before this was fixed (2026-11-24) the tailnet
  name handed every visitor the operator identity with no sign-in. **Settings >
  Security** now shows `via <address> over https` when you arrive through a proxy.
- Over the proxy the session cookie is marked **`Secure`** and the app sends
  `Strict-Transport-Security`, so a browser that has once used the https name will
  not fall back to http.
- Five wrong passwords locks that user name for five minutes.
- `users.json` holds the password hashes, the TOTP secrets and the session-signing
  key. It is a credential store: never commit it, never copy it to a machine you do
  not trust, and delete it to reset every sign-in.
- The shared token still works for scripts (`Authorization: Bearer …`, printed in the
  console when auth is on). It is a key, not a person.

Open the dashboard, go to **Settings → Engines**, point the Ollama and LM Studio
addresses at whatever that machine runs. **Apps → Help** explains the rest from
inside the app.

## Guests without the agent

A person with no poweragent install joins a table by opening the seat's invite link:

```
https://your-host.tailnet.ts.net/play/?table=24&key=<seat key>
```

That is the guest client: one table, one seat, no account. It is a PWA - Android and
iPhone can add it to the home screen over the TLS domain - and the Android shell in
`mobile\android` wraps the same page if you want an APK.

**For a guest outside the house the address must be reachable from the internet, and
`agent.example.com` is not.** Verified 2026-11-29: that name resolves to the public
IP `203.0.113.10`, but a TCP connect to `:443` times out from Switzerland, Italy and
Iran, so anyone given that link just sees a spinner. Nothing is wrong with Caddy - it
serves `https://agent.example.com/play/` correctly from inside the LAN, and the
tablet proves it - but no port forward exists, and the address is in the house's
certificate rather than on the wire.

`tailscale serve` does **not** fix this either: it is tailnet-only, so a guest without
Tailscale cannot open it. **`tailscale funnel` is the public path**, and it was
switched on for this:

```powershell
tailscale funnel --bg 7795        # https://<machine>.<tailnet>.ts.net/ -> 127.0.0.1:7795
tailscale funnel status           # Funnel on / Serve on
tailscale funnel --https=443 off  # back to tailnet-only
```

Then set **Settings > Games > Address guests use for invites** to
`https://your-host.tailnet.ts.net`, and the invite links and their QR codes switch
to it. Verified from Israel, India and Iran: `/play/` answers `200`, a seat link loads
that table as that seat, and an unauthenticated `/api/modules/games` still answers
`403`.

- **Inside the house** the domain resolves to this machine (split DNS) and the URL
  works as it is; a bare `http://192.168…:7795/play/` works but cannot be installed.
- **From outside** the funnel name is the one to hand out (above). Opening ports 80 and
  443 to this machine instead would also work, but it is not open today and the funnel
  needs no router change. **The funnel publishes the dashboard login page as well as
  `/play/`**: the app is token- and password-gated, `/play/` needs a valid invite key,
  guest calls are rate limited (120/min per key, 400/min per IP), and nothing
  unauthenticated reaches the API. Turn it off with `tailscale funnel --https=443 off`
  when no guest is playing if that trade is not wanted.
- **No key, no table.** The list, invite links, creating tables, group binding and
  the tick are host-only; a seat key opens its own table and nothing else.

`docs\PLAY.md` covers the guest flow, the Android build and its Xiaomi "Install via
USB" caveat. `tools\test-guest.ps1 -Base http://192.168.123.132:7795` checks the whole
contract from a non-loopback address.

## What is not in the repo (and must not be)

| Not in git | Why | How it comes back |
|---|---|---|
| `ollamamon.settings.json` | every secret: provider API keys, SMTP/IMAP passwords, WhatsApp bridge password, auth token | created by `install.ps1`, filled in on the Settings tab |
| `mcp.json` | MCP servers can carry tokens | written when you add a server in the MCP editor |
| `bridges/copilot/session/` | a **live Microsoft session** - treat it as a password | `bridges\copilot\setup.ps1 -SignIn` on that machine |
| `bridges/copilot/.venv/` | 100+ MB of wheels, machine-specific | created by the same setup script |
| `bridges/whatsapp/session/` | a **linked WhatsApp device** - it can read and send as that account | scan the QR on the `/whatsapp` page once |
| `bridges/whatsapp/.venv/` | the bridge's Python wheels, machine-specific | `bridges\whatsapp\setup.ps1` |
| `jobs/`, `workspace/`, `notes/`, `inbox/` | your transcripts, files and notes | start empty |

`jobs\whatsapp.db` and `jobs\contacts.db` hold the WhatsApp archive and the merged
address book. They are inside `jobs\`, so they travel only with `-IncludeHistory`,
and they are cleared when the device is unlinked.

Copying the settings file to a new machine is allowed but usually wrong: the
engine addresses, key paths and auth token belong to that machine, not this one.

## Carrying it on a USB stick or to a machine with no git

```powershell
pwsh -File .\portable.ps1 -Export D:\drop\poweragent.zip
# ...on the other machine, in an empty folder:
pwsh -File .\portable.ps1 -Import D:\drop\poweragent.zip -Destination D:\apps\poweragent
pwsh -File .\install.ps1
```

The pack is the app itself (94 files, about 0.3 MB including the Copilot
bridge). `assets\` travels with it (`$includeDirs` in `portable.ps1`), because
every module page links `/assets/theme.css` instead of carrying its own copy of
the colour tokens; a package without it installs and then looks wrong rather
than failing. Add the data you want to keep:

| Flag | Brings | Size in practice |
|---|---|---|
| `-IncludeHistory` | `jobs\` - transcripts, audit log, session library | tens of MB after a few hundred runs |
| `-IncludeWorkspace` | `workspace\` - files the agent made, including `.trash` | depends on the projects |
| `-IncludeNotes` | `notes\` - the notebook | tiny |

Never in the pack, on export **or** import: `ollamamon.settings.json`,
`mcp.json`, `creds.env`, `bridges\copilot\session`, `bridges\whatsapp\session`,
`.venv`, `.git`. An import skips a settings file even if someone hand-edited one
into the zip.

## Checking and installing dependencies

```powershell
pwsh -File .\install.ps1 -Check          # what is missing, changes nothing
pwsh -File .\install.ps1 -Deps           # SQLite, Ollama and Python
pwsh -File .\install.ps1 -Deps -Bridge   # then build the Copilot and WhatsApp venvs
```

**A guided run also asks where the models come from** - **local**, **online** or
**hybrid** - and, for online or hybrid, which provider. It then adds that provider
and fills **Models by task** from its catalogue, so the first run has working
seats instead of a blank page:

```powershell
pwsh -File .\configure-models.ps1        # the same questions, askable on their own
pwsh -File .\configure-models.ps1 -Mode online -Provider ollama-cloud -Key <key>
```

`configure-models.ps1` is separate from `install.ps1` on purpose: it is the thing
to re-run on a second machine, or to point this one at another machine's Ollama
(`-Provider ollama-lan`). Unattended installs (`-Yes`, `-All`) skip the questions.
"Cheap but usable" is the rule it applies - `deepseek-v4.1-flash` for tool work and
talk, `kimi-k2.7-code` for coding, `gemma4:31b` for images - not the top tier.

`deps.ps1` does the work: **SQLite** (the run index), **Ollama** (a local model
server) and **Python** (the bridges) are required, Git only for history.
SQLite is a pinned download into `vendor\sqlite\sqlite3.exe` - there is no
trustworthy winget package for the command-line tools - and Python and Ollama come
from winget. Nothing is installed silently.

**A machine without winget still gets Python and ffmpeg.** A stripped Windows
image, or a Server SKU without App Installer, has no `winget` to ask. In that case
`deps.ps1` fetches Python from the newest 3.12 build at python.org (silent
per-user install, added to PATH) and ffmpeg from gyan.dev's essentials zip (kept in
`vendor\ffmpeg\` and added to the user PATH). Git and Edge have no first-party
silent download, so they are reported as missing rather than half-installed. The
guided run prints a note before asking, so the questions are not misleading.

**Weather and Satellites need no key at all.** They call Open-Meteo, RainViewer,
NASA GIBS and Celestrak from the app server, and draw tiles in the page; the only
requirement is internet access from the machine running poweragent. Their map
libraries ship in `modules\weather\vendor` and `modules\satellite\vendor`, so an
offline machine still renders the page (without tiles). Settings > Weather holds the
point, and Settings > Satellites the group and observer.

**Python apps install their own dependencies.** A module with
`"runtime": "python"` and a `requirements.txt` (Dawn is the first) shows
**Install** on its Apps card; that press creates `modules\<name>\.venv` and
pip-installs - nothing is downloaded at boot. The app then runs on loopback and
is reached through `/api/py/<name>/`. Dawn's discovery needs `nmap` on PATH;
Metasploit (`msfrpcd`) is optional, so scans and reports still work without it.

**Caddy is not in the zip.** The HTTPS app ships its source; the **Install**
button in Settings > TLS and HTTPS (or on `/tls`) downloads `caddy.exe` into
`modules\tls\bin` and the ACME account key/certificates stay in
`modules\tls\data`. Both are git-ignored and excluded from packages. On a fresh
device the panel says **Caddy not installed** and offers the button.

The WhatsApp bridge is optional and has its own environment (the vendored runtime
has no pip, and WhatsApp does not need Copilot's packages):

```powershell
pwsh -File .\bridges\whatsapp\setup.ps1     # venv + fastapi, uvicorn, segno, neonize
pwsh -File .\autostart.ps1 -Install         # start it at every logon (recommended)
```

Then open **Apps → WhatsApp**, press start and scan the QR from *Settings → Linked
devices → Link a device*. The device appears as **PowerAgent**; the name is set at
pairing, so changing it later means unlink and scan again.

Media needs two optional pieces beyond that:

- **Listening to voice notes** is built in: `requirements.txt` includes faster-whisper, and
  the first note downloads a 141 MB `base.en` model into `workspace\models\whisper`
  (git-ignored). Nothing leaves the machine. Turn it off with Settings → WhatsApp →
  *Transcribe voice notes*.
- **Sending** a voice note needs `ffprobe`, which neonize uses for the duration:
  `winget install Gyan.FFmpeg`, then reopen the dashboard. Images and documents do not.

`autostart.ps1` registers a **per-user** scheduled task, not a service - the bridge
reads a session file in this checkout and is useless as SYSTEM. `-Status` shows the last
run and its result, `-Remove` takes it out. `start-whatsapp.ps1` is safe to run by hand
or from another timer: it exits when the port is already listening.

The package already contains `vendor\sqlite\sqlite3.exe`, so on another machine
`-Deps` only has to do the winget parts (unless that machine needs a newer tool).

## Building the package you carry

```powershell
pwsh -File .\build-package.ps1
```

It checks the required files, runs `test-agent.ps1`, and writes
`dist\poweragent-<version>-<date>.zip` (about 2 MB, no secrets). `-SkipTests`
skips the slow check. `dist\` is git-ignored: the package is an artefact, not
source.

Build from a **clean tree**: the zip is made from the working copy, not from
`HEAD`, so an uncommitted edit ships and the version stamp names a commit that
does not contain it. `build-package.ps1` warns, and lists the files, when the
tree is dirty — it does not stop, because packaging work in progress is
sometimes exactly what you want.

### Publishing the package to the store repository

A machine should be able to get the application from the store without cloning the
source. `scripts\mirror-app-to-store.ps1` builds the package and copies it into the
store checkout, where it can be pulled by anyone:

```powershell
pwsh -File .\scripts\mirror-app-to-store.ps1                 # build + copy, nothing committed
pwsh -File .\scripts\mirror-app-to-store.ps1 -Commit         # commit in the store repo
pwsh -File .\scripts\mirror-app-to-store.ps1 -Commit -Push  # publish it
```

It lands in `<store>\poweragent\`:

| file | what it is |
|---|---|
| `poweragent-latest.zip` | the package a machine downloads |
| `release.json` | version, commit, sha256, size, and the `withhold` list |
| `history\` | the last five packages, for going back |
| `README.md` | install and update instructions for whoever finds the folder |

It **withholds Dawn and the game packs by name** (and anything whose `module.json`
says `"noPublish": true`), and the package never contains the settings file,
`mcp.json`, `creds.env`, `jobs\`, `workspace\`, `notes\`, `data\store\` or either
bridge session. The store's own page does not list `poweragent\` as an app: it has
no `module.json`, so it is a release folder, not a feature.

Nothing is committed without `-Commit`, and nothing is pushed without `-Push`.

The same package can also be updated from the app: **Settings > Updates** shows the
current commit, asks git whether a newer one exists, and has one button. A pull only
happens on a clean tree, and the restart waits until no job is running.

## Requirements

- **PowerShell 7+** (`winget install --id Microsoft.PowerShell`)
- **SQLite 3** - `vendor\sqlite\sqlite3.exe`, installed by `-Deps` if it is missing.
  The dashboard runs without it (it lists runs by reading the transcripts), but the
  run list is slower; `GET /api/agent` reports `store.ok: false` when it is absent.
- **A model server**: Ollama (`winget install --id Ollama.Ollama`) or LM Studio.
  The dashboard starts fine without one; it just shows the engine offline.
- **Git** only to clone; the app itself never needs it.
- **Python 3.10+** for the Copilot bridge (installed by `-Deps`).

## Self-contained (no Python installed)

Build the runtime once, then ship it:

```powershell
pwsh -File .\build-runtime.ps1                  # vendor\python, ~155 MB
pwsh -File .\build-package.ps1 -SelfContained    # dist\...-selfcontained.zip
```

That zip contains its own interpreter and the bridge's packages, so
`install.ps1 -Check` reports `Python 3 (Copilot bridge, bundled)` and nothing has
to be installed. The ordinary package is unchanged (about 2 MB) and still uses a
Python you install yourself; this one is for machines you do not want to touch.

`vendor\python` is git-ignored - it is third-party binaries, rebuilt on demand.
`build-runtime.ps1 -Check` reports what is there without changing anything.

## Copilot (optional, needs Python)

```powershell
pwsh -File .\bridges\copilot\setup.ps1            # venv + requirements + a browser
pwsh -File .\install.ps1 -Deps -Bridge            # same thing, from the app root
```

Then **Settings → Copilot → Enable**, *Start with the dashboard*, and press
**sign in**. The bridge listens on 8099 (configurable) and registers itself as the
engine `copilot`. Without a session it refuses to start and says so, because its
first run would otherwise open a browser and wait forever.

**The sign-in uses Edge**, which ships with Windows, so there is no 150 MB
Chromium download. `setup.ps1` only runs `playwright install chromium` when Edge
is missing. Set `COPILOT_BROWSER_CHANNEL=bundled` to force the bundled browser.

If it does not work, the window now keeps its reason: `signin.ps1` writes
`session\signin.log` and `session\signin-state.json`, and Settings shows both under
the button. The one-line version:

```powershell
pwsh -File .\bridges\copilot\signin.ps1 -Check    # python, packages, browser, token
pwsh -File .\bridges\copilot\signin.ps1          # the same thing the button runs
```

**If the sign-in log says `No module named copilot`:** that was a bug in older
copies. `python -m copilot login` cannot work under the bundled interpreter (an
embeddable Python does not put the current directory on `sys.path`), so the
sign-in now runs `bridges\copilot\login.py`, which inserts its own directory.
Check it in one line, then copy the new `login.py` and `signin.ps1` if you are
patching a machine by hand:

```powershell
.\vendor\python\python.exe .\bridges\copilot\login.py --check
```

A `session\profile` copied from another machine is useless (Chromium cookies are
encrypted with that machine's key); delete it and sign in again, which makes a
fresh one.

Already signed in somewhere else? Copy the token instead of signing in again:

```powershell
pwsh -File .\bridges\copilot\setup.ps1 -FromSession 'D:\old\poweragent\bridges\copilot\session'
```

The bridge is vendored from
[Windows-Copilot-API](https://github.com/magicalmutation-coder/Windows-Copilot-API)
and is the only Python in the project. It does the Microsoft protocol; everything
else is PowerShell.

## Notes (no new dependency)

`modules\notes` is the shared notebook: markdown files in `notes\` at the app root,
which the page and the agent both edit. Nothing to install - the folder is created on
first use, and `-IncludeNotes` in `portable.ps1` copies it when you move machines.

- The **Notes** tab lists them newest first, searches **inside** the files (the
  route reads each note and returns the matching line as a snippet), autosaves,
  deletes to `workspace\.trash\notes`, and previews the markdown.
- The agent gets `note_list`, `note_read`, `note_write` and `note_append`, so
  "write that down in the notebook" is a real instruction.
- A note's title is its first `# ` heading; the filename is the slug, sanitised so a
  model cannot aim one at `..\poweragent.ps1`.

**Two packaging traps, both fixed on 2026-11-20** - worth knowing because they look
like "the feature works here but not on the other machine":

- `.gitignore` must anchor the runtime folder as `/notes/`. A bare `notes/` also
  matches `modules\notes\` and silently kept the whole module out of git.
- `portable.ps1` must not list `\notes\` in `$neverPaths` for the same reason - its
  match is a substring, so `\modules\notes\` was excluded from **every package**.
  The runtime folders (`jobs\`, `workspace\`, `notes\`) are now handled only by the
  anchored opt-in checks in `Test-Allowed`, which also makes `-IncludeHistory`,
  `-IncludeWorkspace` and `-IncludeNotes` actually work (they were unreachable
  before, because a substring exclusion returned false first).

If the notebook opens on one machine and not another, check those two rules first:
`Get-Content .gitignore | Select-String notes` and
`Select-String portable.ps1 -Pattern neverPaths`.

## Browser (no new dependency)

`modules\browser` drives **Microsoft Edge**, which is part of Windows 10/11, over
the Chrome DevTools Protocol. There is nothing to install and no Python: if Edge
is on the machine, the agent gets `browser_open`, `browser_click`, `browser_fill`,
`browser_screenshot` and the rest.

It keeps its own profile in `workspace\.browser\profile`, so it never sees your
logged-in sessions - and Edge 136+ requires that separate profile before it will
allow debugging at all.

If a browser tool says Edge was not found, install it (`winget install
Microsoft.Edge`) or point `browser.port` at an already-running debuggable browser.
`install.ps1 -Check` lists Edge with the other dependencies. The whole path can be
checked offline:

```powershell
pwsh -File .\diag\browser.ps1
```

## Sandboxed shells (optional)

`shell` runs as you. Two optional tools give a real boundary, and both are
external — the package never installs or enables them.

### `shell_winbox` — Windows Sandbox

Windows Pro/Enterprise only, and it needs a reboot:

```powershell
# in an ADMIN PowerShell
Enable-WindowsOptionalFeature -Online -FeatureName Containers-DisposableClientVM -All
```

Then reboot. `install.ps1 -Check` reports whether the feature is on. The tool
boots a disposable VM (20–45 s per call), maps the workspace at `C:\work`, and
has no network by default.

### `shell_sandbox` — Docker

Install Docker Desktop and leave it running:

```powershell
winget install --id Docker.DockerDesktop
```

`install.ps1 -Check` reports whether the engine answers. The tool runs POSIX `sh`
in a container with only the workspace mounted at `/work`, no network by default
and all capabilities dropped. It is **not** PowerShell.

Both are configured in Settings > Sandbox. Neither ships in the zip; on a machine
without them the tools say so, and `shell` keeps working.

## Network tools (optional)

`modules\netstack` gives the agent `dns_lookup`, `dns_reverse`, `whois_lookup`,
`tls_cert`, `http_head`, `traceroute` and `nmap_scan`. Only nmap is external:

```powershell
winget install --id Insecure.Nmap
```

Everything else uses Windows built-ins (`.NET` sockets, `Resolve-DnsName`,
`tracert`), so it works on a fresh machine with nothing installed. `nmap_scan`
uses TCP connect scans (`-sT`), which need no admin and no Npcap driver; SYN and
OS scans do, and are deliberately not used. `install.ps1 -Check` reports whether
nmap is present, and the tool says the same thing when it is not.

`vuln_scan` (module `vulnscan`) uses the same nmap. With the **scope guard off**
(the default) it scans any host or network with no allowlist; turn the guard **on**
in **Settings > Vulnerability scan** and list the devices it may touch to restrict
it - that allowlist is the safety model when the guard is on.
Two optional extras make it stronger, and neither is required:

```powershell
# nuclei: template checks (the installer downloads the official release)
pwsh -File .\install.ps1 -Tools

# or by hand: https://github.com/projectdiscovery/nuclei/releases
#   -> %LOCALAPPDATA%\Programs\nuclei\nuclei.exe
```

The pack it runs is `vendor\nuclei-templates` (four starter templates: exposed
`.env`, exposed `.git`, Spring Actuator, directory listing). With nuclei absent
the scan says so and runs everything else; nothing is silently skipped. `Settings > Vulnerability scan > Try default credentials`
is a separate opt-in: a handful of well-known HTTP Basic pairs and anonymous
FTP, one attempt each - a login attempt, not a dictionary.

## Documents (optional)

`modules\docs` reads `.docx`, `.xlsx`, `.pptx`, `.odt/.ods/.odp` and plain text
with nothing installed (they are ZIP + XML). PDF is the one format that wants a
real parser:

```powershell
winget install --id oschwartz10612.Poppler    # pdftotext
```

Without it, `doc_read` uses a built-in FlateDecode extractor, which handles
simple PDFs but not embedded subset-font encodings. `install.ps1 -Check` reports
which path is available. `image_resize` uses `System.Drawing` and needs nothing.

## Moving an existing install

Copy these if you want the history and the notes to come along:

```
jobs\            run transcripts + audit log + library.json
workspace\       the agent's files
notes\           the notebook
```

Do **not** copy `ollamamon.settings.json` between machines unless you know every
key in it belongs there. The Settings tab is generated, so re-entering it takes a
couple of minutes.

## Checking it works

```powershell
pwsh -File .\test-agent.ps1
```

36 checks: page, SSE, chat, agent API, sandbox, config, engine switching, MCP, graph scopes,
job lifecycle and refiling a run's project. It starts its own instance on 7791, so
it does not disturb a running dashboard.

## Ports and firewall

The dashboard binds `127.0.0.1:7795` by default and walks upwards if that is
taken. For another machine to reach it:

```powershell
pwsh -File .\poweragent.ps1 -BindAddress 0.0.0.0   # token generated and printed
```

That needs a one-off URL reservation (the app prints the exact `netsh` line) and
an auth token, because it exposes an unguarded shell to the LAN.

## Adding MCP servers

**Settings → MCP** (the editor card) writes `mcp.json` with the same shape
opencode uses, so an existing config can be pasted in. Nothing is installed by the
app; the server command is whatever you would run by hand.
