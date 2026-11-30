import tempfile
import unittest
from pathlib import Path

from flask import Flask

from app.api.resources import resources_bp


class ResourcesEndpointTests(unittest.TestCase):
    def make_client(self, third_party_dir):
        app = Flask(__name__)
        app.config["THIRD_PARTY_DIR"] = third_party_dir
        app.register_blueprint(resources_bp, url_prefix="/api")
        return app.test_client()

    def test_inventory_reports_categories_and_counts(self):
        with tempfile.TemporaryDirectory() as tp:
            seclists = Path(tp) / "seclists" / "Passwords" / "Common-Credentials"
            seclists.mkdir(parents=True)
            (seclists / "10k-most-common.txt").write_text("admin\npassword\n")
            (Path(tp) / "seclists" / "Discovery").mkdir(parents=True)
            (Path(tp) / "payloadsallthethings").mkdir()

            response = self.make_client(tp).get("/api/resources?refresh=1")
            payload = response.get_json()

        self.assertEqual(response.status_code, 200)
        by_id = {r["id"]: r for r in payload["resources"]}
        self.assertTrue(by_id["seclists"]["exists"])
        categories = {c["name"]: c for c in by_id["seclists"]["categories"]}
        self.assertIn("Passwords", categories)
        children = {c["name"]: c for c in categories["Passwords"]["children"]}
        self.assertEqual(children["Common-Credentials"]["files"], 1)
        self.assertTrue(by_id["payloadsallthethings"]["exists"])
        self.assertEqual(payload["third_party_dir"], tp)

    def test_missing_imports_report_exists_false(self):
        with tempfile.TemporaryDirectory() as tp:
            response = self.make_client(tp).get("/api/resources?refresh=1")
            payload = response.get_json()

        self.assertEqual(response.status_code, 200)
        for resource in payload["resources"]:
            if resource["id"] in ("seclists", "payloadsallthethings"):
                self.assertFalse(resource["exists"])
                self.assertEqual(resource["categories"], [])


if __name__ == "__main__":
    unittest.main()
