# Themes: the dashboard's look, as data — shipped from the store

The theme app is a **store package**, not part of the image. It lives in the `pas`
store as `theme/`, and the dashboard keeps only two links to it. That is deliberate:
a look is a preference, not a capability, so it should be installable, replaceable
and removable like any other app — and an install should not have to be undone by
a rebuild.

```
pas/theme/          the package (the store publishes it to github.com/.../pas)
  module.json       Settings > Theme, routes on
  theme.html        the picker: cards, a live preview, one button to save
  theme.psm1        reads themes.json, emits CSS, serves the files, keeps the choice
  themes.json       the themes themselves
  mutants.css       the test-tube layout and animations
  mutants.js        builds each tube as inline SVG; hangs the rails and the CRT lines
  README.md         the same story, for whoever opens the folder
```

## What the dashboard keeps

Two tags in `ui.html`, and one `@import` in `assets/theme.css`:

```html
<link rel="stylesheet" href="/api/modules/theme/theme.css">   <!-- last in <head> -->
<script src="/api/modules/theme/mutants.js" defer></script>
```

```css
/* assets/theme.css, line 1 - so feature pages follow the tokens */
@import url("/api/modules/theme/theme.css");
```

**All three are a 404 away from being no-ops.** Remove the app and the dashboard
keeps its built-in look, the feature pages keep theirs, and nothing errors — which
is what makes it safe for the look to live in the store instead of in the image.

The stylesheet is linked **last in the head** on purpose: a stylesheet is
render-blocking, so the theme applies before first paint (no flash of the default),
and being later in the document it wins on equal specificity, so it overrides the
tokens and the body background **without `!important`**.

`assets/theme.css` `@import`s the same URL because that file's `body` rule is
written in terms of `var(--bg)` and `var(--txt)`; importing the tokens is enough for
a feature page to follow the theme. What it does not get is the theme's own `body`
background stack — an `@import` lands *before* the importing file's rules. That is
deliberate: a feature page keeps its own simple background.

On the public Funnel vhost `/api/*` answers 404 outside the player allowlist, so the
import fails there and the public pages stay on the default tokens. A silent 404,
not an error.

## What a theme can change

| Key | Meaning |
|---|---|
| `id` | what the choice stores; also the CSS comment name |
| `label`, `description` | the card in the picker |
| `swatch` | three colours for the card, nothing more |
| `vars` | CSS custom properties set on `:root` |
| `body` | a `background` value for `body`, or blank |
| `css` | extra rules, appended last, or blank |
| `mutants` | true: build test-tube rails down both edges |
| `crt` | false, true, or `"soft"`: a scanline overlay element |

Only `id` is required. A theme that sets nothing is a no-op, which is what
`midnight` is — and therefore the way back.

The four that ship: **midnight** (the dashboard as it was), **lab** (phosphor green
on black, monospace, CRT lines, mutant rails), **brass** (the leather-and-brass
wizard panel from example.com) and **amber** (amber phosphor, monospace, CRT).

## Where the choice lives

`/data/theme.json` — `{"id":"lab","changed":"…"}`. Not inside the package: the store
replaces the folder on an update, so a file kept there would be lost by the update
that fixed it. An unknown or missing id means "the first theme", which is the one
that changes nothing, so deleting a theme that is in use cannot leave the dashboard
unskinned or broken.

## Adding a theme

Edit `themes.json` — in the store package, or in the installed folder
`/data/modules/theme/themes.json` — and reload:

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

Publishing that properly is a `version` bump in `module.json` plus a new `sha256`
in the store's `index.json` — see `STORE.md`. Editing the installed folder works
immediately but leaves it out of step with its published hash, so the next install
of the same version would be refused.

## The mutants

Ported from `example.com`, not linked: a tube is inline SVG built from three
choices — palette, face, accessory — so 26 mutants are a table, not 26 drawings.
`mutants.js` exposes `window.MM` (`tube`, `row`, `rowRandom`, `randomMutants`,
`peek`) so the picker shows a real row instead of a screenshot that goes stale.

On the dashboard, and only if the active theme asks:

- **rails** — two columns of 42px tubes at the very edges, in a gutter of their own:
  `mutants.js` puts `mm-rails` on the body and the stylesheet insets `.wrap` by one
  rail, so a tube can never land on top of the thing being worked on. Hidden below
  1280px.
- **CRT lines** — an element, not a pseudo-element. The dashboard already uses
  `body::before` and `body::after`; a theme must not take one of those away.

`mutants.css` is not linked by the dashboard: `theme.css` `@import`s it when a theme
sets `mutants` **or** `crt`, because the scanline rules live in that file too. That
gives the one rule worth remembering:

> **A tube without `mutants.css` is an unstyled SVG** — 104 px wide, stacked in
> normal flow at the bottom of the page. That is not hypothetical; it is what
> shipped in the first cut. The `<svg>` now carries explicit `width`/`height`, so
> even that failure stays small.

Both rails and lines are off under `prefers-reduced-motion: reduce`, and off in
print. Fizz: a bubble rises out of a random tube every ~1.4 s, capped at three per
tube, one interval per container.

## Traps worth knowing

- **`theme.css` is sent `no-store`, but the page holding it is not.** After
  changing the theme outside the picker, a plain reload may show the old look.
  Hard-reload once. The picker reloads the parent window itself.
- **A broken `themes.json` falls back to Midnight alone** rather than throwing.
- **`Get-ThemeList` returns its array as one object** (`,$out`), so piping it into
  `ForEach-Object` hands the array to the script block and every field comes back
  as a list of one. Assign first, then loop.

## Verified

On the live instance: installed from the store with `verified: true` against the
published `sha256`; `/api/modules/theme/{state,theme.css,mutants.css,mutants.js}`
all answer from the app's own folder; the choice written to `/data/theme.json`;
`/theme` serves the picker; and after the image was rebuilt **without** the module,
the dashboard still ran the store copy — because `modules/` is the volume and
`modules-sync.py` only ever adds or upgrades what the image ships.
