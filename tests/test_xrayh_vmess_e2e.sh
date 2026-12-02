#!/usr/bin/env bash
set -Eeuo pipefail
xray_bin="${1:?XRAY_BIN required}"
script="${2:?XrayH-ipv6.sh required}"
tmp="$(mktemp -d)"
pids=()
test_source_ipv6="2606:4700:4700::1111"
test_target_ipv6="2606:4700:4700::2222"
ipv6_source_added=0
ipv6_target_added=0
cleanup() {
  for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  if (( ipv6_source_added )); then sudo ip -6 addr del "$test_source_ipv6/128" dev lo 2>/dev/null || true; fi
  if (( ipv6_target_added )); then sudo ip -6 addr del "$test_target_ipv6/128" dev lo 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
command -v jq >/dev/null
command -v curl >/dev/null
command -v ip >/dev/null
sudo ip -6 addr add "$test_source_ipv6/128" dev lo
ipv6_source_added=1
sudo ip -6 addr add "$test_target_ipv6/128" dev lo
ipv6_target_added=1
read -r server_port echo_port client_port < <(python3 - <<'PY'
import socket
p=[]
for _ in range(3):
 s=socket.socket(); s.bind(("127.0.0.1",0)); p.append(s.getsockname()[1]); s.close()
print(*p)
PY
)
uuid=11111111-1111-4111-8111-111111111111
cat > "$tmp/target.py" <<'PY'
import http.server,socket,sys
class S(http.server.ThreadingHTTPServer): address_family=socket.AF_INET6
class H(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  b=b"vmess-e2e-ipv6-ok"
  self.send_response(200); self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
 def log_message(self,*a): pass
s=S((sys.argv[2],int(sys.argv[1])),H)
open(sys.argv[3],"w").write("ready")
s.serve_forever()
PY
python3 "$tmp/target.py" "$echo_port" "$test_target_ipv6" "$tmp/ready" >"$tmp/target.log" 2>&1 & pids+=("$!")
for _ in $(seq 1 100); do [[ -s "$tmp/ready" ]] && break; sleep .05; done
[[ -s "$tmp/ready" ]] || { cat "$tmp/target.log"; exit 1; }
source "$script"
valid_global_ipv4() { [[ "$1" == 127.0.0.1 ]]; }
valid_global_ipv6() { [[ "$1" == "$test_source_ipv6" ]]; }
valid_ipv4_bind() { [[ "$1" == 127.0.0.1 ]]; }
INBOUND_PROTOCOL=vmess INBOUND_IPV4=127.0.0.1 INBOUND_LISTEN_IPV4=127.0.0.1
INBOUND_PORT="$server_port" INBOUND_UUID="$uuid" INBOUND_USER="" INBOUND_PASS=""
EGRESS_IPV6="$test_source_ipv6" EGRESS_STRATEGY=ForceIPv6 IPV4_MODE=local
# Bind distinct globally routable IPv6 source and target addresses to loopback.
# This preserves Xray's default VMess anti-SSRF firewall and exercises sendThrough
# with a real local IPv6 source bind instead of removing it from the test fixture.
generate_config | jq '.log={loglevel:"debug"}' > "$tmp/server.json"
"$xray_bin" run -test -config "$tmp/server.json"
"$xray_bin" run -config "$tmp/server.json" >"$tmp/server.log" 2>&1 & pids+=("$!")
python3 - "$server_port" <<'PY'
import socket,sys,time
for _ in range(100):
 try:
  s=socket.create_connection(("127.0.0.1",int(sys.argv[1])),.2);s.close();break
 except OSError:time.sleep(.05)
else:sys.exit("VMess server listener failed")
PY
jq -n --arg id "$uuid" --argjson sp "$server_port" --argjson cp "$client_port" '{
 log:{loglevel:"debug"},
 inbounds:[{listen:"127.0.0.1",port:$cp,protocol:"socks",settings:{auth:"noauth",udp:false}}],
 outbounds:[{protocol:"vmess",settings:{vnext:[{address:"127.0.0.1",port:$sp,users:[{id:$id,alterId:0,security:"auto"}]}]},streamSettings:{network:"tcp"}}]
}' > "$tmp/client.json"
"$xray_bin" run -test -config "$tmp/client.json"
"$xray_bin" run -config "$tmp/client.json" >"$tmp/client.log" 2>&1 & pids+=("$!")
python3 - "$client_port" <<'PY'
import socket,sys,time
for _ in range(100):
 try:
  s=socket.create_connection(("127.0.0.1",int(sys.argv[1])),.2);s.close();break
 except OSError:time.sleep(.05)
else:sys.exit("VMess client SOCKS listener failed")
PY
got="$(curl -fsS --max-time 12 --proxy "socks5h://127.0.0.1:$client_port" "http://[$test_target_ipv6]:$echo_port/")" || {
 cat "$tmp/server.log" "$tmp/client.log" >&2; exit 1; }
[[ "$got" == vmess-e2e-ipv6-ok ]] || { echo "Unexpected response: $got" >&2; exit 1; }
echo "PASS: real Xray VMess client -> IPv4 server ingress -> IPv6-only target ($test_source_ipv6 -> $test_target_ipv6)"
