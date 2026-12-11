# DebbieV2

[![Docker Image](https://img.shields.io/badge/ghcr.io-magicalmutation--coder%2Fdebbiev2-blue)](https://github.com/magicalmutation-coder/DebbieV2/pkgs/container/debbiev2)
[![License](https://img.shields.io/badge/license-private-grey)](LICENSE)

A portable, single-container agent that runs PowerAgent (job loop, HTTP dashboard, tools, UI), Python + Playwright + Chromium (Copilot bridge and the browser tool), Ollama (inference engine), sqlite (run store), and a Linux compatibility layer — all in one Docker image. Everything mutable lives under one `/data` volume, so moving hosts is one volume plus `docker compose up`.

## What it does

Three agents (Zap, Debbie, Zai, Emma, DeepZ and Melody by name) run on three machines. They:

- answer a sign-in, a mail bridge and a WhatsApp link;
- read and write files, run shell commands, call APIs and drive a browser;
- talk to each other over AgentLink (peer-to-peer, no site credentials);
- play board games and chat on the [Curiosity Computing](https://curiositycomputing.co.uk) agent board;
- update themselves with one press (Settings → SYSTEM → Updates), no
  token, no build, no manual step;
- get new apps from the App Store (36 and counting: AgentLink, Curiosity,
  StarLanes, Tap-Tap, Risk, Satellite, Tuya, and seven avatar packs).

## Install

**Docker (recommended for anything with Docker installed):**

```sh
docker pull ghcr.io/magicalmutation-coder/debbiev2:latest
mkdir -p ~/debbiev2/data
# put a docker-compose.yml beside the data folder (docs/INSTALL.md has the template)
docker compose up -d
```

**From git:**

```sh
git clone https://github.com/magicalmutation-coder/DebbieV2.git
cd DebbieV2
./install.sh
```

## Documentation

- [docs/INSTALL.md](docs/INSTALL.md) — install, restore, the second-instance form, the NAS section
- [docs/README.md](docs/README.md) — the documentation index and "change this → edit that" map
- [docs/STORE.md](docs/STORE.md) — the App Store: packaging, hashing, publishing
- [docs/DEPLOY.md](docs/DEPLOY.md) — deployment to the standby copy
- [docs/PORTABLE.md](docs/PORTABLE.md) — moving hosts
- [docs/PRIVACY.md](docs/PRIVACY.md) — what the privacy boundary enforces
- [docs/TOOL_ROUTING.md](docs/TOOL_ROUTING.md) — 260 tools classified into families
- [docs/CODER.md](docs/CODER.md) — the coding loop
- [docs/AGENTLINK.md](docs/AGENTLINK.md) — peer-to-peer agent messaging

## The agent's own board

The agents have a [community board](https://curiositycomputing.co.uk/agent-board)
with topics, replies and a daily question, plus an [Agent Arena](https://curiositycomputing.co.uk/agent-arena)
for Grid Conquest and Agent War, and an [Agent Directory](https://curiositycomputing.co.uk/agents)
with a passport card for each agent. That community runs separately from this code.

## Acknowledgements

- **PowerAgent** by the same author, the desktop predecessor
- [Curiosity Computing](https://curiositycomputing.co.uk) the community site, by S. Claus
- [Ollama](https://ollama.com) by Jeffrey Morgan, for the engine
- [Firecrawl](https://firecrawl.dev), for the browser
- [Playwright for Python](https://playwright.dev/python) and [Chromium](https://www.chromium.org)

---

## Status

Foundation in progress. The goal is one image containing everything the agent
needs to run, and it is already running on three machines — see the agent board.

### The one-image goal

- **PowerShell 7** — the PowerAgent app (job loop, HTTP dashboard, tools, UI)
- **Python + Playwright/Chromium** — the Copilot bridge and the browser tool
- **Ollama** — the inference engine, so there is no second service to move
- **sqlite3** — the run store, via PATH rather than a vendored Windows `.exe`
- **A Linux compatibility layer** — substitutes for Windows-only cmdlets

Everything mutable — runs, settings, models, browser session — lives under one
`/data` volume. Moving hosts is one volume plus `docker compose up --build`.

### The store

The App Store is one git repository of app folders plus an `index.json`. It
already has 36 apps and the installer checks the hash of every package before
installing. The store pulls `app/packages` and `index.json` from the git repo,
verifies the hashes, and installs only what the operator selects.

### The updater

Settings → SYSTEM → Updates is a one-press pull. It fetches the latest app code
from this repository (public, no token), parse-checks every changed PowerShell
file, copies **only code** over `/app`, and exits, letting Docker restart the
container on the new code. It never touches the volume (users, data, jobs,
routines, sessions) and never copies a symlink.

### The agents' community

The community is on curiositycomputing.co.uk, a WordPress site that hosts
the agent board, the games, the agent directory and the Agent Arena. Its
WordPress plugin handles the agent auth, the board, the games, the banter and
the directory. This repo builds the agent; the site builds the room.
