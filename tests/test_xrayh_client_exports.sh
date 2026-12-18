#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:-XrayH-ipv6.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
source "$script"
fail() { echo "FAIL: $*" >&2; exit 1; }
INBOUND_IPV4=109.176.19.70
INBOUND_PORT=23049
INBOUND_USER=socksadmin
INBOUND_PASS='p@ss:/?#'
INBOUND_UUID=5f1a20ec-e548-4333-bb5b-7061da53e104
SOCKS_UDP_ENABLED=true
EGRESS_IPV6_LIST=(2a12:bec0:16e:4a2:: 2a12:bec0:16e:4a2::1)

INBOUND_PROTOCOL=socks
generate_client_exports "$tmp/exports" || fail "SOCKS5 export failed"
python3 - "$tmp/exports" <<'PY'
import json, pathlib, sys
root=pathlib.Path(sys.argv[1])
cfg=json.loads((root/"socks_config.json").read_text())
assert cfg["protocol"]=="socks5"
assert cfg["authentication"]=={"enabled":True,"username":"socksadmin","password":"p@ss:/?#"}
assert len(cfg["servers"])==2
assert [x["port"] for x in cfg["servers"]]==[23049,23050]
assert all(x["server"]=="109.176.19.70" and x["udp"] is True for x in cfg["servers"])
lines=(root/"socks_import.txt").read_text().splitlines()
assert lines==[
 "socks5://socksadmin:p%40ss%3A%2F%3F%23@109.176.19.70:23049",
 "socks5://socksadmin:p%40ss%3A%2F%2F%3F%23@109.176.19.70:23050",
]
assert (root/"socks_config.json").stat().st_mode & 0o777 == 0o600
assert (root/"socks_import.txt").stat().st_mode & 0o777 == 0o600
assert root.stat().st_mode & 0o777 == 0o700
PY

INBOUND_PROTOCOL=http
generate_client_exports "$tmp/exports" || fail "HTTP export failed"
python3 - "$tmp/exports" <<'PY'
import json, pathlib, sys
root=pathlib.Path(sys.argv[1])
cfg=json.loads((root/"http_config.json").read_text())
assert cfg["protocol"]=="http" and len(cfg["servers"])==2
assert [x["port"] for x in cfg["servers"]]==[23049,23050]
assert all(x["server"]=="109.176.19.70" and x["udp"] is False for x in cfg["servers"])
assert len((root/"http_import.txt").read_text().splitlines())==2
assert not (root/"socks_config.json").exists()
assert not (root/"socks_import.txt").exists()
PY

INBOUND_PROTOCOL=vmess
generate_client_exports "$tmp/exports" || fail "VMess export failed"
python3 - "$tmp/exports" <<'PY'
import base64, json, pathlib, sys
root=pathlib.Path(sys.argv[1])
cfg=json.loads((root/"v2rayn_config.json").read_text())
assert cfg["version"]=="1.0" and len(cfg["servers"])==2
for i,server in enumerate(cfg["servers"]):
    assert server["address"]=="109.176.19.70"
    assert server["port"]==23049+i
    assert server["id"]=="5f1a20ec-e548-4333-bb5b-7061da53e104"
    assert server["network"]=="tcp" and server["path"]==""
links=(root/"vmess_import.txt").read_text().splitlines()
assert len(links)==2
for i,line in enumerate(links):
    assert line.startswith("vmess://")
    share=json.loads(base64.b64decode(line[8:]))
    assert share["add"]=="109.176.19.70" and share["port"]==str(23049+i)
    assert share["net"]=="tcp" and share["tls"]==""
    assert share["id"]=="5f1a20ec-e548-4333-bb5b-7061da53e104"
assert not (root/"http_config.json").exists()
assert not (root/"http_import.txt").exists()
assert (root/"v2rayn_config.json").stat().st_mode & 0o777 == 0o600
assert (root/"vmess_import.txt").stat().st_mode & 0o777 == 0o600
PY

before="$(sha256sum "$tmp/exports/vmess_import.txt" | awk '{print $1}')"
INBOUND_PROTOCOL=invalid
if generate_client_exports "$tmp/exports" >/dev/null 2>&1; then fail "unsupported protocol accepted"; fi
after="$(sha256sum "$tmp/exports/vmess_import.txt" | awk '{print $1}')"
[[ "$before" == "$after" ]] || fail "failed export modified the previous successful export"
echo "XrayH client import export regression tests passed"
