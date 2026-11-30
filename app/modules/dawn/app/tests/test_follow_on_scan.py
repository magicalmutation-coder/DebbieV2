import tempfile
import unittest
from unittest.mock import patch

from flask import Flask

from app.api.scan import scan_bp
from app.services.settings_manager import SettingsManager


class FollowOnScanTests(unittest.TestCase):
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
    def test_follow_on_requires_explicit_confirmation(self, _start):
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure(data_dir)
            response = self.make_client(data_dir).post("/api/scan", json={
                "target": "192.0.2.11", "mode": "full_infiltration", "from_session_id": "7",
            })
        self.assertEqual(response.status_code, 400)

    @patch("app.api.scan.threading.Thread.start", return_value=None)
    @patch("app.api.scan.MetasploitService")
    def test_follow_on_is_one_scope_validated_host_and_records_session_origin(self, msf_class, _start):
        msf = msf_class.return_value
        msf.is_available.return_value = True
        msf.get_sessions.return_value = [{"id": "7", "target_host": "192.0.2.10", "type": "shell"}]
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure(data_dir)
            client = self.make_client(data_dir)
            response = client.post("/api/scan", json={
                "target": "192.0.2.11", "mode": "full_infiltration",
                "from_session_id": "7", "operator_confirmed_follow_on": True,
            })
            blocked_range = client.post("/api/scan", json={
                "target": "192.0.2.0/24", "mode": "full_infiltration",
                "from_session_id": "7", "operator_confirmed_follow_on": True,
            })

        self.assertEqual(response.status_code, 202)
        self.assertEqual(blocked_range.status_code, 400)
        self.assertEqual(msf.get_sessions.call_count, 1)

    @patch("app.api.scan.threading.Thread.start", return_value=None)
    @patch("app.api.scan.MetasploitService")
    def test_follow_on_rejects_source_session_that_does_not_match_id(self, msf_class, _start):
        msf = msf_class.return_value
        msf.is_available.return_value = True
        msf.get_sessions.return_value = [{"id": "8", "target_host": "192.0.2.10", "type": "shell"}]
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure(data_dir)
            response = self.make_client(data_dir).post("/api/scan", json={
                "target": "192.0.2.11", "mode": "full_infiltration",
                "from_session_id": "7", "operator_confirmed_follow_on": True,
            })
        self.assertEqual(response.status_code, 409)

    @patch("app.api.scan.threading.Thread.start", return_value=None)
    @patch("app.api.scan.MetasploitService")
    def test_nuclear_mode_requires_flag_and_caps_explicit_hosts(self, msf_class, _start):
        msf = msf_class.return_value
        msf.is_available.return_value = True
        msf.get_sessions.return_value = [{"id": "7", "target_host": "192.0.2.10", "type": "shell"}]
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure(data_dir, allow="192.0.2.0/24")
            client = self.make_client(data_dir)
            base = {
                "mode": "full_infiltration", "from_session_id": "7",
                "operator_confirmed_follow_on": True, "nuclear_mode": True,
            }
            missing_flag = client.post("/api/scan", json={
                **base, "target": "192.0.2.11",
            })
            too_many = client.post("/api/scan", json={
                **base, "nuclear_authorized": True,
                "target": ",".join(f"192.0.2.{i}" for i in range(11, 22)),
            })
            accepted = client.post("/api/scan", json={
                **base, "nuclear_authorized": True,
                "target": "192.0.2.11,192.0.2.12",
            })

        self.assertEqual(missing_flag.status_code, 400)
        self.assertEqual(too_many.status_code, 400)
        self.assertEqual(accepted.status_code, 202)

    @patch("app.api.scan.threading.Thread.start", return_value=None)
    def test_direct_nuclear_scan_requires_flag_and_explicit_hosts(self, _start):
        with tempfile.TemporaryDirectory() as data_dir:
            self.configure(data_dir, allow="192.0.2.0/24")
            client = self.make_client(data_dir)
            missing_flag = client.post("/api/scan", json={
                "target": "192.0.2.11", "mode": "full_infiltration",
                "nuclear_mode": True,
            })
            cidr = client.post("/api/scan", json={
                "target": "192.0.2.0/24", "mode": "full_infiltration",
                "nuclear_mode": True, "nuclear_authorized": True,
            })
            too_many = client.post("/api/scan", json={
                "target": ",".join(f"192.0.2.{i}" for i in range(11, 22)),
                "mode": "full_infiltration",
                "nuclear_mode": True, "nuclear_authorized": True,
            })
            accepted = client.post("/api/scan", json={
                "target": "192.0.2.11,192.0.2.12", "mode": "full_infiltration",
                "nuclear_mode": True, "nuclear_authorized": True,
            })

        self.assertEqual(missing_flag.status_code, 400)
        self.assertEqual(cidr.status_code, 400)
        self.assertEqual(too_many.status_code, 400)
        self.assertEqual(accepted.status_code, 202)


if __name__ == "__main__":
    unittest.main()
