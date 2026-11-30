# Todo - decisions and open work

One page, so a decision does not live only in a conversation. Each item says what
it is for and who owns it. When one is done, **delete it here and put the fact in
REFERENCE/SESSIONS** in the same change; a todo that quietly rots is worse than
no todo.

Last reviewed: 2026-11-26.

## The order from here (operator, 2026-11-26)

Dawn and the app awareness are in; the next work is **access**, not another app.

1. **Login log, admin alerts and conditional access** (core auth) - **built
   2026-11-26.** Password + TOTP were tested end to end (create user, TOTP,
   302 + `pa_session`, five failures -> lockout, remote proxy -> 302/401).
   `jobs\auth.log` now records every attempt/client/result, `GET /api/auth/log`
   feeds the Security panel, `auth.allowCidrs` / `auth.denyCidrs` gate
   reachability before the login form (deny wins; loopback exempt), and
   `auth.alertEmail` / `auth.alertWhatsApp` / `auth.alertFailures` /
   `auth.alertOnNewIp` send a rate-limited alert through Graph/WhatsApp, with
   `jobs\auth-alerts.log` as the record even when delivery fails. The Security
   panel now lists every account with last sign-in/client and supports password,
   rename, authenticator, unlock, remove and **sign out all**; remote sign-in
   requires an authenticator (`auth.requireTotp`), and
   `pwsh -File .\reset-password.ps1 -User <name>` recovers a lost password
   locally without dropping MFA. Still to prove: one real alert to the
   operator's own address, and create `owner` with TOTP.
2. **A TLS app (`modules\tls`, "Caddy-like") - built and issuing 2026-11-26.**
   Caddy v2.11.9 is installed under `modules\tls\bin`; the Caddyfile is generated
   from Settings > **TLS and HTTPS** (domain, Let's Encrypt email, upstream,
   listen address, HTTP/HTTPS ports, staging, auto-start). The **production**
   certificate for `agent.example.com` issued at 2026-11-26 19:37
   (`CN=agent.example.com`, issuer `Let's Encrypt YE1`, expires 2027-02-24)
   and `https://agent.example.com/` answers **302 `/login`** with HSTS and
   `Via: Caddy`. `tls.bind` is `192.168.123.132` because `tailscale serve` holds
   443 on the tailnet address. **Remaining:** give this PC a DHCP reservation for
   `192.168.123.132` (it changed from `.152`, which made Caddy exit with
   "address not valid"); create `owner` on loopback with TOTP before anyone can
   sign in remotely; the Windows Firewall still has two `caddy.exe` inbound
   **Block** rules even though the ACME challenge succeeded, so clean those up
   before trusting LAN reachability. The status probe used to look at
   `127.0.0.1:443` and report "no certificate" while https worked; it now probes
   the bind address.

   **Domain fact:** `agent.example.com` public A = `203.0.113.10`; the local
   UniFi resolver = `192.168.123.132` (this PC); the proxy binds that address.
3. **Store publish hardening** - **exclude, version bump and `noPublish` done
   2026-11-26.** Publish copies source only (`.venv`, `__pycache__`,
   `node_modules`, `*.pyc`, logs and a manifest's `publishExclude` such as TLS
   `bin`/`data`) and raises the manifest version before the copy. A manifest with
   `"noPublish": true` is refused outright, before any bump - **Dawn is private
   that way**, and it is not in the store. Still open: an app update does not
   refresh its existing bot's `handles` (TODO 9).
   **The store is live and curated (2026-11-27):** `pas` is public at
   `github.com/magicalmutation-coder/pas`, **14 apps** - the nine avatar and
   personality packs plus `home`, `satellite`, `scicalc`, `tuya` and `vulnscan`.
   The operator named the core set, and `Remove-StoreApp` took the other **41**
   out in `db82b9e`: an app that ships with poweragent was a duplicate in a store
   that exists to install things onto it. Removing is curation, not uninstalling.
   A batch publish is deliberate, not automatic - nothing pushes the store on its
   own.
   **Fixed on the way:** `Import-FeatureAppPackage` refused every page-less
   package, so installing notes/rss/browser/contacts/rag and a dozen others from
   the store failed on "the package has no &lt;name&gt;.html page". A page is now
   required only for `"pane": true` or for a package with no code at all
   (REFERENCE invariant 149).
   **Security (2026-11-27):** `docs\PAS_SECURITY.md` records what the store now
   enforces - content hash per package verified on install (`cc09ad5`), measured
   capability disclosure and a confirm dialog on every install, `main` protected
   against force pushes and deletion for admins too. **Deferred, in the review's
   phases:**
   - *Signed package updates* - reusing `packaging.key` (which already signs
     PowerAgent's own zips) per package, public half in the store, so a catalogue
     compromise cannot pass off a different build. The next real step.
   - *Signed commits* - needs a key on this machine first; enabling
     `required_signatures` today blocks `Publish-StoreApp`.
   - *CI on the PAS repo* - PSScriptAnalyzer + gitleaks on pull requests, the hash
     check on push.
   - *Sandboxed execution* - a page is same-origin by design (`pane: true`), and a
     `.psm1` runs in this process; a restricted runspace or worker per app is a
     re-plumb of the module contract, not a setting.
4. **Team room cohesion** (phase 5) - next. Trading 121 was built on 2026-11-26
   (`modules\invest`, see REFERENCE.md).

## Before exposing the HTTPS door (scan 2026-11-26)

Verified against the live box: only **TCP 80/443** are reachable from the public
address; 135, 139, 445, 3389 and 5357 are closed there. Caddy serves 443 with a
production Let's Encrypt certificate (TLS 1.3 only, A grade), HTTP 308s to
HTTPS, every remote `/api/*` is 401, `/` and `/tls` 302 to `/login`, `/login`
is 200, the app itself is on loopback 7795, `users.json` is ACL'd to the
operator, Caddy's admin API is off, and `Owner` has MFA on.

Still to do before calling it exposed:

- [ ] Set `auth.allowCidrs` to `192.168.123.0/24,100.64.0.0/10` (Settings >
      Security > Allowed client addresses) when ready.
- [ ] Set `auth.alertEmail` / `auth.alertWhatsApp` and prove one real alert.
- [ ] On the LAN/tailnet, RDP 3389 is open and its firewall rule allows any
      profile (WAN is closed). Restrict it to the LAN/tailnet, or disable RDP if
      unused; do not forward 139/445/3389 at the router.
- [ ] Confirm the UniFi forward is **only** 80/443 to `192.168.123.132`.
- [ ] Keep the DHCP reservation for `.132`; a Caddy bound to a stale address
      exits with "address not valid".

## The DebbieBot migrations (decided 2026-11-26, foundations in)

The infrastructure is in (`89ed62d`): python apps run as managed children behind
`/api/py/<name>/`, and an app can bring its own crew bot with `"bot": {…}` in its
manifest. What follows is one app per phase, in dependency order, each owning its
own bot. The rule for all of them: a folder with a manifest, secrets only in the
settings store, and nothing that can spend money, exploit a host or move a door
without an explicit enable.

1. **Home** (`modules\home`, bot `home`) - **built 2026-11-26.** One app for the
   house; the garage is its first section (vehicles, MOT/tax/insurance renewals,
   service history, mileage, a 30-day banner). `jobs\home.db`, tools `home_garage`
   (ask - writes) and `home_due` (allow - read-only, for routines), routes under
   `/api/modules/home/*`. The Home page carries its own lead-days setting
   (1-365, default 30, `jobs\home-settings.json`) and car fields - no core
   Settings entry. Tuya is its own app (`modules\tuya`) sharing this bot. The
   **daily garage check** is in `schedules.json`, pinned to `home`, and was run
   end to end: `home_due`, six steps, `done`, no approval prompt.
2. **UniFi** (`modules\unifi`, bot `netwatch`). Controller API: clients, devices,
   block/unblock, reboot, and a watchdog. Source: `unifi-routes.js`,
   `unifi-watchdog.js` (93 KB - the watchdog logic is the valuable part).
3. **Netwatch** (`modules\netwatch`, bot `netwatch`). The app that owns the LAN:
   nmap discovery + UniFi clients + ARP into one inventory, a diff on every scan
   (new device / new port / new service), and a *queued* quick `vuln_scan` for
   changed hosts. Extend `modules\vulnscan` rather than replacing it: CVE
   enrichment (NVD + CISA KEV), scan diff, HTML report, learned playbooks. Scope
   allowlist defaults to the local /24 and the tailnet; **no exploitation, no
   brute force**, ever, and quiet hours are respected.
4. **Trading 121** (`modules\invest`, bot `investor`) - **built 2026-11-26.**
   Portfolio/risk engine rather than Brian's learner: Trading 212 via HTTP Basic
   (paper = demo host, live = real host), read-only tools, a paper book in
   `jobs\invest.db`, and live orders behind a kill switch, a per-order cap, a
   daily cap, a ticker allowlist, a concentration limit and an audit row per
   attempt. `trading check` is a read-only routine pinned to `investor` (hourly by
   default, cadence in Settings > Trading) that reads and never orders. **The
   operator's real keys went in on 2026-11-26** and the
   live account reads (`invest_review`: two holdings, £12.88 total). **Caps and
   allowlist set 2026-11-27** (LLOYl_EQ, FB_US_EQ; £10 per order, £20 a day), so
   all five gates are green. **Telemetry is self-provisioning 2026-11-27**: the
   app creates its own `trading check` routine from `invest.checkMinutes` (hourly
   by default, 15/30 also offered, 0 off) via `"syncFunction"`, and records a
   value/cash/invested snapshot on each run. Still open, and both are real gaps
   rather than settings: (a) **no quote source**, so a ticker that is not
   already held cannot be sized and is refused - the first purchase of a new name
   needs a price feed, which is the same work as a screener; (b) at £13 the 25%
   concentration rule refuses every buy because Lloyds is already 59% of the
   account - usable from roughly £100, or by lowering `invest.maxPositionPct` on
   purpose.
5. **Team room cohesion** (port the mechanics, not the code). Already here:
   `team_messages` with channels, rooms, meetings, routing, delegation, lessons,
   crew map. Missing from DebbieBot's version: boards and cells, DMs,
   threads/replies, mentions, presence/typing, missions with review, kudos and
   per-run feedback, drag-a-message-to-a-bot dispatch, and ML stats.

   **The reference layout is `agent.example.com/#team`** (served from
   `Z:\debbiebot\app\team-chat.html`; the page needs a login, so read the served
   source rather than the rendered page). It is genuinely a different shape from
   ours and worth copying as a *shell*, not as code:

   - **Two columns, not tabs.** One full-height **feed** on the left which is the
     whole product - a group chat where every bot speaks, tool steps appear
     inline, and the log is the run list (there is no separate runs pane). The
     right is **one scrolling sidebar of small collapsible blocks**, each with a
     heading and a count, folded by section and remembered.
   - **The composer does the addressing.** `@Bot do the thing` dispatches to that
     bot, `@team …` to the whole crew, `@all …`/`!swarm` to a swarm, `!kudos Bot
     reason` posts to the board, and a message ending in `?` is answered by
     whoever claims it. `@` and `/` open autocomplete over the roster. A **Stop**
     button halts swarm chatter and autonomy mid-flight.
   - **Sidebar blocks, in their order:** open live swarm · Dawn (pentests) ·
     **Crew** (a row per bot: avatar, name, last line; click for a profile
     overlay with its kudos, playbooks and a direct-message button) · **Boards**
     (+ new, with a per-board message box that says "mention @Bot to get a bot
     reply") · **Cells** (spawned specialists working privately) · **Direct
     messages** · **ML** · **Dispatch watchdog** (+ reset) · **Alerts** ·
     **Calendar** · **Recurring missions** · **External activity** · **Kudos
     board** · **Learned playbooks** with per-bot counts.
   - **Details open in place.** A crew, kudos or playbook row opens an overlay;
     nothing navigates away from the feed.
   - **Bot Office** is a draggable floating panel with a canvas office the bots
     stand in, and **Bot Settings** is its own window.
   - **Header** carries connection state, the live swarm indicator, a voice toggle
     with a "tool detail" switch (speak tool steps, kudos and system lines), and a
     subscribe toggle per section.

   **A and B are done** (`modules\crew` + `agent\64-team.ps1`, 2026-11-26): one
   store with board/cell/DM channel kinds, the `@`/`!` grammar, kudos, profiles,
   playbooks, failed runs, routines, and a stop button. It is a **sub-tab of
   Chat** (`"tabGroup": "chat"`), and the right-click menu moves a page between
   Chat, LLM, Apps, Links and Comms. The tab-bar delay that hid module tabs was
   `/api/apps` probing the Copilot bridge and each python app's health: the tab
   bar now asks for `?light=1` (0.2 s instead of 2-4 s).

   What we keep from our own build: per-bot rooms and channels, the crew bar,
   `Get-CrewRoute` scoring, delegation depth limits, runbooks, the crew map, and
   every run having a transcript. What we take from theirs: the **chat-first
   shell** with the sidebar of boards, cells, DMs, missions, kudos, playbooks and
   the watchdog; the `@`/`!` composer grammar; overlays instead of navigation;
   and a stop-the-swarm control. Do **not** invent a second message store: it is
   `team_messages` plus channels, with boards, cells and DMs as channel kinds.

**Do not start an app before its bot exists**: add the `bot` block to the
manifest in the same commit as the folder, or the roster and the app drift.

**Game packs (built 2026-11-27, `modules\games`).** A game is a pack: a module
whose manifest declares `"game": { name, minPlayers, maxPlayers, teams }` and
whose `<pack>.psm1` exports `New-GameState`, `Start-Turn`, `Get-LegalMoves`,
`Apply-Move`, `Get-SeatView`, `Get-Winner`. The Game House host owns seats, turns,
the move log, notifications and `jobs\games.db`; the pack owns only rules. To add
a game to the library, write the pack and publish it to a store - the lobby picks
it up on the next read. `connect4`, `risk` and `yahtzee` are the reference
implementations (one move per turn; a multi-phase turn; and a roll/keep/score
turn with per-seat hidden scoresheets) - read them before writing a fourth.

**App-owned settings (open, 2026-11-27).** An app cannot ship a Settings section:
the schema is one array in `config.psm1` in the core, and `Get-ConfigView` reads
only that. So Trading's fields exist on any install of this build whether or not
the app is installed, and installing it into an older build gives its page, bot,
tools and routine but no Settings fields (defaults apply). The fix is a
manifest-declared `"settings": [...]` merged into `Get-ConfigView` for enabled
apps, stored under the same keys so `Get-InvestValue` does not change, with the
section disappearing when the app is disabled or removed. Until then, an app that
must be self-contained keeps its settings on its own page (the pattern Home uses
with `jobs\home-settings.json`).

## Proposals: let the bots improve the app, with the operator's say-so

**Built 2026-11-26** (`agent\65-proposals.ps1`, tool `propose`, the **Proposals**
block in the crew feed). Collection, review, approve, reject, scan, the operator's
own filing, the outcome back to the proposing bot, and shipping a decided app
from its card all work. What is still open:

1. **The foreman's sweep** (optional, weekly): a routine that reads the open
   proposals, merges duplicates and ranks them - without approving anything.
2. **A version bump on publish.** A store must not serve two different builds
   under the same version number; the publish step should raise the app's
   `version` before it copies the folder.

Why not let a bot just implement its own idea: a run that edits its own harness
with no approval is how a helpful suggestion becomes an unreviewed core change.
Approval is the whole safety property, so it is a button, not a threshold.

## Decided, not started

0. **The dashboard exits after its banner under the watcher - diagnosed, fixed in
   the diagnostics** (2026-11-29, owner: core session). The other session named the
   cause: `diag\research.ps1` killed **every** pwsh whose command line named
   `poweragent.ps1` and started its own on **7796**, which both killed the live
   `:7795` and overwrote `jobs\server.port`, so the watcher followed 7796. From a
   tablet that is indistinguishable from a crash: 502 until the next check.
   `cdp-handshake.ps1` has no such sweep in this tree. Fixed in `research.ps1`: it
   **reuses** the live 7795 (token from settings, `-Check` says what it would do),
   `-Fresh` stops only the process listening on the port, it starts on 7795 with
   `-StrictPort` and clears its own logs, and it never touches another port.
   `scripts\update-agent.ps1 -Now` remains the one deliberate killer. Watch under
   load: if a 502 returns with no `research.ps1` run, look at `-Now` and the update
   log next.

0. **Guest client: the next layer** (2026-11-29, owner: games session). `/play/`,
   the PWA and the Android shell are in (`docs\PLAY.md`); what is deliberately not
   there:
   - **a watch link is in** (2026-11-30, this round): one read-only key per table
     (`/play/?table=N&watch=K`), minted and rotated from the invite panel. `state`
     returns `watch: true` with no seat, no legal moves, the prose view omitted, every
     board move id cleared, and the state redacted through
     `Get-GuestState -Seat -1` (which empties every hand, quest, deck and afloat
     fleet). `chat` reads, `move` and a chat POST refuse. `tools\test-spectator.ps1`
     22 checks PASS. Still open:
   - **push notifications** - WhatsApp is the turn notice; a PWA needs a push
     service and subscriptions, and the APK needs FCM or a foreground poll;
   - **UDP/mDNS discovery** of nearby hosts. The lobby now draws a QR per seat, so a
     person in the room joins by scanning; discovery is for finding the house itself;
- **the rules panel is per pack, not per table.** A pack that changes a house rule
  must change `rules.md` in the same commit - the button is the only place a player
  reads the rule, so a stale file is a rule that no longer exists;
- **an agent can join a table without a code relay.** The code path assumes a human
  reads the message. A guest who runs poweragent could instead open the invite and ask
  the host to *approve the device* (the agent shows four digits, the host presses
  approve), which is the same `pa_guest` session with no SMS/WhatsApp round trip. Not
  built; the ticket and `game_claims` tables are the place it lands.
- **the agentmail bridge's `send` speaks SMTP only.** Microsoft 365 delivery works
  through the Graph fallback in `Send-GamesCode` (`/api/modules/graph/send`), so an
  m365-only setup is fine, but anyone debugging "email did not go" should know the
  bridge itself will say "not configured" and the send still worked via Graph. Giving
  the bridge a Graph `sendMail` is the tidier fix;
   - **a scoped host credential is in** (2026-11-29, this round): `games.hostToken` +
     `POST /api/modules/games/host {token}` sets `pa_games` (HttpOnly, Secure on
     HTTPS, SameSite=Lax, `Path=/api/modules/games`, 30 days); `/play/?host=1` draws
     the host controls. It never unlocks settings/jobs/shell. PATerm's explicit
     "host this tablet" switch (default off) is the client's next build; with it on,
     a `/play/` pane is a host view of that table, and the host lobby stays `/games`;
   - **Android install**: the APK is built, but a Xiaomi/HyperOS tablet refuses
     `adb install` until **Install via USB** is enabled; Play Store is a separate
     decision. The tablet was verified through Edge over the Caddy HTTPS URL.
   - **per-seat secrets** for any new pack: implement `Get-GuestState` when the pack
     hides something.

0. **Absolute Nonsense: memory, art and secrets** (2026-11-29, owner: games session).
   The pack (`modules\nonsense`, rules in `docs\NONSENSE.md`) is playable end to end:
   60 data-driven cards, bosses, quests, duels, relics, fame, a card board, and the
   full test (`tools\test-nonsense.ps1`) passes. **The AI host is live**: after each
   move the host's page asks `games.narratorModel` (blank = Conversation) for one
   line in `games.narratorTone` and posts it to the table chat, after the referee has
   accepted the move, so a slow model can only delay commentary. It reads the last
   few moves, so it can call back within a table. What is still open:

   - **Cross-game memory is in, and keyed by the person** (2026-11-29): the record lives
     in `game_people` under `Get-GamesPersonKey` - the contact when the seat came from
     one (`c:`), else the phone (`tel:`), else the label (`name:`). A renamed seat keeps
     its record; two people who share a label stay two people. `history` rides on every
     table and the AI host uses it when `games.narratorMemory` is on (default).
     `tools\test-chronicle.ps1` proves both directions. `game_players` is the old
     name-keyed table, migrated once and left in place.
   - **Card art (optional).** The five SVG scenes in `assets\nonsense\` are the chosen
     style, not a placeholder, and `Get-TypeArt` maps each type to one. Copilot's image
     endpoint returns an empty message on this account (verified via the MCP tool and
     `/v1/chat/completions` directly). Generated art would replace those five paths;
     it is not needed for the cards to look finished.
   - **Per-seat secrets.** Hands are in the state, so the board only draws your own as
     a courtesy. `Get-SeatState` (the same work Codenames and Stratego need) is the
     real fix.
   - **Chat with the host for 1 Gold.** The table chat is free text today; charging a
     question and having the host answer it is the narration mechanism with a price.

0. **Campaign of Narnia: what v1 leaves out, and the balance question** (2026-11-29,
   owner: games session). The pack (`modules\narnia`) is playable end to end: the 32
   territories the spec's lists actually add up to, six continents and bonuses,
   capitals, strongholds, six factions, heroes, artefacts, events, quests, objective
   cards, dice battles with the stronghold's two extra losses and the capital's +2,
   point-and-click map, and three victory conditions. Two things to decide before it
   is "finished":

   - **Balance.** The VP formula is the spec's (1 per 3 territories, 2 per stronghold,
     3 per capital, 2 per quest, 5 per objective) and the target is 30 VP. A 16-territory
     start is already ~14 VP, so the VP race is short while the map is large; a random
     three-seat game ran 27 rounds without a winner because armies outgrow the VP
     curve. Options: make the target a table option (20/30/40), count territory VP
     per territory instead of per three, or default to "3 objectives or domination".
     Do not change the numbers without the operator.
   - **v1 omissions, stated in the module description:** alliances, trading,
     mercenaries and legendary hero levels are not implemented; an attack always uses
     every army but one; one march per turn; the state carries every hand (no per-seat
     secrets yet - that is the `Get-SeatState` work noted below).

0. **Settings > Update - done 2026-11-29.** The deliberate button exists: the
   schema field `system.update` (`type = 'update'`) renders the current commit, an
   "update available" line and one **Update and restart** button over the tail of
   `jobs\update.log`; `GET /api/update` reports, `POST /api/update` pulls through
   `scripts\update-agent.ps1`, and the watcher restarts only when no job is running.
   The same change added `scripts\mirror-app-to-store.ps1`, which puts the built
   package in the store repo (`<store>\poweragent\`) so a machine can install and
   update from the store, withholding Dawn and the game packs by name. Still open:
   the **laptop is a zip copy with no `.git`**, so the button cannot pull there until
   that install is a clone; and the store mirror is not pushed until the operator
   says `-Commit -Push`.

0. **Settings must render when an engine is unreachable** (2026-11-29, owner: core +
   providers session). Found on the laptop: with `hosts.ollama` pointing at a dead
   `127.0.0.1:11434` - the normal state of a machine that uses a cloud provider - the
   Settings tab came up with no nav and no panels. `renderSettings()` returns early
   when `/api/settings` has no payload, and `Get-ConfigView` builds that payload while
   probing engines, so an unreachable engine suppresses the *whole* settings page,
   including the Engines panel that would let you fix it. Starting a local Ollama
   made it appear, which is the tell.

   **The banner half is fixed (2026-11-29):** an unreachable engine that no setting
   names no longer raises the "cannot reach ollama" banner, the down indicator or the
   start button (`Test-OllamaInUse` -> `Status.ollama.inUse`). What is still open is
   the page itself: `Get-ConfigView` must return the sections even when a probe
   fails, and `renderSettings()` should render a shell with a "settings could not be
   read" banner rather than nothing.

0a. **Providers: a list, not a single host per backend** (2026-11-28, owner: core +
   games session). What exists: `ollamamon.settings.json` has `hosts` (one URL for
   `ollama`, one for `lmstudio`), a `providers` array (`{name,label,baseUrl,apiKey}`)
   that `Save-MonitorSettings` writes but nothing in the UI creates, and
   `Get-ConfigView`/`Apply-EngineConfig` build the live engines from those. Model
   pickers ("Models by task", the chat model) are fed by `/api/settings`'s
   `modelList`, which is populated from the **active** engine only.

   The gap: a second Ollama (this PC's, over Tailscale) cannot be added, named or
   selected, so a machine can only ever use its own localhost - and editing
   `hosts.ollama` by hand is overwritten by the next save, because the app rebuilds
   that field from its config. That cost us a laptop with no model and ten-minute
   turns this evening.

   What it should be:
   - **Settings > Providers**: a table of providers - `name`, `kind`
     (`ollama`/`openai-compatible`), `baseUrl`, `apiKey` (never echoed back), a
     **test** button that asks `/api/tags` or `/models`, and add/remove. The active
     one is a radio, not a separate concept: the "backend" is just the provider
     marked active.
   - **Model lists become provider-qualified**: `/api/agent` and `/api/settings`
     return every model from every enabled provider as `provider/model`, and the
     "Models by task" pickers list them grouped by provider with a dot showing
     reachability. Storing a qualified name is what lets one machine be pinned to
     another's Ollama.
   - **The engine follows the provider**, not the reverse: choosing a model sets
     `model.tools`/`model.chat` to `provider/model`, and the host comes from the
     provider row, so nothing has to be duplicated in `hosts`.
   - **Health**: a per-provider reachable/unreachable chip, refreshed on the
     settings read, so "no model" is a visible state rather than a slow tick.
   - Migration: today's `hosts.ollama` becomes the first provider ("Local Ollama"),
     `providers` keeps any OpenAI-compatible ones, and existing `lastModel` values
     resolve against the active provider so nobody's saved choice is lost.

0. **Tables on a network: one lobby, three ways in** (2026-11-28, owner: games
   session). Design written up in **`docs\GAMES_NETWORK.md`**: a per-table social
   chat, invitations by copy-link / email / WhatsApp, open tables advertised on
   the LAN by a UDP multicast beacon (mDNS optional, Windows has no responder),
   and join **requests** the host accepts - which mint the invite key that already
   exists. Order: table chat, then invite by email/WhatsApp, then open tables +
   beacon + requests, then WhatsApp group linking. No accounts, no central
   server, never broadcast a key.

0. **The board belongs to the pack, not the page** (2026-11-28, owner: games
   session). `games.html` carries `RISK_LAYOUT` (42 x/y positions) and `RISK_ADJ`
   (the adjacency pairs) as copies of what `modules\risk` already knows. That is
   why a second map - Europe, a fictional continent, a two-player variant - would
   have to be described in two places and could silently drift. The contract wants
   an optional `Get-Board` in the pack returning
   `{ territories: [{ id, continent, x, y }], adjacency }`, which the host serves
   beside the state (and to `tools/build-risk-map.py` for its warped coastlines),
   so the page draws whatever map the pack describes and nothing in the page is
   Risk-specific except the pack name.

0. **`install.ps1 -Lan` - expose the dashboard on the LAN from the installer**
   (2026-11-28, owner: games session). The app binds `127.0.0.1` by default and
   anything else needs a token, by design. Reaching it from a phone or another
   machine therefore takes three things that are easy to get wrong in the wrong
   order: `netsh http add urlacl url=http://+:<port>/ user=<user>`, an inbound
   firewall rule, and `-BindAddress 0.0.0.0` on whatever starts the server. The
   tester box is set up by hand that way now; an installer switch (with the URLs
   it printed and a warning that this is no longer loopback-only) would make a
   second machine a one-liner instead of a WinRM session.

0. **The crew and the router are in; two things remain.** Nine bots with human names
   (random per install), a theme per bot for its workers, per-bot workspaces, a room
   per bot plus a main room, a 3D Crew Map, a lesson per job, and `Get-CrewRoute`
   scoring ten objectives at 10/10 with no model call. What is not done:
   - **Emergency triggers for quiet hours.** `[urgent]` is honoured, but nothing sets
     it yet: a message from an emergency contact, a Sentinel finding above a severity,
     a dead service or a full disk should be able to raise it. Today it is a manual
     flag.
   - **`agent:` pinning on schedules.** A crawler run and a nightly mail digest are
     known work; they should name their bot (`agent: gamer`, `agent: comms`) and never
     consult a model about who does it. The scheduler accepts `profile`, not `agent`.
   - **A live test of `crew.autonomy = auto`.** The hint is verified; whether the
     foreman obeys it under load wants one real run with the setting on.
   - **Voice notes for WhatsApp.** Half done: `New-PiperVoiceNote` and
     `POST /api/voice/note` produce **OGG/Opus, mono, 48kHz** (verified with
     ffprobe), which is what a phone plays as push-to-talk. The send is one call in
     `bridges\whatsapp\app.py` and needs a real contact chosen by the operator, so
     it was left alone.
   - **A persistent worker.** `python -m piper` loads the voice per utterance:
     1.0-2.1 s to first sound. A small loopback service holding one or two voices
     would make previews instant. Worth it only if the delay starts to annoy.
   - **Training.** Upstream is Linux-only (a shell build step that moves a `.so`).
     `Settings > Voice > Train a voice` validates a dataset and prints the command
     to run under WSL; nobody has trained a voice here yet.
1. **Colibri is parked; heavy coding goes to the cloud.** It needs `--ctx 32768` to
   take the built-in tool set, and this 12 GB card could not serve even a trivial
   request at 32k (it queued to a 429). The provider entry stays in settings, unused.
   `model.code` is `kimi-k2.7-code` on Ollama Cloud for the rare hard coding task;
   measure the cost per task before making it the default for `ask_coder`, because a
   small local model is fine for snippets.

2. **WhatsApp auto-send: one live test.** Built and tested against synthetic chats
   (scheduled, cancelled, refused, group, module master gate), but not against a real
   conversation. What is left: tick **auto** on `alex` (LLM + reply are already on)
   and let her next message produce a draft that the bridge sends 60 s later; watch the
   page's auto-send activity panel. The bridge refuses groups, caps at 3/chat/hour, and
   Settings > WhatsApp has the global kill switch. The operator's chosen contacts for
   this are alex (WhatsApp) and you@example.com (the email phase).
3. **Email auto-reply for selected senders - phase 1 (drafts).** There is no email
   auto-reply today. An allowlist in Settings > Microsoft 365 (addresses/domains), a
   routine that finds unread mail from them whose latest message is inbound, composes a
   reply and saves it **as a draft in Outlook** - `Mail.ReadWrite` is granted, so no new
   consent. Test address: you@example.com. Phase 2 (sending) needs
   `Mail.Send` and a re-consent; treat it like WhatsApp: per-sender opt-in, grace
   window, caps, log.
4. **The full UI split (the deferred option 3).** `ui.html` is ~430 KB / 7.5k
   lines: settings, Model Lab, links, library and notes are still hand-written
   panes. The shell should keep only the five live panes (agent, monitor,
   library, editor, settings are the candidates to stay); the rest move to
   module pages or loaded modules. Start with Settings, it is the largest block.
5. **App Creator: generate server code, not only pages.** It writes
   `module.json` + `<name>.html`; a feature that needs routes or tools is still
   hand work. Either generate a `.psm1` skeleton (with the contract checked by
   `test-agent`) or refuse with "this needs server code" and hand the task to
   the agent with the file paths.
6. **gzip static HTML.** `Send-StaticFile` sends an ETag and `no-cache`; it does
   not compress. Only matters over the LAN (loopback is fast), but a 430 KB
   `ui.html` is 60-80 KB gzipped.
7. **Split `terminal.psm1`** - 4,197 lines, the last file that breaks the "no
   file past a few hundred lines" rule. Split by concern (sessions, triggers,
   walk, transport) with numbered files, as `core\` and `agent\` already are.
8. **A Copilot token-refresh action.** The bridge's own Textual dashboard has a
   refresh-auth button; there is no HTTP route, so Settings cannot offer one.
   Needs `POST /v1/refresh` (or equivalent) in the bridge, then an action in
   `/api/copilot` and a button in the Copilot card.
## Fixed on 2026-11-22 (context for the items above)

- **Model routing cleaned.** `model.tools = qwen3-coder-30b` (Colibri, served at
  `127.0.0.1:8000/v1`) and `model.stack = gemma4:12b,qwen3.5:9b,qwen3-coder-30b`.
  `Get-TaskModel` now falls through to the stack when the named model is not
  installed, instead of silently using the run's model; the note says so.
- **GitHub MCP fixed.** `github-mcp-server.cmd` is the package's git **CLI**
  wrapper (`mcp-cli.js`), not the MCP server; the server bin is
  `github-mcp-server-mcp.cmd` (`dist/index.js`). The entry now connects with 30
  tools. A server that exits 0 with no stderr is usually the wrong bin.
- **Diagnostics grouped.** The 22 `diag-*.ps1` scripts moved to `diag\` (names
  without the prefix: `diag\browser.ps1`). References, `portable.ps1` and the
  file table were updated.
- **`dist\` pruned** to the last few packages (build artefacts are reproducible;
  the folder had grown to 37 zips).

## Owned by another session

- **Crawler / atlas** (`docs/ROADMAP.md`): lessons between runs, a friends list,
  chat quality, a treasure route, the two-player puzzles, atlas calibration and
  hand-drawn areas, reading `HELP`/boards; then auto-moving and autonomy
  (`term_walk` exists; the pilot loop and the "what may it do unasked" policy do
  not).
- **Microsoft 365**: one live OneDrive write is still unproven
  (mkdir/upload/delete).
- `data\shades-*.json` are that session's working files.
