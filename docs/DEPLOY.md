# Deploying DebbieV2

## First run

```sh
cp .env.example .env          # edit it
#   PA_TLS_DOMAIN=<machine>.<tailnet>.ts.net   (for public game invites)
docker compose up -d --build
```

`PA_TLS_DOMAIN` is the only host-specific value. It is used for two things:

- the public games vhost (Caddy on `8443`, fronted by Tailscale Funnel), and
- `games.guestUrl`, which is derived as `https://<PA_TLS_DOMAIN>` unless
  `PA_GUEST_URL` overrides it.

Enable Funnel once on the host if you want guests without a tailnet:

```sh
sudo tailscale funnel --bg 8443
```

Leave `PA_TLS_DOMAIN` empty for a fully private install — the dashboard then
runs on `http://<host>:7795` and nothing is public.

The image is self-contained — app, Copilot bridge, browser and Ollama all run
inside it. Only one thing is host-specific: the `debbiev2-state` Docker volume,
which holds runs, settings, models and the bridge session.

## Where it runs now (2026-12-09): one Windows PC, Docker Desktop

The old always-on box is retired, so the machine that runs Docker Desktop is the
**authoritative** host: its image and its `debbiev2-state` volume are the system,
and every other copy (a git clone, a build mirror) is just source. Two rules follow
from that:

- **Build from the checkout, run from the tag.** `docker build -t debbiev2:local .`
  then `docker compose up -d --no-build`. The games (`games\starlanes`,
  `games\taptap`) are separate checkouts that must be present in the context
  before building - the Dockerfile copies them, and a build without them silently
  ships a games-less image.
- **The volume is the install.** `debbiev2_debbiev2-state` holds settings, runs,
  memories, the store clone, the vault key and Piper voices. Moving the image
  without that volume loses the operator; moving the volume without
  `data\secrets.key` loses every saved credential.

Docker Desktop publishes through its own proxy, so `docker port` is the only honest
answer to "what is listening" - the Windows `netstat` view disagrees with it during
a recreate.

### Backups on a desktop host

There is no systemd timer here. `scripts\backup-volume.ps1` copies the volume to a
dated tarball and keeps the last seven; register it with Task Scheduler (see the
script header). It is the local equivalent of the old
`debbiebot-backup.timer`, and it is the only thing standing between a failed
volume and a rebuild-from-nothing.

## your-host (current)

```sh
cd /home/user/DebbieV2
docker compose up -d --build
docker logs -f debbiev2
```

The container uses `restart: unless-stopped`, so it returns after a reboot. Unlike
the old stack, no other container needs to be running for it to work.

### Wait for the app before believing anything is down

A recreate leaves a window of twenty to thirty seconds where **every** route
fails, including the ones Caddy answers itself. It is not a broken deploy, and
it is very easy to misread as one:

- the bundled StarLanes starts early, so `:3100` and `:10000` answer 200 while
  the dashboard behind them is still loading;
- Caddy serves `:8443`/`:7795` pages from its own config, so a page that looks
  fine can still have nothing behind it;
- `GET /api/settings` returning 502 rather than Caddy's own 404 is the tell that
  Caddy has not started yet, not that the allowlist changed.

The gate that actually means "the app is up" is:

```sh
docker exec debbiev2 curl -s -o /dev/null -w '%{http_code}\n' \
  http://127.0.0.1:7795/api/auth/state
```

`000` means the listener is not there yet — wait and ask again. Anything else
means up: `401` for a caller that is not signed in, `200` from loopback, because
loopback is the operator. Reading this from the host as a stranger gives 401; the
check above runs inside the container, so it gives 200.

## QNAP NAS

Clone the repo into a shared folder, then run the same two commands over SSH.
Rebuild on the NAS rather than copying the image — the base image must match the
NAS CPU architecture. Bridge the container to the LAN and publish port 7795.

`shell_sandbox` needs `/var/run/docker.sock`; leave that mount commented out if
the NAS does not expose it. Everything else works without it.

## Cloud

Same two commands. Set:

- `PA_AUTH_TOKEN` — mandatory on a public interface.
- `PA_GUEST_URL` — the public URL used in game invites.
- `PA_OLLAMA_PULL` — models to fetch on first boot, e.g. `qwen3:1.7b`.

If the cloud host has a GPU, add the `deploy.resources.reservations.devices`
block from the README. Without one, Ollama falls back to CPU automatically.

To reuse an engine you already run rather than the bundled one, set
`PA_OLLAMA_IN_CONTAINER=0` and `PA_OLLAMA_HOST` to its address.

Back up the `debbiev2-state` volume; it contains every run, the settings file and
the Copilot bridge session.

## Public game invites (guests without Tailscale)

The owner reaches the dashboard over the tailnet (`http://your-host:7795` —
WireGuard already encrypts that). Guests cannot join a tailnet, so game invites
use **Tailscale Funnel**, which terminates TLS on the host at 443 and proxies
to the container's `8443`.

1. In the tailnet admin, allow Funnel for this node.
2. On the host: `sudo tailscale funnel --bg 8443`
3. Set `PA_TLS_DOMAIN=<machine>.<tailnet>.ts.net` (see `.env`) and restart. The
   entrypoint starts Caddy on 8443 with an explicit allowlist
   (`scripts/caddy-config.py`, `PUBLIC_PLAYER_PATHS`):
   - `/games`, `/games/*` → the player hub and sign-in page
   - `/api/modules/gameusers/{login,me,logout,bridge,games,signup,verify,verify/resend,totp/*}`
   - `/api/modules/games*`, `/assets/*` → the Game House API and shared assets
   - everything else → 404, answered by Caddy itself
4. Set `games.guestUrl` to `https://<machine>.<tailnet>.ts.net`; invite links are
   built from it. Set `games.hubUrl` to the same address, or the confirmation
   link in a welcome email points at whatever host the sign-up arrived on.

Do **not** publish 443/80 from the container: Tailscale owns 443 on the host.
The allowlist is what keeps the dashboard, settings and agent private while the
player hub is public. It is deliberately a list of routes and not
`/api/modules/gameusers/*`: the operator routes (`list`, `add`, `reset`,
`block`, `catalog`) live under that same prefix, so a wildcard would move the
whole decision inside the app. `core/90-auth.ps1` keeps a matching
`$publicPlayer` allowlist — the same request is checked twice.

A seat link is a bearer token — hand it only to the guest. The player hub is
different: it needs a signed-in player, and `GET /api/modules/gameusers/games`
answers 401 to a stranger.

A game can be published at its own origin on a second Funnel port
(`https://<machine>.<tailnet>.ts.net:10000`). The ports block publishes the
bundled StarLanes on host loopback for exactly this:

```yaml
      - "127.0.0.1:13100:3100"     # bundled game, Funnel target, not on the LAN
```

```sh
sudo tailscale funnel --bg --https=10000 http://127.0.0.1:13100
```

The game's own registration stays closed (`STARLANES_ALLOW_REGISTER: "false"` in
the same compose file) so the hub's signed hand-off is the only way in. See
`GAMES.md` for the details, including why the target is 13100 and not 3100.

## The live contract test

Unit tests cover the parts; `app/tools/test-live.ps1` covers the thing the
operator actually uses. It runs against a live server and refuses to pretend:

```powershell
pwsh -File app/tools/test-live.ps1 -Token <bearer token>
# 20 passed, 0 failed   (exit 0)
```

It checks the page is served and gzipped, that the SSE stream opens with an init
frame and a steady tick stays under 8 KB (the engine block and the run list are
sent on change only), that **every run in the list can be opened**, that routines
are one per name and none is unsorted, that `Automated` exists, that the games
routes answer with table names, that `Settings > HTTPS` finds the real Caddy, and
that the plain pages (`/starlanes`, `/games`, `/taptap`, `/api/tools`, …) are 200.
A failing check prints what it got, so "it is broken" becomes a line to fix.

Run it after every rebuild, before saying a change is deployed.

## The standby copy on nas-02

`scripts/sync-to-nas.ps1` rebuilds this PC's image, saves it, copies it over SSH to
`gmgd@nas-02:/share/Container/debbiev2/bundle`, loads it and recreates the
container. It preserves the state it finds: a copy that was stopped is stopped
again after the update, so "keep the NAS current" never quietly starts a second
instance.

```powershell
pwsh -File scripts\sync-to-nas.ps1              # build, ship, load, recreate
pwsh -File scripts\sync-to-nas.ps1 -NoBuild     # ship the image that already exists
pwsh -File scripts\sync-to-nas.ps1 -Data        # ALSO replace /data (destructive)
```

Registered as the weekly task **"debbiev2 sync to nas"** (Sunday 04:00), logging to
`D:\backups\debbiev2\nas-sync\`. A marker file
(`bundle/debbiev2-image.id`) records the last image id shipped, because the QNAP's
`docker images` reports a different id for the same image; a run with nothing new to
ship exits in seconds.

The NAS container is a **standby, not a second live instance**. It shares the
routines, so running both fires every routine twice (two email replies, two
digests) and puts two WhatsApp bridges on one session. Its clock also comes from
its own host, which is about two hours ahead of this PC, so a "12:30" routine
anchor fires sooner there.

Its data is its own from the first boot: a different agent name and a different
Curiosity key live there. `-Data` overwrites them with this PC's copy.

Models: `PA_OLLAMA_HOST=http://<host-ip>:11434` in
`/share/Container/debbiev2/docker-compose.yml` points it at this PC over Tailscale.
Settings > Engines switches it to `ollama-cloud`; the API key travels with the data.

## Shipping a change to a module

`app/modules/` is a **seed**, not the live code. On boot the entrypoint replaces
`/app/modules` with a symlink to `/data/modules`, and `scripts/modules-sync.py`
copies a module from the image into the volume only when

- the volume does not have it yet, or
- the image's `module.json` **version is strictly newer** than the volume's.

So editing `app/modules/<name>/*` and rebuilding changes nothing on an install
that already has that module: the volume copy keeps winning and the app runs the
old code. A rebuild that reports `[modules] 0 installed, 0 upgraded` is telling
you exactly that.

To ship a module change:

1. edit the module;
2. **bump `version` in that module's `module.json`** (patch level is enough);
3. `docker compose build debbiev2 && docker compose up -d debbiev2`;
4. confirm it took — the boot log must say `[modules] <name>: upgraded …`, and
   the hash inside the container must match the repo:

```sh
docker logs --since 3m debbiev2 | grep '\[modules\]'
docker exec debbiev2 sha256sum /data/modules/<name>/<file>
sha256sum app/modules/<name>/<file>          # must be the same hash
```

Files outside `app/modules` — `app/core`, `app/config.psm1`, `scripts/*` — are
baked straight into the image and need only a rebuild.

### When a rebuild reports CACHED after an edit

The working tree lives on a network share, and the Docker daemon's view of a
file's metadata can lag the share by a moment. The symptom is a build where
`COPY app/ /app/` says CACHED even though the file on disk plainly changed, and
the new container then runs the old code — which looks exactly like a code bug.

Flush and re-stamp, then check the **image** rather than the running container:

```sh
sync; touch app/modules/<name>/*; sync
docker compose build debbiev2
docker run --rm --entrypoint sh debbiev2:local -c \
  'grep -m1 version /app/modules/<name>/module.json'
```

If that prints the version you just wrote, the image is right; only then
`docker compose up -d`.


## Moving between hosts

```sh
# on the old host
docker compose stop
docker run --rm -v debbiev2-state:/data -v "$PWD:/backup" alpine \
  tar czf /backup/state.tgz -C /data .

# on the new host, after cloning the repo
docker compose up -d --build      # creates an empty volume
docker compose stop
docker run --rm -v debbiev2-state:/data -v "$PWD:/backup" alpine \
  tar xzf /backup/state.tgz -C /data
docker compose up -d
```

The Copilot bridge session travels with the volume, so no re-sign-in is needed
after a move.

## Backups (the state you cannot re-create)

`scripts/backup-data.sh` writes a ~6 MB tarball to `/home/operator/backups/debbiev2`
and keeps the newest 7. systemd runs it daily at **03:15**
(`debbiev2-backup.timer`, `Persistent=true`, `User=operator`):

```sh
sudo systemctl start debbiev2-backup.service     # run it now
systemctl list-timers debbiev2-backup.timer
```

It covers settings, run transcripts, `jobs/runs.db`, `jobs/games.db` (the player
database), `jobs/memories.db`, the bundled game's `starlanes.db`, `users.json`,
`crew.json`, `schedules.json`, Caddy's certificates and the installed app
folders. WhatsApp's session is included on purpose: without it a restore needs a
QR re-scan.

Two things are deliberately **not** in it, and the reason is size:
`/data/ollama` (6.7 GB of re-downloadable weights) and `media/piper-voices`
(60-110 MB per voice). The whole backup is ~6 MB; the volume is 7.1 GB.

Databases are copied with `sqlite3 .backup`, not tarred. A live SQLite file
tarred mid-write is a database that fails to open - the `-wal`/`-shm` files are
dropped from the copy for the same reason.

To restore: unpause the stack, then `docker run --rm -v debbiev2_debbiev2-state:/data
debbiev2:local --entrypoint sh -c 'tar xzf - -C /data' < state-....tar.gz`, and
start it again.
