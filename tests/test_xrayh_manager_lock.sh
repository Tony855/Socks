#!/usr/bin/env bash
set -Eeuo pipefail
script="$1"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
XRAYH_BATCH_LIBRARY_ONLY=1 source "$script"
CONFIG_DIR="$tmp/etc/xrayH-ipv6-batch"
MANAGER_SETTINGS_FILE="$CONFIG_DIR/manager.env"
with_manager_lock lock_probe
chmod 0750 "$CONFIG_DIR"
chown root:nogroup "$CONFIG_DIR"

lock_probe() { :; }
with_manager_lock lock_probe
[[ "$(stat -c '%a' "$CONFIG_DIR/.manager.lock")" == 600 ]]

# A second writer must fail fast while another process holds the lock.
exec 9> "$CONFIG_DIR/.manager.lock"
flock -n 9
if with_manager_lock lock_probe >"$tmp/contended.out" 2>&1; then
  echo "expected concurrent mutation to be rejected" >&2
  exit 1
fi
grep -q '另一个 XrayH 配置变更操作正在执行' "$tmp/contended.out"
flock -u 9
exec 9>&-

# The descriptor is scoped to the caller; returning from the menu operation
# must release it so the next action in the same interactive process works.
with_manager_lock lock_probe
exec 9> "$CONFIG_DIR/.manager.lock"
flock -n 9
flock -u 9
exec 9>&-

# Settings persistence must not make the service config directory unreadable.
PORT_BASE=21080
PROTOCOLS="socks,http,vmess"
MAX_INSTANCES=256
IPV6_PROBE_JOBS=32
IPV6_PROBE_CONNECT_TIMEOUT=2
IPV6_PROBE_TIMEOUT=5
IPV6_PROBE_TOTAL_TIMEOUT=20
save_manager_settings
[[ "$(stat -c '%a' "$CONFIG_DIR")" == 750 ]]
[[ "$(stat -c '%U:%G' "$CONFIG_DIR")" == "root:nogroup" ]]
[[ "$(stat -c '%a' "$MANAGER_SETTINGS_FILE")" == 600 ]]
[[ "$(stat -c '%a' "$CONFIG_DIR/.manager.lock")" == 600 ]]

# Refuse a symlink lock path rather than following it.
rm -f "$CONFIG_DIR/.manager.lock"
touch "$tmp/lock-target"
ln -s "$tmp/lock-target" "$CONFIG_DIR/.manager.lock"
if with_manager_lock lock_probe >"$tmp/symlink.out" 2>&1; then
  echo "expected symlink lock rejection" >&2
  exit 1
fi
grep -q '符号链接' "$tmp/symlink.out"
echo "XrayH manager operation lock and settings permissions tests passed"
