import uuid
import json
import os
import time
import threading
from enum import Enum
from typing import Any, Dict, List

from flask import Blueprint, current_app, jsonify, request, Response

from app.services.nmap_service import NmapRunner, ScanError
from app.services.ai_service import AIAnalyzer
from app.services.metasploit_service import MetasploitService
from app.services.playbook_store import PlaybookStore
from app.services.rag_service import RagService
from app.services.settings_manager import SettingsManager
from app.services.scope_guard import ScopeGuard
from app.services.audit_log import AuditLog
from app.services.policy import exploit_enabled
from app.services.cve_service import CveService
from app.services.net_utils import detect_lhost, get_lhost, allocate_lport, lhost_warning, resolve_target_ip
from app.storage import PersistenceWriter

scan_bp = Blueprint("scan", __name__)

# In-memory progress store
_progress_store: Dict[str, List[str]] = {}
_progress_total: Dict[str, int] = {}
_scan_status: Dict[str, str] = {}  # running, completed, failed
_scan_started_at: Dict[str, float] = {}
_scan_target: Dict[str, str] = {}
_scan_mode: Dict[str, str] = {}
_progress_lock = threading.Lock()
_MAX_PROGRESS_PER_SCAN = 1000


class ScanMode(str, Enum):
    PASSIVE = "passive"
    INTRUSIVE = "intrusive"
    FULL_INFILTRATION = "full_infiltration"


class SecurityScanOrchestrator:
    """Routes scan requests to the appropriate pipeline based on mode."""

    def __init__(self, writer: PersistenceWriter, timeout: int = 300, settings_manager: SettingsManager = None,
                 scan_config: Dict[str, Any] = None, rag_service=None):
        self.writer = writer
        self.timeout = timeout
        self.settings_manager = settings_manager
        self.scan_config = scan_config or {}
        use_rag = self.scan_config.get("use_rag", True)
        self.ai_analyzer = AIAnalyzer(
            settings_manager,
            llm_timeout=self.scan_config.get("llm_timeout", 180),
            rag_service=rag_service if use_rag else None,
        )

    def _scan_opt(self, key, default):
        return self.scan_config.get(key, default)

    def _get_nmap_args(self, mode: ScanMode, target: str = "") -> List[str]:
        """Return nmap arguments appropriate for each scan mode.

        Dawn runs inside the DebbieBot container, so it is never on the LAN's
        L2 segment: ARP and ICMP discovery do not work. Force IP-level probes
        (--send-ip), skip reverse DNS (-n), and pin hostgroup/parallelism —
        without these a /24 sweep stalls past the 300 s scan timeout instead of
        finishing in well under two minutes.
        """
        parallel = ["--send-ip", "-n", "-T4", "--max-retries", "1",
                    "--max-rtt-timeout", "300ms", "--initial-rtt-timeout", "100ms",
                    "--min-hostgroup", "64", "--max-hostgroup", "256",
                    "--min-parallelism", "64"]
        # poweragent runs Dawn as the desktop user, not as root in a container.
        # Without this, nmap dies on Windows with "Couldn't open a raw socket or
        # eth handle" before it scans a single host. --unprivileged forces the
        # connect() path and makes -sn/-sV work from an ordinary account.
        unpriv = ["--unprivileged"] if os.name == "nt" else []
        cidr = "/" in str(target or "")
        if mode == ScanMode.PASSIVE:
            return ["-sn", "-PS22,80,443,445,139,3389,53,8080,9100"] + unpriv + parallel + ["-oX", "-"]
        elif mode in (ScanMode.INTRUSIVE, ScanMode.FULL_INFILTRATION):
            if cidr:
                # Let nmap discover live hosts first (no -Pn), then scan only those.
                return (["-sV", "-sC", "-PS22,80,443,445,139,3389,53,8080,9100"]
                        + unpriv
                        + parallel
                        + ["--min-rate", "300", "--top-ports", "200",
                           "--host-timeout", "60s", "-oX", "-"])
            return (["-sV", "-sC", "-Pn", "-n", "-T4", "--max-retries", "1",
                     "--max-rtt-timeout", "300ms", "--min-rate", "300"] + unpriv + ["-oX", "-"])
        return []

    def _get_deep_nmap_args(self, ports: str) -> List[str]:
        """Return nmap arguments for deep scan on specific ports."""
        unpriv = ["--unprivileged"] if os.name == "nt" else []
        return (["-sV", "-sC", "-A", "-Pn", "-n", "-T4", "--max-retries", "1",
                 "--script-timeout", "20s", "-p", ports] + unpriv + ["-oX", "-", "--script=vuln"])

    def _make_runner(self, timeout: int, remote_agent_id: str | None = None):
        """Build the nmap runner — local NmapRunner, or the remote callback
        agent when the scan was delegated via a registered agent (via_agent)."""
        if remote_agent_id:
            from app.services.agent_hub import RemoteNmapRunner
            return RemoteNmapRunner(self.writer, timeout=timeout, agent_id=remote_agent_id)
        return NmapRunner(self.writer, timeout=timeout)

    def run(self, target: str, mode: ScanMode, scan_id: str | None = None,
            progress_callback=None, remote_agent_id: str | None = None) -> Dict[str, Any]:
        scan_id = scan_id or str(uuid.uuid4())
        nmap_args = self._get_nmap_args(mode, target)

        options = {"options": nmap_args, "mode": mode.value}
        runner = self._make_runner(self.timeout, remote_agent_id)

        try:
            if progress_callback:
                progress_callback(f"Running nmap with args: {' '.join(nmap_args)}")

            result = runner.run_scan(target, options, scan_id=scan_id,
                                     progress_callback=progress_callback)
            result["mode"] = mode.value

            # Full infiltration: staged deep scan on discovered ports
            findings = result.get("findings", [])
            deep_enabled = self._scan_opt("deep_scan_enabled", True)
            if mode == ScanMode.FULL_INFILTRATION and not deep_enabled:
                if progress_callback:
                    progress_callback("Deep scan disabled in settings - using discovery results only.")
            if mode == ScanMode.FULL_INFILTRATION and deep_enabled:
                open_ports = [f["port"] for f in findings if f.get("state") == "open"]
                if open_ports:
                    port_list = ",".join(str(p) for p in open_ports)
                    deep_args = self._get_deep_nmap_args(port_list)
                    deep_timeout = self._scan_opt("deep_scan_timeout", 600)
                    if progress_callback:
                        progress_callback(f"Deep scan on {len(open_ports)} open port(s): {port_list} (timeout {deep_timeout}s)")

                    try:
                        deep_runner = self._make_runner(deep_timeout, remote_agent_id)
                        deep_options = {"options": deep_args, "mode": mode.value}
                        deep_result = deep_runner.run_scan(target, deep_options, scan_id=scan_id,
                                                           progress_callback=progress_callback)
                        deep_findings = deep_result.get("findings", [])
                        if deep_findings:
                            result["findings"] = deep_findings
                            result["deep_scan"] = True
                            findings = deep_findings
                    except ScanError as e:
                        if progress_callback:
                            progress_callback(f"Deep scan failed: {str(e)}, using initial results")
                else:
                    if progress_callback:
                        progress_callback("No open ports found - all ports filtered. Skipping deep scan.")

            # Live CVE intelligence enrichment (NVD + CISA KEV)
            cve_service = None
            if mode != ScanMode.PASSIVE and findings and self._scan_opt("use_web_cve", True):
                if progress_callback:
                    progress_callback("Querying live CVE intelligence (NVD + CISA KEV)...")
                try:
                    cve_service = CveService(
                        self.writer.base_path,
                        api_key=self._scan_opt("nvd_api_key", ""),
                        cache_hours=self._scan_opt("cve_cache_hours", 24),
                    )
                    cve_service.enrich_findings(findings)
                    enriched = sum(1 for f in findings if f.get("live_cves"))
                    if progress_callback:
                        progress_callback(f"CVE intel attached to {enriched}/{len(findings)} finding(s)")
                    result["findings"] = findings
                except Exception as e:
                    if progress_callback:
                        progress_callback(f"CVE enrichment failed: {e}")

            # Run AI analysis on findings (except for passive host discovery)
            if mode != ScanMode.PASSIVE:
                if progress_callback:
                    progress_callback("Running AI security analysis...")

                try:
                    ai_analysis = self.ai_analyzer.analyze_findings(
                        findings, mode.value, target
                    )
                    result["ai_analysis"] = ai_analysis

                    if progress_callback:
                        risk = ai_analysis.get("risk_level", "unknown")
                        vuln_count = len(ai_analysis.get("vulnerabilities", []))
                        progress_callback(f"AI analysis complete. Risk level: {risk}, Vulnerabilities found: {vuln_count}")

                except Exception as e:
                    if progress_callback:
                        progress_callback(f"AI analysis failed: {str(e)}")
                    result["ai_analysis"] = {
                        "summary": "AI analysis failed",
                        "risk_level": "unknown",
                        "error": str(e)
                    }
            else:
                result["ai_analysis"] = None

            # Persist the result with AI analysis
            self.writer.write(scan_id, result)

            # LLM-driven exploit phase for full_infiltration mode
            if mode == ScanMode.FULL_INFILTRATION and findings:
                open_findings = [f for f in findings if f.get("state") == "open"]
                auto_exploit = self._scan_opt("auto_exploit", True)
                dry_run = self._scan_opt("dry_run", False)
                max_iters = self._scan_opt("max_exploit_iterations", 3)
                session_timeout = self._scan_opt("exploit_session_timeout", 30)
                if not auto_exploit or dry_run:
                    if progress_callback:
                        progress_callback("Auto-exploit disabled in settings - skipping exploitation phase.")
                    result["exploit_results"] = []
                elif open_findings:
                    msf = MetasploitService(session_timeout=session_timeout)
                    if msf.is_available():
                        if progress_callback:
                            progress_callback(f"Starting LLM-driven exploitation on {len(open_findings)} service(s)...")

                        try:
                            playbook_store = PlaybookStore(self.writer.base_path)
                            lhost, lhost_source = detect_lhost(self._scan_opt("lhost", ""), target=target)
                            lport = allocate_lport(int(self._scan_opt("lport_range_start", 4444)),
                                                   int(self._scan_opt("lport_range_size", 200)))
                            if progress_callback:
                                pb_stats = playbook_store.stats()
                                progress_callback(f"Playbook memory: {pb_stats['playbooks']} learned technique(s), {pb_stats['overall_success_rate']} success rate")
                                progress_callback(f"Callback target (LHOST:LPORT) = {lhost}:{lport} [{lhost_source}]")
                            warn = lhost_warning(lhost, lhost_source)
                            if warn and progress_callback:
                                progress_callback(f"WARNING: {warn}")
                            AuditLog(self.writer.base_path).record(
                                "scan", "exploit_phase_start", target=target,
                                lhost=lhost, lport=lport, services=len(open_findings))
                            exploit_output = msf.llm_driven_exploit(
                                open_findings, target, self.ai_analyzer,
                                lhost=lhost, lport=lport,
                                max_iterations=max_iters, progress_callback=progress_callback,
                                playbook_store=playbook_store,
                                max_playbook_attempts=self._scan_opt("max_playbook_attempts", 2),
                post_exploit=self._scan_opt("post_exploit", True),
                cve_service=cve_service,
                nuclear_mode=bool(self._scan_opt("nuclear_mode", False)),
                ctf_mode=bool(self._scan_opt("ctf_mode", False)),
            )
                            result["exploit_results"] = exploit_output["results"]
                            result["exploit_sessions"] = exploit_output["sessions"]
                            result["exploit_plan"] = exploit_output["plan"]
                            result["exploit_analysis"] = exploit_output["final_analysis"]
                            result["cve_module_matches"] = exploit_output.get("cve_module_matches", [])
                            result["exploit_chain"] = exploit_output.get("exploit_chain", [])
                            result["confirmed_vulnerabilities"] = exploit_output.get("confirmed_vulnerabilities", [])
                            result["local_escalation_candidates"] = exploit_output.get("local_escalation_candidates", [])
                            result["post_exploit_assessment"] = exploit_output.get("post_exploit_assessment", [])
                            result["ctf_flags"] = exploit_output.get("ctf_flags", [])

                            success_count = exploit_output["successful_exploits"]
                            total_count = exploit_output["total_exploits_tried"]
                            proof_count = sum(
                                1 for attempt in exploit_output["results"]
                                if attempt.get("status") == "proof_obtained"
                            )
                            if progress_callback:
                                progress_callback(
                                    f"Exploitation complete: {success_count}/{total_count} verified; "
                                    f"{len(exploit_output['sessions'])} session(s), {proof_count} proof-only result(s)"
                                )

                        except Exception as e:
                            if progress_callback:
                                progress_callback(f"Exploitation failed: {str(e)}")
                            result["exploit_results"] = []
                            result["exploit_error"] = str(e)
                            result["cve_module_matches"] = []
                            result["exploit_chain"] = []
                            result["confirmed_vulnerabilities"] = []
                            result["local_escalation_candidates"] = []
                            result["post_exploit_assessment"] = []
                    else:
                        if progress_callback:
                            progress_callback("Metasploit RPC not available - skipping exploit phase")
                        result["exploit_results"] = []
                else:
                    if progress_callback:
                        progress_callback("No open ports to exploit")
                    result["exploit_results"] = []
            else:
                result["exploit_results"] = []

            result.setdefault("cve_module_matches", [])
            result.setdefault("exploit_chain", [])
            result.setdefault("confirmed_vulnerabilities", [])
            result.setdefault("local_escalation_candidates", [])
            result.setdefault("post_exploit_assessment", [])
            result.setdefault("ctf_flags", [])

            # Final persist with all data
            self.writer.write(scan_id, result)

            return result

        except ScanError as e:
            return {
                "scan_id": scan_id,
                "target": target,
                "mode": mode.value,
                "status": "failed",
                "error": str(e),
            }


def _add_progress(scan_id: str, message: str):
    with _progress_lock:
        if scan_id not in _progress_store:
            _progress_store[scan_id] = []
        _progress_store[scan_id].append(str(message or '')[:1600])
        _progress_total[scan_id] = _progress_total.get(scan_id, 0) + 1
        if len(_progress_store[scan_id]) > _MAX_PROGRESS_PER_SCAN:
            del _progress_store[scan_id][:_MAX_PROGRESS_PER_SCAN]


@scan_bp.route("/scan", methods=["POST"])
def trigger_scan():
    data = request.get_json(silent=True) or {}
    target = data.get("target")
    mode_str = data.get("mode", "passive")
    scan_id = data.get("scan_id") or str(uuid.uuid4())
    from_session_id = str(data.get("from_session_id") or "").strip()
    follow_on_confirmed = data.get("operator_confirmed_follow_on") is True
    nuclear_mode = data.get("nuclear_mode") is True
    ctf_mode = data.get("ctf_mode") is True
    via_agent = str(data.get("via_agent") or "").strip()

    if not target or not isinstance(target, str):
        return jsonify({"error": "Missing or invalid 'target' in request body"}), 400

    try:
        mode = ScanMode(mode_str)
    except ValueError:
        return jsonify({"error": f"Invalid mode '{mode_str}'. Must be one of: passive, intrusive, full_infiltration"}), 400

    settings_manager = SettingsManager(current_app.config["DATA_DIR"])
    scan_config = settings_manager.get_scan_config()
    # Every scan is checked, direct or follow-on.  The old code trusted a
    # direct scan to the operator and only guarded follow-on work, which meant
    # a mistyped CIDR could leave the estate without a policy ever being asked.
    # A per-scan narrowing list may shrink the target, never widen it.
    guard = ScopeGuard(scan_config, narrowing=data.get("scope_narrow"))
    verdict = guard.check(target)
    if not verdict["allowed"]:
        AuditLog(current_app.config["DATA_DIR"]).record(
            "policy", "scope_block", target=target, reason=verdict["reason"],
            mode=mode_str, scope=guard.status())
        return jsonify({"error": f"Scope guard blocked target: {verdict['reason']}"}), 403

    # Remote callback agent: validate the agent BEFORE any scan state is
    # written so a bad via_agent never leaves an orphan "running" entry.
    # Agent scans use the same operator-managed authorization as local scans;
    # only Nmap execution moves into the remote network.
    remote_agent_id = None
    if via_agent:
        from app.services import agent_hub
        agent = agent_hub.find_agent(current_app.config["DATA_DIR"], via_agent)
        if not agent:
            return jsonify({"error": f"Unknown agent '{via_agent}'"}), 409
        if not agent_hub.agent_online(agent):
            return jsonify({"error": f"Agent '{agent['name']}' is offline (no heartbeat within {agent_hub.ONLINE_WINDOW_SECS}s)"}), 409
        remote_agent_id = agent["agent_id"]
        if request.headers.get("X-Dawn-Proxy-Auth") not in ("operator-session", "session"):
            return jsonify({"error": "An authenticated session is required for remote-agent scans."}), 403
        if mode != ScanMode.PASSIVE and data.get("operator_confirmed_agent_scan") is not True:
            AuditLog(current_app.config["DATA_DIR"]).record(
                "operator", "agent_scan_block", target=target, agent_id=remote_agent_id,
                reason="missing_operator_confirmation")
            return jsonify({"error": "Intrusive remote-agent scans require operator_confirmed_agent_scan:true."}), 400

    # Nuclear/CTF runs are still bounded: explicit hosts only, hard host cap.
    # Enforced for every aggressive request whether it
    # arrives as a direct scan or as a Command Deck follow-on.
    if nuclear_mode or ctf_mode:
        if data.get("nuclear_authorized") is not True:
            AuditLog(current_app.config["DATA_DIR"]).record(
                "operator",
                "ctf_block" if ctf_mode else "nuclear_block",
                target=target, reason="missing_authorization_flag")
            return jsonify({"error": "Nuclear/CTF mode requires nuclear_authorized:true."}), 400
        nuclear_targets = [part.strip() for part in target.replace(";", ",").split(",") if part.strip()]
        if not nuclear_targets or any("/" in token or any(char.isspace() for char in token) for token in nuclear_targets):
            return jsonify({"error": "Nuclear/CTF mode accepts explicit hosts only, not CIDR/range targets."}), 400
        if len(set(nuclear_targets)) > 10:
            return jsonify({"error": "Nuclear/CTF mode is capped at 10 explicit hosts per run."}), 400

    follow_on_origin = None
    if from_session_id:
        if not follow_on_confirmed or mode != ScanMode.FULL_INFILTRATION:
            return jsonify({"error": "A confirmed full-infiltration request is required for follow-on assessment."}), 400
        targets = [part.strip() for part in target.replace(";", ",").split(",") if part.strip()]
        if not targets or any("/" in token or any(char.isspace() for char in token) for token in targets):
            return jsonify({"error": "Follow-on assessment accepts explicit hosts only, not CIDR/range targets."}), 400
        if not nuclear_mode and len(targets) != 1:
            return jsonify({"error": "Normal follow-on mode accepts one host. Enable Nuclear CTF mode for a bounded explicit host list."}), 400
        if scan_config.get("dry_run") or not scan_config.get("auto_exploit") or not exploit_enabled(scan_config):
            AuditLog(current_app.config["DATA_DIR"]).record(
                "policy", "exploit_block", target=target, reason="follow-on exploitation not permitted",
                dry_run=bool(scan_config.get("dry_run")),
                auto_exploit=bool(scan_config.get("auto_exploit")),
                exploit_enabled=exploit_enabled(scan_config))
            return jsonify({"error": "Current dry-run, auto-exploit or exploitation settings do not permit follow-on exploitation."}), 403
        msf = MetasploitService(session_timeout=scan_config.get("exploit_session_timeout", 30))
        if not msf.is_available():
            return jsonify({"error": "Metasploit RPC is not available."}), 503
        source = next((s for s in msf.get_sessions() if str(s.get("id")) == from_session_id), None)
        if not source:
            return jsonify({"error": "Source session has expired; refresh live sessions."}), 409
        source_host = str(source.get("target_host", "")).strip()
        source_verdict = guard.check(source_host)
        if not source_verdict.get("allowed"):
            return jsonify({"error": "Source session is no longer within current scope."}), 403
        source_ips = set(source_verdict.get("resolved_targets") or [source_host])
        target_ips = set(verdict.get("resolved_targets") or [target])
        if source_ips.intersection(target_ips):
            return jsonify({"error": "Follow-on target must be different from the source session host."}), 400
        follow_on_origin = {
            "session_id": from_session_id,
            "source_host": source_host,
            "target": target,
            "execution_path": "direct_from_dawn_network",
            "pivot_established": False,
            "nuclear_mode": nuclear_mode,
        }

    # Resolve bare hostnames (nas) to an IP for nmap — the container
    # often has no DNS search domain even when the operator's desktop does.
    # CIDR/range targets are left alone so nmap can expand them.
    scan_target = target
    validated_targets = (verdict.get("resolved_targets") or []) if guard else []
    try:
        if validated_targets:
            scan_target = ",".join(validated_targets)
        elif "/" not in target and not any(c in target for c in " ,;"):
            resolved = resolve_target_ip(target)
            if resolved and resolved != target:
                scan_target = resolved
    except Exception:
        scan_target = target

    # Initialize progress
    with _progress_lock:
        _scan_status[scan_id] = "running"
        _scan_started_at[scan_id] = time.time()
        _scan_target[scan_id] = target
        _scan_mode[scan_id] = mode.value
        if scan_target != target:
            start_msg = f"Starting {mode.value} scan on {target} -> {scan_target}..."
        else:
            start_msg = f"Starting {mode.value} scan on {target}..."
        _progress_store[scan_id] = [start_msg]
        _progress_total[scan_id] = 1
        if len(_scan_started_at) > 200:
            old_ids = sorted(_scan_started_at, key=lambda sid: _scan_started_at[sid])[:-120]
            for old_id in old_ids:
                if _scan_status.get(old_id) != "running":
                    _scan_started_at.pop(old_id, None)
                    _scan_status.pop(old_id, None)
                    _progress_store.pop(old_id, None)
                    _progress_total.pop(old_id, None)
                    _scan_target.pop(old_id, None)
                    _scan_mode.pop(old_id, None)

    AuditLog(current_app.config["DATA_DIR"]).record(
        "operator", "scan_start", target=target, mode=mode.value, scan_id=scan_id,
        scope=guard.status(), scope_verdict=verdict.get("reason"),
        exploit_enabled=exploit_enabled(scan_config),
        follow_on_origin=follow_on_origin, via_agent=remote_agent_id or None)
    if remote_agent_id:
        _add_progress(scan_id, f"Scan delegated to remote callback agent {remote_agent_id} "
                               f"(nmap runs inside that network)")

    def run_scan_background():
        """Run scan in background thread."""
        from app import create_app
        app = create_app()
        with app.app_context():
            writer = PersistenceWriter(app.config["DATA_DIR"])
            settings_manager = SettingsManager(app.config["DATA_DIR"])
            scan_config = settings_manager.get_scan_config()
            if nuclear_mode:
                # Bounded per-request CTF budget; these overrides are not persisted.
                scan_config["nuclear_mode"] = True
                scan_config["max_exploit_iterations"] = min(6, max(4, int(scan_config.get("max_exploit_iterations", 3))))
                scan_config["max_playbook_attempts"] = min(3, max(2, int(scan_config.get("max_playbook_attempts", 2))))
                scan_config["post_exploit"] = True
            if ctf_mode:
                # "Do whatever it takes" budget: wider adaptive loop and
                # playbook depth, still capped and phrase-gated upstream.
                scan_config["ctf_mode"] = True
                scan_config["max_exploit_iterations"] = min(9, max(6, int(scan_config.get("max_exploit_iterations", 3))))
                scan_config["max_playbook_attempts"] = min(4, max(3, int(scan_config.get("max_playbook_attempts", 2))))
                scan_config["post_exploit"] = True
            # The operator's exploitation switch outranks every per-scan mode.
            # Run-exploit also re-checks it, but turning the flags off here keeps
            # the run from announcing an exploit phase it will not perform.
            if not exploit_enabled(scan_config):
                scan_config["auto_exploit"] = False
                scan_config["post_exploit"] = False
            nmap_timeout = scan_config.get("nmap_timeout", app.config.get("NMAP_TIMEOUT", 900))
            rag_service = RagService(app.config.get("RAG_CORPUS_DIR", "/app/rag_corpus"))
            orchestrator = SecurityScanOrchestrator(writer, nmap_timeout, settings_manager, scan_config, rag_service)
            _add_progress(scan_id, f"Scan settings: nmap={nmap_timeout}s deep={scan_config.get('deep_scan_timeout')}s "
                                   f"llm={scan_config.get('llm_timeout')}s exploit={'on' if exploit_enabled(scan_config) else 'off'} "
                                   f"auto={'on' if scan_config.get('auto_exploit') else 'off'} "
                                   f"rag={'on' if scan_config.get('use_rag') else 'off'} "
                                   f"scope={'unrestricted' if scan_config.get('scope_unrestricted') else 'allowlist'}")
            def progress_callback(msg):
                _add_progress(scan_id, msg)
            try:
                result = orchestrator.run(scan_target, mode, scan_id=scan_id,
                                         progress_callback=progress_callback,
                                         remote_agent_id=remote_agent_id)
                result["target"] = target
                result["resolved_target"] = scan_target if scan_target != target else ""
                result["nuclear_mode"] = nuclear_mode
                result["ctf_mode"] = ctf_mode
                if follow_on_origin:
                    result["follow_on_origin"] = follow_on_origin
                    result["post_exploit_assessment_type"] = (
                        "nuclear_bounded_direct_multihost_not_network_pivot"
                        if nuclear_mode else "direct_scoped_follow_on_not_network_pivot"
                    )
                writer.write(scan_id, result)
                with _progress_lock:
                    _scan_status[scan_id] = "failed" if result.get("status") == "failed" else "completed"
            except Exception as e:
                _add_progress(scan_id, f"ERROR: {str(e)}")
                with _progress_lock:
                    _scan_status[scan_id] = "failed"

    thread = threading.Thread(target=run_scan_background, daemon=True)
    thread.start()

    return jsonify({
        "scan_id": scan_id,
        "status": "running",
        "mode": mode.value,
    }), 202


@scan_bp.route("/scan/progress/<scan_id>", methods=["GET"])
def get_progress(scan_id: str):
    """Get progress messages and status for a scan."""
    with _progress_lock:
        messages = _progress_store.get(scan_id, [])
        status = _scan_status.get(scan_id, "unknown")
        count = _progress_total.get(scan_id, len(messages))
        started_at = _scan_started_at.get(scan_id)
        target = _scan_target.get(scan_id)
        mode = _scan_mode.get(scan_id)
    return jsonify({
        "scan_id": scan_id,
        "status": status,
        "target": target,
        "mode": mode,
        "progress": messages,
        "progress_start": max(0, count - len(messages)),
        "progress_count": count,
        "started_at": started_at,
        "report_available": status in ("completed", "failed"),
    })


@scan_bp.route("/scan/active", methods=["GET"])
def scan_activity():
    """Return a bounded view of running and recent scans for the live console."""
    with _progress_lock:
        recent_ids = sorted(_scan_started_at, key=lambda sid: _scan_started_at[sid], reverse=True)[:60]
        scans = [{
            "scan_id": scan_id,
            "status": _scan_status.get(scan_id, "unknown"),
            "target": _scan_target.get(scan_id),
            "mode": _scan_mode.get(scan_id),
            "started_at": _scan_started_at.get(scan_id),
            "progress": list(_progress_store.get(scan_id, [])[-120:]),
            "progress_start": max(0, _progress_total.get(scan_id, 0) - min(120, len(_progress_store.get(scan_id, [])))),
            "progress_count": _progress_total.get(scan_id, len(_progress_store.get(scan_id, []))),
            "report_available": _scan_status.get(scan_id) in ("completed", "failed"),
        } for scan_id in recent_ids]
    return jsonify({"scans": scans})
