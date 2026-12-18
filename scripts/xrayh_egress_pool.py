#!/usr/bin/env python3
"""Canonical XrayH egress node pool primitives shared by dual-stack workflows."""
from __future__ import annotations

import ipaddress
from dataclasses import dataclass
from typing import Iterable


@dataclass(frozen=True)
class EgressNode:
    family: int
    address: str

    @property
    def key(self) -> str:
        return f"{self.family}:{self.address}"


def normalize_address(value: str, family: int) -> str:
    """Validate and canonicalize one globally routable address of *family*."""
    try:
        address = ipaddress.ip_address(value.strip())
    except ValueError as exc:
        raise ValueError(f"invalid IP address: {value!r}") from exc
    if address.version != family:
        raise ValueError(f"address family mismatch: expected IPv{family}, got {value!r}")
    if not address.is_global or address.is_multicast or address.is_loopback:
        raise ValueError(f"address is not globally routable: {value!r}")
    return address.compressed


def build_pool(
    ipv6_addresses: Iterable[str] = (),
    ipv4_addresses: Iterable[str] = (),
) -> list[EgressNode]:
    """Return a deterministic pool: canonical IPv6 nodes first, then IPv4.

    Duplicate addresses are rejected after canonicalization, including equivalent
    IPv6 spellings. IPv4 ingress addresses are deliberately not an input here.
    """
    nodes: list[EgressNode] = []
    seen: set[tuple[int, str]] = set()
    for family, addresses in ((6, ipv6_addresses), (4, ipv4_addresses)):
        for raw in addresses:
            if not raw.strip():
                continue
            address = normalize_address(raw, family)
            key = (family, address)
            if key in seen:
                raise ValueError(f"duplicate IPv{family} egress address: {address}")
            seen.add(key)
            nodes.append(EgressNode(family=family, address=address))
    if not nodes:
        raise ValueError("egress pool is empty")
    return nodes
