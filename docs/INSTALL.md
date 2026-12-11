# Installing DebbieV2

One command on a machine with Docker. Fresh, or restored from a bundle or the
daily backup.

```sh
git clone https://github.com/magicalmutation-coder/DebbieV2.git
cd DebbieV2
./install.sh
```

The repository is **public**: that clone works for anyone, with no account and no
key, and so do the in-app updates (Settings > Updates pulls the same repository).
Write access stays with the maintainers — a public repository gives everyone read,
not push. Everything after the clone is what this file documents.

It asks three things — where to live, which LAN address to bind, and (on a fresh
volume) the first sign-in account — then builds and starts. Nothing is written
into the repository that is specific to one machine: settings and secrets go to
`.env`, which is gitignored, and state goes to a Docker volume.

## Options

| flag | what it does |
|---|---|
| `--dir PATH` | where the app lives (default `~/debbiev2`, or the current folder if it is the repo) |
| `--restore PATH` | a bundle directory (`image.tar` + `state.tar.gz`) **or** a `state-*.tar.gz` data backup |
| `--lan-ip ADDR` | address to bind `:80`, `:443`, `:3100` on; `--no-lan` binds loopback only |
| `--engine host\|local` | use a host Ollama or the bundled one (default: auto) |
| `--admin-user`, `--admin-pass` | the first sign-in account (default: asks, or generates a password) |
| `--project NAME`, `--port N` | run a second, isolated instance (own container, volume and port) |
| `--no-build` | skip the image build (after `--restore` of a bundle, the image is in it) |
| `--yes` | accept every default; needs `--lan-ip` or `--no-lan` |

## What it does, in order

1. **Checks the machine.** Architecture must be `x86_64` (the image is amd64),
   Docker's daemon must answer, and it wants ~15 GB free: a restore is ~10 GB,
   a fresh build ~8 GB.
2. **Gets the code.** Clones the repo, or updates the checkout it finds.
3. **Data.** Restores a bundle (loads `image.tar`, extracts `state.tar.gz`),
   restores a data backup into the new volume, or leaves the volume empty.
   An existing volume is never overwritten without a typed `DELETE`.
4. **Settings.** Writes `.env`: `PA_LAN_IP`, the engine (a host Ollama if one
   answers, otherwise the bundled one), and generated game secrets. A restored
   bundle brings its own `env.original`, so tokens and passwords survive.
5. **Builds and starts**, then waits for **`/api/auth/state`** rather than the
   dashboard's `200` — Caddy answers first, and "200" there means nothing.
6. **Creates the first account on a fresh volume.** This is not optional: a new
   `users.json` has no users and the login page has no sign-up, so an install
   without this step cannot be used at all. The password is printed once.

## Restoring

```sh
./install.sh --restore /path/to/bundle          # a full copy, image included
./install.sh --restore state-20261204-0315.tar.gz   # just the data, same image
```

A bundle is produced by the **Config > Copy to another machine** app, or by
`scripts/export-portable.sh`. A data backup is produced by
`scripts/backup-data.sh` (the daily timer) and is ~6 MB — it does **not** contain
Ollama's models, so the new host re-downloads them when a model is first used.

Accounts, players, game saves and settings all come back either way; the
difference is only the models and how long the copy takes.

A bundle's `state.tar.gz` must contain the volume's **contents**, not the volume
directory — `tar czf state.tar.gz -C /data .`, which is what
`scripts/export-portable.sh` does. Packed with a `data/` prefix
(`tar -C <parent> data`) the restore still finishes and the app still starts, but
everything lands one level deep in `/data/data`, so the dashboard comes up with
no account and no settings. That failure is quiet: check `./users.json` in the
archive listing before blaming the install.

## A second instance, for testing

```sh
./install.sh --project test2 --port 17797 --no-lan --yes
```

It gets its own container name, its own volume (`test2_debbiev2-state`) and only
the dashboard port, so it cannot disturb an install already running on the same
host. Remove it with:

```sh
cd <its dir> && docker compose -p test2 down -v
```

## On a NAS (QNAP, Synology)

Two things are different from a workstation, and both are handled:

- **`docker` is not on `PATH`.** Container Station has its own CLI under
  `/share/*/.qpkg/container-station/bin`; `install.sh` finds it and prints
  `docker <path> (Container Station, not on PATH)` instead of claiming Docker is
  missing.
- **80 and 443 belong to the NAS UI.** `--no-lan` only moves those bindings to
  loopback, which still collides with the web server, so use the second-instance
  form above — `--project X --port 7795` replaces the published port list with
  the dashboard alone.

`git` is usually absent too, so the clone step cannot run. Copy a checkout (or a
`git archive` of one) to the NAS and run `./install.sh` inside it: an existing
`docker-compose.yml` makes the installer use the tree as-is.

## Without the games

StarLanes and Tap-Tap live in their own repositories and are copied into
`games/starlanes` and `games/taptap` by `scripts/sync-*.sh`. A checkout without
them installs fine: the installer says `games not in this checkout - building
without StarLanes and Tap-Tap`, builds the `nogames` target, and the dashboard
runs without the two games (the entrypoint already skips a game whose files are
absent). With them present it builds the default `games` target, which also
installs MariaDB inside the container.

## What it does not install

These live on the host, not in the container, and the installer leaves them alone:

- the **backup timer** — `docs/DEPLOY.md` has the two systemd units;
- the **sandbox service** (`pa-sandbox`) for `vm_*` tools;
- the **portable service** (`pa-portable`) behind the Copy app;
- **Tailscale** and the router's DNS entries — `docs/PORTABLE.md` explains what
  each one is worth.

## Choosing the engine: host GPU vs bundled CPU

The installer prefers a host Ollama when one answers, otherwise it starts the
bundled engine. That is usually right, but on a GPU too small to hold the model
the host engine is a *partial* offload, and plain CPU can beat it on part of the
work.

Measured here on a GTX 1060 **3 GB** with `gemma4:e2b-it-qat` (4.34 GB, Q4_0):

| engine | prompt eval | generation |
|---|---|---|
| host engine, partial GPU offload | ~224 tok/s | ~7 tok/s |
| bundled engine, CPU only (i7-8750H) | ~128 tok/s | ~15 tok/s |

An agent turn is prompt-dominated — roughly 6.4k tokens are processed before the
first token — so the host engine wins for short replies (about 85–105 s for a
one-step turn here), while the CPU engine only catches up when the answer is
long. It is not a free win either way: in testing the CPU engine was fast enough
in raw terms but the first token arrived too late for the turn budget, so it
needs a longer client timeout (and cancellation) to be reliable at this prompt
size.

The bundled engine remains the portable fallback; `--engine local` forces it and
`--engine host` forces a host engine.

## Troubleshooting

- **"the app did not answer"** — it prints the last 25 log lines. The usual
  causes are a port already in use (the preflight in `scripts/preflight-target.sh`
  lists them) and no memory.
- **The dashboard loads but the agent fails every turn** — the engine. If this
  machine has no Ollama on port 11434, `.env` must say
  `PA_OLLAMA_IN_CONTAINER=1` and `PA_OLLAMA_HOST=http://127.0.0.1:11434`.
  `install.sh --engine local` sets both.
- **`cannot assign requested address`** — `PA_LAN_IP` names an address this host
  does not own. Compose binds `:80/:443/:3100` on it.
