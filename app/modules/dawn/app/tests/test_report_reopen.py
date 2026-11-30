import tempfile
import unittest

from flask import Flask

from app.api.report import report_bp
from app.services.settings_manager import SettingsManager
from app.storage import PersistenceWriter


class ReportReopenTests(unittest.TestCase):
    def make_client(self, data_dir):
        app = Flask(__name__)
        app.config["DATA_DIR"] = data_dir
        app.register_blueprint(report_bp, url_prefix="/api")
        return app.test_client()

    def test_reopen_requires_explicit_confirmation(self):
        with tempfile.TemporaryDirectory() as data_dir:
            PersistenceWriter(data_dir).write("scan-1", {
                "mode": "full_infiltration",
                "target": "192.0.2.10",
                "exploit_results": [{
                    "status": "success", "module": "exploit/test/rce",
                    "target": "192.0.2.10", "port": 80, "session_id": "1",
                }],
            })
            response = self.make_client(data_dir).post(
                "/api/report/scan-1/reopen-session", json={"attempt_index": 0}
            )

        self.assertEqual(response.status_code, 400)

    def test_reopen_fails_closed_when_scope_guard_is_disabled(self):
        with tempfile.TemporaryDirectory() as data_dir:
            SettingsManager(data_dir).update({"scan": {"scope_enabled": False}})
            PersistenceWriter(data_dir).write("scan-1", {
                "mode": "full_infiltration",
                "target": "192.0.2.10",
                "exploit_results": [{
                    "status": "success", "module": "exploit/test/rce",
                    "target": "192.0.2.10", "port": 80, "session_id": "1",
                }],
            })
            response = self.make_client(data_dir).post(
                "/api/report/scan-1/reopen-session",
                json={"confirm": True, "attempt_index": 0},
            )

        self.assertEqual(response.status_code, 403)
        self.assertIn("scope guard must be enabled", response.get_json()["error"])

    def test_reopen_fails_closed_for_a_target_outside_scope(self):
        with tempfile.TemporaryDirectory() as data_dir:
            SettingsManager(data_dir).update({
                "scan": {"scope_enabled": True, "scope_allow": "192.168.0.0/16"}
            })
            PersistenceWriter(data_dir).write("scan-1", {
                "mode": "full_infiltration",
                "target": "192.0.2.10",
                "exploit_results": [{
                    "status": "success", "module": "exploit/test/rce",
                    "target": "192.0.2.10", "port": 80, "session_id": "1",
                }],
            })
            response = self.make_client(data_dir).post(
                "/api/report/scan-1/reopen-session",
                json={"confirm": True, "attempt_index": 0},
            )

        self.assertEqual(response.status_code, 403)
        self.assertIn("Scope guard blocked", response.get_json()["error"])

    def test_local_escalation_requires_confirmation_and_a_live_scope(self):
        with tempfile.TemporaryDirectory() as data_dir:
            SettingsManager(data_dir).update({"scan": {"scope_enabled": False}})
            PersistenceWriter(data_dir).write("scan-1", {
                "mode": "full_infiltration",
                "target": "192.0.2.10",
                "local_escalation_candidates": [{
                    "host": "192.0.2.10", "session_id": "7",
                    "cve_id": "CVE-2021-4034",
                    "module": "exploit/linux/local/cve_2021_4034_pwnkit_lpe_pkexec",
                    "execution_ready": True, "requires_operator_approval": True,
                }],
            })
            client = self.make_client(data_dir)
            no_confirmation = client.post(
                "/api/report/scan-1/local-escalation",
                json={"candidate_index": 0},
            )
            disabled_scope = client.post(
                "/api/report/scan-1/local-escalation",
                json={"confirm": True, "candidate_index": 0},
            )

        self.assertEqual(no_confirmation.status_code, 400)
        self.assertEqual(disabled_scope.status_code, 403)


if __name__ == "__main__":
    unittest.main()
