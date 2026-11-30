# Playing with people who do not have the agent

The Game House has a **guest client** at `/play/`: one table, one seat, no account.
It is the same page as the host's, with everything else hidden, and it is installable
as an app on Android and iPhone. There is also a thin Android shell in
`mobile\android`.

## The link

A host opens a table, presses **invite links**, and copies the link for a seat:

```
https://your-host.tailnet.ts.net/play/?t=<seat ticket>
```

That URL is the whole invitation, and it **does not open the seat on its own**. It
names one seat at one table; the guest asks for a code, the code goes to that seat's
phone (WhatsApp) or email, and entering it verifies the browser. Then the seat's own
key is never in a URL at all.

- **One message, not two.** The panel's **WhatsApp** / **email** button asks the
  server for a code and sends the link *and* the digits in one message. The guest
  opens the link, types the code, and is in.
- **The host can read it out.** If no message can be sent (no number, WhatsApp down,
  no mail server) the code still comes back to the host's invite panel, where it is
  shown against the seat. Reading six digits out is the fallback that needs no
  infrastructure at all.
- **Six digits, ten minutes, five tries**, all three adjustable in **Settings >
  Games**. Asking for a new code replaces the old one; a code works once.
- **The browser is remembered** for `games.guestSessionDays` (30 by default) in a
  `pa_guest` cookie: HttpOnly, `SameSite=Lax`, `Path=/api/modules/games`, `Secure` on
  HTTPS. It cannot be read by the page, it never reaches settings, jobs or the shell,
  and **sign out of this device** on the lobby deletes it.
- **A direct key link still exists** - the *direct link* button next to each seat
  copies the old `?table=N&key=…` form, which opens the seat with no code. That is for
  a test table or a tablet; it is not what you send to a person.

**The lobby.** `/play/` with no ticket and no table shows the tables this person holds
a seat at, marked *your move* where it is their turn. Identity is the person, not the
label, so a guest who was invited as "Alex" keeps one record across tables even if a
seat is renamed. The key is a 10-character bearer token for one seat; it cannot list
tables, open one, read another seat, or see invite keys. The page strips it from the
address bar after load.

**Invite links and QR codes.** The host's **invite links** panel builds each seat's
link from `games.guestUrl` (Settings > Games). Blank falls back to the TLS domain
when the HTTPS proxy is on, then to the page's own address. On the hosting desktop
the page is on `127.0.0.1`, which a phone cannot open, so the setting matters: set it
to the domain or the LAN address. Each seat's link is also drawn as a QR
(`assets/qrcode.js`, the same library as the WhatsApp pairing screen); a phone camera
opens `/play/` with that seat already in the link.

**Where a seat's contact comes from.** A seat made from a **game contact** (Contacts,
tag `game`) carries that contact's key, its first phone number and its first email, so
the invite can be verified against the person rather than a label. A seat typed by
hand has none of that, and its code has to be read out.

**HTTPS is what makes it installable, and reachability is what makes it a remote
link.** Two doors exist and they are not interchangeable:

- `https://agent.example.com` (Caddy, real certificate) answers correctly from
  inside the house - the tablet proves it - but **its 443 is closed from the
  internet** (verified 2026-11-29 from three continents), so it is not an address to
  send a guest.
- `https://your-host.tailnet.ts.net` is the **Tailscale Funnel**, which publishes
  `127.0.0.1:7795` publicly with a valid certificate. A guest without Tailscale can
  open it; `tailscale serve` alone could not, because that is tailnet-only.

Set `games.guestUrl` to whichever one your guests can actually reach - today the
funnel name - and the invite links and QR codes follow. On a bare LAN
`http://192.168.<x>:7795/play/` the table works in a browser, but "Add to home
screen" and offline caching need HTTPS.

## The rules, from the pack

Every pack ships `rules.md` beside its code, and the table header has a **rules**
button for everyone at the table - host or guest - that opens it: the turn, the
moves they will actually see (with real ids), how a battle or a hand resolves, the
house rules that differ from the printed game, and how to win. The same overlay is
behind the **?** beside the game picker in the new-table form, so a host can read a
game before opening a table.

It is `GET /api/modules/games/rules?pack=<pack>`, needs no key (a person deciding
whether to sit down is not yet a player), and is rate limited per address.
`tools\test-rules.ps1` checks every installed pack for text, a heading and a
winning section.

## Watching without playing

Every table can hand out a **watch link** - one read-only key, minted on demand from
the **invite links** panel and rotatable there (`new watch link` kills every link
already handed out):

```
https://your-host.tailnet.ts.net/play/?table=24&watch=<watch key>
```

A spectator gets the board, the move log, the charts and the chat; not a seat, not a
move, not a hand. The server enforces it rather than the page:

- `state` with a watch key returns `watch: true`, `mySeat: null` and **no legal
  moves**;
- the state is redacted as if every seat were somebody else (`Get-GuestState -Seat -1`
  - every pack's redaction compares seat indexes, so `-1` matches nobody), which
  empties every hand, quest, deck and unsunk fleet;
- the prose view is omitted (it is written for a player and can name their hand), and
  every board cell's move id is cleared, so a click has nothing to send;
- `move` refuses a watch key, `chat` reads but will not accept a word from one;
- the key belongs to one table and one table only; `test-spectator.ps1` checks all of
  that, including that a seat key on the same browser still sees its own hand.

A browser that watched a table and also holds its invite key is a spectator on that
link: the watch key wins, so a shared laptop cannot turn a spectator back into a
player by remembering an old key.

## What a guest sees

- **The table and nothing else**: no tables list, no new-table form, no tick, no
  invite panel, no group binding. `GUEST` is detected from `/play/` and the key.
- **Or their own tables**, at `/play/` with no ticket: the lobby lists every table
  where they hold a seat, marked *your move*. That is the only list a guest ever
  sees, and it is built from the person, not from the host's tables.
- **Their own board**: the host builds the board for the reader's seat, and the pack
  redacts the state it sends (`Get-GuestState`): other hands, quests, objectives and
  artefacts are removed, as are the draw piles and the opposing fleet.
- **Their own view and move list**: the text view and the legal moves are built for
  the reader too. A guest off turn gets their own seat's view and an empty list - the
  seat-to-move's list is that player's hand in a card game, so it is not shared.
- **Chat** and the move log, the charts, and the **All legal moves** fold.
- **A "your move" title**: a dot in the title bar when the turn is theirs.
- Their own phone number only; other seats' contacts are blanked.

The server decides all of this. Hiding buttons in the page is not the boundary:
`/api/modules/games` (list), `/links`, `/create`, `/group`, `/syncwa` and `/tick`
are host-only, and `state`/`move`/`chat` refuse a caller that is neither the host
nor the seat holding the key. Those three are also rate limited - 120 requests a
minute per seat key and 400 a minute per address, answered with 429 and
`Retry-After` - so a script cannot hammer a table or probe keys without a ceiling.

## Updating an installed client

`CLIENT_VERSION` in `games.html` is part of the service-worker URL
(`/play/sw.js?v=…`) and its cache name. Bump it whenever the page or the assets it
loads change: the next navigation installs a new worker, deletes the old shell and
fetches the cards again. The table itself is never cached (`/api/` is always live),
so a stale shell can only affect the page chrome, not a move.

## Installing it

- **Android (Edge/Chrome):** open the link; when the browser offers it, an
  **install** button appears in the guest header. (The browser menu's "Install app"
  or "Add to Home screen" does the same.)
- **iPhone (Safari):** Share → **Add to Home Screen**. Web push is not enabled; the
  turn notice comes from WhatsApp.
- The installed icon opens `/play/`; the page returns to the last table it saw
  (`localStorage`), and the key is already stored.

## The Android shell
`mobile\android` is a Java WebView app (`com.poweragent.gamehouse`):

- paste or receive an invite link; it is kept in `SharedPreferences`;
- the WebView is the same `/play/` client, so the rules and the UI cannot drift;
- **Share** sends the current table URL (without the key); **Table** returns to the
  link screen; back navigates inside the WebView first;
- `wa.me`/WhatsApp links open in WhatsApp; `gamehouse://play?table=…` and the
  `/play/?table=…&key=…` link on the current guest domain (the funnel name) can open
  the app.

Build it with the Android SDK:

```powershell
cd mobile\android
$env:JAVA_HOME = 'C:\Program Files\Android\Android Studio\jbr'
$env:ANDROID_HOME = "$env:LOCALAPPDATA\Android\Sdk"
& "$env:USERPROFILE\.gradle\wrapper\dists\gradle-8.9-bin\90cnw93cvbtalezasaz0blq0a\gradle-8.9\bin\gradle.bat" assembleDebug
adb install -r app\build\outputs\apk\debug\app-debug.apk
```

**On a Xiaomi/HyperOS tablet**, `adb install` fails with
`INSTALL_FAILED_USER_RESTRICTED` until **Settings → Additional settings → Developer
options → Install via USB** is enabled (and the screen unlocked to confirm). The
browser/PWA route needs none of that.

## Hosting from a tablet

The operator's own tablet can be the **host of its game panes** without the dashboard
token. In the host's **invite links** panel, create a **host key** (or set one in
Settings > Games > Host key for tablets). It is a separate credential: it unlocks
only `/api/modules/games/*`, never settings, jobs or the shell.

The tablet's app presents it once:

```
POST /api/modules/games/host        { "token": "<host key>" }
→ 200 + Set-Cookie: pa_games=…; Path=/api/modules/games; HttpOnly; SameSite=Lax; Secure (on HTTPS)
```

Then open `/play/?table=N&host=1`: the page draws the host controls (invite links,
the host key, the unredacted table) while the server enforces the cookie. The URL
flag only chooses what to draw; the cookie is HttpOnly and the app cannot read it.
Rotate with **new key** or clear it (`DELETE /api/modules/games/host`); every tablet
loses host rights at once. A wrong key is refused, and a guest link on the same
device still behaves as a guest because its seat key wins.

## Not in this version

- **Push notifications.** WhatsApp is the turn notice; the PWA has no push server.
- **UDP/mDNS discovery** of nearby hosts. The lobby now draws a QR per seat, so a
  person in the room joins by scanning; discovery is for finding the house itself.
- **Spectator links** (read-only, no seat).
- **Per-seat secrets everywhere**: packs that do not export `Get-GuestState`
  (Connect4, Chess, Yahtzee) have nothing to hide; Risk, Uno, Battleships, Nonsense
  and Narnia redact their hidden state.

## Tests

`tools\test-guest.ps1 -Base http://192.168.123.132:7795` checks the public page, the
PWA files, the host-only routes, a valid key (projected state), a wrong key and the
guest chat. It needs the app running and the host token (read from
`ollamamon.settings.json`).
