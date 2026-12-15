#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:?usage: test_xrayh_deploy_rollback.sh /path/to/XrayH-ipv6.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
source "$script"
fail() { echo "FAIL: $*" >&2; exit 1; }

CONFIG_DIR="$tmp/etc/xrayH-ipv6"
CONFIG_FILE="$CONFIG_DIR/config.json"
LOG_DIR="$tmp/log/xrayH-ipv6"
SYSTEMD_UNIT_DIR="$tmp/systemd"
SERVICE_FILE="$SYSTEMD_UNIT_DIR/xrayH-ipv6.service"
mkdir -p "$CONFIG_DIR" "$LOG_DIR" "$SYSTEMD_UNIT_DIR" "$tmp/bin"

cat > "$tmp/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SYSTEMCTL_CALL_LOG"
case "$1" in
  is-active|is-enabled) exit 0 ;;
  daemon-reload|enable|disable|restart|stop|start) exit 0 ;;
  *) exit 0 ;;
esac
MOCK
chmod +x "$tmp/bin/systemctl"
export SYSTEMCTL_CALL_LOG="$tmp/systemctl.log"
: > "$SYSTEMCTL_CALL_LOG"
export PATH="$tmp/bin:$PATH"

# Upgrade failure: restore previous batch files, unit files, and service state.
backup="$tmp/backup-upgrade"
mkdir -p "$backup/configs" "$backup/units"
printf '%s\n' 'old-batch-config' > "$backup/configs/batch-1.json"
printf '%s\n' 'old-batch-unit' > "$backup/units/xrayH-ipv6-batch-1.service"
printf '%s\n' 'old-single-config' > "$backup/legacy-config"
printf '%s\n' 'old-single-unit' > "$backup/legacy-service"
printf '%s\n' xrayH-ipv6-batch-1.service > "$backup/old-units"
printf '%s\n' xrayH-ipv6-batch-1.service > "$backup/old-active"
printf '%s\n' xrayH-ipv6-batch-1.service > "$backup/old-enabled"
printf '1\n' > "$backup/legacy-service-exists"
printf '1\n' > "$backup/legacy-config-exists"
printf '1\n' > "$backup/legacy-active"
printf '1\n' > "$backup/legacy-enabled"

printf '%s\n' 'candidate-batch-1' > "$CONFIG_DIR/batch-1.json"
printf '%s\n' 'candidate-batch-2' > "$CONFIG_DIR/batch-2.json"
printf '%s\n' 'candidate-unit-1' > "$SYSTEMD_UNIT_DIR/xrayH-ipv6-batch-1.service"
printf '%s\n' 'candidate-unit-2' > "$SYSTEMD_UNIT_DIR/xrayH-ipv6-batch-2.service"
printf '%s\n' 'candidate-single-config' > "$CONFIG_FILE"
printf '%s\n' 'candidate-single-unit' > "$SERVICE_FILE"

rollback_batch_deployment "$backup" "$CONFIG_DIR" "$SYSTEMD_UNIT_DIR" "$SERVICE_FILE" "$CONFIG_FILE" || fail 'upgrade rollback returned failure'
grep -Fxq 'old-batch-config' "$CONFIG_DIR/batch-1.json" || fail 'old batch config not restored'
grep -Fxq 'old-batch-unit' "$SYSTEMD_UNIT_DIR/xrayH-ipv6-batch-1.service" || fail 'old batch unit not restored'
[[ ! -e "$CONFIG_DIR/batch-2.json" ]] || fail 'new batch config was not removed'
[[ ! -e "$SYSTEMD_UNIT_DIR/xrayH-ipv6-batch-2.service" ]] || fail 'new batch unit was not removed'
grep -Fxq 'old-single-config' "$CONFIG_FILE" || fail 'legacy singleton config not restored'
grep -Fxq 'old-single-unit' "$SERVICE_FILE" || fail 'legacy singleton unit not restored'
grep -Fxq 'restart xrayH-ipv6-batch-1.service' "$SYSTEMCTL_CALL_LOG" || fail 'previous active batch was not restarted'
grep -Fxq 'restart xrayH-ipv6.service' "$SYSTEMCTL_CALL_LOG" || fail 'previous active singleton was not restarted'
echo 'PASS: failed batch upgrade restored old batch and legacy deployment'

# First-install failure: remove every candidate artifact when there was no prior deployment.
backup="$tmp/backup-first-install"
mkdir -p "$backup/configs" "$backup/units"
: > "$backup/old-units"; : > "$backup/old-active"; : > "$backup/old-enabled"
printf '0\n' > "$backup/legacy-service-exists"
printf '0\n' > "$backup/legacy-config-exists"
printf '0\n' > "$backup/legacy-active"
printf '0\n' > "$backup/legacy-enabled"
printf '%s\n' 'first-install-config' > "$CONFIG_DIR/batch-1.json"
printf '%s\n' 'first-install-unit' > "$SYSTEMD_UNIT_DIR/xrayH-ipv6-batch-1.service"
rm -f "$CONFIG_DIR/batch-1.json" "$SYSTEMD_UNIT_DIR/xrayH-ipv6-batch-1.service" "$CONFIG_FILE" "$SERVICE_FILE"
printf '%s\n' 'first-install-config' > "$CONFIG_DIR/batch-1.json"
printf '%s\n' 'first-install-unit' > "$SYSTEMD_UNIT_DIR/xrayH-ipv6-batch-1.service"
rollback_batch_deployment "$backup" "$CONFIG_DIR" "$SYSTEMD_UNIT_DIR" "$SERVICE_FILE" "$CONFIG_FILE" || fail 'first-install cleanup returned failure'
[[ ! -e "$CONFIG_DIR/batch-1.json" ]] || fail 'first-install candidate config remained'
[[ ! -e "$SYSTEMD_UNIT_DIR/xrayH-ipv6-batch-1.service" ]] || fail 'first-install candidate unit remained'
[[ ! -e "$SERVICE_FILE" && ! -e "$CONFIG_FILE" ]] || fail 'first-install rollback left legacy files'
echo 'PASS: failed first install removed candidate batch deployment'

# The real deployment path must route post-snapshot failures through transactional recovery.
grep -Fq 'abort_batch_deployment "启动服务失败：$unit_name"' "$script" || fail 'batch restart failure does not invoke rollback'
grep -Fq 'abort_batch_deployment "批次监听验证失败"' "$script" || fail 'listener failure does not invoke rollback'
grep -Fq 'abort_batch_deployment "批次出口验证失败"' "$script" || fail 'egress failure does not invoke rollback'
grep -Fq 'SYSTEMD_UNIT_DIR="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"' "$script" || fail 'systemd unit directory must be overridable for isolated tests'
echo 'PASS: batch activation, listener, and egress failures are wired to recovery'
