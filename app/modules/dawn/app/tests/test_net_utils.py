import unittest
from unittest.mock import patch

from app.services import net_utils


class FakeSocket:
    def __init__(self, blocked_ports):
        self.blocked_ports = blocked_ports
        self.bound = None
        self.closed = False

    def bind(self, address):
        self.bound = address
        if address[1] in self.blocked_ports:
            raise OSError("address already in use")

    def close(self):
        self.closed = True


class NetUtilsTests(unittest.TestCase):
    def test_allocator_skips_ports_already_bound_by_another_process(self):
        probes = []

        def make_socket(*_args):
            probe = FakeSocket({4444})
            probes.append(probe)
            return probe

        with patch.object(net_utils, "_allocated_lports", set()), patch(
            "app.services.net_utils.socket.socket", side_effect=make_socket
        ):
            port = net_utils.allocate_lport(4444, 2)

        self.assertEqual(port, 4445)
        self.assertTrue(all(probe.closed for probe in probes))


class LhostDetectionTests(unittest.TestCase):
    def _env(self, **overrides):
        base = {"LHOST": "", "DAWN_LHOST": "", "DAWN_PUBLIC_HOST": "", "DEBBIE_DOMAIN": ""}
        base.update(overrides)
        return patch.dict("os.environ", base, clear=False)

    def test_explicit_setting_wins(self):
        with self._env(LHOST="10.9.9.9"):
            self.assertEqual(net_utils.detect_lhost("192.168.5.5"), ("192.168.5.5", "setting"))

    def test_environment_value_is_used_when_no_setting(self):
        with self._env(LHOST="192.168.7.7"):
            self.assertEqual(net_utils.detect_lhost(""), ("192.168.7.7", "env:LHOST"))

    def test_bridge_gateway_falls_through_to_route_detection(self):
        with self._env(), patch.object(net_utils, "_resolve_single", return_value="192.168.65.254"), \
                patch.object(net_utils, "_local_address_toward", return_value="192.168.123.152"):
            self.assertEqual(net_utils.detect_lhost("", target="192.168.123.9"),
                             ("192.168.123.152", "route-to-target"))

    def test_routable_gateway_is_preferred_over_route_detection(self):
        with self._env(), patch.object(net_utils, "_resolve_single", return_value="192.168.130.2"), \
                patch.object(net_utils, "_local_address_toward", return_value="192.168.123.152"):
            self.assertEqual(net_utils.detect_lhost("")[1], "docker-host-gateway")

    def test_public_hostname_is_used_as_a_late_fallback(self):
        with self._env(DEBBIE_DOMAIN="adv.example.test"), \
                patch.object(net_utils, "_resolve_single", side_effect=lambda name: {
                    "host.docker.internal": "",
                    "adv.example.test": "93.184.216.34",
                }.get(name, "")), \
                patch.object(net_utils, "_local_address_toward", return_value="172.19.0.2"):
            lhost, source = net_utils.detect_lhost("")
        self.assertEqual(lhost, "93.184.216.34")
        self.assertEqual(source, "public-hostname:adv.example.test")

    def test_bridge_only_environment_falls_back_to_loopback(self):
        with self._env(), patch.object(net_utils, "_resolve_single", return_value=""), \
                patch.object(net_utils, "_local_address_toward", return_value="172.19.0.2"):
            self.assertEqual(net_utils.detect_lhost(""), ("172.19.0.2", "route-to-target-bridge"))

    def test_stale_bridge_setting_is_ignored_and_redetected(self):
        with self._env(LHOST="192.168.7.7"):
            self.assertEqual(net_utils.detect_lhost("172.19.0.2"), ("192.168.7.7", "env:LHOST"))

    def test_stale_bridge_setting_is_the_last_resort(self):
        with self._env(), patch.object(net_utils, "_resolve_single", return_value=""), \
                patch.object(net_utils, "_local_address_toward", return_value=""):
            self.assertEqual(net_utils.detect_lhost("172.19.0.2"), ("172.19.0.2", "stale-setting-bridge"))

    def test_routable_setting_is_never_overridden(self):
        with self._env(LHOST="10.1.1.1"), patch.object(net_utils, "_resolve_single", return_value="192.168.1.1"):
            self.assertEqual(net_utils.detect_lhost("192.168.123.152"), ("192.168.123.152", "setting"))

    def test_bridge_addresses_are_flagged_and_lan_addresses_are_not(self):
        for bridge in ("127.0.0.1", "172.19.0.2", "172.20.0.5", "192.168.65.254", "169.254.1.1"):
            self.assertTrue(net_utils.is_bridge_address(bridge), bridge)
            self.assertIn("cannot call back", net_utils.lhost_warning(bridge))
        for lan in ("192.168.123.152", "10.0.0.5"):
            self.assertFalse(net_utils.is_bridge_address(lan), lan)
            self.assertEqual(net_utils.lhost_warning(lan), "")

    def test_public_address_warning_mentions_forwarding(self):
        warning = net_utils.lhost_warning("93.184.216.34", "public-hostname:adv.example.test")
        self.assertIn("forwarded", warning)
        self.assertIn("public-hostname", warning)


if __name__ == "__main__":
    unittest.main()
