#!/usr/bin/env python3
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "scripts"))
from xrayh_egress_pool import EgressNode, build_pool, normalize_address, build_xray_config


class EgressPoolTests(unittest.TestCase):
    def test_ipv6_only_pool_preserves_canonical_order(self):
        nodes = build_pool(["2606:4700:4700:0:0:0:0:1111", "2001:4860:4860::8888"])
        self.assertEqual(nodes, [
            EgressNode(6, "2606:4700:4700::1111"),
            EgressNode(6, "2001:4860:4860::8888"),
        ])

    def test_ipv4_only_pool(self):
        nodes = build_pool(ipv4_addresses=["1.1.1.1", "8.8.8.8"])
        self.assertEqual([(n.family, n.address) for n in nodes],
                         [(4, "1.1.1.1"), (4, "8.8.8.8")])

    def test_dual_stack_keeps_ipv6_before_ipv4(self):
        nodes = build_pool(["2606:4700:4700::1111"], ["1.1.1.1"])
        self.assertEqual([n.key for n in nodes],
                         ["6:2606:4700:4700::1111", "4:1.1.1.1"])

    def test_duplicate_ipv6_after_normalization_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "duplicate IPv6"):
            build_pool(["2606:4700:4700::1111",
                        "2606:4700:4700:0:0:0:0:1111"])

    def test_wrong_family_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "family mismatch"):
            build_pool(["1.1.1.1"])

    def test_private_or_reserved_addresses_are_rejected(self):
        for address, family in (("192.168.1.1", 4), ("10.0.0.1", 4),
                                ("2001:db8::1", 6), ("::1", 6)):
            with self.subTest(address=address):
                with self.assertRaises(ValueError):
                    normalize_address(address, family)

    def test_xray_config_uses_family_specific_sendthrough_and_strategy(self):
        nodes = build_pool(["2606:4700:4700::1111"], ["1.1.1.1"])
        config = build_xray_config(
            nodes, 21080, "192.0.2.10", "socks", "socksadmin", "secret",
            ipv4_strategy="UseIPv4", ipv6_strategy="ForceIPv6")
        self.assertEqual([x["sendThrough"] for x in config["outbounds"]],
                         ["2606:4700:4700::1111", "1.1.1.1"])
        self.assertEqual(
            [x["streamSettings"]["sockopt"]["domainStrategy"] for x in config["outbounds"]],
            ["ForceIPv6", "UseIPv4"])
        self.assertEqual([x["port"] for x in config["inbounds"]], [21080, 21081])

    def test_xray_config_rejects_family_strategy_mismatch(self):
        nodes = build_pool(ipv4_addresses=["1.1.1.1"])
        with self.assertRaisesRegex(ValueError, "IPv4 strategy"):
            build_xray_config(nodes, 21080, "127.0.0.1", "socks", "u", "p",
                              ipv4_strategy="ForceIPv6")

    def test_xray_config_rejects_invalid_port_range(self):
        nodes = build_pool(["2606:4700:4700::1111", "2001:4860:4860::8888"])
        with self.assertRaisesRegex(ValueError, "port range"):
            build_xray_config(nodes, 65535, "127.0.0.1", "socks", "u", "p")

    def test_empty_pool_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "empty"):
            build_pool()


if __name__ == "__main__":
    unittest.main()
