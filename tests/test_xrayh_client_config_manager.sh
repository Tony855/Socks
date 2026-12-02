#!/usr/bin/env bash
set -Eeuo pipefail
script="$1"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/xray" <<'SH'
#!/usr/bin/env bash
[[ ! -e "$XRAY_FAIL_MARKER" ]]
SH
chmod 0755 "$tmp/xray"
export XRAY_FAIL_MARKER="$tmp/fail-xray"
XRAYH_BATCH_LIBRARY_ONLY=1 source "$script"
CONFIG_DIR="$tmp/config"
CONFIG_FILE="$CONFIG_DIR/config.json"
STATE_FILE="$CONFIG_DIR/instances.tsv"
CLIENT_CONFIG_DIR="$CONFIG_DIR/clients"
XRAY_BIN="$tmp/xray"
LOG_DIR="$tmp/log"
mkdir -p "$CONFIG_DIR" "$LOG_DIR"
LISTEN_IPV4="0.0.0.0"; PUBLIC_IPV4="198.51.100.10"; PORT_BASE=22000
PROTOCOLS="socks,http,vmess"; USERNAME="ci-user"; PASSWORD="ci-password"
UUID="11111111-1111-4111-8111-111111111111"; EGRESS_STRATEGY=ForceIPv6
VALIDATED=("2001:4860:4860::8888")
validate_protocols
generate_config
mv "$CONFIG_FILE.instances" "$STATE_FILE"
generate_client_configs "$CLIENT_CONFIG_DIR"
regenerate_client_configs
python3 - "$CLIENT_CONFIG_DIR" <<'PY'
import json,os,sys
d=sys.argv[1]
names=sorted(n for n in os.listdir(d) if n.endswith(".json"))
assert names==["client-001.json","client-002.json","client-003.json","client-all.json"]
expected=["socks","http","vmess"]
for i,p in enumerate(expected,1):
    c=json.load(open(os.path.join(d,f"client-{i:03}.json")))
    out=next(x for x in c["outbounds"] if x["tag"]==f"proxy-out-{i}")
    assert out["protocol"]==p and out["settings"]
    if p in ("socks","http"):
        srv=out["settings"]["servers"][0]
        assert srv["address"]=="198.51.100.10" and srv["port"]==22000+i-1
        assert srv["users"]==[{"user":"ci-user","pass":"ci-password"}]
    else:
        v=out["settings"]["vnext"][0]
        assert v["address"]=="198.51.100.10" and v["port"]==22002
        assert v["users"][0]["id"]=="11111111-1111-4111-8111-111111111111"
    assert os.stat(os.path.join(d,f"client-{i:03}.json")).st_mode & 0o777==0o600
all_cfg=json.load(open(os.path.join(d,"client-all.json")))
assert len(all_cfg["inbounds"])==3 and len(all_cfg["outbounds"])==4 and len(all_cfg["routing"]["rules"])==3
assert os.stat(os.path.join(d,"client-all.json")).st_mode & 0o777==0o600
assert os.stat(d).st_mode & 0o777==0o700
PY
before="$(find "$CLIENT_CONFIG_DIR" -type f -name '*.json' -print0 | sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}')"
touch "$XRAY_FAIL_MARKER"
if regenerate_client_configs >/dev/null 2>&1; then echo "expected Xray validation failure" >&2; exit 1; fi
rm -f "$XRAY_FAIL_MARKER"
after="$(find "$CLIENT_CONFIG_DIR" -type f -name '*.json' -print0 | sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}')"
[[ "$before" == "$after" ]]
printf 'all\n%s\n' "$tmp/exported-client-all.json" | export_client_config >/dev/null
cmp "$CLIENT_CONFIG_DIR/client-all.json" "$tmp/exported-client-all.json"
[[ "$(stat -c '%a' "$tmp/exported-client-all.json")" == 600 ]]
echo "XrayH client config regeneration and export tests passed"
