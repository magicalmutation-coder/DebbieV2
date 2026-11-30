from flask import Blueprint, current_app, jsonify, request

from app.services.audit_log import AuditLog
from app.services.metasploit_service import MetasploitService
from app.services.scope_guard import ScopeGuard
from app.services.settings_manager import SettingsManager
from app.services.policy import exploit_enabled
from app.storage import PersistenceReader, PersistenceWriter

ctf_bp = Blueprint("ctf", __name__)


@ctf_bp.route("/ctf/hunt-flags", methods=["POST"])
def hunt_flags():
    """Hunt for flags inside every live session of a completed CTF run."""
    data = request.get_json(silent=True) or {}
    scan_id = str(data.get("scan_id") or "").strip()
    if not scan_id:
        return jsonify({"error": "scan_id is required"}), 400

    reader = PersistenceReader(current_app.config["DATA_DIR"])
    report = reader.read(scan_id)
    if report is None:
        return jsonify({"error": f"Report {scan_id} not found"}), 404

    scan_config = SettingsManager(current_app.config["DATA_DIR"]).get_scan_config()
    if not exploit_enabled(scan_config):
        AuditLog(current_app.config["DATA_DIR"]).record(
            "policy", "exploit_block", target=str(report.get("target") or ""),
            scan_id=scan_id, reason="exploitation disabled", route="ctf_flag_hunt")
        return jsonify({"error": "Exploitation is disabled. Only the operator can enable dawn.exploit in Dawn settings."}), 403
    guard = ScopeGuard(scan_config)

    msf = MetasploitService(session_timeout=scan_config.get("exploit_session_timeout", 30))
    if not msf.is_available():
        return jsonify({"error": "Metasploit RPC is not available."}), 503

    live_ids = {str(s.get("id")) for s in msf.get_sessions()}
    sessions = report.get("exploit_sessions") or []
    flags = report.get("ctf_flags") or []
    seen = {(str(f.get("host", "")), str(f.get("path", ""))) for f in flags}
    captured = 0
    sessions_checked = 0
    skipped = []

    for session in sessions:
        sid = str(session.get("session_id") or "")
        if not sid or sid not in live_ids:
            skipped.append({"session_id": sid, "reason": "not_live"})
            continue
        host = str(session.get("host", ""))
        verdict = guard.check(host) if host else {"allowed": False, "reason": "no host"}
        if not verdict.get("allowed"):
            skipped.append({"session_id": sid, "reason": "out_of_scope"})
            continue
        sessions_checked += 1
        for flag in msf.capture_flags(sid, host=host):
            key = (str(flag.get("host", "")), str(flag.get("path", "")))
            if key not in seen:
                seen.add(key)
                flags.append(flag)
                captured += 1

    report["ctf_flags"] = flags
    PersistenceWriter(current_app.config["DATA_DIR"]).write(scan_id, report)
    AuditLog(current_app.config["DATA_DIR"]).record(
        "operator", "ctf_flag_hunt", target=report.get("target", ""),
        scan_id=scan_id, captured=captured, sessions_checked=sessions_checked)

    return jsonify({
        "scan_id": scan_id,
        "flags": flags,
        "captured": captured,
        "sessions_checked": sessions_checked,
        "skipped": skipped,
    }), 200
