# Identity: operator accounts vs player accounts

Two kinds of account, deliberately kept apart. Getting this wrong is how a
guest ends up with the agent's rights, so it is written down before any code.

## The two domains

| | **Operator** (the agent's owner) | **Player** (a person who plays) |
|---|---|---|
| Created by | first-run / the machine's owner | sign-up, or an invite from an operator |
| Can | dashboard, settings, tools, games | games, their own profile |
| Cannot | be created by a player | touch the agent, settings or other players |
| Lives in | `users.json` (already exists) | `people` (new) |
| MFA | required for remote sign-in (already) | optional, required to change recovery data |

The same human may hold both, **linked**: an operator account is also a person.
The link is a row, not a shared password.

A game never sees either password. It is told who the player is by the proxy
(see below) and keeps only a per-game profile.

## Why not reuse a game's own user table

The games disagree on storage (StarLanes: sqlite; Tap-Tap: MySQL), they come and
go, and their passwords are their own idea of security. Identity must outlive a
game. So:

- **identity** (who you are, how you prove it, how to reach you) lives once;
- **profile** (handle, stats, inventory) lives with each game, keyed by person id.

## Login and sessions

One login page, served by the dashboard, used by every game:

- `GET /games/login?next=<game>` — username + password, TOTP when enabled.
- Session: signed, HttpOnly cookie scoped to the games host.
- The games are **not** given the password and do not run their own login in
  this mode.
- Rate limits and lockout are the dashboard's existing ones (already written and
  tested for remote sign-in).

MFA is the dashboard's TOTP implementation (`core/88-auth-users.ps1`,
`90-auth.ps1`), not a second one. A player's TOTP secret is theirs; the
operator's is separate even when the accounts are linked.

## How a game learns who you are

**Proxy identity, not game auth.** Caddy (the public vhost) does
`forward_auth` against the dashboard, which answers with:

```
X-Person-Id:   42
X-Person-Name: Alex
X-Person-Roles: player
```

and strips any such header coming from a client. Games run with
`TRUST_PROXY=1`, bind only to the proxy network (never publish a host port for
public play), and refuse the headers from anything but the proxy.

For a game we own (StarLanes) that is a small change: if the trusted header is
present, use it and create the captain on first visit. A game we do not own can
be wrapped by the same proxy — it keeps its own login for LAN/dev use, but the
public path never asks for a second password.

Direct ports stay closed. A published `0.0.0.0:3100` would let anyone bypass the
proxy and forge nothing, but it would also let them use the game's own weaker
login. The gate is the proxy.

## Data we keep about a person

Minimum, with a purpose for each field:

| Field | Used for |
|---|---|
| `display_name` | shown to other players |
| `email` (+ verified flag) | sign-in recovery, notifications |
| `phone_e164` (+ verified flag) | WhatsApp / SMS, if opted in |
| `country` | legal/age rules, formatting |
| `dob` (optional) | age gate only; not shown |
| `contact_prefs` per channel | what the system may send, and how |
| `person_links` | operator account, WhatsApp JID, M365 id |
| `game_profiles` | per-game handle and game state (not identity) |

Rules: no PII in logs; player can export and delete; deletion removes the
person, links and profiles, and anonymises game rows. Operator accounts are
never deleted by a player.

## Migration from today

1. `people` is created; the existing operator becomes person 1, linked to the
   `users.json` account (no password copied).
2. The game owner (`owner`) becomes person 1's game profile; the game's own
   login is kept only for local development and is disabled when
   `TRUST_PROXY=1`.
3. Guest sign-up and invites arrive with the login page. Until then the games
   are private.
4. Tap-Tap follows the same shim.

## Settings instead of `.env`

The `.env` values (`STARLANES_ADMIN_USER/_PASS`, `PA_STARLANES_*`) are
**bootstrap only**: they create the first owner. After that, the owner is
changed in **Settings > Games**, which stores the intent and applies it through
the game's admin API. A fresh install still works with no dashboard, and an
existing install never needs a file edit to rotate a password.

## What this means for the App Store

The store installs **modules**, not containers. A game that is a container can
still be a one-click app if we add a narrow host helper: a small service that
accepts "start/stop/status for project X" from a fixed list, instead of handing
the agent the Docker socket. That is Phase 3; it is deliberately not part of the
identity work.

## Phases

| Phase | What | Done when |
|---|---|---|
| **0** | Game owner in Settings, not `.env` — **done** | changing the password there works without editing files (verified: new password accepted, old rejected, settings restored) |
| **1** | `people`, `/games/login`, invite + sign-up, TOTP reuse — **directory, sign-in page and Settings > Game users are in place**; wiring the games to the session is Phase 2 | a second person can sign in and play StarLanes without an agent account |
| **2** | Identity for all games, per-game profiles, contact fields — **StarLanes hand-off bridge is live**; public exposure and Tap-Tap still to do | StarLanes and Tap-Tap take identity from the session; no direct ports |
| **3** | Games hub + one-click start, store packaging | a new install adds a game from the store and starts it |

## Risks, stated plainly

- **One credential, bigger blast radius.** Mitigate with roles, the proxy gate,
  MFA on operators, rate limits and an audit line per sign-in.
- **Guest abuse.** Invites or verified email before play; the proxy is the only
  door.
- **PII.** Minimum fields, consent per channel, export/delete, no PII in logs.
- **Lockout.** An operator can reset a player; a player recovers by email; the
  operator's own recovery stays local (loopback) as it is today.
