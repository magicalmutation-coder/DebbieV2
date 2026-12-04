# DebbieV2 documentation

This folder is the map. Each file owns one subject; if you are about to change
something and cannot find it here, that is a documentation bug — add the entry.

| Document | What it answers |
|---|---|
| `../README.md` | what DebbieV2 is, how to run it, what is in the image |
| `DEPLOY.md` | first run, host-specific values, Funnel, NAS |
| `GAMES.md` | the game stacks, StarLanes, its owner account and telemetry |
| `IDENTITY.md` | operator vs player accounts, one login for the games, MFA, PII |
| `MENUS.md` | the tab bar, custom menus, and the app-actions menu |
| `STORE.md` | how an app is packaged, hashed, published and installed |
| `SECRETS.md` | what must never be committed, where secrets live, how to audit |
| `PRIVACY.md` | what a run may send off this machine, and how to mark a project public |
| `M365.md` | Microsoft 365 / Graph setup for a new install |
| `PORTING.md` | Windows-only call sites and their Linux replacements |
| `CODER.md` | the coding loop: search, repo map, apply-patch, tests, plan gate |
| `SANDBOX.md` | the host sandbox service: throwaway containers and sessions |
| `TODO.md` | open work, written so it can be picked up cold |

`app/docs/` is the original PowerAgent documentation (the dashboard's own
reference). It is the authority on the app itself; this folder is the authority
on the container, the games and the store.

## Change map

| I want to change… | Edit | Then |
|---|---|---|
| a game's port or URL | `games/docker-compose.yml`, and `GAME_PORT` in `app/modules/starlanes/starlanes.html` | `cd games && docker compose up -d` |
| the model StarLanes' captains use | `games/.env` (`STARLANES_MODEL`) | `docker compose up -d --force-recreate starlanes` |
| the game's owner account | `games/.env` **and** `.env` (both `*ADMIN_USER` / `*USER`, `*PASS`) | restart the game; the sync rewrites the row |
| which menu an app sits under | right-click the app (or its **⋯** button) → **Under …** | nothing — it writes `module.json` |
| the dashboard's look | the `theme` app in the `pas` store (`pas/theme/themes.json`); see `app/docs/THEMES.md` | bump its version, republish, reinstall |
| a menu on the tab bar | right-click the bar → add/rename/delete | nothing — `data/menus.json` |
| what the agent can see of StarLanes | `app/modules/starlanes/starlanes.psm1` (`Get-StarLanesTelemetry`) | rebuild the dashboard |
| a published app | bump `version` in `app/modules/<name>/module.json` | republish (see `STORE.md`) |
| the public host name | `.env` (`PA_TLS_DOMAIN`) | restart; re-run `tailscale funnel` if the name changed |
| an install-specific value (email, place, URLs) | `.env`, not settings or code | restart; `apply-env.py` writes it |
| anything secret | never the repo — see `SECRETS.md` | rotate, then audit |
| what may leave the machine | `app/agent/20-jobs.ps1` (`New-AgentJob`), `app/agent/10-helpers.ps1` (`Test-EngineOffDevice`) — see `PRIVACY.md` | rebuild the image |

## House rules

1. **Docs change in the same commit as the code.** A commit that adds a page,
   route, setting or menu and does not touch the doc has left the repo less true.
2. **Never commit a `.env`, a token, or a personal path.** `SECRETS.md` lists the
   patterns and the audit commands; run the audit before publishing.
3. **A route is a promise.** If a page is reachable at `/foo`, `/foo` is served
   and `/foo.html` is not.
4. **Examples use neutral names** (`owner`, `you@example.com`, `/home/user`).
   Real values belong in the untracked `.env` files.
