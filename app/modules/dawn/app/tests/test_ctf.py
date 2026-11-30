import tempfile
import unittest
from unittest.mock import patch

from flask import Flask

from app.api.ctf import ctf_bp
from app.api.scan import scan_bp
from app.services.metasploit_service import MetasploitService
from app.services.settings_manager import SettingsManager
from app.storage import PersistenceWriter


class FakeFlagSessionHandle:
    def __init__(self, output):
        self.output = output
        self.writes = []

    def write(self, command):
        self.writes.append(command)

    def read(self):
        return self.output


class FakeFlagSessions:
    def __init__(self, listing, output=""):
        self.list = listing
        self.handle = FakeFlagSessionHandle(output)

    def session(self, _sid):
        return self.handle


class FakeFlagClient:
    def __init__(self, listing, output=""):
        self.sessions = FakeFlagSessions(listing, output)

    def call(self, method, args):
        if method == "session.stop":
            return {"result": "success"}
        return {"error": True, "error_message": "unexpected RPC call"}


class CtfGateTests(unittest.TestCase):
    def make_client(self, data_dir):
        app = Flask(__name__)
        app.config["DATA_DIR"] = data_dir
        app.config["RAG_CORPUS_DIR"] = data_dir
        app.register_blueprint(scan_bp, url_prefix="/api")
        return app.test_client()

    def configure(self, data_dir, allow="192.0.2.0/24"):
        SettingsManager(data_dir).update({
            "scan": {
                "scope_enabled": True,
                "scope_allow": allow,
                "scope_deny": "",
                "auto_exploit": True,
                "dry_run": False,
            }
        })

    @patch("app.api.scan.threading.Thread.start", return_value=None)
    def test_direct_ctf_scan_requires_flag_and_explicit_hosts(self, _start):
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure(data_dir, allow="192.0.2.0/24")
            client = self.make_client(data_dir)
            missing_flag = client.post("/api/scan", json={
                "target": "192.0.2.11", "mode": "full_infiltration", "ctf_mode": True,
            })
            phrase_is_ignored = client.post("/api/scan", json={
                "target": "192.0.2.11", "mode": "full_infiltration", "ctf_mode": True,
                "nuclear_authorized": True, "authorization_phrase": "open sesame",
            })
            cidr = client.post("/api/scan", json={
                "target": "192.0.2.0/24", "mode": "full_infiltration", "ctf_mode": True,
                "nuclear_authorized": True,
            })
            too_many = client.post("/api/scan", json={
                "target": ",".join(f"192.0.2.{i}" for i in range(11, 22)),
                "mode": "full_infiltration", "ctf_mode": True,
                "nuclear_authorized": True,
            })
            accepted = client.post("/api/scan", json={
                "target": "192.0.2.11", "mode": "full_infiltration", "ctf_mode": True,
                "nuclear_authorized": True,
            })

        self.assertEqual(missing_flag.status_code, 400)
        self.assertEqual(phrase_is_ignored.status_code, 202)
        self.assertEqual(cidr.status_code, 400)
        self.assertEqual(too_many.status_code, 400)
        self.assertEqual(accepted.status_code, 202)

    @patch("app.api.scan.threading.Thread.start", return_value=None)
    def test_plain_scan_is_not_blocked_by_ctf_gate(self, _start):
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure(data_dir, allow="192.0.2.0/24")
            response = self.make_client(data_dir).post("/api/scan", json={
                "target": "192.0.2.11", "mode": "passive",
            })
        self.assertEqual(response.status_code, 202)


class CaptureFlagsTests(unittest.TestCase):
    def test_flag_hunt_parses_marker_blocks_and_bounds_content(self):
        service = MetasploitService(session_timeout=1)
        listing = {"5": {"type": "shell", "target_host": "192.0.2.5"}}
        output = (
            "__DAWN_FLAG_FILE__ /root/flag.txt\n"
            "CTF{look_ma_im_in}\n\n"
            "__DAWN_FLAG_FILE__ /opt/secret.txt\n"
            "s3cr3t\n\n"
            "__DAWN_FLAG_END__\n"
        )
        client = FakeFlagClient(listing, output)
        with patch.object(service, "_get_client", return_value=client), patch(
            "app.services.metasploit_service.time.sleep", return_value=None
        ):
            flags = service.capture_flags("5", host="192.0.2.5")

        self.assertEqual(len(flags), 2)
        self.assertEqual(flags[0]["path"], "/root/flag.txt")
        self.assertEqual(flags[0]["content"], "CTF{look_ma_im_in}")
        self.assertEqual(flags[0]["host"], "192.0.2.5")
        self.assertEqual(flags[1]["path"], "/opt/secret.txt")
        self.assertTrue(client.sessions.handle.writes)
        self.assertIn("find / -xdev", client.sessions.handle.writes[0])

    def test_flag_hunt_ignores_unknown_and_non_shell_sessions(self):
        service = MetasploitService(session_timeout=1)
        client = FakeFlagClient({"9": {"type": "meterpreter", "target_host": "192.0.2.9"}})
        with patch.object(service, "_get_client", return_value=client):
            self.assertEqual(service.capture_flags("9"), [])
            self.assertEqual(service.capture_flags("404"), [])


class HuntFlagsEndpointTests(unittest.TestCase):
    def make_client(self, data_dir):
        app = Flask(__name__)
        app.config["DATA_DIR"] = data_dir
        app.config["RAG_CORPUS_DIR"] = data_dir
        app.register_blueprint(ctf_bp, url_prefix="/api")
        return app.test_client()

    @patch("app.api.ctf.MetasploitService")
    @patch("app.api.scan.threading.Thread.start", return_value=None)
    def test_hunt_flags_merges_and_persists_from_live_sessions(self, _start, msf_class):
        msf = msf_class.return_value
        msf.is_available.return_value = True
        msf.get_sessions.return_value = [{"id": "5"}]
        msf.capture_flags.return_value = [{
            "host": "192.0.2.11", "path": "/root/flag.txt",
            "content": "CTF{endpoint}", "session_id": "5", "captured_at": 1.0,
        }]
        with tempfile.TemporaryDirectory() as data_dir:
            SettingsManager(data_dir).update({"scan": {
                "scope_enabled": True, "scope_allow": "192.0.2.0/24",
                "scope_deny": "", "auto_exploit": True, "dry_run": False,
            }})
            PersistenceWriter(data_dir).write("scan123", {
                "target": "192.0.2.11",
                "exploit_sessions": [{"session_id": "5", "host": "192.0.2.11"}],
                "ctf_mode": True,
            })
            client = self.make_client(data_dir)

            missing = client.post("/api/ctf/hunt-flags", json={})
            response = client.post("/api/ctf/hunt-flags", json={"scan_id": "scan123"})
            client.post("/api/ctf/hunt-flags", json={"scan_id": "scan123"})

            saved = PersistenceWriter(data_dir).read("scan123")

        self.assertEqual(missing.status_code, 400)
        self.assertEqual(response.status_code, 200)
        payload = response.get_json()
        self.assertEqual(payload["captured"], 1)
        self.assertEqual(payload["sessions_checked"], 1)
        self.assertEqual(len(saved.get("ctf_flags", [])), 1)
        self.assertEqual(msf.capture_flags.call_count, 2)

    @patch("app.api.ctf.MetasploitService")
    @patch("app.api.scan.threading.Thread.start", return_value=None)
    def test_hunt_flags_skips_dead_and_out_of_scope_sessions(self, _start, msf_class):
        msf = msf_class.return_value
        msf.is_available.return_value = True
        msf.get_sessions.return_value = []
        with tempfile.TemporaryDirectory() as data_dir:
            SettingsManager(data_dir).update({"scan": {
                "scope_enabled": True, "scope_allow": "192.0.2.0/24",
                "scope_deny": "", "auto_exploit": True, "dry_run": False,
            }})
            PersistenceWriter(data_dir).write("scan456", {
                "target": "192.0.2.11",
                "exploit_sessions": [{"session_id": "7", "host": "192.0.2.11"}],
            })
            response = self.make_client(data_dir).post(
                "/api/ctf/hunt-flags", json={"scan_id": "scan456"})

        payload = response.get_json()
        self.assertEqual(response.status_code, 200)
        self.assertEqual(payload["captured"], 0)
        self.assertEqual(payload["skipped"][0]["reason"], "not_live")
        msf.capture_flags.assert_not_called()


if __name__ == "__main__":
    unittest.main()
