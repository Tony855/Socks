#!/usr/bin/env bash
set -euo pipefail
script="$1"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
command -v jq >/dev/null
source "$script"
pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }

INBOUND_PROTOCOL=socks
INBOUND_IPV4=8.8.8.8
INBOUND_PORT=21080
INBOUND_USER=test-user
INBOUND_PASS='p@ss:/?#'
INBOUND_UUID=11111111-1111-4111-8111-111111111111
EGRESS_IPV6=2001:4860:4860::8888

grep -Fq 'if ! "$XRAY_BIN" run -test -config "$temp"; then' "$script" || fail 'must validate config before replacement'
grep -Fq 'mv -f "$temp" "$CONFIG_FILE"' "$script" || fail 'config replacement must be atomic'
grep -Fq 'sendThrough:$ipv6' "$script" || fail 'egress must bind selected IPv6 source'
! grep -Fq 'upstream-proxy' "$script" || fail 'upstream proxy chain must be removed'
! grep -Fq 'sendThrough:"0.0.0.0"' "$script" || fail 'IPv4 egress binding must not return'
pass=$((pass+5))

# Deployment safety invariants: validate before replacement, preserve prior files,
# run as an unprivileged account, and keep the writable surface limited to logs.
grep -Fq 'cp -a "$CONFIG_FILE" "$backup"' "$script" || fail 'existing config must be backed up before replacement'
grep -Fq 'cp -a "$backup" "$CONFIG_FILE"' "$script" || fail 'failed service start must restore old config'
grep -Fq 'cp -a "$service_backup" "$SERVICE_FILE"' "$script" || fail 'failed service start must restore old service unit'
grep -Fq 'User=nobody' "$script" || fail 'service must not run as root'
grep -Fq 'NoNewPrivileges=true' "$script" || fail 'service must disable privilege escalation'
grep -Fq 'ProtectSystem=full' "$script" || fail 'service filesystem protection missing'
grep -Fq 'ProtectHome=true' "$script" || fail 'service home protection missing'
grep -Fq 'ReadWritePaths=$LOG_DIR' "$script" || fail 'service writable paths must be restricted to logs'
! grep -Eq 'rm[[:space:]]+-rf[[:space:]]+/(var/lib/docker|var/lib/containers|etc|usr|var/log)' "$script" || fail 'dangerous broad cleanup detected'
pass=$((pass+9))

# Every systemd deployment step must be checked and use the shared rollback path.
grep -Fq 'if ! systemctl daemon-reload; then' "$script" || fail 'daemon-reload failure must trigger rollback'
grep -Fq 'if ! systemctl enable xrayH-ipv6.service; then' "$script" || fail 'enable failure must trigger rollback'
grep -Fq 'rollback_deployment "systemctl daemon-reload"' "$script" || fail 'daemon-reload rollback call missing'
grep -Fq 'rollback_deployment "systemctl enable"' "$script" || fail 'enable rollback call missing'
grep -Fq 'rollback_deployment "服务重启或运行状态检查"' "$script" || fail 'restart failure rollback call missing'
grep -Fq 'cp -a "$service_backup" "$SERVICE_FILE"' "$script" || fail 'rollback must restore previous service unit'
pass=$((pass+6))

for proto in socks http vmess; do
 INBOUND_PROTOCOL="$proto"
 generate_config > "$tmp/$proto.json" || fail "$proto generation"
 jq -e --arg proto "$proto" '
   (.inbounds|length==1) and
   (.inbounds[0].listen=="8.8.8.8") and
   (.inbounds[0].protocol==$proto) and
   (.inbounds[0].port==21080) and
   (.outbounds|length==1) and
   (.outbounds[0].protocol=="freedom") and
   (.outbounds[0].tag=="direct-ipv6") and
   (.outbounds[0].sendThrough=="2001:4860:4860::8888") and
   (.outbounds[0].sockopt.domainStrategy=="UseIPv6") and
   (.routing.rules[0].outboundTag=="direct-ipv6") and
   (.routing.rules[0].inboundTag==["ipv4-in"])
 ' "$tmp/$proto.json" >/dev/null || fail "$proto architecture invariant"
 if [[ -n "${XRAY_BIN:-}" && -x "$XRAY_BIN" ]]; then
   # Redirect log paths to the temporary test directory; CI should not need /var/log privileges or files.
   jq --arg access "$tmp/access.log" --arg error "$tmp/error.log" '.log.access=$access | .log.error=$error' "$tmp/$proto.json" > "$tmp/$proto.validate.json" || fail "$proto validation config preparation"
   touch "$tmp/access.log" "$tmp/error.log"
   "$XRAY_BIN" run -test -config "$tmp/$proto.validate.json" || fail "$proto rejected by real Xray Core"
 fi
 pass=$((pass+1))
done
if [[ -n "${XRAY_BIN:-}" && -x "$XRAY_BIN" ]]; then
 echo "PASS: official Xray Core accepted SOCKS, HTTP, and VMess configs"
else
 echo "SKIP: XRAY_BIN unavailable; real-core config validation not run"
fi
jq -e '.inbounds[0].settings.accounts[0]=={user:"test-user",pass:"p@ss:/?#"} and .inbounds[0].settings.udp==false' "$tmp/socks.json" >/dev/null || fail 'SOCKS auth/UDP settings'
INBOUND_PROTOCOL=http
generate_config > "$tmp/http-auth.json"
jq -e '.inbounds[0].settings.accounts[0]=={user:"test-user",pass:"p@ss:/?#"}' "$tmp/http-auth.json" >/dev/null || fail 'HTTP auth settings'
INBOUND_PROTOCOL=vmess
generate_config > "$tmp/vmess-auth.json"
jq -e '.inbounds[0].settings.clients[0].id=="11111111-1111-4111-8111-111111111111" and .inbounds[0].streamSettings.network=="tcp"' "$tmp/vmess-auth.json" >/dev/null || fail 'VMess settings'
pass=$((pass+3))

INBOUND_PROTOCOL=socks; INBOUND_USER=""; INBOUND_PASS=secret
if generate_config >/dev/null 2>&1; then fail 'empty SOCKS username accepted'; fi
INBOUND_USER=test-user; INBOUND_PASS=""
if generate_config >/dev/null 2>&1; then fail 'empty SOCKS password accepted'; fi
INBOUND_PROTOCOL=http; INBOUND_USER=""; INBOUND_PASS=""
if generate_config >/dev/null 2>&1; then fail 'unauthenticated HTTP accepted'; fi
INBOUND_PROTOCOL=vmess; INBOUND_UUID=bad-uuid
if generate_config >/dev/null 2>&1; then fail 'invalid VMess UUID accepted'; fi
INBOUND_UUID=11111111-1111-4111-8111-111111111111; INBOUND_PORT=0
if generate_config >/dev/null 2>&1; then fail 'invalid port accepted'; fi
INBOUND_PORT=21080; EGRESS_IPV6=fe80::1
if generate_config >/dev/null 2>&1; then fail 'link-local IPv6 egress accepted'; fi
EGRESS_IPV6=2001:4860:4860::8888; INBOUND_IPV4=2001:4860:4860::8888
if generate_config >/dev/null 2>&1; then fail 'IPv6 inbound accepted'; fi
INBOUND_IPV4=proxy.example.com
if generate_config >/dev/null 2>&1; then fail 'domain inbound accepted'; fi
pass=$((pass+8))
echo "PASS: $pass XrayH IPv4-in/IPv6-direct-out configuration tests"
