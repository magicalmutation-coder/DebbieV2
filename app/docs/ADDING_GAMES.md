# Writing a game for the Game House

The Game House is a referee, not a game. It owns the seats, the turn order, the
move log, the charts and the notifications; a **game pack** owns the rules. That
split is the whole point: a pack cannot cheat, cannot corrupt a table, and cannot
break another game, because the host only ever calls the six functions below and
only ever applies a move the pack itself said was legal.

Read this with `modules\nim\` open beside it - Nim is a complete, working pack in
about 120 lines, and every claim here is taken from it.

- **General module guide**: `docs\ADDING_APPS.md` (folders, manifests, routes,
  settings, the store).
- **What the host promises**: `docs\REFERENCE.md` ("The Game House").

---

## 1. What a pack is

A folder under `modules\` with three files, plus a page of its own if you want one:

```
modules\nim\
    module.json     manifest: label, description, and a "game" block
    nim.psm1        the rules
    rules.md        what a player reads when they press **rules** - see below
    nim.html        optional; a two-line redirect into /games?pack=nim
```

The rules file **must be named after the folder** (`nim\nim.psm1`). The host
imports a pack by module name, and two packs sharing a name (`rules.psm1`) would
replace each other in the session - that bug cost an evening once.

### `module.json`

```json
{
  "name": "nim",
  "label": "Nim",
  "description": "One or two sentences the lobby and the store both show.",
  "version": "1.0",
  "enabledByDefault": true,
  "pane": true,
  "tabGroup": "apps",
  "routes": false,
  "category": "Play",
  "game": { "name": "nim", "minPlayers": 2, "maxPlayers": 4, "teams": false, "turnSteps": 1 }
}
```

| key | what it does |
|---|---|
| `game.minPlayers` / `maxPlayers` | the host refuses a table outside this range |
| `game.teams` | `true` lets a seat carry a `team`; the host then tells a bot who its teammates are and asks `Get-Winner` for a team result |
| `game.turnSteps` | how many tool calls one bot turn may take (Connect 4 = 1, Risk = 14) |
| `game.rules` *(optional)* | the file a person reads when they press **rules**; defaults to `rules.md` |
| `pane` + `tabGroup` | gives the pack a tab in APPS and a stable `module-<name>` id, which is what a Games menu item points at |
| `routes` | leave `false` unless the pack really needs its own HTTP routes |

### The rules a player reads

Every pack ships `rules.md` next to its code, and the table page's **rules** button
serves it to whoever is sitting there - host or guest - through
`GET /api/modules/games/rules?pack=<pack>`. It is the pack's own text, so it cannot
drift from the code that judges the game, and it needs no key because a person
deciding whether to sit down is not yet a player.

Write it for the person at the table, not for the developer:

- what the game is, and **how many seats** (the host adds that number anyway);
- the turn, phase by phase;
- a table of the **moves they will actually see**, with a real example id from
  `Get-LegalMoves` (`take 1 2`, `fire b7`, `attack ANVARD RIVER_FORD`);
- how a battle or a hand resolves, including any house rule that differs from the
  printed game (ties to the defender, auto-queen, no wild4 challenge);
- **how to win**, under a heading whose name contains "win" - `test-rules.ps1`
  checks for it;
- the limits that are deliberate, so nobody assumes a rule is broken.

A pack may generate them instead by exporting `Get-Rules`, and may point at another
file with `game.rules`. Without either, the button says so plainly rather than
showing an empty panel.

## 2. The contract

Export exactly these, and nothing the host has to know about:

| function | called with | must return |
|---|---|---|
| `New-GameState` | `-Seats` (array of seat objects) | the starting state (any JSON-able object) |
| `Get-LegalMoves` | `-State -Seat` | array of `@{ id = '...'; label = '...' }` |
| `Apply-Move` | `-State -Seat -Move` | `@{ state = ...; note = '...'; turnDone = $true/$false }` |
| `Get-SeatView` | `-State -Seat` | a string for that seat's prompt (hide what they must not see) |
| `Get-Winner` | `-State` | `$null`, or `@{ result='win'; seat=N }`, `@{ result='draw' }`, or a team result |
| `Get-Metrics` *(optional)* | `-State` | array of `@{ seat = N; <numbers> }` for the charts |
| `Get-Board` *(optional)* | `-State -Seat` | one panel or an array of `@{ kind='grid'|'cards'|'map'; title; ... }` |
| `Get-GuestState` *(optional)* | `-State -Seat` | the state redacted for that seat (other hands, quests, fleets, draw piles) |

`Get-GuestState` is also the **spectator** view, called with `-Seat -1`. The host
relies on the ordinary "not this seat" branch doing the right thing - every pack
compares `i -eq $Seat`, so `-1` matches nobody and every hand, quest, deck and afloat
enemy fleet is cleared. If a new pack hides something in a field that is not
per-seat, clear it here unconditionally (as Uno does with `deck`), or a watch link
will show it. `tools\test-spectator.ps1` is the check.

`Apply-Move` may also return `nextSeat` - the seat that moves next. Without it the
host advances one seat; with it the pack owns turn order (Uno's reverse and skip,
and a game where a player is eliminated). The host validates that the seat exists
and still skips a seat with no legal moves.

### `Get-Board`: the board without touching the page

This is how a new pack gets a clickable board. Each panel is either a **grid**
(`cols` x `rows`, `cells` row-major, one cell per square) or a **cards** strip
(`cells` is a list). A cell is:

```powershell
@{ text = 'X'; cls = 'hit'; title = 'c4'; square = 'c4'; move = 'fire c4' }
```

- `move` - the move id this cell plays in one click.
- `square` - the cell's name; the page then plays in **two clicks** (pick a piece,
  then its destination) by matching ids in the legal list. Chess uses this, because
  a cell with one `move` could only ever offer one of a queen's many destinations.
- `cls` - `light`, `dark`, `big`, `hit`, `miss`, `sunk`, `own`, `enemy`, `neutral`,
  `strong`, `frozen`, `aim`, `c-live`, `c-red`/`c-yellow`/`c-green`/`c-blue`/`c-wild`.
- `text` - what is drawn (a piece glyph, `X`, `o`, a card value, an army count).

A **map** panel is `{ kind='map'; width; height; nodes; edges }`: each node is
`{ id, label, x, y, text, cls, square, move, stronghold, hero, capital }` and each
edge is `{ a, b }` (node ids). The page draws the edges as lines and the nodes as
clickable circles, so a territory map needs no branch in `games.html` - see
`modules\narnia\narnia.psm1` for a 32-node example.

The board is built for the **reader's** seat when the request carries an invite key
or a user name, and for the seat to move otherwise. That is what lets Battleships
show a guest their own fleet and only their own results. The state itself is not
hidden (see below), so this is courtesy, not a security boundary.

If the pack exports no `Get-Board`, the page falls back to the text from
`Get-SeatView` plus a button per legal move - Nim and the older packs work that way.
When a board *is* present, the full legal list stays available in a
**All legal moves** fold, so moves a grid cannot draw (`draw`, `pass`) are reachable.

`Start-Turn -State -Seat` is a sixth required function in the current host: the
host calls it when the turn passes, which is where Risk gets a fresh phase and
new reserves. A pack with no per-turn setup can return `$State` unchanged.

### Three rules that are not negotiable

1. **Never mutate the state you were given.** Copy, change the copy, return it.
   The move log, the referee and the previous state may all still be reading it.
2. **Everything survives a JSON round trip.** State goes into SQLite as JSON and
   comes back as `PSCustomObject`. Store arrays (`@()`) rather than hashtables,
   and do not rely on a property existing - `$State.foo` is `$null` on an old
   game, not an error, so read defensively (`Get-RiskCardState` in Risk exists
   purely to give a table saved before cards existed a deck).
3. **Validate every move and throw a sentence a player can act on.**
   "pile 2 only has 1 stone" is a good error. `Apply-Move` is the referee: the
   host never checks legality itself, so a pack that trusts its input is a pack
   that lets a model invent a move.

### `turnDone`

The host advances the seat only when `turnDone = $true`. One move per turn is
`$true` every time (Nim, Connect 4). A turn with phases returns `$false` until
the phase ends (Risk: deploy, any number of attacks, one fortify). `turnSteps` in
the manifest must be big enough to cover the longest turn, or the bot is cut off
mid-phase.

### Hidden information

`Get-SeatView` is per seat, so a pack can hide things: Yahtzee shows a seat only
its own scoresheet. The **state** is not hidden - the page receives it - so if a
secret must not leak to a browser, keep it out of the state and in the view, and
say so in the pack's description.

**`Get-GuestState` is the stronger version.** When the reader is a guest (an invite
key rather than the host), the host replaces the state with what that pack returns
from `Get-GuestState -State -Seat`: other hands, quests, objectives, artefacts, the
draw piles, the enemy fleet - whatever the pack considers secret. The board is built
first from the full state, so nothing visual is lost. A pack that does not export it
has nothing to hide (Connect4, Chess, Yahtzee); Risk, Uno, Battleships, Nonsense and
Narnia implement it.

## 3. What you get for free

- **The lobby, seats, turn order, move log, charts, bot ticks and notifications.**
  Nothing to do.
- **A plain board**: a pack with no custom rendering shows its `Get-SeatView`
  text plus a button per legal move. That is enough to play, and it is what Nim
  uses today.
- **Charts** for every numeric field in `Get-Metrics` (one line per seat).
- **A tab and a Games-menu entry**, if `pane`/`tabGroup` are set.
- **An invite link per human seat** (`/games?table=N&key=...`), so a guest can
  play without an account.

A **custom board** (the Risk map, the Connect 4 grid, the Yahtzee dice) is
currently drawn by the host page with a per-pack branch in `modules\games\
games.html`. That is a known limit: `docs\TODO.md` tracks moving the board
description into the pack (`Get-Board` returning positions and adjacency), so a
new pack can ship its own layout. Until then, a new pack gets the text board and
a good legal-move list, which plays fine.

## 4. Testing a pack

`tools\test-nim.ps1` is the smallest complete example: build a state, play a
whole game with a naive strategy, assert the arithmetic, then assert that the
referee refuses nonsense.

Two traps, both already paid for:

- **Import the module and call through it.** Every pack exports `Apply-Move`, so
  after importing two packs a bare `Apply-Move` means whichever was imported
  last. Use `$mod = Import-Module ... -PassThru` and `& $mod { Apply-Move ... }`.
- **Test the state as JSON.** `$state | ConvertTo-Json -Depth 10 | ConvertFrom-Json`
  before asserting; that is what the host does between moves, and it is where
  hashtables and single-element arrays turn into surprises.

```powershell
pwsh -File .\tools\test-nim.ps1          # must end with PASS
pwsh -File .\tools\test-pack-metrics.ps1 # every installed pack's metrics
pwsh -File .\tools\test-chess.ps1        # mate, pin, castling, en passant, promotion
pwsh -File .\tools\test-uno.ps1          # skip, reverse, +2/+4, draw, whole games
pwsh -File .\tools\test-battleships.ps1  # placement, hits, sinking, repeat refusal
```

A pack that draws a board should also assert the shape: a grid must have
`cols * rows` cells, and every cell the page is meant to make clickable must carry
`move` or `square`. `tools\test-chess.ps1` checks that all 64 squares are named.

## 5. Publishing it

A pack is published like any other app (`docs\ADDING_APPS.md`, "publishing"),
with two extras that matter for games:

1. **Bump the version** in `module.json` - the store shows `1.0 -> 1.1` and the
   host reads the installed folder's version, not the store's.
2. **Check the description** - it is what a stranger sees in the store and in the
   lobby. Say how many players and whether there is hidden information.

```powershell
# the page: Store > publish, or the route:
POST /api/store/publish   { "app": "nim", "store": "pas" }
```

Publishing copies the folder into the store, bumps the version, records a content
hash and the **capabilities** it can see (`page.sameorigin`, `server.code`, ...),
and commits the store repository. A pack with a `.psm1` runs in-process with the
app's rights - that is why the install dialog spells it out, and why
`"noPublish": true` exists for anything that must never be listed.

Before you publish:

- [ ] `.\tools\test-<pack>.ps1` passes, including the refusal cases
- [ ] a real table plays to a winner on this machine
- [ ] `Get-LegalMoves` never returns a move `Apply-Move` would refuse
- [ ] the state survives a restart (the tick resumes and the board still renders)
- [ ] the description says player count, teams, and hidden information
- [ ] `docs\REFERENCE.md` mentions the pack in the Game House section

The installed packs are **on hold**: the operator asked to keep them out of the
store until the games are finished. Two things keep that promise mechanically:
`scripts\mirror-app-to-store.ps1` withholds `battleships, chess, connect4, nim, narnia,
nonsense, risk, uno, yahtzee` from every application package it publishes, and a pack
whose `module.json` says `"noPublish": true` is withheld from the package too. Publishing
a single pack is still a deliberate `POST /api/store/publish -d {"app":"uno"}` -
nothing publishes itself.

## 6. The shortest useful pack

If you remember nothing else, this is the shape of every one of them:

```powershell
function New-GameState { param($Seats) [pscustomobject]@{ piles = @(3,4,5); players = @($Seats).Count } }

function Get-LegalMoves {
    param($State, [int]$Seat)
    @(0..2 | ForEach-Object {
        $p = $_; $left = [int]$State.piles[$p]
        1..([math]::Min(3, $left)) | ForEach-Object {
            [pscustomobject]@{ id = "take $($p + 1) $_"; label = "take $_ from pile $($p + 1)" }
        }
    })
}

function Apply-Move {
    param($State, [int]$Seat, [string]$Move)
    # parse, validate, copy, change, return
    @{ state = $newState; note = 'what happened'; turnDone = $true }
}

function Get-SeatView { param($State, [int]$Seat) 'the text this seat sees' }
function Get-Winner   { param($State) $null }
```

That is a game the crew can play. Everything else - a board, charts, teams -
is optional.

## The identity contract every game must implement

A game that takes players from the dashboard implements one route, `/auth/bridge`,
and handling the operator claim is **not optional**:

1. **Verify the signature first.** The token is `<base64url payload>.<base64url
   HMAC-SHA256>` signed with `STARLANES_AGENT_TOKEN` - the same service token the
   game already holds. Reject anything that does not verify, or that has expired
   (90 seconds).
2. **Read `payload.op`.** Present and `true` means the dashboard has marked this
   person as the operator (Settings > Game users > "make admin"). It is inside the
   signed payload, so it cannot be forged: only the dashboard holds the key.
3. **Grant admin when `op` is true**, and only then. An existing account is
   *promoted* (`UPDATE users SET is_admin=1`) rather than replaced, so it keeps
   its password and authenticator. A missing account is created as admin.
4. **Never let a plain hand-off reach admin.** Without `op`, an existing admin
   account must be refused and a new account created as a player. That rule is
   what stops a player sign-in becoming a way into the admin account.
5. **Admin must survive a reinstall.** It is a flag on the game's local mirror, so
   a fresh database has no admin but the seeded owner. The person record in
   `/data/jobs/games.db` is what persists, and the next hand-off restores admin
   from `op`.

StarLanes is the reference implementation (`/auth/bridge` in `server.js`, the `op`
handling is commented there). Tap-Tap has no bridge yet; when it moves into the
container it must implement these five points in the same shape, so that "admin in
every game" stays true rather than true-for-one-game.
