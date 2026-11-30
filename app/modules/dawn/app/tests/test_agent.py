import json
import os
import tempfile
import time
import unittest
from unittest.mock import patch

from flask import Flask

from app.api.agent import agent_bp
from app.api.scan import SecurityScanOrchestrator, ScanMode, scan_bp
from app.services import agent_hub
from app.services.agent_hub import RemoteNmapRunner
from app.services.nmap_service import NmapRunner, ScanError
from app.services.settings_manager import SettingsManager
from app.storage import PersistenceReader, PersistenceWriter
from agent.dawn_agent import (
    execute_nmap_job,
    is_safe_target,
    normalize_target,
    parse_nmap_xml,
    register_agent,
    validate_nmap_args,
)


class AgentBase(unittest.TestCase):
    def setUp(self):
        # Registry/jobs are module-level (single worker); isolate per test.
        with agent_hub._agents_lock:
            agent_hub._agents.clear()
        with agent_hub._jobs_condition:
            agent_hub._jobs.clear()
        with agent_hub._pairing_lock:
            agent_hub._pairing_codes.clear()
        agent_hub._loaded_from_disk = True

    def make_client(self, data_dir):
        app = Flask(__name__)
        app.config["DATA_DIR"] = data_dir
        app.config["RAG_CORPUS_DIR"] = data_dir
        app.register_blueprint(scan_bp, url_prefix="/api")
        app.register_blueprint(agent_bp, url_prefix="/api")
        return app.test_client()

    def bootstrap_agent(self, client, name, agent_id=None):
        body = {"name": name}
        if agent_id:
            body["agent_id"] = agent_id
        response = client.post("/api/agent/register", json=body,
                               headers={"X-Dawn-Proxy-Auth": "bootstrap"})
        self.assertEqual(response.status_code, 200, response.get_json())
        return response.get_json()


class RegisterAndListTests(AgentBase):
    def test_register_then_list_shows_online(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            body = self.bootstrap_agent(client, "kali-lab")
            self.assertTrue(body["agent_id"])
            self.assertEqual(body["name"], "kali-lab")
            self.assertIn("poll_interval", body)
            self.assertTrue(body["agent_token"])

            listing = client.get("/api/agent/list",
                                 headers={"X-Dawn-Proxy-Auth": "bootstrap"})
            self.assertEqual(listing.status_code, 200)
            agents = listing.get_json()["agents"]
            self.assertEqual(len(agents), 1)
            self.assertTrue(agents[0]["online"])
            self.assertNotIn("token_hash", agents[0])

    def test_agent_token_is_required(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            creds = self.bootstrap_agent(client, "locked-agent", "locked-1")
            denied = client.get("/api/agent/locked-1/jobs?wait=0")
            self.assertEqual(denied.status_code, 401)
            accepted = client.get("/api/agent/locked-1/jobs?wait=0",
                                  headers={"X-Agent-Token": creds["agent_token"]})
            self.assertEqual(accepted.status_code, 200)

    def test_reregister_same_id_acts_as_heartbeat(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            first = self.bootstrap_agent(client, "hb", "fixed-1")
            second = client.post("/api/agent/register", json={"name": "hb", "agent_id": "fixed-1"},
                                 headers={"X-Agent-Token": first["agent_token"]})
            self.assertEqual(second.status_code, 200)
            self.assertEqual(first["agent_id"], second.get_json()["agent_id"])
            self.assertNotIn("agent_token", second.get_json())
            listing = client.get("/api/agent/list",
                                 headers={"X-Dawn-Proxy-Auth": "bootstrap"}).get_json()["agents"]
            self.assertEqual(len(listing), 1)

    def test_bootstrap_rotates_stale_token_only_with_proxy_auth(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            first = self.bootstrap_agent(client, "recoverable", "recover-1")
            payload = {"agent_id": "recover-1", "name": "recoverable", "rotate_token": True}

            denied = client.post("/api/agent/register", json=payload)
            self.assertEqual(denied.status_code, 401)
            self.assertEqual(denied.get_json()["error"], "bootstrap authentication required")

            rotated = client.post("/api/agent/register", json=payload,
                                  headers={"X-Dawn-Proxy-Auth": "bootstrap"})
            self.assertEqual(rotated.status_code, 200, rotated.get_json())
            new_token = rotated.get_json()["agent_token"]
            self.assertNotEqual(first["agent_token"], new_token)

            old_auth = {"X-Agent-Token": first["agent_token"]}
            new_auth = {"X-Agent-Token": new_token}
            self.assertEqual(client.get("/api/agent/recover-1/jobs?wait=0", headers=old_auth).status_code, 401)
            self.assertEqual(client.get("/api/agent/recover-1/jobs?wait=0", headers=new_auth).status_code, 200)

    def test_bootstrap_recovery_reenrolls_missing_local_agent_id(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            response = client.post(
                "/api/agent/register",
                json={"agent_id": "restored-1", "name": "restored", "rotate_token": True},
                headers={"X-Dawn-Proxy-Auth": "bootstrap"},
            )
            self.assertEqual(response.status_code, 200, response.get_json())
            self.assertTrue(response.get_json()["agent_token"])

    def test_pairing_code_is_authenticated_one_time_and_expires(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            denied = client.post("/api/agent/pairing", json={})
            self.assertEqual(denied.status_code, 401)

            created = client.post("/api/agent/pairing", json={},
                                  headers={"X-Dawn-Proxy-Auth": "session"})
            self.assertEqual(created.status_code, 200)
            code = created.get_json()["pairing_code"]
            self.assertGreaterEqual(created.get_json()["expires_in"], 60)
            self.assertNotIn(code, agent_hub._pairing_codes)

            pairing_cannot_read_agent_list = client.get(
                "/api/agent/list", headers={"X-Agent-Pairing": code}
            )
            self.assertEqual(pairing_cannot_read_agent_list.status_code, 401)

            enrolled = client.post("/api/agent/register", json={"name": "paired-pc"},
                                   headers={"X-Agent-Pairing": code})
            self.assertEqual(enrolled.status_code, 200, enrolled.get_json())
            self.assertTrue(enrolled.get_json()["agent_token"])

            replay = client.post("/api/agent/register", json={"name": "replay"},
                                 headers={"X-Agent-Pairing": code})
            self.assertEqual(replay.status_code, 401)

            with patch("app.services.agent_hub.time.monotonic", return_value=100):
                expired_code, _ = agent_hub.create_pairing_code()
            with patch("app.services.agent_hub.time.monotonic", return_value=401):
                self.assertFalse(agent_hub.consume_pairing_code(expired_code))

    def test_agent_download_requires_operator_auth(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            denied = client.get("/api/agent/download")
            self.assertEqual(denied.status_code, 401)
            pairing_denied = client.get("/api/agent/download", headers={"X-Agent-Pairing": "guess"})
            self.assertEqual(pairing_denied.status_code, 401)
            allowed = client.get("/api/agent/download",
                                 headers={"X-Dawn-Proxy-Auth": "session"})
            try:
                self.assertEqual(allowed.status_code, 200)
                self.assertIn("dawn_agent.py", allowed.headers.get("Content-Disposition", ""))
            finally:
                allowed.close()

    def test_sally_download_requires_operator_auth_and_serves_powershell(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            denied = client.get("/api/agent/download/sally")
            self.assertEqual(denied.status_code, 401)
            allowed = client.get("/api/agent/download/sally",
                                 headers={"X-Dawn-Proxy-Auth": "session"})
            try:
                self.assertEqual(allowed.status_code, 200)
                self.assertIn("Sally.ps1", allowed.headers.get("Content-Disposition", ""))
                self.assertIn(b"function Start-Sally", allowed.data)
                self.assertIn(b"Dawn private HTTPS URL", allowed.data)
                self.assertIn(b"sidecar HTTP port (:5000)", allowed.data)
            finally:
                allowed.close()


class JobRoundTripTests(AgentBase):
    def test_recent_jobs_requires_operator_auth_and_returns_safe_summary(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            self.bootstrap_agent(client, "lab", "activity-1")
            job_id = agent_hub.enqueue_job(
                "activity-1", "scan-activity", "192.0.2.10",
                {"options": ["-sn", "-oX", "-"], "mode": "passive"})
            agent_hub.complete_job(job_id, {
                "status": "completed", "findings": [
                    {"host": "192.0.2.10", "port": 443, "state": "open", "service": "https"}
                ],
                "progress": ["Nmap finished"], "raw_output": "do not expose",
            }, data_dir)

            denied = client.get("/api/agent/jobs")
            response = client.get("/api/agent/jobs", headers={"X-Dawn-Proxy-Auth": "session"})

        self.assertEqual(denied.status_code, 401)
        self.assertEqual(response.status_code, 200)
        job = response.get_json()["jobs"][0]
        self.assertEqual(job["job_id"], job_id)
        self.assertEqual(job["open_finding_count"], 1)
        self.assertEqual(job["progress"], ["Nmap finished"])
        self.assertNotIn("raw_output", job)
        self.assertNotIn("agent_token", job)

    def test_claim_queue_then_result_persists_report(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            creds = self.bootstrap_agent(client, "lab", "a-1")
            auth = {"X-Agent-Token": creds["agent_token"]}

            # Nothing queued yet -> job: null
            empty = client.get("/api/agent/a-1/jobs?wait=0", headers=auth)
            self.assertEqual(empty.status_code, 200)
            self.assertIsNone(empty.get_json()["job"])

            job_id = agent_hub.enqueue_job(
                "a-1", "scan-abc", "192.0.2.10",
                {"options": ["-sn", "-Pn", "-T4", "--max-retries", "1", "-oX", "-"],
                 "mode": "passive"})
            with agent_hub._jobs_lock:
                agent_hub._jobs[job_id]["runner_timed_out"] = True

            claimed = client.get("/api/agent/a-1/jobs?wait=0", headers=auth)
            job = claimed.get_json()["job"]
            self.assertIsNotNone(job)
            self.assertEqual(job["job_id"], job_id)
            self.assertEqual(job["target"], "192.0.2.10")

            payload = {
                "status": "completed",
                "command": "nmap -sn -Pn 192.0.2.10",
                "exit_code": 0,
                "findings": [{"host": "192.0.2.10", "host_state": "up", "port": 80,
                              "protocol": "tcp", "state": "open", "service": "http",
                              "product": "", "version": ""}],
                "raw_output": "<nmaprun/>",
                "stderr": "",
                "started_at": time.time(),
                "finished_at": time.time(),
                "progress": ["starting nmap"],
            }
            post = client.post(f"/api/agent/a-1/jobs/{job_id}", json=payload, headers=auth)
            self.assertEqual(post.status_code, 200)
            self.assertTrue(post.get_json()["ok"])

            # Late-write path: no orchestrator ran, so the report must exist now.
            report = PersistenceReader(data_dir).read("scan-abc")
            self.assertIsNotNone(report)
            for key in ("scan_id", "target", "mode", "command", "exit_code",
                        "findings", "raw_output", "stderr", "status",
                        "started_at", "finished_at"):
                self.assertIn(key, report)
            self.assertEqual(report["status"], "completed")
            self.assertTrue(report["via_agent"])
            self.assertTrue(report["late_result"])
            self.assertTrue(report["findings"])

    def test_result_for_other_agent_is_403_and_unknown_job_404(self):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            one = self.bootstrap_agent(client, "one", "a-1")
            two = self.bootstrap_agent(client, "two", "a-2")
            job_id = agent_hub.enqueue_job(
                "a-1", "s1", "192.0.2.1", {"options": ["-sn", "-oX", "-"], "mode": "passive"})
            wrong = client.post(f"/api/agent/a-2/jobs/{job_id}", json={"status": "completed"},
                                headers={"X-Agent-Token": two["agent_token"]})
            self.assertEqual(wrong.status_code, 403)
            missing = client.post("/api/agent/a-1/jobs/nope", json={"status": "completed"},
                                  headers={"X-Agent-Token": one["agent_token"]})
            self.assertEqual(missing.status_code, 404)


class TriggerViaAgentTests(AgentBase):
    def configure_scope(self, data_dir, allow="192.0.2.0/24"):
        SettingsManager(data_dir).update({
            "scan": {"scope_enabled": True, "scope_allow": allow, "scope_deny": ""}})

    def test_unknown_agent_409(self):
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure_scope(data_dir)
            client = self.make_client(data_dir)
            resp = client.post("/api/scan", json={
                "target": "192.0.2.55", "mode": "passive", "via_agent": "ghost"})
            self.assertEqual(resp.status_code, 409)
            self.assertIn("Unknown agent", resp.get_json()["error"])

    @patch("app.api.scan.threading.Thread.start", return_value=None)
    def test_configured_cidr_allowlist_does_not_block_operator_agent_scan(self, _start):
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure_scope(data_dir, allow="192.0.2.0/24")
            client = self.make_client(data_dir)
            self.bootstrap_agent(client, "lab", "a-1")
            resp = client.post("/api/scan", json={
                "target": "10.9.9.9", "mode": "passive", "via_agent": "a-1"},
                headers={"X-Dawn-Proxy-Auth": "session"})
            self.assertEqual(resp.status_code, 202, resp.get_json())

    def test_remote_agent_scan_requires_an_authenticated_session_marker(self):
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure_scope(data_dir)
            client = self.make_client(data_dir)
            self.bootstrap_agent(client, "lab", "a-1")
            response = client.post("/api/scan", json={
                "target": "192.0.2.77", "mode": "passive", "via_agent": "a-1"})
            self.assertEqual(response.status_code, 403)

    @patch("app.api.scan.threading.Thread.start", return_value=None)
    def test_intrusive_agent_scan_requires_operator_confirmation(self, _start):
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure_scope(data_dir)
            client = self.make_client(data_dir)
            self.bootstrap_agent(client, "lab", "a-1")
            body = {"target": "192.0.2.77", "mode": "intrusive", "via_agent": "lab"}

            session = {"X-Dawn-Proxy-Auth": "operator-session"}
            denied = client.post("/api/scan", json=body, headers=session)
            self.assertEqual(denied.status_code, 400)

            accepted = client.post("/api/scan", json={**body, "operator_confirmed_agent_scan": True},
                                  headers=session)
            self.assertEqual(accepted.status_code, 202, accepted.get_json())

    @patch("app.api.scan.threading.Thread.start", return_value=None)
    def test_via_agent_accepts_and_delegates(self, _start):
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure_scope(data_dir)
            client = self.make_client(data_dir)
            self.bootstrap_agent(client, "lab", "a-1")
            resp = client.post("/api/scan", json={
                "target": "192.0.2.77", "mode": "passive",
                "scan_id": "scan-via-1", "via_agent": "lab"},
                headers={"X-Dawn-Proxy-Auth": "session"})
            self.assertEqual(resp.status_code, 202)
            body = resp.get_json()
            self.assertEqual(body["scan_id"], "scan-via-1")
            self.assertEqual(body["status"], "running")

            progress = client.get("/api/scan/progress/scan-via-1").get_json()
            joined = " ".join(progress["progress"])
            self.assertIn("delegated to remote callback agent a-1", joined)


class RunnerSeamTests(AgentBase):
    def test_make_runner_selects_remote_vs_local(self):
        with tempfile.TemporaryDirectory() as data_dir:
            orch = SecurityScanOrchestrator(
                PersistenceWriter(data_dir), timeout=5,
                settings_manager=SettingsManager(data_dir), scan_config={},
                rag_service=None)
            self.assertIsInstance(orch._make_runner(5, "a-1"), RemoteNmapRunner)
            self.assertIsInstance(orch._make_runner(5, None), NmapRunner)

    @patch("app.services.agent_hub.get_job")
    @patch("app.services.agent_hub.enqueue_job", return_value="job-1")
    def test_remote_runner_returns_agent_result(self, _enqueue, get_job):
        get_job.return_value = {
            "status": "completed",
            "result": {"scan_id": "s9", "target": "192.0.2.9", "mode": "passive",
                       "status": "completed", "findings": [], "exit_code": 0,
                       "command": "nmap ...", "raw_output": "", "stderr": "",
                       "started_at": 1.0, "finished_at": 2.0},
        }
        with tempfile.TemporaryDirectory() as data_dir:
            runner = RemoteNmapRunner(PersistenceWriter(data_dir), timeout=5, agent_id="a-1")
            result = runner.run_scan("192.0.2.9",
                                     {"options": ["-sn", "-oX", "-"], "mode": "passive"},
                                     scan_id="s9")
            self.assertEqual(result["status"], "completed")
            self.assertEqual(result["scan_id"], "s9")

    @patch("app.services.agent_hub.get_job")
    @patch("app.services.agent_hub.enqueue_job", return_value="job-2")
    def test_remote_runner_timeout_raises(self, _enqueue, _get_job):
        _get_job.return_value = {"status": "queued", "result": None}
        with tempfile.TemporaryDirectory() as data_dir:
            runner = RemoteNmapRunner(PersistenceWriter(data_dir), timeout=1, agent_id="a-1")
            runner.POLL_INTERVAL_SECS = 0.1
            with self.assertRaises(ScanError):
                runner.run_scan("192.0.2.9",
                                {"options": ["-sn", "-oX", "-"], "mode": "passive"},
                                scan_id="s10")


class AgentClientSafetyTests(unittest.TestCase):
    @patch("agent.dawn_agent.http_request", return_value=(200, {
        "agent_id": "paired-1", "agent_token": "scoped-token", "poll_interval": 3
    }))
    def test_register_supports_one_time_pairing_code_without_api_key(self, http_request):
        result = register_agent(
            "https://dawn.example/dawnui", "", None, None, "lab", pairing_code="one-time-code"
        )

        self.assertEqual(result, ("paired-1", 3, "scoped-token"))
        self.assertEqual(http_request.call_args.kwargs["pairing_code"], "one-time-code")
        self.assertFalse(http_request.call_args.kwargs["api_key"])

    @patch("agent.dawn_agent.http_request")
    def test_register_retries_stale_agent_token_with_bootstrap_key(self, http_request):
        http_request.side_effect = [
            (401, {"error": "invalid agent credentials"}),
            (200, {"agent_id": "agent-1", "agent_token": "rotated-token", "poll_interval": 3}),
        ]

        result = register_agent(
            "https://dawn.example/dawnui", "bootstrap-key", "stale-token", "agent-1", "lab"
        )

        self.assertEqual(result, ("agent-1", 3, "rotated-token"))
        self.assertEqual(http_request.call_count, 2)
        first_call = http_request.call_args_list[0].kwargs
        second_call = http_request.call_args_list[1].kwargs
        self.assertEqual(first_call["agent_token"], "stale-token")
        self.assertEqual(first_call["api_key"], "bootstrap-key")
        self.assertIsNone(second_call["agent_token"])
        self.assertEqual(second_call["api_key"], "bootstrap-key")
        self.assertTrue(second_call["data"]["rotate_token"])

    @patch("agent.dawn_agent.http_request", return_value=(401, {"error": "invalid agent credentials"}))
    def test_register_stale_token_without_bootstrap_key_fails_fast(self, _http_request):
        with self.assertRaisesRegex(RuntimeError, "bootstrap key"):
            register_agent("https://dawn.example/dawnui", "", "stale-token", "agent-1", "lab")

    @patch("agent.dawn_agent.http_request")
    def test_register_stops_if_bootstrap_key_is_rejected(self, http_request):
        http_request.side_effect = [
            (401, {"error": "invalid agent credentials"}),
            (401, {"error": "Unauthorized"}),
        ]

        with self.assertRaisesRegex(RuntimeError, "(?i)bootstrap credential was rejected"):
            register_agent("https://dawn.example/dawnui", "bad-key", "stale-token", "agent-1", "lab")
        self.assertEqual(http_request.call_count, 2)

    def test_nmap_arg_allowlist_accepts_scan_profiles(self):
        passive = ["-sn", "-Pn", "-T4", "--max-retries", "1", "-oX", "-"]
        deep = ["-sV", "-sC", "-A", "-Pn", "-T4", "-p", "80,443",
                "-oX", "-", "--script=vuln"]
        self.assertEqual(validate_nmap_args(passive), (True, ""))
        self.assertEqual(validate_nmap_args(deep), (True, ""))

    def test_nmap_arg_allowlist_rejects_unlisted_options_and_injected_values(self):
        self.assertFalse(validate_nmap_args(["-oN", "/tmp/out", "-oX", "-"])[0])
        self.assertFalse(validate_nmap_args(["-p", "80;touch /tmp/pwned", "-oX", "-"])[0])
        self.assertFalse(validate_nmap_args(["--script=exploit", "-oX", "-"])[0])
        self.assertFalse(validate_nmap_args(["--script", "vuln,exploit", "-oX", "-"])[0])
        self.assertFalse(is_safe_target("192.0.2.1;id"))
        self.assertFalse(is_safe_target("192.0.2.1 other-host"))

    def test_xml_parser_emits_dawn_finding_shape(self):
        xml = ('<nmaprun><host><status state="up"/><address addr="192.0.2.8" type="ipv4"/>'
               '<ports><port protocol="tcp" portid="443"><state state="open"/>'
               '<service name="https" product="Example" version="1.2"/>'
               '</port></ports></host></nmaprun>')
        findings = parse_nmap_xml(xml)
        self.assertEqual(findings, [{
            "host": "192.0.2.8", "host_state": "up", "port": 443,
            "protocol": "tcp", "state": "open", "service": "https",
            "product": "Example", "version": "1.2",
        }])

    def test_xml_parser_reports_discovered_hosts_without_ports(self):
        xml = ('<nmaprun><host><status state="up"/><address addr="192.0.2.9" type="ipv4"/>'
               '</host></nmaprun>')
        findings = parse_nmap_xml(xml)
        self.assertEqual(findings, [{
            "host": "192.0.2.9", "host_state": "up", "port": 0,
            "protocol": "", "state": "host_discovery", "service": "host discovery",
            "product": "", "version": "",
        }])

    def test_agent_target_validation_is_not_cidr_scoped_and_has_a_host_cap(self):
        self.assertEqual(normalize_target("192.168.50.7"), "192.168.50.7")
        self.assertEqual(normalize_target("192.168.51.7"), "192.168.51.7")
        self.assertEqual(normalize_target("192.168.50.0/24"), "192.168.50.0/24")
        self.assertEqual(normalize_target("192.168.48.0/20"), "192.168.48.0/20")
        self.assertIsNone(normalize_target("192.168.0.0/16"))
        self.assertIsNone(normalize_target("2001:db8::1"))
        self.assertIsNone(normalize_target("2001:db8::/32"))
        self.assertIsNone(normalize_target("192.168.50.7;id"))

    @patch("agent.dawn_agent.socket.getaddrinfo", return_value=[
        (2, 1, 6, "", ("192.168.50.23", 0)),
    ])
    def test_agent_target_resolves_hostname_and_returns_its_ip(self, _resolve):
        self.assertEqual(normalize_target("lab-pc"), "192.168.50.23")

    @patch("agent.dawn_agent.socket.getaddrinfo", return_value=[
        (2, 1, 6, "", ("192.0.2.1", 0)),
        (23, 1, 6, "", ("2001:db8::1", 0, 0, 0)),
    ])
    def test_agent_target_only_pins_supported_ipv4_dns_answers(self, _resolve):
        self.assertEqual(normalize_target("dual-stack-host"), "192.0.2.1")

    @patch("agent.dawn_agent.socket.getaddrinfo", return_value=[
        (2, 1, 6, "", ("192.168.50.23", 0)),
        (2, 1, 6, "", ("203.0.113.23", 0)),
    ])
    def test_agent_target_accepts_all_resolved_hostname_addresses(self, _resolve):
        self.assertEqual(normalize_target("mixed-host"), "192.168.50.23,203.0.113.23")

    @patch("agent.dawn_agent.subprocess.run")
    def test_agent_job_target_is_not_blocked_by_a_cidr_allowlist(self, run_nmap):
        run_nmap.return_value = type("NmapResult", (), {
            "returncode": 0, "stdout": "<nmaprun/>", "stderr": ""
        })()
        job = {
            "job_id": "j1",
            "scan_id": "s1",
            "target": "192.168.51.10",
            "options": {"options": ["-sn", "-oX", "-"], "mode": "passive"},
        }
        result = execute_nmap_job(job, 30)

        self.assertEqual(result["status"], "completed")
        self.assertEqual(run_nmap.call_args.args[0][-1], "192.168.51.10")

    @patch("agent.dawn_agent.socket.getaddrinfo", return_value=[
        (2, 1, 6, "", ("192.168.50.23", 0)),
    ])
    @patch("agent.dawn_agent.subprocess.run")
    def test_hostname_is_pinned_to_a_resolved_address(self, run_nmap, _resolve):
        run_nmap.return_value = type("NmapResult", (), {
            "returncode": 0, "stdout": "<nmaprun/>", "stderr": ""
        })()
        job = {
            "job_id": "j2",
            "scan_id": "s2",
            "target": "lab-pc",
            "options": {"options": ["-sn", "-oX", "-"], "mode": "passive"},
        }
        result = execute_nmap_job(job, 30)

        self.assertEqual(result["status"], "completed")
        command = run_nmap.call_args.args[0]
        self.assertEqual(command[-1], "192.168.50.23")


class AgentRegistryPersistenceTests(unittest.TestCase):
    """The registry file must survive transient empty in-memory state."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.data_dir = self.tmp.name
        with agent_hub._agents_lock:
            agent_hub._agents.clear()
        agent_hub._loaded_from_disk = False

    def tearDown(self):
        with agent_hub._agents_lock:
            agent_hub._agents.clear()
        agent_hub._loaded_from_disk = False
        self.tmp.cleanup()

    def path(self):
        return os.path.join(self.data_dir, "agents.json")

    def seed(self):
        with open(self.path(), "w", encoding="utf-8") as fh:
            json.dump({"a1": {"agent_id": "a1", "name": "Sally",
                              "last_seen": 1.0, "token_hash": "x"}}, fh)

    def test_empty_snapshot_does_not_wipe_registry(self):
        self.seed()
        with agent_hub._agents_lock:
            agent_hub._agents.clear()
        agent_hub._save_agents(self.data_dir)
        with open(self.path(), encoding="utf-8") as fh:
            self.assertIn("a1", json.load(fh))

    def test_populated_snapshot_is_written(self):
        self.seed()
        # Load first so the in-memory registry mirrors the seeded file.
        agent_hub._loaded_from_disk = False
        agent_hub.list_agents(self.data_dir)
        with agent_hub._agents_lock:
            agent_hub._agents["a1"]["last_seen"] = 99.0
        agent_hub._save_agents(self.data_dir)
        with open(self.path(), encoding="utf-8") as fh:
            self.assertEqual(json.load(fh)["a1"]["last_seen"], 99.0)

    def test_corrupt_file_leaves_registry_retryable(self):
        with open(self.path(), "w", encoding="utf-8") as fh:
            fh.write("{not json")
        agent_hub.list_agents(self.data_dir)
        self.assertFalse(agent_hub._loaded_from_disk)

    def test_liveness_persists_across_reload(self):
        with agent_hub._agents_lock:
            agent_hub._agents["a1"] = {
                "agent_id": "a1", "name": "Sally",
                "last_seen": 1.0, "token_hash": "x",
            }
        agent_hub.touch_agent(self.data_dir, "a1")
        with open(self.path(), encoding="utf-8") as fh:
            stored = json.load(fh)
        self.assertGreater(stored["a1"]["last_seen"], 1.0)

    def test_unknown_agent_touch_is_a_noop(self):
        self.seed()
        agent_hub.touch_agent(self.data_dir, "does-not-exist")
        with open(self.path(), encoding="utf-8") as fh:
            self.assertIn("a1", json.load(fh))


if __name__ == "__main__":
    unittest.main()
