# Games

The four game stacks, kept out of the agent container so a game restart never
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
| **D-World** | http://127.0.0.1:8088 (8080 is the Ollama WebUI snap) | `dworld` |
| **SpaceBattle** | http://127.0.0.1:3019 (viewer) · :9091 / :9092 (players) | `sb-p1`, `sb-p2`, `sb-viewer` |

Notes:

- **Never bind 80/443 here.** Tailscale owns 443 on this host; the public
  games gateway is the separate `debbiev2` container.
- `starlanes-data` and `wtf-mysql-data` are **external** volumes, so the
  existing saves are reused. A fresh install creates them first:
  `docker volume create starlanes-data && docker volume create wtf-mysql-data`.
- Tap-Tap's data and `public/` are mounted from
  `/home/user/magical-mutation-adventure`, so admin edits persist — same as its
  own compose file.
- StarLanes' own compose also maps host 80/443 for its bundled Caddy. That is
  intentionally not used here; the image's `CMD` is the Node server on 3100.
- To rebuild a game's image after a code change, build in its repository, then
  `docker compose up -d --force-recreate <service>` here.

## Public access

Today only the PowerAgent game pages are public, through Tailscale Funnel on
`https://your-host.tailnet.ts.net`. Making these four public needs
subdomains — see `../docs/TODO.md`.
