# App packages: build outside, import inside

An app is a folder under `modules\<name>\`. The same folder is a **package**: you
can build it anywhere, hand it to another agent, and import it here without a
restart.

## The package

```
<name>\
  module.json      required - the manifest
  <name>.html      required - the page (served at /<name>, embedded if pane:true)
  <name>.psm1      optional - server code: Invoke-ModuleRoute, toolsFunction
  README.md        optional - notes for the next person
```

`module.json`:

```json
{
  "name": "121trading",
  "label": "121 Trading",
  "description": "One sentence about what it shows.",
  "version": "1.0",
  "enabledByDefault": true,
  "pane": true,
  "routes": false,
  "tabGroup": "apps"
}
```

- `name` - folder and URL (`/<name>`), lowercase letters/digits/hyphens.
- `pane: true` embeds the page as a dashboard tab; `false` opens it in its own window.
- `routes: true` only when you also ship `<name>.psm1` with `Invoke-ModuleRoute`.
- `tabGroup: "apps"` puts the tab under the Apps menu instead of a top-level button.
- `symbol` / `icon` are optional: a tab glyph name, or one emoji for the tile.

The page must start with `<!doctype html>` and link the shared theme:

```html
<link rel="stylesheet" href="/assets/theme.css">
<script src="/assets/embed.js"></script>
```

`embed.js` hides the "back to poweragent" link when the page is inside a pane.

## Three ways to make one

1. **In place** - `app_create {name, label, pane, page}` writes `modules\<name>\`
   directly. Fast, but the folder is the installed app.
2. **Scaffold, edit, import** - `app_scaffold {name, label}` writes a *package*
   to `workspace\apps-build\<name>\`. The agent can edit that folder (it may
   write the workspace but not the app root), then `app_import {path}` installs
   it. This is the normal way to build something with more than one revision.
3. **From another agent or machine** - ask for the folder as a `.zip` of the
   shape above, copy it here, and `app_import {path}` (or **Apps > import app**).

## Export

`app_export {name}` writes `dist\<name>-app.zip` - the installed folder as a
package, for another machine. `POST /api/apps/export {name}` does the same.

## Import

```
app_import { path: "D:\\builds\\sdr-app.zip", force: false }
POST /api/apps/import { "path": "...", "force": false }
```

The importer accepts a folder or a `.zip`, finds `module.json` at the root or in
one subfolder, requires `<name>.html`, and refuses to replace an existing app
unless `force` is true. Nothing needs a restart: `modules\` is scanned on every
settings read, so the tile, tab and page appear immediately. A new app is
enabled by default; toggle it in Settings > Features.

## Safety

The page runs in the dashboard's origin and any `.psm1` runs server-side with
the user's rights. Only import packages you trust. `app_import` and
`app_export` are `ask` tools, so the agent asks before installing or packaging.

## Worked example: an SDR page

```text
app_scaffold { name: "sdr", label: "SDR Radio", pane: true }
# edit workspace\apps-build\sdr\sdr.html - a waterfall, a tuning form, a
# /api/modules/sdr/* route if you ship sdr.psm1
app_import { path: "D:\\ocg\\poweragent\\workspace\\apps-build\\sdr" }
```

Or tell another agent: *"Build a PowerAgent app package called sdr: module.json
plus sdr.html that links /assets/theme.css and /assets/embed.js, showing a
waterfall from my SDR; return it as a zip."* Then import the zip.
