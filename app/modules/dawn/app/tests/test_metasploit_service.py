import unittest
from unittest.mock import patch

from app.services.metasploit_service import MetasploitService
from app.services.nmap_service import NmapRunner


class FakeExploit(dict):
    options = ["RHOSTS", "RHOST", "RPORT", "ForceExploit"]

    def __init__(self):
        super().__init__()
        self.on_execute = None

    def execute(self, **_kwargs):
        if self.on_execute:
            self.on_execute()
        return {"job_id": 1, "uuid": "test-job"}


class FakeModules:
    def __init__(self, exploit):
        self.exploit = exploit

    def use(self, _kind, _name):
        return self.exploit


class FakeJobs:
    @staticmethod
    def info_by_uuid(_uuid):
        return {"status": "completed"}


class FakeSessions:
    def __init__(self):
        self.list = {}
        self.handle = FakeSessionHandle()

    def session(self, _sid):
        return self.handle


class FakeSessionHandle:
    def __init__(self):
        self.writes = []
        self.stopped = False
        self.read_output = "uid=0(root) gid=0(root) groups=0(root)\n__DAWN_VERIFY_END__\n"

    def write(self, command):
        self.writes.append(command)

    def read(self):
        return self.read_output

    def stop(self):
        self.stopped = True


class FakeClient:
    def __init__(self, exploit):
        self.modules = FakeModules(exploit)
        self.jobs = FakeJobs()
        self.sessions = FakeSessions()
        self.rpc_handler = None

    def call(self, method, args):
        if self.rpc_handler:
            return self.rpc_handler(method, args)
        if method == "session.stop":
            self.sessions.handle.stop()
            return {"result": "success"}
        return {"error": True, "error_message": "unexpected RPC call"}


class MetasploitServiceTests(unittest.TestCase):
    def test_extra_options_cannot_change_scanned_host_or_port(self):
        exploit = FakeExploit()
        service = MetasploitService(session_timeout=2)
        client = FakeClient(exploit)

        with patch.object(service, "_get_client", return_value=client), patch(
            "app.services.metasploit_service.time.sleep", return_value=None
        ):
            service.run_exploit(
                module_name="exploit/unix/ftp/vsftpd_234_backdoor",
                target_ip="192.0.2.5",
                target_port=21,
                payload_type="none",
                extra_options={
                    "RHOSTS": "192.0.2.99",
                    "RHOST": "192.0.2.99",
                    "RPORT": 80,
                    "ForceExploit": False,
                },
            )

        self.assertEqual(exploit["RHOSTS"], "192.0.2.5")
        self.assertEqual(exploit["RPORT"], 21)
        self.assertFalse(exploit["ForceExploit"])

    def test_success_records_all_new_sessions_from_this_attempt_only(self):
        exploit = FakeExploit()
        service = MetasploitService(session_timeout=0)
        client = FakeClient(exploit)
        module = "exploit/unix/ftp/vsftpd_234_backdoor"
        client.sessions.list = {
            "9": {"type": "shell", "target_host": "192.0.2.5", "via_exploit": module}
        }
        exploit.on_execute = lambda: client.sessions.list.update({
            "10": {"type": "shell", "target_host": "192.0.2.5", "via_exploit": module},
            "11": {"type": "shell", "target_host": "192.0.2.5", "via_exploit": module},
        })

        with patch.object(service, "_get_client", return_value=client), patch(
            "app.services.metasploit_service.time.sleep", return_value=None
        ):
            result = service.run_exploit(
                module_name=module,
                target_ip="192.0.2.5",
                target_port=21,
                payload_type="none",
            )

        self.assertEqual(result["status"], "success")
        self.assertEqual(result["session_ids"], ["10", "11"])

    def test_live_shell_is_preserved_when_first_identity_read_is_empty(self):
        exploit = FakeExploit()
        service = MetasploitService(session_timeout=0)
        client = FakeClient(exploit)
        client.sessions.handle.read_output = ""
        module = "exploit/unix/ftp/vsftpd_234_backdoor"
        exploit.on_execute = lambda: client.sessions.list.update({
            "12": {"type": "shell", "target_host": "192.0.2.5", "via_exploit": module}
        })

        with patch.object(service, "_get_client", return_value=client), patch(
            "app.services.metasploit_service.time.sleep", return_value=None
        ):
            result = service.run_exploit(
                module_name=module,
                target_ip="192.0.2.5",
                target_port=21,
                payload_type="none",
            )

        self.assertEqual(result["status"], "success")
        self.assertEqual(result["session_ids"], ["12"])
        self.assertFalse(result["session_verified"])
        self.assertFalse(client.sessions.handle.stopped)

    def test_live_session_verification_is_fixed_and_close_stops_session(self):
        service = MetasploitService()
        client = FakeClient(FakeExploit())
        client.sessions.list["17"] = {
            "type": "shell", "target_host": "192.0.2.5", "via_exploit": "exploit/test/rce"
        }
        with patch.object(service, "_get_client", return_value=client), patch(
            "app.services.metasploit_service.time.sleep", return_value=None
        ):
            verified = service.verify_session("17")
            closed = service.close_session("17")

        self.assertTrue(verified["verified"])
        self.assertEqual(
            client.sessions.handle.writes,
            ["id; printf '\\n__DAWN_VERIFY_END__\\n'"],
        )
        self.assertTrue(closed)
        self.assertTrue(client.sessions.handle.stopped)

    def test_approved_local_exploit_uses_session_and_never_sets_remote_hosts(self):
        module = "exploit/linux/local/cve_2021_4034_pwnkit_lpe_pkexec"
        exploit = FakeExploit()
        service = MetasploitService(session_timeout=2)
        client = FakeClient(exploit)
        client.sessions.list = {
            "1": {"type": "meterpreter", "target_host": "192.0.2.5", "via_exploit": "entry"}
        }
        info = {
            "options": {
                "SESSION": {"required": True, "default": None},
                "AutoCheck": {"required": False, "default": True},
                "ForceExploit": {"required": False, "default": False},
                "TARGET": {"required": False, "default": 0},
                "WRITABLE_DIR": {"required": True, "default": "/tmp"},
            },
            "references": [["CVE", "2021-4034"]],
            "default_target": 0,
        }
        captured = {}

        def rpc(method, args):
            if method == "module.info":
                return info
            if method == "module.compatible_payloads":
                return {"payloads": ["linux/x64/meterpreter_reverse_tcp"]}
            if method == "module.execute":
                captured.update(args[2])
                client.sessions.list["2"] = {
                    "type": "shell", "target_host": "192.0.2.5", "via_exploit": module,
                }
                return {"job_id": 9, "uuid": "local-job"}
            raise AssertionError("unexpected RPC method: " + method)

        client.call = rpc
        with patch.object(service, "_get_client", return_value=client), patch(
            "app.services.metasploit_service.time.sleep", return_value=None
        ):
            result = service.run_session_exploit(
                module, "1", "192.0.2.5", "192.0.2.2", 45555, "CVE-2021-4034"
            )

        self.assertEqual(result["status"], "success")
        self.assertTrue(result["privilege_escalated"])
        self.assertEqual(result["session_ids"], ["2"])
        self.assertEqual(captured["SESSION"], 1)
        self.assertEqual(captured["PAYLOAD"], "linux/x64/meterpreter_reverse_tcp")
        self.assertTrue(captured["AutoCheck"])
        self.assertFalse(captured["ForceExploit"])
        self.assertNotIn("RHOSTS", captured)
        self.assertNotIn("RHOST", captured)

    def test_nonroot_session_creates_review_only_local_cve_candidates(self):
        service = MetasploitService(session_timeout=0)
        remote_module = "exploit/test/remote_entry"
        local_module = "exploit/linux/local/cve_2021_4034_pwnkit_lpe_pkexec"
        finding = {"port": 443, "service": "https", "product": "test", "version": "1"}
        service.search_exploits = lambda *_args: [{"module": remote_module, "rank": "excellent"}]
        service.search_cve_modules = lambda cve_id: [local_module] if cve_id == "CVE-2021-4034" else []
        service.module_exists = lambda _module: True
        service.run_exploit = lambda **_kwargs: {
            "status": "success", "module": remote_module, "target": "192.0.2.10",
            "port": 443, "session_id": "7", "session_ids": ["7"],
            "session_type": "shell", "output": "session opened",
        }
        service.collect_session_facts = lambda sid: {
            "status": "collected", "session_id": str(sid), "kernel_release": "5.15.0-test",
            "os_name": "Test Linux", "uid": 1000, "is_root": False,
        }
        client = FakeClient(FakeExploit())
        client.call = lambda method, _args: (
            {"options": {"SESSION": {"required": True, "default": None}},
             "references": [["CVE", "2021-4034"]], "rank": "great"}
            if method == "module.info" else
            {"payloads": ["linux/x64/meterpreter_reverse_tcp"]}
        )

        class CveSearch:
            @staticmethod
            def search_cves(_query, limit=5):
                return [{"id": "CVE-2021-4034", "score": 7.8, "severity": "high", "kev": False}]

        class Planner:
            @staticmethod
            def plan_exploits(_findings, _candidates, _target):
                return {"strategy": "initial entry", "plan": [{
                    "module": remote_module, "target_port": 443, "reasoning": "test entry"
                }]}

            @staticmethod
            def analyze_exploitation(_findings, _results, _sessions, _target):
                return {"summary": "session obtained", "risk_level": "high", "compromised": []}

        with patch.object(service, "_get_client", return_value=client):
            result = service.llm_driven_exploit(
                [finding], "192.0.2.10", Planner(), playbook_store=None,
                max_iterations=0, cve_service=CveSearch(), post_exploit=True,
            )

        self.assertEqual(len(result["local_escalation_candidates"]), 1)
        candidate = result["local_escalation_candidates"][0]
        self.assertEqual(candidate["cve_id"], "CVE-2021-4034")
        self.assertEqual(candidate["session_id"], "7")
        self.assertTrue(candidate["requires_operator_approval"])
        self.assertEqual(candidate["status"], "candidate_only_requires_review")

        approved_calls = []

        def nuclear_lpe(**kwargs):
            approved_calls.append(kwargs)
            return {
                "module": kwargs["module_name"], "target": kwargs["target_ip"],
                "port": "local", "session_id": kwargs["session_id"],
                "status": "success", "privilege_escalated": True,
                "evidence": "uid=0(root)", "output": "Local root session confirmed",
            }

        service.run_session_exploit = nuclear_lpe
        with patch.object(service, "_get_client", return_value=client):
            nuclear_result = service.llm_driven_exploit(
                [finding], "192.0.2.10", Planner(), lhost="192.0.2.2", lport=4444,
                max_iterations=0, cve_service=CveSearch(), post_exploit=True,
                nuclear_mode=True,
            )
        self.assertEqual(len(approved_calls), 1)
        self.assertEqual(approved_calls[0]["expected_cve"], "CVE-2021-4034")
        self.assertEqual(nuclear_result["exploit_chain"][-1]["phase"], "nuclear_local_privilege_escalation")
        self.assertTrue(nuclear_result["exploit_chain"][-1]["dependency_verified"])
        self.assertEqual(nuclear_result["confirmed_vulnerabilities"][-1]["proof_type"], "local_privilege_escalation_session")

    def test_nuclear_mode_runs_bounded_exact_reference_local_candidate(self):
        service = MetasploitService(session_timeout=0)
        entry_module = "exploit/test/remote_entry"
        local_module = "exploit/linux/local/cve_2021_4034_pwnkit_lpe_pkexec"
        finding = {"port": 443, "service": "https", "product": "test", "version": "1"}
        service.search_exploits = lambda *_args: [{"module": entry_module, "rank": "excellent"}]
        service.search_cve_modules = lambda cve_id: [local_module] if cve_id == "CVE-2021-4034" else []
        service.module_exists = lambda _module: True
        service.run_exploit = lambda **_kwargs: {
            "status": "success", "module": entry_module, "target": "192.0.2.10",
            "port": 443, "session_id": "7", "session_ids": ["7"],
            "session_type": "shell", "output": "session opened",
        }
        service.collect_session_facts = lambda sid: {
            "status": "collected", "session_id": str(sid), "kernel_release": "5.15.0-test",
            "os_name": "Test Linux", "uid": 1000, "is_root": False,
        }
        client = FakeClient(FakeExploit())
        client.call = lambda method, _args: (
            {"options": {"SESSION": {"required": True, "default": None}},
             "references": [["CVE", "2021-4034"]], "rank": "great"}
            if method == "module.info" else
            {"payloads": ["linux/x64/meterpreter_reverse_tcp"]}
        )
        service._get_client = lambda: client
        ran = []

        def run_local(**kwargs):
            ran.append(kwargs)
            return {
                "module": kwargs["module_name"], "target": kwargs["target_ip"],
                "port": "local", "session_id": kwargs["session_id"],
                "session_ids": [], "status": "success", "privilege_escalated": True,
                "evidence": "uid=0(root)", "output": "Privilege escalation verified",
            }

        service.run_session_exploit = run_local

        class CveSearch:
            @staticmethod
            def search_cves(_query, limit=5):
                return [{"id": "CVE-2021-4034", "score": 7.8, "severity": "high", "kev": False}]

        class Planner:
            @staticmethod
            def plan_exploits(_findings, _candidates, _target):
                return {"strategy": "entry", "plan": [{
                    "module": entry_module, "target_port": 443, "target_host": "192.0.2.10"
                }]}

            @staticmethod
            def analyze_exploitation(_findings, _results, _sessions, _target):
                return {"summary": "nuclear sequence", "risk_level": "critical", "compromised": []}

        result = service.llm_driven_exploit(
            [finding], "192.0.2.10", Planner(), lhost="192.0.2.2", lport=4444,
            max_iterations=0, cve_service=CveSearch(), nuclear_mode=True,
        )

        self.assertEqual(len(ran), 1)
        self.assertEqual(ran[0]["expected_cve"], "CVE-2021-4034")
        self.assertEqual(ran[0]["session_id"], "7")
        self.assertEqual(result["exploit_chain"][-1]["phase"], "nuclear_local_privilege_escalation")
        self.assertEqual(result["exploit_chain"][-1]["status"], "success")
        self.assertEqual(
            result["confirmed_vulnerabilities"][-1]["proof_type"],
            "local_privilege_escalation_session",
        )

    def test_cve_matching_requires_exact_reference_and_service_candidate(self):
        finding = {
            "host": "192.0.2.5",
            "port": 21,
            "service": "ftp",
            "product": "vsftpd",
            "version": "2.3.4",
            "live_cves": [{"id": "CVE-2011-2523", "score": 9.8, "kev": False}],
        }
        candidates = [{"module": "exploit/unix/ftp/vsftpd_234_backdoor"}]
        result = MetasploitService.match_cve_modules(
            finding,
            candidates,
            {"CVE-2011-2523": ["exploit/unix/ftp/vsftpd_234_backdoor"]},
        )

        self.assertEqual(result[0]["status"], "exact_reference_and_service_candidate")
        self.assertEqual(result[0]["matched_modules"], [candidates[0]["module"]])
        false_match = MetasploitService.match_cve_modules(
            finding, candidates, {"CVE-2011-2523": ["exploit/windows/other"]}
        )
        self.assertEqual(false_match[0]["status"], "reference_without_service_candidate")

    def test_adaptive_sequence_replans_after_failure_and_links_cve_evidence(self):
        service = MetasploitService(session_timeout=0)
        first_module = "exploit/test/service_one_cve"
        second_module = "exploit/test/service_two_cve"
        findings = [
            {"port": 81, "service": "http", "product": "one", "version": "1.0",
             "live_cves": [{"id": "CVE-2020-1001", "score": 8.0, "severity": "high"}]},
            {"port": 82, "service": "http", "product": "two", "version": "2.0",
             "live_cves": [{"id": "CVE-2021-2002", "score": 9.1, "severity": "critical", "kev": True}]},
        ]
        service.search_cve_modules = lambda cve: {
            "CVE-2020-1001": [first_module],
            "CVE-2021-2002": [second_module],
        }[cve]
        service.search_exploits = lambda _service, product, _version: [
            {"module": first_module if product == "one" else second_module,
             "description": "test module", "rank": "excellent"}
        ]
        service.module_exists = lambda _module: True
        service.collect_session_facts = lambda sid: {
            "status": "collected", "session_id": str(sid), "kernel_release": "6.0-test"
        }
        results = iter([
            {"status": "success", "output": "session 16 opened", "session_id": "16",
             "session_ids": ["16"], "session_type": "shell", "module": first_module, "port": 81},
            {"status": "success", "output": "session opened", "session_id": "17",
             "session_ids": ["17"], "session_type": "shell", "module": second_module, "port": 82},
        ])
        service.run_exploit = lambda **_kwargs: next(results)

        class Planner:
            @staticmethod
            def plan_exploits(_findings, candidates, _target):
                return {"strategy": "Start with the first service", "plan": [{
                    "module": first_module, "target_port": 81, "reasoning": "initial candidate"
                }]}

            @staticmethod
            def adapt_strategy(_findings, _results, _target, _round, candidates):
                candidate = next(c for c in candidates if c["module"] == second_module)
                return {"continue": True, "next_actions": [{
                    "module": second_module, "target_port": candidate["port"],
                    "reasoning": "try the remaining CVE-linked service",
                }]}

            @staticmethod
            def analyze_exploitation(_findings, _results, _sessions, _target):
                return {"summary": "two-step test", "risk_level": "high", "compromised": []}

        result = service.llm_driven_exploit(
            findings, "192.0.2.50", Planner(), lhost="192.0.2.2", lport=4444,
            max_iterations=1,
        )

        self.assertEqual([step["module"] for step in result["exploit_chain"]], [first_module, second_module])
        self.assertEqual(result["exploit_chain"][1]["preceded_by_sessions"], ["16"])
        self.assertEqual(result["exploit_chain"][1]["cve_ids"], ["CVE-2021-2002"])
        self.assertEqual(result["successful_exploits"], 2)
        self.assertEqual([s["session_id"] for s in result["sessions"]], ["16", "17"])
        self.assertEqual(len(result["cve_module_matches"]), 2)

    def test_adaptive_sequence_preserves_per_host_targets_when_ports_overlap(self):
        service = MetasploitService(session_timeout=0)
        # Named for OpenSSH so it passes product-relevance filtering.
        module = "exploit/test/openssh_module"
        findings = [
            {"host": "192.0.2.10", "port": 22, "service": "ssh", "product": "OpenSSH", "version": "9.0"},
            {"host": "192.0.2.11", "port": 22, "service": "ssh", "product": "OpenSSH", "version": "9.0"},
        ]
        service.search_exploits = lambda *_args: [{"module": module, "rank": "excellent"}]
        service.module_exists = lambda _module: True
        service.run_exploit = lambda **kwargs: {
            "status": "success", "module": module, "target": kwargs["target_ip"],
            "port": 22, "session_id": "s-" + kwargs["target_ip"].rsplit(".", 1)[1],
            "session_ids": ["s-" + kwargs["target_ip"].rsplit(".", 1)[1]],
            "session_type": "shell", "output": "session opened",
        }
        called_hosts = []
        original_run = service.run_exploit

        def capture_run(**kwargs):
            called_hosts.append(kwargs["target_ip"])
            return original_run(**kwargs)

        service.run_exploit = capture_run
        service.collect_session_facts = lambda sid: {"status": "collected", "session_id": sid, "uid": 1000}

        class Planner:
            @staticmethod
            def plan_exploits(_findings, candidates, _target):
                return {"strategy": "one host first", "plan": [{
                    "module": module, "target_host": "192.0.2.10", "target_port": 22,
                }]}

            @staticmethod
            def adapt_strategy(_findings, _results, _target, _round, candidates):
                candidate = next(item for item in candidates if item["host"] == "192.0.2.11")
                return {"continue": True, "next_actions": [{
                    "module": module, "target_host": candidate["host"],
                    "target_port": candidate["port"], "reasoning": "separate scoped host",
                }]}

            @staticmethod
            def analyze_exploitation(_findings, _results, _sessions, _target):
                return {"summary": "two targets", "risk_level": "high", "compromised": []}

        result = service.llm_driven_exploit(
            findings, "192.0.2.10,192.0.2.11", Planner(), max_iterations=1,
            post_exploit=False,
        )

        self.assertEqual(called_hosts, ["192.0.2.10", "192.0.2.11"])
        self.assertEqual([step["host"] for step in result["exploit_chain"]], called_hosts)

    def test_native_cve_proof_fallback_is_confirmed_without_fabricating_session(self):
        service = MetasploitService(session_timeout=0)
        module = "exploit/unix/ftp/vsftpd_234_backdoor"
        finding = {
            "port": 21, "service": "ftp", "product": "vsftpd", "version": "2.3.4",
            "live_cves": [{"id": "CVE-2011-2523", "score": 9.8, "severity": "critical"}],
        }
        service.search_cve_modules = lambda _cve: [module]
        service.search_exploits = lambda *_args: [{"module": module, "rank": "excellent"}]
        service.module_exists = lambda _module: True
        service.run_exploit = lambda **_kwargs: {
            "status": "no_session", "module": module, "target": "192.0.2.50",
            "port": 21, "output": "MSF opened no session", "session_id": None,
        }

        class Planner:
            @staticmethod
            def plan_exploits(_findings, _candidates, _target):
                return {"strategy": "try mapped CVE module", "plan": [{
                    "module": module, "target_port": 21, "reasoning": "exact CVE reference"
                }]}

            @staticmethod
            def analyze_exploitation(_findings, _results, _sessions, _target):
                return {"summary": "no session", "risk_level": "unknown", "compromised": []}

        proof = {"status": "proof_obtained", "provider": "native-test", "evidence": "uid=0(root)"}
        with patch("app.services.metasploit_service.NativeCVEProvider.supports", return_value=True), patch(
            "app.services.metasploit_service.NativeCVEProvider.prove", return_value=proof
        ):
            result = service.llm_driven_exploit(
                [finding], "192.0.2.50", Planner(), max_iterations=0
            )

        self.assertEqual(result["results"][0]["status"], "proof_obtained")
        self.assertEqual(result["sessions"], [])
        self.assertEqual(result["confirmed_vulnerabilities"][0]["proof_type"], "read_only_native_proof")
        self.assertEqual(result["successful_exploits"], 1)


class ProductRelevanceTests(unittest.TestCase):
    """search_exploits must not return modules that target a different product."""

    @staticmethod
    def _service_with_results(results):
        svc = MetasploitService()
        fake = type("C", (), {"modules": type("M", (), {"search": staticmethod(lambda _q: results)})})()
        svc._get_client = lambda: fake
        return svc

    def test_rejects_module_for_different_product(self):
        self.assertFalse(MetasploitService.module_matches_product(
            "exploit/linux/http/webmin_backdoor", "Apache httpd", "http"))

    def test_rejects_icecast_for_apache(self):
        self.assertFalse(MetasploitService.module_matches_product(
            "exploit/windows/http/icecast_header", "Apache httpd", "http"))

    def test_rejects_ssh_module_for_openssh(self):
        self.assertFalse(MetasploitService.module_matches_product(
            "exploit/linux/ssh/mercurial_ssh_exec", "OpenSSH", "ssh"))

    def test_accepts_matching_product(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/linux/ssh/openssh_auth_key", "OpenSSH", "ssh"))

    def test_accepts_matching_apache(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/linux/http/apache_mod_cgi", "Apache httpd", "http"))

    def test_samba_alias_matches_smb_path(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/multi/samba/usermap_script", "Samba smbd", "netbios-ssn"))

    def test_unknown_product_is_kept(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/windows/http/icecast_header", "", "http"))

    def test_generic_module_kept_for_known_product(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/multi/handler", "Apache httpd", "http"))

    def test_rejects_unrelated_ssh_module_for_openssh(self):
        self.assertFalse(MetasploitService.module_matches_product(
            "exploit/linux/ssh/quantum_vmpro_backdoor", "OpenSSH", "ssh"))

    def test_cve_named_module_kept(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/linux/http/appsmith_rce_cve_2024_55964", "Apache httpd", "http"))

    def test_cve_http_module_rejected_for_ssh(self):
        self.assertFalse(MetasploitService.module_matches_product(
            "exploit/linux/http/acronis_cyber_infra_cve_2023_45249", "OpenSSH", "ssh"))

    def test_cve_smb_module_rejected_for_ssh(self):
        self.assertFalse(MetasploitService.module_matches_product(
            "exploit/linux/smb/cve_2020_0796_smbghost", "OpenSSH", "ssh"))

    def test_cve_smb_module_kept_for_smb(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/linux/smb/cve_2020_0796_smbghost", "Samba smbd", "netbios-ssn"))

    def test_web_module_kept_for_unknown_product_web(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/linux/http/webmin_backdoor", "", "http-proxy"))

    def test_webmin_dropped_when_apache_identified(self):
        self.assertFalse(MetasploitService.module_matches_product(
            "exploit/linux/http/webmin_backdoor", "Apache httpd", "http-proxy"))

    def test_apache_module_kept_when_apache_identified(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/linux/http/apache_mod_cgi", "Apache httpd", "http-proxy"))

    def test_unrecognised_product_keeps_module(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/linux/http/webmin_backdoor", "SomeCustomServer", "http"))

    def test_unknown_product_keeps_module(self):
        self.assertTrue(MetasploitService.module_matches_product(
            "exploit/linux/http/webmin_backdoor", "", "http"))

    def test_search_filters_mismatched_modules(self):
        results = [
            {"fullname": "exploit/linux/http/apache_mod_cgi", "name": "x", "rank": "great"},
            {"fullname": "exploit/linux/http/webmin_backdoor", "name": "y", "rank": "excellent"},
            {"fullname": "exploit/windows/http/icecast_header", "name": "z", "rank": "normal"},
        ]
        svc = self._service_with_results(results)
        found = svc.search_exploits("http", "Apache httpd", "")
        names = [f["module"] for f in found]
        self.assertIn("exploit/linux/http/apache_mod_cgi", names)
        self.assertNotIn("exploit/linux/http/webmin_backdoor", names)
        self.assertNotIn("exploit/windows/http/icecast_header", names)


class NmapProductRecoveryTests(unittest.TestCase):
    """Product fallback: nmap's <empty> placeholder and blank products."""

    XML = """<?xml version="1.0"?><nmaprun><host>
      <address addr="192.0.2.9" addrtype="ipv4"/><status state="up"/><ports>
        <port protocol="tcp" portid="8080">
          <state state="open"/>
          <service name="http-proxy" product="&lt;empty&gt;"/>
          <script id="http-server-header" output="&lt;empty&gt;"/>
        </port>
        <port protocol="tcp" portid="9000">
          <state state="open"/>
          <service name="http" product=""/>
          <script id="http-server-header" output="nginx/1.24.0"/>
        </port>
        <port protocol="tcp" portid="9001">
          <state state="open"/>
          <service name="http" product=""/>
        </port>
      </ports></host></nmaprun>"""

    def setUp(self):
        self.findings = NmapRunner._parse_xml_output(NmapRunner(None, timeout=1), self.XML)
        self.by_port = {f["port"]: f for f in self.findings}

    def test_empty_placeholder_is_normalised_to_blank(self):
        self.assertEqual(self.by_port["8080"]["product"], "")

    def test_product_recovered_from_server_header_script(self):
        self.assertEqual(self.by_port["9000"]["product"], "nginx/1.24.0")
        self.assertEqual(self.by_port["9000"]["version"], "1.24.0")

    def test_legitimately_unknown_port_stays_blank(self):
        self.assertEqual(self.by_port["9001"]["product"], "")

    def test_known_service_product_is_preserved(self):
        xml = ('<nmaprun><host><address addr="192.0.2.9"/><status state="up"/><ports>'
               '<port protocol="tcp" portid="22"><state state="open"/>'
               '<service name="ssh" product="OpenSSH" version="10.3"/>'
               '</port></ports></host></nmaprun>')
        finding = NmapRunner._parse_xml_output(NmapRunner(None, timeout=1), xml)[0]
        self.assertEqual(finding["product"], "OpenSSH")
        self.assertEqual(finding["version"], "10.3")


class PlaybookProductMatchTests(unittest.TestCase):
    """A playbook learned for one product must not replay against another."""

    def setUp(self):
        import tempfile
        from app.services.playbook_store import PlaybookStore
        self.tmp = tempfile.TemporaryDirectory()
        self.store = PlaybookStore(self.tmp.name)
        self.store._cache = {"playbooks": {
            "pb-ok": {
                "id": "pb-ok",
                "module": "exploit/linux/http/apache_mod_cgi",
                "fingerprint": {"service": "http", "product": "apache", "version_bucket": "unknown"},
                "stats": {"runs": 3, "successes": 2, "last_success_ts": 9999999999},
            },
            "pb-other": {
                "id": "pb-other",
                "module": "exploit/linux/http/nginx_status_rce",
                "fingerprint": {"service": "http", "product": "nginx", "version_bucket": "unknown"},
                "stats": {"runs": 3, "successes": 2, "last_success_ts": 9999999999},
            },
        }}
        self.store.record_outcome({"service": "http", "product": "Apache httpd", "version": ""},
                                  "exploit/linux/http/apache_mod_cgi", True, "auto", {})
        self.store.record_outcome({"service": "http", "product": "Apache httpd", "version": ""},
                                  "exploit/linux/http/webmin_backdoor", False, "auto", {})

    def tearDown(self):
        self.tmp.cleanup()

    def test_same_product_playbook_returned(self):
        matches = self.store.get_candidates({"service": "http", "product": "Apache httpd", "version": ""})
        modules = [m.get("module") for m in matches]
        self.assertIn("exploit/linux/http/apache_mod_cgi", modules)

    def test_different_product_playbook_not_returned(self):
        matches = self.store.get_candidates({"service": "http", "product": "Apache httpd", "version": "2.4"})
        modules = [m.get("module") for m in matches]
        self.assertNotIn("exploit/linux/http/nginx_status_rce", modules)


if __name__ == "__main__":
    unittest.main()
