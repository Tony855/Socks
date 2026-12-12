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
command -v ip >/dev/null
sudo ip -6 addr add "$source_ipv6/128" dev lo
source_added=1
sudo ip -6 addr add "$target_ipv6/128" dev lo
target_added=1
read -r proxy_port target_port < <(python3 - <<'PY'
import socket
ports=[]
for family,host in ((socket.AF_INET,"127.0.0.1"),(socket.AF_INET6,"::1")):
 s=socket.socket(family);s.bind((host,0));ports.append(s.getsockname()[1]);s.close()
print(*ports)
PY
)
cat > "$tmp/udp_echo.py" <<'PY'
import socket,sys
s=socket.socket(socket.AF_INET6,socket.SOCK_DGRAM)
s.bind((sys.argv[1],int(sys.argv[2])))
open(sys.argv[3],"w").write("ready")
while True:
 data,peer=s.recvfrom(65535)
 s.sendto(b"udp-ipv6-ok:"+data,peer)
PY
python3 "$tmp/udp_echo.py" "$target_ipv6" "$target_port" "$tmp/ready" >"$tmp/echo.log" 2>&1 & pids+=("$!")
for _ in $(seq 1 100); do [[ -s "$tmp/ready" ]] && break; sleep .05; done
[[ -s "$tmp/ready" ]] || { cat "$tmp/echo.log" >&2; exit 1; }
source "$script"
valid_global_ipv4() { [[ "$1" == 127.0.0.1 ]]; }
valid_global_ipv6() { [[ "$1" == "$source_ipv6" ]]; }
valid_ipv4_bind() { [[ "$1" == 127.0.0.1 ]]; }
INBOUND_PROTOCOL=socks INBOUND_IPV4=127.0.0.1 INBOUND_LISTEN_IPV4=127.0.0.1
INBOUND_PORT="$proxy_port" INBOUND_USER=udp-test INBOUND_PASS=udp-test-pass
INBOUND_UUID=11111111-1111-4111-8111-111111111111
EGRESS_IPV6="$source_ipv6" EGRESS_STRATEGY=ForceIPv6 IPV4_MODE=local
SOCKS_UDP_ENABLED=true
generate_config | jq --arg access "$tmp/access.log" --arg error "$tmp/error.log" '.log.access=$access | .log.error=$error' > "$tmp/server.json"
touch "$tmp/access.log" "$tmp/error.log"
"$xray_bin" run -test -config "$tmp/server.json"
"$xray_bin" run -config "$tmp/server.json" >"$tmp/xray.log" 2>&1 & pids+=("$!")
python3 - "$proxy_port" "$target_ipv6" "$target_port" <<'PY'
import socket,struct,sys,time
proxy_port=int(sys.argv[1]); target=sys.argv[2]; target_port=int(sys.argv[3])
tcp=socket.create_connection(("127.0.0.1",proxy_port),timeout=3)
tcp.settimeout(3)
tcp.sendall(b"\x05\x01\x02")
if tcp.recv(2)!=b"\x05\x02": raise SystemExit("SOCKS username/password method not accepted")
u=b"udp-test";p=b"udp-test-pass"
tcp.sendall(b"\x01"+bytes([len(u)])+u+bytes([len(p)])+p)
if tcp.recv(2)!=b"\x01\x00": raise SystemExit("SOCKS authentication failed")
tcp.sendall(b"\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00")
head=tcp.recv(4)
if len(head)!=4 or head[:2]!=b"\x05\x00": raise SystemExit("UDP ASSOCIATE failed: "+repr(head))
atyp=head[3]
if atyp==1:
 addr=socket.inet_ntoa(tcp.recv(4))
elif atyp==4:
 addr=socket.inet_ntop(socket.AF_INET6,tcp.recv(16))
elif atyp==3:
 n=tcp.recv(1)[0];addr=tcp.recv(n).decode()
else: raise SystemExit("Unknown relay address type")
port=struct.unpack("!H",tcp.recv(2))[0]
if addr in ("0.0.0.0","::"): addr="127.0.0.1"
udp=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);udp.settimeout(5)
packet=b"\x00\x00\x00\x04"+socket.inet_pton(socket.AF_INET6,target)+struct.pack("!H",target_port)+b"udp-probe"
udp.sendto(packet,(addr,port))
reply,_=udp.recvfrom(65535)
if len(reply)<4 or reply[:3]!=b"\x00\x00\x00": raise SystemExit("Malformed SOCKS UDP response: "+repr(reply[:8]))
pos=4
if reply[3]==1: pos+=4
elif reply[3]==4: pos+=16
elif reply[3]==3: pos+=1+reply[pos]
else: raise SystemExit("Unknown response address type")
pos+=2
if reply[pos:]!=b"udp-ipv6-ok:udp-probe":
 raise SystemExit("Unexpected UDP echo payload: "+repr(reply[pos:]))
print("PASS: SOCKS5 UDP ASSOCIATE forwarded datagram through IPv6-bound Xray outbound")
udp.close();tcp.close()
PY
