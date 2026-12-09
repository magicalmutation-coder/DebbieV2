# MCP servers in this image

The agent can use MCP servers, but the client in `app/mcp-client.psm1` is a
**stdio** client: it starts a child process and speaks JSON-RPC over its pipes.
There is no HTTP/SSE transport. Anything that lives behind a URL needs a local
stdio bridge, and the `mcp` module refuses a URL in `command` with
`remote-endpoint` rather than letting it look like a missing binary.

## Runtime: /opt/node22, not the app's Node

| runtime | where | why |
|---|---|---|
| Node 18 | `/usr/bin/node` (PATH) | the app and its PowerShell host |
| Node 20 | `/usr/local/node20/bin/node` | StarLanes' `better-sqlite3` binding (ABI 115) |
| **Node 22** | **`/opt/node22/bin`** | **every MCP server** |

`firecrawl-mcp` 3.42 declares `engines.node >=22.0.0`; `@upstash/context7-mcp`
and `mcp-remote` need `>=20.18.1`. One Node 22 satisfies all of them, and every
MCP entry puts `/opt/node22/bin` **first on `PATH`** so `node`, `npx` and the
global bins all resolve to it. The app's own PATH is unchanged, because a
different Node would break the games.

The packages are installed at **build time**, not fetched by `npx` at boot: no
network at startup, no version drift, and the entry path never changes.

## What is baked

| server | command | notes |
|---|---|---|
| context7 | `/opt/node22/bin/context7-mcp --transport stdio` | 4.9.8, works without a key; `CONTEXT7_API_KEY` raises limits |
| firecrawl | `/opt/node22/bin/firecrawl-mcp` | 3.42.0, needs `FIRECRAWL_API_KEY` |
| playwright | `/opt/node22/bin/playwright-mcp --browser chromium --executable-path /ms-playwright/chromium-1255/chrome-linux64/chrome --headless --no-sandbox --isolated` | 0.0.86; see the revision trap below |
| github | `/opt/node22/bin/mcp-remote https://api.githubcopilot.com/mcp/ --transport http-only --header "Authorization: Bearer ${GITHUB_MCP_PAT}" --no-oauth` | 0.18.1, a stdio to streamable-HTTP bridge |

**Deliberately not baked:** `perplexity` — it is a Windows `.exe` plus a Windows
token file and cannot come across. If search matters, firecrawl is the
substitute. `sequential-thinking` is not baked yet; its npm package needs to be
pinned before it can be an entry that is not a guess.

## The Playwright revision trap

The base image is `mcr.microsoft.com/playwright/python:v1.60.0-noble`, with
browsers under `/ms-playwright` (`chromium-1255`). `@playwright/mcp@0.0.86` pins
`playwright-core@1.66.0-alpha-2026-11-18`, and `PLAYWRIGHT_BROWSERS_PATH` only
**relocates** the registry — the core still looks for the revision *it* expects
(`chromium-<rev>`), so the 1.60 tree does not satisfy it. `--executable-path`
bypasses that lookup, which is why the entry names the binary and not the
directory. `--headless` is mandatory (the tool is headed by default) and
`--no-sandbox` is mandatory in a container.

If the browser directory is ever rebuilt to a different revision, **look it up**
(`ls /ms-playwright`) rather than copying a number from a document, including
this one.

## Tokens

Tokens live in files inside the volume, and the entry names the file:

```
/data/github-token     GITHUB_MCP_PAT      (a PAT; the GitHub MCP needs one)
/data/firecrawl-key    FIRECRAWL_API_KEY   (fc-...)
```

`mcp-client.psm1` expands `{file:...}` in an `env` value at spawn and **drops it**
when the file is unreadable, so the token never appears in `/data/mcp.json`. The
`mcp` module reports an unreadable ref as a **warning** (the server starts but
looks unauthenticated) rather than an error.

For GitHub the token is passed as `Authorization: Bearer ${GITHUB_MCP_PAT}` and
expanded **inside `mcp-remote`**, so the literal string in argv is the variable
name, not the secret. `--no-oauth` is required: without it a 401 starts an OAuth
flow that tries to open a browser, and there is none.

**The file is readable by anything running in the container**, including shell
tools the agent can call. That is the same trust boundary as `/data/secrets.key`;
if it is not acceptable, give the token the narrowest scopes that still let it
read what the agent needs, and rotate it if the volume is ever copied elsewhere.

## Adding a server

Add it through the `mcp` module (`mcp_save`, or the pane) so the entry is checked
before it is written. The module refuses a Windows command, a command that is not
on `PATH`, and a URL in `command`; it warns about a `{file:...}` that does not
exist yet. `mcp_audit` / `GET /api/modules/mcp/state` show, per server, whether it
is connected and how many tools it contributes — a count of 0 with no error is
still a failure, so check the pane rather than the JSON alone.
