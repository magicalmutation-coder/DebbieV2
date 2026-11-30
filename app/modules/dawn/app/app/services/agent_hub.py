"""Remote callback-agent hub: registry, job queue, and RemoteNmapRunner.

An agent script (dawn/agent/dawn_agent.py) runs on a device inside a remote
network, calls back to Dawn through the node /dawnui proxy, and executes nmap
jobs locally in that network. Dawn queues the job, the runner blocks (polling)
until the agent posts the result, and the normal scan pipeline (CVE enrichment,
AI analysis, report persistence) continues unchanged.

Single Flask worker: registry/jobs are module-level dicts guarded by locks;
the registry is mirrored to DATA_DIR/agents.json so it survives restarts.

No imports from app.api.* here — scan.py and api/agent.py both depend on this
module, so it must stay a leaf (audit_log/nmap_service/storage only).
"""
from __future__ import annotations

import json
import hashlib
import hmac
import logging
import os
import secrets
import threading
import time
import uuid
from typing import Any, Dict, List, Optional

from app.services.audit_log import AuditLog
from app.services.nmap_service import ScanError
from app.storage import PersistenceWriter

logger = logging.getLogger(__name__)

ONLINE_WINDOW_SECS = 45
DEFAULT_POLL_INTERVAL = 3
JOB_PRUNE_AGE_SECS = 3600
PAIRING_CODE_TTL_SECS = 300

_agents_lock = threading.Lock()
_agents: Dict[str, Dict[str, Any]] = {}

_jobs_lock = threading.Lock()
_jobs_condition = threading.Condition(_jobs_lock)
_jobs: Dict[str, Dict[str, Any]] = {}

_loaded_from_disk = False
_load_lock = threading.Lock()
# Pairing codes are deliberately process-local; the app runs one Flask worker,
# and a restart invalidates any outstanding enrollment code.
_pairing_lock = threading.Lock()
_pairing_codes: Dict[str, float] = {}


def create_pairing_code() -> tuple[str, int]:
    """Create a one-use, short-lived credential for an approved device enrollment."""
    code = secrets.token_urlsafe(24)
    code_hash = hashlib.sha256(code.encode("utf-8")).hexdigest()
    now = time.monotonic()
    with _pairing_lock:
        expired = [key for key, expiry in _pairing_codes.items() if expiry <= now]
        for key in expired:
            _pairing_codes.pop(key, None)
        _pairing_codes[code_hash] = now + PAIRING_CODE_TTL_SECS
    return code, PAIRING_CODE_TTL_SECS


def consume_pairing_code(code: str) -> bool:
    """Consume a pairing code once; only its hash is retained in memory."""
    if not code:
        return False
    code_hash = hashlib.sha256(code.encode("utf-8")).hexdigest()
    with _pairing_lock:
        now = time.monotonic()
        expiry = _pairing_codes.pop(code_hash, None)
    return expiry is not None and expiry > now


# ---------------------------------------------------------------------------
# Registry
# ---------------------------------------------------------------------------

def _agents_path(data_dir: str) -> str:
    return os.path.join(str(data_dir), "agents.json")


def _ensure_loaded(data_dir: str) -> None:
    global _loaded_from_disk
    if _loaded_from_disk:
        return
    with _load_lock:
        if _loaded_from_disk:
            return
        path = _agents_path(data_dir)
        if os.path.exists(path):
            try:
                with open(path, "r", encoding="utf-8") as f:
                    data = json.load(f)
                if isinstance(data, dict):
                    with _agents_lock:
                        _agents.update(data)
            except Exception as e:
                # Leave _loaded_from_disk False so a later call can retry; a
                # failed read must not look like a successfully empty registry.
                logger.error("Failed to read agent registry at %s: %s", path, e)
                return
        _loaded_from_disk = True


def _save_agents(data_dir: str) -> None:
    """Persist the registry atomically, refusing to blank a populated file.

    The in-memory dict is the only copy, so an empty snapshot is treated as a
    failed load rather than a genuine "no agents". Writing it would destroy a
    working registry - this is how the Sally enrollment was silently lost once
    already, leaving a live agent unable to claim jobs.
    """
    path = _agents_path(data_dir)
    with _agents_lock:
        snapshot = dict(_agents)
    if not snapshot:
        existing = _read_agents_file(path)
        if existing:
            logger.error("Refusing to write an empty agent registry over %d existing "
                         "agent(s) at %s", len(existing), path)
            return
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(snapshot, f, indent=2)
        os.replace(tmp, path)
    except Exception as e:
        logger.error("Failed to persist agent registry to %s: %s", path, e)


def _read_agents_file(path: str) -> Dict[str, Any]:
    """Read the registry from disk, returning {} on any problem."""
    if not os.path.exists(path):
        return {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def agent_online(agent: Dict[str, Any], now: Optional[float] = None) -> bool:
    now = now if now is not None else time.time()
    try:
        return (now - float(agent.get("last_seen", 0))) <= ONLINE_WINDOW_SECS
    except (TypeError, ValueError):
        return False


def register_agent(data_dir: str, payload: Dict[str, Any], rotate_token: bool = False) -> tuple[Dict[str, Any], str]:
    """Bootstrap an agent or rotate its scoped token after authorized recovery."""
    _ensure_loaded(data_dir)
    agent_id = str(payload.get("agent_id") or uuid.uuid4())
    token = secrets.token_urlsafe(32)
    now = time.time()
    with _agents_lock:
        existing = _agents.get(agent_id)
        if existing and not rotate_token:
            raise ValueError("agent id already registered; authenticate with its agent token")

        agent = dict(existing or {})
        name = str(payload.get("name") or agent.get("name") or agent_id).strip() or agent_id
        agent.update({
            "agent_id": agent_id,
            "name": name,
            "hostname": str(payload.get("hostname") or agent.get("hostname") or ""),
            "os": str(payload.get("os") or agent.get("os") or ""),
            "version": str(payload.get("version") or agent.get("version") or ""),
            "remote_addr": str(payload.get("remote_addr") or agent.get("remote_addr") or ""),
            "registered_at": agent.get("registered_at") or now,
            "last_seen": now,
            "token_hash": hashlib.sha256(token.encode("utf-8")).hexdigest(),
        })
        _agents[agent_id] = agent
        snapshot = dict(agent)
    _save_agents(data_dir)
    return snapshot, token


def authenticate_agent(data_dir: str, agent_id: str, token: str) -> bool:
    _ensure_loaded(data_dir)
    if not token:
        return False
    with _agents_lock:
        agent = _agents.get(agent_id)
        expected = str(agent.get("token_hash", "")) if agent else ""
    if not expected:
        return False
    actual = hashlib.sha256(token.encode("utf-8")).hexdigest()
    return hmac.compare_digest(actual, expected)


def heartbeat_agent(data_dir: str, agent_id: str, payload: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    _ensure_loaded(data_dir)
    with _agents_lock:
        agent = _agents.get(agent_id)
        if not agent:
            return None
        for field in ("name", "hostname", "os", "version", "remote_addr"):
            value = payload.get(field)
            if value:
                agent[field] = str(value)
        agent["last_seen"] = time.time()
        snapshot = dict(agent)
    _save_agents(data_dir)
    return snapshot


def find_agent(data_dir: str, ref: str) -> Optional[Dict[str, Any]]:
    """Look an agent up by id, then by name (case-insensitive)."""
    _ensure_loaded(data_dir)
    ref = str(ref or "").strip()
    if not ref:
        return None
    with _agents_lock:
        if ref in _agents:
            return dict(_agents[ref])
        lowered = ref.lower()
        for agent in _agents.values():
            if str(agent.get("name", "")).lower() == lowered:
                return dict(agent)
    return None


def touch_agent(data_dir: str, agent_id: str) -> None:
    """Bump last_seen (job polls count as liveness).

    Persisted so a Dawn restart does not resurrect a stale timestamp and report
    a polling agent as offline. The save happens outside _agents_lock because
    _save_agents acquires that lock itself.
    """
    _ensure_loaded(data_dir)
    with _agents_lock:
        agent = _agents.get(agent_id)
        if not agent:
            return
        agent["last_seen"] = time.time()
    _save_agents(data_dir)


def list_agents(data_dir: str) -> List[Dict[str, Any]]:
    _ensure_loaded(data_dir)
    now = time.time()
    with _agents_lock:
        agents = [dict(a) for a in _agents.values()]
    for agent in agents:
        agent.pop("token_hash", None)
        agent["online"] = agent_online(agent, now)
        try:
            agent["secs_since_seen"] = round(now - float(agent.get("last_seen", 0)), 1)
        except (TypeError, ValueError):
            agent["secs_since_seen"] = None
    return sorted(agents, key=lambda a: str(a.get("name", "")))


def unregister_agent(data_dir: str, agent_id: str) -> bool:
    _ensure_loaded(data_dir)
    with _agents_lock:
        removed = _agents.pop(agent_id, None) is not None
    if removed:
        _save_agents(data_dir)
    return removed


# ---------------------------------------------------------------------------
# Job queue
# ---------------------------------------------------------------------------

def _prune_jobs_locked(now: float) -> None:
    stale = [jid for jid, job in _jobs.items()
             if now - float(job.get("created_at", 0)) > JOB_PRUNE_AGE_SECS
             and job.get("status") in ("completed", "failed")]
    for jid in stale:
        _jobs.pop(jid, None)


def enqueue_job(agent_id: str, scan_id: str, target: str,
                options: Dict[str, Any]) -> str:
    job_id = str(uuid.uuid4())
    with _jobs_condition:
        _prune_jobs_locked(time.time())
        _jobs[job_id] = {
            "job_id": job_id,
            "agent_id": agent_id,
            "scan_id": scan_id,
            "target": target,
            "options": {"options": list(options.get("options") or []),
                        "mode": options.get("mode", "passive")},
            "status": "queued",
            "result": None,
            "created_at": time.time(),
            "updated_at": time.time(),
        }
        _jobs_condition.notify_all()
    return job_id


def get_job(job_id: str) -> Optional[Dict[str, Any]]:
    with _jobs_lock:
        job = _jobs.get(job_id)
        return dict(job) if job else None


def list_jobs(limit: int = 50) -> List[Dict[str, Any]]:
    with _jobs_lock:
        _prune_jobs_locked(time.time())
        jobs = [dict(job) for job in _jobs.values()]
    jobs.sort(key=lambda job: job.get("updated_at", job.get("created_at", 0)), reverse=True)
    return jobs[:max(1, min(int(limit), 100))]


def claim_job(agent_id: str, wait: float = 0) -> Optional[Dict[str, Any]]:
    """Return the next queued job for the agent, waiting up to `wait` seconds."""
    deadline = time.time() + max(0.0, min(float(wait), 25.0))
    with _jobs_condition:
        while True:
            for job in _jobs.values():
                if job["agent_id"] == agent_id and job["status"] == "queued":
                    job["status"] = "assigned"
                    job["updated_at"] = time.time()
                    return {
                        "job_id": job["job_id"],
                        "scan_id": job["scan_id"],
                        "target": job["target"],
                        "options": dict(job["options"]),
                    }
            remaining = deadline - time.time()
            if remaining <= 0:
                return None
            _jobs_condition.wait(timeout=remaining)


def _job_result_to_report(job: Dict[str, Any], payload: Dict[str, Any]) -> Dict[str, Any]:
    """Shape the agent payload exactly like NmapRunner's result dict."""
    opts = job.get("options") or {}
    error = payload.get("error")
    try:
        exit_code = int(payload.get("exit_code", -1))
    except (TypeError, ValueError):
        exit_code = -1
    status = "failed" if error else str(payload.get("status") or "completed")
    if status not in ("completed", "failed", "timeout"):
        status = "completed"
    result = {
        "scan_id": job["scan_id"],
        "target": job["target"],
        "mode": opts.get("mode", "passive"),
        "command": str(payload.get("command") or ""),
        "exit_code": exit_code,
        "findings": payload.get("findings") if isinstance(payload.get("findings"), list) else [],
        "raw_output": str(payload.get("raw_output") or ""),
        "stderr": str(payload.get("stderr") or ""),
        "status": status,
        "started_at": payload.get("started_at") or job.get("created_at"),
        "finished_at": payload.get("finished_at") or time.time(),
        "via_agent": True,
        "agent_id": job["agent_id"],
    }
    if error:
        result["error"] = str(error)
    if payload.get("progress") and isinstance(payload["progress"], list):
        result["agent_progress"] = [str(m) for m in payload["progress"]][:200]
    return result


def complete_job(job_id: str, payload: Dict[str, Any], data_dir: str) -> Optional[Dict[str, Any]]:
    """Store an agent's result. Returns the shaped report, or None if unknown job."""
    with _jobs_condition:
        job = _jobs.get(job_id)
        if not job:
            return None
        report = _job_result_to_report(job, payload)
        job["result"] = report
        job["status"] = "completed" if report["status"] == "completed" else "failed"
        job["updated_at"] = time.time()
        _jobs_condition.notify_all()
    # Persist only if the scan thread already timed out. Normally the
    # orchestrator owns final report persistence after enrichment/analysis.
    try:
        writer = PersistenceWriter(data_dir)
        if job.get("runner_timed_out"):
            report["late_result"] = True
            writer.write(report["scan_id"], report)
        AuditLog(data_dir).record(
            "operator", "agent_result", scan_id=report["scan_id"],
            agent_id=job["agent_id"], status=report["status"],
            late=bool(job.get("runner_timed_out")))
    except Exception:
        pass
    return report


# ---------------------------------------------------------------------------
# RemoteNmapRunner — drop-in stand-in for NmapRunner inside the orchestrator
# ---------------------------------------------------------------------------

class RemoteNmapRunner:
    """Queues the nmap job to a callback agent and blocks until it completes."""

    POLL_INTERVAL_SECS = 2

    def __init__(self, writer, timeout: int, agent_id: str):
        self.writer = writer
        self.timeout = int(timeout) if timeout else 600
        self.agent_id = agent_id

    def run_scan(self, target: str, options: Dict[str, Any], scan_id: str | None = None,
                 progress_callback=None) -> Dict[str, Any]:
        scan_id = scan_id or str(uuid.uuid4())
        mode = options.get("mode", "passive")
        if progress_callback:
            progress_callback(f"Queueing {mode} scan of {target} to remote agent {self.agent_id}")
        self.writer.write(scan_id, {
            "scan_id": scan_id,
            "target": target,
            "mode": mode,
            "status": "running",
            "via_agent": True,
            "agent_id": self.agent_id,
            "started_at": time.time(),
        })
        job_id = enqueue_job(self.agent_id, scan_id, target, options)
        deadline = time.time() + self.timeout
        while time.time() < deadline:
            job = get_job(job_id)
            if job and job.get("status") in ("completed", "failed") and job.get("result"):
                result = dict(job["result"])
                if result.get("status") == "failed":
                    raise ScanError(result.get("error") or "remote agent reported failure")
                if progress_callback:
                    progress_callback(f"Result received from agent {self.agent_id}")
                return result
            time.sleep(self.POLL_INTERVAL_SECS)
        with _jobs_lock:
            job = _jobs.get(job_id)
            if job:
                job["runner_timed_out"] = True
        raise ScanError(
            f"Remote agent {self.agent_id} did not return a result within {self.timeout}s")
