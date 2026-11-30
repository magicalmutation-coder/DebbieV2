import json
import os
import threading
import logging

from flask import Blueprint, current_app, jsonify, request

from app.services.swarm import SwarmOrchestrator
from app.services.ai_service import AIAnalyzer
from app.services.settings_manager import SettingsManager
from app.services.scope_guard import ScopeGuard
from app.services.audit_log import AuditLog
from app.services.policy import exploit_enabled
from app.services.rag_service import RagService
from app.services.dawn_agent import DawnAgent
from app.services.nmap_service import NmapRunner
from app.storage import PersistenceReader, PersistenceWriter

logger = logging.getLogger(__name__)

swarm_bp = Blueprint("swarm", __name__)


def _json_body():
    """Parse a JSON request body without consuming the WSGI stream irrecoverably.

    The raw bytes are read once with caching enabled, so callers that need the
    body again (or a fallback parse) still get it. Tolerates a missing or
    wrong Content-Type by falling back to a manual json.loads on the raw text.
    """
    data = request.get_json(silent=True)
    if isinstance(data, dict) and data:
        return data
    raw = request.get_data(cache=True, as_text=True) or ""
    if raw:
        try:
            parsed = json.loads(raw)
            if isinstance(parsed, dict):
                return parsed
        except Exception:
            pass
    return {}


_orchestrator = None
_orchestrator_lock = threading.Lock()
_discovery_status = {}
_discovery_log = {}
_board_handles = {}


def _board_for(campaign_id, data_dir=None):
    """A ChatBoard handle for a campaign, created on first use.

    Must not depend on an app context: discovery runs in a bare thread.
    """
    from app.services.chat_board import ChatBoard
    if campaign_id not in _board_handles:
        if data_dir is None:
            data_dir = current_app.config["DATA_DIR"]
        _board_handles[campaign_id] = ChatBoard(data_dir, campaign_id)
    return _board_handles[campaign_id]


def _discovery_add(campaign_id, message, kind="info", data_dir=None):
    """Append a line to a campaign's discovery log AND the comms board."""
    import time as _t
    log = _discovery_log.setdefault(campaign_id, [])
    log.append({"ts": _t.time(), "text": message, "kind": kind})
    if len(log) > 500:
        del log[:-400]
    _discovery_status[campaign_id] = message
    # Mirror onto the persistent comms board so the campaign has a visible history
    try:
        _board_for(campaign_id, data_dir).post("Dawn", kind, message, {"phase": "discovery"})
    except Exception as e:
        logger.warning(f"Board post failed during discovery: {e}")


def _get_orchestrator(data_dir) -> SwarmOrchestrator:
    """Single shared orchestrator. Safe to call from request handlers and bare threads."""
    global _orchestrator
    if _orchestrator is not None:
        return _orchestrator
    with _orchestrator_lock:
        if _orchestrator is None:
            _orchestrator = SwarmOrchestrator(data_dir)
        return _orchestrator


def _load_findings(scan_id):
    reader = PersistenceReader(current_app.config["DATA_DIR"])
    report = reader.read(scan_id)
    if not report:
        return None
    return [f for f in report.get("findings", []) if "parse_error" not in f]


def _run_discovery(target, campaign_id, options, data_dir):
    """Background discovery then launch the swarm, streaming progress.

    `data_dir` is passed in explicitly: this runs in a bare thread with no
    Flask application context, so `current_app` is not available here.
    """
    try:
        _discovery_add(campaign_id, f"Dawn initialising campaign against {target}", data_dir=data_dir)
        writer = PersistenceWriter(data_dir)
        settings_manager = SettingsManager(data_dir)
        scan_config = settings_manager.get_scan_config()
        # A campaign discovers first and then exploits, so the target has to
        # pass the same policy a lone scan does.  Re-read here, in the thread:
        # the operator may have changed the boundary since the request.
        verdict = ScopeGuard(scan_config).check(target)
        if not verdict.get("allowed"):
            AuditLog(data_dir).record("policy", "scope_block", target=target,
                                      campaign_id=campaign_id, reason=verdict.get("reason"),
                                      route="/api/swarm/discovery")
            _discovery_add(campaign_id, f"BLOCKED by scope policy: {verdict.get('reason')}",
                           "alert", data_dir=data_dir)
            _discovery_status[campaign_id] = "blocked"
            return
        if not exploit_enabled(scan_config):
            AuditLog(data_dir).record("policy", "exploit_block", target=target,
                                      campaign_id=campaign_id, reason="exploitation disabled",
                                      route="/api/swarm/discovery")
            _discovery_add(campaign_id,
                           "BLOCKED: exploitation is disabled (dawn.exploit is off). "
                           "Only the operator can enable it in Dawn settings.",
                           "alert", data_dir=data_dir)
            _discovery_status[campaign_id] = "blocked"
            return
        timeout = int(scan_config.get("nmap_timeout", 900))
        runner = NmapRunner(writer, timeout=timeout)

        mode = options.get("mode", "intrusive")
        unpriv = ["--unprivileged"] if os.name == "nt" else []
        if mode == "passive":
            nmap_args = ["-sn", "-Pn", "-T4", "--max-retries", "1"] + unpriv + ["-oX", "-"]
        else:
            # Discovery only maps open services. --script=vuln here runs the
            # full vuln NSE set against every port and blows the 900s budget;
            # deep/vuln work belongs on the post-discovery deep scan path.
            nmap_args = ["-sV", "-sC", "-Pn", "-T4", "--max-retries", "1"] + unpriv + ["-oX", "-"]

        _discovery_add(campaign_id, f"Mode: {mode}", data_dir=data_dir)
        _discovery_add(campaign_id, f"nmap {' '.join(nmap_args)}", data_dir=data_dir)
        _discovery_add(campaign_id, f"Discovery timeout: {timeout}s — this is the quiet phase, hang tight", data_dir=data_dir)

        def progress(msg):
            _discovery_add(campaign_id, msg, data_dir=data_dir)

        result = runner.run_scan(target, {"options": nmap_args},
                                 scan_id=f"swarm-disc-{campaign_id}",
                                 progress_callback=progress)
        findings = [f for f in result.get("findings", []) if "parse_error" not in f]
        _discovery_add(campaign_id, f"Discovery complete: {len(findings)} finding(s)",
                       "success" if findings else "info", data_dir=data_dir)

        for f in findings[:20]:
            _discovery_add(campaign_id,
                           f"{f.get('port')}/{f.get('protocol','tcp')} {f.get('service','?')} "
                           f"{f.get('product','')} {f.get('version','')}".rstrip(),
                           "intel", data_dir=data_dir)

        # Live CVE enrichment so bots plan with real intel
        if findings and scan_config.get("use_web_cve", True):
            _discovery_add(campaign_id, "Querying live CVE intelligence (NVD + CISA KEV)...", data_dir=data_dir)
            try:
                from app.services.cve_service import CveService
                cve = CveService(data_dir, api_key=scan_config.get("nvd_api_key", ""),
                                 cache_hours=scan_config.get("cve_cache_hours", 24))
                cve.enrich_findings(findings)
                enriched = sum(1 for f in findings if f.get("live_cves"))
                _discovery_add(campaign_id, f"CVE intel attached to {enriched}/{len(findings)} finding(s)", "intel", data_dir=data_dir)
            except Exception as e:
                _discovery_add(campaign_id, f"CVE enrichment skipped: {e}", data_dir=data_dir)

        _discovery_add(campaign_id, "Assembling bot team...", "plan", data_dir=data_dir)
        if not findings:
            _discovery_add(campaign_id,
                           "No services discovered — nothing to attack. "
                           "Try 'intrusive' or 'full_infiltration' depth, or a different target.",
                           "alert", data_dir=data_dir)
            _discovery_status[campaign_id] = "no_services"
            return
        orch = _get_orchestrator(data_dir)
        launched = orch.start(target, findings, {**options, "scan_config": scan_config,
                                                 "board": _board_for(campaign_id, data_dir)})
        if launched.get("error"):
            _discovery_add(campaign_id, f"ERROR: {launched['error']}", "alert", data_dir=data_dir)
            _discovery_status[campaign_id] = "blocked"
            return
        _discovery_add(campaign_id, f"Swarm launched: {launched.get('bots', 0)} bot(s), "
                                    f"callback {launched.get('lhost')}", "success", data_dir=data_dir)
        _discovery_status[campaign_id] = "running"
    except Exception as e:
        logger.exception("Swarm discovery failed")
        _discovery_add(campaign_id, f"ERROR: {e}", "alert", data_dir=data_dir)


@swarm_bp.route("/swarm/start", methods=["POST"])
def swarm_start():
    data = _json_body()
    target = data.get("target")
    scan_id = data.get("scan_id")
    if not target and not scan_id:
        return jsonify({"error": "Provide 'target' or 'scan_id'"}), 400

    data_dir = current_app.config["DATA_DIR"]
    settings_manager = SettingsManager(data_dir)
    scan_config = settings_manager.get_scan_config()
    guard = ScopeGuard(scan_config)
    # A swarm is exploitation by definition.  Refuse before a campaign exists,
    # so the dashboard does not show a "discovering" campaign that can never act.
    if not exploit_enabled(scan_config):
        AuditLog(data_dir).record("policy", "exploit_block", target=str(target or ""),
                                  reason="exploitation disabled", route="/api/swarm/start")
        return jsonify({"error": "Exploitation is disabled. Only the operator can enable dawn.exploit in Dawn settings."}), 403
    rag = RagService(current_app.config.get("RAG_CORPUS_DIR", "/app/rag_corpus"))
    ai = AIAnalyzer(settings_manager, llm_timeout=scan_config.get("llm_timeout", 180),
                    rag_service=rag if scan_config.get("use_rag", True) else None)

    def _bounded_int(key, default, lo, hi):
        try:
            val = int(data.get(key, default))
        except (TypeError, ValueError):
            val = default
        return max(lo, min(hi, val))

    options = {
        # max_bots is the whole roster; bots_per_service is how many specialists
        # may work the same service. Assignment is round-robin, so the roster
        # spreads across the discovered services before anyone doubles up.
        "max_bots": _bounded_int("max_bots", 4, 1, 64),
        "bots_per_service": _bounded_int("bots_per_service", 1, 1, 8),
        "max_attempts": int(data.get("max_attempts", scan_config.get("max_playbook_attempts", 2) + 1)),
        "exploit_session_timeout": int(scan_config.get("exploit_session_timeout", 30)),
        "commander": bool(data.get("commander", True)),
        "nmap_timeout": scan_config.get("nmap_timeout", 900),
        "mode": data.get("mode", "intrusive"),
        "ai_analyzer": ai,
        "scan_config": scan_config,
    }

    orch = _get_orchestrator(data_dir)

    # Case 1: reuse an existing scan's findings
    if scan_id:
        findings = _load_findings(scan_id)
        if findings is None:
            return jsonify({"error": f"Scan {scan_id} not found"}), 404
        if not target:
            reader = PersistenceReader(data_dir)
            target = (reader.read(scan_id) or {}).get("target", "")
        verdict = guard.check(target)
        if not verdict.get("allowed"):
            AuditLog(data_dir).record("policy", "scope_block", target=str(target or ""),
                                      scan_id=scan_id, reason=verdict.get("reason"),
                                      route="/api/swarm/start")
            return jsonify({"error": f"Scope guard blocked target: {verdict.get('reason')}"}), 403
        result = orch.start(target, findings, options)
        result["source"] = f"scan:{scan_id}"
        # Record the campaign on the source report so the report renderer can
        # find and print the comms transcript for this scan.
        try:
            reader = PersistenceReader(data_dir)
            stored = reader.read(scan_id) or {}
            stored["campaign_id"] = result.get("campaign_id")
            PersistenceWriter(data_dir).write(scan_id, stored)
        except Exception as exc:
            logger.warning("Could not record campaign_id on scan %s: %s", scan_id, exc)
        return jsonify(result), 202

    # Case 2: discover first, then start
    verdict = guard.check(target)
    if not verdict.get("allowed"):
        AuditLog(data_dir).record("policy", "scope_block", target=str(target or ""),
                                  reason=verdict.get("reason"), route="/api/swarm/start")
        return jsonify({"error": f"Scope guard blocked target: {verdict.get('reason')}"}), 403
    import uuid
    campaign_id = str(uuid.uuid4())
    data_dir = current_app.config["DATA_DIR"]

    # Open the comms board immediately so the campaign has a visible home
    board = _board_for(campaign_id, data_dir)
    board.post("Dawn", "plan",
               f"Campaign {campaign_id[:8]} initialised against {target}.",
               {"phase": "init", "target": target, "mode": options.get("mode")})
    board.post("Dawn", "info",
               f"Reconnaissance first — dispatching discovery ({options.get('mode', 'intrusive')}).",
               {"phase": "discovery"})

    t = threading.Thread(target=_run_discovery, args=(target, campaign_id, options, data_dir), daemon=True)
    t.start()
    return jsonify({"campaign_id": campaign_id, "status": "discovering", "target": target,
                    "note": "Discovery running; poll /api/swarm/status/<id> for the live log"}), 202


@swarm_bp.route("/swarm/status/<campaign_id>", methods=["GET"])
def swarm_status(campaign_id):
    orch = _get_orchestrator(current_app.config["DATA_DIR"])
    since = int(request.args.get("since", "0"))
    status = orch.status(campaign_id, since=since)

    # Discovery phase: no orchestrator record yet, stream the discovery log
    if status is None:
        log = _discovery_log.get(campaign_id, [])
        messages = [
            {"id": i + 1, "ts": e["ts"], "bot_id": "dawn", "kind": e.get("kind", "info"),
             "text": e["text"], "data": {}}
            for i, e in enumerate(log)
        ]
        state = _discovery_status.get(campaign_id, "discovering")
        return jsonify({
            "campaign_id": campaign_id,
            "status": state,
            "phase": "discovery",
            "bots": [],
            "messages": [m for m in messages if m["id"] > since],
            "last_message_id": len(messages),
        })

    status["phase"] = "swarm" if status.get("bots") else "discovery"
    status["discovery"] = _discovery_status.get(campaign_id)
    if _discovery_status.get(campaign_id) == "no_services":
        status["status"] = "completed"
    # Prepend the discovery log so clients see the full story
    log = _discovery_log.get(campaign_id, [])
    if log and since == 0:
        prefix = [
            {"id": -(i + 1), "ts": e["ts"], "bot_id": "dawn", "kind": e.get("kind", "info"),
             "text": e["text"], "data": {"discovery": True}}
            for i, e in enumerate(log)
        ]
        status["messages"] = prefix + status.get("messages", [])
    return jsonify(status)


@swarm_bp.route("/swarm/stop/<campaign_id>", methods=["POST"])
def swarm_stop(campaign_id):
    orch = _get_orchestrator(current_app.config["DATA_DIR"])
    ok = orch.stop(campaign_id)
    return jsonify({"campaign_id": campaign_id, "stopped": ok})


@swarm_bp.route("/swarm/campaigns", methods=["GET"])
def swarm_campaigns():
    orch = _get_orchestrator(current_app.config["DATA_DIR"])
    return jsonify({"campaigns": orch.list_campaigns()})


@swarm_bp.route("/swarm/kudos", methods=["GET"])
def swarm_kudos():
    """All kudos awarded across campaigns."""
    orch = _get_orchestrator(current_app.config["DATA_DIR"])
    out = []
    for c in orch.list_campaigns():
        st = orch.status(c["campaign_id"])
        if st:
            for k in st.get("kudos", []):
                out.append({**k, "campaign_id": c["campaign_id"], "target": c["target"]})
    return jsonify({"kudos": out, "count": len(out)})


# ---------------- Dawn chat ----------------

_dawn = None
_dawn_lock = threading.Lock()


def _get_dawn():
    global _dawn
    with _dawn_lock:
        if _dawn is None:
            data_dir = current_app.config["DATA_DIR"]
            settings_manager = SettingsManager(data_dir)
            scan_config = settings_manager.get_scan_config()
            rag = RagService(current_app.config.get("RAG_CORPUS_DIR", "/app/rag_corpus"))
            ai = AIAnalyzer(settings_manager, llm_timeout=scan_config.get("llm_timeout", 180),
                            rag_service=rag if scan_config.get("use_rag", True) else None)
            _dawn = DawnAgent(data_dir, settings_manager, ai, _get_orchestrator(data_dir), rag)
        return _dawn


@swarm_bp.route("/dawn/history", methods=["GET"])
def dawn_history():
    return jsonify({"messages": _get_dawn().history()})


@swarm_bp.route("/dawn/chat", methods=["POST"])
def dawn_chat():
    data = _json_body()
    message = (data.get("message") or "").strip()
    if not message:
        return jsonify({"error": "Missing 'message'"}), 400
    try:
        return jsonify(_get_dawn().chat(message))
    except Exception as e:
        logger.exception("Dawn chat failed")
        return jsonify({"error": str(e)}), 500


@swarm_bp.route("/dawn/reset", methods=["POST"])
def dawn_reset():
    _get_dawn().reset()
    return jsonify({"reset": True})


@swarm_bp.route("/hud", methods=["GET"])
def hud():
    """Single call powering the dashboard header: model, token usage, swarm state."""
    data_dir = current_app.config["DATA_DIR"]
    settings_manager = SettingsManager(data_dir)
    settings = settings_manager.get()
    active = settings_manager.get_active_config()

    # Swarm summary
    orch = _get_orchestrator(data_dir)
    campaigns = orch.list_campaigns()
    running = [c for c in campaigns if c["status"] == "running"]
    compromised = []
    total_bots = 0
    for c in campaigns[-1:]:
        st = orch.status(c["campaign_id"])
        if st:
            compromised = st.get("compromised_ports", [])
            total_bots = len(st.get("bots", []))

    return jsonify({
        "app": "Dawn",
        "target": running[-1]["target"] if running else (campaigns[-1]["target"] if campaigns else None),
        "successes": len(compromised),
        "failures": _failure_count(data_dir),
        "kudos": _kudos_count(data_dir),
        "nodes": _node_count(data_dir),
        "running": len(running),
        "model": {
            "provider": active.get("provider_id"),
            "name": active.get("model") or "(none selected)",
            "base_url": active.get("base_url"),
            "detected": bool(settings.get("providers", {}).get(active.get("provider_id"), {}).get("detected")),
        },
        "tokens": _token_usage(data_dir),
        "playbooks": _playbook_stats(data_dir),
          "swarm": {
              "active_campaigns": len(running),
              "bots": total_bots,
              "compromised_ports": compromised,
              "last_campaign": campaigns[-1]["campaign_id"] if campaigns else None,
          },
          "weather": _weather_block(),
      })


def _weather_block():
    """Weather for the HUD. Soft-fails to None so the dashboard never breaks.

    The place follows the main app's `defaultLocation` setting, the same value
    the daily brief uses, so the HUD and the brief cannot disagree. Set
    DAWN_WEATHER_PLACE to override it for Dawn alone.
    """
    try:
        import os
        from app.services.weather import fetch_weather
        place = os.environ.get("DAWN_WEATHER_PLACE") or _default_location()
        return fetch_weather(place) if place else None
    except Exception:
        return None


def _default_location():
    """Read defaultLocation from the main app's settings, or None if unavailable."""
    try:
        import os
        import sqlite3
        # Not DEBBIEBOT_ROOT: in this container it is a Windows path (C:/Program Files/
        # Git/...) that does not exist on Linux. The volume mount is the real location.
        root = "/app/v1/DebbieBotv1"
        conn = sqlite3.connect(f"file:{root}/app-settings.db?mode=ro", uri=True, timeout=2)
        try:
            row = conn.execute("SELECT value FROM app_settings WHERE key=?", ("defaultLocation",)).fetchone()
        finally:
            conn.close()
        if not row:
            return None
        import json
        value = json.loads(row[0])
        return str(value).strip() or None
    except Exception:
        return None


def _failure_count(data_dir):
    try:
        from app.services.playbook_store import PlaybookStore
        st = PlaybookStore(data_dir).stats()
        return max(0, st.get("total_runs", 0) - st.get("total_successes", 0))
    except Exception:
        return 0


def _kudos_count(data_dir):
    try:
        import json as _json
        from pathlib import Path
        swarm_dir = Path(data_dir) / "swarm"
        n = 0
        for p in swarm_dir.glob("*.json"):
            try:
                msgs = _json.loads(p.read_text(encoding="utf-8")).get("messages", [])
                n += sum(1 for m in msgs if m.get("kind") == "kudos")
            except Exception:
                continue
        return n
    except Exception:
        return 0


def _node_count(data_dir):
    try:
        import json as _json
        from pathlib import Path
        n = 0
        for p in Path(data_dir).glob("*.json"):
            if p.stem in ("playbooks", "settings", "dawn_chat", "cve_cache", "kev_cache"):
                continue
            try:
                rep = _json.loads(p.read_text(encoding="utf-8"))
                n += len(set(f.get("host") for f in rep.get("findings", []) if f.get("host")))
            except Exception:
                continue
        return n
    except Exception:
        return 0


def _playbook_stats(data_dir):
    try:
        from app.services.playbook_store import PlaybookStore
        return PlaybookStore(data_dir).stats()
    except Exception:
        return {}


def _token_usage(data_dir):
    """Sum tokens reported by the LLM backend since the container started."""
    try:
        from app.services.token_counter import TokenCounter
        return TokenCounter(data_dir).snapshot()
    except Exception:
        return {"prompt": 0, "completion": 0, "total": 0, "calls": 0}


@swarm_bp.route("/dawn/capabilities", methods=["GET"])
def dawn_capabilities():
    """Machine-readable description so external agents can drive Dawn."""
    return jsonify({
        "agent": "Dawn",
        "role": "swarm commander",
        "endpoints": {
            "chat": "POST /api/dawn/chat  {message: string}",
            "history": "GET /api/dawn/history",
            "reset": "POST /api/dawn/reset",
            "capabilities": "GET /api/dawn/capabilities",
        },
        "actions": [
            {"name": "scan", "args": {"target": "ip/cidr", "mode": "passive|intrusive|full_infiltration"}},
            {"name": "swarm", "args": {"target": "ip", "max_bots": "int (1-64)", "bots_per_service": "int (1-8)"}},
            {"name": "stop_swarm", "args": {"campaign_id": "uuid"}},
            {"name": "status", "args": {}},
            {"name": "playbooks", "args": {}},
            {"name": "cve_watch", "args": {"keyword": "term (default php2shell)", "days": "int (1-90, default 14)", "limit": "int (1-30, default 12)"}},
        ],
        "swarm_endpoints": {
            "start": "POST /api/swarm/start {target|scan_id, max_bots (1-64), bots_per_service (1-8), max_attempts, commander}",
            "status": "GET  /api/swarm/status/<campaign_id>?since=<msg_id>",
            "stop": "POST /api/swarm/stop/<campaign_id>",
            "campaigns": "GET  /api/swarm/campaigns",
            "kudos": "GET  /api/swarm/kudos",
            "board_read": "GET  /api/swarm/board/<campaign_id>?since=<msg_id>",
            "board_post": "POST /api/swarm/board/<campaign_id> {text, kind, author}",
        },
        "chat_response_shape": {
            "reply": "string (Dawn's words)",
            "action": "object|null (what Dawn executed)",
            "action_result": "object|null (result of the action)",
            "history": "array of {role, text, ts}",
        },
    })


@swarm_bp.route("/swarm/board/<campaign_id>", methods=["GET"])
def swarm_board_read(campaign_id):
    """Read the swarm chat board (for external agents)."""
    orch = _get_orchestrator(current_app.config["DATA_DIR"])
    st = orch.status(campaign_id, since=0)
    if st is None:
        return jsonify({"error": "Unknown campaign"}), 404
    since = int(request.args.get("since", "0"))
    board = st.get("messages", [])
    return jsonify({
        "campaign_id": campaign_id,
        "status": st["status"],
        "messages": [m for m in board if m["id"] > since],
        "last_message_id": st.get("last_message_id", 0),
    })


@swarm_bp.route("/swarm/board/<campaign_id>/post", methods=["POST"])
def swarm_board_post(campaign_id):
    """Post a message into the swarm chat board (external agents can join the conversation)."""
    data = _json_body()
    text = (data.get("text") or "").strip()
    if not text:
        return jsonify({"error": "Missing 'text'"}), 400
    orch = _get_orchestrator(current_app.config["DATA_DIR"])
    st = orch.status(campaign_id, since=0)
    if st is None:
        return jsonify({"error": "Unknown campaign"}), 404
    # Access the board via a fresh handle on the same campaign file
    from app.services.chat_board import ChatBoard
    board = ChatBoard(current_app.config["DATA_DIR"], campaign_id)
    author = data.get("author", "external")
    kind = data.get("kind", "intel")
    msg = board.post(author, kind, text, {"external": True})
    return jsonify({"ok": True, "message": msg})


@swarm_bp.route("/swarm/board/latest", methods=["GET"])
def swarm_board_latest():
    """Latest campaign's board — convenience for external agents."""
    orch = _get_orchestrator(current_app.config["DATA_DIR"])
    camps = orch.list_campaigns()
    if not camps:
        return jsonify({"messages": [], "campaign_id": None})
    cid = camps[-1]["campaign_id"]
    st = orch.status(cid, since=0)
    return jsonify({"campaign_id": cid, "status": st["status"],
                    "messages": st.get("messages", []), "last_message_id": st.get("last_message_id", 0)})
