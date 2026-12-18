#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:?usage: test_xrayh_ipv6_deployment_prerequisites.sh /path/to/XrayH-ipv6.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
source "$script"

# The deployment recovery point must be a real directory, not mktemp's default
# regular file. The previous implementation omitted -d and failed here.
TMPDIR="$tmp"
backup_dir="$(create_batch_recovery_dir)"
[[ -d "$backup_dir" ]]
[[ -d "$backup_dir/configs" ]]
[[ -d "$backup_dir/units" ]]
[[ "$(stat -c '%a' "$backup_dir")" == 700 ]]
rm -rf -- "$backup_dir"

# An unusable TMPDIR must fail closed without leaving a partial recovery point.
: > "$tmp/not-a-directory"
if TMPDIR="$tmp/not-a-directory" create_batch_recovery_dir >/dev/null 2>&1; then
  echo "FAIL: recovery directory creation unexpectedly succeeded with a file as TMPDIR" >&2
  exit 1
fi

# Equivalent expanded/compressed IPv6 text must compare as the same address.
ipv6_addresses_equal "2606:4700:4700:0:0:0:0:1111" "2606:4700:4700::1111"
if ipv6_addresses_equal "2606:4700:4700::1111" "2606:4700:4700::1001"; then
  echo "FAIL: different IPv6 addresses compared equal" >&2
  exit 1
fi

# Duplicate spellings of the same address must not create duplicate listeners.
EGRESS_IPV6S="2606:4700:4700::1111,2606:4700:4700:0:0:0:0:1111"
if load_egress_ipv6s >/dev/null 2>&1; then
  echo "FAIL: equivalent duplicate IPv6 addresses were accepted" >&2
  exit 1
fi

echo "PASS: XrayH batch recovery and IPv6 normalization prerequisites"

[[ "$(bash "$script" --version)" == "1.4.5" ]]
grep -Fq '# Version: 1.4.5' "$script"

# Staged configs must carry a JSON suffix and use explicit JSON validation.
grep -Fq 'tmp_config="$(mktemp --suffix=.json "$CONFIG_DIR/.batch-$((i+1)).XXXXXX")"' "$script"
grep -Fq 'run -test -format json -config "$tmp_config"' "$script"
