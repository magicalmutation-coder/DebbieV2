# Adding an app, a tool or an MCP server

This is the practical guide: what to add, where it goes, and how to check it
without reading `ui.html`. The reference material it leans on is
`docs\REFERENCE.md` §1b (module layout), §3 (HTTP API) and §8 (invariants).

**The short version**

| You want | Add | Where |
|---|---|---|
| A page with its own window | `module.json` + `<name>.html` | `modules\<name>\` |
| A page as a tab inside the dashboard | the same two files, plus `"pane": true` | `modules\<name>\` |
| A page + agent tools + API routes | `module.json` + `<name>.psm1` + `<name>.html` | `modules\<name>\` |
| Tools, routes or a background loop with no page | `module.json` + `<name>.psm1`, `"pane": false` | `modules\<name>\` |
| An agent tool with no UI at all | `plugin.json` + `plugin.psm1` | `plugins\<name>\` |
| A capability another program already speaks | an entry in `mcp.json` | app root |
| A setting for any of the above | one entry in `Get-ConfigSchema` | `config.psm1` |

Nothing in this list requires editing `ui.html`. If a feature does need an edit
there, the mechanism is wrong - fix the mechanism (AGENTS.md §2b).

---

## 1. A feature app (page only) - five minutes

An app is a folder. It is scanned on every settings read, so the dashboard sees
it without a restart, and its toggle is in **Settings > Features** automatically.

```
modules\garden-log\
  module.json
  garden-log.html
```

`module.json`:

```json
{
  "name": "garden-log",
  "label": "Garden log",
  "description": "What was planted, when it was watered, and what the weather did.",
  "version": "1.0",
  "enabledByDefault": true,
  "routes": false,
  "pane": false
}
```

`guidance` is optional and is worth adding: it becomes the "use for" line in
the main agent's generated INSTALLED APPS list (REFERENCE §1b). A description
says what the app is; `guidance` says which task should choose it.

`help` is optional and is how an app documents **itself**. The Help tab shows it
under "App: &lt;label&gt;" while the app is enabled, and it disappears with the app -
so app instructions never live in `ui.html` beside the core ones, where they
would outlive the thing they describe:

```json
"help": {
  "steps":     [["Connect it", "Where the token goes and how to get one."]],
  "fixes":     [["It says it is not answering", "The URL, then the token, then test."]],
  "shortcuts": [["Ctrl+G", "open the garden log"]],
  "slash":     [["/garden", "add a line to today"]]
}
```

Each entry is `[title, text]`; text may use `**bold**` and backticks like the
core entries. `/api/help` returns them as `moduleHelp`, only for enabled
modules. `docs\REFERENCE.md` §1b is the source of truth for the field list.

`garden-log.html` - a complete page, no build step:

```html
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Garden log - poweragent</title>
<link rel="stylesheet" href="/assets/theme.css">
<script src="/assets/embed.js"></script>
</head>
<body>
<main style="max-width:820px;margin:0 auto;padding:26px 22px">
  <h1>Garden log</h1>
  <p id="out">loading...</p>
</main>
<script>
fetch("/api/apps", { cache: "no-store" })
  .then(function (r) { return r.json(); })
  .then(function (r) {
    var me = (r.apps || []).filter(function (a) { return a.name === "module:garden-log"; })[0];
    document.getElementById("out").textContent = me ? ("status: " + me.status) : "not listed yet";
  });
</script>
</body>
</html>
```

What you get, immediately:

- the page at **`/garden-log`** (and nowhere else - never link `<name>.html`);
- a tile in **Apps > Modules**; clicking it opens the page in its own window;
- a toggle in **Settings > Features**, on by default, with a description;
- turning it off makes the page 404 and the tile grey.

**Check it:** `GET /api/apps` should list `module:garden-log` with `"url":
"/garden-log"`, and `GET /garden-log` should return your HTML. `pwsh -File
.\test-agent.ps1` does exactly this for a throwaway app it creates and deletes.

### Do not copy the theme

Link `/assets/theme.css`. It holds the colour tokens and the base reset, and it
is the one place a colour changes. A page that needs a different value keeps a
small `:root` override *after* the link - never a second copy of the block
(four copies had already drifted to two different `--panel` values).

`/assets/embed.js` marks a page that is being shown inside a dashboard pane, so
`theme.css` can hide its "back to poweragent" link (a link to `/` inside an
iframe loads the dashboard inside itself).

---

## 2. Make it a dashboard tab

Add one line to `module.json`:

```json
  "pane": true
```

Reload the dashboard: the app is now a tab, with a **reload** and a **pop out**
button in its header. The tab is built by `buildModuleTabs()` from `/api/apps` -
there is no entry anywhere in `ui.html`. Removing the line (or the folder, or
switching the module off) removes the tab.

The tab's glyph is chosen by name: `"symbol": "lab"` reuses `#wiz-lab`. The ten
names, the drawing code for all of them, and how to add an eleventh are in
`docs\ICONS.md`; without a symbol the tab gets the apps wand.

**A tab can open on one view under a shorter name.** `"tabLabel": "Files"` names
the bar tab while the Apps tile keeps the app's `label`; `"tabQuery":
"view=files&embed=1"` is appended to that tab's iframe and pop-out URL only.
`modules\graph` uses both: the core **Files** tab opens `/graph?view=files&embed=1`
with no second header, while the Apps tile still opens `/graph` on Mail.

**To put the page under a tab menu instead of its own tab**, add a second line:

```json
  "tabGroup": "apps"
```

`comms` and `apps` exist today. The pane is built exactly as above, but
`buildModuleTabs()` leaves out the top-level button and the menu lists it:
Comms offers Mail plus its modules, Apps is a panel with **every** app grouped
(Panes, Modules, Bridges, Other), so a page is one click away without opening
All apps. Both menus open on hover or click, and the button lights while one of
its modules is showing. The value is passed through `Get-FeatureManifests` →
`Get-FeatureView` → `/api/apps` as `group`, so a built-in menu is a
`tabGroupItems("<name>")` branch and a `.tabdrop` element in `ui.html`. A menu
the operator makes (Games, say) needs neither: its id comes from
`data\menus.json`, it is addressed as `custom:<id>`, and `tabGroupItems` merges
its stored items with every app filed under it. A grouped page still shows up in
Ctrl+K, from `APPS`.

**You do not have to edit the file by hand.** Right-click the app's tile, its own
tab, or its row in the Apps panel and choose **Add to the menu bar**, **Remove
from the menu bar**, **Give it its own tab**, or **Under ...** for any menu on the
bar (Apps, Comms, Links, Chat, LLM, and every menu you made). That is
`POST /api/apps/menu {name, pane, group}`, which calls
`Set-FeatureAppMenu` in `appstore.psm1`; it rewrites just those two fields in
`module.json` (UTF-8, atomic replace) and the next `/api/apps` read sees it, so
there is no restart. The same menu has **Edit this app in the chat**, **Disable**,
**Reload**, **Pop out** and **Delete** (modules only, two presses, to the trash).

The five live panes (Agent, Monitor, Library, Editor, Settings) stay
hand-written because they share the dashboard's `/events` tick. Everything else
belongs in a module page.

---

## 2b. Put it in Settings instead of on the main bar

An app that is *configuration* (the primary user, a connector's own settings) belongs
in the Settings tab, not as a tab of its own. One line:

```json
  "pane": false,
  "settings": true,
  "settingsSection": "Me and security"
```

`renderSettings()` renders one section per feature whose manifest says `"settings":
true`, titled with its `label`, and `showSetSection` shows the app's page in the single
iframe `#setEmbed`. Two rules make that safe:

- **The iframe is never moved.** `#setEmbed` is a sibling of `#setSections`, not a
  child, because Settings rebuilds its DOM whenever the security log refreshes and
  reparenting an iframe reloads its document (the section showed an empty box, then
  reloaded every three seconds).
- **The page is loaded once per app**, keyed on the iframe's `data-app`; setting `src`
  again reloads it. A section that is not an app hides `#setEmbed`.

`"settingsSection"` merges the app into a section that already exists instead of adding
one: the schema rows render first and the app's page sits underneath, with no second
header, and `setSecNames` lists the name once. That is how the primary user lives inside
**Me and security** (the renamed `Security` schema section) rather than beside it.

Without `"settings"`, the same page still opens from its Apps tile, so an app can be a
tab or a Settings section - pick the one that matches what it is.

---

## 3. A feature app with code: tools and routes

Add `<name>.psm1`. It is imported on its own, so it **cannot call the core's
functions** - import what it needs (`http.psm1` for `Send-JsonResponse`).

`module.json` gains two fields:

```json
  "toolsFunction": "Get-GardenTools",
  "routes": true
```

The module must define and export:

```powershell
# modules\garden-log\garden-log.psm1
Import-Module (Join-Path $PSScriptRoot '..\..\http.psm1') -Force -DisableNameChecking -WarningAction SilentlyContinue

function Get-GardenTools {
    # The plugin shape: name, policy, description, parameters, handler.
    # policy 'allow' runs silently; 'ask' blocks the run until the operator
    # answers; a handler is the name of a function in THIS module.
    @(
        [pscustomobject]@{
            name        = 'garden_log'
            policy      = 'allow'
            description = 'Record what was planted or watered, with the date.'
            parameters  = @{
                type = 'object'
                properties = @{
                    what = @{ type = 'string'; description = 'What happened, e.g. "planted tomatoes"' }
                }
                required = @('what')
            }
            handler     = 'Invoke-GardenLog'
        }
    )
}

function Invoke-GardenLog {
    param($A, $Job, $ArgsObj)
    $line = (Get-Date).ToString('yyyy-MM-dd') + '  ' + [string]$ArgsObj.what
    $file = Join-Path $PSScriptRoot '..\..\workspace\garden.log'
    Add-Content -LiteralPath $file -Value $line
    return 'logged: ' + $line
}

function Invoke-ModuleRoute {
    # Return $true only when you answered. Return $false to let the next module
    # (or the core router) have the request - the first $true wins.
    param($S, $Ctx, $Path, $Method, $Body)

    if ($Path -notlike '/api/modules/garden-log/*') { return $false }
    $action = $Path.Substring('/api/modules/garden-log/'.Length).Trim('/')

    if ($action -eq 'list' -and $Method -eq 'GET') {
        $file = Join-Path $PSScriptRoot '..\..\workspace\garden.log'
        $lines = @()
        if (Test-Path -LiteralPath $file) { $lines = @(Get-Content -LiteralPath $file) }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; lines = $lines })
        return $true
    }

    return $false
}

Export-ModuleMember -Function @('Get-GardenTools', 'Invoke-GardenLog', 'Invoke-ModuleRoute')
```

Rules that are not optional:

- **Name the file after the folder.** Two modules called `module.psm1` share one
  PowerShell module name, and `Import-Module -Force` replaces the previous one.
- **Export what is called.** A handler that is not in `Export-ModuleMember` is
  invisible to the dispatcher.
- **Routes run in a runspace pool.** `Invoke-FeatureRoutes` imports the module on
  first use in each runspace; nothing else in the module should assume it is
  already loaded.
- **No output except the return value.** A stray `Write-Output` becomes part of
  the tool result the model reads.
- **Do not name a local variable `$a` in a function whose parameter is `$A`** -
  PowerShell is case-insensitive, so the loop would overwrite the agent state
  with the first argument (invariant 118; this cost an hour).

The tool appears in the agent's list (and in Help) on the next settings read.
`app_create` writes exactly this shape for you; see §8.

---

## 4. A tool with no UI: a plugin

A plugin is one PowerShell module and a manifest, for a tool that needs no page
and no routes.

```
plugins\my-tool\
  plugin.json
  plugin.psm1
```

`plugin.json`:

```json
{
  "name": "my-tool",
  "version": "1.0",
  "description": "What it does, in one sentence. The fun one.",
  "toolsFunction": "Get-MyTools"
}
```

`plugin.psm1` exports `Get-MyTools` (the same shape as §3) and the handlers.
Plugins are only offered in the `full` tool profile; use a module if the tool
must also exist for `mud` or `minimal` runs.

Difference in one line: **a module is an app that may have tools; a plugin is a
tool that has no app.**

---

## 5. Give the app settings

Settings are generated from one schema, so an app's settings are one entry in
`Get-ConfigSchema` (`config.psm1`):

```powershell
[pscustomobject]@{ key = 'garden.location'; section = 'Garden'; label = 'Where the garden is';
                   type = 'text'; default = 'Bristol'; help = 'Used for the weather line.' }
```

The Settings tab, the API, the defaults and `GET /api/settings` all follow. A new
setting must also be **applied** - read it where it is used (or in
`Apply-AgentConfig` for per-run settings). A setting that is stored and never
read is a lie in the UI (invariant 25).

Secret values follow the same schema (`type = 'secret'`); they are masked in the
API and blank on save keeps the stored value.

---

## 6. MCP servers

An MCP server is a **separate program** that speaks the Model Context Protocol
over stdio and advertises tools. Each enabled entry is started as a child
process when the agent starts, and stays resident. The agent sees its tools as
`mcp__<server>__<tool>`.

Three ways in, all writing the same file (`mcp.json` in the app root):

**a. The dashboard.** Settings > Features > MCP servers: name, command,
arguments, environment, enabled. **Save** rewrites `mcp.json` and restarts all.

**b. The agent.** Ask it to add one; it has `mcp_list`, `mcp_save`,
`mcp_remove`:

> add an MCP server called github that runs
> `C:\Users\me\.local\share\mcp\nodeenv\Scripts\github-mcp-server.cmd`
> with `GITHUB_PERSONAL_ACCESS_TOKEN` read from
> `C:\Users\me\.config\opencode\github-token`

**c. The file.** Edit `mcp.json` and restart, or `POST /api/agent/mcp/restart`:

```json
{
  "servers": [
    {
      "name": "github",
      "command": "C:\\Users\\me\\.local\\share\\mcp\\nodeenv\\Scripts\\github-mcp-server.cmd",
      "args": [],
      "env": { "GITHUB_PERSONAL_ACCESS_TOKEN": "{file:C:/Users/me/.config/opencode/github-token}" },
      "enabled": true
    }
  ]
}
```

- **`{file:<path>}` is expanded when the server starts.** Use it so the token
  stays in one protected file instead of being copied into `mcp.json`. An
  unreadable file is skipped rather than passing the literal placeholder as a
  bearer token.
- **`.cmd` shims are fine** - they are launched through `cmd /c`.
- **`enabled: false` keeps the entry and does not start it.**
- **Secrets:** `mcp.json` is excluded from packages and refused on import.
  Treat it like the settings file.
- **The same file is what the dashboard's editor writes**, so a save must
  preserve every other server's `env` (it once did not: invariant 119).

**Check it:** `GET /api/agent/mcp` returns `ready`, `tools` and one row per
server with `connected`, `tools` and `error`. `mcp_list` says the same thing to
the agent. After a restart, `connected` should be true for the servers whose
commands exist; an `exited` error means the command ran and quit - try it by
hand, and check its token.

**Remove one:** `mcp_remove {name}` (or the dashboard). The tools disappear from
the next turn.

---

## 7. Let the agent do it

**Or do it without an agent: the App Creator.** `modules\appcreator` is a
dashboard tab (Apps > App Creator). Type what the app should do, optionally a
title, name, icon and whether it is a tab, pick the **LLM and model**, press **create**:
the model writes the page, `appstore.psm1` creates the folder, and the dashboard
is asked to show the new tab straight away. The same page lists every app with a
**remove** button (it moves the folder to `workspace\.trash\`). **Click an app's
row (or its edit button) to open it in the chat**: Chat opens with the composer
prefilled with the app's **absolute folder** and an instruction to read
`module.json` and the page, so you can say "show the crew as avatars instead of
bubbles" and send. Nothing is changed until you send, and the run reads the real
files rather than guessing a path from the workspace. The creator can do pages,
not server code - for routes and tools use the skeleton in §3, or ask the agent,
which can write those files too.

Three things make it more than a one-shot:

- **A second model can review the first draft.** Tick **hand off**, pick the
  second **engine and model**; the finished page is passed to it with the brief
  and it returns the corrected document, which is what gets installed. **Copilot
  is offered as its own engine** (`copilot`, the bridge's `/v1/models`) when its
  bridge is up, so a local 4B draft can be tightened by Copilot in seconds. If
  the reviewer fails, the first draft is kept and the result says why - a review
  never loses work.
- **Each app can get a chat and a project.** With "open a chat for this app"
  ticked (the default), creating starts a run under project `<name>` that reads
  the two files, summarises the app and waits for instructions - so it appears in
  **Chat > runs**, filed under a project named after the app, ready to tweak.
  The run uses the writer's engine and model unless that is Copilot (the agent
  does not run on the bridge), in which case it uses the app's last engine model.
- **The form survives a refresh.** The sentence, title, name, icon, the two
  engine/model pairs and the last created link are stored in `localStorage`, so
  reloading the dashboard (which reloads the pane's iframe) does not blank what
  you typed.

The tools exist so the agent can do the same, as an instruction rather than a
lesson:

- *"Add an app called plant-care with a page that lists the plants and when they
  were last watered. Put it in the dashboard as a tab."* → `app_create` with
  `pane: true`, then `fs_write` for the page.
- *"What apps do I have?"* → `app_list`.
- *"Add the context7 MCP server: command
  `C:\...\context7-mcp.cmd`, no arguments."* → `mcp_save`.
- *"Which MCP servers are connected, and which failed?"* → `mcp_list`.

`app_create` refuses to overwrite an existing folder, validates the name (2-40
characters, lowercase letters, digits, hyphens), escapes the label and
description into the page, and reports what it created. `mcp_save` and
`mcp_remove` are `ask` policy, so a non-YOLO run shows the change for approval
first. Neither ever edits `ui.html`.

---

## 8. Removing things

- **An app:** right-click its tile/tab/panel row and choose **Delete the app…**
  twice, the App Creator's **remove** button, `app_remove {name}`, or delete
  `modules\<name>\`. All of them move the folder to `workspace\.trash\`
  (`appstore-<stamp>\`) before anything is lost; its tile, tab, page, routes and
  tools go with it. `appcreator` itself cannot be removed this way - switch it off
  in Settings > Features instead. To take an app **off the menu bar but keep it
  working**, right-click → **Remove from the menu bar** (that sets `"pane": false`
  and leaves the page and tile); to disable it entirely, use **Disable the app**,
  which is the Settings > Features toggle.
  The same right-click menu moves a page under **any menu on the bar**:
  **Chat** and **LLM** as a sub-tab (`"tabGroup": "chat"` / `"llm"`),
  **Apps**, **Links** and **Comms** as a drop-down entry, and any menu the
  operator made as `"tabGroup": "custom:<id>"` (`id` from `data\menus.json`).
  The choices are read from the bar at right-click time (`appMenuTargets`), so a
  new menu is a target as soon as it exists; `tabGroupItems("custom:<id>")` lists
  that menu's stored items **and** the apps filed under it.
  `"tabGroup": ""` gives it a tab of its own.
- **A tool:** delete the module or plugin folder.
- **An MCP server:** `mcp_remove`, or the dashboard, or delete its entry from
  `mcp.json`.
- **A setting:** remove the schema entry. Old values stay in the settings file
  harmlessly; nothing reads them.

---

## 9. Verify, don't assume

After adding anything:

1. `GET /api/apps` - the app is listed with the fields you expect
   (`pane`, `tab`, `url`, `status`, `folder`, `canRemove`).
   `POST /api/apps/menu {name, pane, group}` then changes `pane`/`group` on the
   next read, without a restart. `group` may be a built-in menu or
   `custom:<id>` for a menu on the bar; an unknown menu is refused with 400.
2. `GET /<name>` - the page is served (and `/<name>.html` is not).
3. Settings > Features - the toggle is there, and turning it off removes the
   tile/tab and 404s the page.
4. `/api/help` - a new tool is listed with its parameters.
5. `pwsh -File .\test-agent.ps1` - starts its own instance and checks the page,
   the pane declarations, the theme asset, and creates/deletes a page-only app
   to prove the drop-in promise.
6. For UI work, look at the page. A byte count is not proof that a panel renders.

---

## 10. Porting a tool from another agent (Hermes, another framework, a skill library)

There is no binary importer and no plugin marketplace: agent frameworks do not
share a tool format. What travels is the *capability*, and it arrives in one of
three shapes. Choose by what the other thing speaks, not by what it is called.

**It speaks MCP.** Nothing to port. `mcp_save {name, command, args, env}`, or the
Settings editor, and its tools appear as `mcp__<server>__<tool>`. A remote MCP
endpoint is the same thing through `mcp-remote` (command
`...\mcp-remote.cmd`, args `["https://host/mcp"]`). This is the right boundary
for anything another agent may also use.

**It has an HTTP API.** Two options:

- a PowerShell module with a `toolsFunction` and one handler per call
  (`Invoke-RestMethod`; `policy = 'ask'` for anything that writes) - fastest
  here, see §3;
- a thin MCP server that wraps the API, when other agents should share it. A few
  dozen lines of Python or Node, then it is an MCP entry like any other.

**A python app can also carry a `.psm1`.** `"runtime": "python"` plus
`toolsFunction` is allowed: the app is the process and the `.psm1` only wraps its
API in agent tools (`modules\dawn\dawn.psm1` is the example). The entry may be a
nested path (`"entry": "app\\penpal.py"`). Read the port from
`jobs\apps\<name>.port`; never guess it, and never start the process from a tool
- Apps > \<name\> owns Install and Start. If the page is served under
`/api/py/<name>/`, its root-absolute `fetch('/api/...')` and links resolve to the
dashboard root: use `url_for` for server-rendered URLs and one prefix shim for
the app's own JS (REFERENCE invariant 139).

**A python app can own its tools without any `.psm1`.** Declare `"tools": true`
and answer two endpoints (`D:\ocg\papy\docs\CONTRACT.md` is the full contract):

```
GET  /tools   -> {"ok":true,"tools":[{name, policy, description, parameters}]}
POST /tool    -> {"ok":true,"result":"..."}      body: {"name":..., "args":{...}}
```

The dashboard appends those to the tool list in the same shape a `toolsFunction`
returns, and proxies `/api/modules/<name>/*` to the app, so a ported module keeps
the URL its page already calls (`/api/modules/rss/latest` does not need to know
who answers it). `Start-PyApp` passes the app `PAPY_DATA` (the `jobs` folder),
`PAPY_ROOT`, `PAPY_APP` and `PAPY_PORT` - use them rather than inventing paths,
and never guess the port (invariant 171).

Port a module in two steps, not one: add the python version beside the old one
and compare the same request on both, then delete the `.psm1` (invariant 172).

**A python app that needs an LLM gets `PA_LLM_PROVIDER` / `PA_LLM_BASE_URL` /
`PA_LLM_MODEL` as defaults** (the dashboard's active Ollama address and
`model.chat`). They are defaults, not settings: the app's own page owns its
provider and model, so a fresh install works and the operator can still point it
somewhere else. Do not add a per-app provider to `config.psm1`; that is a core
Settings entry for something the app can carry.

**It is a Python/JS function library** (another agent's "skills" or "tools").
Each function becomes one tool. Port the logic into a `.psm1` handler, or - better
when there are many, or they need Python - write an MCP stdio server whose
`tools/list` is those functions and whose `tools/call` runs them. That also keeps
its dependencies out of the dashboard process.

What does **not** port: the other agent's system prompt, memory, conversation
format and UI. Those are that agent's app. Bring the capability, not the agent.

Rules for a port:

- **One tool per capability**, names `[a-z0-9_]`, and a description that says
  when to use it. The model reads the description, not the code.
- **`policy = 'ask'`** for anything that writes, sends, spends or runs a command.
- **Secrets by reference**: a settings key (`type = 'secret'`) or `{file:...}` in
  an MCP `env` - never inline in `mcp.json` or in a tool description.
- **Nothing prints by accident**: standard output becomes the tool result.
- **Verify**: `/api/help` lists it with its parameters, ask the agent to use it,
  and `jobs\audit.log` shows the call.

---

## 10b. What an app can add by itself - and what goes when it is removed

This is the list to check before shipping an app, and the answer to "why is there
a leftover in my roster/settings". Everything manifest-driven is a **scan**, so the
folder is the switch; anything an app holds outside its folder is its own job.

| The app adds | By declaring | Gone when the folder is removed? |
|---|---|---|
| Apps tile, tab, menu group | `pane`, `tabGroup`, `tabLabel`, `tabQuery`, `category`, `symbol` | **Yes** - `/api/apps` and the tab bar are built from `modules\*\module.json` on every read |
| Help entries (steps, fixes, shortcuts, slash) | `help` | **Yes** - `/api/help` returns `moduleHelp` only for enabled manifests |
| Agent tools | `toolsFunction` in its `.psm1` | **Yes** - the module is unloaded when the feature is off or the folder is gone |
| HTTP routes | `routes: true` | **Yes** - the module is not imported, the route is not offered |
| A bot (crew member) | `bot: { slug, name, role, ... }` | **Yes** - `agent\63-crew.ps1` removes a member whose `from` app folder is gone (checked at most once a minute, so up to a minute of lag) |
| Routines it owns | `"from": "<app>"` in `schedules.json`, reconciled by `syncFunction` | **Yes** - switched off when the feature is toggled off, and `Remove-FeatureApp` deletes them |
| A boot hook, a Python child process | `startFunction`, `runtime: python` | **Yes** - stops when the module unloads |
| A **Settings section** | nothing - `Get-ConfigSchema` lives in `config.psm1` | **No.** Apps cannot add a Settings section. Ask for a core schema entry (as Integrations did) or keep the setting in the app's own page/JSON. A core section and its saved values outlive the app; the values are inert and reappear if it is reinstalled. |
| State it keeps outside its folder | its own files (`jobs\feeds.json`, `jobs\media-index.json`, `daybook\*.md`, ...) | **No, on purpose.** Uninstalling never deletes a person's data. Documented in the app's Help so nobody has to guess. |

Two consequences worth repeating:

- **Do not add a tab, a tool or a bot by editing core.** If the mechanism cannot do
  it, fix the mechanism (AGENTS.md §2b) - a hand-added entry is the one thing that
  will *not* disappear with the folder.
- **Removal is a move to `workspace\.trash\appstore-<stamp>\<app>`**, not a delete,
  so a mis-click is recoverable and `crew.json`/`schedules.json` are edited, not
  rewritten by hand.

Updates are the same install path: a store copy with a higher `version` shows an
**update** badge, and updating is an install with the same hash check and the same
confirmation (see §12). Nothing upgrades itself in the background.

---

## 11. Where things live

| Path | What |
|---|---|
| `modules\<name>\module.json` | the manifest: name, label, description, version, enabledByDefault, toolsFunction, routes, pane, icon |
| `modules\<name>\<name>.psm1` | tools + routes (optional) |
| `modules\<name>\<name>.html` | the page, served at `/<name>` (optional) |
| `plugins\<name>\` | a tool with no UI |
| `assets\` | shared page files, served at `/assets/<file>` (theme.css, embed.js) |
| `features.psm1` | discovery, enable/disable, tool and route aggregation |
| `core\80-router.ps1` | `Get-AppRegistry` - what the Apps tab and `/api/apps` show |
| `core\90-auth.ps1` | the page routes (`/`, `/<name>`, `/assets/*`) and the ETag |
| `agent\32-appstore.ps1` | `app_list`, `app_create`, `mcp_list`, `mcp_save`, `mcp_remove` |
| `mcp-client.psm1` | MCP: config, child processes, JSON-RPC, status |
| `mcp.json` | the MCP server list (secrets; never packaged) |
| `config.psm1` | the settings schema |
| `docs\REFERENCE.md` | the full reference, including the invariants |
| `ui.html` | the shell and the five live panes - **not** where a feature goes |

## 12. Publishing an app, and keeping one private

The store is a folder (or a git clone) with one directory per app and an
`index.json`. `Publish-StoreApp` copies **source only** - no `.venv`,
`__pycache__`, `node_modules`, `*.pyc` or logs - bumps the manifest version
first, merges the index entry, and commits/pushes when the store has a remote.
A batch publish is a loop over every folder in `modules\`, so say *which* app is
private **in the app**, not in the request:

- `"noPublish": true` in `module.json` - the app is refused outright, before any
  copy or version bump. Dawn is private this way.
- `"publishExclude": ["bin", "app/rag_corpus"]` - the app still publishes; these
  files or folders (relative to the app, `/` or `\`) are left out. Use it for
  binaries, ACME data, and third-party material you have no right to redistribute.

If an app slips out anyway: delete its store folder **and** its `index.json`
entry, commit, and force-push the store. A plain removal commit leaves the code
in the history, where it is still fetchable.

**A package page is required only when the app has one.** `Import-FeatureAppPackage`
accepts a page-less package - tools and routes with no UI (`"pane": false`), or a
Python app whose own process serves its page through `/api/py/<name>/` even with
`"pane": true` - as long as the manifest declares `runtime`, `toolsFunction`,
`routes`, `startFunction` or `avatars`. A package with neither a page nor any of
those is still refused, and so is `"pane": true` with nothing to serve the page.
Before this, every page-less app in the store (notes, rss, browser, contacts, rag,
... and the Python apps tank and pensive) failed to install with "the package has
no &lt;name&gt;.html page".

**Publishing hashes the package, and install checks it.** Every entry written by
`Publish-StoreApp` carries `sha256` and `hashAlgo: content-lf-sha256/1`; an install
recomputes the digest of the store folder and refuses a mismatch even with
`force`. Editing a published folder by hand therefore breaks installs until you
re-publish it or run `pwsh -File .\store-hash.ps1 -WhatIf` and then for
real. The hash is over content with `LF` folded, so a checkout does not change it.

**Say what your app needs.** A manifest may carry
`"permissions": ["network.outbound", "filesystem.read"]` and the store shows it
beside the capabilities it measures from your files (`page.sameorigin`,
`server.code`, `python.code`, `assets.write`, `http.routes`, `server.boot`,
`personalities`).
Nothing enforces the list yet - it is a disclosure, and an install dialog lists
both - so do not use it to claim safety you have not built. `docs\PAS_SECURITY.md`
is the statement of what the platform enforces.

## A pack of personalities

An app can ship a cast of agent voices without adding a tool or a route:

```
modules\my-pack\
  module.json
  my-pack.html
  my-pack.psm1
  personality-packs\<id>.json
  avatars\*.svg
```

- The core loader (`Get-PersonalityPacks`) scans `data\personality-packs` **and**
  every `modules\<app>\personality-packs`, so the JSON in the app folder is the
  product. Nothing is copied, and removing the app removes the source.
- `"syncFunction": "Sync-MyPack"` runs at boot, after a store install and after a
  settings save. That function is what gives an install that already has a stored
  `agent.personalities` list the new names. It should be:

  ```powershell
  function Sync-MyPack {
      param($S)
      try { [void](Reset-PersonalityPackCache) } catch { }
      $changed = $false
      try { $changed = [bool](Update-PersonalityPacks $S) } catch { }
      if ($changed) { try { [void](Save-MonitorSettings $S) } catch { } }
      return $changed
  }
  ```

  Those three commands are exported by `poweragent.psm1`; a nested feature
  module cannot see unexported core helpers, which is why they must stay in the
  export list.

  A sync function can also keep a **routine** in step, which is how `modules\agentmail`
  owns `email-replies`: it writes the entry with `"from": "agentmail"` and updates
  `every_minutes` from its own setting, so the interval changes without a restart and
  switching the app off disables the routine. Write it idempotently — it runs on every
  settings save — and read/write `schedules.json` with plain file I/O, since the
  routine machinery lives in the host script, not in an exported helper.

  One thing an app **cannot** add: a `precheck` name. The router knows exactly
  `wa-candidates`, `wa-admin` and `email-candidates` (`core\80-router.ps1`); a new one
  is a core change, and until it exists the routine simply runs. That is the honest
  trade: a precheck is a small edit in core, not something a package can ship.
- `avatars\` is copied into `assets\avatars\` by `Import-FeatureAppPackage`, the
  same rule the avatar packs use. `"avatars": true` also lets a page-less avatar
  pack install.
- The JSON contract is `{ id, label, version, personalities: [{ name, label,
  prompt }] }`. `name` must match `^[a-z0-9][a-z0-9._-]{0,30}$`; raise `version`
  to re-apply a pack to an existing install (only names still missing are
  added, so a deleted entry stays deleted).
- `modules\harry-potter-pack\` is the working reference: 160 characters, a
  Shakespearean voice, 18 avatars, a gallery page and this exact sync function.
