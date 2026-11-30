# Porting an app to Python, without breaking the one that works

The rule this document exists to enforce:

> **Add beside. Compare. Then swap. Then delete.**
> Four steps, three commits. Never "translate it and delete the old one", which is
> what broke the Reading card on the first attempt.

An app is a folder: `module.json` + `app.py` (+ `index.html` if it has a page). The
dashboard mounts it as a module, proxies `/api/modules/<name>/*` to it, and takes its
tools from `GET /tools`. The full contract is `docs/CONTRACT.md`.

## 0. Decide it is worth porting

Port for a reason - one of these, named out loud:

- the app is thin logic over HTTP/JSON/XML and Python does it with the stdlib;
- the app needs maths, parsing or a library PowerShell does badly;
- the app is a page and its PowerShell half is only plumbing.

Do **not** port: the host (auth, DPAPI, sandbox, the agent loop), anything that is
mostly Windows API calls (`terminal`, `vulnscan`'s nmap, `netstack`), or an app another
session owns. Those are not translations, they are redesigns.

## 1. Write it in `papy`

```
papy/apps/<name>/
  papyapp.py      copy it - an app folder is the package
  app.py          the logic, with @app.route and @app.tool
  module.json     name, label, version, runtime: python, entry, health, tools: true
  index.html      optional
```

Keep the **same route paths**, the **same JSON shapes**, the **same tool names** and
the **same data file names**. That is what makes the swap invisible.

Run it on its own and prove it there first:

```bash
python tools/devrun.py apps/<name> --port 18000
curl http://127.0.0.1:18000/api/health
curl http://127.0.0.1:18000/tools
```

Data: `PAPY_DATA` points at the dashboard's `jobs` folder when mounted, so a file the
PowerShell module wrote as `jobs\rss-cache.json` stays exactly that. Prefix anything
new with the app name (`invest-lab-prices.json`) so two apps cannot collide.

## 2. Compare, through the dashboard, before touching the old one

Install the new app under a **second name** (`modules\<name>-py`, `"pane": false`,
`"tools": false` so it does not add duplicate tools), restart the dashboard, then hit
the same request on both and diff the JSON:

```
/api/modules/rss/latest?limit=5      <- the PowerShell one
/api/modules/rss-py/latest?limit=5   <- the Python one
```

Same status, same keys, same order, same item count. Anything that differs is either
a bug or a deliberate difference - decide which, in writing, before going on.

## 2b. The runtime is injected, not copied

`papyapp.py` lives once, at the repo root. `tools\install.py` copies it into the
installed module, and `--check` compares that copy too. Do not keep a copy in an app
folder: four copies of a runtime drift, and one of them will be the one that runs.

## 3. Swap

- delete the `.psm1` and the old `module.json` (one commit),
- rename the folder to the real name (or copy it and delete the old folder),
- restart the **app** and then the dashboard (see trap 1),
- one real agent run that calls one of its tools,
- `/api/help` lists the tools once each (the self-test now checks duplicates).

## 4. Delete and record

The old implementation is gone in the swap commit, not after. Two implementations
disagree within a day.

## Ported so far (keep this list current)

Swapped, PowerShell deleted, installed copy committed:

| app | tools | parity evidence |
|---|---|---|
| `rss`, `invest-lab`, `daybook`, `watchtower`, `ops`, `weather` | 15 in total | the 2026-11 session, beside-and-compare as above |
| `calc` | `calc` | 9 expressions identical to `Invoke-CalcTool`, including `1/0`, `round(2.5)`, `2^3^2` and `1; Remove-Item x` |
| `csvjson` | `csv_to_json`, `json_to_csv` | 3 conversions identical to `Invoke-Csv*Tool` - quoted commas, nested values, `column=`, CRLF and QUOTE_ALL |
| `devutils` | `json_query`, `diff_text` | 12 cases identical to `Invoke-JsonQuery`/`Invoke-DiffText` - missing key, negative index, `$`, inline JSON, a real git diff and the "no differences" answer |
| `db` | `sqlite_tables`, `sqlite_query` | tables listing, a SELECT table, `json:true`, `PRAGMA user_version` and both refusals identical; a BLOB renders as `<blob N bytes>` (the CLI's raw bytes are not valid UTF-8) - the one deliberate difference |
| `archive` | `zip_create`, `zip_list`, `zip_extract` | 7 cases identical to `Invoke-Zip*Tool`, including the empty-folder entry, listing with a limit, extracting one entry, the 5001-entry refusal and a zip-slip archive |
| `webcrawl` | `crawl_site`, `extract_links` | a three-page stand-in with a dead link and an external link: same pages, titles, sizes, link counts, broken entry and skip count; `extract_links` matched exactly |
| `notes` | `note_list`, `note_read`, `note_write`, `note_append` | write/read/list/append identical, plus the missing-note message and the `list?q=` / `read` route JSON |

**Deliberately still PowerShell**: `eventlog` and `port_owner` (both are thin wrappers
over `Get-WinEvent` / `Get-NetTCPConnection`), `graph` and `profile` (DPAPI), `terminal`
and `atlas` (a live crawler session), `media` (Pillow is a decision, not a task), and the
games packs, which another session owns. Step 0 of this document is the reason.

## Traps that have actually bitten

1. **Restart the app, not just the dashboard.** A forced `Stop-Process` of
   `poweragent.ps1` does not run the shutdown block, so the child keeps running with
   the old code in memory and its pid file says "up". `Start-PyApp` then sees a healthy
   app and leaves it alone. Kill the python process (or press restart on its Apps
   card), then restart the dashboard if the tool list must be rebuilt.
2. **The port is passed in the environment.** `PAPY_PORT` (with `PAPY_DATA`,
   `PAPY_ROOT`, `PAPY_APP`). An app that ignores it binds 18000 while the host probes
   181xx, and the health check says "started but has not answered" about a process
   that is running perfectly.
3. **No duplicate tool names.** The first `invest-lab` build called its tool
   `invest_risk`, which the trading module owned. `Get-ToolByName` returns whichever
   the list puts first, so ordering decided which implementation ran. Name tools from
   the app's own namespace, and let the self-test's duplicate check stay.
4. **`index.html` is found from `__file__`, not `sys.argv[0]`.** The host starts apps
   through `tools\parun.py`, so `argv[0]` is the runner.
5. **`sys.path` is not the app folder.** `parun.py` runs the entry as `__main__` under
   the vendored Python's `._pth` isolation. Insert `os.path.dirname(__file__)` before
   importing `papyapp` (the templates do).
6. **No BOM, no CRLF surprises.** Write JSON and Python as UTF-8 without BOM;
   `Set-Content -Encoding UTF8` in Windows PowerShell 5.1 adds one.
7. **Say `tools: false` when you mean it.** A compare copy must not register its tools.
8. **Recovering a file from git with `>` corrupts it.** `git show HEAD:modules\weather\weather.html > page.html`
   in PowerShell writes **UTF-16**, so the "recovered" file is double the size and decodes
   as garbage - the page answered 500 with no clue why. Use `cmd /c "git show ... > file"`,
   or `git checkout` the file, and check the byte count against the original.
9. **The self-test is a second instance: isolate its folders, not just its port.**
   `test-agent.ps1` gives the test server `POWERAGENT_JOBS_DIR`, but `jobs\apps` (pid, port,
   log, state) was still the repo's, so a run restarted every live app and rewrote their pid
   files; the *next* run's orphan sweep then claimed those leftovers and took the live apps
   down. `Get-PyAppsDir` and `PAPY_DATA` now derive from the same knob
   (`POWERAGENT_APPS_DIR` overrides), the sweep only kills the pid its own pid file names or
   the owner of its own port, and the test stops its own app copies on the way out. Rule for
   the next file you add: if it is per-instance, it goes under the knob.

## Rollback

```powershell
git checkout -- modules\<name>          # the PowerShell original comes back
# and delete the folder you added
```

Because the app lives in `papy` too, nothing written in Python is lost by rolling the
dashboard back - it just stops being mounted.
