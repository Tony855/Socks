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
cat > "$tmp/mockbin/xray" <<'SH'
#!/usr/bin/env bash
[[ "$1" == run && "$2" == -test ]]
[[ ! -e "$XRAY_FAIL_MARKER" ]]
SH
chmod 0755 "$tmp/mockbin/"*
PATH="$tmp/mockbin:$PATH"
export PATH
FAIL_RESTART_ONCE="$tmp/restart-fail-once"; XRAY_FAIL_MARKER="$tmp/xray-fail"
export FAIL_RESTART_ONCE XRAY_FAIL_MARKER
: > "$FAIL_RESTART_ONCE"
XRAYH_BATCH_LIBRARY_ONLY=1 source "$script"
CONFIG_DIR="$tmp/etc"; CONFIG_FILE="$CONFIG_DIR/config.json"; CLIENT_CONFIG_DIR="$CONFIG_DIR/clients"
STATE_FILE="$CONFIG_DIR/instances.tsv"; SERVICE_FILE="$tmp/systemd/xrayH-ipv6-batch.service"
LOG_DIR="$tmp/log"; XRAY_BIN="$tmp/mockbin/xray"
mkdir -p "$LOG_DIR"
printf '[Unit]\nDescription=old\n' > "$SERVICE_FILE"
python3 - "$CONFIG_FILE" "$STATE_FILE" "$CLIENT_CONFIG_DIR" <<'PY'
import json,os,sys
server_path,state_path,clients=sys.argv[1:]
rows=[(1,"socks"),(2,"http"),(3,"vmess"),(4,"socks"),(5,"http"),(6,"vmess")]
inbounds=[]; all_out=[]
for i,p in rows:
    port=22000+i
    if p=="vmess":
        settings={"clients":[{"id":f"old-uuid-{i}","alterId":0}]}
        outbound={"protocol":p,"tag":f"proxy-out-{i}","settings":{"vnext":[{"address":"192.0.2.1","port":port,"users":[{"id":f"old-uuid-{i}","alterId":0,"security":"auto"}]}]},"streamSettings":{"network":"tcp"}}
    else:
        settings={"accounts":[{"user":f"old-user-{i}","pass":f"old-pass-{i}"}]}
        outbound={"protocol":p,"tag":f"proxy-out-{i}","settings":{"servers":[{"address":"192.0.2.1","port":port,"users":[{"user":f"old-user-{i}","pass":f"old-pass-{i}"}]}]}}
    inbounds.append({"protocol":p,"port":port,"tag":f"ipv4-in-{i}","settings":settings})
    all_out.append(outbound)
    with open(os.path.join(clients,f"client-{i:03}.json"),"w") as f:
        json.dump({"inbounds":[{"listen":"127.0.0.1","port":10800+i,"protocol":"socks","settings":{"auth":"noauth"},"tag":f"local-{i}"}],"outbounds":[outbound,{"protocol":"freedom","tag":"direct"}],"routing":{"rules":[{"type":"field","inboundTag":[f"local-{i}"],"outboundTag":f"proxy-out-{i}"}]}},f)
    os.chmod(os.path.join(clients,f"client-{i:03}.json"),0o600)
with open(server_path,"w") as f: json.dump({"inbounds":inbounds,"outbounds":[],"routing":{"rules":[]}},f)
with open(state_path,"w") as f:
    for i,p in rows: f.write(f"{i}\t2001:4860:4860::{i}\t{22000+i}\t{p}\n")
with open(os.path.join(clients,"client-all.json"),"w") as f:
    json.dump({"inbounds":[{"listen":"127.0.0.1","port":10801+i,"protocol":"socks","settings":{"auth":"noauth"},"tag":f"local-{i}"} for i,_ in rows],"outbounds":all_out+[{"protocol":"freedom","tag":"direct"}],"routing":{"rules":[]}},f)
os.chmod(os.path.join(clients,"client-all.json"),0o600); os.chmod(clients,0o700)
PY
snapshot() {
  sha256sum "$CONFIG_FILE" "$STATE_FILE" "$SERVICE_FILE" \
    "$CLIENT_CONFIG_DIR"/client-*.json | sha256sum | awk '{print $1}'
}
rotate_credentials socks > "$tmp/socks.out"
grep -q 'instance=1 protocol=socks' "$tmp/socks.out"
grep -q 'instance=4 protocol=socks' "$tmp/socks.out"
! grep -q 'instance=2 ' "$tmp/socks.out"
python3 - "$CONFIG_FILE" "$CLIENT_CONFIG_DIR" <<'PY'
import json,os,sys
server=json.load(open(sys.argv[1])); d=sys.argv[2]
def credential(i):
    p=("socks","http","vmess")[(i-1)%3]
    if p=="vmess":
        inbound=next(x for x in server["inbounds"] if x["port"]==22000+i)
        return inbound["settings"]["clients"][0]["id"]
    inbound=next(x for x in server["inbounds"] if x["port"]==22000+i)
    a=inbound["settings"]["accounts"][0]
    return (a["user"],a["pass"])
for i in range(1,7):
    c=credential(i)
    if i in (1,4): assert c[0]!="old-user-"+str(i) and c[1]!="old-pass-"+str(i)
    elif i in (3,6): assert c=="old-uuid-"+str(i)
    else: assert c==("old-user-"+str(i),"old-pass-"+str(i))
    cfg=json.load(open(os.path.join(d,f"client-{i:03}.json")))
    out=next(x for x in cfg["outbounds"] if x.get("tag")==f"proxy-out-{i}")
    if i in (1,4):
        u=out["settings"]["servers"][0]["users"][0]
        assert (u["user"],u["pass"])==c
    assert os.stat(os.path.join(d,f"client-{i:03}.json")).st_mode & 0o777==0o600
combined=json.load(open(os.path.join(d,"client-all.json")))
for i in (1,4):
    out=next(x for x in combined["outbounds"] if x.get("tag")==f"proxy-out-{i}")
    u=out["settings"]["servers"][0]["users"][0]
    assert (u["user"],u["pass"])==credential(i)
PY
rotate_credentials 6 > "$tmp/instance.out"
grep -q 'instance=6 protocol=vmess' "$tmp/instance.out"
! grep -q 'instance=3 ' "$tmp/instance.out"
python3 - "$CONFIG_FILE" "$CLIENT_CONFIG_DIR" <<'PY'
import json,os,sys
s=json.load(open(sys.argv[1])); d=sys.argv[2]
def uid(i):
    return next(x for x in s["inbounds"] if x["port"]==22000+i)["settings"]["clients"][0]["id"]
assert uid(3)=="old-uuid-3" and uid(6)!="old-uuid-6"
allc=json.load(open(os.path.join(d,"client-all.json")))
for i in (3,6):
    out=next(x for x in allc["outbounds"] if x.get("tag")==f"proxy-out-{i}")
    assert out["settings"]["vnext"][0]["users"][0]["id"]==uid(i)
PY
rotate_credentials http > "$tmp/http.out"
grep -q 'instance=2 protocol=http' "$tmp/http.out"
grep -q 'instance=5 protocol=http' "$tmp/http.out"
python3 - "$CONFIG_FILE" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))
for i in (2,5):
    a=next(x for x in s["inbounds"] if x["port"]==22000+i)["settings"]["accounts"][0]
    assert a["user"]!="old-user-"+str(i) and a["pass"]!="old-pass-"+str(i)
for i in (1,4):
    a=next(x for x in s["inbounds"] if x["port"]==22000+i)["settings"]["accounts"][0]
    assert a["user"]!="old-user-"+str(i) and a["pass"]!="old-pass-"+str(i)
PY
before="$(snapshot)"
touch "$XRAY_FAIL_MARKER"
if rotate_credentials 1 > "$tmp/xray-failure.out" 2>&1; then echo "expected Xray validation failure" >&2; exit 1; fi
rm -f "$XRAY_FAIL_MARKER"
[[ "$before" == "$(snapshot)" ]]
rm -f "$FAIL_RESTART_ONCE"
if rotate_credentials 1 > "$tmp/restart-failure.out" 2>&1; then echo "expected service restart failure" >&2; exit 1; fi
[[ "$before" == "$(snapshot)" ]]
grep -q '恢复旧配置' "$tmp/restart-failure.out"
[[ "$(stat -c '%a' "$CLIENT_CONFIG_DIR")" == 700 ]]
echo "XrayH targeted credential rotation, protocol selection, validation and rollback tests passed"
