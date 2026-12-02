#!/usr/bin/env bash
set -Eeuo pipefail
script="$1"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/etc/clients" "$tmp/systemd" "$tmp/log" "$tmp/mockbin"
cat > "$tmp/mockbin/systemctl" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == restart && ! -e "$FAIL_RESTART_ONCE" ]]; then : > "$FAIL_RESTART_ONCE"; exit 1; fi
exit 0
SH
XRAY_REAL_BIN="${XRAY_BIN:-}"
export XRAY_REAL_BIN
cat > "$tmp/mockbin/xray" <<'SH'
#!/usr/bin/env bash
[[ "$1" == run && "$2" == -test ]] || exit 2
[[ ! -e "$XRAY_FAIL_MARKER" ]] || exit 1
if [[ -n "$XRAY_REAL_BIN" ]]; then
  exec "$XRAY_REAL_BIN" "$@"
fi
exit 0
SH
chmod 0755 "$tmp/mockbin/"*
PATH="$tmp/mockbin:$PATH"; export PATH
FAIL_RESTART_ONCE="$tmp/restart-fail-once"; XRAY_FAIL_MARKER="$tmp/xray-fail"
export FAIL_RESTART_ONCE XRAY_FAIL_MARKER
: > "$FAIL_RESTART_ONCE"
XRAYH_BATCH_LIBRARY_ONLY=1 source "$script"
CONFIG_DIR="$tmp/etc"; CONFIG_FILE="$CONFIG_DIR/config.json"; STATE_FILE="$CONFIG_DIR/instances.tsv"
DISABLED_FILE="$CONFIG_DIR/disabled.tsv"; CLIENT_CONFIG_DIR="$CONFIG_DIR/clients"
SERVICE_FILE="$tmp/systemd/xrayH-ipv6-batch.service"; LOG_DIR="$tmp/log"; XRAY_BIN="$tmp/mockbin/xray"
mkdir -p "$LOG_DIR"
printf '[Unit]\nDescription=old\n' > "$SERVICE_FILE"
python3 - "$CONFIG_FILE" "$STATE_FILE" "$CLIENT_CONFIG_DIR" <<'PY'
import json,os,sys
server_path,state_path,clients=sys.argv[1:]
rows=[(1,"socks"),(2,"http"),(3,"vmess")]
inbounds=[]; outbounds=[]; rules=[]
for i,p in rows:
    port=23000+i; inbound_tag=f"ipv4-in-{i}"
    if p=="vmess":
        settings={"clients":[{"id":f"uuid-{i}","alterId":0}]}
        client_out={"protocol":p,"tag":f"proxy-out-{i}","settings":{"vnext":[{"address":"192.0.2.1","port":port,"users":[{"id":f"uuid-{i}","alterId":0,"security":"auto"}]}]},"streamSettings":{"network":"tcp"}}
    else:
        settings={"accounts":[{"user":f"user-{i}","pass":f"pass-{i}"}]}
        client_out={"protocol":p,"tag":f"proxy-out-{i}","settings":{"servers":[{"address":"192.0.2.1","port":port,"users":[{"user":f"user-{i}","pass":f"pass-{i}"}]}]}}
    inbounds.append({"listen":"192.0.2.10","port":port,"protocol":p,"tag":inbound_tag,"settings":settings})
    outbounds.append({"protocol":"freedom","tag":f"ipv6-out-{i}","sendThrough":f"2001:4860:4860::{i}","streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6"}}})
    rules.append({"type":"field","inboundTag":[inbound_tag],"outboundTag":f"ipv6-out-{i}"})
    client={"inbounds":[{"listen":"127.0.0.1","port":10800+i,"protocol":"socks","settings":{"auth":"noauth","udp":True},"tag":f"local-{i}"}],
            "outbounds":[client_out,{"protocol":"freedom","tag":"direct"}],
            "routing":{"rules":[{"type":"field","inboundTag":[f"local-{i}"],"outboundTag":f"proxy-out-{i}"}]}}
    with open(os.path.join(clients,f"client-{i:03}.json"),"w") as f: json.dump(client,f)
    os.chmod(os.path.join(clients,f"client-{i:03}.json"),0o600)
with open(server_path,"w") as f: json.dump({"inbounds":inbounds,"outbounds":outbounds,"routing":{"rules":rules}},f)
with open(state_path,"w") as f:
    for i,p in rows: f.write(f"{i}\t2001:4860:4860::{i}\t{23000+i}\t{p}\n")
combined={"log":{"loglevel":"warning"},
          "inbounds":[{"listen":"127.0.0.1","port":10800+i,"protocol":"socks","settings":{"auth":"noauth","udp":True},"tag":f"local-{i}"} for i,_ in rows],
          "outbounds":[json.load(open(os.path.join(clients,f"client-{i:03}.json")))["outbounds"][0] for i,_ in rows]+[{"protocol":"freedom","tag":"direct"}],
          "routing":{"rules":[{"type":"field","inboundTag":[f"local-{i}"],"outboundTag":f"proxy-out-{i}"} for i,_ in rows]}}
with open(os.path.join(clients,"client-all.json"),"w") as f: json.dump(combined,f)
os.chmod(os.path.join(clients,"client-all.json"),0o600); os.chmod(clients,0o700)
PY
snapshot() {
  sha256sum "$CONFIG_FILE" "$STATE_FILE" "$DISABLED_FILE" "$SERVICE_FILE" \
    "$CLIENT_CONFIG_DIR"/client-*.json | sha256sum | awk '{print $1}'
}
instance_lifecycle disable 2 > "$tmp/disable.out"
python3 - "$CONFIG_FILE" "$DISABLED_FILE" <<'PY'
import json,sys
s=json.load(open(sys.argv[1])); d=open(sys.argv[2]).read().strip().split("\t")
assert d==["2","192.0.2.10"]
assert next(x for x in s["inbounds"] if x["port"]==23002)["listen"]=="127.0.0.1"
assert next(x for x in s["inbounds"] if x["port"]==23001)["listen"]=="192.0.2.10"
PY
[[ "$(stat -c '%a' "$DISABLED_FILE")" == 600 ]]
instance_lifecycle enable 2 > "$tmp/enable.out"
python3 - "$CONFIG_FILE" "$DISABLED_FILE" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
assert next(x for x in s["inbounds"] if x["port"]==23002)["listen"]=="192.0.2.10"
assert open(sys.argv[2]).read()==""
PY
before="$(snapshot)"
touch "$XRAY_FAIL_MARKER"
if instance_lifecycle disable 1 > "$tmp/xray-failure.out" 2>&1; then echo "expected Xray validation failure" >&2; exit 1; fi
rm -f "$XRAY_FAIL_MARKER"
[[ "$before" == "$(snapshot)" ]]
rm -f "$FAIL_RESTART_ONCE"
if instance_lifecycle disable 1 > "$tmp/restart-failure.out" 2>&1; then echo "expected service restart failure" >&2; exit 1; fi
[[ "$before" == "$(snapshot)" ]]
grep -q '恢复旧配置' "$tmp/restart-failure.out"
: > "$FAIL_RESTART_ONCE"
instance_lifecycle delete 3 > "$tmp/delete.out"
python3 - "$CONFIG_FILE" "$STATE_FILE" "$CLIENT_CONFIG_DIR" <<'PY'
import json,os,sys
s=json.load(open(sys.argv[1])); rows=[x.split("\t") for x in open(sys.argv[2])]
assert [int(x[0]) for x in rows]==[1,2]
assert len(s["inbounds"])==2 and len(s["outbounds"])==2 and len(s["routing"]["rules"])==2
assert not os.path.exists(os.path.join(sys.argv[3],"client-003.json"))
allc=json.load(open(os.path.join(sys.argv[3],"client-all.json")))
assert len(allc["inbounds"])==2 and len(allc["outbounds"])==3 and len(allc["routing"]["rules"])==2
PY
instance_lifecycle disable 2 > /dev/null
instance_lifecycle delete 2 > "$tmp/delete-disabled.out"
python3 - "$CONFIG_FILE" "$STATE_FILE" "$DISABLED_FILE" "$CLIENT_CONFIG_DIR" <<'PY'
import json,os,sys
s=json.load(open(sys.argv[1])); rows=[x.split("\t") for x in open(sys.argv[2])]
assert [int(x[0]) for x in rows]==[1]
assert len(s["inbounds"])==1 and len(s["outbounds"])==1 and len(s["routing"]["rules"])==1
assert open(sys.argv[3]).read()==""
assert not os.path.exists(os.path.join(sys.argv[4],"client-002.json"))
allc=json.load(open(os.path.join(sys.argv[4],"client-all.json")))
assert len(allc["inbounds"])==1 and len(allc["outbounds"])==2 and len(allc["routing"]["rules"])==1
PY
before="$(snapshot)"
if instance_lifecycle delete 1 > "$tmp/last-delete.out" 2>&1; then echo "expected last-instance deletion rejection" >&2; exit 1; fi
[[ "$before" == "$(snapshot)" ]]
echo "XrayH instance enable/disable/delete, state sync and rollback tests passed"
