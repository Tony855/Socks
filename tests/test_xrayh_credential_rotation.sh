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
SH
chmod 0755 "$tmp/mockbin/"*
PATH="$tmp/mockbin:$PATH"
export PATH
FAIL_RESTART_ONCE="$tmp/restart-fail-once"
export FAIL_RESTART_ONCE
XRAYH_BATCH_LIBRARY_ONLY=1 source "$script"
CONFIG_DIR="$tmp/etc"; CONFIG_FILE="$CONFIG_DIR/config.json"; CLIENT_CONFIG_DIR="$CONFIG_DIR/clients"
STATE_FILE="$CONFIG_DIR/instances.tsv"; DISABLED_FILE="$CONFIG_DIR/disabled.tsv"; SERVICE_FILE="$tmp/systemd/xrayH-ipv6-batch.service"
LOG_DIR="$tmp/log"; XRAY_BIN="$tmp/mockbin/xray"
mkdir -p "$LOG_DIR"
printf '[Unit]\nDescription=old\n' > "$SERVICE_FILE"
printf '1\t2001:4860:4860::8888\t21080\tsocks\n2\t2001:4860:4860::8888\t21081\thttp\n3\t2001:4860:4860::8888\t21082\tvmess\n' > "$STATE_FILE"
python3 - "$CONFIG_FILE" "$CLIENT_CONFIG_DIR" <<'PY'
import json,os,sys
server_path,clients=sys.argv[1:]
protos=("socks","http","vmess"); inbounds=[]
for i,p in enumerate(protos):
    settings={"clients":[{"id":"old-uuid","alterId":0}]} if p=="vmess" else {"accounts":[{"user":"old-user","pass":"old-pass"}]}
    inbounds.append({"protocol":p,"port":21080+i,"tag":f"in-{i}","settings":settings})
with open(server_path,"w") as f: json.dump({"inbounds":inbounds,"outbounds":[],"routing":{"rules":[]}},f)
outbounds=[]
for i,p in enumerate(protos):
    settings={"vnext":[{"address":"192.0.2.1","port":21080+i,"users":[{"id":"old-uuid","alterId":0}]}]} if p=="vmess" else {"servers":[{"address":"192.0.2.1","port":21080+i,"users":[{"user":"old-user","pass":"old-pass"}]}]}
    outbounds.append({"protocol":p,"tag":f"proxy-out-{i+1}","settings":settings})
for i,p in enumerate(protos):
    with open(os.path.join(clients,f"client-{i+1:03}.json"),"w") as f: json.dump({"inbounds":[],"outbounds":[outbounds[i]],"routing":{"rules":[]}},f)
with open(os.path.join(clients,"client-all.json"),"w") as f: json.dump({"inbounds":[],"outbounds":outbounds,"routing":{"rules":[]}},f)
os.chmod(clients,0o700)
for n in os.listdir(clients): os.chmod(os.path.join(clients,n),0o600)
PY
: > "$FAIL_RESTART_ONCE"
rotate_credentials > "$tmp/credentials.out"
rm -f "$FAIL_RESTART_ONCE"
grep -q '^username=' "$tmp/credentials.out"
grep -q '^password=' "$tmp/credentials.out"
grep -q '^uuid=' "$tmp/credentials.out"
python3 - "$CONFIG_FILE" "$CLIENT_CONFIG_DIR" <<'PY'
import json,os,sys
server_path,clients=sys.argv[1:]
s=json.load(open(server_path)); inbound={x["protocol"]:x for x in s["inbounds"]}
creds={}
for p in ("socks","http"):
    a=inbound[p]["settings"]["accounts"][0]
    assert a["user"]!="old-user" and a["pass"]!="old-pass"
    creds[p]=(a["user"],a["pass"])
u=inbound["vmess"]["settings"]["clients"][0]["id"]; assert u!="old-uuid"
for name in sorted(os.listdir(clients)):
    if not name.endswith(".json"): continue
    c=json.load(open(os.path.join(clients,name))); found=set()
    for out in c["outbounds"]:
        p=out["protocol"]
        if p in ("socks","http"):
            user=out["settings"]["servers"][0]["users"][0]
            assert (user["user"],user["pass"])==creds[p]; found.add(p)
        elif p=="vmess":
            assert out["settings"]["vnext"][0]["users"][0]["id"]==u; found.add(p)
    if name=="client-all.json": assert found=={"socks","http","vmess"}
    assert os.stat(os.path.join(clients,name)).st_mode & 0o777 == 0o600
assert os.stat(clients).st_mode & 0o777 == 0o700
PY
before_server="$(sha256sum "$CONFIG_FILE" | awk '{print $1}')"
before_clients="$(find "$CLIENT_CONFIG_DIR" -type f -name '*.json' -print0 | sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}')"
if rotate_credentials > "$tmp/failed-rotation.out" 2>&1; then echo "expected restart failure" >&2; exit 1; fi
after_server="$(sha256sum "$CONFIG_FILE" | awk '{print $1}')"
after_clients="$(find "$CLIENT_CONFIG_DIR" -type f -name '*.json' -print0 | sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}')"
[[ "$before_server" == "$after_server" && "$before_clients" == "$after_clients" ]]
grep -q '恢复旧配置' "$tmp/failed-rotation.out"
echo "XrayH credential rotation and rollback tests passed"
