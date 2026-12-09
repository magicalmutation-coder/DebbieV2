# Tool routing: how the agent chooses from 260 tools

The registry is large (260 tools in 19 families), but the prompt should not be.
This file explains the layers, what changed, and what was measured.

## The layers

```
scope        the chat's declared purpose (mail, code, web, auto, ...)
families     the 19 groups a tool belongs to (agent, files, home, system, ...)
router       picks at most 2 families from the objective, per turn
focused      minimal + the tools whose name/description match the objective
discovery    tools_search (find by words) + tools_run (call by name)
```

`tools_search` and `tools_run` are always in the offered set. That is the
"let the tool find the tool" contract: a wrong family guess costs one search
call, never a capability.

## What changed

**A. A request the router cannot place no longer gets the full registry.**
Before, `auto` with no matching family fell back to every schema. On a 64k model
that was ~39k tokens for "what is the meaning of life?". Now it falls back to
`minimal` (13 tools, including the discovery pair) plus up to six tools whose
name or description matches the objective. The full set is opt-in:

```sh
DEBBIE_TOOL_FULL_ON_NO_MATCH=1   # restore the old behaviour, for comparison
```

**B. The router understands more than its keyword table.**
`Select-ToolGroups` now:

- stems words (`emails`/`emailing` → `email`, `meetings` → `meeting`);
- expands domain synonyms (email/mail, weather/forecast, buy/shop/socks → web);
- boosts intent phrases (`where to buy`, `near me`, `weather`) toward the family
  that should handle them;
- keeps the curated family keywords as the decision. The per-tool
  name/description match is used for the *focused tool list*, not to vote on the
  family: a generic word like "status" appears in `starlanes_status` as well as
  `git_status` and used to pull `games` into every git question.

**C. An optional model router.**
A small model can read the compact catalogue (one line per family, a few hundred
tokens) and name the family. It is **off by default** because it adds a model
call to every turn:

```sh
DEBBIE_TOOL_ROUTER_MODEL=defiant-tools:64k   # or qwen3:4b, qwen2.5:7b, ...
```

It uses the same engine as the chat (`PA_OLLAMA_HOST`), asks for JSON, validates
the answer against the known families, and returns `$null` on any failure so the
deterministic router runs. Measured on the RTX 5070 Ti with `defiant-tools:64k`:
0.5 s per request; it picked `web` (not `web,money`) for "where to buy socks",
and `mail`/`home`/`git` correctly. The deterministic router stays the default.

## Measured (this PC, host GPU, 64k window)

| request | old | new |
|---|---|---|
| "What is the meaning of life?" | 39,140 in · 289 out · 39 s (full set) | **6,788 in · 275 out · 10 s** |
| "Find me an email from amazon.co.uk" | mail family | 6,933 in · mail family |
| "What's the weather going to be this week?" | home family | 7,394 in · home family |
| "Find me where to buy socks near me" | money family (wrong family) | 7,979 in · **web** (model router: web only) |

The general question is the case A fixes: **5.8× fewer input tokens**. The
others already routed to a family; B/C make the family choice better (the
shopping request now reaches `web_search`).

## Tests

```sh
# host, no container needed
pwsh -NoProfile -File app/tools/test-tool-routing.ps1
# or inside the running container
docker exec debbiev2 pwsh -NoProfile -File /app/tools/test-tool-routing.ps1
```

The suite covers the group map, the catalogue, the router cases (including the
three real requests above), scopes and scope filtering. It exits 1 on failure,
so it can gate a change.

`app/tools/audit-tool-scopes.ps1` prints the live registry by family and calls
out anything in `other` - the one list that needs a human when a new app lands.

## Notes

- A wrong family is cheap: `tools_search` finds any tool by words, `tools_run`
  calls it. The dispatch policy is still enforced, so discovery cannot bypass
  `ask`/`deny`.
- The model router is a latency trade, not a token one: on CPU it can cost
  seconds per turn. Leave it unset there.
- The full-registry fallback is deliberately still reachable with
  `DEBBIE_TOOL_FULL_ON_NO_MATCH=1`. It is useful when comparing a cloud model
  that has a very large window, not as a default.

## MCP servers are a family too

MCP tools are named `mcp__<server>__<tool>` and belong to the `mcp` group, but
they are discovered at run time, so they had **no entry in the static family
table**. The catalogue is built from that table, so the router could not see the
family, could not select it, and the scope stayed on whatever else matched. The
symptom was confusing: `/api/agent/mcp` said `connected, 46 tools`, the model
found the tool with `tools_search`, and `tools_run` then refused it with
*"outside this chat's tool scope"*.

`Get-ToolRouterCatalog` now appends any group present in the tools but absent
from the table, with its **server names as keywords** — so "use github" or a
context7 mention selects the family, and nothing is hard-coded per image.

Two related gates had to agree:

- `Invoke-ToolsRun` only ran `allow` tools and refused `ask` outright. In an
  auto-approve run the dispatcher already auto-approves `ask` and audits it, so
  the wrapper was a second, stricter gate. It now defers to that for `ask` when
  `$Job.autoApprove` is set, and still refuses in a reviewed run (a discovery
  call has no approval prompt of its own).
- The scope check in `Invoke-AgentTool` is unchanged and still the boundary.

Verified end to end: a job with `autoApprove` called
`mcp__context7__resolve-library-id` (real docs result, `autoCount` 1) and
`mcp__github__get_me` through `tools_run` (returned the login).
