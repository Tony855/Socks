#!/usr/bin/env python3
"""Read-only production acceptance for XrayH-ipv6.sh multi-process batches."""
import argparse
import concurrent.futures
import ipaddress
import json
import os
import pathlib
import re
import shlex
import subprocess
import sys
import tempfile

SERVICE_PREFIX = "xrayH-ipv6-batch-"
BATCH_RE = re.compile(r"^batch-(\d+)\.json$")
UNIT_RE = re.compile(r"^xrayH-ipv6-batch-(\d+)\.service$")


def run(args, timeout=20):
    return subprocess.run(args, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=timeout, check=False)


def main():
    parser = argparse.ArgumentParser(
        description="Read-only checks for XrayH-ipv6.sh batch services.")
    parser.add_argument("--quick", action="store_true",
                        help="skip real HTTPS proxy egress probes")
    parser.add_argument("--network", action="store_true",
                        help="probe each SOCKS/HTTP inbound through its proxy")
    parser.add_argument("--config-dir", default=os.environ.get(
        "XRAYH_IPV6_CONFIG_DIR", "/etc/xrayH-ipv6"))
    parser.add_argument("--unit-dir", default=os.environ.get(
        "XRAYH_IPV6_UNIT_DIR", "/etc/systemd/system"))
    parser.add_argument("--xray-bin", default=os.environ.get(
        "XRAY_BIN", "/usr/local/bin/xray"))
    parser.add_argument("--listen-ipv4", default=None,
                        help="override the listen address used for proxy probes")
    args = parser.parse_args()
    network = args.network or not args.quick
    config_dir = pathlib.Path(args.config_dir)
    unit_dir = pathlib.Path(args.unit_dir)
    xray_bin = args.xray_bin
    failures = []

    def check(ok, message):
        print(("[PASS] " if ok else "[FAIL] ") + message)
        if not ok:
            failures.append(message)
        return ok

    def command_ok(argv, label, timeout=30):
        try:
            result = run(argv, timeout)
            return check(result.returncode == 0, label)
        except Exception as exc:
            return check(False, f"{label}: {exc}")

    if os.geteuid() != 0:
        print("Run as root: sudo python3 scripts/xrayh-ipv6-production-acceptance.py",
              file=sys.stderr)
        return 2

    for name in ("python3", "ip", "ss", "systemctl"):
        if not check(__import__("shutil").which(name) is not None,
                     f"required command available: {name}"):
            return 2
    check(os.path.isfile(xray_bin) and os.access(xray_bin, os.X_OK),
          f"Xray binary executable: {xray_bin}")
    if not config_dir.is_dir() or not unit_dir.is_dir():
        check(False, "batch config directory or systemd unit directory missing")
        return 1

    configs = {}
    units = {}
    for path in config_dir.iterdir():
        match = BATCH_RE.match(path.name)
        if match and path.is_file():
            configs[int(match.group(1))] = path
    for path in unit_dir.iterdir():
        match = UNIT_RE.match(path.name)
        if match and path.is_file():
            units[int(match.group(1))] = path

    if not configs:
        check(False, f"no batch config found in {config_dir}")
        return 1
    indexes = sorted(configs)
    check(indexes == list(range(1, len(indexes) + 1)),
          "batch config indexes are contiguous from 1")
    check(set(configs) == set(units),
          "batch config and systemd unit sets match (no orphan files)")
    if set(configs) != set(units):
        print("       configs:", sorted(configs), "units:", sorted(units))

    local_ipv6 = set()
    try:
        result = run(["ip", "-o", "-6", "addr", "show", "scope", "global"])
        if result.returncode:
            raise RuntimeError(result.stderr.strip() or "ip command failed")
        for line in result.stdout.splitlines():
            fields = line.split()
            if "inet6" not in fields:
                continue
            token = fields[fields.index("inet6") + 1]
            flags = set(fields[4:])
            if flags.intersection({"temporary", "tentative", "dadfailed", "deprecated"}):
                continue
            try:
                address = ipaddress.ip_interface(token).ip
                if address.is_global:
                    local_ipv6.add(str(address))
            except ValueError:
                continue
        check(True, f"read {len(local_ipv6)} usable global IPv6 address(es) from local interfaces")
    except Exception as exc:
        check(False, f"cannot inspect local IPv6 addresses: {exc}")

    try:
        tcp_result = run(["ss", "-H", "-lnt"])
        udp_result = run(["ss", "-H", "-lnu"])
        if tcp_result.returncode or udp_result.returncode:
            raise RuntimeError(tcp_result.stderr.strip() or udp_result.stderr.strip() or "ss command failed")
        def listener_ports(output):
            ports = set()
            for line in output.splitlines():
                fields = line.split()
                if len(fields) < 4:
                    continue
                match = re.search(r":(\\d+)$", fields[3])
                if match:
                    ports.add(int(match.group(1)))
            return ports
        listening = listener_ports(tcp_result.stdout)
        udp_listening = listener_ports(udp_result.stdout)
    except Exception as exc:
        check(False, f"cannot inspect TCP/UDP listeners: {exc}")
        listening, udp_listening = set(), set()


    records = []
    for batch_index in indexes:
        config_path = configs[batch_index]
        unit_path = units.get(batch_index)
        if unit_path is None:
            continue
        try:
            mode = config_path.stat().st_mode & 0o777
            check((mode & 0o007) == 0 and (mode & 0o020) == 0,
                  f"{config_path.name} is not world-accessible or group-writable")
            config = json.loads(config_path.read_text(encoding="utf-8"))
            inbounds = config.get("inbounds")
            outbounds = config.get("outbounds")
            rules = config.get("routing", {}).get("rules")
            if not all(isinstance(value, list) for value in (inbounds, outbounds, rules)):
                raise ValueError("inbounds/outbounds/routing.rules must be arrays")
            check(bool(inbounds), f"batch {batch_index}: has at least one inbound")
            by_tag = {}
            for outbound in outbounds:
                tag = outbound.get("tag")
                if tag:
                    if tag in by_tag:
                        raise ValueError(f"duplicate outbound tag {tag}")
                    by_tag[tag] = outbound
            all_inbound_tags = set()
            for inbound in inbounds:
                protocol = inbound.get("protocol")
                if protocol not in ("socks", "http", "vmess"):
                    raise ValueError(f"unsupported inbound protocol: {protocol}")
                listen = inbound.get("listen")
                port = int(inbound.get("port", 0))
                if not isinstance(listen, str) or not listen or not 1024 <= port <= 65535:
                    raise ValueError(f"invalid listener on port {port}")
                tag = inbound.get("tag")
                if not tag or tag in all_inbound_tags:
                    raise ValueError(f"missing or duplicate inbound tag: {tag}")
                all_inbound_tags.add(tag)
                candidates = [rule for rule in rules if tag in rule.get("inboundTag", [])]
                if len(candidates) != 1:
                    raise ValueError(f"{tag}: expected exactly one routing rule")
                outbound = by_tag.get(candidates[0].get("outboundTag"))
                if not outbound or outbound.get("protocol") != "freedom":
                    raise ValueError(f"{tag}: routing target is not a freedom outbound")
                address = str(ipaddress.IPv6Address(outbound.get("sendThrough", "")))
                if not ipaddress.IPv6Address(address).is_global:
                    raise ValueError(f"{tag}: sendThrough is not a global IPv6")
                check(address in local_ipv6,
                      f"batch {batch_index} port {port}: source IPv6 assigned locally ({address})")
                check(port in listening,
                      f"batch {batch_index} TCP listener {listen}:{port}")
                if protocol == "socks" and inbound.get("settings", {}).get("udp") is True:
                    check(port in udp_listening,
                          f"batch {batch_index} SOCKS UDP listener {listen}:{port}")
                records.append({
                    "batch": batch_index, "port": port, "listen": listen,
                    "protocol": protocol, "address": address,
                    "inbound": inbound, "config": config_path
                })
            check(True, f"batch {batch_index}: {len(inbounds)} inbound/outbound mappings inspected")
            unit_text = unit_path.read_text(encoding="utf-8")
            expected_config = str(config_path)
            check(expected_config in unit_text and "ExecStart=" in unit_text,
                  f"{unit_path.name} starts Xray with {config_path.name}")
            command_ok(["systemctl", "is-active", "--quiet", unit_path.name],
                       f"{unit_path.name} is active")
            command_ok(["systemctl", "is-enabled", "--quiet", unit_path.name],
                       f"{unit_path.name} is enabled at boot")
            command_ok([xray_bin, "run", "-test", "-config", str(config_path)],
                       f"Xray validates {config_path.name}", timeout=40)
        except Exception as exc:
            check(False, f"batch {batch_index} config invalid: {exc}")

    ports = [item["port"] for item in records]
    addresses = [item["address"] for item in records]
    check(len(ports) == len(set(ports)), "all inbound ports are unique")
    check(len(addresses) == len(set(addresses)), "all batch egress IPv6 addresses are unique")
    if records:
        ordered = sorted(records, key=lambda item: item["port"])
        check([item["port"] for item in ordered] ==
              list(range(ordered[0]["port"], ordered[0]["port"] + len(ordered))),
              "inbound ports form one contiguous range")

    if network:
        probes = [item for item in records if item["protocol"] in ("socks", "http")]
        skipped = sum(item["protocol"] == "vmess" for item in records)
        if skipped:
            print(f"[INFO] VMess live proxy probes skipped ({skipped}); use a real VMess client for end-to-end verification")
        def probe(item):
            inbound = item["inbound"]
            settings = inbound.get("settings", {})
            accounts = settings.get("accounts", [])
            if not accounts or not isinstance(accounts[0], dict):
                return item, False, "proxy account is missing"
            user = str(accounts[0].get("user", ""))
            password = str(accounts[0].get("pass", ""))
            if not user or not password or "\r" in user + password or "\n" in user + password:
                return item, False, "proxy account is invalid"
            scheme = "socks5h" if item["protocol"] == "socks" else "http"
            host = args.listen_ipv4 or item["listen"]
            proxy = f"{scheme}://{host}:{item['port']}"
            fd, path = tempfile.mkstemp(prefix="xrayh-acceptance-curl-")
            try:
                os.fchmod(fd, 0o600)
                def quote(value):
                    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'
                with os.fdopen(fd, "w", encoding="utf-8") as handle:
                    handle.write("proxy-user = " + quote(user + ":" + password) + "\n")
                result = run(["curl", "--silent", "--show-error", "--fail",
                              "--max-time", "12", "--config", path,
                              "--proxy", proxy, "https://api64.ipify.org"], timeout=15)
                observed = result.stdout.strip()
                return item, result.returncode == 0 and observed == item["address"], (
                    observed if result.returncode == 0 else (result.stderr.strip() or "curl failed"))
            except Exception as exc:
                return item, False, str(exc)
            finally:
                try:
                    os.unlink(path)
                except FileNotFoundError:
                    pass
        if not probes:
            print("[INFO] no SOCKS/HTTP proxy ports to probe")
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            for item, ok, detail in pool.map(probe, probes):
                check(ok, f"live proxy egress port {item['port']} -> {item['address']}" +
                      ("" if ok else f" (observed/error: {detail[:180]})"))
    else:
        print("[INFO] skipped live proxy egress probes (--quick)")

    print()
    if failures:
        print(f"PRODUCTION ACCEPTANCE: FAIL ({len(failures)} issue(s))")
        return 1
    print(f"PRODUCTION ACCEPTANCE: PASS ({len(records)} IPv6 inbound(s), {len(configs)} Xray process(es))")
    return 0


if __name__ == "__main__":
    sys.exit(main())
