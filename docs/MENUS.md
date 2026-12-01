# The menu bar and the app-actions menu

Two different things are called "menu" in the dashboard. Keeping them apart is
most of understanding this code.

- **The tab bar** — the row of buttons at the top. Some are built-in pages
  (Chat, Monitor, Settings…), some are drop-downs (Apps, Links, Comms), and some
  are menus the operator made (Games).
- **The app-actions menu** — the little menu that opens when you right-click an
  app, or left-click the **⋯** button on its tile. It is how an app is moved
  between menus, disabled or deleted.

## What a page can be

A module's `module.json` decides:

| Manifest | Result |
|---|---|
| `"pane": true` and no `tabGroup` | its own top-level tab |
| `"pane": true, "tabGroup": "apps"` (or `links`, `comms`) | listed inside that drop-down; no top-level tab |
| `"pane": true, "tabGroup": "chat"` (or `llm`) | a sub-tab strip inside Chat / LLM |
| `"pane": true, "tabGroup": "custom:<id>"` | listed inside the operator's menu with that id |
| `"pane": false` | no tab; the page opens in its own window from Apps |

`custom:<id>` is not a special case bolted on: `id` is a menu in
`data\menus.json`, and the app is rendered as a member of it.

## Menus the operator makes

Right-click the tab bar (empty part) for **Add a menu**; right-click a menu
button for rename, add submenu, delete. Stored in `data\menus.json`:

```json
[
  {
    "id": "games",
    "label": "Games",
    "icon": "apps",
    "items": [
      { "kind": "tab", "id": "module-games", "label": "Game House" },
      { "kind": "menu", "label": "Packs", "items": [ { "kind": "tab", "id": "module-risk", "label": "Risk" } ] }
    ]
  }
]
```

- `items` are **pointers at panes that already exist** (`module-<name>`, `agent`,
  `monitor`, …). A menu is not a second registry of apps.
- One level of submenu. Two is a file manager, not a menu bar.
- A menu can also carry **filed apps** that are not listed in `items`: any module
  whose `tabGroup` is `custom:<id>` is merged into the menu at render time.
  Filed apps appear before the first submenu, so they do not end up under
  another heading.

API: `GET /api/menus`, `POST /api/menus {menus:[…]}`. The POST replaces the
whole list — read, change, write. `data\menus.json` is the only store.

## The app-actions menu

Opened by:

- **right-click** on an app tile, a module tab, or a row in the Apps menu;
- **left-click** on the **⋯** button shown on every tile and Apps-panel row
  (added because a one-button trackpad should not need to know about
  right-click).

It offers, in order:

| Entry | What it does |
|---|---|
| Open / Switch to it | normal activation |
| Add to &lt;menu&gt; (`pin|…`) | adds a **pointer** to an operator menu, leaving the app where it is |
| Edit this app in the chat | opens Chat with the absolute folder |
| Remove from the menu bar | `pane: false` (the page and tile stay) |
| Give it its own tab | `pane: true`, no `tabGroup` |
| **Under &lt;menu&gt;** | files the app under that menu (`tabGroup`) — one entry per menu on the bar, with a tick on its current home |
| Reload / Open in its own window | page actions |
| Move to a category… | tidy-up group in Apps |
| Export as a package (.zip) | see `STORE.md` |
| Disable / Delete | Settings > Features toggle / move the folder to trash |

### The "Under …" list is dynamic

`appMenuTargets()` builds it at open time: the built-in drop-downs and sub-tab
strips, then **every menu in `CUSTOM_MENUS`**. Make a menu and it is in this list
the next time the menu opens — the menu is re-read from `/api/menus` before it is
drawn (`openAppMenu` → `loadCustomMenus`), so a menu made in another tab appears
too.

Choosing one calls `POST /api/apps/menu`:

```json
{ "name": "starlanes", "pane": true, "group": "custom:games" }
```

`Set-FeatureAppMenu` (`app/appstore.psm1`) validates `group` against the menus
that actually exist and rewrites `pane`/`tabGroup` in `modules\<name>\module.json`
(UTF-8, atomic replace). The next `/api/apps` read sees it; no restart.

### Failure modes, deliberately handled

| Situation | Behaviour |
|---|---|
| `group` names a menu that does not exist | 400; the error lists the menus that do |
| the menu is deleted later | its filed apps are moved back under **Apps** before the menu goes |
| a manifest names a deleted menu anyway | `effectiveGroup()` gives the app its own tab instead of hiding it |
| `/api/menus` could not be read | `CUSTOM_MENUS_READY` stays false, so nothing is treated as "deleted" |
| a grouped module has no top-level tab | it still owns a pane; the menu entry opens it |

## Where the code is

`app/ui.html` (one inline script):

| Function | Role |
|---|---|
| `tabGroupItems(group)` | what a menu shows: built-in destination + members; for `custom:` merges stored items and filed apps |
| `customMenuItems`, `customMenuByGroup` | read a custom menu into renderable rows |
| `appMenuTargets`, `appMenuGroupLabel` | the dynamic "Under …" list and its labels |
| `appMenuItems`, `renderAppMenu`, `appMenuAct` | build, draw and act on the app-actions menu |
| `wireTabGroupHover`, `openTabGroup` | open a drop-down on hover/click |
| `rebuildCustomMenus` | (re)draw the operator menus on the bar |
| `effectiveGroup`, `buildModuleTabs` | decide tab vs menu membership, build panes |
| `renderApps`, `appMegaHtml`/`appMegaBodyHtml` | the Apps page and panel, including the ⋯ button |

Server side: `app/appstore.psm1` (`Set-FeatureAppMenu`), `app/core/90-auth.ps1`
(`/api/apps/menu`, `/api/menus`), `app/features.psm1` (carries `tabGroup` into
`/api/apps`).

## Adding a menu item without the UI

```sh
# add the app under Games by editing its manifest
curl -X POST http://127.0.0.1:7795/api/apps/menu \
  -H 'Content-Type: application/json' \
  -d '{"name":"starlanes","pane":true,"group":"custom:games"}'
```

For a store-published app, put `"tabGroup": "custom:games"` in its
`module.json` and the same value in the store's `index.json` entry. If the
installing machine has no Games menu, the app still gets its own tab — it never
disappears.
