#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:-XrayH-ipv6-batch.sh}"
: "${XRAY_BIN:?XRAY_BIN must point to the CI-tested Xray core}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

XRAYH_BATCH_LIBRARY_ONLY=1 source "$script"
CONFIG_FILE="$tmp/config.json"
LOG_DIR="$tmp/log"
mkdir -p "$LOG_DIR"
touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
LISTEN_IPV4="0.0.0.0"
PORT_BASE=21080
PROTOCOL=socks
USERNAME=ci-user
PASSWORD=ci-password
EGRESS_STRATEGY=ForceIPv6
VALIDATED=("2001:4860:4860::8888" "2606:4700:4700::1111")

generate_config
"$XRAY_BIN" run -test -config "$CONFIG_FILE"

python3 - "$CONFIG_FILE" "$tmp/config.json.instances" <<'PY'
import json,sys
cfg=json.load(open(sys.argv[1]))
rows=[line.rstrip("\n").split("\t") for line in open(sys.argv[2])]
assert len(cfg["inbounds"]) == 2
assert len(cfg["outbounds"]) == 2
assert len(cfg["routing"]["rules"]) == 2
for i,ip in enumerate(("2001:4860:4860::8888","2606:4700:4700::1111"),1):
    inbound=cfg["inbounds"][i-1]
    outbound=cfg["outbounds"][i-1]
    rule=cfg["routing"]["rules"][i-1]
    assert inbound["listen"] == "0.0.0.0"
    assert inbound["port"] == 21079+i
    assert inbound["settings"]["accounts"][0] == {"user":"ci-user","pass":"ci-password"}
    assert outbound["sendThrough"] == ip
    assert outbound["streamSettings"]["sockopt"]["domainStrategy"] == "ForceIPv6"
    assert rule["inboundTag"] == [inbound["tag"]]
    assert rule["outboundTag"] == outbound["tag"]
assert rows == [["1","2001:4860:4860::8888","21080","socks"],["2","2606:4700:4700::1111","21081","socks"]]
PY

echo "XrayH IPv6 batch generated config passed Xray core validation"
