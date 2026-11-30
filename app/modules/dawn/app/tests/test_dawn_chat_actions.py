import tempfile
import unittest

from app.services.dawn_agent import DawnAgent


class _Settings:
    def get_scan_config(self):
        return {"scope_enabled": False, "scope_allow": "", "scope_deny": "", "auto_exploit": False}


class _AI:
    llm_timeout = 5

    def __init__(self):
        self.calls = 0

    def _get_config(self):
        return {"base_url": "http://model.example"}

    def _call_llm(self, *args, **kwargs):
        self.calls += 1
        raise AssertionError("explicit commands must not wait on the LLM")


class DawnChatActionTests(unittest.TestCase):
    def make_agent(self, **kwargs):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        ai = _AI()
        agent = DawnAgent(temp.name, _Settings(), ai, **kwargs)
        return agent, ai

    def test_explicit_scan_is_deterministic_and_fast(self):
        agent, ai = self.make_agent()
        captured = {}

        def execute(action, message):
            captured["action"] = action
            captured["message"] = message
            return {"ok": True, "scan_id": "scan-live-1", "target": action["target"], "mode": action["mode"]}

        agent._execute = execute
        result = agent.chat("Please run a passive scan on 192.168.4.0/24")

        self.assertEqual(captured["action"]["action"], "scan")
        self.assertEqual(captured["action"]["target"], "192.168.4.0/24")
        self.assertEqual(captured["action"]["mode"], "passive")
        self.assertEqual(ai.calls, 0)
        self.assertTrue(result["action_result"]["ok"])
        self.assertIn("scan-liv", result["reply"])

    def test_service_detection_language_selects_intrusive_mode(self):
        agent, _ = self.make_agent()
        action = agent._fallback_action("Run service detection on 192.168.4.0/24")
        self.assertEqual(action["action"], "scan")
        self.assertEqual(action["mode"], "intrusive")

    def test_explicit_negative_scan_request_is_not_auto_executed(self):
        agent, _ = self.make_agent()
        self.assertIsNone(agent._fallback_action("Do not scan 192.168.4.0/24 yet"))

    def test_stop_swarm_without_id_stops_the_latest_active_campaign(self):
        class Orchestrator:
            def __init__(self):
                self.stopped = []

            def list_campaigns(self):
                return [
                    {"campaign_id": "old", "status": "completed"},
                    {"campaign_id": "live-42", "status": "running"},
                ]

            def stop(self, campaign_id):
                self.stopped.append(campaign_id)
                return True

        orchestrator = Orchestrator()
        agent, _ = self.make_agent(orchestrator=orchestrator)
        result = agent._execute({"action": "stop_swarm", "campaign_id": None}, "stop the swarm")
        self.assertTrue(result["ok"])
        self.assertEqual(orchestrator.stopped, ["live-42"])


if __name__ == "__main__":
    unittest.main()
