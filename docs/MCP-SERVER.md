# DebbieV2 MCP server — staging

Minimal MCP **server** for DebbieV2 (the mirror of `app/mcp-client.psm1`):
JSON-RPC 2.0, MCP protocol `2024-11-05`, tools only. Staged for review —
not pushed, not deployed.

## Files

| Staging path | Push to repo as | What it is |
|---|---|---|
| `app/mcp-server.psm1` | `app/mcp-server.psm1` | Protocol core + exposure filter + HTTP payload handler + agent wiring |
| `app/mcp-server.ps1` | `app/mcp-server.ps1` | Stdio entrypoint (standalone agent state, `-MockTools` test mode) |
| `tests/test_mcp_server.py` | `tests/test_mcp_server.py` | Protocol tests; real server under pwsh, mock otherwise |
| this file | — | Integration steps + README section text (below) |

Plus two small edits in existing files (snippets below):
`app/agent/00-header.ps1` (import) and `app/core/80-router.ps1` (HTTP route).
Also add the new functions to `docs/FUNCTION_INDEX.md` per repo convention.

## Design decisions

- **Methods:** `initialize`, `notifications/initialized` (and any
  notification → silence), `ping`, `tools/list`, `tools/call`. Unknown
  method → `-32601`, unexposed/unknown tool → `-32602`, parse error →
  `-32700`. Batch arrays supported. No resources/prompts/sampling.
- **Framing:** newline-delimited JSON on stdio, exactly what
  `mcp-client.psm1` speaks (`Write-McpLine` / `ReadLineAsync`), so Debbie
  can be her own client in a test. stdout carries protocol only; logs go
  to stderr.
- **Exposure (the security boundary):** a tool is listed/callable only if
  its *declared* policy is `allow` **and** its *effective* policy
  (`Get-EffectiveToolPolicy`, i.e. the Settings > Tools override in
  `data/tool-policy.json`) is `allow`, it is not on the built-in deny list,
  and it passes the optional env allow/deny lists. An override can remove
  a tool from MCP, never add one — setting `shell=allow` for the local
  agent must not offer shell to MCP clients. `ask` tools are never exposed
  in v1: there is no approval channel over MCP, and dispatching one would
  hang on the dashboard approval bar or silently auto-approve.
- **Built-in deny list** (allow-policy tools that reach further than they
  look): `tools_run`, `tools_search` (unaudited-by-name second dispatch),
  `ask_agent`/`ask_helper`/`ask_copilot`/`ask_coder`/`second_opinion`
  (delegation), `spawn_*`, `routine_save`/`skill_save` (persistence),
  `mcp_save`/`mcp_remove`/`mcp_list`, `app_create`/`app_remove`/
  `app_import`/`app_scaffold`, and prefixes `mcp__` (proxying other MCP
  servers back out) and `cred_`.
- **Dispatch:** through `Invoke-AgentTool` (`app/agent/60-dispatch.ps1`),
  not directly to `Invoke-PluginTool`, so policy gate, audit log, scope
  and unattended guards apply unchanged; plugin/feature tools reach
  `Invoke-PluginTool` via the dispatcher's default branch. Exposure is
  re-checked at call time against a fresh registry. The synthetic job has
  `schedule='mcp-server'` and `autoApprove=$false`, so approval requests
  refuse immediately as unattended instead of waiting 5 minutes.
- **Two transports, different reach:**
  - *Stdio* (`mcp-server.ps1`): local-only, no token (whoever can spawn it
    already has the machine). Builds its own agent state: built-in +
    `plugins\` tools only. Feature-module (store app) tools are absent on
    purpose — `Import-EnabledFeatures` also starts watchers/routines and a
    second copy beside the dashboard would double-fire.
  - *HTTP* (`Invoke-McpHttpPayload` mounted in the dashboard process):
    runs against the live `$S.Agent`, so feature tools (Curiosity,
    AgentLink, …) are included. Requires `PA_MCP_TOKEN`; fail-closed
    (503) when unset, 401 on a wrong bearer token, constant-time compare.
    This is the transport for a remote client such as Melody.
- **HTTP honesty note:** this is stateless JSON-RPC over HTTP POST, not
  the 2024-11-05 HTTP+SSE transport and not 2025-03-26 streamable HTTP
  (no session id, no GET stream). Request/response clients and plain
  `curl`/Python callers work; a strict streamable-HTTP client may not.
  Upgrading is a later step if a client demands it.
- **Result cap:** tool text truncated at `PA_MCP_MAX_RESULT_CHARS`
  (default 60000). Refusal-shaped text (`refused:…`, `unknown tool:…`,
  `tool error:…`) is returned with `isError=true`.

### Environment variables

| Variable | Effect |
|---|---|
| `PA_MCP_TOKEN` | Bearer token required by the HTTP variant. Unset = HTTP disabled (503). |
| `PA_MCP_TOOLS` | Comma list; if set, **only** these tools are exposed (still must be declared+effective `allow`). |
| `PA_MCP_DENY_TOOLS` | Comma list of extra tools to hide. |
| `PA_MCP_MAX_RESULT_CHARS` | Result truncation cap (min 1000). |

## Integration steps (parent)

1. Push `app/mcp-server.psm1`, `app/mcp-server.ps1`,
   `tests/test_mcp_server.py`.
2. In `app/agent/00-header.ps1`, beside the existing mcp-client import, add:

   ```powershell
   $script:McpServerModulePath = Join-Path $script:AppRoot 'mcp-server.psm1'
   if (Test-Path -LiteralPath $script:McpServerModulePath) {
       Import-Module $script:McpServerModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
   }
   ```

   (Same pattern that makes `Get-McpStatus` visible to the router.)
3. In `app/core/80-router.ps1`, at the top of `Invoke-AgentApi`, add the
   route. **Verify first** whether dashboard auth already gates this path:
   the MCP token check below is independent and fail-closed, so `/mcp`
   should be exempt from dashboard login auth (a remote MCP client has no
   dashboard session) and rely on `PA_MCP_TOKEN` alone — or keep both if
   the client can send both. Decide explicitly; do not leave it accidental.

   ```powershell
   if ($path -eq '/mcp' -and $method -eq 'POST') {
       $reader = [System.IO.StreamReader]::new($Ctx.Request.InputStream, [System.Text.Encoding]::UTF8)
       try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
       $handlers = New-McpAgentHandlers $S.Agent
       $r = Invoke-McpHttpPayload -Text $raw `
           -AuthorizationHeader ([string]$Ctx.Request.Headers['Authorization']) `
           -ListTools $handlers.ListTools -CallTool $handlers.CallTool
       $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$r.body)
       $Ctx.Response.StatusCode = [int]$r.status
       $Ctx.Response.ContentType = 'application/json'
       $Ctx.Response.ContentLength64 = $bytes.Length
       $Ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
       $Ctx.Response.OutputStream.Close()
       return $true
   }
   ```

   Handlers are rebuilt per request on purpose: cheap scriptblocks, and
   the tool registry/policy are re-read per call so Tools-page changes
   apply without a restart.
4. Set `PA_MCP_TOKEN` in the container environment (compose file on each
   NAS; generate a long random value, store it in the Secure Vault, never
   commit it). Optionally set `PA_MCP_TOOLS` to a narrow list for the
   first deployment.
5. Restart the container, then verify from the tailnet:

   ```bash
   curl -s http://<nas-tailnet-ip>:7795/mcp \
     -H "Authorization: Bearer $PA_MCP_TOKEN" -H 'Content-Type: application/json' \
     -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"curl","version":"0"}}}'
   # then tools/list, then tools/call {"name":"time","arguments":{}}
   # and confirm: no token -> 401, PA_MCP_TOKEN unset -> 503,
   # tools/call shell -> -32602, shell absent from tools/list.
   ```

6. Run the protocol tests where pwsh exists (NAS container or Windows):
   `python3 tests/test_mcp_server.py --require-pwsh`.

## How Melody connects

- **Remote (Debbie/Zai on the NAS):** HTTP POST to
  `http://<tailnet-ip>:7795/mcp` with `Authorization: Bearer <token>`
  (token from Secure Vault). Send `initialize`, then
  `notifications/initialized`, then `tools/list` / `tools/call`.
  Feature-module tools are included because this runs in the dashboard
  process. Keep it tailnet-only; do not port-forward 7795 for this.
- **Local stdio client** (opencode / Claude Desktop / another DebbieV2's
  `mcp.json` on the same machine):

  ```json
  { "servers": [ { "name": "debbiev2", "command": "pwsh",
      "args": ["-NoProfile", "-File", "/app/mcp-server.ps1"],
      "enabled": true } ] }
  ```

  Tools then appear to that agent as `mcp__debbiev2__<tool>` with policy
  `ask`, per `Get-McpToolDefinitions`. Built-in + plugin tools only (see
  above). Note the recursion guard: this server never re-exposes `mcp__*`
  tools, so two Debbies pointing at each other cannot loop through MCP.

## README section text (paste into app/README.md)

> ## MCP server
>
> DebbieV2 can also *be* an MCP server (protocol 2024-11-05, tools only),
> the mirror of the MCP client. Only tools whose declared and effective
> policy is `allow` are exposed — `ask`/`deny` tools, delegation and
> meta tools (`tools_run`, `ask_agent`, …) and other servers' `mcp__*`
> tools are never offered, and calls go through the normal dispatcher, so
> the policy gate and audit log still apply.
>
> Local clients spawn it over stdio: `pwsh -NoProfile -File
> .\mcp-server.ps1` (built-in and plugin tools). For a remote client, set
> `PA_MCP_TOKEN` and POST JSON-RPC to `/mcp` on the dashboard port with
> `Authorization: Bearer <token>`; this runs against the live agent, so
> feature-module tools are included, and the endpoint is disabled (503)
> while the token is unset. `PA_MCP_TOOLS=a,b,c` narrows exposure to an
> allowlist; `PA_MCP_DENY_TOOLS` hides extra tools. Keep `/mcp` on a
> trusted network (tailnet/LAN) — the token is the only credential.

## Known limitations / left to do

- Not yet run under pwsh (staging VM has none): syntax and behaviour need
  the `--require-pwsh` test run on the NAS/Windows before deploy.
- No streamable-HTTP/SSE transport, sessions, or `listChanged`.
- `ask` tools unreachable over MCP (by design, v1). If wanted later, route
  them through the dashboard approval bar with a real job instead of the
  synthetic unattended one.
- Tool handlers run in the router runspace for HTTP calls; a handler that
  is not safe beside a running job would need serialisation. The audit log
  records every call either way.
- Standalone stdio state has no dashboard settings (`$A.Settings` is
  null), so config-dependent tools report "not configured" there even
  when the dashboard instance is configured.
