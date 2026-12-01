# DebbieV2

A portable, single-container successor to **PowerAgent**. The working
PowerAgent installation is deliberately left untouched — this repo is a
source-only snapshot plus the Linux layer that lets it run as one Docker
container.

## Status

Foundation in progress. The goal is one image containing:

- **PowerShell 7** — the PowerAgent app (job loop, HTTP dashboard, tools, UI).
- **Python + Playwright/Chromium** — the Copilot bridge and the browser tool.
- **Ollama** — the inference engine, so there is no second service to move.
- **sqlite3** — the run store, via PATH rather than a vendored Windows `.exe`.
- **A Linux compatibility layer** — substitutes for Windows-only cmdlets.

Everything mutable — runs, settings, models, browser session — lives under one
`/data` volume. Moving hosts is one volume plus `docker compose up --build`.

## Layout

```
app/            source-only snapshot of PowerAgent (no venvs, binaries or state)
bridge-src/     Linux Copilot bridge extracted from the working image
linux-compat.psm1   Windows cmdlet shims
entrypoint.sh   state wiring, env application, bridge startup, app handoff
scripts/        env-to-settings helper
docs/README.md  the documentation index and "change this → edit that" map
docs/PORTING.md Windows-specific call sites and their status
docs/M365.md    Microsoft 365 / Graph setup for a new install
docs/GAMES.md   the game containers and their launcher app
docs/MENUS.md   the tab bar, custom menus and the app-actions menu
docs/STORE.md   packaging, hashing and publishing an app
docs/SECRETS.md what must never be committed, and how to audit the repos
docs/CODER.md   the coding loop (search, repo map, apply-patch) and its roadmap
games/          the game stacks (separate from the agent container)
```

All mutable state is redirected to a single volume at `/data`:
`jobs/`, `data/`, `workspace/`, `media/`, `ollamamon.settings.json`, bridge
session tokens and logs. Recreating the container does not lose state.

## Run

```sh
docker compose up -d --build
docker logs -f debbiev2
```

Dashboard: `http://<host>:7795`. If `PA_AUTH_TOKEN` is set, the dashboard
requires it.

**GPU.** Ollama runs CPU-only by default. To use an NVIDIA GPU, install
`nvidia-container-toolkit` on the host and add to the compose service:

```yaml
    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia
              count: all
              capabilities: [gpu]
```

On a host with no GPU the same image runs unchanged, just slower.

### Environment

| Variable | Default | Purpose |
|---|---|---|
| `PA_OLLAMA_IN_CONTAINER` | `1` | Run Ollama inside this container |
| `PA_OLLAMA_HOST` | `http://127.0.0.1:11434` | Ollama address the app uses |
| `PA_OLLAMA_PULL` | empty | Comma-separated models to pull on first boot |
| `PA_UI_PORT` | `7795` | Dashboard port |
| `PA_BIND_ADDRESS` | `0.0.0.0` | Listen address |
| `PA_COPILOT_PORT` | `8100` | Internal Copilot bridge port |
| `PA_AUTH_TOKEN` | empty | Dashboard login token |
| `PA_GUEST_URL` | empty | Public URL for game invites |
| `PA_LMSTUDIO_HOST` | empty | Optional LM Studio address |
| `PA_KEEP_API_KEYS` | `0` | `1` keeps keys from the settings file |

On first boot the Copilot bridge has no session. Use the bridge's sign-in flow
once; the token then lives in the `debbiev2-state` volume and survives reboots.

## Portability

The image is architecture-aware only through its base image — rebuild on the
target host (Intel QNAP / cloud x86_64 / ARM) rather than moving a built image
between architectures. `docker compose up -d --build` on the new host is the
whole migration. No host-specific paths are baked in.

Mounting `/var/run/docker.sock` is optional and only needed for the
`shell_sandbox` tool; it is commented out in `docker-compose.yml`.

## Known gaps in the first port

See `docs/PORTING.md`. Windows-only tools (`shell_winbox` / Windows Sandbox,
Windows event log, Windows voice synthesis) cannot run in a Linux container and
are stubbed or disabled. The rest of the tool surface is being ported one call
site at a time.
