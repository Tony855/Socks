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

echo "PASS: XrayH batch recovery directory initialization"
