# Dawn API Contract

**Base URL:** `http://localhost:8989` (host) — all paths below are prefixed with `/api`

**Audience:** the `debbiebot` external agent. This document is the authoritative
contract. Any change to an endpoint, request/response shape, field name, or
behaviour MUST be reflected here in the same commit (see `AGENTS.md`).

**Content type:** all POST/PUT bodies are JSON (`Content-Type: application/json`).
All responses are JSON unless noted. Errors return `{"error": "..."}` with a 4xx/5xx status.

---

## 0. Quick start for debbiebot

```bash
# 1. Am I talking to the right place, and what is it doing?
curl http://localhost:8989/api/hud

# 2. Give Dawn a target end-to-end (discover -> swarm -> exploit)
curl -X POST http://localhost:8989/api/swarm/start \
  -H 'Content-Type: application/json' \
  -d '{"target":"192.168.123.3","mode":"intrusive","max_bots":4}'
# -> {"campaign_id":"...","status":"discovering","target":"..."}

# 3. Watch it on the comms board
curl "http://localhost:8989/api/swarm/status/<campaign_id>?since=0"

# 4. Or just talk to Dawn
curl -X POST http://localhost:8989/api/dawn/chat \
  -H 'Content-Type: application/json' \
  -d '{"message":"status"}'
```

---

## 1. HUD — dashboard state

Single call for header stats: model, token usage, swarm state.

`GET /api/health`

`{"ok": true, "app": "dawn"}` - the probe poweragent uses before it calls the
app up. No auth, no work, no dependencies.

`GET /api/hud`

```json
{
  "app": "Dawn",
  "target": "192.168.123.3",
  "successes": 2,
  "failures": 11,
  "kudos": 3,
  "nodes": 5,
  "running": 1,
  "model": {
    "provider": "ollama",
    "name": "qwen3:14b",
    "base_url": "http://host.docker.internal:11434",
    "detected": true
  },
  "tokens": { "prompt": 8123, "completion": 4021, "total": 12144, "calls": 37, "started": 1789667000.1, "last_call": 1789667500.2 },
  "playbooks": { "playbooks": 919, "seeds": 912, "learned": 7, "total_runs": 40, "total_successes": 3, "overall_success_rate": 0.075, "by_service": {"http": 752} },
  "swarm": { "active_campaigns": 1, "bots": 4, "compromised_ports": [22], "last_campaign": "uuid" }
}
```

- `successes` / `failures` are lifetime playbook attempt counts.
- `nodes` = distinct hosts seen across all stored reports.
- `tokens` counts whatever the LLM backend reports; estimated when absent.

---

## 2. Dawn — the conversational commander

### `POST /api/dawn/chat`

Talk to Dawn. She answers questions and can **execute actions**.

**Request**
```json
{ "message": "scan 192.168.123.3 intrusive" }
```

**Response**
```json
{
  "reply": "Understood. Launching a intrusive scan on 192.168.123.3 now...",
  "action": { "action": "scan", "mode": "intrusive", "target": "192.168.123.3" },
  "action_result": { "ok": true, "scan_id": "uuid", "target": "192.168.123.3", "mode": "intrusive" },
  "history": [ { "role": "user", "text": "...", "ts": 1789667000.1 } ]
}
```

`action` and `action_result` may be `null` for pure conversation.

**Recognised actions** (in the `action.action` field):

| Action | Fields | Effect |
|---|---|---|
| `scan` | `target`, `mode` (`passive`\|`intrusive`\|`full_infiltration`) | Starts a scan, returns `scan_id` |
| `swarm` | `target`, `max_bots` | Advises starting a swarm (use `/api/swarm/start`) |
| `stop_swarm` | `campaign_id` | Stops a running campaign |
| `status` | — | Returns live context |
| `playbooks` | — | Returns playbook stats |
| `cve_watch` | `keyword`, `days`, `limit` | Looks up current CVEs (NVD + KEV), sorted with KEV first |
| `none` | — | No action |

Dawn also accepts natural phrasing ("how are we doing?", "show me the playbooks")
and falls back to deterministic intent extraction if the LLM returns no action.

### `GET /api/dawn/history`
```json
{ "messages": [ { "role": "user|dawn", "text": "...", "ts": 1789667000.1,
                  "action": null, "action_result": null } ] }
```

### `POST /api/dawn/reset`
Clears the conversation. -> `{"reset": true}`

### `GET /api/dawn/capabilities`
Machine-readable self-description: this agent's endpoints, allowed actions,
swarm endpoints, and the chat response shape. **debbiebot should call this first.**

---

## 3. Swarm — parallel bot campaigns

### `POST /api/swarm/start`

Two modes:

**A. Discover then attack** (omit `scan_id`)
```json
{ "target": "192.168.123.3", "mode": "intrusive", "max_bots": 4, "max_attempts": 3, "commander": true }
```
Returns immediately while discovery runs in the background:
```json
{ "campaign_id": "uuid", "status": "discovering", "target": "192.168.123.3", "note": "..." }
```

**B. Reuse an existing scan** (supply `scan_id`, `target` optional)
```json
{ "scan_id": "uuid", "max_bots": 4 }
```
Returns (HTTP 202):
```json
{ "campaign_id": "uuid", "bots": 4, "target": "192.168.123.3", "lhost": "192.168.1.50", "source": "scan:uuid" }
```

- `mode`: `passive` | `intrusive` | `full_infiltration` (default `intrusive`)
- `max_bots`: 1–12, one bot per discovered service
- `commander`: enable Dawn's LLM coordination
- Blocked targets return `{"error":"Scope guard blocked target: ...","blocked":true}`

### `GET /api/swarm/status/<campaign_id>?since=<msg_id>`

Live campaign state **and** the message stream. During discovery there are no bots
yet — this still returns the activity log.

```json
{
  "campaign_id": "uuid",
  "target": "192.168.123.3",
  "status": "running|discovering|completed|stopped|no_services|blocked",
  "phase": "discovery|swarm",
  "started_at": 1789667000.1,
  "stopped_at": null,
  "lhost": "192.168.1.50",
  "discovery": "Swarm launched: 4 bot(s)",
  "compromised_ports": [22],
  "last_message_id": 42,
  "bots": [
    { "id": "bot-1", "name": "Iris", "role": "SSH Specialist",
      "persona": "precise, patient, slightly smug",
      "service": "ssh", "port": 22, "status": "attacking",
      "lport": 4444, "current_module": "exploit/linux/ssh/...",
      "successes": 0, "kudos": 0 }
  ],
  "kudos": [ { "award": "quick_draw", "title": "Quick Draw", "holder": "Iris[ssh:22]", "reason": "first exploit fired" } ],
  "messages": [
    { "id": 1, "ts": 1789667000.1, "bot_id": "Dawn", "kind": "plan",
      "text": "Campaign ... initialised against 192.168.123.3.", "data": {} }
  ]
}
```

**Message kinds:** `info`, `plan`, `attack`, `failure`, `success`, `intel`, `alert`, `kudos`

Poll with `since=<last_message_id>` to get only new messages. Note: when `since=0`
the discovery log is prepended with **negative ids**, so read `last_message_id` and
use it as the next cursor.

**Bot statuses:** `queued`, `online`, `attacking`, `compromised`, `exhausted`,
`no_candidates`, `stood_down`, `error`

### `POST /api/swarm/stop/<campaign_id>`
-> `{"campaign_id": "uuid", "stopped": true}`

### `GET /api/swarm/campaigns`
```json
{ "campaigns": [ { "campaign_id": "uuid", "target": "...", "status": "running",
                   "started_at": 1789667000.1, "bots": 4, "compromised_ports": [22] } ] }
```

### `GET /api/swarm/kudos`
All awards across all campaigns.
```json
{ "kudos": [ { "award": "first_blood", "title": "First Blood", "holder": "Iris[ssh:22]",
               "reason": "first session opened", "campaign_id": "uuid", "target": "..." } ],
  "count": 3 }
```

### Board bridge — let debbiebot join the conversation

- `GET  /api/swarm/board/<campaign_id>?since=<id>` — read the board
- `POST /api/swarm/board/<campaign_id>/post` — post as an external agent
  ```json
  { "text": "external recon says port 8080 is a proxy", "kind": "intel", "author": "debbiebot" }
  ```
  -> `{"ok": true, "message": {...}}`
- `GET  /api/swarm/board/latest` — the most recent campaign's board

---

## 4. Scan

### `POST /api/scan`
```json
{ "target": "<authorized-host-or-CIDR>", "mode": "full_infiltration", "scan_id": "optional-uuid", "via_agent": "agent-id-or-name", "operator_confirmed_agent_scan": true }
```
-> HTTP 202 `{"scan_id": "uuid", "status": "running", "mode": "full_infiltration"}`

Scan targets are operator-managed; the configured CIDR allowlist does not block
general scan requests. When `via_agent` is supplied, Dawn runs Nmap on that
connected callback agent; analysis, report handling, and remaining Dawn pipeline
steps stay on the Dawn server.

Follow-on exploitation still applies the post-exploitation scope guard.
Remote-agent scans in `intrusive` or `full_infiltration` mode require the explicit
`operator_confirmed_agent_scan:true` flag; passive discovery does not. The PC
agent validates the Nmap profile, command-safe target syntax, and a 4094-host cap.
Dawn's Metasploit stage
still runs from the server network; remote Nmap delegation does not create a
pivot through the PC.

The Command Deck's follow-on assessment may also send
`from_session_id` and `operator_confirmed_follow_on:true`. Dawn requires a live
in-scope source session, checks the explicitly entered single target against
current scope, and records the origin. This scans directly from Dawn's network;
it does not create a network pivot through the shell.

Nuclear CTF mode additionally requires `nuclear_mode:true` and
`nuclear_authorized:true`. It accepts at most 10 unique, comma-separated
hostnames/IPs (no CIDRs), caps remote module attempts at 8 per host, and may
run at most 2 exact-CVE local escalation candidates per session with
Metasploit AutoCheck enabled. This is high-impact and intended only for
explicitly authorized CTF/client tests; it is not a network-pivot feature.
(A former authorization-phrase interlock was removed by owner decision; the
scope guard, host caps, attempt budgets, and audit records remain.)

CTF mode is a bounded sibling of nuclear mode: send `ctf_mode:true` with the
same `nuclear_authorized:true` (both flags are enforced by the same
top-level gate, returning **HTTP 400** when the flag is missing). It
shares the scope guard and the 10-unique-host/no-CIDR limit, but uses larger
budgets — up to 10 remote attempts per host, up to 3 exact-CVE local
escalation candidates per session, and playbook/iteration minimums raised to
6/3. Completed CTF runs persist `ctf_mode:true` and a `ctf_flags` array
(`{host, path, content, session_id, captured_at}`) in the report, set a CTF
pill in the HTML report, and the orchestrator auto-runs a bounded read-only
flag hunt (`find` + `head -c 1024`, marker-delimited) on every live shell
before finishing.

### `POST /api/ctf/hunt-flags`
```json
{ "scan_id": "uuid" }
```
-> HTTP 200 `{"scan_id","flags":[...],"captured":2,"sessions_checked":1,"skipped":[{"session_id","reason":"not_live|out_of_scope"}]}`

On-demand flag sweep for a completed (or running) CTF report. Only sessions
that Metasploit currently reports as live **and** that pass the current scope
guard are read; found flags are merged into the report's `ctf_flags` and
persisted. Unknown `scan_id` returns **HTTP 404**; missing body **HTTP 400**.

### `GET /api/scan/progress/<scan_id>`
```json
{ "scan_id": "uuid", "status": "running|completed|failed", "target": "...", "mode": "...", "progress": ["line", "..."], "progress_start": 0, "progress_count": 42 }
```

Progress is shared across the web Live Console and Dawndroid. Nmap stdout/stderr
is streamed into the progress log while the process runs; complete raw stdout
and stderr remain attached to the saved report. The in-memory log is bounded to
the newest 1,000 events per scan, and `progress_start`/`progress_count` let
clients append only unseen lines.

### `GET /api/scan/active`
Returns the newest running and recently finished scans (up to 60), with their
target, mode, state and bounded progress tail. The Dawn web Live Console polls
this endpoint to show scans started by the Command Deck, Dawn chat, Dawndroid,
and callback agents.

Full-infiltration runs a staged pipeline: discovery -> deep scan -> live CVE
enrichment -> AI analysis -> playbook/LLM exploitation -> audit.

---

## 5. Reports

| Endpoint | Returns |
|---|---|
| `GET /api/reports` | `{"reports":[{"scan_id","target","mode","status","started_at","date"}]}` sorted newest first |
| `GET /api/report/<scan_id>` | Full report JSON (findings, `ai_analysis`, `exploit_plan`, `exploit_results`, `exploit_analysis`) |
| `GET /api/report/html/<scan_id>` | Rendered HTML report (`text/html`) |
| `GET /api/report/html/<scan_id>/download` | Standalone, print-ready HTML assessment (`text/html` attachment; use Print / Save PDF in a browser) |
| `GET /api/report/download/<scan_id>` | Report as a downloadable `.json` |
| `POST /api/report/<scan_id>/reopen-session` | Explicitly re-runs a previously successful module after rechecking current scope; body `{"confirm":true,"attempt_index":0}` |
| `POST /api/report/<scan_id>/local-escalation` | Explicitly runs one report candidate through its live session; body `{"confirm":true,"candidate_index":0}` |
| `GET /api/report/diff/<scan_id>` | Changes vs the previous scan of the same target |
| `DELETE /api/report/delete/<scan_id>` | Delete a report |
| `POST /api/reports/bulk-delete` | Delete many reports (see below) |

Reopening never revives a dead shell process. It verifies the report and current
scope, then runs the recorded module again. The returned session is a new session.
If Metasploit is unavailable or the target is no longer in scope, the request is refused.

Bulk delete body — pass `scan_ids`, or a filter. Without `scan_ids`, `all`, or a
filter the request is refused (HTTP 400), so a malformed call cannot wipe the archive.

```json
{ "scan_ids": ["uuid", "uuid"] }
{ "mode": "passive" }                 // only passive-mode reports
{ "target": "192.168.123.3" }         // only this target
{ "keep_latest": 5 }                  // keep the newest 5, delete the rest
{ "all": true }                       // everything (explicit opt-in)
{ "mode": "passive", "all": true }    // filters + all
```

Response:
```json
{ "deleted": ["uuid"], "count": 1, "missing": [], "remaining": 6 }
```

Bulk deletes are recorded in the audit log as `reports_bulk_delete`.

Diff shape:
```json
{ "scan_id": "uuid", "target": "...", "baseline_scan_id": "uuid",
  "diff": { "added": [{"port":443,"service":"https"}], "removed": [],
            "changed": [{"port":22,"before":{...},"after":{...}}],
            "unchanged_count": 3, "has_changes": true } }
```

Findings may carry live CVE intel:
```json
{ "port": 443, "service": "https", "product": "Apache httpd", "state": "open",
  "live_cves": [ { "id": "CVE-2021-41773", "severity": "critical", "score": 9.8,
                   "kev": true, "description": "...", "published": "..." } ] }
```

---

## 6. Exploitation (direct control)

| Endpoint | Body / Notes |
|---|---|
| `POST /api/exploit/search` | `{"service","product","version"}` -> `{"exploits":[...],"count":n}` |
| `POST /api/exploit/run` | `{"module","target","port","payload_type","lhost","lport"}` -> result |
| `POST /api/exploit/auto` | `{"scan_id","target","findings","lhost","lport"}` -> `{"exploit_id","status":"running"}` |
| `GET /api/exploit/progress/<exploit_id>` | `{"status","progress":[...],"results":[...]}` |
| `GET /api/exploit/status` | `{"available":true,"host":"metasploit","port":55553}` |
| `GET /api/exploit/sessions` | `{"sessions":[...],"count":n}` |
| `GET /api/exploit/session/<id>` | Current session metadata or `404` with `status:"expired"` |
| `POST /api/exploit/session/<id>/verify` | Fixed read-only `id` check; returns `verified` and captured output, no command body accepted |
| `GET /api/post-exploit/candidates` | Scope-filtered local escalation candidates tied to live sessions |
| `POST /api/exploit/session/<id>/exec` | `{"command":"id"}` -> `{"session_id","output"}` |
| `DELETE /api/exploit/session/<id>` | -> `{"session_id","closed":true}` |

Exploit result shape:
```json
{ "module": "exploit/...", "target": "192.168.123.3", "port": 22,
  "status": "success|no_session|error", "payload": "linux/x64/meterpreter/reverse_tcp",
  "session_id": "1", "session_type": "meterpreter", "output": "..." }
```

---

## 7. Playbooks — learned exploitation memory

| Endpoint | Notes |
|---|---|
| `GET /api/playbooks` | `{"playbooks":[...],"stats":{...}}` ranked by score |
| `GET /api/playbooks/stats` | `{"playbooks","seeds","learned","total_runs","total_successes","overall_success_rate","by_service"}` |
| `DELETE /api/playbooks/<id>` | Forget one playbook |
| `POST /api/playbooks/import` | Convert local CTF walkthroughs to seed playbooks |
| `GET /api/playbooks/scan` | Dry-run analysis of the walkthrough corpus |

Playbook:
```json
{ "id": "pb_ab12cd34", "fingerprint": {"service":"http","product":"apache","version_bucket":"2.4"},
  "module": "exploit/multi/http/apache_normalize_path_rce",
  "payload_preference": "auto", "origin": "exploitdb:50383",
  "reference": "EDB-50383: Apache 2.4.49 - Path Traversal...",
  "stats": {"runs":2,"successes":1,"last_success_ts":1789667000.1},
  "score": 0.4667, "confidence": 0.4 }
```

---

## 8. CVE intelligence (live NVD + CISA KEV)

| Endpoint | Notes |
|---|---|
| `GET /api/cve/search?q=<term>&limit=25` | Search by product / version / keyword |
| `GET /api/cve/recent?days=7&keyword=&limit=20` | Recently published |
| `GET /api/cve/kev` | Full CISA Known Exploited Vulnerabilities catalog |
| `GET /api/cve/find-modules?cve=CVE-2021-44228` | Metasploit modules referencing a CVE |
| `GET /api/cve/status` | `{"cache_entries","cache_hours","has_api_key","kev_count","sources"}` |

CVE shape: `{"id","description","score","severity","kev","published"}`.
`kev: true` means exploited in the wild.

---

## 9. RAG reference corpus

| Endpoint | Notes |
|---|---|
| `GET /api/rag/status` | `{"loaded","documents","chunks","corpus_dir","sources"}` |
| `GET /api/rag/search?q=<term>&k=3` | `{"query","results":[{"source","score","text"}],"count"}` |
| `POST /api/rag/reload` | Re-read the corpus from disk |

---

## 10. Exploit-DB corpus & imported resources

| Endpoint | Notes |
|---|---|
| `GET /api/exploitdb/status` | `{"csv_path","exploits","with_cve","metasploit_tagged"}` |
| `GET /api/exploitdb/analyze` | Dry run: counts playbooks that would be created |
| `POST /api/exploitdb/import` | `{"include_cred_based": false}` -> creates seed playbooks (~30s) |

### `GET /api/resources`
Inventory of imported third-party wordlist/payload corpora with usable absolute
paths.

```json
{ "third_party_dir": "/app/v1/DebbieBotv1/third_party",
  "resources": [ { "id": "seclists", "name": "SecLists", "source": "https://github.com/danielmiessler/SecLists",
                   "path": ".../seclists", "exists": true,
                   "categories": [ { "name": "Passwords", "path": "...", "files": 812, "bytes": 900000000,
                                     "children": [ { "name": "Common-Credentials", "path": "...", "files": 30, "bytes": 0 } ] } ] } ] }
```

`?refresh=1` busts the 10-minute cache. Corpora live under `THIRD_PARTY_DIR`
(default `/app/v1/DebbieBotv1/third_party`, persistent Docker volume):
**SecLists** (passwords, usernames, discovery/fuzzing lists) and
**PayloadsAllTheThings** (attack-payload reference sections), plus the system
dirb wordlists when installed. Category entries carry absolute `path`,
`files`, and `bytes` — pass those paths straight to hydra/gobuster/ffuf/wfuzz
arguments. Existing tool defaults now point at
`seclists/Passwords/Common-Credentials/10k-most-common.txt`,
`seclists/Usernames/top-usernames-shortlist.txt`, and
`seclists/Discovery/Web-Content/common.txt`.

---

## 11. Settings

### `GET /api/settings`
Returns `ai_provider`, `ai_model`, `providers` (map), and `scan` (all tunables).

```json
{
  "ai_provider": "ollama",
  "ai_model": "qwen3:14b",
  "providers": {
    "ollama": { "name":"Ollama", "base_url":"http://host.docker.internal:11434",
                "api_key":"", "requires_api_key":false, "detected":true,
                "available_models":["qwen3:14b"] }
  },
  "scan": {
    "nmap_timeout": 900, "deep_scan_enabled": true, "deep_scan_timeout": 600,
    "llm_timeout": 180, "max_exploit_iterations": 3, "max_playbook_attempts": 2,
    "exploit_session_timeout": 30, "auto_exploit": true, "dry_run": false,
    "use_rag": true, "lhost": "", "lport_range_start": 4444, "lport_range_size": 200,
    "scope_unrestricted": false,
    "scope_allow": "192.168.123.0/24,100.64.0.0/10",
    "scope_deny": "169.254.169.254/32,8.8.8.8/32,8.8.4.4/32,1.1.1.1/32,9.9.9.9/32",
    "dawn.exploit": false,
    "post_exploit": true, "notify_webhook": "",
    "use_web_cve": true, "nvd_api_key": "", "cve_cache_hours": 24
  }
}
```

### `PUT /api/settings`
Partial update. `scan` and `providers` are deep-merged.
```json
{ "ai_provider": "ollama", "ai_model": "qwen3:14b",
  "scan": { "auto_exploit": true, "scope_unrestricted": false,
            "scope_allow": "192.168.123.0/24,100.64.0.0/10", "dawn.exploit": true } }
```

### `GET /api/settings/policy`
The effective policy, not the stored one:
`{"enforced":true,"unrestricted":false,"allow":[...],"deny":[...],
"narrowing":[],"default_allow":[...],"default_deny":[...],"exploit_enabled":false}`

### `POST /api/settings/detect/<provider_id>`
Probe a provider for available models.
-> `{"provider_id","detected":true,"available_models":[...]}`

### `POST /api/settings/detect-all`
Probe every provider. -> map of provider_id -> result.

**Scope guard:** always on. A scan or swarm target must be wholly inside
`scope_allow` and must not match `scope_deny`; `scope_unrestricted` removes the
allow boundary but **never** the deny list. A scan body may carry `scope_narrow`,
which can only shrink the target, never widen it. `dawn.exploit` gates every
exploit action (the `/api/exploit/*` surface and
`MetasploitService.run_exploit`). Both `scope_unrestricted` and `dawn.exploit` are
operator settings, changed through this page/route or Dawn's UI - no scan
parameter, agent action or run can set them. Every change to them and every
scan's effective scope is written to the audit log.

---

## 12. Audit trail

| Endpoint | Notes |
|---|---|
| `GET /api/audit?limit=200&day=YYYY-MM-DD` | `{"entries":[...],"status":{...}}` |
| `GET /api/audit/status` | `{"files","entries","dir"}` |

Entry: `{"ts","iso","actor","action","target", ...context}`.
Actions include `scan_start`, `exploit_attempt`, `session_opened`,
`post_exploit_command`, `campaign_start`, `campaign_end`, `kudos`, `scope_block`.

---

## 13. Error handling

| Status | Meaning |
|---|---|
| 400 | Malformed request / missing field |
| 403 | Blocked by scope guard |
| 404 | Unknown scan / campaign / report |
| 503 | Metasploit RPC unavailable |

All errors: `{"error": "human readable reason"}`.

## 14. Conventions

- Times are Unix epoch seconds (floats) unless the field ends in `_str`/`date`.
- `scan_id` and `campaign_id` are UUID strings.
- Empty lists are `[]`, never `null`.
- Long-poll friendly: `since=<last_message_id>` on `/api/swarm/status`.

## 15. Deployment notes

- **Run with a single process.** Campaign/bot state is held in-process
  (`SwarmOrchestrator`), so the Flask reloader is disabled
  (`use_reloader=False`). If you scale this behind Gunicorn, use **one worker**
  or move campaign state to Redis first — otherwise polling requests may hit a
  worker that never saw the campaign.
- **Threaded server is on**, so long scans do not block API calls.
- `FLASK_DEBUG=1` enables debug mode (reloader stays off regardless).
- **CVE/KEV feed refresh now runs in the background** (default every 6 hours),
  so common vulnerability lookups stay warm even when nobody is actively
  querying CVE endpoints.
  - `CVE_REFRESH_ENABLED=true|false` (default `true`)
  - `CVE_REFRESH_INTERVAL_SEC` (default `21600`)
  - `CVE_REFRESH_INITIAL_DELAY_SEC` (default `45`)
  - `CVE_REFRESH_KEYWORDS` (default `php2shell,php,wordpress,apache,nginx,openssl`)
  - `CVE_REFRESH_RECENT_DAYS` (default `7`)
  - `CVE_REFRESH_LIMIT` (default `20`)
- **LHOST matters.** `/api/hud` does not report it, but `/api/swarm/start`
  returns `lhost`. If it resolves to a Docker-internal address
  (e.g. `192.168.65.254`), reverse shells cannot reach it — set `scan.lhost`
  to the Docker host's LAN IP and publish `scan.lport_range_start` ..
  `+lport_range_size` on the metasploit container.
- Dawn listens on loopback port `5000` inside the DebbieBot container and is not
  published as a LAN/router port. Use DebbieBot's HTTPS `/dawnui` proxy instead.

## 16. Remote callback agents

The Windows client is `agent/Sally.ps1` (Windows PowerShell 5.1); the Python
standard-library client `agent/dawn_agent.py` remains available for other
platforms. Both make outbound HTTPS requests to Dawn; the remote device needs no
inbound port or router port-forward. For remote access, put the device on the
same Tailscale network and use the private HTTPS/Tailscale URL configured for
this deployment; do not use the sidecar's plain HTTP `:5000` address or a raw IP
without a matching trusted certificate.

### Reach a remote LAN through an Android subnet router

The Android Tailscale app can advertise the Wi-Fi LAN as a subnet route; it is
the Tailscale VPN service that forwards packets, not DebbieTerm itself. On the
Android device, add the authorized LAN CIDR under **Settings → Subnet routing**,
then approve that route in the Tailscale admin console. DebbieBot's Linux
Tailscale node must accept subnet routes (`tailscale set --accept-routes=true`).
Dawn runs inside the same DebbieBot network namespace, so its Nmap requests then
follow that approved route while Dawn retains its normal scan/report pipeline.
Use a specific, non-overlapping site subnet; the Android router should stay
powered and connected while it is advertising the route. The current tailnet-only
Dawn UI is `https://your-host.tailnet.ts.net:8443/dawnui`; it needs no
public router port-forward.

### Pair a PC from Dawn's web UI

Open Dawn through HTTPS, then open the **Agents** tab while signed in, download
`Sally.ps1`, and generate a one-use pairing code. The code expires after five
minutes and is invalidated by a Dawn worker restart. For the easiest setup, run
the script directly in a visible Windows PowerShell 5.1 terminal; Sally prompts
for the pairing code and pre-fills the standard HTTPS URL. The optional generated
command sets `DAWN_URL` and the code for you. It also unblocks the downloaded
script and sets execution policy to Bypass for that PowerShell process only; it
does not modify persistent policy. Sally needs no Python installation.
If Nmap is missing, Sally asks
before downloading the signed installer from `nmap.org`; installation and any
Npcap/admin prompts remain interactive. Sally bundles neither Nmap nor its
probe database and installs no service or startup persistence. Continuous mode
opens a dark live dashboard with the activity stream, progress stage, and parsed
hosts/services; `-NoGui` keeps console-only mode and `-DebugLog` writes a local
diagnostic log under `%LOCALAPPDATA%\DawnAgent` (rotated at 2 MiB). The Agents
tab's separate activity list tracks recent jobs; completed findings can be
explicitly dispatched to the swarm, which posts bot and Dawn messages in Comms.

Sally uses the pairing code only for enrollment; Dawn returns a random
agent-scoped token and stores only its SHA-256 hash. Sally saves the id/token in
`%LOCALAPPDATA%\DawnAgent\credentials.json` with an ACL restricted to the
current Windows account and SYSTEM. It does not save the pairing code. The
Python client remains available from `GET /api/agent/download` and stores its
credentials in `~/.dawn_agent_credentials.json` (mode 0600 on POSIX).
Append `-Once` to Dawn's PowerShell command for a one-poll enrollment check;
without it Sally continues polling in the foreground until Ctrl+C.

Scan targets are operator-managed; authorize every target before submission.
Sally resolves hostnames to IPv4, caps jobs at 4094 hosts, and accepts only
Dawn's fixed Nmap scan profiles. Both clients run in the foreground and do not
install a service, hide themselves, or persist across reboot. Stop Sally with
its GUI Stop button (or Ctrl+C in console mode); revoke with
`DELETE /api/agent/<agent_id>` through an authenticated session.

If a saved scoped token is rejected, provide a fresh pairing code or bootstrap
API key. The authenticated bootstrap path can rotate the token for an existing
agent id; the old token is invalidated. A valid agent token continues to perform
heartbeat without rotating credentials.

### Agent endpoints

- `POST /api/agent/register` — bootstrap with `x-api-key` through `/dawnui`, or
  `X-Agent-Pairing`, or heartbeat an existing id using `X-Agent-Token`. A new
  bootstrap response returns `agent_token` once. Set `rotate_token:true` only
  on an authenticated bootstrap request when recovering an existing agent.
- `POST /api/agent/pairing` — administrator-session or global owner-key access; returns a
  one-time pairing code valid for five minutes.
- `GET /api/agent/download/sally` — administrator-session or global owner-key access;
  downloads the standalone Sally PowerShell client.
- `GET /api/agent/download` — administrator-session or global owner-key access;
  downloads the Python client.
- `GET /api/agent/list` — administrator-session or global owner-key access; lists online
  state but never exposes token hashes.
- `GET /api/agent/jobs` — administrator-session or global owner-key access; lists recent
  agent jobs and safe result summaries without raw Nmap output or credentials.
- `GET /api/agent/<agent_id>/jobs?wait=20` — long-poll using that agent's
  `X-Agent-Token`.
- `POST /api/agent/<agent_id>/jobs/<job_id>` — submit Nmap result with the same
  scoped token.
- `DELETE /api/agent/<agent_id>` — revoke an agent using owner/session access
  or that agent's own token.

Manual enrollment is still supported with the bootstrap key supplied via the
`DAWN_API_KEY` environment variable; remove it after enrollment. Example:

```sh
DAWN_URL=https://dawn.tailnet.example/dawnui DAWN_API_KEY='<bootstrap-key>' \
  python3 agent/dawn_agent.py --name remote-lab
```

To delegate a scan, set `via_agent` to the registered agent id or name on the
normal `POST /api/scan` request. Scan targets are operator-managed; the agent
accepts only approved Nmap profiles and never invokes a shell. Remote
delegation moves Nmap execution to the PC; Dawn's AI/report pipeline remains on
the server, and the current Metasploit phase runs from the server network rather
than pivoting through the PC. Only use it on systems and networks for which you
have explicit authorization.
