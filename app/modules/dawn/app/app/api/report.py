import time

from flask import Blueprint, current_app, jsonify, request
from datetime import datetime

from app.storage import PersistenceReader, PersistenceWriter
from app.services.scan_diff import diff_findings, find_previous_scan
from app.services.audit_log import AuditLog
from app.services.metasploit_service import MetasploitService
from app.services.net_utils import allocate_lport, get_lhost
from app.services.scope_guard import ScopeGuard
from app.services.settings_manager import SettingsManager
from app.services.policy import exploit_enabled

report_bp = Blueprint("report", __name__)


@report_bp.route("/reports", methods=["GET"])
def list_reports():
    reader = PersistenceReader(current_app.config["DATA_DIR"])
    ids = reader.list_reports()
    reports = []
    for scan_id in ids:
        data = reader.read(scan_id)
        if data:
            started = data.get("started_at", 0)
            reports.append({
                "scan_id": scan_id,
                "target": data.get("target", "unknown"),
                "mode": data.get("mode", "unknown"),
                "status": data.get("status", "unknown"),
                "started_at": started,
                "date": datetime.fromtimestamp(started).strftime("%Y-%m-%d %H:%M") if started else "unknown",
            })
    reports.sort(key=lambda r: r.get("started_at", 0), reverse=True)
    return jsonify({"reports": reports}), 200


@report_bp.route("/report/<scan_id>", methods=["GET"])
def get_report(scan_id):
    reader = PersistenceReader(current_app.config["DATA_DIR"])
    data = reader.read(scan_id)

    if data is None:
        return jsonify({"error": f"Report with ID {scan_id} not found"}), 404

    return jsonify(data), 200


@report_bp.route("/report/diff/<scan_id>", methods=["GET"])
def report_diff(scan_id):
    """Diff a scan against the previous scan of the same target."""
    reader = PersistenceReader(current_app.config["DATA_DIR"])
    current = reader.read(scan_id)
    if current is None:
        return jsonify({"error": f"Report {scan_id} not found"}), 404

    target = current.get("target", "")
    previous = find_previous_scan(current_app.config["DATA_DIR"], target, scan_id)
    if previous is None:
        return jsonify({"scan_id": scan_id, "target": target, "baseline": None,
                        "diff": None, "note": "No previous scan of this target"})

    result = diff_findings(previous.get("findings", []), current.get("findings", []))
    return jsonify({
        "scan_id": scan_id,
        "target": target,
        "baseline_scan_id": previous.get("scan_id") or previous.get("scan_id", ""),
        "baseline_started_at": previous.get("started_at", 0),
        "diff": result,
    })


@report_bp.route("/report/<scan_id>/reopen-session", methods=["POST"])
def reopen_report_session(scan_id):
    """Re-run a previously successful, in-scope module after its old session expires."""
    data = request.get_json(silent=True) or {}
    if data.get("confirm") is not True:
        return jsonify({"error": "Explicit confirmation is required to re-run the recorded exploit."}), 400

    reader = PersistenceReader(current_app.config["DATA_DIR"])
    report = reader.read(scan_id)
    if report is None:
        return jsonify({"error": "Report not found"}), 404
    if report.get("mode") != "full_infiltration":
        return jsonify({"error": "Only a full-infiltration report can be used to re-establish a session."}), 409

    results = report.get("exploit_results", []) or []
    try:
        attempt_index = int(data.get("attempt_index", -1))
    except (TypeError, ValueError):
        return jsonify({"error": "Invalid attempt index"}), 400
    if attempt_index < 0 or attempt_index >= len(results):
        return jsonify({"error": "Recorded exploit attempt not found"}), 404
    previous = results[attempt_index]
    if previous.get("status") != "success" or not str(previous.get("module", "")).startswith("exploit/"):
        return jsonify({"error": "Only a previously successful Metasploit exploit can be re-run."}), 409

    settings = SettingsManager(current_app.config["DATA_DIR"]).get_scan_config()
    if not exploit_enabled(settings):
        AuditLog(current_app.config["DATA_DIR"]).record(
            "policy", "exploit_block", target=str(report.get("target") or ""),
            scan_id=scan_id, reason="exploitation disabled", route="session_reopen")
        return jsonify({"error": "Exploitation is disabled. Only the operator can enable dawn.exploit in Dawn settings."}), 403
    if settings.get("dry_run"):
        return jsonify({"error": "Dawn is in dry-run mode; no exploit was run."}), 409
    guard = ScopeGuard(settings)
    authorization_target = str(report.get("target") or previous.get("target") or "").strip()
    target = str(previous.get("target") or report.get("resolved_target") or authorization_target).strip()
    verdict = guard.check(authorization_target)
    if not verdict.get("allowed"):
        AuditLog(current_app.config["DATA_DIR"]).record(
            "operator", "session_reopen_blocked", target=authorization_target,
            scan_id=scan_id, reason=verdict.get("reason", "out of scope"),
        )
        return jsonify({"error": f"Scope guard blocked session reopen: {verdict.get('reason')}"}), 403
    validated_targets = verdict.get("resolved_targets") or []
    if validated_targets and target not in validated_targets:
        return jsonify({"error": "Recorded exploit target no longer matches the scope-validated address."}), 403

    msf = MetasploitService(session_timeout=settings.get("exploit_session_timeout", 30))
    if not msf.is_available():
        return jsonify({"error": "Metasploit RPC is not available"}), 503

    # If the recorded session is still live, return it instead of launching a duplicate exploit.
    active = [
        session for session in msf.get_sessions()
        if str(session.get("target_host", "")) == target
        and session.get("via_exploit") == previous.get("module")
    ]
    if active:
        return jsonify({"status": "already_active", "sessions": active, "scan_id": scan_id}), 200

    module = previous["module"]
    port = int(previous.get("port") or 0)
    if not 1 <= port <= 65535 or not msf.module_exists(module):
        return jsonify({"error": "Recorded module or port is no longer valid"}), 409

    lhost = get_lhost(settings.get("lhost", ""), target=target)
    lport = allocate_lport(
        int(settings.get("lport_range_start", 4444)),
        int(settings.get("lport_range_size", 200)),
    )
    result = msf.run_exploit(
        module_name=module,
        target_ip=target,
        target_port=port,
        payload_type=previous.get("payload") or "auto",
        lhost=lhost,
        lport=lport,
        extra_options={},
    )
    result["reopened_from_scan"] = scan_id
    result["reopen_of_session"] = previous.get("session_id")
    result["sequence"] = len(report.get("exploit_chain", []) or []) + 1
    result["phase"] = "operator_session_reopen"
    result["candidate_source"] = "report_reopen"
    result["cve_ids"] = previous.get("cve_ids", [])

    report.setdefault("reopen_history", []).append({
        "requested_at": time.time(),
        "attempt_index": attempt_index,
        "previous_session_id": previous.get("session_id"),
        "result": result,
    })
    report.setdefault("exploit_results", []).append(result)
    ids = result.get("session_ids") or ([result.get("session_id")] if result.get("session_id") else [])
    report.setdefault("exploit_chain", []).append({
        "sequence": result["sequence"], "phase": result["phase"], "host": target,
        "port": port, "module": module, "cve_ids": result["cve_ids"],
        "status": result.get("status", "unknown"),
        "session_ids": [str(sid) for sid in ids if sid is not None],
        "reasoning": "Operator requested re-establishment of a previously verified session.",
        "evidence": result.get("output", ""), "preceded_by_sessions": [],
        "dependency_verified": False,
    })
    if result.get("status") == "success":
        existing_ids = {str(s.get("session_id")) for s in report.setdefault("exploit_sessions", [])}
        for sid in ids:
            if sid is not None and str(sid) not in existing_ids:
                report["exploit_sessions"].append({
                    "session_id": str(sid), "session_type": result.get("session_type", "shell"),
                    "module": module, "port": port, "host": target,
                    "identity_verified": "uid=" in str(result.get("session_proofs", {}).get(str(sid), "")).lower(),
                    "identity_evidence": result.get("session_proofs", {}).get(str(sid), ""),
                })
                existing_ids.add(str(sid))
        confirmed = report.setdefault("confirmed_vulnerabilities", [])
        confirmed.append({
            "host": target, "port": port, "module": module,
            "cve_ids": result["cve_ids"], "proof_type": "session",
            "evidence": result.get("output", ""),
        })
        analysis = report.setdefault("exploit_analysis", {})
        if isinstance(analysis, dict):
            compromised = analysis.setdefault("compromised", [])
            for sid in ids:
                if sid is not None:
                    compromised.append({
                        "host": target, "port": port, "module": module,
                        "session_id": str(sid), "session_type": result.get("session_type", "shell"),
                        "state": "active",
                    })

    PersistenceWriter(current_app.config["DATA_DIR"]).write(scan_id, report)
    AuditLog(current_app.config["DATA_DIR"]).record(
        "operator", "report_session_reopen", target=target, scan_id=scan_id,
        module=module, status=result.get("status", "unknown"),
        session_ids=result.get("session_ids", []),
    )
    status_code = 200 if result.get("status") == "success" else 409
    return jsonify({
        "status": result.get("status"),
        "scan_id": scan_id,
        "attempt": result,
        "sessions": result.get("session_ids", []),
    }), status_code


@report_bp.route("/report/<scan_id>/local-escalation", methods=["POST"])
def run_local_escalation_candidate(scan_id):
    """Run one explicitly approved local module through an active scoped session."""
    data = request.get_json(silent=True) or {}
    if data.get("confirm") is not True:
        return jsonify({"error": "Explicit confirmation is required for local privilege escalation."}), 400

    reader = PersistenceReader(current_app.config["DATA_DIR"])
    report = reader.read(scan_id)
    if report is None:
        return jsonify({"error": "Report not found"}), 404
    if report.get("mode") != "full_infiltration":
        return jsonify({"error": "Only a full-infiltration report can execute a local escalation candidate."}), 409

    candidates = report.get("local_escalation_candidates", []) or []
    try:
        candidate_index = int(data.get("candidate_index", -1))
    except (TypeError, ValueError):
        return jsonify({"error": "Invalid candidate index"}), 400
    if candidate_index < 0 or candidate_index >= len(candidates):
        return jsonify({"error": "Local escalation candidate not found"}), 404
    candidate = candidates[candidate_index]
    if not candidate.get("execution_ready") or not candidate.get("requires_operator_approval"):
        return jsonify({"error": "Candidate is informational only or requires missing module options."}), 409

    settings = SettingsManager(current_app.config["DATA_DIR"]).get_scan_config()
    if not exploit_enabled(settings):
        AuditLog(current_app.config["DATA_DIR"]).record(
            "policy", "exploit_block", target=str(report.get("target") or ""),
            scan_id=scan_id, reason="exploitation disabled", route="local_escalation")
        return jsonify({"error": "Exploitation is disabled. Only the operator can enable dawn.exploit in Dawn settings."}), 403
    if settings.get("dry_run") or not settings.get("post_exploit", True):
        return jsonify({"error": "Post-exploit actions are disabled by current scan settings."}), 409

    target = str(report.get("target", "")).strip()
    verdict = ScopeGuard(settings).check(target)
    if not verdict.get("allowed"):
        AuditLog(current_app.config["DATA_DIR"]).record(
            "operator", "local_escalation_blocked", target=target,
            scan_id=scan_id, reason=verdict.get("reason", "out of scope"),
        )
        return jsonify({"error": f"Scope guard blocked local escalation: {verdict.get('reason')}"}), 403

    host = str(candidate.get("host", "")).strip()
    validated_targets = verdict.get("resolved_targets") or []
    if validated_targets and host not in validated_targets:
        return jsonify({"error": "Candidate session host does not match the scope-validated target."}), 403

    msf = MetasploitService(session_timeout=max(60, int(settings.get("exploit_session_timeout", 30))))
    if not msf.is_available():
        return jsonify({"error": "Metasploit RPC is not available"}), 503
    session_id = str(candidate.get("session_id", ""))
    live_session = next((s for s in msf.get_sessions() if str(s.get("id")) == session_id), None)
    if not live_session or str(live_session.get("target_host", "")) != host:
        return jsonify({"error": "The candidate's source session is no longer live on the authorized target."}), 409

    cve_id = MetasploitService.normalize_cve_id(candidate.get("cve_id", ""))
    module = str(candidate.get("module", ""))
    if not cve_id or module not in msf.search_cve_modules(cve_id):
        return jsonify({"error": "Candidate no longer has an exact Metasploit CVE reference."}), 409

    lhost = get_lhost(settings.get("lhost", ""), target=host)
    lport = allocate_lport(
        int(settings.get("lport_range_start", 4444)),
        int(settings.get("lport_range_size", 200)),
    )
    result = msf.run_session_exploit(
        module_name=module,
        session_id=session_id,
        target_ip=host,
        lhost=lhost,
        lport=lport,
        expected_cve=cve_id,
    )
    result.update({
        "reopened_from_scan": scan_id,
        "phase": "approved_local_privilege_escalation",
        "candidate_source": "session_cve_candidate",
        "sequence": len(report.get("exploit_chain", []) or []) + 1,
    })
    candidate["last_attempt_status"] = result.get("status", "unknown")
    candidate["last_attempted_at"] = time.time()
    candidate["module_check"] = "executed with Metasploit AutoCheck enabled; see attempt result"
    report.setdefault("local_escalation_history", []).append({
        "requested_at": time.time(),
        "candidate_index": candidate_index,
        "result": result,
    })
    report.setdefault("exploit_results", []).append(result)
    report.setdefault("exploit_chain", []).append({
        "sequence": result["sequence"],
        "phase": result["phase"],
        "host": host,
        "port": "local",
        "module": module,
        "cve_ids": [cve_id],
        "status": result.get("status", "unknown"),
        "session_ids": result.get("session_ids", []),
        "reasoning": "Operator-approved local module execution through the recorded session.",
        "evidence": result.get("output", ""),
        "preceded_by_sessions": [session_id],
        "dependency_verified": True,
    })
    if result.get("privilege_escalated"):
        report.setdefault("confirmed_vulnerabilities", []).append({
            "host": host,
            "port": "local",
            "module": module,
            "cve_ids": [cve_id],
            "proof_type": "local_privilege_escalation_session",
            "evidence": result.get("evidence", result.get("output", "")),
        })
    PersistenceWriter(current_app.config["DATA_DIR"]).write(scan_id, report)
    AuditLog(current_app.config["DATA_DIR"]).record(
        "operator", "local_escalation_attempt", target=host, scan_id=scan_id,
        session_id=session_id, module=module, cve_id=cve_id,
        status=result.get("status", "unknown"),
    )
    code = 200 if result.get("status") in ("success", "session_obtained") else 409
    return jsonify({"scan_id": scan_id, "candidate": candidate, "result": result}), code
