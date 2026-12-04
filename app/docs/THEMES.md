# Themes: the dashboard's look, as data

One setting, `ui.theme`, names a theme. A theme is one entry in
`modules/theme/themes.json`. Nothing about a particular look is compiled into
`ui.html` — that file gained two lines (a stylesheet link and a script tag) and
nothing else.

```
modules/theme/
  module.json     the app: Settings > Theme
  themes.json     the themes themselves
  theme.psm1      reads themes.json, emits CSS, validates a choice
  theme.html      the picker, with a live preview
assets/
  mutants.css     the tubes: layout, animation (ported from example.com)
  mutants.js      builds the tubes as inline SVG; hangs the rails and CRT lines
```

## What a theme can change

| Key | Meaning |
|---|---|
| `id` | what `ui.theme` stores; also the CSS comment name |
| `label`, `description` | the card in the picker |
| `swatch` | three colours for the card, nothing more |
| `vars` | CSS custom properties set on `:root` |
| `body` | a `background` value for `body`, or blank |
| `css` | extra rules, appended last, or blank |
| `mutants` | true: build test-tube rails down both edges |
| `crt` | false, true, or `"soft"`: a scanline overlay element |

Only `id` is required. A theme that sets nothing is a no-op, which is exactly
what `midnight` is — and therefore the way back.

The four that ship:

- **midnight** — the dashboard as it was. No overrides at all.
- **lab** — phosphor green on black, monospace, CRT lines, mutant rails.
- **brass** — the leather-and-brass wizard panel from the same site.
- **amber** — amber phosphor, monospace, CRT lines.

## How it reaches the page

Two routes, both in `theme.psm1`:

```
GET  /api/modules/theme/theme.css    the active theme, as CSS
GET  /api/modules/theme/state        { active, themes[] } for the picker and the script
POST /api/modules/theme/set          { id } - validated, then saved
```

`ui.html` links `theme.css` **last in the head**, after its own 700 KB `<style>`.
That position is the whole trick:

- a stylesheet is render-blocking, so the theme is applied **before first paint**
  — no flash of the default look;
- being later in the document, it wins on equal specificity, so the theme
  overrides `--bg`, `--txt` and the body background **without `!important`** and
  without the page needing to know a theme exists.

`assets/theme.css` (the shared stylesheet every feature page links) `@import`s
the same URL. Because that file's `body` rule is written in terms of `var(--bg)`
and `var(--txt)` rather than literals, importing the tokens is enough for a
feature page to follow the theme. What it does **not** get is the theme's own
`body` background stack — an `@import` lands *before* the importing file's rules.
That is deliberate: a feature page keeps its own simple background, and the
theme supplies the colours.

On the public Funnel vhost `/api/*` answers 404 outside the player allowlist, so
the import fails there and the public pages stay on the default tokens. It is a
silent 404, not an error.

## The mutants

They are the ones from `example.com`, ported rather than linked: a tube is
inline SVG built from three choices — palette, face, accessory — so 26 mutants
are a table, not 26 drawings. `mutants.js` exposes `window.MM` (`tube`, `row`,
`rowRandom`, `randomMutants`, `peek`) so the picker can show a real row instead of
a screenshot that goes stale.

On the dashboard it does two things, and only if the active theme asks:

- **rails** — two columns of small tubes at the very edges. They live in a gutter
  of their own: `mutants.js` puts `mm-rails` on the body and the stylesheet insets
  `.wrap` by one rail, so a tube can never land on top of the thing being worked
  on. `pointer-events:none`, hidden below 1280px.
- **CRT lines** — an element, not a pseudo-element. The dashboard already uses
  `body::before` and `body::after`; a theme must not take one of those away.

`mutants.css` is not linked by `ui.html`. The theme stylesheet `@import`s it when
a theme sets `mutants` **or** `crt` — the CRT rules live in that file too, so a
theme with lines but no tubes still needs it. That keeps the dependency with the
theme rather than in the dashboard, at the cost of one rule worth remembering:

> **A tube without `mutants.css` is an unstyled SVG** — 104 px wide, stacked in
> normal flow at the bottom of the page. That is not a hypothetical; it is what
> shipped in the first cut. The `<svg>` also carries explicit `width`/`height`
> attributes now, so even that failure looks small rather than enormous.

Both the rails and the lines are off under `prefers-reduced-motion: reduce`, and
off in print.

Fizz: a bubble rises out of a random tube every ~1.4 s, capped at three per tube,
each removing itself when its animation ends. One interval per container, so the
picker re-rendering its preview does not leak a timer per click.

## Adding a theme

Add an object to `themes.json` and reload. There is no code to touch, no route to
register, and the picker, the stylesheet and the rails all read the same file.

```json
{
  "id": "cobalt",
  "label": "Cobalt",
  "description": "Cold blue on near-black.",
  "swatch": ["#04070f", "#5cb8ff", "#0a2a4d"],
  "vars": { "--bg": "#04070f", "--txt": "#d6e8ff", "--cyan": "#5cb8ff" },
  "body": "radial-gradient(1000px 560px at 50% -10%, rgba(92,184,255,.12), transparent 60%), #04070f",
  "css": "",
  "mutants": false,
  "crt": "soft"
}
```

Then `ui.theme = cobalt` — from the picker, or from Settings > Look, or from the
API; they are the same key.

## Traps worth knowing

- **`theme.css` is sent `no-store`, but the page holding it is not.** After
  changing `ui.theme` outside the picker (an API call, a settings edit), a plain
  reload may show the old look. Hard-reload once. The picker reloads the parent
  window itself, so the normal path does not hit this.
- **A broken `themes.json` falls back to Midnight alone** rather than throwing.
  A typo costs you the picker for a moment, never the dashboard's look.
- **An unknown `ui.theme` is not an error** — it means "the first theme", which
  is the no-op one. Deleting a theme that is in use cannot leave the dashboard
  unskinned or broken.
- **The rails are decorative.** They are `aria-hidden`, not focusable, and they
  do not exist below 1280px, so nothing depends on them being visible.

## Verified

On the live instance, after deploy:

- `GET /api/modules/theme/state` lists four themes and names the active one;
- `GET /api/modules/theme/theme.css` returns the active theme's tokens with
  `Cache-Control: no-store`;
- `/theme` serves the picker, which previews a theme on the page itself before
  saving;
- `mutants.js` parses under `node --check`, and the installed copies in
  `/data/modules/theme/` hash-match the repo.
