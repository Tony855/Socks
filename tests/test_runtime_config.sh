#!/usr/bin/env bash
set -euo pipefail
source_script=${1:?script path required}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^if \[\[ "\${BASH_SOURCE\[0\]}" == "\$0" \]\]; then$/,$d' "$source_script" > "$tmp/functions.sh"
# shellcheck disable=SC1090
source "$tmp/functions.sh"
command -v jq >/dev/null
fail() { echo "FAIL: $*" >&2; exit 1; }
pass=0

cat > "$tmp/old.json" <<'JSON'
{
  "log":{"loglevel":"warning"},
  "inbounds":[
    {"listen":"0.0.0.0","port":22080,"protocol":"vmess","tag":"in-22080","settings":{"clients":[{"id":"11111111-1111-4111-8111-111111111111","alterId":0}]},"streamSettings":{"network":"ws","wsSettings":{"path":"/ws"}}},
    {"listen":"0.0.0.0","port":22081,"protocol":"vmess","tag":"in-22081","settings":{"clients":[{"id":"22222222-2222-4222-8222-222222222222","alterId":0}]},"streamSettings":{"network":"ws","wsSettings":{"path":"/ws"}}}
  ],
  "outbounds":[{"protocol":"freedom","tag":"direct"}],
  "routing":{"rules":[{"type":"field","inboundTag":["in-22080","in-22081"],"outboundTag":"direct"}]}
}
JSON

PUBLIC_IPV4=151.242.11.70
PROXY_USER='socks test'
PROXY_PASS='p@ss:/?#'
generate_runtime_config socks 21080 1 "$tmp/generated.json" || fail 'generate authenticated SOCKS5 config'
merge_runtime_config "$tmp/old.json" "$tmp/generated.json" "$tmp/merged.json" || fail 'merge SOCKS5 with VMess'
jq -e '
  (.inbounds | length == 3) and
  ([.inbounds[] | select(.protocol=="vmess") | .port] | sort == [22080,22081]) and
  ([.inbounds[] | select(.protocol=="socks") | .port] == [21080]) and
  ([.inbounds[] | select(.protocol=="socks") | .settings.auth] == ["password"]) and
  ([.inbounds[] | select(.protocol=="socks") | .settings.ip] == ["151.242.11.70"]) and
  ([.inbounds[] | select(.protocol=="socks") | .settings.accounts[0].user] == ["socks test"]) and
  ([.inbounds[] | select(.protocol=="socks") | .settings.accounts[0].pass] == ["p@ss:/?#"]) and
  ([.routing.rules[] | select(.inboundTag==["in-22080","in-22081"])] | length == 1) and
  ([.routing.rules[] | select(.inboundTag==["in-21080"])] | length == 1) and
  ([.outbounds[] | select(.tag=="direct")] | length == 1)
' "$tmp/merged.json" >/dev/null || fail 'VMess coexistence or SOCKS5 auth invariant'
pass=$((pass+1))

cat > "$tmp/old-with-socks.json" <<'JSON'
{
  "inbounds":[
    {"listen":"0.0.0.0","port":21080,"protocol":"socks","tag":"in-21080","settings":{"auth":"noauth","udp":true}},
    {"listen":"0.0.0.0","port":22080,"protocol":"vmess","tag":"in-22080","settings":{"clients":[{"id":"11111111-1111-4111-8111-111111111111","alterId":0}]}}
  ],
  "outbounds":[{"protocol":"freedom","tag":"direct"},{"protocol":"blackhole","tag":"blocked"}],
  "routing":{"rules":[{"type":"field","inboundTag":["in-21080"],"outboundTag":"blocked"},{"type":"field","outboundTag":"blocked"}]}
}
JSON
merge_runtime_config "$tmp/old-with-socks.json" "$tmp/generated.json" "$tmp/replaced.json" || fail 'replace same-port inbound'
jq -e '
  ([.inbounds[] | select(.port==21080)] | length == 1) and
  ([.inbounds[] | select(.port==21080) | .tag] == ["in-21080"]) and
  ([.inbounds[] | select(.port==22080 and .protocol=="vmess")] | length == 1) and
  ([.routing.rules[] | select(.inboundTag==["in-21080"] and .outboundTag=="blocked")] | length == 0) and
  ([.routing.rules[] | select(.inboundTag==["in-21080"] and .outboundTag=="direct")] | length == 1) and
  (.routing.rules[0].inboundTag == ["in-21080"] and .routing.rules[0].outboundTag == "direct") and
  (.routing.rules[1].outboundTag == "blocked")
' "$tmp/replaced.json" >/dev/null || fail 'same-port replacement retained a stale route or lost inbounds'
pass=$((pass+1))

printf '{broken json' > "$tmp/broken.json"
if merge_runtime_config "$tmp/broken.json" "$tmp/generated.json" "$tmp/should-not-exist.json" 2>/dev/null; then
  fail 'malformed old config should be rejected'
fi
pass=$((pass+1))
echo "PASS: $pass runtime config merge tests"
