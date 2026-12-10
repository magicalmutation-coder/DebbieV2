# DebbieV2 — TODO

Open items, with enough detail that they can be picked up cold.

## Games identity (planned)

`docs/IDENTITY.md` is the design: **operator accounts** (the agent's owner,
`users.json`, MFA) are separate from **player accounts** (`people`, for anyone
who plays), linked when they are the same human. Games get identity from the
proxy (`forward_auth` → `X-Person-*`), never a second password, and keep only a
per-game profile. Phases:

0. Game owner credentials in **Settings > Games**, not `.env` (bootstrap only).
1. `people` + `/games/login` + invite/sign-up, reusing the dashboard's TOTP.
2. Proxy identity for StarLanes and Tap-Tap; close direct ports; per-game profiles.
3. Games hub with one-click start (narrow host helper, not the Docker socket).

## Agent capability, privacy and the canvas (open, 2026-12-04)

The thread that started with "muse.ai looks more capable than DebbieV2". Five
commits landed — context/caps probes, the privacy boundary, the tool gateway,
prompt detail — and the rest is here, in the order it should be done.

### 1. Capability table — done when a blank seat picks the right model on any box

- [x] `Get-LocalModelPlan`: detect VRAM / RAM / cores, return ordered candidate
      model names per task. Candidates are filtered against what is installed, so
      a wrong guess costs nothing. `Get-LocalCapacity` caches the probe for ten
      minutes.
- [x] `agent.autoModels` (default on): a **blank** seat resolves through the plan
      before the fallback order. A filled seat always wins, so no existing install
      changes behaviour on upgrade.
- [x] A blank seat also had to become usable for an interactive run:
      `Start-AgentJob` read `model.chat` directly and threw "model is required"
      the moment that seat was left blank — the exact configuration a fresh
      device ships with. It now asks `Get-TaskModel` first.
- [x] Verified on the 12 GB card: every seat blank, the plan picked
      `gemma4:12b` (`job_20261204-172925_2`).
- [x] Verified on old-host (3 GB): the same blank seats picked
      `gemma4:e2b-it-qat` (`job_20261204-173408_1`). One settings file, two
      machines, two right answers.
- Why: "it should flex to what it has". An agent shipped for other people cannot
  carry a fallback order that names one machine's models.

### 2. The agent bar should offer Auto

- [ ] `ui.html` agent bar gains `Auto (by task)`, which sends no model, so
      `Start-AgentJob` falls through to Settings > Models by task.
- [ ] Until then the bar pins a model, and a private run silently re-picks to the
      seat model (a log line says so) — which reads as the dropdown lying.

### 3. Canvas — one file, one page (the lego request)

**Reconciled 2026-12-06.** Another session built the *routing* half while this
list sat open: `app/agent/29-toolgroups.ps1` (tool families), `docs/tool-routing.md`,
`docs/tool-inventory.md` (all 260 tools classified), a scope control in the chat
bar, and `app/tools/audit-tool-scopes.ps1` / `export-tool-inventory.ps1` /
`test-tool-routing.ps1` (`c8a8173`, `0e8d7ad`, `5623712`, `95f016f`, `90d4cac`).
That IS the map. So a `data/agent-canvas.json` carrying its own branch list would
be a second routing layer that drifts from the first — do not build it.

- [x] ~~Map rendering in the prompt~~ — done as tool scopes/families above.
      Measure it against `docs/tool-routing.md` before adding anything.
- [ ] The editor, now over the *existing* scopes and families: a page that shows
      each family, its tools, which runs may reach it, and lets them be moved.
      Read and write through the scope helpers, never a parallel file.
- [ ] `app/modules/canvas/` page: drag blocks, drag wires, save. Vanilla JS like
      `ui.html`; `routes: true` runtime so the main router is untouched.
- [ ] Validation strip: "mira has no brain", "these tools belong to nobody", "this
      LLM is off-device and the run is private". A mis-drag otherwise removes a
      capability silently and the model improvises with `shell`.
- [ ] `gate` mode per family, once there is something to measure it against.
- **Not in scope:** control flow. The engine is one agent loop plus `ask_agent`
  and `crew_meeting`; a general DAG executor is a new `80-loop.ps1`, not a page.

### 4. Loose ends found on the way

- [ ] `agentcomms.replyModel` is `qwen2.5:7b`, installed on neither machine.
- [ ] `Get-ModelLimit` caps a non-resident window at 32768. Raise only with a
      reason: the guard exists because a guessed 85k overflowed a 16k window.
- [x] The local comparison instance (`D:\debbiev2-test`, `127.0.0.1:17797`) was
      behind; rebuilt and used to prove the capability table (it picked
      `gemma4:12b` from blank seats). Login `owner`, password in `README` of that
      folder if it is still there; stop with `docker compose stop`.
- [x] The store-integrity work that was uncommitted (`core/76-store.ps1`,
      `core/80-router.ps1`, `modules/store/store.html`, `docs/STORE.md`) landed as
      `3ae28b7` from the other session. Nothing of it was swept into the commits
      here.
- [ ] `docs/PRIVACY.md` says what is enforced; keep it true when the canvas lands
      (a tool branch assigned to nobody is a privacy question as well as a
      capability one).

## Recently done

- **Coding loop**: `code_search` (ripgrep), `repo_map` (symbols), `apply_patch`
  (validated unified diff, all-or-nothing), `run_tests` (detected runner,
  failures summarised) and `git_status/diff/log/commit/branch`. 257 tools.
  `docs/CODER.md` has the remaining phases.
- **Sandboxes**: a host `pa-sandbox` systemd service gives `vm_run`,
  `vm_session`, `vm_exec`, `vm_list`, `vm_stop` without mounting the Docker
  socket. Allowlisted images, no host files, no network by default, capped.
  `docs/SANDBOX.md`.
- **Player identity**: `people` in `jobs/games.db`, Settings > Game users,
  `/games/login` with TOTP, and a signed hand-off to StarLanes. `IDENTITY.md`.
- **Named Caddy sites**: Settings > Caddy sites edits `/data/caddy/sites.json`,
  regenerates the Caddyfile and reloads. lanes./ttg. on 443 (internal CA), port
  80 redirects. `GAMES.md`.

- **Repo audit and history scrub (2026-12-01)**: no tracked `.env` and no token
  in any history, but the operator's name, personal email/domain, home paths and
  a tracked settings file were spread through all three repos (`pas` is public).
  History rewritten with `git filter-repo`; settings file purged and replaced by
  a neutral seed; host paths moved to `games/.env` (`TTA_WTF_DIR`). Verified zero
  matches in every commit. Details and the audit commands: `SECRETS.md`.
- **Docs set**: `docs/README.md` (index + change map), `MENUS.md`, `STORE.md`,
  `SECRETS.md`; `GAMES.md` gained "adding another game".

- **Any bar menu is a home for any app**: the app-actions menu builds its
  "Under ..." list from the bar (`appMenuTargets`), so a menu made yesterday is
  offered today; `tabGroup: "custom:<id>"` files an app under it, the menu lists
  it beside its own entries, and deleting the menu moves those apps back under
  Apps. Reachable by right-click **or** the new **⋯** button on any app tile or
  Apps-panel row (a one-button trackpad should not need to know about
  right-click). `POST /api/apps/menu` validates the id against `data\menus.json`.
- **`GET /api/update` 500 on a container install**: the image has no `.git`, and
  `[string](& git ...)` on empty output is `$null`, so `.Trim()` threw. Joined
  first, then trimmed; the panel now says "no git checkout at /app".
- **Route dispatcher quiet**: `features.psm1` no longer tries to load a Python
  app as a PowerShell module, which had been writing `module notes is enabled but
  not loaded` into `jobs/feature.log` on every route call and burying real errors.
- **StarLanes telemetry**: the game's owner is the dashboard's primary user
  (`STARLANES_ADMIN_USER`, default `owner`), its password syncs from `games/.env`
  without wiping 2FA, and the launcher reads the galaxy snapshot server-side.
  Page pills, `GET /api/modules/starlanes/captain` and the `starlanes_captain`
  tool all come from one cached read. See `docs/GAMES.md`.
- **StarLanes launcher published** to the `pas` store (`fb6fba5`), declaring
  `"requires": ["docker"]`. The App Store card now shows **needs Docker** and the
  install dialog says the game is a separate container the install does not
  start. See `docs/GAMES.md`.

## 1. Public multi-game gateway (subdomains)

**Status:** blocked on DNS records (user controls `example.com`, will add later).

Tailscale Funnel gives one hostname and three ports (443/8443/10000), which is
not enough for several games plus a gateway. Subdomains solve it because each
game then lives at its own root and keeps its absolute links.

Plan:

1. DNS: add two A records (or CNAMEs) pointing at the host that runs the
   container, e.g.
   - `starlanes.example.com`
   - `tap.example.com`
2. Certificate: one wildcard or two names. Either
   - Caddy + **DNS-01** with an API token for the DNS provider (no port
     forwarding needed), or
   - forward public 80/443 to your-host and use HTTP-01.
3. Port 443 ownership: Tailscale Funnel currently binds host 443. To serve
   subdomains from Caddy, move Funnel off 443 (or disable it) and let Caddy own
   443; the games-only vhost then becomes the subdomain routing table.
4. Caddy: one site block per subdomain, each `reverse_proxy` to its container.
   Keep the static landing page as the gateway index with one card per game.
5. Gateway page: extend `public/index.html` with cards linking to the two
   subdomains (and to the PowerAgent games if wanted).

Games and their ports (verified locally):

| Game | Containers | Port |
|---|---|---|
| StarLanes | `starlanes` | 3100 |
| Tap-Tap Adventure | `wtf-mysql`, `wtf-server`, `wtf-client` | 3001 (client), 8081 (server) |

D-World and SpaceBattle were removed: old builds that do not work.

Notes:
- StarLanes' own compose publishes host 80/443 for its bundled Caddy; run it
  with **3100 only** or it fights Tailscale.
- **Games are in `games/docker-compose.yml`** (done): StarLanes 3100,
  SpaceBattle viewer 3019, Tap-Tap client 3001 / server 8081. All
  `restart: unless-stopped`. The subdomain routing in step 4 still has to point
  at these ports.

## 2. Home / garage notifications

`garage check` (hourly, agent `home`) is **disabled** — it was the car spam.
The `home` module itself has no poller and there are no watches.

To re-enable safely: run it daily, and notify only when something crosses a
threshold (30 days / 7 days), honouring `voice.quietHours`. Do not notify on
every run.

## 3. Secrets to rotate (deferred by the operator)

These were briefly in a commit before being scrubbed; they now live only in the
private archive repo `DebbieV2-archive-20261130` and on disk:

- `spotify.clientSecret`, `spotify.refreshToken`
- `invest.apiSecret`
- `mud.personaPassword`
- `games.hostToken`

Rotate in the respective dashboards, then update both the container and the
Windows install. Once rotated, delete the archive repo (needs
`gh auth refresh -s delete_repo`).

## 4. Tailscale certificate renewal

The cert in `/data/caddy` for `your-host.tailnet.ts.net` expires
**2027-02-28**. Regenerate with `sudo tailscale cert …` (write to
`/var/snap/tailscale/common/` — the snap has a private `/tmp`) and copy into the
volume. Automate with a systemd timer if the HTTPS vhost is kept.

## 5. App Store: self-heal a non-git store directory

A leftover non-empty `data/store/pas` made the first pull fail with
"destination already exists". `Invoke-StorePull` should detect a directory that
is not a git checkout and re-clone it (or move it to trash) instead of erroring.

## 6. Copilot / M365 follow-ups

- Copilot sign-in works through the on-demand noVNC display; the bridge renews
  over plain HTTP. Keep VNC off (`PA_VNC=0`) except when re-auth is needed.
- M365: two profiles (`me` and `agent`), both on a public client with no secret.
  If either expires, use the device-code button on `/graph`, or
  `scripts/migrate-graph-token.ps1`.
- Agent voice assignments reference voices not installed (jenny, northern
  english male…); they fall back to `en_GB-alan-medium`. Install more in
  Settings → Voice if the crew should sound distinct.

## 7. Shades crawler

One round was started and logged in as the character. It is a manual script
(`mud-autoplay.ps1`, now with a Linux-safe sqlite path). Decide whether it
should run on a schedule; its output feeds `jobs/mud-lessons.log` and the atlas.

## 8. One-button update from git (asked 2026-12-10)

**Goal:** a button in the dashboard pulls `origin/main`, rebuilds, restarts and
says what changed. No `docker build` / `save` / `scp` / `load` by hand — the
sequence used to move this build to nas-01 took four commands and about eight
minutes, and every one of them was a chance to ship the old image.

Facts that shape it, all measured:

- **`git` is already in the image** (2.43.0), so the *container* can pull even
  where the host has none — nas-01 has no host git at all. What the image lacks is
  a **checkout** and any way to **rebuild itself**: no Docker socket.
- `entrypoint.sh` ends with **`exec pwsh /app/poweragent.ps1`**, so the app is the
  container's own process: restarting the app means restarting the container, and
  `restart: unless-stopped` brings it back by itself.
- `/app` is image content in the writable layer: an edit there survives
  `docker restart` and is **wiped by `docker compose up --force-recreate`**, which
  is what an image update does. So a checkout must live on the volume to matter.

### Two tiers, because they have different failure modes

1. **App code** (the bulk of changes): fetch into `/data/src` (persistent,
   survives everything), syntax-check the changed `.ps1` files, copy `app/` and
   `ui.html` over `/app`, log the commit, then exit so Docker restarts the
   container. Seconds, no image, works on the NAS with no host git. Rollback is
   the previous tree kept at `/data/prev-app`.
2. **Image** (Dockerfile, system packages, games, venvs): a container cannot build
   an image, so this stays a host service — `pa-update`, same token-guarded shape
   as `pa-portable`/`pa-sandbox`. Build first, tag the outgoing image
   `debbiev2:prev`, then swap; a failed build never leaves the stack down. On a
   NAS, "image" also means the 2.4 GB delivery above, or a registry pull.

Never both in one press: the button says which tier the change needs (it can tell
from `git diff --name-only` — anything outside `app/`, `public/`, `ui.html` and
the compose file needs tier 2).

**The repo is private** (an anonymous clone answers 404), so tier 1 needs a
credential inside the container: a fine-grained read-only token for this one repo,
or a deploy key, stored on the volume (`/data/git-credentials`, mode 600) and used
via `git -c credential.helper='store --file=...'`. Do not bake it into the image
and do not put it in `.env` (that file is world-readable in the repo dir). The
same credential is what makes tier 1 work on a NAS with no host git.



Phases:

1. **Tier 1, in the app**: `POST /api/update/pull` — clone `/data/src` on first
   use, `fetch` + `reset --hard origin/main`, refuse if the checkout has local
   edits, return the commits that arrived, parse-check the changed `.ps1` files
   (`pwsh -NoProfile -Command` on each, as `install.sh` does with `bash -n`), copy
   `app/` + `ui.html` into `/app`, append to `/data/logs/update.log`, then exit.
   `POST /api/update/rollback` restores `/data/prev-app`.
2. **UI**: a button in **Config > Update** that first says *what* it would do
   ("12 app files, restart in ~20s" vs "Dockerfile changed: needs the host
   builder"), a confirm, the log, and the existing deploy chip offering the
   reload once the container is answering again.
3. **Tier 2**: `scripts/update-service.py` (host, token-guarded) + `POST
   /api/update/build` → pull, `docker compose build`, tag `debbiev2:prev`, `up -d`.
   For the NAS, prefer a registry (`docker push`/`pull`, seconds); else the
   service accepts `image.tar` over the same token.


