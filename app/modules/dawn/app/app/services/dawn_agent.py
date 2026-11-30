import json
import os
import time
import threading
import logging
from pathlib import Path
from typing import Any, Dict, List, Optional

from app.services.ai_service import AIAnalyzer
from app.services.personas import DAWN

logger = logging.getLogger(__name__)

# Base URL Dawn uses to call its OWN REST API (self-dispatch for actions).
# Must track the port the server actually binds, so override with DAWN_BASE_URL
# or PORT when embedding (the DebbieBot container runs Dawn on a non-default port).
_SELF_BASE_URL = os.environ.get("DAWN_BASE_URL") or (
    "http://127.0.0.1:" + os.environ.get("PORT", "5000")
)

DAWN_SYSTEM = """You are Dawn, commander of an autonomous penetration-testing swarm.

Personality: calm, strategic, dry wit, quietly proud of your team. You speak in
short, confident sentences. You sometimes use a wry aside.

You can see live system context (provided each turn) and you command specialist
bots who go by hacker handles, grouped by service family and with a crew of
colleagues per family (Vex/Nyx/Jinx on web, Rook/Bishop/Castle on SMB,
Cipher/Enigma/Crypt on SSH, Glitch/Static/Noise on FTP, and so on).

You can perform real actions by replying with a JSON block. Allowed actions:
  {"action": "scan",        "target": "<ip/cidr>", "mode": "passive|intrusive|full_infiltration"}
  {"action": "swarm",       "target": "<ip>", "max_bots": 4}
  {"action": "stop_swarm",  "campaign_id": "<id>"}
  {"action": "status"}
  {"action": "playbooks"}
  {"action": "cve_watch",   "keyword": "<term>", "days": 7}
  {"action": "none"}

Rules:
- If the operator asks a question, answer in plain text and set action to null.
- If the operator asks you to DO something, you MUST set action and your reply must confirm the action you are taking.
- Use the key "action" inside the action object (not "type" or "name").
- Never invent results; only report what the context shows.
- You cannot change the scope allow/deny lists, turn Unrestricted on or off, or enable exploitation. If asked, say the operator must use the Dawn settings page; do not claim you did it.
- Keep replies under 120 words unless asked for detail.

Respond in JSON only:
{"reply": "<what you say to the operator>", "action": {"action": "scan", ...} or null}
"""


class DawnAgent:
    """Conversational controller for the swarm commander."""

    def __init__(self, data_dir, settings_manager, ai_analyzer: AIAnalyzer,
                 orchestrator=None, rag_service=None):
        self.data_dir = Path(data_dir)
        self.settings_manager = settings_manager
        self.ai = ai_analyzer
        self.orchestrator = orchestrator
        self.rag = rag_service
        self.path = self.data_dir / "dawn_chat.json"
        self._lock = threading.Lock()
        self._history: List[Dict[str, Any]] = self._load()

    # ---------- persistence ----------

    def _load(self) -> List[Dict[str, Any]]:
        if self.path.exists():
            try:
                return json.loads(self.path.read_text(encoding="utf-8")).get("messages", [])
            except Exception:
                return []
        return []

    def _save(self):
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            self.path.write_text(json.dumps({"messages": self._history[-200:]}, indent=2), encoding="utf-8")
        except Exception as e:
            logger.error(f"Dawn chat save failed: {e}")

    def history(self) -> List[Dict[str, Any]]:
        with self._lock:
            return list(self._history)

    def reset(self):
        with self._lock:
            self._history = []
            self._save()

    # ---------- context ----------

    def _context(self) -> str:
        parts = []
        try:
            scan_cfg = self.settings_manager.get_scan_config()
            parts.append(f"Scope: {'UNRESTRICTED' if scan_cfg.get('scope_unrestricted') else 'allowlist'} "
                         f"allow={scan_cfg.get('scope_allow') or 'none'} "
                         f"deny={scan_cfg.get('scope_deny') or 'none'} (deny always wins)")
            parts.append(f"Exploitation: {'enabled' if scan_cfg.get('dawn.exploit') else 'disabled (operator only)'}  "
                         f"Auto-exploit: {scan_cfg.get('auto_exploit')}  LHOST: {scan_cfg.get('lhost') or 'auto'}")
        except Exception:
            pass
        try:
            from app.services.playbook_store import PlaybookStore
            st = PlaybookStore(self.data_dir).stats()
            parts.append(f"Playbooks: {st['playbooks']} ({st['seeds']} seeds, {st['learned']} learned), "
                         f"success rate {st['overall_success_rate']}")
        except Exception:
            pass
        if self.orchestrator:
            try:
                camps = self.orchestrator.list_campaigns()
                if camps:
                    live = [c for c in camps if c["status"] == "running"]
                    parts.append("Campaigns: " + "; ".join(
                        f"{c['campaign_id'][:8]} target={c['target']} status={c['status']} "
                        f"bots={c['bots']} compromised={c['compromised_ports']}" for c in camps[-4:]))
                    if live:
                        parts.append(f"Active campaign id: {live[-1]['campaign_id']}")
                else:
                    parts.append("No swarm campaigns yet.")
            except Exception:
                pass
        try:
            from app.services.report import list_reports
        except Exception:
            pass
        return "\n".join(parts) if parts else "No context available."

    # ---------- chat ----------

    def chat(self, message: str) -> Dict[str, Any]:
        with self._lock:
            self._history.append({"role": "user", "text": message, "ts": time.time()})
            self._save()

        context = self._context()
        convo = "\n".join(f"{m['role']}: {m['text']}" for m in self._history[-10:])
        prompt = f"""LIVE CONTEXT:
{context}

CONVERSATION:
{convo}

Reply as Dawn in JSON: {{"reply": "...", "action": null or {{...}}}}"""

        # Use the LLM whenever a base_url is configured. Local Ollama/LM Studio
        # used to be skipped to avoid 180s hangs when nothing was listening —
        # but a short timeout + fallback covers that, and skipping meant Dawn
        # never used the abliterated model for chat.
        cfg = self.ai._get_config() if self.ai else {}
        base_url = (cfg or {}).get("base_url", "")
        skip_llm = not base_url

        # Explicit operational commands should not wait for an LLM round-trip.
        # This also makes scan/status/playbook requests reliable when the model
        # is slow or returns conversational text instead of the action schema.
        action = self._normalize_action(self._fallback_action(message))
        reply_text = self._fallback(message) if action else None
        if not action and not skip_llm and self.ai:
            try:
                old_timeout = getattr(self.ai, "llm_timeout", None)
                self.ai.llm_timeout = min(int(old_timeout or 180), 45)
                try:
                    raw = self.ai._call_llm(prompt, self.ai._get_config(), max_tokens=700)
                finally:
                    if old_timeout is not None:
                        self.ai.llm_timeout = old_timeout
                if raw:
                    reply_text, action = self._parse(raw)
                    action = self._normalize_action(action)
            except Exception:
                pass  # fall through to deterministic response

        # If the model omitted an action, still honor explicit operator commands.
        if not action:
            action = self._normalize_action(self._fallback_action(message))

        if reply_text is None or not str(reply_text).strip():
            reply_text = self._fallback(message)

        # Normalize the action key so downstream code and the UI agree
        if isinstance(action, dict):
            kind = action.get("action") or action.get("type") or action.get("name")
            if isinstance(kind, str):
                action = {**action, "action": kind.strip().lower()}

        result_action = self._execute(action, message) if action else None

        # Make confirmations deterministic so they always reflect what actually happened
        if action and action.get("action") not in (None, "none"):
            reply_text = self._confirm(action, result_action, reply_text)

        with self._lock:
            self._history.append({"role": "dawn", "text": reply_text, "ts": time.time(),
                                  "action": action, "action_result": result_action})
            self._save()

        return {"reply": reply_text, "action": action, "action_result": result_action,
                "history": list(self._history[-40:])}

    def _confirm(self, action: Dict[str, Any], result: Optional[Dict[str, Any]], reply: str) -> str:
        kind = action.get("action")
        ok = bool((result or {}).get("ok"))
        if not ok:
            err = (result or {}).get("error", "unknown error")
            return f"That didn't work — {err}."
        if kind == "scan":
            return (f"Understood. Launching a {action.get('mode', 'intrusive')} scan on "
                    f"{action.get('target')} now. Scan id {str((result or {}).get('scan_id', ''))[:8]}. "
                    f"I'll report back when the team has something.")
        if kind == "swarm":
            campaign_id = (result or {}).get("campaign_id")
            if campaign_id:
                return (f"Campaign {str(campaign_id)[:8]} is live on {action.get('target')} with "
                        f"{int((result or {}).get('bots') or 0)} specialist bot(s). Follow it in the Live Console.")
            return f"The swarm could not start for {action.get('target')}."
        if kind == "stop_swarm":
            cid = (result or {}).get("campaign_id") or action.get("campaign_id")
            return "Standing the team down." if not cid else f"Campaign {str(cid)[:8]} stopped."
        if kind == "status":
            return (result or {}).get("context", reply)
        if kind == "playbooks":
            st = (result or {}).get("stats", {})
            return (f"Playbook memory: {st.get('playbooks', 0)} total "
                    f"({st.get('seeds', 0)} seeds, {st.get('learned', 0)} learned), "
                    f"overall success rate {st.get('overall_success_rate', 0)}.")
        if kind == "cve_watch":
            kw = (result or {}).get("keyword") or action.get("keyword") or "php2shell"
            count = int((result or {}).get("count") or 0)
            kev = int((result or {}).get("kev_hits") or 0)
            if count <= 0:
                return f"No recent CVEs found for '{kw}'."
            top = ((result or {}).get("results") or [])[:3]
            ids = ", ".join(str(x.get("id") or "").strip() for x in top if x.get("id"))
            if ids:
                return f"CVE watch for '{kw}': {count} hits ({kev} KEV). Top: {ids}."
            return f"CVE watch for '{kw}': {count} hits ({kev} KEV)."
        return reply

    def _parse(self, raw: str):
        cleaned = raw.strip()
        if cleaned.startswith("```"):
            cleaned = cleaned.split("\n", 1)[1]
            if cleaned.endswith("```"):
                cleaned = cleaned[:-3]
        try:
            data = json.loads(cleaned)
            return data.get("reply", ""), data.get("action")
        except Exception:
            pass
        # Model wrapped JSON in prose — pull out the first {...} block
        import re
        m = re.search(r"\{.*\}", cleaned, re.DOTALL)
        if m:
            try:
                data = json.loads(m.group(0))
                return data.get("reply", cleaned[:800]), data.get("action")
            except Exception:
                pass
        return cleaned[:800], None

    def _fallback(self, message: str) -> str:
        m = message.lower()
        # Phrase-based, not bare "how": "how are you" is small talk, not a
        # request for the operational status dump.
        if any(w in m for w in ("status", "report", "how are we", "how's the", "how is the", "progress")):
            return self._context()
        if "playbook" in m:
            return "Playbook memory is listed above; say the word and I'll pull the detail."
        return "Understood. Give me a target and a mode and I'll get the team moving."

    def _normalize_action(self, action):
        """Return a canonical action dict, or None if unrecognizable."""
        if not isinstance(action, dict):
            return None
        KNOWN = {"scan", "swarm", "stop_swarm", "status", "playbooks", "cve_watch", "none"}
        kind = action.get("action") or action.get("type") or action.get("name") or action.get("method")
        if isinstance(kind, str):
            kind = kind.strip().lower()
            if kind in ("intrusive_scan", "scan_intrusive", "portscan", "port_scan", "run_scan"):
                kind = "scan"
            if kind in ("launch_swarm", "start_swarm"):
                kind = "swarm"
            if kind in ("cve", "cves", "vuln", "vulns", "vulnerability", "vulnerabilities", "kev"):
                kind = "cve_watch"
        if kind not in KNOWN:
            return None
        return {**action, "action": kind}

    def _fallback_action(self, message: str) -> Optional[Dict[str, Any]]:
        m = message.lower()
        import re
        if re.search(r"\b(?:don't|do not|never|avoid|cancel)\b.{0,40}\b(?:scan|sweep|recon)\b", m):
            return None
        ip = re.search(r"(\d{1,3}(?:\.\d{1,3}){3}(?:/\d{1,2})?)", message)
        wants_scan = any(w in m for w in ("scan", "sweep", "enumerate", "recon", "service detection", "port scan", "version scan"))
        if wants_scan and ip:
            mode = "full_infiltration" if any(w in m for w in ("full", "deep", "infiltration")) else (
                "intrusive" if any(w in m for w in ("intrusive", "service", "port", "version", "vuln")) else "passive"
            )
            return {"action": "scan", "target": ip.group(1), "mode": mode}
        if any(w in m for w in ("swarm", "bots", "team")) and ip:
            return {"action": "swarm", "target": ip.group(1), "max_bots": 4}
        if "stop" in m and any(w in m for w in ("swarm", "campaign", "bots")):
            return {"action": "stop_swarm", "campaign_id": None}
        if any(w in m for w in ("status", "how are we", "progress")):
            return {"action": "status"}
        if "playbook" in m:
            return {"action": "playbooks"}
        if any(w in m for w in ("cve", "kev", "vulnerability", "vulnerabilities", "php2shell")):
            import re
            kw = ""
            cm = re.search(r"\b(cve-\d{4}-\d{4,7})\b", m)
            if cm:
                kw = cm.group(1).upper()
            elif "php2shell" in m:
                kw = "php2shell"
            return {"action": "cve_watch", "keyword": kw or "php2shell", "days": 14}
        return None

    # ---------- action execution ----------

    def _execute(self, action: Dict[str, Any], original: str) -> Dict[str, Any]:
        if not isinstance(action, dict):
            return {"ok": False, "error": "malformed action"}
        # Models sometimes use 'type' or 'name' instead of 'action'
        kind = action.get("action") or action.get("type") or action.get("name")
        if isinstance(kind, str):
            kind = kind.strip().lower()
        try:
            if kind == "scan":
                import urllib.request as ur
                target = action.get("target")
                mode = action.get("mode", "intrusive")
                data = json.dumps({"target": target, "mode": mode}).encode()
                req = ur.Request(_SELF_BASE_URL + "/api/scan", data=data,
                                 headers={"Content-Type": "application/json"})
                resp = json.loads(ur.urlopen(req, timeout=15).read())
                return {"ok": True, "scan_id": resp.get("scan_id"), "target": target, "mode": mode}
            if kind == "swarm":
                if not self.orchestrator:
                    return {"ok": False, "error": "orchestrator unavailable"}
                target = str(action.get("target") or "").strip()
                if not target:
                    return {"ok": False, "error": "target required"}
                from app.storage import PersistenceReader
                reader = PersistenceReader(self.data_dir)
                chosen = None
                for report_id in reversed(reader.list_reports()):
                    report = reader.read(report_id) or {}
                    if str(report.get("target") or "").strip().lower() == target.lower():
                        chosen = report
                        break
                if not chosen:
                    return {"ok": False, "error": "no completed Dawn report for that target; scan it first"}
                findings = [finding for finding in (chosen.get("findings") or [])
                            if isinstance(finding, dict) and finding.get("state") == "open" and finding.get("port")]
                if not findings:
                    return {"ok": False, "error": "the latest report has no open services to assign to the swarm"}
                scan_config = self.settings_manager.get_scan_config() if self.settings_manager else {}
                result = self.orchestrator.start(target, findings, {
                    "scan_config": scan_config,
                    "max_bots": max(1, min(12, int(action.get("max_bots") or 4))),
                    "max_attempts": max(1, min(6, int(action.get("max_attempts") or 3))),
                    "commander": True,
                })
                return {"ok": True, "campaign_id": result.get("campaign_id"),
                        "target": target, "bots": result.get("bots", 0)}
            if kind == "stop_swarm":
                if not self.orchestrator:
                    return {"ok": False, "error": "orchestrator unavailable"}
                campaign_id = action.get("campaign_id")
                if not campaign_id:
                    active = [campaign for campaign in self.orchestrator.list_campaigns()
                              if campaign.get("status") in ("running", "discovering")]
                    if active:
                        campaign_id = active[-1].get("campaign_id")
                if not campaign_id:
                    return {"ok": False, "error": "no active campaign"}
                return {"ok": bool(self.orchestrator.stop(campaign_id)), "campaign_id": campaign_id}
            if kind == "status":
                return {"ok": True, "context": self._context()}
            if kind == "playbooks":
                from app.services.playbook_store import PlaybookStore
                return {"ok": True, "stats": PlaybookStore(self.data_dir).stats()}
            if kind == "cve_watch":
                import urllib.parse as up
                import urllib.request as ur
                keyword = str(action.get("keyword") or action.get("query") or "php2shell").strip()
                days = int(action.get("days") or 14)
                days = max(1, min(90, days))
                limit = int(action.get("limit") or 12)
                limit = max(1, min(30, limit))

                def _get_json(path):
                    req = ur.Request(_SELF_BASE_URL + path)
                    return json.loads(ur.urlopen(req, timeout=20).read())

                recent = _get_json("/api/cve/recent?days=" + str(days) + "&keyword=" + up.quote(keyword) + "&limit=" + str(limit))
                results = list((recent or {}).get("results") or [])
                if not results:
                    found = _get_json("/api/cve/search?q=" + up.quote(keyword) + "&limit=" + str(limit))
                    results = list((found or {}).get("results") or [])

                results.sort(key=lambda c: (not bool(c.get("kev")), -(c.get("score") or 0)))
                out = []
                for c in results[:limit]:
                    out.append({
                        "id": c.get("id"),
                        "severity": c.get("severity"),
                        "score": c.get("score"),
                        "published": c.get("published"),
                        "kev": bool(c.get("kev")),
                        "description": (c.get("description") or "")[:220],
                    })
                kev_hits = sum(1 for c in out if c.get("kev"))
                return {
                    "ok": True,
                    "keyword": keyword,
                    "days": days,
                    "count": len(out),
                    "kev_hits": kev_hits,
                    "results": out,
                }
            return {"ok": True, "action": "none"}
        except Exception as e:
            logger.error(f"Dawn action failed: {e}")
            return {"ok": False, "error": str(e)}
