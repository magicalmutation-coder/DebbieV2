# Games: containers plus thin apps

The games are **not** part of the agent container. Each one is a separate Docker
stack with its own port, saves and restart policy; the dashboard only carries a
small app that shows it and offers a link.

```
games/docker-compose.yml          the game stacks (StarLanes, Tap-Tap Adventure)
app/modules/starlanes/            the launcher app: page, status route, tool
pas/starlanes/                    the same app, published to the App Store
```

## Why the split

- A game restart or rebuild must never touch the dashboard, its jobs, its M365
  session or its models.
- The games are heavy (Java, Ruby, MySQL, Node) and have their own upgrade path.
- StarLanes' pages use **absolute links** (`/login`, `/home`), so it must keep
  its own origin. The launcher embeds it in an iframe rather than proxying it
  under a path prefix, which would break those links.
- The App Store copies a module folder into `modules/`. It has **no Docker
  access**, by design — mounting the Docker socket into the agent container
  would give the agent root-equivalent control of the host. So the store ships
  the launcher and documents the container step.

## Install the game

```sh
cd games && docker compose up -d
# or, from a store install:
docker compose -f games/starlanes.compose.yml up -d
```

| Game | Ports |
|---|---|
| StarLanes | 3100 |
| Tap-Tap Adventure | 3001 (client), 8081 (API), MySQL internal |

Nothing binds host 80/443: Tailscale owns 443 on this box.

## The LLM for StarLanes

StarLanes asks an Ollama server for its AI captains' behaviour:

```yaml
STARLANES_PROVIDER: ollama
STARLANES_LLM_URL: http://host.docker.internal:11434
STARLANES_MODEL: gemma4:e2b-it-qat
```

`host.docker.internal` is added via `extra_hosts: host-gateway`. The host's
Ollama must be listening on all interfaces (`0.0.0.0:11434`, the snap is).

## Installing the app from the store

Apps → App Store → pull `pas` → **StarLanes**. The card is marked **needs
Docker** (the manifest declares `"requires": ["docker"]`) and the install
dialog says the game is a separate container that the install does not start.

After install, open **Apps → StarLanes**. It shows the game's status, embeds it,
and gives the agent a `starlanes_status` tool.

## Public access

Today the private dashboard and the games are reachable over the tailnet. Making
the games public needs subdomains; see `TODO.md` item 1.
