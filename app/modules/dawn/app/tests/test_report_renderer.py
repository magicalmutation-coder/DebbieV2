import tempfile
import unittest

from flask import Flask, render_template_string

from app.services.report_renderer import REPORT_HTML, build_report_context


class ReportRendererTests(unittest.TestCase):
    def test_context_derives_severity_and_distinguishes_sessions_from_proofs(self):
        report = {
            "target": "192.0.2.10",
            "mode": "full_infiltration",
            "scope_guard_enabled": True,
            "started_at": 100,
            "finished_at": 160,
            "findings": [{
                "host": "192.0.2.10",
                "port": 21,
                "service": "ftp",
                "product": "vsftpd",
                "version": "2.3.4",
                "state": "open",
                "live_cves": [{"id": "CVE-2011-2523", "score": 9.8, "severity": "critical"}],
            }],
            "exploit_results": [{
                "status": "proof_obtained",
                "cve_ids": ["CVE-2011-2523"],
                "output": "uid=0(root)",
            }],
        }
        context = build_report_context("scan-1", report)

        self.assertEqual(context["risk_level"], "Critical")
        self.assertEqual(context["severity_counts"]["critical"], 1)
        self.assertEqual(context["sessions_observed"], 0)
        self.assertEqual(context["proofs_observed"], 1)
        self.assertIn("did not create a persistent session", context["executive_summary"])

    def test_template_is_standalone_printable_and_shows_evidence_sections(self):
        app = Flask(__name__)
        context = build_report_context("scan-2", {
            "target": "192.0.2.10",
            "mode": "full_infiltration",
            "findings": [],
            "command": ["nmap", "-sV", "192.0.2.10"],
        })
        with app.app_context():
            html = render_template_string(REPORT_HTML, **context)

        self.assertIn("Print / Save PDF", html)
        self.assertIn("@media print", html)
        self.assertIn("CVE-to-module evidence", html)
        self.assertIn("Adaptive exploitation sequence", html)
        self.assertIn("--muted:#394b5c", html)
        self.assertIn("background:#e2e8ee;color:#172f45", html)
        self.assertNotIn("matrix.css", html)

    def test_live_report_can_attach_verify_or_scope_gated_reopen(self):
        report = {
            "target": "192.0.2.10",
            "mode": "full_infiltration",
            "scope_guard_enabled": True,
            "exploit_results": [{
                "status": "success", "module": "exploit/test/rce", "port": 8080,
                "session_id": "12", "session_type": "shell",
            }],
            "exploit_sessions": [{
                "session_id": "12", "host": "192.0.2.10", "port": 8080,
                "module": "exploit/test/rce", "session_type": "shell",
            }],
        }
        live = build_report_context(
            "scan-3", report, live_sessions=[{"id": "12"}],
            interactive=True, session_liveness_checked=True,
        )
        expired = build_report_context(
            "scan-3", report, live_sessions=[],
            interactive=True, session_liveness_checked=True,
        )
        download = build_report_context("scan-3", report, live_sessions=[], interactive=False)

        self.assertTrue(live["report_sessions"][0]["active"])
        self.assertTrue(expired["reopen_enabled"])
        self.assertFalse(download["interactive"])
        self.assertFalse(download["reopen_enabled"])
        with Flask(__name__).app_context():
            live_html = render_template_string(REPORT_HTML, **live)
            expired_html = render_template_string(REPORT_HTML, **expired)
            download_html = render_template_string(REPORT_HTML, **download)
        self.assertIn("Open session console", live_html)
        self.assertIn("Verify access", live_html)
        self.assertIn("Re-establish session", expired_html)
        self.assertNotIn("Re-establish session", download_html)

    def test_download_report_does_not_claim_session_is_expired(self):
        context = build_report_context("scan-4", {
            "target": "192.0.2.10",
            "exploit_sessions": [{"session_id": "12", "session_type": "shell"}],
        })
        self.assertFalse(context["session_liveness_checked"])
        self.assertFalse(context["report_sessions"][0]["active"])


class CommsTranscriptTests(unittest.TestCase):
    """The report carries the swarm chat as its own page when a campaign exists."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.data_dir = self.tmp.name
        from app.services.chat_board import ChatBoard
        self.board = ChatBoard(self.data_dir, "camp-123")
        self.board.post("Dawn", "plan", "Campaign camp-123 initialised against 192.0.2.10.")
        self.board.post("Rook[smb:445]", "attack", "Attempting exploit/multi/samba/usermap_script.")

    def tearDown(self):
        self.tmp.cleanup()

    def test_transcript_read_from_campaign_id_on_report(self):
        report = {"target": "192.0.2.10", "campaign_id": "camp-123"}
        context = build_report_context("scan-9", report, data_dir=self.data_dir)
        self.assertEqual(context["comms_campaign_id"], "camp-123")
        self.assertEqual(len(context["comms_messages"]), 2)
        self.assertEqual(context["comms_messages"][1]["bot_id"], "Rook[smb:445]")
        self.assertEqual(context["comms_messages"][1]["kind"], "attack")

    def test_swarm_discovery_scan_id_resolves_campaign(self):
        report = {"target": "192.0.2.10"}
        context = build_report_context("swarm-disc-camp-123", report, data_dir=self.data_dir)
        self.assertEqual(context["comms_campaign_id"], "camp-123")
        self.assertEqual(len(context["comms_messages"]), 2)

    def test_no_campaign_yields_empty_transcript_not_an_error(self):
        context = build_report_context("scan-10", {"target": "192.0.2.10"}, data_dir=self.data_dir)
        self.assertEqual(context["comms_messages"], [])
        self.assertEqual(context["comms_campaign_id"], "")

    def test_missing_campaign_file_is_handled(self):
        report = {"target": "192.0.2.10", "campaign_id": "camp-missing"}
        context = build_report_context("scan-11", report, data_dir=self.data_dir)
        self.assertEqual(context["comms_messages"], [])
        self.assertEqual(context["comms_campaign_id"], "camp-missing")

    def test_transcript_is_capped_and_flags_truncation(self):
        for i in range(30):
            self.board.post("Dawn", "info", f"tick {i}")
        report = {"target": "192.0.2.10", "campaign_id": "camp-123"}
        context = build_report_context("scan-12", report, data_dir=self.data_dir, comms_limit=10)
        self.assertEqual(len(context["comms_messages"]), 10)
        self.assertTrue(context["comms_truncated"])
        self.assertEqual(context["comms_messages"][-1]["text"], "tick 29")

    def test_rendered_report_contains_comms_page(self):
        app = Flask(__name__)
        context = build_report_context("scan-13", {
            "target": "192.0.2.10", "campaign_id": "camp-123", "findings": [],
        }, data_dir=self.data_dir)
        with app.app_context():
            html = render_template_string(REPORT_HTML, **context)
        self.assertIn('id="comms"', html)
        self.assertIn("Swarm comms transcript", html)
        self.assertIn("usermap_script", html)
        self.assertIn('href="#comms"', html)

    def test_comms_page_explains_absence_when_no_campaign(self):
        app = Flask(__name__)
        context = build_report_context("scan-14", {
            "target": "192.0.2.10", "findings": [],
        }, data_dir=self.data_dir)
        with app.app_context():
            html = render_template_string(REPORT_HTML, **context)
        self.assertIn('id="comms"', html)
        self.assertIn("No swarm campaign was run", html)


if __name__ == "__main__":
    unittest.main()
