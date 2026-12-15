#!/usr/bin/env python3
import json
import os
import pathlib
import subprocess
import sys
import tempfile

checker = pathlib.Path(sys.argv[1]).resolve()
root = pathlib.Path(tempfile.mkdtemp(prefix="xrayh-acceptance-test-"))
config_dir = root / "etc" / "xrayH-ipv6"
unit_dir = root / "systemd"
bin_dir = root / "bin"
config_dir.mkdir(parents=True)
unit_dir.mkdir(parents=True)
bin_dir.mkdir(parents=True)

addresses = ["2606:4700:4700::1111", "2606:4700:4700::1001", "2001:4860:4860::8888"]
ports = [21080, 21081, 21082]
protocols = ["socks", "http", "vmess"]
secret = "acceptance-test-secret-do-not-print"

for batch, start in ((1, 0), (2, 2)):
    inbounds, outbounds, rules = [], [], []
    for offset in range(start, min(start + 2, len(addresses))):
        port, proto = ports[offset], protocols[offset]
        inbound_tag, outbound_tag = f"ipv4-in-{port}", f"ipv6-out-{port}"
        if proto == "vmess":
            settings = {"clients": [{"id": "11111111-1111-4111-8111-111111111111", "alterId": 0}]}
        else:
            settings = {"auth": "password", "accounts": [{"user": "acceptance-user", "pass": secret}]}
            if proto == "socks":
                settings["udp"] = True
        inbounds.append({"listen": "127.0.0.1", "port": port, "protocol": proto,
                         "tag": inbound_tag, "settings": settings})
        outbounds.append({"protocol": "freedom", "tag": outbound_tag,
                          "sendThrough": addresses[offset],
                          "streamSettings": {"sockopt": {"domainStrategy": "ForceIPv6"}}})
        rules.append({"type": "field", "inboundTag": [inbound_tag], "outboundTag": outbound_tag})
    cfg = config_dir / f"batch-{batch}.json"
    cfg.write_text(json.dumps({"inbounds": inbounds, "outbounds": outbounds,
                               "routing": {"rules": rules}}))
    cfg.chmod(0o640)
    (unit_dir / f"xrayH-ipv6-batch-{batch}.service").write_text(
        f"[Service]\nExecStart=/usr/local/bin/xray run -config {cfg}\n")

(bin_dir / "xray").write_text("#!/bin/sh\nexit 0\n")
(bin_dir / "systemctl").write_text("#!/bin/sh\ncase \"$1\" in is-active|is-enabled) exit 0;; *) exit 1;; esac\n")
(bin_dir / "ip").write_text(
    "#!/bin/sh\ncat <<'EOF'\n"
    "2: eth0 inet6 2606:4700:4700::1111/64 scope global\n"
    "2: eth0 inet6 2606:4700:4700::1001/64 scope global\n"
    "2: eth0 inet6 2001:4860:4860::8888/64 scope global\nEOF\n")
(bin_dir / "ss").write_text(
    "#!/bin/sh\\nif [ \\"$2\\" = \\"-lnu\\" ]; then\\n"
    "  echo 'UNCONN 0 0 127.0.0.1:21080 0.0.0.0:*'\\n"
    "else\\n"
    "  cat <<'EOF'\\n"
    "LISTEN 0 4096 127.0.0.1:21080 0.0.0.0:*\\n"
    "LISTEN 0 4096 127.0.0.1:21081 0.0.0.0:*\\n"
    "LISTEN 0 4096 127.0.0.1:21082 0.0.0.0:*\\nEOF\\nfi\\n")
curl_script = "#!/usr/bin/env python3\nimport os,sys\nproxy=sys.argv[sys.argv.index('--proxy')+1]\nport=int(proxy.rsplit(':',1)[1])\nexpected={21080:'2606:4700:4700::1111',21081:'2606:4700:4700::1001'}\nprint('2001:db8::1' if os.environ.get('CURL_WRONG')=='1' else expected.get(port,''))\n"
(bin_dir / "curl").write_text(curl_script)
for path in bin_dir.iterdir():
    path.chmod(0o755)

env = os.environ.copy()
env.update({"PATH": f"{bin_dir}:{env['PATH']}",
            "XRAYH_IPV6_CONFIG_DIR": str(config_dir),
            "XRAYH_IPV6_UNIT_DIR": str(unit_dir),
            "XRAY_BIN": str(bin_dir / "xray")})

def invoke(mode, extra=None, expected=0):
    child_env = env.copy()
    if extra:
        child_env.update(extra)
    result = subprocess.run([sys.executable, str(checker), mode], env=child_env,
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if (result.returncode == 0) != (expected == 0):
        print(result.stdout, file=sys.stderr)
        raise SystemExit(f"expected exit {expected}, got {result.returncode}")
    if secret in result.stdout:
        raise SystemExit("acceptance checker leaked credentials")
    return result.stdout

quick = invoke("--quick")
assert "PRODUCTION ACCEPTANCE: PASS (3 IPv6 inbound(s), 2 Xray process(es))" in quick
network = invoke("--network")
assert "SOCKS UDP listener 127.0.0.1:21080" in network
assert "live proxy egress port 21080" in network
assert "live proxy egress port 21081" in network
assert "VMess live proxy probes skipped" in network
wrong = invoke("--network", {"CURL_WRONG": "1"}, expected=1)
assert "PRODUCTION ACCEPTANCE: FAIL" in wrong
assert "live proxy egress port 21080" in wrong

cfg = config_dir / "batch-1.json"
data = json.loads(cfg.read_text())
data["outbounds"][0]["sendThrough"] = "2606:4700:4700::9999"
cfg.write_text(json.dumps(data))
broken = invoke("--quick", expected=1)
assert "not assigned locally" in broken or "source IPv6 assigned locally" in broken
print("XrayH IPv6 multi-process production acceptance tests passed")
