# MCP Servers

The agent's MCP servers are child processes declared in `mcp.json`. This app is the
part that was missing: it says **what is configured, what is actually running, and
why anything is not** - then refuses to save a server this host can never run.

It does not spawn anything. `mcp-client.psm1` already starts the servers, merges
their tools and reports a per-server error; this module wraps that with validation
and a history, and never a second implementation.

## The failure this replaces

A config copied from another machine keeps its commands. On this host those are
`C:\Users\...\perplexity-mcp.exe` and friends: the process cannot start, the server
contributes no tools, and every screen showed the same "not connected" as a server
that was simply switched off. That is why `mcp_audit` exists.

## What a save is checked for

| Problem | Severity | Why it blocks |
|---|---|---|
| `windows-command` | error | a `C:\...` path, `.exe/.cmd/.bat/.ps1`, or `cmd`/`powershell` on a Linux host |
| `missing-command` | error | a path that does not exist, or a bare name that is not on `PATH` |
| `windows-file-ref` | error | an env value like `{file:C:/...}` this host cannot open |
| `unreadable-file-ref` | **error when the entry is enabled**, warning when disabled | the client drops an unreadable `{file:...}` at spawn, so an enabled server would start without its credential and answer 401; a disabled one may be waiting for the key |
| `no-command` | error | the entry has no command at all |

Relative paths are resolved against the app root, because that is the directory the
server is spawned from - not whatever directory the validator happened to be in.

## Repair

`mcp_repair` disables (or, with `remove: true`, deletes) every **enabled** server that
cannot run, and records the reason beside it in `jobs\mcp-state.json`. It never
substitutes a "close enough" command: a guess that starts is more dangerous than a
server that says it cannot.

Nothing is repaired automatically at boot. Disabling a server is a decision, and the
tool's policy is `ask`.

## Presets

`presets.json` in this folder lists the servers the image bakes, with the exact
command, arguments and environment. The pane shows each one with a **baked / not
baked** mark and an **apply** button; applying posts the preset to `/save`, so a
preset goes through the same validation as a hand-typed entry. Nothing here writes
`mcp.json` by itself, and a preset whose command is missing from the image is
refused like any other entry.

| preset | package | why that version |
|---|---|---|
| `context7` | `@upstash/context7-mcp@4.9.8` | needs node >= 20.18.1; no key required |
| `firecrawl` | `firecrawl-mcp@3.43.0` | declares `engines.node >= 22`, which is **why the image carries Node 22** at `/opt/node22` - the app's own runtime is 18 for StarLanes |
| `playwright` | `@playwright/mcp@0.0.86` | its `playwright-core` is `1.66.0-alpha-2026-11-18` and `/ms-playwright` is the 1.60 tree (`chromium-1255`); `PLAYWRIGHT_BROWSERS_PATH` only relocates the registry, so the entry passes `--executable-path /ms-playwright/chromium-1255/chrome-linux64/chrome` to bypass the revision lookup |
| `github` | `mcp-remote@0.18.1` | `mcp-client.psm1` is stdio only, so the remote endpoint needs a bridge |

**Every command is an absolute interpreter**, `/opt/node22/bin/node <entry>`, and
never a bare package name. A global install's bin is `#!/usr/bin/env node`, and
`node` on this image's `PATH` is 18 (StarLanes pins that ABI) - invoking
`context7-mcp` by name would run under the wrong runtime and either fail its engine
check or break later. It also means `missing-command` checks the file that is
actually executed.

The two key-bearing presets (`firecrawl`, `github`) point at a `{file:...}` in
`/data`. An **enabled** entry whose file is absent is **refused**: the client drops
an unreadable value at spawn, so the server would start without its credential and
answer 401 - the silent failure this app exists to remove, one layer lower. A
**disabled** entry is the different, legitimate state ("installed, waiting for a
key"): that is a warning, and saving it is allowed so the entry can exist before the
key does. The pane shows the warning either way.

The GitHub preset relies on a verified detail of `mcp-remote@0.18.1`: header values
are environment-substituted **after** all headers are collected, so
`--header "Authorization: Bearer ${GITHUB_PERSONAL_ACCESS_TOKEN}"` takes its value
from the `env` block, which the client fills from `{file:/data/github-token}`. The
token never appears in an argument. `--no-oauth` stops it starting an interactive
sign-in in a container with no browser.

**Write these manifests without a byte-order mark.** `modules-sync.py` decides
whether to upgrade a volume module by comparing `module.json` versions, and it used
to read the file as plain `utf-8`; a BOM made `json.load` fail on line 1, the
version came back empty, and every later build compared as *older* - so a fix
shipped in an image never reached `/data/modules`, with no error anywhere. The
sync reads `utf-8-sig` now, but a manifest saved by a Windows editor can still
carry one, and the next consumer of that file may not be so forgiving. Save with
PowerShell 7's `Set-Content -Encoding utf8NoBOM` or `[IO.File]::WriteAllText`; on
Windows PowerShell 5.1, `-Encoding utf8` writes the BOM.

## The pane

`/api/modules/mcp/state` is the same audit as JSON: one row per server with a
status dot, the command, the tool count, when it was last tried, and the reason
under the name. From there you can enable, disable, restart, or add a server -
"check" runs the validation without writing.

## Tools

| Tool | Policy | What it does |
|---|---|---|
| `mcp_audit` | allow | the report: configured, connected, tools, and why not |
| `mcp_apply` | **ask** | add or replace one server, validated first (not `mcp_save` - that is the app's own unvalidated writer, and it wins by name order) |
| `mcp_repair` | **ask** | disable/remove what cannot run, keeping the reason |
| `mcp_restart` | **ask** | reconnect everything and say what came up |

## Tests

`test-mcp.ps1` runs against a scratch app root with a v1-style `mcp.json` and the
host pretending to be Linux (so the Windows refusals can be exercised on Windows).
It finds its own app root from `$PSScriptRoot` and uses the platform's temp
directory, so it runs from any checkout and inside the container:

```powershell
pwsh -File .\modules\mcp\test-mcp.ps1
```

```bash
docker run --rm -v <app>/modules/mcp:/app/modules/mcp:ro \
  --entrypoint pwsh debbiev2:local -File /app/modules/mcp/test-mcp.ps1
```

47 checks: the audit, both refusal shapes, a save that keeps the other entries, a
repair that disables rather than deletes, the tool policies, the manifest's tool
list, the presets, and the route table. No server is spawned and the real
`mcp.json` is never touched.

Verified on Windows PowerShell 5.1, PowerShell 7, and `pwsh` inside the Debian
image - the same script, no edits.
