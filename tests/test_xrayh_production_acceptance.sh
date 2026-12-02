#!/usr/bin/env bash
set -Eeuo pipefail
checker="$1"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
root="$tmp/etc/xrayH-ipv6-batch"
bin="$tmp/bin"
mkdir -p "$root/clients" "$bin"
chmod 0700 "$root/clients"
cat >"$bin/xray" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat >"$bin/systemctl" <<'SH'
#!/usr/bin/env bash
case "$1" in is-active|is-enabled) exit 0;; *) exit 1;; esac
SH
cat >"$bin/ss" <<'SH'
#!/usr/bin/env bash
cat <<'EOF'
LISTEN 0 4096 0.0.0.0:21080 0.0.0.0:*
LISTEN 0 4096 0.0.0.0:21081 0.0.0.0:*
EOF
SH
cat >"$bin/ip" <<'SH'
#!/usr/bin/env bash
cat <<'EOF'
2: eth0    inet6 2001:4860:4860::8888/64 scope global
2: eth0    inet6 2606:4700:4700::1111/64 scope global
EOF
SH
cat >"$bin/curl" <<'SH'
#!/usr/bin/env bash
addr=""
while (($#)); do
  if [[ "$1" == --interface ]]; then addr="$2"; shift 2; else shift; fi
done
if [[ "${CURL_WRONG:-0}" == 1 ]]; then echo "2001:db8::1"; else echo "$addr"; fi
SH
chmod 0755 "$bin/"*
python3 - "$root" <<'PY'
import json,os,sys
root=sys.argv[1]; clients=os.path.join(root,"clients")
rows=[(1,"2001:4860:4860::8888",21080,"socks"),
      (2,"2606:4700:4700::1111",21081,"vmess")]
inbounds=[]; outbounds=[]; rules=[]; all_client_out=[]
for idx,addr,port,proto in rows:
    inbound_tag=f"ipv4-in-{idx}"; outbound_tag=f"ipv6-out-{idx}"
    settings={"accounts":[{"user":"test-user","pass":"do-not-print-this-secret"}]}
    if proto=="vmess": settings={"clients":[{"id":"00000000-0000-4000-8000-000000000001","alterId":0}]}
    inbounds.append({"listen":"0.0.0.0","port":port,"protocol":proto,"tag":inbound_tag,"settings":settings})
    outbounds.append({"protocol":"freedom","tag":outbound_tag,"sendThrough":addr,
                      "streamSettings":{"sockopt":{"domainStrategy":"ForceIPv6"}}})
    rules.append({"type":"field","inboundTag":[inbound_tag],"outboundTag":outbound_tag})
    if proto=="socks":
        proxy={"protocol":"socks","tag":f"proxy-out-{idx}","settings":{"servers":[{"address":"198.51.100.10","port":port,"users":[{"user":"test-user","pass":"do-not-print-this-secret"}]}]}}
    else:
        proxy={"protocol":"vmess","tag":f"proxy-out-{idx}","settings":{"vnext":[{"address":"198.51.100.10","port":port,"users":[{"id":"00000000-0000-4000-8000-000000000001","alterId":0,"security":"auto"}]}]},"streamSettings":{"network":"tcp"}}
    client={"log":{"loglevel":"warning"},"inbounds":[{"listen":"127.0.0.1","port":10800+idx,"protocol":"socks","settings":{"auth":"noauth"},"tag":f"local-{idx}"}],"outbounds":[proxy,{"protocol":"freedom","tag":"direct"}],"routing":{"rules":[{"type":"field","inboundTag":[f"local-{idx}"],"outboundTag":f"proxy-out-{idx}"}]}}
    p=os.path.join(clients,f"client-{idx:03d}.json")
    with open(p,"w") as f: json.dump(client,f)
    os.chmod(p,0o600); all_client_out.append(proxy)
combined={"log":{"loglevel":"warning"},"inbounds":[],"outbounds":all_client_out+[{"protocol":"freedom","tag":"direct"}],"routing":{"rules":[]}}
p=os.path.join(clients,"client-all.json")
with open(p,"w") as f: json.dump(combined,f)
os.chmod(p,0o600)
with open(os.path.join(root,"config.json"),"w") as f: json.dump({"inbounds":inbounds,"outbounds":outbounds,"routing":{"rules":rules}},f)
with open(os.path.join(root,"instances.tsv"),"w") as f:
    for row in rows: f.write("\t".join(map(str,row))+"\n")
os.chmod(os.path.join(root,"instances.tsv"),0o600)
PY
run_checker() {
  PATH="$bin:$PATH" XRAYH_CONFIG_DIR="$root" XRAY_BIN="$bin/xray" bash "$checker" --network
}
if ! output="$(run_checker 2>&1)"; then
  printf '%s\n' "$output" >&2
  echo "expected production acceptance fixture to pass" >&2
  exit 1
fi
grep -q 'PRODUCTION CHECK: PASS' <<<"$output"
if grep -q 'do-not-print-this-secret' <<<"$output"; then
  echo "checker leaked credential material" >&2
  exit 1
fi
if output="$(CURL_WRONG=1 run_checker 2>&1)"; then
  echo "expected mismatched IPv6 egress to fail" >&2
  exit 1
fi
grep -q 'PRODUCTION CHECK: FAIL' <<<"$output"
grep -q 'real IPv6 egress' <<<"$output"
echo "XrayH production acceptance checker tests passed"
