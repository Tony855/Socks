#!/usr/bin/env bash
set -Eeuo pipefail
xray_bin="${1:?XRAY_BIN required}"
script="${2:?XrayH-ipv6.sh required}"
tmp="$(mktemp -d)"
pids=()
source_ipv6="2606:4700:4700::1111"
target_ipv6="2606:4700:4700::2222"
source_added=0
target_added=0
cleanup() {
  for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  if (( source_added )); then sudo ip -6 addr del "$source_ipv6/128" dev lo 2>/dev/null || true; fi
  if (( target_added )); then sudo ip -6 addr del "$target_ipv6/128" dev lo 2>/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
command -v jq >/dev/null
command -v curl >/dev/null
command -v ip >/dev/null
sudo ip -6 addr add "$source_ipv6/128" dev lo; source_added=1
sudo ip -6 addr add "$target_ipv6/128" dev lo; target_added=1
read -r target_port socks_port http_port < <(python3 - <<'PY'
import socket
out=[]
for family,host in ((socket.AF_INET6,"::1"),(socket.AF_INET,"127.0.0.1"),(socket.AF_INET,"127.0.0.1")):
 s=socket.socket(family);s.bind((host,0));out.append(s.getsockname()[1]);s.close()
print(*out)
PY
)
cat > "$tmp/http_target.py" <<'PY'
import http.server,socket,sys
class S(http.server.ThreadingHTTPServer): address_family=socket.AF_INET6
class H(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  open(sys.argv[3],"w").write(self.client_address[0])
  b=b"xray-ipv6-tcp-ok"
  self.send_response(200);self.send_header("Content-Length",str(len(b)));self.end_headers();self.wfile.write(b)
 def log_message(self,*a): pass
s=S((sys.argv[1],int(sys.argv[2])),H)
open(sys.argv[4],"w").write("ready")
s.serve_forever()
PY
python3 "$tmp/http_target.py" "$target_ipv6" "$target_port" "$tmp/source-seen" "$tmp/ready" >"$tmp/target.log" 2>&1 & pids+=("$!")
for _ in $(seq 1 100); do [[ -s "$tmp/ready" ]] && break; sleep .05; done
[[ -s "$tmp/ready" ]] || { cat "$tmp/target.log" >&2; exit 1; }
source "$script"
valid_global_ipv4() { [[ "$1" == 127.0.0.1 ]]; }
valid_global_ipv6() { [[ "$1" == "$source_ipv6" ]]; }
valid_ipv4_bind() { [[ "$1" == 127.0.0.1 ]]; }
for proto in socks http; do
 if [[ "$proto" == socks ]]; then port="$socks_port"; else port="$http_port"; fi
 INBOUND_PROTOCOL="$proto" INBOUND_IPV4=127.0.0.1 INBOUND_LISTEN_IPV4=127.0.0.1
 INBOUND_PORT="$port" INBOUND_USER=tcp-test INBOUND_PASS=tcp-test-pass
 INBOUND_UUID=11111111-1111-4111-8111-111111111111
 EGRESS_IPV6="$source_ipv6" EGRESS_STRATEGY=ForceIPv6 IPV4_MODE=local
 SOCKS_UDP_ENABLED=true
 generate_config | jq --arg access "$tmp/$proto.access.log" --arg error "$tmp/$proto.error.log" '.log.access=$access | .log.error=$error' > "$tmp/$proto.json"
 touch "$tmp/$proto.access.log" "$tmp/$proto.error.log"
 "$xray_bin" run -test -config "$tmp/$proto.json"
 "$xray_bin" run -config "$tmp/$proto.json" >"$tmp/$proto.xray.log" 2>&1 & pids+=("$!")
 python3 - "$port" <<'PY'
import socket,sys,time
for _ in range(100):
 try:
  s=socket.create_connection(("127.0.0.1",int(sys.argv[1])),.2);s.close();break
 except OSError:time.sleep(.05)
else:sys.exit("Xray inbound listener failed")
PY
 if [[ "$proto" == socks ]]; then
  url="socks5h://tcp-test:tcp-test-pass@127.0.0.1:$port"
 else
  url="http://tcp-test:tcp-test-pass@127.0.0.1:$port"
 fi
 got="$(curl -fsS --max-time 8 --proxy "$url" "http://[$target_ipv6]:$target_port/")" || { cat "$tmp/$proto.xray.log" >&2; exit 1; }
 [[ "$got" == "xray-ipv6-tcp-ok" ]] || { echo "$proto unexpected response: $got" >&2; exit 1; }
 [[ "$(cat "$tmp/source-seen")" == "$source_ipv6" ]] || { echo "$proto outbound source IPv6 mismatch" >&2; exit 1; }
 kill "${pids[-1]}" 2>/dev/null || true
 wait "${pids[-1]}" 2>/dev/null || true
 unset 'pids[-1]'
 rm -f "$tmp/source-seen"
 echo "PASS: real $proto authenticated TCP proxy -> IPv6 target with selected IPv6 source"
done
