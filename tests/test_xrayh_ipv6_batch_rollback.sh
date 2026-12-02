#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:-XrayH-ipv6-batch.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/etc" "$tmp/systemd" "$tmp/log" "$tmp/mockbin" "$tmp/stage/clients" "$tmp/backup"
cat > "$tmp/mockbin/systemctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SYSTEMCTL_LOG"
if [[ "$1" == restart && ! -e "$SYSTEMCTL_FAIL_MARKER" ]]; then
  : > "$SYSTEMCTL_FAIL_MARKER"
  exit 1
fi
exit 0
SH
cat > "$tmp/mockbin/xray" <<'SH'
#!/usr/bin/env bash
[[ "$1" == run && "$2" == -test ]]
SH
chmod 0755 "$tmp/mockbin/systemctl" "$tmp/mockbin/xray"
export PATH="$tmp/mockbin:$PATH"
export SYSTEMCTL_LOG="$tmp/systemctl.log"
export SYSTEMCTL_FAIL_MARKER="$tmp/restart-failed-once"

XRAYH_BATCH_LIBRARY_ONLY=1 source "$script"
CONFIG_DIR="$tmp/etc"
CONFIG_FILE="$CONFIG_DIR/config.json"
STATE_FILE="$CONFIG_DIR/instances.tsv"
DISABLED_FILE="$CONFIG_DIR/disabled.tsv"
SERVICE_FILE="$tmp/systemd/xrayH-ipv6-batch.service"
LOG_DIR="$tmp/log"
XRAY_BIN="$tmp/mockbin/xray"

printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-state\n' > "$STATE_FILE"
printf 'old-disabled\n' > "$DISABLED_FILE"
printf 'old-unit\n' > "$SERVICE_FILE"
snapshot_deployment "$tmp/backup"
OLD_ENABLED=1
OLD_ACTIVE=1

printf 'new-config\n' > "$tmp/stage/config.json"
printf 'new-state\n' > "$tmp/stage/config.json.instances"
printf 'new-disabled\n' > "$tmp/stage/disabled.tsv"
if activate_deployment "$tmp/stage"; then
  echo "Expected mocked service restart failure" >&2
  exit 1
fi
restore_deployment "$tmp/backup" 1

grep -Fxq 'old-config' "$CONFIG_FILE"
grep -Fxq 'old-state' "$STATE_FILE"
grep -Fxq 'old-disabled' "$DISABLED_FILE"
grep -Fxq 'old-unit' "$SERVICE_FILE"
grep -Fq 'enable xrayH-ipv6-batch.service' "$SYSTEMCTL_LOG"
grep -Fq 'restart xrayH-ipv6-batch.service' "$SYSTEMCTL_LOG"
[[ -e "$SYSTEMCTL_FAIL_MARKER" ]]

echo "XrayH IPv6 batch rollback integration test passed"
