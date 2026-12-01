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
