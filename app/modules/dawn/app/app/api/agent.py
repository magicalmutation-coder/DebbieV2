"""Remote callback-agent API: register, claim jobs, post results.

Auth note: Dawn has no auth of its own. The node /dawnui proxy requires a
Debbie session or external API key to create a one-time pairing code; Dawn then
issues a scoped per-agent token. Agent tokens can only poll/submit for their id.

See dawn/agent/dawn_agent.py for the client and dawn/api.md §16 for the contract.
"""
from pathlib import Path

from flask import Blueprint, current_app, jsonify, request, send_file

from app.services import agent_hub

agent_bp = Blueprint("agent", __name__)


def _data_dir() -> str:
    return current_app.config["DATA_DIR"]


def _proxy_bootstrap_authorized() -> bool:
    # poweragent binds this app to loopback and forwards it only after the
    # dashboard's own auth gate (/api/py/dawn/), so a loopback peer is the
    # operator. The header stays accepted for the DebbieBot-style proxy and for
    # a caller that wants to be explicit; requiring it here made Dawn's own page
    # poll /api/agent/jobs and throw two 401s in the browser console.
    if request.remote_addr in ("127.0.0.1", "::1", "::ffff:127.0.0.1"):
        return True
    return request.headers.get("X-Dawn-Proxy-Auth") in ("bootstrap", "session")


def _agent_authorized(agent_id: str) -> bool:
    token = request.headers.get("X-Agent-Token", "")
    return agent_hub.authenticate_agent(_data_dir(), agent_id, token)


@agent_bp.route("/agent/pairing", methods=["POST"])
def create_pairing():
    if not _proxy_bootstrap_authorized():
        return jsonify({"error": "authenticated operator session required"}), 401
    code, expires_in = agent_hub.create_pairing_code()
    return jsonify({"pairing_code": code, "expires_in": expires_in}), 200


@agent_bp.route("/agent/download", methods=["GET"])
def download_agent():
    if not _proxy_bootstrap_authorized():
        return jsonify({"error": "authenticated operator session required"}), 401
    agent_script = Path(__file__).resolve().parents[2] / "agent" / "dawn_agent.py"
    if not agent_script.is_file():
        return jsonify({"error": "agent client is not installed on this Dawn server"}), 404
    return send_file(agent_script, as_attachment=True, download_name="dawn_agent.py",
                     mimetype="text/x-python")


@agent_bp.route("/agent/download/sally", methods=["GET"])
def download_sally():
    if not _proxy_bootstrap_authorized():
        return jsonify({"error": "authenticated operator session required"}), 401
    agent_script = Path(__file__).resolve().parents[2] / "agent" / "Sally.ps1"
    if not agent_script.is_file():
        return jsonify({"error": "Sally PowerShell client is not installed on this Dawn server"}), 404
    return send_file(agent_script, as_attachment=True, download_name="Sally.ps1",
                     mimetype="text/plain")


@agent_bp.route("/agent/register", methods=["POST"])
def register():
    payload = request.get_json(silent=True) or {}
    if not isinstance(payload, dict):
        return jsonify({"error": "JSON object body required"}), 400
    payload.setdefault("remote_addr", request.remote_addr or "")
    existing_token = request.headers.get("X-Agent-Token", "")
    if existing_token:
        agent_id = str(payload.get("agent_id") or "").strip()
        if not agent_id or not agent_hub.authenticate_agent(_data_dir(), agent_id, existing_token):
            return jsonify({"error": "invalid agent credentials"}), 401
        agent = agent_hub.heartbeat_agent(_data_dir(), agent_id, payload)
        if not agent:
            return jsonify({"error": "agent not registered"}), 404
        issued_token = None
    elif request.headers.get("X-Agent-Pairing"):
        pairing_code = request.headers.get("X-Agent-Pairing", "")
        if not agent_hub.consume_pairing_code(pairing_code):
            return jsonify({"error": "pairing code invalid, expired, or already used"}), 401
        try:
            agent, issued_token = agent_hub.register_agent(
                _data_dir(), payload, rotate_token=payload.get("rotate_token") is True
            )
        except ValueError as e:
            return jsonify({"error": str(e)}), 409
    else:
        if not _proxy_bootstrap_authorized():
            return jsonify({"error": "bootstrap authentication required"}), 401
        try:
            agent, issued_token = agent_hub.register_agent(
                _data_dir(), payload, rotate_token=payload.get("rotate_token") is True
            )
        except ValueError as e:
            return jsonify({"error": str(e)}), 409
    return jsonify({
        "agent_id": agent["agent_id"],
        "name": agent["name"],
        "poll_interval": agent_hub.DEFAULT_POLL_INTERVAL,
        "status": "online",
        **({"agent_token": issued_token} if issued_token else {}),
    }), 200


@agent_bp.route("/agent/list", methods=["GET"])
def listing():
    if not _proxy_bootstrap_authorized():
        return jsonify({"error": "bootstrap authentication required"}), 401
    return jsonify({"agents": agent_hub.list_agents(_data_dir())}), 200


@agent_bp.route("/agent/jobs", methods=["GET"])
def jobs_listing():
    if not _proxy_bootstrap_authorized():
        return jsonify({"error": "operator session required"}), 401

    from app.api.scan import _progress_lock, _scan_status
    with _progress_lock:
        scan_statuses = dict(_scan_status)

    jobs = []
    for job in agent_hub.list_jobs():
        options = job.get("options") or {}
        result = job.get("result") or {}
        findings = [finding for finding in (result.get("findings") or [])
                    if isinstance(finding, dict)]
        jobs.append({
            "job_id": job.get("job_id"),
            "agent_id": job.get("agent_id"),
            "scan_id": job.get("scan_id"),
            "target": job.get("target"),
            "mode": options.get("mode", "passive"),
            "status": job.get("status"),
            "scan_status": scan_statuses.get(job.get("scan_id"), "unknown"),
            "created_at": job.get("created_at"),
            "updated_at": job.get("updated_at"),
            "finding_count": len(findings),
            "open_finding_count": sum(1 for finding in findings
                                       if finding.get("state") == "open" and finding.get("port")),
            "progress": result.get("agent_progress", []),
            "error": result.get("error", ""),
        })
    return jsonify({"jobs": jobs}), 200


@agent_bp.route("/agent/<agent_id>/jobs", methods=["GET"])
def claim(agent_id: str):
    wait = request.args.get("wait", "0")
    try:
        wait = float(wait)
    except (TypeError, ValueError):
        wait = 0.0
    if not _agent_authorized(agent_id):
        return jsonify({"error": "invalid agent credentials"}), 401
    agent_hub.touch_agent(_data_dir(), agent_id)
    job = agent_hub.claim_job(agent_id, wait=wait)
    if not job:
        return jsonify({"job": None}), 200
    return jsonify({"job": job}), 200


@agent_bp.route("/agent/<agent_id>/jobs/<job_id>", methods=["POST"])
def result(agent_id: str, job_id: str):
    payload = request.get_json(silent=True) or {}
    if not isinstance(payload, dict):
        return jsonify({"error": "JSON object body required"}), 400
    if not _agent_authorized(agent_id):
        return jsonify({"error": "invalid agent credentials"}), 401
    job = agent_hub.get_job(job_id)
    if not job:
        return jsonify({"error": "job not found"}), 404
    if job.get("agent_id") != agent_id:
        return jsonify({"error": "job belongs to a different agent"}), 403
    if job.get("status") in ("completed", "failed"):
        return jsonify({"ok": True, "duplicate": True}), 200
    report = agent_hub.complete_job(job_id, payload, _data_dir())
    if report is None:
        return jsonify({"error": "job not found"}), 404
    return jsonify({"ok": True, "scan_id": report["scan_id"]}), 200


@agent_bp.route("/agent/<agent_id>", methods=["DELETE"])
def unregister(agent_id: str):
    if not _proxy_bootstrap_authorized() and not _agent_authorized(agent_id):
        return jsonify({"error": "invalid agent credentials"}), 401
    removed = agent_hub.unregister_agent(_data_dir(), agent_id)
    if not removed:
        return jsonify({"error": "agent not found"}), 404
    return jsonify({"ok": True}), 200
