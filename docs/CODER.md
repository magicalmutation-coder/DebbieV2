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
      Cold first turn ~139 s (model load), ~120 s per turn after that on the
      CPU-served 4.6B model at 16k; a GPU would change that number, not the
      design.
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
