# Tool scope and routing

Two layers decide what the model is offered, and they answer different questions.

| Layer | Question | Decided | Cost |
|---|---|---|---|
| **Scope** | what is this chat *for*? | once, when the chat or process is created | free |
| **Routing** | which family does *this turn* need? | per turn, inside the scope | microseconds, no tokens |

Scope is the layer that changes behaviour; routing is the layer that makes each
turn cheap. A reply chat scoped to `comms` cannot wander into the filesystem at
all, however the conversation drifts. An `auto` chat may use anything, and the
router picks one or two families from the request's words.

## Why routing is not a model call

The obvious reading of "let the model choose a group" is a second chat
completion. That adds a round-trip to **every turn** — the latency this work
exists to remove — and its own tokens. Scoring the objective against the
catalogue costs microseconds and needs none, because the tool descriptions in
`agent/30-tools.ps1` already carry the vocabulary ("Read a UTF-8 text file",
"Containers, images, logs"). If a model-based router is ever wanted, it belongs
behind `DEBBIE_TOOL_ROUTING_ENABLED` as an alternative, not as the default.

## The three pieces

`agent/29-toolgroups.ps1`

- **groups** — a name-prefix table (`fs_` → files, `git_` → git, `docker_` →
  docker…) with an `explicit` list for tools whose name does not carry their
  family (`shell`, `time`, `sysinfo`). Anything unrecognised lands in `other`,
  which is a visible gap rather than a silent loss.
- **scopes** — named sets of groups (`web`, `mail`, `comms`, `code`, `system`,
  `world`, `games`, …). `auto` means "everything, routed".
- **router** — `Select-ToolGroups` scores the objective against each group's
  keywords, with a small synonym map (`email`→mail, `container`→docker,
  `repo`→git), and returns at most `DEBBIE_MAX_TOOL_GROUPS_PER_REQUEST` groups.

`agent/30-tools.ps1` — `Get-AgentToolSchema -Groups` filters the OpenAI tools
array. `tools_search`, `tools_run` and `time` always survive the filter: they are
the escape hatch, so a misroute costs one search call rather than a capability.

`agent/70-model.ps1` — resolves the scope, routes when the scope is `auto`, builds
the array through the cache, and logs one line.

## Defaults by surface

| Surface (`$Job.schedule`) | Scope |
|---|---|
| `admin-chat` (WhatsApp admin) | `comms` |
| `replies` | `comms` |
| `email` | `mail` |
| `mud*` | `world` |
| `trade*`, `121*` | `web` |
| `games*` | `games` |
| anything else | `auto` |

A job may name its own scope (`"toolScope": "web"` in `schedules.json`), which
wins. The older `"tools"` key still names a per-run profile of individual tools
and keeps its exact behaviour.

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `DEBBIE_TOOL_ROUTING_ENABLED` | `true` | route inside `auto` scopes |
| `DEBBIE_MAX_TOOL_GROUPS_PER_REQUEST` | `2` | families per turn |
| `DEBBIE_MAX_TOOL_CALLS_PER_REQUEST` | `5` | steps that may call a tool |
| `DEBBIE_MAX_TOOL_OUTPUT_CHARS` | `8000` | cap on one tool result |
| `DEBBIE_ROUTING_LOG` | unset | a file to append the routing line to |

Output is already capped by `agent.observeMax` (Settings > Agent defaults, 6000
chars, head+tail). `DEBBIE_MAX_TOOL_OUTPUT_CHARS` exists so a container can raise
or lower that without editing settings.

## Adding a group or a tool

- **A new tool** needs nothing: its prefix decides its family, and an unfamiliar
  name shows up in `other` when you run the audit.
- **A new family** is one entry in `$script:ToolGroupSpecs` — id, description,
  keywords, prefixes — and optionally one in `$script:ToolScopes`.
- **A new app's tools** are grouped automatically, because the filter reads tool
  names, not where they came from. `audit-tool-scopes.ps1` prints the families
  each app contributes, which is the list to read before narrowing one.

## The visible tree, and crew grants

The Tools pane (`modules/tools/tools.html`, Config > Tools) renders this as a
tree - family branch, then source app, then tool - from the `tree` field of
`GET /api/tools` (`Get-ToolTreeData` in `agent/29-toolgroups.ps1`, derived
from the tables above plus the crew roster; nothing is stored twice). Each
branch shows its tool count, denied/not-configured totals, the scopes that
contain it, and the crew avatars that handle it. Scope chips filter the tree
to what one scope offers; the flat List view and per-tool policy editing are
unchanged.

A crew member may pin its own slice of the tree in `crew.json`:

| Field | Meaning |
|---|---|
| `toolScope` | a scope id from the table above; blank = inherit/auto routing |
| `toolGroups` | comma-separated family ids (`files,shell,git`); when set, overrides `toolScope` |
| `engine` | provider/engine pin beside the existing `model` pin; blank = inherit the run |

Clicking a face on the tree opens an in-place editor (persona, model/provider,
scope, family-grant tick boxes, enabled) that saves through the same
`POST /api/crew` as Settings > Crew, which now shows the same three fields.
`New-CrewJob` stamps `toolScope`/`toolGroups` on the job and `agent/70-model.ps1`
offers only those families (plus the always tools), with the dispatcher
refusing the rest - so a grant is enforced, not just drawn. Avatar placement
for a member with no pin is inferred from its role/app and labelled as such;
inference never changes what a run may use. An app bot may also declare
`toolScope`/`toolGroups`/`engine` in its manifest `bot` block.

## Verifying

```sh
docker exec debbiev2 pwsh -NoProfile -File /app/tools/test-tool-routing.ps1
docker exec debbiev2 pwsh -NoProfile -File /app/tools/audit-tool-scopes.ps1
```

The test is self-contained (a fake tool list), so it checks the group map, the
catalogue, the router's choices for known phrasings, the scope table and the
filter without loading the agent. The audit reads the live `/api/tools`, so it
shows what the agent can actually see, including module and MCP tools.

To see the routing decision for a real run, set `DEBBIE_ROUTING_LOG` and read the
log: one line per turn with the scope, the groups chosen, the number of tools
exposed out of the registered total, and the estimate of prompt characters.

## What this does not do

- It does not remove tools. Everything stays reachable by `tools_search`; the
  scope decides what is *offered*, not what exists.
- It does not change tool results or the executor.
- It does not touch MCP servers: their tools are their own family (`mcp`) and are
  only offered to an `auto` scope that routes to it, or to an explicit profile.
