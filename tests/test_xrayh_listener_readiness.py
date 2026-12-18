#!/usr/bin/env python3
"""Regression tests for XrayH's embedded batch-listener readiness probe."""
import re
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path

script = Path(sys.argv[1] if len(sys.argv) > 1 else "XrayH-ipv6.sh").read_text()
match = re.search(
    r"if ! python3 - \"\$INBOUND_LISTEN_IPV4\" \"\$INBOUND_PORT\" \"\$total\".*?<<'PY'\n(.*?)\nPY\n then abort_batch_deployment",
    script,
    re.S,
)
assert match, "embedded listener readiness checker not found"
checker = match.group(1)


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def free_consecutive_ports(count):
    # Reserve a contiguous range to match the production base-port model.
    for _ in range(100):
        base = free_port()
        probes = []
        try:
            for port in range(base, base + count):
                probe = socket.socket()
                probe.bind(("127.0.0.1", port))
                probes.append(probe)
            return list(range(base, base + count))
        except OSError:
            pass
        finally:
            for probe in probes:
                probe.close()
    raise RuntimeError("unable to reserve consecutive test ports")


def run_probe(base, count, wait, connect="0.2", interval="0.05"):
    return subprocess.run(
        [sys.executable, "-c", checker, "127.0.0.1", str(base), str(count),
         str(wait), connect, interval],
        capture_output=True, text=True, timeout=wait + 3,
    )


# Two listeners are immediately ready; the third appears after a short delay.
listeners = []
ports = free_consecutive_ports(3)
for port in ports[:2]:
    sock = socket.socket()
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", port))
    sock.listen()
    listeners.append(sock)

def delayed_listener():
    time.sleep(0.65)
    sock = socket.socket()
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", ports[2]))
    sock.listen()
    listeners.append(sock)

thread = threading.Thread(target=delayed_listener, daemon=True)
thread.start()
result = run_probe(ports[0], 3, 3)
thread.join(timeout=2)
assert result.returncode == 0, result.stderr
assert "全部 3 个 TCP 入站端口就绪" in result.stdout, result.stdout
for sock in listeners:
    sock.close()

# A permanently closed port must time out and identify the exact missing port.
missing = free_port()
result = run_probe(missing, 1, 0.45, connect="0.1", interval="0.05")
assert result.returncode != 0, "closed port unexpectedly passed readiness check"
assert f"{missing} (" in result.stderr, result.stderr
assert "1/1 个端口未就绪" in result.stderr, result.stderr

# Reject unsafe or nonsensical timing values rather than silently looping.
result = run_probe(free_port(), 1, 0, connect="0.1", interval="0.05")
assert result.returncode != 0 and "监听等待参数无效" in result.stderr, result.stderr

print("XrayH batch listener readiness tests passed")
