# Moving DebbieV2 to another machine

One image, one volume, one compose file. The question this file answers is what
actually travels, what does not, and what you have to do on the new host.

## The short version

On the old machine:

```sh
bash scripts/export-portable.sh /home/operator/debbiev2-portable
```

On the new machine (Docker installed, nothing else):

```sh
scp -r old:/home/operator/debbiev2-portable .
cd debbiev2-portable
./import-portable.sh
```

That is it for the *application*: settings, run history, the player database, the
bundled game's saves, installed apps, Copilot and WhatsApp sessions, Caddy's
certificates and Ollama's models all come back. Expect ~8 GB to move (1.8 GB
image tar, 6.1 GB volume tar) and a few minutes on a LAN.

## From the dashboard (no shell)

There is a **Config > Copy to another machine** app that does the same thing
without a terminal: build the bundle, see its size and age, and download any of
its files.

It talks to **`pa-portable`**, a host service (`scripts/portable-service.py`),
because the agent container has **no Docker socket** - `docker save` has to run on
the host. Same shape as `pa-sandbox`: bind `172.17.0.1:7798`, token auth,
allowlisted endpoints (`/status`, `/bundle`, `/file/<name>`), and a file
allowlist so a request cannot name `../../etc/passwd`.

```sh
sudo systemctl status pa-portable          # the builder
sudo systemctl status debbiev2-backup      # the daily data backup (different job)
```

`PA_PORTABLE_TOKEN` must be the same in two places: the container's `.env` and
`/home/operator/.config/pa-portable.env` (the unit's `EnvironmentFile`). If the page
says "not configured", that is the pair that disagrees.

Copying is deliberately the whole feature for now: **moving** (push to a target
and retire this one) is a later step, because running two instances of the same
install is how you get two databases that look right and diverge.

## What the import script fixes for you

Three things break a naive `docker save` + `tar` copy, and the script handles all
of them:

1. **`PA_LAN_IP` is the old box's address.** Compose binds `:80`, `:443` and
   `:3100` on it, so on a host that does not own that address `compose up` fails
   with *cannot assign requested address*. The script detects the new LAN IP and
   writes it into `.env`.
2. **The engine.** `.env` usually says "use the Ollama on the host". A new device
   may not run one, and then *every* model call fails - the app is up and the
   agent is useless. If `http://127.0.0.1:11434` does not answer, the script
   switches to the bundled engine, whose models are in the volume you just
   restored.
3. **Waiting for the app, not Caddy.** Caddy answers `200` before PowerAgent is
   listening, so a check straight after start reads "up" while everything 502s.
   The script waits for `/api/auth/state` (401 = up, no session).

## What does not travel (and what it costs you)

| thing | lives on | cost if skipped |
|---|---|---|
| **Tailnet name** (`old-host.ts.net`) | Tailscale on the host | the Funnel URL is gone; LAN access works. Re-run `tailscale up` and `tailscale funnel` on the new host for a new name. |
| **`PA_TLS_DOMAIN` / `PA_GAMES_DOMAIN`** | `.env` | still in the bundle, but they point at the old tailnet name. Change them or leave blank. |
| **Router DNS entries** (`lanes.`, `ttg.`) | the router | names do not resolve on the new LAN. The container pins them in its own `/etc/hosts` at boot, so the *agent* is fine; browsers on the LAN are not. |
| **`/etc/hosts` pins** | the old host | only mattered because the old resolver followed a CNAME to the NAS. A working DNS answer makes them unnecessary. |
| **`pa-sandbox` service** | host, `172.17.0.1:7799` | `vm_*` tools fail. `sandbox-service.py` is in the bundle; install it as a systemd unit and set `PA_SANDBOX_URL`/`PA_SANDBOX_TOKEN`. |
| **`debbiev2-backup.timer`** | host systemd | no daily backup. `backup-data.sh` is in the bundle; add the unit (see `DEPLOY.md`). |
| **Git credentials** | the old host | store publish works locally and says the push failed. Push from a clone that has credentials. |

## What you should see afterwards

```sh
curl -s -o /dev/null -w '%{http_code}\n' http://<lan-ip>:7795/        # 200
curl -s -o /dev/null -w '%{http_code}\n' http://<lan-ip>:3100/login   # 200 (game)
```

and in Settings: the same models, the same players (Settings > Game users), the
same installed apps, the same routines and run history.

The one thing worth checking by hand is the **first agent turn**: if it fails
with a model error, the engine choice is wrong (see point 2 above) - that is the
single most likely thing to be misconfigured on a new device.

## Restoring only the data

The bundle is two independent pieces, so a damaged install can take just the
volume:

```sh
docker volume create debbiev2_debbiev2-state
docker run --rm -v debbiev2_debbiev2-state:/data -v "$PWD":/bundle \
  --entrypoint sh debbiev2:local -c 'tar xzf /bundle/state.tar.gz -C /data'
docker compose up -d
```

Do **not** extract over a volume a container is using: stop it first.

## A note on the backup inside the bundle

`state.tar.gz` is a copy taken while the app is running, so the JSON files are
whatever they were at that moment. The SQLite databases (`runs.db`, `games.db`,
`memories.db`, `starlanes.db`) are consistent because the daily backup script
uses `sqlite3 .backup` - but this export tars the volume directly, so if you
export while a run is writing, prefer taking a `backup-data.sh` snapshot first
and using that tarball instead. `backup-data.sh` also skips the Ollama models to
keep the file at ~6 MB; `export-portable.sh` includes them because a move should
not need a 6.7 GB re-download.
