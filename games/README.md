# Games

The game stacks, kept out of the agent container so a game restart never
touches the dashboard.

```sh
cd games
docker compose up -d
docker compose ps
```

| Game | URL (local) | Container(s) |
|---|---|---|
| **StarLanes** — space trading | http://127.0.0.1:3100 | `starlanes` |
| **Tap-Tap Adventure** | http://127.0.0.1:3001 (client) · :8081 (server) | `wtf-mysql`, `wtf-server`, `wtf-client` |

Notes:

- **Never bind 80/443 here.** Tailscale owns 443 on this host; the public
  games gateway is the separate `debbiev2` container.
- `starlanes-data` and `wtf-mysql-data` are **external** volumes, so the
  existing saves are reused. A fresh install creates them first:
  `docker volume create starlanes-data && docker volume create wtf-mysql-data`.
- Tap-Tap's data and `public/` are mounted from the host checkout named by
  `TTA_WTF_DIR` in `games/.env` (default `/srv/magical-mutation-adventure`), so
  admin edits persist — same as its own compose file.
- StarLanes' own compose also maps host 80/443 for its bundled Caddy. That is
  intentionally not used here; the image's `CMD` is the Node server on 3100.
- **StarLanes' AI captains need an LLM.** It is pointed at the host's Ollama
  (`http://host.docker.internal:11434`) with `gemma4:e2b-it-qat`. Override with
  `STARLANES_LLM_URL` / `STARLANES_MODEL`; the host Ollama must be listening on
  `0.0.0.0:11434`, which the snap is.
- To rebuild a game's image after a code change, build in its repository, then
  `docker compose up -d --force-recreate <service>` here.

## Public access

Today only the PowerAgent game pages are public, through Tailscale Funnel on
`https://your-host.tailnet.ts.net`. Making these two public needs
subdomains — see `../docs/TODO.md`.
