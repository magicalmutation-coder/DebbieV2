# Games: one bundled game, one external

**StarLanes ships inside the agent container.** The whole product is one image
and one volume: `entrypoint.sh` starts the game on `127.0.0.1:3100`, restarts it
if it exits, and logs to `/data/logs/starlanes.log`. Caddy and the launcher talk
to it over loopback, so its port is never published.

**Tap-Tap Adventure is still its own stack** (`games/docker-compose.yml`): a
Next.js client, a socket.io server and MySQL are too much to weld into the agent,
and its client wants Caddy to split `/socket.io/` off to the game server (see
"A game can be two processes" below).

```
Dockerfile                        node20 stage + games/starlanes -> /app/games/starlanes
scripts/sync-starlanes.sh         copies the game repo into the build context
entrypoint.sh                     starts StarLanes (PA_STARLANES=0 turns it off)
games/docker-compose.yml          Tap-Tap; the StarLanes service is kept, commented
app/modules/starlanes/            the launcher app: page, status/telemetry routes, tools
```

The **apps** are documented in `MENUS.md` (where they sit on the bar) and
`STORE.md` (how the package is published). This file is about the runtime.

## Why StarLanes is bundled and Tap-Tap is not

| | StarLanes | Tap-Tap |
|---|---|---|
| runtime | one Node process, sqlite | Next.js + socket.io + MySQL 8 |
| size | ~0.5 GB | ~3.9 GB across three images |
| needs | nothing external | a database server beside it |

One container is portable; the deciding question is what has to be inside it. A
game that is a single process and a single file is cheap to bundle. Three
services, one of them MySQL, would make the agent image ~10 GB and make every
game restart an agent restart.

**Node version matters.** The agent image's own Node is 18; `better-sqlite3` is a
native module and the game's binding is built for Node 20 (ABI 115). The image
therefore carries a Node 20 binary at `/usr/local/node20/bin/node` and starts the
game with it. Building the game's `node_modules` in the image (not copying them)
is what keeps that correct.

### Moving the database in (the WAL trap)

The standalone game ran in WAL mode, so its recent writes - every account,
password and setting - lived in `starlanes.db-wal`, not in `starlanes.db`.
Copying only the `.db` file gives you a database from an earlier checkpoint, and
if a `-wal` from a freshly created database is present, SQLite replays *that*
over your copy and the data silently vanishes.

Migrate `.db`, `.db-wal` and `.db-shm` **together**, with nothing holding the
database open:

```
docker stop debbiev2
sudo cp /var/lib/docker/volumes/starlanes-data/_data/starlanes.db* /home/operator/migrate/
docker run --rm --entrypoint sh -v debbiev2_debbiev2-state:/data -v /home/operator/migrate:/src \
  debbiev2:local -c 'mkdir -p /data/starlanes && cp /src/starlanes.db* /data/starlanes/'
docker start debbiev2
```

The old `starlanes-data` volume is left alone as the backup. Note the compose
project prefix in the volume name: `debbiev2_debbiev2-state`, not
`debbiev2-state`.

## What a game costs in inference

A running table is the most expensive automation in the app, so each part is
paid for deliberately:

- **The tick is free.** `games tick` is an `action` routine
  (`Sync-GamesSetup` in `modules\games\games.psm1`): the timer calls the
  `games_tick` tool directly, with no model and no job. Do not turn it back into
  a scheduled run - as a run it was 288 model calls a day just to invoke one
  tool.- **Bot turns are local.** `games.model` names the model for a bot seat
  (Games > Bot turns, blank falls back to Tool work). Set it to a local model:
  a move is one short decision, nobody is waiting on it, and the alternative is
  a cloud call per seat per tick. `games.followLastModel` is an explicit switch,
  not a default, because following the dashboard's last model can put cloud
  back in the loop.
- **The narrator is local.** `games.narratorModel` writes the one-line host
  commentary; blank means `model.chat`, which is the cloud chat model. Name a
  small local model here too.
- **The engine follows the model.** Bot-turn jobs no longer guess an engine from
  `/api/settings`: they send the model name and let the job router resolve the
  provider (`Get-EngineForModel`). The old lookup read `modelList[].engines`,
  which that endpoint does not serve, so the tick answered "no provider lists"
  and never started a move.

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

**Tap-Tap's database is reachable as `mysql`, not only `wtf-mysql`.** The game's
own `server/config.docker.json` asks for host `mysql` (its compose calls the
service that). This compose file names the service `wtf-mysql`, so it carries a
network alias `mysql`; without it the server cannot resolve its database, the
connect failure is fatal, and the container restarts forever (`execDuration` 12s,
thousands of restarts). If you rename a service here, check what the app's config
asks for.

## The LLM for StarLanes

StarLanes asks an Ollama server for its AI captains' behaviour:

```yaml
STARLANES_PROVIDER: ollama
STARLANES_LLM_URL: http://host.docker.internal:11434
STARLANES_MODEL: gemma4:e2b-it-qat
```

`host.docker.internal` is added via `extra_hosts: host-gateway`. The host's
Ollama must be listening on all interfaces (`0.0.0.0:11434`, the snap is).

## The game's owner is the dashboard's owner

StarLanes seeds one admin account. That account is **the same person who owns
the dashboard**, not a separate captain.

**Change it in Settings > Games**, not in a file:

| Setting | Meaning |
|---|---|
| `games.starlanesUser` | the game's admin username |
| `games.starlanesPass` | its password |

The launcher signs in on the next telemetry read (within 5 minutes of opening
Apps > StarLanes, or on the next agent call). If the game's current password no
longer matches, it asks the game's internal endpoint to set it — authenticated by
a service token, so no old password is needed. Verified end to end: changing the
password in Settings makes the game accept the new one and reject the old one.

`games/.env` is **bootstrap only** (a fresh game database needs its first
account):

```ini
# games/.env   (gitignored)
STARLANES_ADMIN_USER=owner
STARLANES_ADMIN_PASS=<first password>
STARLANES_ADMIN_SYNC=0        # 0 once Settings owns it, so a restart cannot undo a change
STARLANES_AGENT_TOKEN=<same as PA_STARLANES_AGENT_TOKEN in the dashboard .env>
```

- `STARLANES_ADMIN_SYNC=1` applies the password on boot. It UPDATEs the password
  columns only — an authenticator already set up on that account keeps working
  (the game's own `upsertUser` is `INSERT OR REPLACE`, which would wipe 2FA).
- The game's account and the dashboard's account are still **separate stores**
  with separate sessions: changing one does not change the other.
- The internal endpoint (`POST /api/internal/owner`) only exists when the token
  is configured, compares it in constant time, and manages the admin account
  only. It is the primitive the player-identity work will also use.

## Telemetry: the agent can see the game

The launcher logs in to the game server-side (JSON `POST /login`, `starlanes`
cookie held in memory, refreshed every 20 minutes) and reads
`/api/games/trade/agent-snapshot`. Nothing is written; no game password ever
reaches the browser.

```ini
# .env, for the agent container
PA_STARLANES_URL=http://host.docker.internal:3100
PA_STARLANES_USER=owner
PA_STARLANES_PASS=<game admin password>
```

The same values are passed through `docker-compose.yml`; they must match
`STARLANES_ADMIN_USER` / `STARLANES_ADMIN_PASS` in `games/.env` or the game
answers 401 and the tool says so.

| Surface | What it shows |
|---|---|
| Page pills | ship, credits, energy, sector, captain count, charted sectors |
| `GET /api/modules/starlanes/captain` | `captain`, `galaxy`, `captains[]`, `ms` |
| `starlanes_captain` tool | one sentence the agent can quote: ship, credits, energy, hold, position, galaxy counters, other captains |
| `starlanes_status` tool | up/down, HTTP status, latency, page title |

The snapshot is the game's own galaxy tick, which costs ~1 s, so the module
caches it for 10 seconds.

If the launcher reports **"the game rejected the login"** while the password in
both `.env` files is the same, the game's user row has drifted from its
environment (seen once on this box). Restart the game — its boot sync rewrites
the row and now prints `verifies: true|false`, so the log says whether the
password actually took:

```sh
cd games && docker compose restart starlanes
docker logs starlanes --tail 3
```

The launcher itself is deliberately conservative: it never retries a rejected
login more than once a minute, because the game counts failed logins and would
lock the owner out. A move made in the game appears within that window;
`refresh` on the page re-reads it after the cache expires.

## Where it lives on the bar

StarLanes is filed under the **Games** menu (`"tabGroup": "custom:games"`), not
under Apps, so it sits beside Game House. Any app can be moved to any menu on
the bar: open its **App actions** menu (the **⋯** on the tile, always visible now,
or a right-click) and use the **Place it** picker. It is one select rather than a
row per menu - ten "Under X" rows made that menu taller than the screen - and it
shows the app's current home with a tick. If a menu is deleted, its apps move back
under Apps; if a manifest names a menu that does not exist, the app gets its own
tab instead of disappearing. **Uninstall (move to trash)** is the second item,
directly under Open.

## The live badge and the tick

Two different questions, one route. `GET /api/modules/games/live` answers both:

```json
{"ok":true,"live":1,"botDue":0,"yourTurn":1,
 "games":[{"id":1,"pack":"chess","title":"First table","turn":0,"kind":"human","who":"operator"}]}
```

- **The header badge and the ticker** name the table and whose move it is:
  *"1 live game: First table (chess) - your move"*, not a bare count. Clicking it
  opens the Game House tab.
- **The `games tick` routine** only starts a move for a game where a **bot** is on
  turn (`botDue`), not merely where a game is live. The precheck `games-live`
  runs first, so a table waiting on the operator costs nothing: no model call, no
  run, no log line. This box spent days ticking a chess game nobody was playing.
- The tick is one run, `routine-games tick`, filed under **Automated**. It reopens
  the same transcript instead of leaving a new run in the list every five minutes,
  and it runs the tool directly - no model turn to decide to call one tool.

## Pausing both games

`POST /api/modules/games/power` `{"paused":true|false}` writes or removes
`/data/games-off` and stops or starts the processes. The Game House header has the
button ("pause games" / "resume games"). The marker is the part that matters: both
games are supervised by restart loops in `entrypoint.sh`, so killing the process
alone brings it back five seconds later. With the marker in place they stay down;
removing it brings them back without a restart. `GET` on the same route reports
the state plus live port probes for 3100 and 3001.

Verified: pause -> both ports down and still down after fifteen seconds, marker
present; resume -> StarLanes 200 within about ten seconds, Tap-Tap follows as its
MariaDB and Next processes come up.

## Installing the app from the store

Apps → App Store → pull `pas` → **StarLanes**. The card is marked **needs
Docker** (the manifest declares `"requires": ["docker"]`) and the install
dialog says the game is a separate container that the install does not start.

After install, open **Apps → StarLanes**. It shows the game's status, embeds it,
and gives the agent `starlanes_status` and `starlanes_captain` tools. The store
package carries the same module (version 1.1); its README repeats the owner and
telemetry variables above.

## Adding another game

1. **Add a service** to `games/docker-compose.yml`: its own port, its own named
   volume, `restart: unless-stopped`. Nothing may bind host 80/443 — Tailscale
   owns 443 on this host.
2. **Give it a home on the bar.** A game with a real UI is best as a launcher
   module (copy `app/modules/starlanes/`): page, status route, one or two tools,
   `"requires": ["docker"]`, `"tabGroup": "custom:games"`.
3. **If it needs an LLM**, follow the StarLanes pattern: an env var for the base
   URL and model, `extra_hosts: host.docker.internal:host-gateway`, and point it
   at the host's Ollama. Do not start a second Ollama inside a game container.
4. **Document it here**: a row in the table above, its port, and what the launcher
   needs. A game nobody can find is a game that does not exist.
5. **Do not** put the game inside the agent container. The split is the point:
   game restarts cannot touch jobs, M365 sessions or models.

## Player accounts

Players are **not** operator accounts. They live in the `people` table of
`jobs/games.db` and are managed in **Settings > Game users**: add, edit contact
fields and notes, block/unblock, reset a password, remove. Passwords are
PBKDF2-SHA256; five wrong attempts lock a player for five minutes.

They sign in at **`/games/login`** (public page, separate from the dashboard
login). A successful sign-in sets `pa_person`, a signed, HttpOnly cookie valid
for seven days; `GET /api/modules/gameusers/me` says who it is. Games do not see
the password.

A player can switch on an authenticator from the same page after signing in:
it shows a QR and the secret, and the account only turns "2FA on" once a code
is entered. From then on, sign-in requires the six digits (verified: password
alone returns 401, password + code returns 200). Turning it off also needs a
current code.

### Signing a player into a game

`/games/login` is served publicly (the Caddy vhost allows that page and the four
routes it needs: `login`, `me`, `logout`, `bridge`). "Play StarLanes" on that
page asks the dashboard for a **90-second signed hand-off** and redirects the
browser to the game's `/auth/bridge`, which verifies it with the shared service
token, creates the local account (with a password nobody knows) and issues the
game's own session. The player never types a second password, and a bridged
account cannot be the game's admin.

Verified on the LAN: player `bob` → bridge → StarLanes `whoami` says `bob`,
non-admin, `/home` 200.

On a **named site** the hand-off stays on the same origin
(`https://lanes.<domain>/auth/bridge`), so the player's cookie and the game's
links agree. Settings > **Caddy sites** lists those names (host, upstream, TLS
mode, sign-in on/off), and Apply rewrites `/data/caddy/sites.json`, regenerates
the Caddyfile and reloads Caddy. The names are therefore editable, not baked
into the image. `tls internal` means Caddy's own CA; trust
`/data/caddy/storage/pki/authorities/local/root.crt` to remove the browser
warning, or use `auto` once a name is reachable from the internet on port 80.

The **public** Funnel host still cannot reach the game: it has no name for it.
That needs the DNS records pointing at a public address (not the LAN one) and
port forwarding, or a tunnel — the subdomain work in `TODO.md`.

The Game House's invite links (`/play/`, `/api/modules/games/*`) are unchanged
and still work without an account.

### The player hub at `/games`

A signed-in player lands on `/games`, which lists the games the operator has
published and nothing else. The list is rows in `hub_games`, edited in
**Settings > Game users > "Games on the player hub"** — so adding or hiding a
game needs no code change and no restart.

A card for a game that has an identity bridge links to
`/api/modules/gameusers/bridge?game=<key>`, so the player arrives in the game
already signed in. A game without a bridge is linked at its own address and
keeps its own login. Which is which comes from `Get-BridgePort` — the same
function the bridge route uses, so the card and the route cannot disagree.

The address a card points at is resolved in this order:

1. the row's own `url`, if the operator typed one;
2. `games.starlanesUrl` / `games.taptapUrl` from Settings > Games;
3. `https://<game>.<PA_GAMES_DOMAIN>`.

A row that resolves to nothing is **left off the hub** rather than shown as a
dead link; Settings shows it as "cannot resolve - hidden" so the operator can
see why.

The bridge redirect uses the configured `games.<key>Url` as its base. That
matters behind Funnel: the hub's own host and the loopback port mean nothing to
a guest, so an operator-set public address is the only one that works.

### Publishing a game to the internet

The Funnel vhost serves the hub, not the games. To let a guest actually play,
the game needs a public address of its own. StarLanes gets one on a second
Funnel port, without moving off loopback:

```sh
# the port publish lives in docker-compose.yml:
#   - "127.0.0.1:13100:3100"      # bundled StarLanes, host loopback only
sudo tailscale funnel --bg --https=10000 http://127.0.0.1:13100
# then Settings > Games > StarLanes address =
#   https://<machine>.<tailnet>.ts.net:10000
```

Two details that matter:

- **13100, not 3100.** The bundled game runs *inside the `debbiev2` container*
  on its own 3100. A standalone `starlanes` compose stack also publishes host
  `3100`; pointing Funnel at `127.0.0.1:3100` would serve that other instance,
  which has a different database and no bridge token. The loopback publish of
  the bundled one is `127.0.0.1:13100`.
- **Loopback, not `0.0.0.0`.** The game must not also be open on the LAN: the
  only way in should be the hub's signed hand-off.

Because that address is reachable by anyone who learns it, the game's own
sign-up is closed in `docker-compose.yml`:

```yaml
      STARLANES_ALLOW_REGISTER: "false"
```

With registration closed, `POST /register` answers 403 and the only way in is
the hub's hand-off. Tap-Tap has no bridge, so publishing it publicly means its
own login is the front door; leave it hidden on the hub until it has one.

### What was actually verified

`scripts/probe-public.sh` is the anonymous check: run it from the host and it
prints what a stranger sees, one line per route. It should be all OK after any
deploy that touches auth, Caddy or `gameusers`.

Verified on 2026-12-03, over the public Funnel name:

- `/games/login`, `/games` and `/` answer 200; `/login` is the static landing
  fallback, not the dashboard.
- `me`, `games` and `bridge` answer 401/401/302 without a session.
- `list`, `catalog`, `add`, `/api/settings`, `/api/agent/chat` and `/api/jobs`
  answer **404 from Caddy** — not routed at all.
- Sign-up returns no session; the row stays `pending` until the link is opened.
- 16 checks on the player path, end to end from loopback: sign-up → pending →
  login refused → link confirms → single use → login works → catalogue answers
  → five wrong passwords lock the account → sixth sign-up from one caller 429.
- 10 checks over the public name: sign in, hub lists only what is published,
  the bridge redirects to `https://…:10000/auth/bridge`, StarLanes accepts the
  token (`/me` names the player, `/home` is 200), `POST /register` is 403, and
  the hub API is 401 unsigned.

## Public access

Today the private dashboard and the games are reachable over the tailnet. The
public Funnel host serves the player hub, sign-in and sign-up; making a
particular game reachable there needs the address above. See `TODO.md` item 1
for the subdomain work.

## Tap-Tap: three processes, one container

StarLanes is one HTTP server on one port. **Tap-Tap is three**: MariaDB, a
socket.io game server on `8081`, and a Next.js UI on `3001`. All three now run
*inside the `debbiev2` container*, started by `scripts/taptap-start.sh` and gated
on the app being installed — the same arrangement as StarLanes, and the reason
the old `wtf-mysql`/`wtf-server`/`wtf-client` trio is retired.

The database is MariaDB **in this container**, not a second one, because Tap-Tap
was written against MySQL and its data layer is 33 KB of hand-written SQL:
bundling the engine is a packaging decision, porting the queries would be a
rewrite of a working game. It listens on loopback only.

Everything the game owns lives in `/data/taptap`: `mysql/` (the database),
`server/` (the server tree, *including* its `data/`), `public/` (sprites and map),
`config.json` and `secrets.env`. The server tree has to live there whole rather
than being symlinked piecemeal: the game loads its item, quest and monster
definitions as JavaScript modules with relative imports, and Node resolves
through a symlink to the real path — so `data/` moved to another directory depth
breaks every one with `ERR_MODULE_NOT_FOUND`.

Its client connects to `wss://<page host>` when the page is served over https
(`client/network/socket.js`), so the proxy still splits the two ports:

```json
{"host": "ttg.example.co.uk",
 "upstream": "127.0.0.1:3001",
 "api": "127.0.0.1:8081",
 "api_paths": ["/socket.io/*", "/api/*"],
 "tls": "internal", "auth": true}
```

`api`/`api_paths` are optional; without them every path goes to `upstream`. With
them, `caddy-config.py` emits a `@gameapi` matcher ahead of the page proxy.

**The symptom when this is missing is not an error page**: the client loads, the
login screen appears, and it never connects - the socket is requested from the
page's own origin and there is nothing there. Check it with

```
curl -sk --resolve ttg.<domain>:443:<box-ip> \
  "https://ttg.<domain>/socket.io/?EIO=4&transport=polling"
```

which must answer `0{"sid":...}`, and with a WebSocket upgrade forced to
HTTP/1.1 (`--http1.1`) which must answer `101`. Over HTTP/2 a bare upgrade
attempt returns `400`; browsers use HTTP/1.1 for `ws`, so that is not a fault.

`Settings > Caddy sites` does not edit these two fields, so `Set-CaddySites`
keeps whatever is on disk for a host when the page saves without them - a save
must not quietly unhook Tap-Tap's socket server.

Tap-Tap has **no player hand-off yet**: `/auth/bridge` is StarLanes-only
(`Get-BridgePort`), so guests register in the game itself. Wiring it means
teaching that function the Tap-Tap port and giving the game a bridge route.
