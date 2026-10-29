#!/usr/bin/env bash
set -euo pipefail
script="$1"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
command -v jq >/dev/null
# shellcheck source=/dev/null
source "$script"
XRAY_BIN="$(printenv XRAY_BIN 2>/dev/null || true)"

INBOUND_PROTOCOL=socks
INBOUND_LISTEN=2001:4860:4860::8888
INBOUND_PORT=21080
INBOUND_USER=test-user
INBOUND_PASS='p@ss:/?#'
INBOUND_UUID=11111111-1111-4111-8111-111111111111
UPSTREAM_ADDRESS=8.8.8.8
UPSTREAM_PORT=443
UPSTREAM_USER=up-user
UPSTREAM_PASS='up-pass-123'
UPSTREAM_UUID=22222222-2222-4222-8222-222222222222
UPSTREAM_METHOD=aes-256-gcm
UPSTREAM_FLOW=
UPSTREAM_NETWORK=tcp
UPSTREAM_SECURITY=tls
UPSTREAM_SNI=upstream.example.com
UPSTREAM_PATH=/ws
UPSTREAM_SERVICE_NAME=relay
pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }

# Installer safety invariants: validate before replacing, atomic config swap, and rollback coverage.
grep -Fq 'if ! "$XRAY_BIN" run -test -config "$temp"; then' "$script" || fail 'installer must validate generated config before replacement'
grep -Fq 'mv -f "$temp" "$CONFIG_FILE"' "$script" || fail 'config replacement must use atomic rename'
grep -Fq 'service_backup="$(mktemp "$CONFIG_DIR/.service.XXXXXX")"' "$script" || fail 'existing systemd unit must be backed up'
grep -Fq '执行配置和服务文件回滚' "$script" || fail 'service restart failure must trigger rollback'
! grep -Fq 'accounts:' "$script" || fail 'unsupported HTTP inbound accounts field reintroduced'
pass=$((pass+5))

for proto in socks http vmess vless trojan shadowsocks; do
  UPSTREAM_PROTOCOL="$proto"
  case "$proto" in
    socks|http) UPSTREAM_SECURITY=none ;;
    *) UPSTREAM_SECURITY=tls ;;
  esac
  generate_config > "$tmp/$proto.json" || fail "$proto config generation"
  jq -e --arg proto "$proto" '
    (.inbounds|length==1) and
    (.inbounds[0].listen=="2001:4860:4860::8888") and
    (.inbounds[0].listen|contains(":")) and
    (.inbounds[0].protocol=="socks") and
    (.inbounds[0].settings.udp==false) and
    (.outbounds|length==1) and
    (.outbounds[0].protocol==$proto) and
    (.outbounds[0].tag=="upstream-proxy") and
    (.outbounds[0].sendThrough=="0.0.0.0") and
    (.routing.rules[0].outboundTag=="upstream-proxy") and
    (.routing.rules[0].inboundTag==["ipv6-in-21080"]) and
    ([.outbounds[]|select(.protocol=="freedom")]|length==0)
  ' "$tmp/$proto.json" >/dev/null || fail "$proto IPv6-only / route / outbound invariant"
  if [[ -n "$XRAY_BIN" && -x "$XRAY_BIN" ]]; then
    touch "$tmp/access.log" "$tmp/error.log"
    jq --arg access "$tmp/access.log" --arg error "$tmp/error.log" '.log.access=$access | .log.error=$error' "$tmp/$proto.json" > "$tmp/xray-$proto.json"
    if ! "$XRAY_BIN" run -test -config "$tmp/xray-$proto.json" >"$tmp/xray-test.log" 2>&1; then cat "$tmp/xray-test.log" >&2; fail "$proto Xray-core config validation"; fi
    pass=$((pass+1))
  fi
  pass=$((pass+1))
done

# Verify credentials and protocol-specific upstream settings survive JSON generation.
jq -e '.inbounds[0].settings.users[0] == {user:"test-user",pass:"p@ss:/?#"}' "$tmp/socks.json" >/dev/null || fail 'SOCKS inbound credentials'
jq -e '.outbounds[0].settings.user == "up-user" and .outbounds[0].settings.pass == "up-pass-123"' "$tmp/socks.json" >/dev/null || fail 'SOCKS upstream credentials'
jq -e '.outbounds[0].settings.vnext[0].users[0].id == "22222222-2222-4222-8222-222222222222"' "$tmp/vmess.json" >/dev/null || fail 'VMess upstream UUID'
jq -e '.outbounds[0].settings.vnext[0].users[0].id == "22222222-2222-4222-8222-222222222222"' "$tmp/vless.json" >/dev/null || fail 'VLESS upstream UUID'
jq -e '.outbounds[0].settings.password == "up-pass-123"' "$tmp/trojan.json" >/dev/null || fail 'Trojan upstream password'
jq -e '.outbounds[0].settings.method == "aes-256-gcm" and .outbounds[0].settings.password == "up-pass-123"' "$tmp/shadowsocks.json" >/dev/null || fail 'Shadowsocks cipher'
jq -e '.outbounds[0].streamSettings.security == "tls" and .outbounds[0].streamSettings.tlsSettings.serverName == "upstream.example.com"' "$tmp/vmess.json" >/dev/null || fail 'TLS SNI settings'
pass=$((pass+7))

# TLS wrapping must be represented for SOCKS and HTTP upstreams when selected.
UPSTREAM_PROTOCOL=socks; UPSTREAM_SECURITY=tls; UPSTREAM_NETWORK=tcp
generate_config > "$tmp/socks-tls.json" || fail 'SOCKS TLS config generation'
jq -e '.outbounds[0].streamSettings.security=="tls" and .outbounds[0].streamSettings.tlsSettings.serverName=="upstream.example.com"' "$tmp/socks-tls.json" >/dev/null || fail 'SOCKS TLS settings'
UPSTREAM_PROTOCOL=http
generate_config > "$tmp/http-tls.json" || fail 'HTTP TLS config generation'
jq -e '.outbounds[0].streamSettings.security=="tls" and .outbounds[0].streamSettings.tlsSettings.serverName=="upstream.example.com"' "$tmp/http-tls.json" >/dev/null || fail 'HTTP TLS settings'
if [[ -n "$XRAY_BIN" && -x "$XRAY_BIN" ]]; then
  for proto in socks http; do
    jq --arg access "$tmp/access.log" --arg error "$tmp/error.log" '.log.access=$access | .log.error=$error' "$tmp/$proto-tls.json" > "$tmp/xray-$proto-tls.json"
    if ! "$XRAY_BIN" run -test -config "$tmp/xray-$proto-tls.json" >"$tmp/xray-test.log" 2>&1; then cat "$tmp/xray-test.log" >&2; fail "$proto TLS Xray-core config validation"; fi
    pass=$((pass+1))
  done
fi
pass=$((pass+2))

# Exercise all supported TCP/WS/gRPC combinations with the official Xray parser.
for proto in vmess vless trojan; do
  UPSTREAM_PROTOCOL="$proto"; UPSTREAM_SECURITY=tls
  for network in tcp ws grpc; do
    UPSTREAM_NETWORK="$network"
    generate_config > "$tmp/$proto-$network.json" || fail "$proto/$network generation"
    jq -e --arg network "$network" '.outbounds[0].streamSettings.network==$network and .outbounds[0].streamSettings.security=="tls"' "$tmp/$proto-$network.json" >/dev/null || fail "$proto/$network stream settings"
    if [[ -n "$XRAY_BIN" && -x "$XRAY_BIN" ]]; then
      jq --arg access "$tmp/access.log" --arg error "$tmp/error.log" '.log.access=$access | .log.error=$error' "$tmp/$proto-$network.json" > "$tmp/xray-$proto-$network.json"
      if ! "$XRAY_BIN" run -test -config "$tmp/xray-$proto-$network.json" >"$tmp/xray-test.log" 2>&1; then cat "$tmp/xray-test.log" >&2; fail "$proto/$network Xray-core validation"; fi
      pass=$((pass+1))
    fi
    pass=$((pass+1))
  done
done

# Verify HTTP inbound auth structure and VMess inbound config using Xray Core.
INBOUND_PROTOCOL=http; INBOUND_USER=http-user; INBOUND_PASS=http-pass
UPSTREAM_PROTOCOL=socks; UPSTREAM_NETWORK=tcp; UPSTREAM_SECURITY=none
generate_config > "$tmp/inbound-http.json" || fail 'HTTP inbound generation'
jq -e '.inbounds[0].settings.users[0]=={user:"http-user",pass:"http-pass"}' "$tmp/inbound-http.json" >/dev/null || fail 'HTTP inbound credentials'
INBOUND_PROTOCOL=vmess; INBOUND_UUID=33333333-3333-4333-8333-333333333333
generate_config > "$tmp/inbound-vmess-core.json" || fail 'VMess inbound generation'
if [[ -n "$XRAY_BIN" && -x "$XRAY_BIN" ]]; then
  for name in inbound-http inbound-vmess-core; do
    jq --arg access "$tmp/access.log" --arg error "$tmp/error.log" '.log.access=$access | .log.error=$error' "$tmp/$name.json" > "$tmp/xray-$name.json"
    if ! "$XRAY_BIN" run -test -config "$tmp/xray-$name.json" >"$tmp/xray-test.log" 2>&1; then cat "$tmp/xray-test.log" >&2; fail "$name Xray-core validation"; fi
    pass=$((pass+1))
  done
fi
pass=$((pass+2))

# Public SOCKS/HTTP inbounds must never be generated without authentication.
INBOUND_PROTOCOL=socks; INBOUND_USER=""; INBOUND_PASS="secret"
if generate_config >/dev/null 2>&1; then fail 'unauthenticated public SOCKS inbound accepted'; fi
INBOUND_PROTOCOL=http; INBOUND_USER=""; INBOUND_PASS=""
if generate_config >/dev/null 2>&1; then fail 'unauthenticated public HTTP inbound accepted'; fi
INBOUND_PROTOCOL=socks; INBOUND_USER=test-user; INBOUND_PASS=""
if generate_config >/dev/null 2>&1; then fail 'public SOCKS inbound with empty password accepted'; fi
INBOUND_PROTOCOL=http; INBOUND_USER=http-user; INBOUND_PASS=""
if generate_config >/dev/null 2>&1; then fail 'public HTTP inbound with empty password accepted'; fi
INBOUND_PROTOCOL=socks; INBOUND_USER=test-user; INBOUND_PASS='p@ss:/?#'
INBOUND_LISTEN=fe80::1
if generate_config >/dev/null 2>&1; then fail 'link-local IPv6 listener accepted'; fi
INBOUND_LISTEN=2001:4860:4860::8888

# IPv4 is reserved for upstream-only egress; reject domain/IPv6 endpoints.
UPSTREAM_PROTOCOL=socks; UPSTREAM_ADDRESS=proxy.example.com
if generate_config >/dev/null 2>&1; then fail 'domain upstream endpoint accepted'; fi
UPSTREAM_ADDRESS=2001:4860:4860::8888
if generate_config >/dev/null 2>&1; then fail 'IPv6 upstream endpoint accepted'; fi
UPSTREAM_ADDRESS=8.8.8.8

# Reject malformed ports/UUIDs, incomplete credentials, empty cipher, and unsafe Trojan-without-TLS.
UPSTREAM_PROTOCOL=socks; UPSTREAM_PORT=65536
if generate_config >/dev/null 2>&1; then fail 'invalid upstream port accepted'; fi
UPSTREAM_PORT=443; UPSTREAM_PROTOCOL=vless; UPSTREAM_UUID=bad-uuid
if generate_config >/dev/null 2>&1; then fail 'invalid upstream UUID accepted'; fi
UPSTREAM_PROTOCOL=trojan; UPSTREAM_PASS=secret; UPSTREAM_SECURITY=none
if generate_config >/dev/null 2>&1; then fail 'Trojan without TLS accepted'; fi
UPSTREAM_PROTOCOL=socks; UPSTREAM_SECURITY=none; UPSTREAM_USER=''; UPSTREAM_PASS=orphan-password
if generate_config >/dev/null 2>&1; then fail 'upstream password without username accepted'; fi
UPSTREAM_USER=orphan-user; UPSTREAM_PASS=''
if generate_config >/dev/null 2>&1; then fail 'upstream username without password accepted'; fi
UPSTREAM_PROTOCOL=shadowsocks; UPSTREAM_METHOD=''; UPSTREAM_PASS=secret
if generate_config >/dev/null 2>&1; then fail 'empty Shadowsocks cipher accepted'; fi
UPSTREAM_PROTOCOL=socks; UPSTREAM_METHOD=aes-256-gcm; UPSTREAM_USER=up-user; UPSTREAM_PASS=up-pass-123
UPSTREAM_PORT=00443
generate_config > "$tmp/leading-zero-port.json" || fail 'port with leading zero should normalize'
jq -e '.outbounds[0].settings.port==443' "$tmp/leading-zero-port.json" >/dev/null || fail 'port with leading zero not normalized'
pass=$((pass+7))

# The VMess inbound is also bound IPv6-only and gets its client UUID.
INBOUND_PROTOCOL=vmess; INBOUND_UUID=33333333-3333-4333-8333-333333333333
UPSTREAM_PROTOCOL=socks; UPSTREAM_SECURITY=none
generate_config > "$tmp/inbound-vmess.json" || fail 'VMess inbound generation'
jq -e '.inbounds[0].protocol=="vmess" and .inbounds[0].listen=="2001:4860:4860::8888" and .inbounds[0].settings.clients[0].id=="33333333-3333-4333-8333-333333333333"' "$tmp/inbound-vmess.json" >/dev/null || fail 'VMess inbound IPv6-only invariant'
pass=$((pass+1))

echo "PASS: $pass XrayH IPv6/multi-protocol configuration tests"
