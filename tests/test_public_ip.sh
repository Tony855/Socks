#!/usr/bin/env bash
set -euo pipefail
source_script=${1:?script path required}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '$d' "$source_script" > "$tmp/functions.sh"
# shellcheck disable=SC1090
source "$tmp/functions.sh"

pass=0
fail() { echo "FAIL: $*" >&2; exit 1; }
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
[[ "$(PUBLIC_IPV4_OVERRIDE=151.242.11.70 detect_public_ipv4)" == "151.242.11.70" ]] || fail 'override public address'
pass=$((pass+1))
if PUBLIC_IPV4_OVERRIDE=192.168.1.1 detect_public_ipv4 >/dev/null 2>&1; then fail 'private override should be rejected'; fi
pass=$((pass+1))
echo "PASS: $pass public IPv4 detection tests"
