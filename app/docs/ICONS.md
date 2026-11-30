# Icons - the SVG set, and how an app uses one

The dashboard's icons are one SVG sprite in `ui.html` (`#wizsprite`). Every tab
button, every sub-tab and the header mark point at it with `<use>`, so a tab's
drawing exists once. The tile glyphs in the Apps tab are **emoji**, not SVG - a
different system, documented below.

## The sprite (verbatim from `ui.html`)

```html
<svg id="wizsprite" width="0" height="0" style="position:absolute;overflow:hidden" aria-hidden="true" focusable="false">
  <defs>
    <mask id="wizface"><rect width="64" height="64" fill="#fff"/><ellipse cx="32" cy="27.5" rx="7.2" ry="9.2" fill="#000"/></mask>
    <g id="wizbody">
      <g fill="currentColor" mask="url(#wizface)">
        <path d="M32 3 43.5 20.5 20.5 20.5Z"/>
        <ellipse cx="32" cy="21" rx="18" ry="4.6"/>
        <path d="M32 22.5c-4.6 0-8 3.4-8 8.2 0 3.2 1.4 5.6 3.1 6.9C22.6 40.4 19 44 18 57h28c-1-13-4.6-16.6-9.1-19.4 1.7-1.3 3.1-3.7 3.1-6.9 0-4.8-3.4-8.2-8-8.2z"/>
      </g>
      <g stroke="currentColor" stroke-width="3.2" stroke-linecap="round" fill="none">
        <path d="M11 10v48"/>
        <path d="M7.6 13.4c0-3.4 1.5-5.4 3.4-5.4s3.4 2 3.4 5.4"/>
      </g>
    </g>
  </defs>

  <!-- Agent: the original, staff and sword. -->
  <symbol id="wiz-agent" viewBox="0 0 64 64"><use href="#wizbody"/><g stroke="currentColor" stroke-width="3.2" stroke-linecap="round" fill="none"><path d="M54 6v32"/><path d="M50 34.5h8"/></g><circle cx="54" cy="39.5" r="2.2" fill="currentColor"/></symbol>

  <!-- Monitor: a crystal ball on a tripod, with one glint. -->
  <symbol id="wiz-monitor" viewBox="0 0 64 64"><use href="#wizbody"/><g stroke="currentColor" stroke-width="3.2" stroke-linecap="round" fill="none"><circle cx="54" cy="30.5" r="7.5"/><path d="M49.3 36 46.6 46.5"/><path d="M58.7 36 61.4 46.5"/><path d="M46.6 46.5h14.8"/></g><circle cx="51.2" cy="27.6" r="1.5" fill="currentColor"/></symbol>

  <!-- Library: an open book, both pages solid so it survives tab size. -->
  <symbol id="wiz-library" viewBox="0 0 64 64"><use href="#wizbody"/><path d="M53.6 29.6c-2.7-1.5-5.5-2.1-8.4-2.1v16c2.9 0 5.7.6 8.4 2.1zM54.4 29.6c2.7-1.5 5.5-2.1 8.4-2.1v16c-2.9 0-5.7.6-8.4 2.1z" fill="currentColor"/><path d="M54 29.6v16" stroke="currentColor" stroke-width="3" stroke-linecap="round" fill="none"/></symbol>

  <!-- Lab: a stopped flask with two bubbles. -->
  <symbol id="wiz-lab" viewBox="0 0 64 64"><use href="#wizbody"/><g stroke="currentColor" stroke-width="3.2" stroke-linecap="round" stroke-linejoin="round" fill="none"><path d="M51 21h6"/><path d="M52.4 21v9.6"/><path d="M55.6 21v9.6"/><path d="M52.4 30.6 46.2 44.4a4.2 4.2 0 0 0 3.8 6h8a4.2 4.2 0 0 0 3.8-6L55.6 30.6"/><path d="M48.6 40.6h10.4"/></g><circle cx="51.6" cy="35.4" r="1.2" fill="currentColor"/><circle cx="56.4" cy="32.6" r="1" fill="currentColor"/></symbol>

  <!-- Apps: a wand with a four-point star and two sparks. -->
  <symbol id="wiz-apps" viewBox="0 0 64 64"><use href="#wizbody"/><g stroke="currentColor" stroke-width="3.4" stroke-linecap="round" fill="none"><path d="M47.5 51 57.5 31"/></g><path d="M59 21.9 60.3 25.2 63.6 26.5 60.3 27.8 59 31.1 57.7 27.8 54.4 26.5 57.7 25.2Z" fill="currentColor"/><circle cx="46" cy="23.5" r="1.5" fill="currentColor"/><circle cx="62.4" cy="38.5" r="1.2" fill="currentColor"/></symbol>

  <!-- Links: two chain links. -->
  <symbol id="wiz-links" viewBox="0 0 64 64"><use href="#wizbody"/><g stroke="currentColor" stroke-width="3" stroke-linejoin="round" fill="none"><rect x="46.5" y="40" width="9.5" height="6" rx="3" transform="rotate(-45 51.25 43)"/><rect x="51.5" y="31.5" width="9.5" height="6" rx="3" transform="rotate(-45 56.25 34.5)"/></g></symbol>

  <!-- Mail: an envelope held in the other hand. -->
  <symbol id="wiz-mail" viewBox="0 0 64 64"><use href="#wizbody"/><g stroke="currentColor" stroke-width="3" stroke-linejoin="round" fill="none"><rect x="46" y="31" width="16" height="12" rx="2"/><path d="M46.8 32.2 54 38.2 61.2 32.2"/></g></symbol>

  <!-- Help: a lantern — tapered body, roof, teardrop flame. -->
  <symbol id="wiz-help" viewBox="0 0 64 64"><use href="#wizbody"/><g stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-linejoin="round" fill="none"><path d="M51.5 29.5a2.5 2.5 0 0 1 5 0"/><path d="M47.8 34.2 54 29.5l6.2 4.7z"/><path d="M48.9 34.2h10.2l1.5 12.4a2.7 2.7 0 0 1-2.7 3h-7.8a2.7 2.7 0 0 1-2.7-3z"/></g><path d="M54 37.4c1.9 2.1 2.9 3.6 2.9 5a2.9 2.9 0 0 1-5.8 0c0-1.4 1-2.9 2.9-5z" fill="currentColor"/></symbol>

  <!-- Editor: a quill, nib on the robe. -->
  <symbol id="wiz-editor" viewBox="0 0 64 64"><use href="#wizbody"/><path d="M60.6 24.4c-7 .8-11.6 5.4-12.4 12.4 7-.8 11.6-5.4 12.4-12.4z" fill="currentColor"/><path d="M45.6 53 60 25" stroke="currentColor" stroke-width="3.2" stroke-linecap="round"/></symbol>

  <!-- Settings: a rune-cut cog. -->
  <symbol id="wiz-settings" viewBox="0 0 64 64"><use href="#wizbody"/><g stroke="currentColor" stroke-width="3" stroke-linecap="round" fill="none"><circle cx="53" cy="37" r="6.2"/><path d="M53 32.2v-4.2M53 41.8v4.2M48.2 37H44M57.8 37H62M49.6 33.6l-3-3M56.4 40.4l3 3M56.4 33.6l3-3M49.6 40.4l-3 3"/></g></symbol>
</svg>
```

Ten symbols, one shared figure. The body is `#wizbody` (hat, face, robe, staff)
and the mask `#wizface` cuts the face out of the robe; each symbol adds one prop
in the hand. Everything is `currentColor`, so a symbol takes the colour of the
text around it - the active tab's cyan, the header's white.

| Symbol | Prop | Where it is used |
|---|---|---|
| `wiz-agent` | staff and sword | Chat tab, header mark (`#wizmark`) |
| `wiz-monitor` | crystal ball on a tripod | LLM > Monitor |
| `wiz-lab` | retort flask | LLM > Lab |
| `wiz-library` | open book | Library pane, Notes tab |
| `wiz-files` | folder with a page | Files tab (the Microsoft 365 app's OneDrive view) |
| `wiz-editor` | quill | Chat > Editor |
| `wiz-links` | two chain links | Links tab |
| `wiz-mail` | envelope | Mail tab |
| `wiz-help` | lantern | Help tab |
| `wiz-settings` | cog | Settings tab (icon only) |
| `wiz-apps` | wand and sparks | Apps tab, and any module with no symbol of its own |

## Using one

A tab button (what `ui.html` does):

```html
<button data-tab="apps" role="tab">
  <svg class="tabico" viewBox="0 0 64 64" aria-hidden="true" focusable="false"><use href="#wiz-apps"/></svg>
  Apps
</button>
```

A sub-tab (`buildParentPane` generates these):

```html
<svg class="subico" viewBox="0 0 64 64" aria-hidden="true" focusable="false"><use href="#wiz-lab"/></svg>
```

A feature app's tab picks one **by name** in its manifest - no code, no copy:

```json
{ "name": "garden-log", "label": "Garden log", "pane": true, "symbol": "lab" }
```

`buildModuleTabs()` looks for `#wiz-<symbol>` and falls back to `#wiz-apps` when
the name does not exist, so a typo is a generic icon rather than a blank tab.
The **tile** in Apps uses a different field: `"icon"` is a single emoji.

## The header's notification icons

These are inline 24×24 SVGs (not part of the sprite, because they are drawn
filled, not with strokes):

```html
<!-- WhatsApp -->
<svg viewBox="0 0 24 24" aria-hidden="true">
  <path d="M20.6 3.9A11.7 11.7 0 0 0 3.3 18.6L2 22.4l3.7-1.3A11.7 11.7 0 1 0 20.6 3.9z"/>
  <path d="M8.5 7.7c.2-.5.6-.5.9-.5h.6c.2 0 .4.1.6.5l.8 1.9c.1.3.1.5-.1.7l-.5.6c-.2.2-.3.4-.1.7.4.7 1.3 1.7 2.2 2.2.5.3 1 .5 1.3.6.3.1.5 0 .7-.1l.6-.6c.2-.2.4-.2.6-.1l1.8.9c.2.1.4.3.4.5 0 .5-.2 1.3-.8 1.8-.6.5-1.4.7-2.3.4-1-.3-2.5-1-3.8-2.3-1.3-1.2-2.1-2.8-2.3-3.8-.2-.9 0-1.7.4-2.2z"/>
</svg>

<!-- Mail -->
<svg viewBox="0 0 24 24" aria-hidden="true"><rect x="2.5" y="4.5" width="19" height="15" rx="2.5"/><path d="m3.5 6 8.5 6.5L20.5 6"/></svg>

<!-- Bell: runs needing attention -->
<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M18 9a6 6 0 1 0-12 0c0 4-2 5.5-2 5.5h16S18 13 18 9z"/><path d="M10 18a2 2 0 0 0 4 0"/></svg>
```

## The tile glyphs (emoji, not SVG)

`APP_ICONS` in `ui.html` maps an app's label to one emoji; a manifest `"icon"`
overrides it. The shipped set:

```js
const APP_ICONS = {
  "agent": "🤖", "model lab": "🧪", "library": "📚", "editor": "📝", "monitor": "📈",
  "archive": "🗄", "shades crawler": "🐉", "browser": "🌐", "calculator": "🧮",
  "csv / json": "🔀", "sqlite": "🗃", "text & json": "📄", "documents": "📕",
  "event log": "📋", "links": "🔗", "network tools": "📡", "notes": "🗒",
  "port owner": "🔌", "retrieval (rag)": "🔎", "terminal": "⌨", "vulnerability scan": "🛡",
  "web crawl": "🕸", "copilot bridge": "🧠", "bench studio": "🛠",
  "weather": "🌤", "satellites": "🛰", "whatsapp": "🟢", "contacts": "👤"
};
```

## Avatar set (`assets\<id>.svg`)

Nineteen selectable avatars for bots and the chat mascot: `wizard`, `elf`,
`witch`, `fighter`, `thief`, `knight`, `bard`, `robot`, `workman`, `hunter`,
`dragon`, `imp`, `goblin`, `fairy`, `slime`, `cat`, `dog`, `fish`, `monkey`.
Each is a 96×96 mood-driven SVG with the same host hooks as the wizard
(`data-mood`, `--orb`, `--gx`, `--gy`, `--blink-delay`); the non-wizard
ones know six moods (neutral, happy, sad, angry, surprised, sleeping) and
the wizard knows twenty. They live flat in `assets\` and are served at
`/assets/<id>.svg`.

Selection: the chat mascot uses `localStorage.pa.avatar` (picker button on
the mascot tile); each crew member uses `localStorage.pa.crewAvatar.<slug>`
(Alt-click a crew face). Defaults are assigned per core bot in
`CREW_DEFAULT_AVATARS` on first load.

## The chat mascot (`assets\wizard-avatar.svg`)

A second drawing of the same wizard, animated, that sits in an 80×80 tile
immediately to the right of the Chat / Library / Editor sub-menu. It is **not**
one of the tab symbols: it carries **20 faces**, a bob, a gaze and a coloured
crystal orb, all chosen by one attribute on the root `<svg>`:

```html
<svg ... data-mood="happy">
```

| `data-mood` | When the chat shows it | Orb |
|---|---|---|
| `neutral` | nothing running | `#8fa0b3` |
| `thinking` | a run is going but nothing has arrived for 2.5 s (model or tool busy) | `#a78bfa` |
| `talking` | text is arriving, or the command bar is streaming | `#4cc38a` |
| `curious` | the run is waiting for approval | `#34d399` |
| `bored` | a run has been queued for more than 20 s | `#94a3b8` |
| `happy` | the last run finished (12 s, then decays) | `#f5b93f` |
| `problem` | the last run failed or stopped (12 s, then decays) | `#e11d48` |
| `sleeping` | the dashboard is disconnected, or five minutes of no input | `#6366f1` |

The other twelve - `laugh`, `love`, `excited`, `wink`, `smug`, `sad`, `cry`,
`angry`, `puzzled`, `surprised`, `scared`, `dizzy` - are in the file for anything
that wants them. `puzzled` is for a genuinely strange result; a pending question
is `curious`.

- **Inline it, or use an `<object>`** - an `<img>` cannot change its mood. The
  dashboard fetches the file once and puts it in the tile
  (`mountChatWizard`), so the file stays the single copy; the static
  `#wiz-agent` glyph stands in if the fetch fails.
- No `id` anywhere inside, so inlining it twice is safe. Its `<style>` is scoped
  to `svg[data-mood=…]` and `.wiz-*` classes.
- The silhouette is `currentColor` (the tile sets `color: var(--txt)`).
- **`--orb`** overrides the mood's orb colour:
  `svg.style.setProperty('--orb', '#38bdf8')`.
- **`--gx` / `--gy`** shift the gaze; each mood sets its own, and the caller can
  override them per state.
- **`--blink-delay`** staggers blinking when several copies share a page. The
  chat sets it once, at random within 4.7 s:
  `svg.style.setProperty('--blink-delay', (-(Math.random() * 4.7)).toFixed(2) + 's')`.
- **`prefers-reduced-motion` is the file's job.** It freezes the bob and keeps
  "talking" legible by holding the mouth open. Do not add a reduced-motion rule
  in the page - it would override that.
- **The mapping is latched, not sampled.** A stream pauses for a tool call or a
  slow token; recomputing "speaking" each tick made the face snap
  thinking→talking and restarted the mouth on every gap. The live length is
  compared with the last tick instead, and "talking" is held for 2.5 s after the
  last change.
- **A new face must survive two ticks (1.8 s)** before it is shown, so a
  one-tick blip never appears; `problem` is immediate. A verdict (happy/problem)
  lives 12 s and then decays to neutral - a permanent grin or a permanent red
  pulse would be lying about the state.
- Facts it reads, all already on the page: `S.st.agent.jobs` for status, the
  polled job's `live`/`liveThink` for streaming, `cmdBusy` for the command bar,
  `S.conn` for the connection, and five minutes without input for sleep.

### The expression strip and the header pair

Two places show a bot's faces beyond the crew bar:

- **`#chatBot`**, mounted by `mountChatWizard` beside the 80 px mascot, is hidden
  unless the selected run has a crew slug. It draws that bot's avatar uncropped
  at 112 px and, beside it, a 3×2 grid of its six expressions
  (`CHAT_BOT_MOODS`); the one `crewAvatarMood` maps the run's status to is
  ringed. The thumbnails reuse `crewFullAvatarHtml(slug, status, mood)` with
  `CHAT_BOT_STATUS` standing in a status for each mood, so the strip is the real
  files, not a second drawing.
- **`.idpair`** sits in the header of all four Chat sub-tabs (Chat, Library,
  Editor, Team): `.avatarimage` is the assistant (`pa.avatar`, wearing
  `WIZ.mood`) and `.crewimage` is the selected run's bot, or a dimmed glyph when
  the chat has none. `mountIdPairs` inserts it after the pane's `<h2>`;
  `renderIdPairs` fills it on the crew-bar poll and rebuilds only when the
  avatar, its mood, the bot or the run's status changes. Clicking the crew image
  opens that bot's channel; clicking the assistant image opens the avatar
  picker. Both are views over state the page already holds - no new storage.

The `assets\` copy is from the wizard SVG session (2026-11-22, second revision:
20 moods, 21,180 bytes) and is byte-identical to
`D:\pascal\wiz\wizard-avatar.svg`; the sprite above is unchanged by it.

## Adding an eleventh

1. Draw the prop, not the figure: `<symbol id="wiz-<name>" viewBox="0 0 64 64">`
   with `<use href="#wizbody"/>` first, then one group in `currentColor` at
   roughly x 44-63, y 20-52 (the other hand is empty there).
2. Put it in the sprite in `ui.html`, above `</svg>`.
3. Use it: a tab button's `<use href="#wiz-<name>">`, or `"symbol": "<name>"` in
   a module manifest.
4. Keep it stroke-first: `stroke="currentColor"`, `fill="none"`, width 3-3.4,
   round caps - the whole set reads as one hand.

Nothing has to be registered: `buildModuleTabs()` asks the document whether the
symbol exists. A new *emoji* needs nothing at all - write it in the manifest.
