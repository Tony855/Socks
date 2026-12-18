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


def build_xray_config(
    nodes: Iterable[EgressNode],
    start_port: int,
    listen: str,
    protocol: str,
    username: str = "",
    password: str = "",
    uuid: str = "",
    ipv4_strategy: str = "ForceIPv4",
    ipv6_strategy: str = "ForceIPv6",
    socks_udp: bool = True,
) -> dict:
    """Build one Xray batch with an independent outbound for each typed node."""
    import uuid as uuid_module

    nodes = list(nodes)
    if not nodes:
        raise ValueError("egress pool is empty")
    if not 1024 <= start_port <= 65535 or start_port + len(nodes) - 1 > 65535:
        raise ValueError("batch port range is invalid")
    if protocol not in ("socks", "http", "vmess"):
        raise ValueError("unsupported inbound protocol")
    if ipv4_strategy not in ("UseIPv4", "ForceIPv4"):
        raise ValueError("unsupported IPv4 strategy")
    if ipv6_strategy not in ("UseIPv6", "ForceIPv6"):
        raise ValueError("unsupported IPv6 strategy")
    if protocol in ("socks", "http"):
        if not username or not password or ":" in username:
            raise ValueError("SOCKS/HTTP credentials are invalid")
        if any(c in username + password for c in "\\r\\n"):
            raise ValueError("credentials must not contain newlines")
    if protocol == "vmess":
        try:
            if str(uuid_module.UUID(uuid)) != uuid.lower():
                raise ValueError
        except (ValueError, AttributeError):
            raise ValueError("VMess UUID is invalid") from None

    inbounds, outbounds, rules = [], [], []
    for offset, node in enumerate(nodes):
        # Re-validate even caller-created EgressNode instances.
        address = normalize_address(node.address, node.family)
        port = start_port + offset
        inbound_tag = f"ipv4-in-{port}"
        outbound_tag = f"ipv{node.family}-out-{port}"
        if protocol == "socks":
            settings = {"auth": "password", "accounts": [{"user": username, "pass": password}], "udp": bool(socks_udp)}
        elif protocol == "http":
            settings = {"accounts": [{"user": username, "pass": password}]}
        else:
            settings = {"clients": [{"id": uuid, "alterId": 0}]}
        inbound = {"listen": listen, "port": port, "protocol": protocol, "tag": inbound_tag, "settings": settings}
        if protocol == "vmess":
            inbound["streamSettings"] = {"network": "tcp"}
        inbounds.append(inbound)
        strategy = ipv4_strategy if node.family == 4 else ipv6_strategy
        outbounds.append({
            "protocol": "freedom",
            "tag": outbound_tag,
            "sendThrough": address,
            "streamSettings": {"sockopt": {"domainStrategy": strategy}},
        })
        rules.append({"type": "field", "inboundTag": [inbound_tag], "outboundTag": outbound_tag})

    return {
        "log": {"loglevel": "warning", "access": "/var/log/xrayH-ipv6/access.log", "error": "/var/log/xrayH-ipv6/error.log"},
        "inbounds": inbounds,
        "outbounds": outbounds,
        "routing": {"rules": rules},
    }
