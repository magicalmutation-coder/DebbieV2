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

- [ ] **token meter + auto-compaction** — per-run budget, summarise older turns
      into a checkpoint instead of truncating silently.
- [ ] **hooks** — after-edit format/lint, pre-commit tests; a hook can block.
- [ ] **LSP bridge** — diagnostics, definitions, references; Editor shows a
      Problems list.
- [ ] **diff viewer + selective rewind** — per-turn file diffs, restore one file
      or one hunk (the history already exists).

## P2 — orchestration

- [ ] **code subagents** — `coder`, `reviewer`, `tester`, each with its own
      context and a strict result contract.
- [ ] **session resume/fork/export** by id; background task panel.
- [ ] **repo index** — symbols + docs into the RAG, so "where is X" is instant.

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
