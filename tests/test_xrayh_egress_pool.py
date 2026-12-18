#!/usr/bin/env python3
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "scripts"))
from xrayh_egress_pool import EgressNode, build_pool, normalize_address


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

    def test_empty_pool_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "empty"):
            build_pool()


if __name__ == "__main__":
    unittest.main()
