# The menu bar and the app-actions menu

Two different things are called "menu" in the dashboard. Keeping them apart is
most of understanding this code.

- **The tab bar** - the row of buttons at the top. Some are built-in pages
  (Chat, Monitor, Settings...), some are drop-downs (Apps, Links, Comms), and
  some are **group menus** that fill themselves (Games, Config).
- **The app-actions menu** - the little menu that opens when you right-click an
  app, or left-click the **...** button on its tile. It is how an app is moved
  between menus, disabled or deleted.

## Every app has a group, and a group is a menu

There are eight groups, and every app belongs to exactly one:

```
llm   chat   apps   links   comms   games   help   config
```

`GET /api/apps` reports it as `group` (the id) and `groupLabel` (what to show).
The Apps panel files apps by it, and `GET /api/menus` **builds one menu per
group** from the registry - so installing an app puts it on its menu and in its
section with no list anywhere to edit. There is no second registry.

The group is resolved once, in `Resolve-AppGroup` (`core\80-router.ps1`), in this
order:

| Order | Source | Example |
|---|---|---|
| 1 | a `group` field in `module.json` | a new manifest naming its home outright |
| 2 | `tabGroup`, when it names a group | `"tabGroup": "comms"` |
| 3 | a small name table (`AppGroupByName`) | `terminal` -> links, `tls` -> config |
| 4 | `category` | `Play` -> games, `Security` -> config |
| 5 | nothing matched | `apps` |

`"tabGroup": "custom:games"` is read as `games`: naming a custom menu after a
group is the same filing, not a second one. A custom id that is *not* a group
stays a custom group, which is how an operator-made menu still collects apps.

If an app is in the wrong place, the fix is its `module.json` - that is the
app's own opinion, and it is where the truth should live. Nine game packs and
Game House used to say `"tabGroup": "apps"` while their category said `Play`;
the manifests were wrong, not the resolver.

## What a page can be

A module's `module.json` decides:

| Manifest | Result |
|---|---|
| `"pane": true` and no group | its own top-level tab |
| `"pane": true, "group": "apps"` (or `links`, `comms`, `games`, `help`, `config`) | listed inside that drop-down; no top-level tab |
| `"pane": true, "group": "chat"` (or `llm`) | a sub-tab strip inside Chat / LLM |
| `"pane": true, "group": "custom:<id>"` | listed inside the operator's menu with that id |
| `"pane": false` | no tab; the page opens in its own window from Apps |

## Menus the operator makes

A menu in `data\menus.json` may be **curation** of a group menu (an id that
matches a group: its label, its icon, a hand-made submenu) or a menu of its own
(any other id). Right-click the tab bar (empty part) for **Add a menu**;
right-click a menu button for rename, add submenu, delete.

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
  `monitor`, ...). A menu is not a second registry of apps.
- One level of submenu. Two is a file manager, not a menu bar.
- A stored menu **overrides the generated one with the same id**: its label and
  icon win, its items come first, and a stored submenu *claims* its children so
  they are not also listed flat beside it. Everything else filed under the group
  is appended, so the menu still fills itself as apps are installed.
- The dashboard does not draw a generated menu for a group that already has a
  button on the bar (Chat, LLM, Apps, Links, Comms, Help) - those drop-downs fill
  themselves from `/api/apps`. Games and Config get a bar button of their own.

API: `GET /api/menus`, `POST /api/menus {menus:[...]}`. The POST replaces the
whole list - read, change, write. `data\menus.json` is the only store.
## The app-actions menu

Opened by:

- **right-click** on an app tile, a module tab, or a row in the Apps menu;
- **left-click** on the **⋯** button shown on every tile and Apps-panel row
  (added because a one-button trackpad should not need to know about
  right-click). It is faintly visible at rest (`opacity:.42`) rather than hidden
  until hover: uninstall used to live behind a control nobody could see.

It offers, in order:

| Entry | What it does |
|---|---|
| Open / Switch to it | normal activation |
| **Uninstall (move to trash)…** | second item, with a confirm press - it was the last row of a menu that had grown past the screen |
| Add to &lt;menu&gt; (`pin|…`) | adds a **pointer** to an operator menu, leaving the app where it is (tabs only) |
| Edit this app in the chat | opens Chat with the absolute folder |
| **Place it** / **Show it** | one `<select>` instead of ten rows: its own tab, or one of the menus on the bar, with the current home selected |
| Reload / Open in its own window | page actions |
| Move to a category… | tidy-up group in Apps |
| Export as a package (.zip) | see `STORE.md` |
| Disable / Enable | Settings > Features toggle |

The placement list used to be a row per menu ("Under the Apps menu", "Under the
Links menu", …) plus a row per *submenu* in the pin list. That made the menu
605 px tall on this box, with Uninstall at the bottom. It is a select and one
line now, and the menu is about 337 px.

### The "Place it" list is dynamic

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
