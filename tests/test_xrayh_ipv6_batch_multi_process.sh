#!/usr/bin/env bash
set -euo pipefail
script="$1"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
source "$script"
fail() { echo "FAIL: $*" >&2; exit 1; }
pass=0
IP_PER_PROCESS=50
validate_ip_per_process || fail 'default batch size rejected'
[[ "$(batch_count 0)" == 0 ]] || fail 'zero IPv6 addresses must produce zero batches'
[[ "$(batch_count 50)" == 1 ]] || fail '50 addresses must use one process'
[[ "$(batch_count 51)" == 2 ]] || fail '51 addresses must use two processes'
[[ "$(batch_start_port 1)" == 21130 ]] || fail 'second batch port offset incorrect'
[[ "$(batch_size 51 1)" == 1 ]] || fail 'last partial batch size incorrect'
IP_PER_PROCESS=2
validate_ip_per_process || fail 'custom batch size rejected'
[[ "$(batch_count 5)" == 3 ]] || fail 'custom batch count incorrect'
[[ "$(batch_start_port 1)" == 21082 ]] || fail 'custom batch port offset incorrect'
[[ "$(batch_size 5 2)" == 1 ]] || fail 'custom final batch size incorrect'
IP_PER_PROCESS=0
if validate_ip_per_process >/dev/null 2>&1; then fail 'zero batch size accepted'; fi
IP_PER_PROCESS=50
INBOUND_PORT=65535
if validate_batch_port_range 2 >/dev/null 2>&1; then fail 'port range overflow accepted'; fi
INBOUND_PORT=21080
pass=$((pass+10))
EGRESS_IPV6_LIST=(2606:4700:4700::1111 2606:4700:4700::1001 2001:4860:4860::8888)
INBOUND_LISTEN_IPV4=10.0.0.2
INBOUND_PROTOCOL=socks
INBOUND_USER=test-user
INBOUND_PASS='test:pass'
INBOUND_UUID=11111111-1111-4111-8111-111111111111
EGRESS_STRATEGY=ForceIPv6
SOCKS_UDP_ENABLED=true
IP_PER_PROCESS=2
generate_batch_config 0 "$tmp/batch-1.json" || fail 'first batch generation failed'
generate_batch_config 1 "$tmp/batch-2.json" || fail 'last batch generation failed'
jq -e '
  (.inbounds|length)==2 and (.outbounds|length)==2 and (.routing.rules|length)==2 and
  .inbounds[0].port==21080 and .inbounds[1].port==21081 and
  .outbounds[0].sendThrough=="2606:4700:4700::1111" and
  .outbounds[1].sendThrough=="2606:4700:4700::1001" and
  .routing.rules[0].inboundTag==["ipv4-in-21080"] and
  .routing.rules[0].outboundTag=="ipv6-out-21080" and .inbounds[0].settings.udp==true
' "$tmp/batch-1.json" >/dev/null || fail 'first batch mapping invariant failed'
jq -e '
  (.inbounds|length)==1 and (.outbounds|length)==1 and (.routing.rules|length)==1 and
  .inbounds[0].port==21082 and .outbounds[0].sendThrough=="2001:4860:4860::8888"
' "$tmp/batch-2.json" >/dev/null || fail 'last partial batch mapping invariant failed'
pass=$((pass+2))
EGRESS_IPV6S='2606:4700:4700::1111,2606:4700:4700::1111'
if load_egress_ipv6s >/dev/null 2>&1; then fail 'duplicate manual IPv6 accepted'; fi
EGRESS_IPV6S='fe80::1'
if load_egress_ipv6s >/dev/null 2>&1; then fail 'link-local manual IPv6 accepted'; fi
EGRESS_IPV6S='not-an-ipv6'
if load_egress_ipv6s >/dev/null 2>&1; then fail 'malformed manual IPv6 accepted'; fi
unset EGRESS_IPV6S
EGRESS_IPV6_LIST=(2606:4700:4700::1111 2606:4700:4700::1001 2001:4860:4860::8888)
pass=$((pass+3))

# Batch config generation must enforce the same auth and UUID rules as legacy generation.
INBOUND_PROTOCOL=socks
INBOUND_USER=""
if generate_batch_config 0 "$tmp/invalid-auth.json" >/dev/null 2>&1; then fail 'empty batch SOCKS username accepted'; fi
INBOUND_USER='bad:user'
INBOUND_PASS=secret
if generate_batch_config 0 "$tmp/invalid-auth.json" >/dev/null 2>&1; then fail 'colon in batch SOCKS username accepted'; fi
INBOUND_USER=test-user
INBOUND_PASS="$(python3 -c 'print("bad" + chr(10) + "pass", end="")')"
if generate_batch_config 0 "$tmp/invalid-auth.json" >/dev/null 2>&1; then fail 'newline in batch password accepted'; fi
INBOUND_PROTOCOL=http
INBOUND_PASS=""
if generate_batch_config 0 "$tmp/invalid-auth.json" >/dev/null 2>&1; then fail 'empty batch HTTP password accepted'; fi
INBOUND_PROTOCOL=vmess
INBOUND_UUID=invalid-uuid
if generate_batch_config 0 "$tmp/invalid-vmess.json" >/dev/null 2>&1; then fail 'invalid batch VMess UUID accepted'; fi
INBOUND_UUID=11111111-1111-4111-8111-111111111111
generate_batch_config 0 "$tmp/valid-vmess.json" || fail 'valid VMess UUID rejected'
jq -e '.inbounds[0].protocol=="vmess"' "$tmp/valid-vmess.json" >/dev/null || { cat "$tmp/valid-vmess.json" >&2; fail "VMess batch config protocol missing"; }
pass=$((pass+6))

! grep -Fq -- '--proxy-user' "$script" || fail 'proxy credentials exposed on curl command line'
grep -Fq 'chmod 0600 "$curl_config"' "$script" || fail 'batch curl credentials file is not private'
grep -Fq -- '--config "$curl_config"' "$script" || fail 'batch curl probe does not use protected credentials file'
pass=$((pass+3))
echo "PASS: $pass XrayH IPv6 multi-process batch tests"
