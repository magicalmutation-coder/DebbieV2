# Handoff — 2026-11-29 (late evening)

Written at the end of a long session that moved six apps to Python, fixed the run list and
added subscriptions. Read this first; it is the state, not the history.

## Where the machine is

- The dashboard is running. **The port is whatever `jobs\server.port` says** - it is 7795
  now, bound `0.0.0.0`. **LAN access is fully configured**: the `http://+:7795/` URL
  reservation exists, the firewall rule "PowerAgent dashboard 7795" (Inbound, TCP 7795,
  Domain/Private) was added at 21:0x, and a request to the LAN or Tailscale address answers
  **401** - which is the proof the path works and the auth gate is doing its job (loopback
  is exempt, remote is not). `tools\enable-lan.ps1` now reports "nothing to change".
- **WhatsApp is linked** (state `ready`, `447700900000`, 12 chats, 6196 messages,
  `readyAt` ~20:16) - the QR step is done. 875 stored messages are `[unsupported message]`
  and only 3 kept their bytes, so `repair` cannot recover the rest.
- **Voice is working and can be sent as a voice note**: Piper runtime `ok` (python 3.13.14,
  7 voices), `/api/speak` spoke 121 characters in 6.6 s to a valid 305 KB WAV, and
  `wa_send_voice` (new) + `POST /api/modules/whatsapp/send-voice` speak, transcode to
  OGG/Opus and send a push-to-talk note. Two were sent to the operator's own number
  (28,927 and 37,887 bytes; DB rows `[voice note]`) - the chat is `447700900000`.
- **A chat can answer by voice**: per-chat `voice` flag (the flags row, `POST chat-flags
  {voice}`). **The operator's own chat is marked voice=1**, so agent replies to it arrive
  spoken. `Send-WaTextOrVoice` is the single decision point (`wa_send`, `wa_draft_save`,
  `POST send`); a voice chat is **not drafted** - spoken and sent at once, because the
  bridge is Python with no Piper and its auto-send timer would post the text. Verified both
  ways: voice on -> "sent a voice note with en_GB-alan-medium (24751 bytes) ... (voice
  chat)"; voice off -> plain text (41 chars). The `wa_draft_save` branch uses the same
  helper but has not yet been exercised by an agent run.
- **The agent knows it can speak and see**: the default system prompt now has a
  "WhatsApp, images and voice" block (verified against a loaded module), and the
  WhatsApp module's `guidance` is injected into INSTALLED APPS (also verified). A run is
  told that `[image: ...]` is what the picture shows, that voice notes are transcribed,
  that `wa_send_voice` exists and that a voice-marked chat answers by speech.
- **Image understanding is automatic**: `wa_read`, `wa_reply_context` and
  `GET messages?describe=1` call `Get-WaMediaAbout`, which uses
  `POST /api/vision` (`core\79-vision.ps1`) and caches the sentence in `messages.about`
  via the bridge's `POST /message/about`. Seat: `model.vision` when set, else an installed
  vision model (`gemma4:12b` auto-picked here), else the chat model. Verified: first
  description 1.5 s, cached second read 0.11 s, audio skipped, failure leaves the path.
- **`calc`, `csvjson`, `devutils`, `db`, `archive`, `webcrawl` and `notes` are Python now**
  (2026-11-30): `papy\apps\<name>` is the source, `modules\<name>` the installed copy
  (`install.py --check` clean). Parity was exact on every case tried - nine calc
  expressions (including `1/0`, `round(2.5)`, `2^3^2` and `1; Remove-Item x`), three
  CSV/JSON conversions, twelve devutils cases (missing key, negative index, `$`, inline
  JSON, a real git diff), the db suite (tables listing, a SELECT table, `json:true`,
  PRAGMA, both refusals), seven archive cases (folder/file zips including an empty
  folder's entry, listing with a limit, extracting all and one entry, the 5001-entry
  refusal, a zip-slip archive), a three-page crawl with a dead and an external link, and
  the notes tools plus their routes. The old `.psm1`/`module.json` are deleted; 240 tools,
  all unique; `/calc` still serves the same 8,876-byte page. Two differences are
  deliberate and written down: a SQLite BLOB renders as `<blob N bytes>`, and db paths are
  `..\jobs\runs.db` from the workspace (relative paths always started in the workspace).
  **Not** ported, with reasons in `docs\PORTING.md`: `eventlog`/`port_owner` (Windows API),
  `graph`/`profile` (DPAPI), `terminal`/`atlas` (live crawler), `media` (Pillow), the games
  packs (another session). One live-run proof was blocked by the tool budget - a 16k model
  only gets the ten core tools - but the dispatch path was proven by calling
  `/api/py/<app>/tool`, the same POST `Invoke-PyAppTool` makes.
- **The index is the thing to check before committing.** The games session's commits have
  now swept this session's staged files **three times** (`2d8a839`, `4e99109`); the second
  one landed my `git rm` deletions and REFERENCE edits inside a "Voice" commit. Their own
  `dc33813` says "check the git index, not just the tree, before committing" - do the same:
  `git diff --cached --name-only | findstr /v <my paths>` immediately before every commit.
- **The watcher is PAUSED**: `jobs\watch-agent.pause` exists (re-created 16:39 on 30 Nov by
  the other work). The newer watcher code (`dba958f`) stays alive but does not watch, and
  the dashboard was started by hand. Delete that file when the other work is done, or the
  next crash leaves the dashboard down.
- The "PowerAgent watcher" scheduled task keeps it alive and **moves to the next free port**
  when the wanted one is reserved or busy. `jobs\watch-agent.log` says which and why. The
  task itself is registered as `watch-agent.ps1 -Port 7795`.
- **Two dashboards were running at 19:02** (this is why the apps kept restarting): 7796
  from the restart helper, and 7795 `-BindAddress 0.0.0.0` started by a one-off
  `Start-Process ... test-identity.ps1` command from the laptop/Tailscale work. They share
  `jobs\apps`, so whichever boots last sweeps and restarts the other's apps. If that LAN
  test is still running, give it `POWERAGENT_JOBS_DIR` and `POWERAGENT_APPS_PORT_BASE`
  (trap 9) or keep only one instance.
- `test-agent.ps1` **passes** as of 18:31/18:47 (58 checks, 239 unique tools). It is no
  longer an untested tree, and it no longer disturbs the live dashboard (trap 9).
- Git: everything this session did is committed and pushed (`2bed229` was the handoff; the
  self-test isolation fix is the commit after it). The only dirty files are the **games
  session's** (`modules\games\*`, `modules\narnia\*`, `data\shades-*`,
  `core\40-hardware.ps1`, `docs\ADDING_GAMES.md`, `tools\test-narnia.ps1`) - leave them.

## What this session built

### 1. Python apps can own their tools and routes (the seam)

`modules\<app>` with `"runtime": "python"` can now answer:

```
GET  /tools   -> [{name, policy, description, parameters}]
POST /tool    -> {ok, result} | {ok:false, error}   body: {name, args}
```

The host appends those to `$S.Agent.FeatureTools` (same shape as a `toolsFunction`),
dispatches `POST /tool` from `agent\60-dispatch.ps1` (checked before `plugin`), and proxies
`/api/modules/<app>/*` to the app (`Invoke-PyAppModuleRoute`). `"tools": false` means the app
serves its routes without registering tools — that is what makes "add beside, compare, swap"
possible. `"appName": "<x>"` is required when a copy is installed under a different folder
name.

Docs: `docs\CONTRACT.md` (the contract), `docs\PORTING.md` (add beside → compare → swap →
delete, and the eight traps that bit), `papy\docs\` holds the originals.

### 2. Six apps moved to Python

`papy\apps\` is the source; `modules\<name>` is the installed copy, committed so it ships.
`python tools\install.py <app> [--check]` copies or reports drift, and injects the shared
runtime (`papyapp.py`) — apps do **not** carry their own copy.

| app | tools | notes |
|---|---|---|
| `rss` | `rss_latest`, `rss_add` | swapped after identical answers |
| `invest-lab` | `market_history`, `market_risk` | new capability; reads `invest.db` `mode=ro` |
| `daybook` | `daybook_list/read/write` | whole app (page, routes, tools, data) |
| `watchtower` | `watch_list/check/add/remove` | own 10 s daemon loop, writes `jobs\notices.json` |
| `ops` | `ops_status` | better than the original: no `Temp`/`X`/`Y` phantom drives |
| `weather` | `weather_now/forecast/wind` | nine routes + the 28 KB Leaflet page |

`papy\apps\weather` is the last big one and it is done. **Nothing waits on a port any more.**

Not ported, deliberately: `modules\invest` (trading client, thin data), `modules\profile`
(DPAPI), `terminal`/`atlas` (crawler session), `media` (thumbnails need Pillow — a decision,
not a task), `people`/`network`/`brief` (no `.psm1`; nothing to port).

### 3. The run list stops filling with automation

`runs.schedule` is a new column (guarded `ALTER TABLE`), filled from `$Job.schedule` and
**backfilled** for old rows by matching objectives against `schedules.json` (first 120
chars). `/api/agent` returns it; the run list and the project tree hide scheduled runs unless
the **automation** box is ticked (remembered in `localStorage.pa.agauto`). Backfill labelled
345 of 466 runs (294 games ticks, 34 trading checks, 11 email replies).

### 4. Subscriptions — what gets sent to you, and how

`modules\subscriptions`, **Settings > Subscriptions**. A subscription is a prompt + channel
(`whatsapp` / `email` / `both`); `Sync-SubscriptionRoutines` turns it into a routine named
`sub-<id>` with `from: "subscribe"`, so quiet hours, the timer, the run list and app-disable
all apply. Delivery is `notify_user` (policy `allow`): WhatsApp via the bridge `/send` after
`Resolve-WaChatTarget` turns `0797…` into a JID, email via the graph send route (agent account
first, then `me`). **The target is always the primary user from the profile.**

Catalogue: morning brief, weather at 7, what is worth reading. Proven create/remove and the
routine appearing/disappearing.

### 5. The ticker stops repeating

`Add-MatrixItem` drops an identical line seen in the last **15 minutes**; the route now says
"duplicate" instead of "text is required". Every notification source benefits.

## Traps, in the order they cost time

1. **A child process is not told its port unless you tell it.** `PAPY_PORT` (with
   `PAPY_DATA`, `PAPY_ROOT`, `PAPY_APP`). An app that ignores it binds 18000 while the host
   probes 181xx, and the health check lies about a working process (invariant 171).
2. **A health answer is not proof of identity.** A stale `<app>.port` gave two apps the same
   port: one app's tools listed twice, the other's missing, nothing in the log. `Test-PyAppUp`
   compares the health payload's `app` with the manifest (or `appName`), and `Get-PyAppPort`
   refuses a port another app recorded (invariant 175).
3. **Editing an app needs the app restarted, not the dashboard.** A forced stop leaves the
   child running with the old code; the pid file says "up" (invariant 173).
4. **No duplicate tool names.** `invest_risk` was already the trading module's; `Get-ToolByName`
   returns whichever the list puts first. The self-test fails on a duplicate now (invariant 174).
5. **Recovering a file from git with `>` in PowerShell writes UTF-16** — the page was
   double-size and 500'd. Use `cmd /c "git show … > file"`.
6. **A tool profile that returns before the FeatureTools block sees only built-ins**, and a
   one-element tools array serialises as an object the engine rejects (invariant 167).
7. **Ports.** `7795` can be blocked by Windows with nothing listening (`Access is denied` on
   bind, `netsh int ipv4 show excludedportrange protocol=tcp` lists the range). It moves
   around; only a reboot or elevated `net stop winnat` clears it. The watcher copes; do not
   chase it.
8. **The tree is shared with the games session.** `git add <paths> && git commit -m "…" --
   <same paths>`, and check `git diff --cached --name-only` first. A commit of theirs swept
   11 of this session's staged files once (`c6a2188`, recorded in `docs\SESSIONS.md`).
9. **The self-test is a second instance, and an instance is only as isolated as its
   folders.** `test-agent.ps1` isolates the run index with `POWERAGENT_JOBS_DIR`, but
   `jobs\apps` (pid, port, log, state) was still the repo's, so a test run boot-scanned,
   killed and restarted all nine live apps and rewrote their pid files (17:21). Worse, the
   next run's orphan sweep claimed the leftovers - because it killed any process running the
   app's entry script whose parent was dead - and took the dashboard's eight apps down
   (18:33). Both are fixed: `Get-PyAppsDir` and `PAPY_DATA` derive from
   `POWERAGENT_JOBS_DIR` (`POWERAGENT_APPS_DIR` overrides), the sweep only kills the pid its
   own pid file names or the owner of its own port, and the test stops its own app copies
   before it exits. **Ports too**: `POWERAGENT_APPS_PORT_BASE` moves the test's app range to
   18200, because a second instance probing for a free port can take one the live server has
   not bound yet (a test dawn took the live tank's 18101, 18:57). **Proof**: run it and
   compare `GET /api/apps/python` pids before and after - they must be identical. If you add
   another per-instance file, put it under the same knob or the isolation is a half-measure.
   This does **not** make two *full* dashboards safe: they share `jobs\apps` by default and
   will restart each other's apps. Start the second one with the same three variables.
   Nor does it isolate **subscriptions and routines**: `Jobs\subscriptions.json` and
   `schedules.json` resolve from the app root, so a test instance's "subscribe" lands in
   the live config and writes a live `sub-*` routine (it did while testing the ticker
   channel and the embed chip; both were removed). Any subscription or routine change made
   through a test instance is a change to the real one.

## What changed after the handoff (this session)

- **The self-test is safe to run now** (trap 9): `jobs\apps` and `PAPY_DATA` follow
  `POWERAGENT_JOBS_DIR`, the orphan sweep only claims its own pid/port, and the test
  stops its own app copies. Verified: two runs, live app pids unchanged.
- **New mail → ticker** is in (`core\78-mailticker.ps1`, Settings > Notifications).
  Every folder with unread mail except Sent/Drafts/Deleted/Outbox, one line per
  message, announced once by id, first poll seeds instead of flooding. Proven with a
  real message to self: `new mail from Owner Example: PowerAgent ticker test`.
- **Mail and calendar routine triggers were silently dead** and now work. A core file
  cannot see `Invoke-Graph` (the graph module is imported into `features.psm1`'s
  scope), so the call was a command-not-found that `Test-RoutineTrigger`'s catch read
  as "no hit". `Invoke-CoreGraph` in `core\00-bootstrap.ps1` loads the module once and
  calls inside it; the mail ticker uses the same helper.
- Graph rejects `wellKnownName` in a mailFolder `$select`
  (`BadRequest: Could not find a property named 'wellKnownName'`), so the ticker skips
  Sent/Drafts/Deleted/Outbox by display name instead.
- **The ticker file follows the same isolation knob** (`Get-MatrixFile`): with
  `POWERAGENT_JOBS_DIR` set it is `<jobs dir>\matrix.json`, otherwise `data\matrix.json`.
  A self-test or a second dashboard was posting its baseline into the real header.
- **Settings > App output** (`core\76-app-output.ps1`): every app, plus the built-in
  **mail** and **agent** speakers, gets a **ticker** and a **terminal** switch, saved on
  the click. `Add-MatrixItem -App`, `Write-AppConsole` and the new
  `POST /api/app-update` all obey it; missing means on. A python app uses
  `/api/app-update` (it has no `Add-MatrixItem`). **Verified in the browser**: 68 rows,
  "Game House games", "New mail ticker mail - built in", "Run checkpoints agent - built
  in"; unticking `games|terminal` wrote `jobs\app-output.json` and the API read it back.
- **Routines can be one tool call** (`"action": "games_tick"`, `Invoke-RoutineAction`):
  no model, no job, no run-list entry, one terminal line and a `lastStatus` on the
  Routines page. `games tick` was 288 runs a day; it is an action now, and **run now**
  does the same. Only `allow` tools qualify. **Verified live**: the last games_tick
  *run* is 20:07, and at 20:14:05 the routine recorded `ok / "games tick: nothing to
  move"` with no job id.
- The papy contract (`D:\ocg\papy\docs\CONTRACT.md`, local repo, no remote) documents
  `/api/app-update` and the "muted is a setting, do not fall back" rule.
- **Subscriptions got the `ticker` channel**: the routine asks for one short line and
  `notify_user` posts it with `Add-MatrixItem -App 'subscriptions'`, so no WhatsApp message
  or email is sent and Settings > App output can mute it. Tested through the module's
  `test` route: "ticker: line posted to the primary user's header".
- **Each app can offer its own subscription**: `assets\embed.js` draws the chip for
  catalogue entries whose `app` matches the page. Verified on `/api/py/weather/` - "Weather
  at 7 · every day · whatsapp", click → `weather-digest` + `sub-weather-digest` routine.
  (Both were removed again afterwards.)
- **WhatsApp media has a retry in the page**: the bridge reports `has_media` for a message
  whose bytes are kept but whose file download failed, and the bubble shows a **download
  file** button that POSTs `/media/fetch`. Not verified end to end - the bridge is still
  waiting for the QR scan, so there is no real media to retry.
- **The LAN step has a tool**: `tools\enable-lan.ps1` prints (or with `-Apply`, runs) the
  urlacl and firewall commands for the live port, lists the addresses to try, and repeats
  the one-machine-one-mailbox rule. On this machine the 7795 urlacl already exists and the
  **firewall rule does not**, which is the one thing left before the laptop can connect.
- **Windows now excludes 7796-7895** (`netsh int ipv4 show excludedportrange protocol=tcp`),
  so nothing new can bind 7796 — that is why the dashboard kept dying there and the
  watcher kept restarting it. 7795 still binds. Only a reboot clears the range.
- **`watch-agent.ps1` stopped every poweragent process when it pulled an update**, not
  just its own: that is what killed a self-test on 7900 about a minute after it started,
  and it will kill a second dashboard on another port every time a commit is pulled. It
  now matches `-Port <its port>` in the launch arguments, and only falls back to the
  broad stop (with a log line) when no instance names that port.
- **`schedules.json` is git-ignored**, so the `games tick` change is local: that entry now
  carries `"action": "games_tick"`. A restored or fresh schedules.json goes back to a
  model run every five minutes until the `action` line is added again.

## What is next

Everything on the original list is done. This machine is ready; the rest needs the other
device:

1. **The laptop, on the laptop** (`100.64.0.11` / `meothertab`, Tailscale says offline,
   last seen 4h): adopt its `pa2` copy with the four commands in `docs\PULL.md`, then set
   **Settings > Agent comms > Poll every** to `0` there, or two machines answer the same
   mail. Nothing else is needed on this side - bind, url reservation and firewall rule are
   all in place, and a request to the LAN/Tailscale address already answers 401 (the auth
   gate), which is what "reachable" looks like until the browser signs in.
2. **WhatsApp media**: sending and rendering are proven - `mobile\browser.png` (171,815
   bytes) was sent to the operator's own number at 21:0x, recorded in the DB, written under
   `workspace\media\whatsapp\`, and served `200 image/png` to the page's own origin. A media
   element that will not load is swapped for a **download file** button, proven with a
   deliberately broken `img`. Still unproven: the retry itself, because it needs an *inbound*
   file whose download failed - the mailbox has never received one (0 rows with media). To
   create that case: stop the bridge, have the phone send a photo, start the bridge, open the
   chat, press the button.
3. **875 stored messages are `[unsupported message]`** and only 3 kept their bytes, so
   `repair` cannot recover the rest. That is bridge-side decoding (neonize), not a dashboard
   bug; the honest options are to accept them or re-sync history from the phone.
4. **The `beam` 401s were stale, not a bug**: `beam` is an Ollama Cloud model and the four
   failures are from 27 November; on 2026-11-29 the stored key answered `HTTP 200` for both
   `/models` and a `beam` completion. If it recurs, the key in Settings > Engines (provider
   `ollama-cloud`) is the thing to look at, not `Invoke-SecondOpinion`.
5. **One local-only change to remember**: `schedules.json` is git-ignored and `games tick`
   now carries `"action": "games_tick"`. A restored or fresh schedules.json goes back to a
   model run every five minutes until that line is added again.

## Where to look

| Topic | File |
|---|---|
| Tool contract for a Python app | `docs\CONTRACT.md` |
| Porting runbook + traps | `docs\PORTING.md` |
| Adopting a copied folder on another machine | `docs\PULL.md` |
| Feature reference (all of it) | `docs\REFERENCE.md` |
| Function index (line numbers) | `docs\FUNCTION_INDEX.md` |
| The Python apps + dev harness | `D:\ocg\papy` (README, `tools\devrun.py`, `tools\install.py`) |
| Session log / claims | `docs\SESSIONS.md` |
