#!/usr/bin/env bash
set -euo pipefail
source_script=${1:?script path required}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^if \[\[ "\${BASH_SOURCE\[0\]}" == "\$0" \]\]; then$/,$d' "$source_script" > "$tmp/functions.sh"
# shellcheck disable=SC1090
source "$tmp/functions.sh"

# Staged daemon configs must retain a .json suffix for Xray format detection.
staged_config=$(create_staged_config_path "$tmp") || fail 'create staged config path'
[[ "$staged_config" == *.json ]] || fail "staged config must end in .json: $staged_config"
[[ -f "$staged_config" ]] || fail 'staged config file should exist'
rm -f "$staged_config"
pass=1
pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }
# Staged daemon configs must retain a .json suffix for Xray format detection.
staged_config=$(create_staged_config_path "$tmp") || fail 'create staged config path'
[[ "$staged_config" == *.json ]] || fail "staged config must end in .json: $staged_config"
[[ -f "$staged_config" ]] || fail 'staged config file should exist'
rm -f "$staged_config"
pass=$((pass+1))
assert_public() { is_public_ipv4 "$1" || fail "expected public IPv4: $1"; pass=$((pass+1)); }
assert_nonpublic() { if is_public_ipv4 "$1"; then fail "expected non-public IPv4: $1"; fi; pass=$((pass+1)); }
assert_public 151.242.11.70
assert_public 8.8.8.8
assert_nonpublic 10.0.0.1
assert_nonpublic 192.168.1.1
assert_nonpublic 172.16.0.1
assert_nonpublic 127.0.0.1
assert_nonpublic 169.254.1.2
assert_nonpublic 100.64.1.2
assert_nonpublic 192.0.2.2
assert_nonpublic 198.51.100.10
assert_nonpublic 203.0.113.10
assert_nonpublic 224.0.0.1
assert_nonpublic 256.1.1.1
assert_nonpublic not-an-ip
assert_nonpublic 192.88.99.1
[[ "$(PUBLIC_IPV4_OVERRIDE=151.242.11.70 detect_public_ipv4)" == "151.242.11.70" ]] || fail 'override public address'
pass=$((pass+1))
if PUBLIC_IPV4_OVERRIDE=192.168.1.1 detect_public_ipv4 >/dev/null 2>&1; then fail 'private override should be rejected'; fi
pass=$((pass+1))

PUBLIC_IPV4=151.242.11.70
IP_ADDRESSES=(0.0.0.0 0.0.0.0)
START_PORT=23049
PROXY_USER=""
PROXY_PASS=""
UUID=00000000-0000-4000-8000-000000000001
WS_PATH=/ws
HTTP_PATH=/http
ALLOWED_TRANSPORTS=http,https
out="$tmp/out"
mkdir -p "$out"/json "$out"/clients "$out"/qrcodes "$out"/import
generate_socks_configs "$out" test
grep -Fxq 'socks5://151.242.11.70:23049' "$out/import/socks_import_test.txt" || fail 'SOCKS endpoint port 23049'
grep -Fxq 'socks5://151.242.11.70:23050' "$out/import/socks_import_test.txt" || fail 'SOCKS endpoint port 23050'
python3 - "$out/json/socks_config_test.json" <<'PYTHON'
import json,sys
d=json.load(open(sys.argv[1]))
assert [s['server'] for s in d['servers']]==['151.242.11.70','151.242.11.70']
assert [s['port'] for s in d['servers']]==[23049,23050]
assert d["authentication"]["enabled"] is False
assert all("username" not in s and "password" not in s for s in d["servers"])
PYTHON
pass=$((pass+1))
generate_vmess_configs "$out" test
python3 - "$out/json/vmess_config_test.json" <<'PYTHON'
import json,sys,base64
d=json.load(open(sys.argv[1]))
assert [s['server'] for s in d['servers']]==['151.242.11.70','151.242.11.70']
for s in d['servers']:
 j=json.loads(base64.b64decode(s['vmess_link'].split('://',1)[1]))
 assert j['add']=='151.242.11.70'
PYTHON
pass=$((pass+1))
generate_http_configs "$out" test
python3 - "$out/json/http_config_test.json" <<'PYTHON'
import json,sys
d=json.load(open(sys.argv[1]))
assert [s['server'] for s in d['servers']]==['151.242.11.70','151.242.11.70']
assert [s['port'] for s in d['servers']]==[23049,23050]
assert d["authentication"]["enabled"] is False
assert all("username" not in s and "password" not in s for s in d["servers"])
PYTHON
pass=$((pass+1))

# Verify the actual daemon configuration is valid JSON and has the expected inbounds.
runtime_config="$tmp/runtime-config.json"
generate_runtime_config socks 23049 2 "$runtime_config" || fail 'generate SOCKS runtime JSON'
python3 - "$runtime_config" <<'PYTHON'
import json,sys
d=json.load(open(sys.argv[1]))
assert len(d["inbounds"]) == 2
assert [x["port"] for x in d["inbounds"]] == [23049,23050]
assert all(x["protocol"] == "socks" and x["listen"] == "0.0.0.0" for x in d["inbounds"])
assert d["outbounds"][0]["protocol"] == "freedom"
PYTHON
pass=$((pass+1))
generate_runtime_config vmess 25000 1 "$runtime_config" || fail 'generate VMess runtime JSON'
python3 - "$runtime_config" <<'PYTHON'
import json,sys
d=json.load(open(sys.argv[1]))
i=d["inbounds"][0]
assert i["protocol"] == "vmess" and i["port"] == 25000
assert i["settings"]["clients"][0]["id"] == "00000000-0000-4000-8000-000000000001"
assert i["streamSettings"]["network"] == "ws"
assert i["streamSettings"]["wsSettings"]["path"] == "/ws"
PYTHON
pass=$((pass+1))
generate_runtime_config http 26000 1 "$runtime_config" || fail 'generate HTTP runtime JSON'
python3 - "$runtime_config" <<'PYTHON'
import json,sys
d=json.load(open(sys.argv[1]))
assert d["inbounds"][0]["protocol"] == "http"
assert d["inbounds"][0]["settings"]["allowTransparent"] is False
PYTHON
pass=$((pass+1))



# Regression tests for merging new inbounds without dropping unrelated listeners.
cat > "$tmp/previous-config.json" <<'JSON'
{
  "log":{"loglevel":"warning"},
  "inbounds":[
    {"listen":"0.0.0.0","port":22080,"protocol":"vmess","tag":"in-22080","settings":{"clients":[{"id":"00000000-0000-4000-8000-000000000001","alterId":0}]},"streamSettings":{"network":"ws","wsSettings":{"path":"/ws"}}},
    {"listen":"0.0.0.0","port":22081,"protocol":"vmess","tag":"in-22081","settings":{"clients":[{"id":"00000000-0000-4000-8000-000000000002","alterId":0}]},"streamSettings":{"network":"ws","wsSettings":{"path":"/ws"}}}
  ],
  "outbounds":[{"protocol":"freedom","tag":"direct"}],
  "routing":{"rules":[{"type":"field","inboundTag":["in-22080","in-22081"],"outboundTag":"direct"}]}
}
JSON
generate_runtime_config socks 21080 1 "$tmp/generated-socks.json" || fail 'generate SOCKS config for merge'
merge_runtime_config "$tmp/previous-config.json" "$tmp/generated-socks.json" "$tmp/merged-config.json" || fail 'merge additive SOCKS config'
python3 - "$tmp/merged-config.json" <<'PYTHON'
import json,sys
d=json.load(open(sys.argv[1]))
assert {(i['protocol'],i['port']) for i in d['inbounds']} == {('vmess',22080),('vmess',22081),('socks',21080)}
assert d['outbounds'][0] == {'protocol':'freedom','tag':'direct'}
rules=d['routing']['rules']
assert any(r.get('inboundTag') == ['in-21080'] and r.get('outboundTag') == 'direct' for r in rules)
assert any(r.get('inboundTag') == ['in-22080','in-22081'] for r in rules)
PYTHON
pass=$((pass+1))
# Reconfiguring an already-used port replaces only that port's inbound.
generate_runtime_config socks 22080 1 "$tmp/replacement-socks.json" || fail 'generate replacement SOCKS config'
merge_runtime_config "$tmp/previous-config.json" "$tmp/replacement-socks.json" "$tmp/replaced-config.json" || fail 'merge replacement SOCKS config'
python3 - "$tmp/replaced-config.json" <<'PYTHON'
import json,sys
d=json.load(open(sys.argv[1]))
ports={(i['protocol'],i['port']) for i in d['inbounds']}
assert ports == {('socks',22080),('vmess',22081)}, ports
PYTHON
pass=$((pass+1))

# Authentication settings must be encoded as JSON values, not interpolated into syntax.
PROXY_USER='user"quoted'
PROXY_PASS='pass\word'
generate_runtime_config socks 27000 1 "$runtime_config" || fail 'generate authenticated SOCKS JSON'
python3 - "$runtime_config" <<'PYTHON'
import json,sys
i=json.load(open(sys.argv[1]))["inbounds"][0]
assert i["settings"]["auth"] == "password"
assert i["settings"]["accounts"] == [{"user": 'user"quoted', "pass": 'pass\\word'}]
PYTHON
pass=$((pass+1))
PROXY_USER=""
PROXY_PASS=""
if generate_runtime_config invalid 27000 1 "$runtime_config" >/dev/null 2>&1; then fail 'invalid protocol should be rejected'; fi
pass=$((pass+1))
if generate_runtime_config socks 65535 2 "$runtime_config" >/dev/null 2>&1; then fail 'overflow port range should be rejected'; fi
pass=$((pass+1))
UUID=not-a-uuid
if generate_runtime_config vmess 27000 1 "$runtime_config" >/dev/null 2>&1; then fail 'invalid VMess UUID should be rejected'; fi
pass=$((pass+1))
UUID=00000000-0000-4000-8000-000000000001


# Authenticated export includes credentials consistently and percent-encodes URI userinfo.
PROXY_USER='u@ser'
PROXY_PASS='p:a ss'
generate_socks_configs "$out" auth-test
grep -Fxq 'socks5://u%40ser:p%3Aa%20ss@151.242.11.70:23049' "$out/import/socks_import_auth-test.txt" || fail 'SOCKS authenticated URI encoding'
python3 - "$out/json/socks_config_auth-test.json" <<'PYTHON'
import json,sys
d=json.load(open(sys.argv[1]))
assert d["authentication"] == {"enabled":True,"username":"u@ser","password":"p:a ss"}
assert d["servers"][0]["username"] == "u@ser"
PYTHON
pass=$((pass+1))
generate_http_configs "$out" auth-test
grep -Fxq 'http://u%40ser:p%3Aa%20ss@151.242.11.70:23049' "$out/import/http_import_auth-test.txt" || fail 'HTTP authenticated URI encoding'
python3 - "$out/json/http_config_auth-test.json" <<'PYTHON'
import json,sys
d=json.load(open(sys.argv[1]))
assert d["authentication"] == {"enabled":True,"username":"u@ser","password":"p:a ss"}
assert d["servers"][0]["username"] == "u@ser"
PYTHON
pass=$((pass+1))

echo "PASS: $pass public IPv4, exporter, and runtime-config tests"
