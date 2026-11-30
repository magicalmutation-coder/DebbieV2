import tempfile
import unittest
from unittest.mock import patch

from flask import Flask

from app.api import scan as scan_api
from app.api.scan import scan_bp


class LiveScanApiTests(unittest.TestCase):
    def make_client(self, data_dir):
        app = Flask(__name__)
        app.config["DATA_DIR"] = data_dir
        app.config["RAG_CORPUS_DIR"] = data_dir
        app.register_blueprint(scan_bp, url_prefix="/api")
        return app.test_client()

    @patch("app.api.scan.threading.Thread.start", return_value=None)
    def test_active_scan_feed_includes_new_scan_and_progress_cursor(self, _thread_start):
        with tempfile.TemporaryDirectory() as data_dir:
            client = self.make_client(data_dir)
            started = client.post("/api/scan", json={"target": "192.0.2.4", "mode": "passive"})
            self.assertEqual(started.status_code, 202)
            scan_id = started.get_json()["scan_id"]

            active = client.get("/api/scan/active").get_json()["scans"]
            scan = next(item for item in active if item["scan_id"] == scan_id)
            progress = client.get("/api/scan/progress/" + scan_id).get_json()

            self.assertEqual(scan["status"], "running")
            self.assertEqual(scan["target"], "192.0.2.4")
            self.assertEqual(scan["progress_count"], 1)
            self.assertEqual(scan["progress_start"], 0)
            self.assertEqual(progress["progress_count"], 1)
            self.assertTrue(progress["progress"][0].startswith("Starting passive scan"))

            with scan_api._progress_lock:
                scan_api._scan_status.pop(scan_id, None)
                scan_api._scan_started_at.pop(scan_id, None)
                scan_api._scan_target.pop(scan_id, None)
                scan_api._scan_mode.pop(scan_id, None)
                scan_api._progress_store.pop(scan_id, None)
                scan_api._progress_total.pop(scan_id, None)


if __name__ == "__main__":
    unittest.main()
