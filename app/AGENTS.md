# House rules for poweragent

These apply to anyone — human or agent — working in this folder.

## 0. Everything is a setting, and it is granular

**Nothing may take its default from "whatever was last used".** A last-used value
is hidden state: it changes when somebody clicks something elsewhere, it cannot be
seen in Settings, and it makes a run behave differently from the config that
claims to control it. This is a house rule because the game tick did exactly that:
it read `model.tools`, then ran the model on `lastEngine`, so a cloud model name
was sent to the local Ollama and every bot turn crawled for ten minutes.

- If a choice matters, it is a **setting**: its own key, its own label, its own
  help text, in the section a person would look in. `games.model` exists so the
  game table can have its own model instead of borrowing Tool work.
- A setting with no value falls back to **another setting**, named in its help
  ("blank uses Tool work"), never to runtime state.
- If nothing is configured, **say so and stop** - "no model chosen" is a better
  outcome than picking one silently.
- The thing that consumes a setting must be the thing that reads it. A model name
  is useless without the engine that serves it, so they are resolved together
  (see `games tick`: the engine comes from the provider that lists that model).
- When you add one, wire it end to end in the same change: schema, the reader,
  the Settings panel (which is automatic for schema keys), the Help entry, and a
  test or a demonstrated run.

## 0b. Two sessions, one repo (added 2026-11-19)

This repo is sometimes open in two OpenCode sessions at once. Both can edit,
commit and restart the live server, so the hard rule is about git:

- **Never `git add -A` or `git commit -a`.** Add the paths you actually changed.
  The other session's work is often uncommitted in the same tree, and sweeping
  it into your commit hides whose change it was. This already happened once: a
  core-features commit picked up `atlas.html` and `modules\terminal\terminal.psm1`
  from the crawler session.
- **Check the index, not just the tree, before you commit.** Naming your paths is
  not enough when somebody else has already *staged* work: `git commit` takes
  everything in the index, so their staged deletions ride along. Run
  `git diff --cached --name-only` first and, if the list is not yours, commit with
  explicit pathspecs (`git commit -- <your paths>`). Happened 2026-11-30: a games
  commit swept a staged python swap's deletions of `modules\calc` and
  `modules\csvjson`. That one was harmless - the swap wanted them gone - but the
  shape is the same, and the next one will not be.
- **Claim your area in `docs/SESSIONS.md`** before you start, and adjust it when
  you finish. It is one table; adding a line costs nothing.
- **Stay out of a claimed area.** As of 2026-11-19 the split is: crawler session
  owns `atlas.html`, `modules\atlas\**`, `modules\terminal\**`, `data\shades-*`,
  `mud-autoplay.ps1`, `import-atlas.ps1`; core session owns `core\**`, `ui.html`,
  `modules\browser\**`, `modules\links\**`, `agent\**`, `docs\**`, `links.json`.
- **Restarting `poweragent.ps1` reloads every module.** Allowed, but do it
  between runs: jobs, terminal sessions and settings are on disk; an in-memory
  run is not.
- **Check `git status` before and after a commit**, and say in the message what
  you left untouched when the tree was shared.

## 1. Document as you go

A change is not finished when it works. It is finished when the next person can
find out what it does without reading the code.

- Update **`docs/REFERENCE.md`** in the same session as the change: tools table,
  HTTP API, "where to change X", and the invariants list if you learned one.
- Run **`pwsh -File .\docs\build-index.ps1`** after touching any `.ps1`/`.psm1`/
  `ui.html`, so `docs/FUNCTION_INDEX.md` keeps accurate line numbers.
- Update **`README.md`** if the change affects how the thing is run or what the
  panels show.
- **If you decide to defer something, write it in `docs\TODO.md`** with what it is
  for and who owns it. Closing it means deleting it there and recording the fact
  in REFERENCE/SESSIONS in the same change.
- If you fixed a bug that could come back, add it to the **Invariants** section of
  REFERENCE.md as a one-line rule.

## 2. Use the function library before searching

`docs/FUNCTION_INDEX.md` lists every function with its file and line.
`docs/REFERENCE.md` §7 lists the important ones with what they do.

Look there first. Reading a 90 KB module to find one function is a waste of
context; the index exists so you do not have to.

## 2b. No monoliths, and features are folders
Two rules that decide where code goes, so nobody has to re-learn them:

- **No file grows past a few hundred lines.** Both former monoliths are now
  loaders over numbered, dot-sourced files (`core\*.ps1`, `agent\*.ps1`). Add a
  file with a number that sorts where you want it loaded, and dot-source is
  automatic. Never re-inline a piece back into a loader.
- **A feature is a folder, not a diff to the core.** If it can be expressed as
  tools plus routes plus a UI pane, it belongs in `modules\<name>\` (see
  REFERENCE.md §1b). A plugin (`plugins\<name>\`) is for a tool with no UI. A
  page-only app needs just `module.json` + `<name>.html` - no `.psm1`.
  Editing `core\` to add one feature is how the monolith comes back.
- **A UI pane is a manifest line, not a `ui.html` edit.** `"pane": true` in
  `module.json` embeds the module's own page as a tab; `buildModuleTabs()` builds
  it from `/api/apps` and it disappears with the folder or the Settings toggle.
  Never add a tab, a `TAB_PARENT` entry or an Apps tile by hand for a feature -
  if the mechanism cannot do it, fix the mechanism.
- **A module page links `/assets/theme.css`.** Do not copy the `:root` block into
  a page; the four copies had already drifted. A page that can appear in a pane
  also loads `/assets/embed.js` so its "back to poweragent" link is hidden there.
- **Step-by-step instructions live in `docs\ADDING_APPS.md`** - adding an app,
  adding tools and routes, adding an MCP server, and the prompts that let the
  agent do it with `app_create` / `mcp_save`. Read it before writing a new
  feature; if it cannot answer the question, fix the guide in the same change.
- **Everything user-facing is switchable from the Settings tab.** If you add a
  feature, declare `enabledByDefault` in its manifest and make sure the toggle
  actually disables the routes *and* removes the tools. A setting that only
  exists in a JSON file has not been added.
- **Never append to a log with a bare `AppendAllText`.** Use
  `Write-RotatingLog` (`logs.psm1`), which compresses the file into `archive\`
  when it passes its limit. An unbounded log is a disk-full bug on a timer.
- **A new setting must be applied, not just stored.** Add the read to
  `Apply-AgentConfig` (`agent\20-jobs.ps1`) or to whoever consumes it, and check
  that changing it in the UI takes effect without a restart.

## 3. The Help tab is part of the feature

A feature that the operator cannot find again is half-built. The Help tab is
mostly **generated** - `/api/help` returns the live tool list (with parameters),
the app registry and the settings schema - so a new tool, app or setting shows up
there without anyone remembering to write it down. Two things are not generated
and must be added by hand in `ui.html`:

- **`HELP_STEPS`** - if the feature changes how someone starts (a new first step,
  a new place to look), add a step.
- **`HELP_FIXES`** - every bug that cost time gets a "when this looks wrong, do
  that" line. This is where §8 of REFERENCE.md becomes usable by a human.

Also add shortcuts to **`HELP_SHORTCUTS`** and slash commands to
**`HELP_SLASH`** when you add them. `test-agent.ps1` checks that every
registered tool appears in `/api/help`; it cannot check prose, so the prose is
your job.

## 4. Keep the invariants true

REFERENCE.md §8 is a list of things this codebase has already broken once. Most
cost hours to find: parameter-name prefix matching, `@()` on an array, unrolled
single-element returns, `$args`, `[bool]` vs `[switch]`, undrained stderr,
`PATHEXT`, per-process job ids, `.cmd` launching, LM Studio's context preload.

## 4b. Never round-trip a text file through the shell

This corrupted `ui.html` once: the caret glyph, em dashes, middle dots and
ellipses each became three junk characters, so the dashboard rendered boxes.

- **Do not** do `$t = Get-Content -Raw f; Set-Content f $t -Encoding utf8`.
  In Windows PowerShell 5.1 that reads the file as ANSI - the damage happens
  *before* the write, and `-Encoding utf8` only preserves it.
- Use the file tools, or `[System.IO.File]::ReadAllText` / `WriteAllText`
  (UTF-8 by default) from PowerShell 7.
- Keep helper scripts **pure ASCII** where possible; if a character matters,
  build it from a code point (`[char]0x25BE`) rather than typing it.
- `repair-mojibake.ps1` finds and fixes the damage: run it with no arguments to
  scan, `-Fix` to repair. `diag\chars.ps1 <file>` lists the non-ASCII characters
  a file actually contains, which is how you tell real characters from mojibake.

## 5. The installer is part of the feature

A change is not shippable until another machine can install it:

- **New dependency, folder, file or setting?** Update `install.ps1` (or
  `deps.ps1` for a runtime), `portable.ps1` if it must travel, and
  `docs/INSTALL.md` in the same change.
- **Before calling it done**, run `pwsh -File .\build-package.ps1`. It checks the
  required files, runs the self-test, and writes `dist\poweragent-<version>-<date>.zip`
  with no secrets in it. A package that will not build is a change that is not
  finished.
- **Secrets never ship.** `ollamamon.settings.json`, `mcp.json`, `creds.env`,
  `bridges\copilot\session` and `.venv` are excluded on export *and* refused on
  import. A feature that needs a secret asks for it in the Settings tab.
- **Help mentions the command.** Anything the operator must run goes in
  `HELP_FIXES` (e.g. "install it on another machine"), because they will not read
  this file.

## 6. Verify, don't assume
`pwsh -File .\test-agent.ps1` starts its own instance and checks the page, SSE,
chat, agent API, sandbox, config, engine switching, MCP and job lifecycle. Run it
after changes. For UI changes, look at the page — a byte count is not proof that a
panel renders.

## 7. Scope and safety

- The agent may read and edit **anything inside this folder**, including its own
  source. Nothing outside it.
- Deletes and overwrites go to `workspace\.trash\<job>\` first.
- `jobs\audit.log` is append-only and protected.
- `shell` and `ssh_exec` run as the user with the user's rights. The job object
  caps memory and process count; it is not a sandbox.
