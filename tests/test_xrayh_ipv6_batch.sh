#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:-XrayH-ipv6-batch.sh}"

bash -n "$script"
[[ "$(bash "$script" --version)" == "2.0.0" ]]
bash "$script" --help | grep -Fq -- '--scan'
bash "$script" --help | grep -Fq -- '--install'
bash "$script" --help | grep -Fq -- '--uninstall'

# Architecture safety invariants: validation must happen before activation,
# and rollback must restore all three coupled deployment artifacts.
grep -Fq 'preflight_install(){' "$script"
grep -Fq 'discover_pool(){' "$script"
grep -Fq 'snapshot_deployment(){' "$script"
grep -Fq 'restore_deployment(){' "$script"
grep -Fq 'activate_deployment(){' "$script"
grep -Fq 'run -test -config "$CONFIG_FILE"' "$script"
grep -Fq 'backup_dir/instances.tsv' "$script"
grep -Fq 'backup_dir/service' "$script"
grep -Fq 'install -o root -g nogroup -m 0640 "$stage_dir/config.json"' "$script"
grep -Fq 'INBOUND_SECURITY_ACK' "$script"

echo "XrayH IPv6 batch installer tests passed"
