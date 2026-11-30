# The papy app contract (v1)

An app is a folder:

```
apps/<name>/
  module.json     manifest, in the dashboard's existing shape
  app.py          builds one App and calls app.serve()
  index.html      optional page (served at /)
```

It may also have `requirements.txt` (only if it needs something beyond the
stdlib) and any data of its own outside `<PAPY_DATA>`.

The point of the contract is that **the host never needs to know what the app
does**. It asks three questions and mounts one path.

## What the host does

Given `apps/rss/` installed at `modules\rss\`:

| Host | App |
|---|---|
| reads `module.json` for name, label, version, `runtime`, `entry`, `health`, `tools` | - |
| starts `python app.py` with `PAPY_DATA` and `PAPY_ROOT` in the environment, on a free port | listens on `127.0.0.1:<port>` |
| probes `GET <health>` to decide "up" | answers `200` with `{ok:true,...}` |
| proxies `/api/modules/rss/<rest>` to `/<rest>` (query string included) | serves `/<rest>` |
| proxies `/api/py/rss/<rest>` to `/<rest>` (the existing python-app prefix) | same |
| collects `GET /tools` as the agent's tool list | answers `{ok:true, tools:[...]}` |
| runs a tool with `POST /tool` | answers `{ok:true, result}` or `{ok:false, error}` |
| proxies `/api/py/rss/` to `/` for the page | serves `index.html` or a JSON summary |

`routes: false` and no `toolsFunction` in the manifest: a python app has no
PowerShell module, and saying otherwise makes the host try to import one.

If the app is installed under a **different folder name** - a compare copy, `rss-py`
beside `rss` - add `"appName": "<the name the app reports in /api/health>"`, because the
host checks that a health answer is really this app and would otherwise call the copy a
port squatter.

## Endpoints every app answers

All JSON, `Cache-Control: no-store`.

### `GET /api/health`

```json
{"ok": true, "app": "rss", "version": "2.0"}
```

Any 2xx-4xx means "up" to the host's probe; a connection refusal means "down".

### `GET /tools`

The same descriptor shape a PowerShell `toolsFunction` returns:

```json
{"ok": true, "tools": [
  {"name": "rss_latest", "policy": "allow",
   "description": "The newest items across the feeds: feed, title and date.",
   "parameters": {"type": "object",
                  "properties": {"limit": {"type": "integer", "description": "1-50"}},
                  "required": []}}
]}
```

- `name` must be unique across the whole dashboard. Prefix with the app name.
- `policy` is `allow`, `ask` or `deny`. `ask` goes through the approval gate, so a
  send or a write must be `ask`; a read may be `allow`.
- `description` is what the model reads. It must say *when* to use the tool, not
  just what it does.
- `parameters` is JSON Schema, exactly as it would be in a PowerShell tool.

The host may cache this answer (five minutes is the intended interval) and must
keep the last good list if the app is briefly down, so a stopped app does not
silently remove its tools from the agent.

### `POST /tool`

```json
{"name": "rss_latest", "args": {"limit": 5}}
```

```json
{"ok": true, "result": "Latest from 2 feeds\nBBC - ..."}
```

A failure is `{"ok": false, "error": "..."}` - a sentence the model can act on,
not a stack trace. `result` is a string: it goes into the model's context whole.

## Rules an app must follow

1. **`allow` only for reads.** Anything that sends, spends, writes or deletes is
   `ask`. The operator sees the arguments in the approval bar and in
   `jobs\audit.log`.
2. **Data goes in `PAPY_DATA`.** Under the dashboard that is the `jobs` folder, so
   an app's files sit next to the ones it had before the port. Never write into
   `<PAPY_ROOT>` or the app's own folder - an update replaces it.
3. **No network listeners the user did not ask for.** The host picks the port and
   passes nothing else; a tool call is the only thing that starts the app.
4. **Uninstall removes what it created.** Everything the app wrote is either in
   `PAPY_DATA` (named `<app>...`) or listed in the manifest.
5. **No secrets in JSON.** If an app needs a password, it arrives as a tool
   argument (which the approval bar shows) or from the dashboard's settings; it is
   never written to the app's data.
6. **The app must survive its own restart.** No in-memory cache that matters: a
   restart mid-afternoon is normal (the watcher, an update, a laptop lid).

## Why HTTP and not stdio JSON-RPC

The dashboard already speaks HTTP to Python apps (`/api/py/<app>/*`) and already
speaks JSON-RPC to MCP servers. For an app with a page, HTTP is the smaller number
of moving parts: one process, one port, one thing to debug, and the same call a
browser makes. A tool with no page and no state is better as an MCP server; an app
with a card or a pane belongs here.

## Porting checklist

- [ ] `module.json`: `runtime: "python"`, `entry: "app.py"`, `health: "/api/health"`,
      `tools: true`, `routes: false`, no `toolsFunction`; keep `help` and `pane`.
- [ ] Same file names under `PAPY_DATA` as the PowerShell module used, and the same
      JSON shapes - so the UI and the agent see no change.
- [ ] Same route paths under `/api/modules/<app>/...` as before.
- [ ] Same tool names, descriptions and parameter schemas.
- [ ] Prove it: `/tools` lists them, `/tool` runs them, the page loads, and a real
      agent run calls one.
- [ ] Delete the old `.psm1` in the same change, or the two implementations will
      disagree.
