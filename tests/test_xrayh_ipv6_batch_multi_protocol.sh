#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:-XrayH-ipv6-batch.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
XRAYH_BATCH_LIBRARY_ONLY=1 source "$script"
CONFIG_FILE="$tmp/server.json"
LOG_DIR="$tmp/log"
mkdir -p "$LOG_DIR"
LISTEN_IPV4="0.0.0.0"
PUBLIC_IPV4="109.176.19.70"
PORT_BASE=21080
PROTOCOLS="socks,http,vmess"
USERNAME="ci-user"
PASSWORD="ci-password"
UUID="11111111-1111-4111-8111-111111111111"
EGRESS_STRATEGY=ForceIPv6
VALIDATED=("2001:4860:4860::8888" "2606:4700:4700::1111")
validate_protocols
generate_config
generate_client_configs "$tmp/clients"
if [[ -n "${XRAY_BIN:-}" && -x "$XRAY_BIN" ]]; then
  "$XRAY_BIN" run -test -config "$CONFIG_FILE"
  for client_config in "$tmp"/clients/*.json; do
    "$XRAY_BIN" run -test -config "$client_config"
  done
fi
python3 - "$CONFIG_FILE" "$CONFIG_FILE.instances" "$tmp/clients" <<'PY'
import json,os,sys
server_path,state_path,clients_dir=sys.argv[1:]
cfg=json.load(open(server_path))
rows=[x.rstrip("\n").split("\t") for x in open(state_path)]
assert len(cfg["inbounds"])==6 and len(cfg["outbounds"])==6
assert len(cfg["routing"]["rules"])==6 and len(rows)==6
expected=["socks","http","vmess"]*2
for i,proto in enumerate(expected):
    inbound=cfg["inbounds"][i]
    outbound=cfg["outbounds"][i]
    rule=cfg["routing"]["rules"][i]
    assert inbound["protocol"]==proto
    assert inbound["port"]==21080+i
    if proto=="socks":
        assert inbound["settings"]["accounts"]==[{"user":"ci-user","pass":"ci-password"}]
        assert inbound["settings"]["udp"] is False
    elif proto=="http":
        assert inbound["settings"]["accounts"]==[{"user":"ci-user","pass":"ci-password"}]
    else:
        assert inbound["settings"]["clients"]==[{"id":"11111111-1111-4111-8111-111111111111","alterId":0}]
    assert outbound["sendThrough"]==("2001:4860:4860::8888" if i<3 else "2606:4700:4700::1111")
    assert rule["inboundTag"]==[inbound["tag"]]
    assert rule["outboundTag"]==outbound["tag"]
    assert rows[i][0]==str(i+1) and rows[i][2]==str(21080+i) and rows[i][3]==proto
    client=json.load(open(os.path.join(clients_dir,f"client-{i+1:03}.json")))
    assert client["inbounds"][0]["port"]==10800+i
    assert client["outbounds"][0]["protocol"]==proto
    assert os.stat(os.path.join(clients_dir,f"client-{i+1:03}.json")).st_mode & 0o777 == 0o600
combined_path=os.path.join(clients_dir,"client-all.json")
combined=json.load(open(combined_path))
assert len(combined["inbounds"])==6
assert len(combined["outbounds"])==7
assert len(combined["routing"]["rules"])==6
assert [x["port"] for x in combined["inbounds"]]==list(range(10800,10806))
assert [x["protocol"] for x in combined["outbounds"][:6]]==expected
assert os.stat(combined_path).st_mode & 0o777 == 0o600
assert os.stat(clients_dir).st_mode & 0o777 == 0o700
PY
for protocol in socks http vmess; do
  PROTOCOLS="$protocol" validate_protocols
  [[ "${VALID_PROTOCOLS[0]}" == "$protocol" ]]
done
PROTOCOLS="socks,socks"
if (validate_protocols) >/dev/null 2>&1; then echo "duplicate protocol accepted" >&2; exit 1; fi
PROTOCOLS="socks,unknown"
if (validate_protocols) >/dev/null 2>&1; then echo "unknown protocol accepted" >&2; exit 1; fi
echo "XrayH batch multi-protocol and bundled-client tests passed"
