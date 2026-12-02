#!/usr/bin/env bash
# Read-only production acceptance checks for XrayH IPv6 Batch.
set -Eeuo pipefail
CONFIG_DIR="${XRAYH_CONFIG_DIR:-/etc/xrayH-ipv6-batch}"
CONFIG_FILE="$CONFIG_DIR/config.json"
STATE_FILE="$CONFIG_DIR/instances.tsv"
DISABLED_FILE="$CONFIG_DIR/disabled.tsv"
CLIENT_DIR="$CONFIG_DIR/clients"
SERVICE="xrayH-ipv6-batch.service"
XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
NETWORK=1
case "${1:-}" in
  ""|--network) NETWORK=1 ;;
  --quick) NETWORK=0 ;;
  --help|-h)
    cat <<'EOF'
XrayH production acceptance (read-only)

Usage:
  sudo bash scripts/xrayh-production-acceptance.sh [--network|--quick]

--network  Also verify each configured IPv6 with a real HTTPS egress probe
           (default; concurrent, max 16).
--quick    Skip external network probes; still validates configs, service,
           listeners, state, client files and permissions.

Optional environment:
  XRAYH_CONFIG_DIR  default /etc/xrayH-ipv6-batch
  XRAY_BIN          default /usr/local/bin/xray

This script does not restart services, edit files, rotate credentials,
or change host/cloud firewall rules. It never prints credentials.
EOF
    exit 0 ;;
  *) echo "Unknown option: $1 (use --help)" >&2; exit 2 ;;
esac
fail=0
pass(){ printf '[PASS] %s\n' "$*"; }
bad(){ printf '[FAIL] %s\n' "$*" >&2; fail=1; }
need(){ command -v "$1" >/dev/null 2>&1 || { bad "missing command: $1"; return 1; }; }
if [[ $EUID -ne 0 ]]; then echo "Run as root: sudo bash $0" >&2; exit 2; fi
for c in python3 ip ss systemctl; do need "$c" || true; done
[[ -x "$XRAY_BIN" ]] || bad "Xray binary not executable: $XRAY_BIN"
[[ -s "$CONFIG_FILE" ]] || bad "missing server config: $CONFIG_FILE"
[[ -s "$STATE_FILE" ]] || bad "missing instance state: $STATE_FILE"
[[ -d "$CLIENT_DIR" ]] || bad "missing client config directory: $CLIENT_DIR"
if (( fail )); then exit 1; fi

python3 - "$CONFIG_DIR" "$XRAY_BIN" "$NETWORK" <<'PY'
import concurrent.futures, ipaddress, json, pathlib, re, subprocess, sys
root=pathlib.Path(sys.argv[1]); xray=sys.argv[2]; network=sys.argv[3]=="1"
config_path=root/"config.json"; state_path=root/"instances.tsv"
disabled_path=root/"disabled.tsv"; clients=root/"clients"
service="xrayH-ipv6-batch.service"; errors=[]
def check(ok,msg):
    print(("[PASS] " if ok else "[FAIL] ")+msg)
    if not ok: errors.append(msg)
def run(args,timeout=20):
    return subprocess.run(args,text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=timeout)
try:
    config=json.loads(config_path.read_text()); rows=[]
    for no,line in enumerate(state_path.read_text().splitlines(),1):
        cols=line.split("\t")
        if len(cols)!=4: raise ValueError(f"instances.tsv line {no}: expected 4 columns")
        idx,addr,port,proto=cols; idx=int(idx); port=int(port); ip=ipaddress.ip_address(addr)
        if ip.version!=6 or not ip.is_global: raise ValueError(f"instance {idx}: not a global IPv6")
        if proto not in ("socks","http","vmess"): raise ValueError(f"instance {idx}: unsupported protocol")
        if idx<1 or not 1<=port<=65535: raise ValueError(f"instance {idx}: invalid index/port")
        rows.append((idx,str(ip),port,proto))
    if not rows: raise ValueError("instances.tsv is empty")
    if len({r[0] for r in rows})!=len(rows): raise ValueError("duplicate instance index")
    if len({r[2] for r in rows})!=len(rows): raise ValueError("duplicate instance port")
    check(True,f"loaded {len(rows)} instances from state file")
except Exception as e:
    print(f"[FAIL] cannot parse deployment state: {e}",file=sys.stderr); sys.exit(1)

disabled={}
if disabled_path.exists():
    try:
        for no,line in enumerate(disabled_path.read_text().splitlines(),1):
            cols=line.split("\t")
            if len(cols)!=2: raise ValueError(f"disabled.tsv line {no}: expected 2 columns")
            idx=int(cols[0])
            if idx in disabled or idx not in {r[0] for r in rows}: raise ValueError(f"invalid disabled instance {idx}")
            disabled[idx]=cols[1]
        check(True,f"disabled instance records valid ({len(disabled)})")
    except Exception as e: check(False,f"disabled.tsv invalid: {e}")

try:
    inbounds=config.get("inbounds"); outbounds=config.get("outbounds"); rules=config.get("routing",{}).get("rules")
    if not all(isinstance(x,list) for x in (inbounds,outbounds,rules)): raise ValueError("invalid inbounds/outbounds/routing structure")
    by_port={}
    for item in inbounds: by_port.setdefault(int(item.get("port",-1)),[]).append(item)
    by_tag={x.get("tag"):x for x in outbounds}; rule_by_inbound={}
    for rule in rules:
        for tag in rule.get("inboundTag",[]): rule_by_inbound[tag]=rule.get("outboundTag")
    for idx,addr,port,proto in rows:
        matches=by_port.get(port,[])
        if idx in disabled:
            check(not matches,f"disabled instance {idx} has no active server inbound")
            continue
        check(len(matches)==1 and matches[0].get("protocol")==proto,
              f"instance {idx}: exactly one {proto} inbound on port {port}")
        if len(matches)!=1: continue
        inbound=matches[0]; out=by_tag.get(rule_by_inbound.get(inbound.get("tag")))
        check(bool(out) and out.get("protocol")=="freedom" and out.get("sendThrough")==addr,
              f"instance {idx}: routing binds traffic to assigned IPv6")
    check(True,"server config and instance mapping inspected")
except Exception as e: check(False,f"server config mapping invalid: {e}")

try:
    all_cfg=json.loads((clients/"client-all.json").read_text())
    all_out={x.get("tag"):x for x in all_cfg.get("outbounds",[])}
    for idx,addr,port,proto in rows:
        if idx in disabled:
            check(f"proxy-out-{idx}" not in all_out,f"disabled instance {idx} excluded from client-all.json")
            continue
        path=clients/f"client-{idx:03d}.json"
        check(path.is_file(),f"client-{idx:03d}.json exists")
        if not path.is_file(): continue
        one=json.loads(path.read_text())
        entries=[x for x in one.get("outbounds",[]) if x.get("tag")==f"proxy-out-{idx}"]
        check(len(entries)==1 and entries[0].get("protocol")==proto,
              f"client-{idx:03d}.json has matching {proto} outbound")
        combined=all_out.get(f"proxy-out-{idx}")
        check(bool(combined) and combined.get("protocol")==proto,
              f"client-all.json includes instance {idx}")
        if combined:
            if proto in ("socks","http"): server=combined.get("settings",{}).get("servers",[{}])[0]
            else: server=combined.get("settings",{}).get("vnext",[{}])[0]
            check(server.get("port")==port,f"client-all.json instance {idx} targets port {port}")
    check(True,"client config mapping audit completed")
except Exception as e: check(False,f"client config mapping invalid: {e}")

files=[config_path,clients/"client-all.json"]
files += [clients/f"client-{idx:03d}.json" for idx,_,_,_ in rows if idx not in disabled]
for path in files:
    if not path.is_file(): check(False,f"missing config for Xray validation: {path.name}"); continue
    try:
        p=run([xray,"run","-test","-config",str(path)],30)
        check(p.returncode==0,f"Xray config validation: {path.name}")
        if p.returncode: print((p.stderr or p.stdout).strip()[-1000:])
    except Exception as e: check(False,f"Xray validation failed for {path.name}: {e}")

try:
    mode=clients.stat().st_mode & 0o777
    check(mode==0o700,f"client directory permissions {mode:04o} (expected 0700)")
    for p in clients.glob("client-*.json"):
        mode=p.stat().st_mode & 0o777
        check(mode==0o600,f"{p.name} permissions {mode:04o} (expected 0600)")
except Exception as e: check(False,f"client permissions inspection failed: {e}")

try:
    check(run(["systemctl","is-active","--quiet",service]).returncode==0,"systemd service is active")
    check(run(["systemctl","is-enabled","--quiet",service]).returncode==0,"systemd service is enabled at boot")
    listening=set()
    for line in run(["ss","-H","-lnt"]).stdout.splitlines():
        fields=line.split()
        if len(fields)>=4:
            m=re.search(r":(\d+)$",fields[3])
            if m: listening.add(int(m.group(1)))
    for idx,addr,port,proto in rows:
        if idx not in disabled: check(port in listening,f"instance {idx} TCP port {port} is listening")
except Exception as e: check(False,f"service/listener inspection failed: {e}")

try:
    addr_out=run(["ip","-o","-6","addr","show","scope","global"]).stdout
    local=set()
    for token in addr_out.split():
        if "/" in token:
            try: local.add(str(ipaddress.ip_interface(token).ip))
            except ValueError: pass
    unique=sorted({addr for idx,addr,_,_ in rows if idx not in disabled})
    for addr in unique: check(addr in local,f"IPv6 source {addr} assigned to local interface")
    if network:
        def probe(addr):
            try:
                p=subprocess.run(["curl","--ipv6","--fail","--silent","--show-error","--max-time","8",
                                  "--interface",addr,"https://api64.ipify.org"],text=True,
                                 stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=10)
                got=p.stdout.strip()
                return addr,p.returncode==0 and got==addr,got,p.stderr.strip()
            except Exception as e: return addr,False,"",str(e)
        with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
            for addr,ok,got,err in pool.map(probe,unique):
                check(ok,f"real IPv6 egress {addr}"+(f" (observed {got})" if got and got!=addr else ""))
                if not ok and err: print("       "+err[:250])
    else: print("[INFO] skipped live IPv6 Internet probes (--quick)")
except Exception as e: check(False,f"IPv6 inspection failed: {e}")

print()
if errors: print(f"PRODUCTION CHECK: FAIL ({len(errors)} issue(s))"); sys.exit(1)
print("PRODUCTION CHECK: PASS")
PY
