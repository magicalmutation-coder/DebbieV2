# The coding loop: what we are building

Goal: close the gap with Claude Code **without** becoming a clone. The agent
keeps its breadth (comms, voice, games, memory); this adds the sharp code loop.

Status: `[ ]` not started, `[~]` in progress, `[x]` done.

## P0 — the loop

- [x] **`apply_patch`** — unified diff, context validated against the file,
      dry-run, hunk-level result, no partial write. Policy `ask`.
      Verified: selftest applies 3 files; a stale hunk is refused and nothing
      is written.
- [x] **`code_search`** — pattern search with globs, ignores, max hits; uses
      ripgrep when present, `grep -rn` otherwise. Policy `allow`.
- [x] **`repo_map`** — symbols per file (functions, classes, routes) with a
      token budget, so a plan can be made without reading everything. `allow`.
- [x] **sandbox environments** — `vm_run` / `vm_session` / `vm_exec` /
      `vm_list` / `vm_stop` on the host service; see `SANDBOX.md`.
- [x] **`run_tests`** — detects pytest, npm/node, go, cargo, make, dotnet (or
      takes an exact command), runs it bounded, returns the exit code, the
      failing lines and a short tail.
- [x] **git tools** — `git_status`, `git_diff`, `git_log`, `git_commit`,
      `git_branch`. `git_pr`/worktrees are not included: `gh` is not in the
      image, and worktrees need a decision about where they live.
- [~] **plan gate** — the `plan` tool and the plan box already exist; what is
      missing is an approval step before the first edit in a session.

## P1 — context and safety

- [~] **token meter** — the run header now shows `tokens N in / M out`. Auto
      compaction is still open.
- [x] **tool discovery** — `tools_search` finds any tool by words and
      `tools_run` invokes an allow-policy one by name. Both are in the minimal
      profile, so a small window no longer loses capability and the budget note
      is suppressed. Verified live: a run called `tools_search {"query":
      "starlanes"}` and then `tools_run {"name":"starlanes_status"}`.
- [x] **discovery is for small windows, not for cloud** — measured, and it
      changed the design. Forcing cloud runs onto `minimal` + discovery took the
      per-turn prompt from 37k to ~7k, but the model then spent 9–13 turns
      searching, retrying and delegating (`tools_search`, a wrong
      `agentmail_*`, `ask_agent`, another search), for **85k tokens** in total
      against **111k** for three full-schema turns — no better, and much noisier.
      Two things were learned:
      - `contextLimit` is 65k, so the full 39k set "fits" and the size fallback
        never fires on cloud at all; the cost is the schemas, not the window.
      - A model given 13 tools and a search box will still call names it read in
        the prompt's prose instead of searching. The prompt no longer spells out
        `agentmail_*` for that reason.
      The useful next step is **relevance selection** — offer `minimal` plus the
      handful of tools whose name/description match the objective (the scoring
      the fallback already uses) — which gives both a ~10k prompt and the right
      tool in the list. That is not built yet; the compact schema stage was
      removed because it was a 29k middle ground nobody chose.
- [x] **model tiers** — what the old v1 did, and what this box can actually do.
      The v1 ran `gemma4:e2b-it-qat` **locally** first, with
      `deepseek-v4.1-flash` as the cloud fallback, at a median prompt of
      **838 tokens** (p90 2,541, answer median 78). That worked because the
      prompt was small, not because the hardware was faster.

      Measured here, same task ("list my 2 newest emails"):

      | tier | engine | prompt | time | result |
      |---|---|---|---|---|
      | `gpt-oss:20b` | ollama-cloud | 26,925 | 4–12 s | correct (`mail_list`) |
      | `gemma4:e2b-it-qat` | local | 13,238 | 143 s | picked `agentmail_check`, no answer |
      | `qwen3:1.7b` | local | 12,429 | 174 s | same wrong tool |

      The local tier is not slow because it is small: the GTX 1060 Max-Q is
      **HW power-braked** (27 W, 1063/1670 MHz) and shares 3 GB with the desktop
      and `sdrangel`, so generation is ~2.6–6 tok/s and prompt processing
      ~206 tok/s. So the split is by *who is waiting*, not by model quality:

      - `model.chat` / `model.tools` / `model.code` → cloud. Someone is watching.
      - `model.automation` → **local**. A timer is not performance sensitive and
        nobody is waiting on it.
      - `games.model` (bot turns) and `games.narratorModel` → **local**.

      Automation also gets a smaller prompt: `Get-BriefAgentSystem` replaces the
      ~6.6k-char preamble for scheduled runs, which took a routine from ~12k
      tokens to **2,553** (65 s, local, correct).
      `model.localOnly` stays on: a missing model is reported, never silently
      swapped for a cloud one.
- [x] **escalation** — `ask_copilot` is in the minimal profile and falls back to
      the Copilot bridge when no second model is named, so a run can always reach
      a stronger model: "call ask_copilot for X" worked in 8 s. The system prompt
      says so when `model.chat` is a small local model.
- [x] **engine routing by model name** — naming a model used to leave the engine
      at `ollama`, so a cloud-only name failed `404 model not found`. `Get-EngineForModel`
      (core\60-engines.ps1) resolves it from the per-engine installed lists, and
      is used by the chat route, pinned runs, the routine timer and Run now. An
      unnamed run now takes `model.chat` instead of `400`.
- [x] **Models by task actually worked** — `Get-TaskModel` matched a model
      against each engine record and copied `$e.name`, but an engine record is a
      hashtable keyed by engine name with **no `name` field**, so it always
      returned `engine = ''`. Every caller then failed its `ContainsKey('')`
      check and quietly kept the run's own model: the setting was decorative.
      `10-helpers.ps1` now builds the view with the key in `name`. Verified:
      a routine with `task: automation` runs `gemma4:e2b-it-qat` on `ollama`.
- [x] **games cost** — three separate leaks, all closed:
      `games tick` was a scheduled **model run** every five minutes whose whole
      objective was "call `games_tick`" (288 model calls a day for one tool
      call); it is now an `action` routine, so the timer calls the tool with no
      model. Bot turns defaulted to `model.tools` (cloud) and the narrator to
      `model.chat` (cloud); both now name the local model. The tick also looked
      for `/api/settings.modelList[].engines`, which the endpoint does not
      serve, so it returned "no provider lists" and never started a move — it
      now leaves the engine to the router, which resolves it from the model.
- [x] **schema budget** — when the full set does not fit, a compact form of
      every tool can be sent (short description, parameter names only); with
      discovery it is a fallback rather than the only way to reach a tool.
- [~] **hooks** — every `apply_patch` now parse-checks the files it changed and
      returns the problems, so an edit cannot silently leave a syntax error.
      A general pre/post-tool hook (format, lint, tests, block) is still open.
- [~] **diagnostics** (the LSP substitute) — `diagnostics` parse-checks Python,
      JS/TS, JSON, PowerShell and shell without running them; also run
      automatically after a patch. A real LSP needs language servers, which are
      not in the image and are a deliberate install decision.
- [ ] **diff viewer + selective rewind** — per-turn file diffs, restore one file
      or one hunk (the history already exists). This is UI work in the Editor.

## P2 — orchestration

- [ ] **code subagents** — `coder`, `reviewer`, `tester`, each with its own
      context and a strict result contract.
- [ ] **session resume/fork/export** by id; background task panel.
- [ ] **repo index** — symbols + docs into the RAG, so "where is X" is instant.

## Status

P0 is complete. P1 has diagnostics and the patch hook; auto-compaction, a
generic hooks layer, a diff viewer and a real LSP remain. P2 remains.

Two are blocked on the machine, not on code:

- **LSP** — no language servers are installed (`pyright`, `tsc`, `eslint`,
  `shellcheck` all absent). `diagnostics` covers parse errors; a real LSP is an
  install decision (image size).
- **QEMU/KVM** — `/dev/kvm` exists on the host, but `qemu-system-x86_64` is not
  installed and a cloud image + cloud-init + SSH wait is a separate project.
  The sandbox service is the place to add it; the `vm_*` names would not change.

## Environments

The agent does not hold the Docker socket. `vm_run` asks the host's
`pa-sandbox` service for a throwaway container (allowlisted image, no host
files, no network unless asked, capped CPU/memory); `vm_session` keeps one for a
multi-step build. `docs/SANDBOX.md` has the shape and the install step.

## Rules

- Every new tool is **bounded**: max bytes, max hits, max files, and a timeout.
- Anything that writes is policy `ask` and returns a diff.
- Tools must work with no ripgrep/ctags installed (fallbacks), because the
  container may be moved to a NAS without them.
- The loop is verified against a scratch repo before it is called done.
