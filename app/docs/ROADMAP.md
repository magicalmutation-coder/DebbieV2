# Roadmap

What is left, in the order it should be done, and why that order. Sizes are honest
guesses: **S** is an evening, **M** is a day, **L** is several days.

The order is deliberately *unblock → secure → speed → polish*. Anything a later item
depends on comes first, and nothing that only improves comfort is allowed to jump the
queue ahead of something that makes the app wrong or unsafe.

---

## P0 - close the loops that are half-built

These are small, and each one removes a place where the app currently guesses.

| # | What | Why | Size | Depends on |
|---|---|---|---|---|
| 1 | **`agent:` pinning on schedules** - a routine names its bot and the run *is* that bot (its prompt, its model, its folder, no foreman). Done for the API and the scheduler; add a disabled `shades-crawl` entry naming `gamer` as the worked example. | A crawler run or a nightly digest is known work. Asking a model "who should do this" is a decision with one right answer, and it can get it wrong. | S | - |
| 2 | **Emergency triggers for quiet hours.** **Done 2026-11-24:** `contact_upsert {emergency}` (contacts table + `GET /api/modules/contacts/emergency`), the WhatsApp announce prefixes `[urgent]` for that sender only, and `notify {urgent:true}` speaks through `Invoke-Speech` past quiet hours with a toast that waits for a click. Respects "speech off" and says so in its result. | Quiet hours exist but nothing can raise the flag, so an emergency is silent until morning - the one failure mode that matters. | S | contacts store |
| 3 | **One live run with `crew.autonomy = auto`.** **Done 2026-11-24 - and it found the setting was decorative.** Two runs: `voidder` was given a confident ROUTING line for weather and called `weather` itself anyway, and the second (a phrase with "report" in it) tied talker/weather at 6 so there was no line at all. So `Invoke-AgentTool` now refuses the unambiguous specialist tools for a main run in auto (`Get-CrewToolOwner`), names the bot, and audits `delegation-required`; routines (`Job.schedule`) and pinned runs are exempt. Re-run: `weather` refused -> `ask_agent` -> child run `crew=weather` answered. | It is the setting that decides whether "full autonomy" is real or decorative. | S | - |
| 4 | **A `crew` filter chip in the Team room** - clicking a bot's face sets both the run list and the room. **Done 2026-11-24:** `setCrewScope` owns the filter, a crew channel chip sets it too (and `all`/`main` release it), the chip's tooltip says "and the run list", and a face now sets `TEAM.channel` to that bot's room. Verified in the browser both ways. | Half-done: the room follows the channel, the run list follows `AG_CREW`, and they are set in two places. | S | - |
| 5 | **Make the self-test say *why* it could not start.** **Done 2026-11-24:** when the instance exits during startup the test probes the port, names the owner (with a note that `System pid 4` means http.sys, not a code fault) and says what an empty log means. | A test harness that misreports its own failure costs an hour and teaches you to distrust it. | S | - |

---

## P1 - security and HTTPS

| # | What | Why | Size | Depends on |
|---|---|---|---|---|
| 5 | **HTTPS, the easy way: document and default to `tailscale serve`.** Tailscale issues a real certificate for `<machine>.<tailnet>.ts.net` and proxies to the local port: no key management, no browser warnings, no port forwarding. | This is the supported way to reach the app remotely, and it is *zero code*. Anything else is a second-class path. | S | Tailscale on the box |
| 6 | **`-Https` for the app itself** - a self-signed certificate generated on first run (CN = machine name), bound to the port, `Secure` on the session cookie and `Strict-Transport-Security` when the request is TLS. Document that browsers will warn and that it is for a LAN, not the internet. | Needed when it is *not* a tailnet: a home LAN, a phone on the same network, a demo. | M | - |
| 7 | **Roles** - `admin` and `viewer` on a user, with writes refused to viewers. Right now every user can do everything, which is fine for one operator and wrong the moment there are two. | The panel says "every user is an administrator" because it is true. That is a promise to be wrong later. | M | - |
| 8 | **Session revocation** - a `sessions.json` (or a per-user epoch) so "sign out everywhere" and removing a user immediately kills its sessions. Signed cookies survive until they expire today. | The one security gap in the current design, and the trade that made restarts painless. | S | - |
| 9 | **Audit the auth path once with fresh eyes** - constant-time compares, no user enumeration, lockout, cookie flags, the bootstrap guard. The bootstrap guard already exists because testing found the lockout. | Security code is the one place where "it works" is not the test. | S | - |

---

## P2 - speed and answer quality

| # | What | Why | Size | Depends on |
|---|---|---|---|---|
| 10 | **Trim the tool schemas.** ~150 tools is about 26k tokens on *every* call, before the operator's first word. Group the rarely-used ones behind one `tools_extra` call, or shorten descriptions to one sentence. | The single biggest reliability win available. A 12B model choosing from 40 well-described tools beats the same model choosing from 150. It also makes small contexts viable again. | M | - |
| 11 | **Piper resident worker** - a small loopback service holding one or two voices, so speech starts in ~0.3s instead of 1-2s. Keep the CLI as the fallback. | Speech is the one place the app feels slow. It also stops each utterance loading a 60-100 MB model. | M | - |
| 12 | **Seed per-bot models** - on first run, if a code model is installed, give `coder` it; give `recon` the deepest local model and `weather` the fastest. | The dropdown exists and every bot inherits by default, so the feature is unused until someone fills it in. | S | installed-model list |
| 13 | **Route learning from refusals** - when a bot answers "not my job, ask X", append that pair to the route log and suggest a handle for it in Settings. | The cheapest real learning in the app: the crew teaches the router its own boundaries. | M | route log |

---

## P3 - capability

| # | What | Why | Size | Depends on |
|---|---|---|---|---|
| 14 | **WhatsApp voice notes, the send** - `POST /api/voice/note` already produces OGG/Opus (verified). Add the bridge call that posts it as a push-to-talk message, and a button on the chat. | Half-built; the hard part (the codec) is done. | M | a real contact to test with |
| 15 | **A meeting view** - a proper transcript in the Team tab for `crew_meeting`: who spoke, in order, with the topic. Today it is team-feed lines interleaved with everything else. | A meeting is the one place the crew is a crew rather than a queue. | M | channels (done) |
| 16 | **Emergency policy engine** - severity on a Sentinel finding, a dead service from `ops`, disk under 10%: each can raise urgent. | Turns the `[urgent]` hook into a rule rather than a manual flag. | M | 2, 15 |
| 17 | **Piper training under WSL** - the checker and recipe are in place; nobody has trained a voice. | A voice in the operator's own accent is the difference between a tool and a character. | L | WSL + a dataset |

---

## P4 - debt worth paying, not urgent

| # | What | Why | Size | Depends on |
|---|---|---|---|---|
| 18 | **Split `ui.html`** (430 KB, 7.5k lines) into panes, one file each, assembled at build. | Every UI change is a merge risk in one enormous file. The deferred "option 3" from earlier. | L | - |
| 19 | **Split `terminal.psm1`** (4,197 lines). | The last file that breaks the "no file over 2k lines" rule. | M | - |
| 20 | **Offline package** - `-Offline` bundles a `vendor\wheels` cache plus two voices (~220 MB) so speech installs with no internet. | For a machine with no network, or a slow one. Offered earlier and deferred. | M | wheel download step |
| 21 | **gzip static HTML**, and a cache header that is not `no-cache` for hashed assets. | The page is 560 KB of uncompressed text on every load. | S | - |
| 22 | **Backup/restore of crew, memories and runbooks** - one button that writes a dated archive of `crew.json`, `memories.db`, `skills\` and `jobs\graph-tokens.json`. | The clean slate this week needed hand-written PowerShell, and it took the Graph token with it. That should never be a manual script again. | S | - |

---

## What I would do first, and why

1. **P0 items 1-2** (a day). They close the two places where the app guesses: who does a
   known job, and whether something is urgent. Both are small and both remove a whole
   class of wrongness.
2. **P1 item 5** (an hour). Write down `tailscale serve` as *the* remote path. It makes
   HTTPS a solved problem for the machine this actually runs on, and it costs nothing.
3. **P2 item 10** (a day). Tool trimming is worth more than any model swap in this
   repo's history: it is prompt tokens on every single call, and it decides whether a
   small model can hold the tool list in its head.
4. **P2 item 11** (a day). The resident voice worker makes the crew feel alive rather
   than laggy, and it is self-contained.

## What not to do yet

- **Do not** chase a bigger local model. The measurements say the ones here answer;
  the failures have been architecture (depth, routing, prompts), every time.
- **Do not** add more bots until the router earns its keep. Nine is already more than a
  2.3B foreman can hold in mind - that is what `handles` is for.
- **Do not** build roles or HTTPS certificates before P0. They are important, not
  urgent, and both will be shaped by what P0 teaches.
