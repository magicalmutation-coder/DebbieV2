import unittest
from unittest.mock import patch

from app.services.scope_guard import ScopeGuard


class ScopeGuardTests(unittest.TestCase):
    def guard(self, allow="", deny=""):
        return ScopeGuard({"scope_enabled": True, "scope_allow": allow, "scope_deny": deny})

    def test_cidr_inside_allowlist_is_allowed(self):
        result = self.guard(allow="10.0.0.0/8").check("10.1.0.0/16")
        self.assertTrue(result["allowed"])

    def test_cidr_must_fit_entirely_inside_allowlist(self):
        result = self.guard(allow="10.1.0.0/24").check("10.1.0.0/16")
        self.assertFalse(result["allowed"])

    def test_any_overlap_with_denylist_blocks_cidr(self):
        result = self.guard(allow="10.0.0.0/8", deny="10.2.0.0/16").check("10.0.0.0/14")
        self.assertFalse(result["allowed"])

    @patch("app.services.scope_guard.resolve_host", return_value=["10.1.1.10", "192.0.2.10"])
    def test_every_hostname_address_must_be_in_allowlist(self, _resolve_host):
        result = self.guard(allow="10.0.0.0/8").check("multi-answer.example")
        self.assertFalse(result["allowed"])

    @patch("app.services.scope_guard.resolve_host", return_value=["10.1.1.10", "10.2.1.10"])
    def test_hostname_with_all_addresses_in_allowlist_is_allowed(self, _resolve_host):
        result = self.guard(allow="10.0.0.0/8").check("multi-answer.example")
        self.assertTrue(result["allowed"])
        self.assertEqual(result["resolved_targets"], ["10.1.1.10", "10.2.1.10"])

    def test_authorized_cidr_is_returned_for_scanning_without_dns_recheck(self):
        result = self.guard(allow="10.0.0.0/8").check("10.1.0.0/16")
        self.assertEqual(result["resolved_targets"], ["10.1.0.0/16"])

    @patch("app.services.scope_guard.resolve_host", return_value=[])
    def test_unresolvable_target_is_blocked_when_scope_rules_exist(self, _resolve_host):
        result = self.guard(allow="10.0.0.0/8").check("missing.example")
        self.assertFalse(result["allowed"])


if __name__ == "__main__":
    unittest.main()
