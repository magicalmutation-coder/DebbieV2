import json
import unittest
from unittest.mock import Mock, patch

from app.services.ai_service import AIAnalyzer


class AIAnalyzerTests(unittest.TestCase):
    def setUp(self):
        self.analyzer = AIAnalyzer()
        self.candidates = [{"id": 1, "module": "exploit/unix/ftp/vsftpd_234_backdoor", "port": 21}]

    def test_ollama_uses_native_json_chat_without_thinking(self):
        response = Mock()
        response.json.return_value = {
            "message": {"content": '{"ok":true}'},
            "prompt_eval_count": 10,
            "eval_count": 5,
        }
        with patch("app.services.ai_service.requests.post", return_value=response) as post:
            result = self.analyzer._call_llm(
                "Return JSON",
                {"provider_id": "ollama", "base_url": "http://ollama:11434", "model": "voidder:latest"},
                max_tokens=100,
            )

        self.assertEqual(result, '{"ok":true}')
        args, kwargs = post.call_args
        self.assertEqual(args[0], "http://ollama:11434/api/chat")
        self.assertFalse(kwargs["json"]["think"])
        self.assertEqual(kwargs["json"]["format"], "json")
        self.assertEqual(kwargs["json"]["options"]["num_predict"], 100)

    def test_plan_resolves_bracketed_candidate_id(self):
        result = self.analyzer._parse_exploit_plan(
            json.dumps({"plan": [{"candidate_id": "[1]", "target_port": "21"}]}),
            self.candidates,
        )
        self.assertEqual(result["plan"][0]["module"], self.candidates[0]["module"])
        self.assertEqual(result["plan"][0]["target_port"], 21)

    def test_adaptation_normalizes_single_action_and_options(self):
        result = self.analyzer._parse_adapt_response(
            json.dumps({
                "continue": "true",
                "next_actions": {
                    "candidate_id": 1,
                    "options": "ForceExploit=true",
                },
            }),
            self.candidates,
        )
        self.assertTrue(result["continue"])
        self.assertEqual(len(result["next_actions"]), 1)
        self.assertEqual(result["next_actions"][0]["options"], {"ForceExploit": True})

    def test_final_report_uses_session_evidence_and_normalizes_schema(self):
        response = json.dumps({
            "summary": "A shell was opened",
            "risk_level": "High",
            "compromised": True,
            "failed_attempts": [{"module": "incorrectly marked failed"}],
            "recommendations": "Patch the service",
        })
        session = {"session_id": "4", "session_type": "shell", "module": "test", "port": 21}
        successful_attempt = {"status": "success", "session_id": "4", "module": "test", "port": 21}
        with patch.object(self.analyzer, "_call_llm", return_value=response):
            result = self.analyzer.analyze_exploitation(
                [], [successful_attempt], [session], "192.0.2.10"
            )

        self.assertEqual(result["risk_level"], "high")
        self.assertEqual(result["compromised"][0]["session_id"], "4")
        self.assertEqual(result["compromised"][0]["host"], "192.0.2.10")
        self.assertEqual(result["failed_attempts"], [])
        self.assertEqual(result["recommendations"], ["Patch the service"])

    def test_final_report_keeps_session_evidence_when_model_is_unavailable(self):
        session = {"session_id": "4", "session_type": "shell", "module": "test", "port": 21}
        with patch.object(self.analyzer, "_call_llm", return_value=None):
            result = self.analyzer.analyze_exploitation([], [], [session], "192.0.2.10")

        self.assertEqual(result["risk_level"], "unknown")
        self.assertEqual(result["compromised"][0]["session_id"], "4")


if __name__ == "__main__":
    unittest.main()
