#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:?usage: test_xrayh_deploy_rollback.sh /path/to/XrayH-ipv6.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
source "$script"

# Run the actual deployment function against temporary paths and mocked systemd.
CONFIG_DIR="$tmp/etc/xrayH-ipv6"
CONFIG_FILE="$CONFIG_DIR/config.json"
SERVICE_FILE="$tmp/systemd/xrayH-ipv6.service"
LOG_DIR="$tmp/log/xrayH-ipv6"
mkdir -p "$CONFIG_DIR" "$(dirname "$SERVICE_FILE")" "$tmp/bin"
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
cat > "$tmp/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SYSTEMCTL_CALL_LOG"
if [[ "$1" == daemon-reload && "${FAIL_SYSTEMCTL_DAEMON_RELOAD:-0}" == 1 ]]; then exit 1; fi
if [[ "$1" == daemon-reload && "${FAIL_SYSTEMCTL_DAEMON_RELOAD_ROLLBACK_ONLY:-0}" == 1 ]]; then count="$(grep -c '^daemon-reload' "$SYSTEMCTL_CALL_LOG" || true)"; (( count < 2 )) || exit 1; fi
if [[ "$1" == enable && "${FAIL_SYSTEMCTL_ENABLE_RESTORE:-0}" == 1 ]]; then count="$(grep -c '^enable' "$SYSTEMCTL_CALL_LOG" || true)"; (( count < 2 )) && exit 0; exit 1; fi
if [[ "$1" == enable && "${FAIL_SYSTEMCTL_ENABLE:-0}" == 1 ]]; then
  count="$(grep -c '^enable' "$SYSTEMCTL_CALL_LOG" || true)"
  (( count < 2 )) && exit 1
fi
if [[ "$1" == enable ]]; then printf 'enabled\n' > "$MOCK_ENABLED_STATE"; exit 0; fi
if [[ "$1" == disable ]]; then printf 'disabled\n' > "$MOCK_ENABLED_STATE"; exit 0; fi
if [[ "$1" == is-enabled && "${FAIL_SYSTEMCTL_IS_ENABLED:-0}" == 1 ]]; then exit 2; fi
if [[ "$1" == is-enabled ]]; then grep -Fxq enabled "$MOCK_ENABLED_STATE"; exit $?; fi
if [[ "$1" == restart && "${FAIL_SYSTEMCTL_RESTART:-0}" == 1 ]]; then exit 1; fi
if [[ "$1" == restart && "${FAIL_SYSTEMCTL_RESTART_FIRST_ONLY:-0}" == 1 ]]; then
  count="$(grep -c '^restart' "$SYSTEMCTL_CALL_LOG" || true)"
  (( count < 2 )) || exit 0
  exit 1
fi
if [[ "$1" == is-active ]]; then
  if [[ "${FAIL_SYSTEMCTL_IS_ACTIVE_AFTER_FIRST:-0}" == 1 ]]; then
    count="$(grep -c '^is-active' "$SYSTEMCTL_CALL_LOG" || true)"
    (( count < 2 )) || exit 1
  fi
  exit 0
fi
exit 0
MOCK
chmod +x "$tmp/bin/systemctl"
cat > "$tmp/bin/mv" <<'MOCK_MV'
#!/usr/bin/env bash
if [[ "${FAIL_CONFIG_MV:-0}" == 1 && "${3:-}" == "${CONFIG_FILE:-}" ]]; then exit 1; fi
if [[ "${FAIL_SERVICE_MV:-0}" == 1 && "${3:-}" == "${SERVICE_FILE:-}" ]]; then exit 1; fi
exec /bin/mv "$@"
MOCK_MV
chmod +x "$tmp/bin/mv"
cat > "$tmp/bin/mktemp" <<'MOCK_MKTEMP'
#!/usr/bin/env bash
if [[ "${FAIL_CONFIG_MKTEMP:-0}" == 1 && "${1:-}" == "${CONFIG_DIR:-}/.config.XXXXXX.json" ]]; then exit 1; fi
if [[ "${FAIL_SERVICE_BACKUP_MKTEMP:-0}" == 1 && "${1:-}" == "${CONFIG_DIR:-}/.service.XXXXXX" ]]; then exit 1; fi
if [[ "${FAIL_SERVICE_MKTEMP:-0}" == 1 && "${1:-}" == "${SERVICE_FILE:-}.XXXXXX" ]]; then exit 1; fi
exec /usr/bin/mktemp "$@"
MOCK_MKTEMP
chmod +x "$tmp/bin/mktemp"
cat > "$tmp/bin/cp" <<'MOCK_CP'
#!/usr/bin/env bash
if [[ "${1:-}" == "-a" && "${FAIL_CONFIG_CP_PARTIAL:-0}" == 1 && "${2:-}" == "${CONFIG_FILE:-}" ]]; then printf "partial-backup\n" > "${3:-}"; exit 1; fi
if [[ "${1:-}" == "-a" && "${FAIL_CONFIG_CP:-0}" == 1 && "${2:-}" == "${CONFIG_FILE:-}" ]]; then exit 1; fi
if [[ "${1:-}" == "-a" && "${FAIL_CONFIG_RESTORE:-0}" == 1 && "${3:-}" == "${CONFIG_FILE:-}" && "${2:-}" != "${CONFIG_FILE:-}" ]]; then exit 1; fi
if [[ "${1:-}" == "-a" && "${FAIL_SERVICE_RESTORE:-0}" == 1 && "${3:-}" == "${SERVICE_FILE:-}" && "${2:-}" != "${SERVICE_FILE:-}" ]]; then exit 1; fi
if [[ "${1:-}" == "-a" && "${FAIL_SERVICE_CP_PARTIAL:-0}" == 1 && "${2:-}" == "${SERVICE_FILE:-}" && "${3:-}" == *"/.service."* ]]; then printf "partial-service-backup\n" > "${3:-}"; exit 1; fi
if [[ "${1:-}" == "-a" && "${FAIL_SERVICE_CP:-0}" == 1 && "${2:-}" == "${SERVICE_FILE:-}" && "${3:-}" == *"/.service."* ]]; then exit 1; fi
exec /bin/cp "$@"
MOCK_CP
chmod +x "$tmp/bin/cp"
cat > "$tmp/bin/touch" <<'MOCK_TOUCH'
#!/usr/bin/env bash
if [[ "${FAIL_LOG_TOUCH:-0}" == 1 ]]; then
  for path in "$@"; do
    case "$path" in */access.log|*/error.log) exit 1;; esac
  done
fi
exec /usr/bin/touch "$@"
MOCK_TOUCH
chmod +x "$tmp/bin/touch"
cat > "$tmp/bin/chown" <<'MOCK_CHOWN'
#!/usr/bin/env bash
if [[ "${FAIL_CONFIG_CHOWN:-0}" == 1 ]]; then case "${!#}" in *.config.*.json) exit 1;; esac; fi
if [[ "${FAIL_SERVICE_CHOWN:-0}" == 1 ]]; then case "${!#}" in *.service.*) exit 1;; esac; fi
if [[ "${FAIL_LOG_CHOWN:-0}" == 1 ]]; then case "$*" in *access.log*|*error.log*) exit 1;; esac; fi
exec /bin/chown "$@"
MOCK_CHOWN
chmod +x "$tmp/bin/chown"
cat > "$tmp/bin/chmod" <<'MOCK_CHMOD'
#!/usr/bin/env bash
if [[ "${FAIL_CONFIG_CHMOD:-0}" == 1 ]]; then case "${!#}" in *.config.*.json) exit 1;; esac; fi
if [[ "${FAIL_SERVICE_CHMOD:-0}" == 1 ]]; then case "${!#}" in "$SERVICE_FILE".*) exit 1;; esac; fi
if [[ "${FAIL_LOG_CHMOD:-0}" == 1 ]]; then case "$*" in *access.log*|*error.log*) exit 1;; esac; fi
exec /bin/chmod "$@"
MOCK_CHMOD
chmod +x "$tmp/bin/chmod"
cat > "$tmp/bin/cat" <<'MOCK_CAT'
#!/usr/bin/env bash
if [[ "${FAIL_SERVICE_CAT:-0}" == 1 ]]; then exit 1; fi
exec /bin/cat "$@"
MOCK_CAT
chmod +x "$tmp/bin/cat"
cat > "$tmp/bin/install" <<'MOCK_INSTALL'
#!/usr/bin/env bash
if [[ "${FAIL_INSTALL_CONFIG_DIR:-0}" == 1 && "${!#}" == "$CONFIG_DIR" ]]; then exit 1; fi
if [[ "${FAIL_INSTALL_LOG_DIR:-0}" == 1 && "${!#}" == "$LOG_DIR" ]]; then exit 1; fi
exec /usr/bin/install "$@"
MOCK_INSTALL
chmod +x "$tmp/bin/install"
export SERVICE_FILE CONFIG_FILE LOG_DIR CONFIG_DIR
export PATH="$tmp/bin:$PATH"
export SYSTEMCTL_CALL_LOG="$tmp/systemctl.log"
export MOCK_ENABLED_STATE="$tmp/systemd-enabled-state"
printf 'enabled\n' > "$MOCK_ENABLED_STATE"
: > "$SYSTEMCTL_CALL_LOG"

# Public plaintext ingress requires an explicit operator security acknowledgment.
unset INBOUND_SECURITY_ACK
if write_config_and_restart > "$tmp/security-ack.log" 2>&1; then
  echo 'FAIL: deployment accepted public ingress without security acknowledgment' >&2
  exit 1
fi
grep -Fq '公网入站未启用 TLS' "$tmp/security-ack.log" || { echo 'FAIL: missing security acknowledgment was not explained' >&2; exit 1; }
grep -Fq '不会检查或配置主机防火墙、云安全组或来源 IP 白名单' "$script" || { echo 'FAIL: security acknowledgment must not imply firewall verification' >&2; exit 1; }
export INBOUND_SECURITY_ACK=1

# Bypass only host-specific address discovery and the real Xray binary.
is_local_ipv4() { return 0; }
is_local_ipv6() { return 0; }
resolve_xray_bin() { XRAY_BIN="$tmp/fake-xray"; printf '#!/usr/bin/env bash\nexit 0\n' > "$XRAY_BIN"; chmod +x "$XRAY_BIN"; }
generate_config() {
  printf '{"candidate":"new-config"}\n'
  [[ "${FAIL_GENERATE_CONFIG:-0}" != 1 ]]
}
check_xray_listener() {
  printf 'listener-check\\n' >> "$SYSTEMCTL_CALL_LOG"
  [[ "${FAIL_XRAY_LISTENER:-0}" != 1 ]]
}
check_xray_egress() {
  printf 'egress-check\n' >> "$SYSTEMCTL_CALL_LOG"
  [[ "${FAIL_XRAY_EGRESS:-0}" != 1 ]]
}
INBOUND_PROTOCOL=socks
INBOUND_IPV4=8.8.8.8
INBOUND_PORT=21080
INBOUND_USER=test
INBOUND_PASS=test
INBOUND_UUID=11111111-1111-4111-8111-111111111111
EGRESS_IPV6=2001:4860:4860::1

# Directory creation failures must stop deployment before changing existing files.
for dir_case in config log; do
  printf '%s\n' old-config > "$CONFIG_FILE"
  printf '%s\n' old-service > "$SERVICE_FILE"
  export "FAIL_INSTALL_${dir_case^^}_DIR=1"
  if write_config_and_restart > "$tmp/install-$dir_case-dir.log" 2>&1; then
    echo "FAIL: deployment unexpectedly succeeded when $dir_case directory creation failed" >&2
    exit 1
  fi
  grep -Fxq 'old-config' "$CONFIG_FILE" || { echo "FAIL: $dir_case directory failure changed old config" >&2; exit 1; }
  grep -Fxq 'old-service' "$SERVICE_FILE" || { echo "FAIL: $dir_case directory failure changed old service" >&2; exit 1; }
  grep -Fq '创建' "$tmp/install-$dir_case-dir.log" || { echo "FAIL: $dir_case directory failure was not reported" >&2; cat "$tmp/install-$dir_case-dir.log" >&2; exit 1; }
  unset "FAIL_INSTALL_${dir_case^^}_DIR"
  echo "PASS: $dir_case directory creation failure preserved existing deployment"
done

# Log preparation failures must stop deployment before replacing existing config or unit.
for log_case in touch chown chmod; do
  printf '%s\n' old-config > "$CONFIG_FILE"
  printf '%s\n' old-service > "$SERVICE_FILE"
  export "FAIL_LOG_${log_case^^}=1"
  if write_config_and_restart > "$tmp/log-$log_case.log" 2>&1; then
    echo "FAIL: deployment unexpectedly succeeded on log $log_case failure" >&2
    exit 1
  fi
  grep -Fxq 'old-config' "$CONFIG_FILE" || { echo "FAIL: log $log_case failure changed old config" >&2; exit 1; }
  grep -Fxq 'old-service' "$SERVICE_FILE" || { echo "FAIL: log $log_case failure changed old service" >&2; exit 1; }
  grep -Fq '日志' "$tmp/log-$log_case.log" || { echo "FAIL: log $log_case failure was not reported" >&2; cat "$tmp/log-$log_case.log" >&2; exit 1; }
  unset "FAIL_LOG_${log_case^^}"
  echo "PASS: log $log_case failure stopped deployment before config replacement"
done

# Config and service-backup temp creation failures must be reported and leave the old deployment untouched.
for temp_case in config service-backup; do
  printf '%s\n' old-config > "$CONFIG_FILE"
  printf '%s\n' old-service > "$SERVICE_FILE"
  if [[ "$temp_case" == config ]]; then
    export FAIL_CONFIG_MKTEMP=1
  else
    export FAIL_SERVICE_BACKUP_MKTEMP=1
  fi
  if write_config_and_restart > "$tmp/temp-$temp_case.log" 2>&1; then
    echo "FAIL: deployment unexpectedly succeeded when $temp_case temp creation failed" >&2
    exit 1
  fi
  grep -Fxq 'old-config' "$CONFIG_FILE" || { echo "FAIL: $temp_case temp failure changed old config" >&2; exit 1; }
  grep -Fxq 'old-service' "$SERVICE_FILE" || { echo "FAIL: $temp_case temp failure changed old service" >&2; exit 1; }
  grep -Fq '临时' "$tmp/temp-$temp_case.log" || { echo "FAIL: $temp_case temp failure was not reported" >&2; cat "$tmp/temp-$temp_case.log" >&2; exit 1; }
  ! compgen -G "$CONFIG_DIR/.config.*.json" >/dev/null || { echo "FAIL: $temp_case temp failure left candidate config" >&2; exit 1; }
  ! compgen -G "$CONFIG_DIR/.service.*" >/dev/null || { echo "FAIL: $temp_case temp failure left service backup temp" >&2; exit 1; }
  unset FAIL_CONFIG_MKTEMP FAIL_SERVICE_BACKUP_MKTEMP
  echo "PASS: $temp_case temp creation failure preserved existing deployment"
done

# A failed write of the staged systemd unit must preserve the old deployment and clean staged files.
export FAIL_SERVICE_CAT=1
printf '%s\n' old-config > "$CONFIG_FILE"
printf '%s\n' old-service > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/service-unit-write-failure.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly succeeded when writing the service unit failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: service unit write failure changed old config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: service unit write failure changed old service unit' >&2; exit 1; }
if find "$CONFIG_DIR" -maxdepth 1 \( -name '.service.*' -o -name '.config.*.json' -o -name 'config.json.bak.*' \) -print -quit | grep -q .; then
  echo 'FAIL: service unit write failure left staged config or backups' >&2
  exit 1
fi
if find "$(dirname "$SERVICE_FILE")" -maxdepth 1 -name 'xrayH-ipv6.service.*' -print -quit | grep -q .; then
  echo 'FAIL: service unit write failure left staged unit' >&2
  exit 1
fi
grep -Fq '写入临时 systemd 服务文件失败' "$tmp/service-unit-write-failure.log" || { echo 'FAIL: service unit write failure was not reported' >&2; cat "$tmp/service-unit-write-failure.log" >&2; exit 1; }
echo 'PASS: service unit write failure preserved old deployment and cleaned staged files'
unset FAIL_SERVICE_CAT

# Config temp permission failures must leave the old deployment untouched and clean candidate files.
for perm_case in chown chmod; do
  printf '%s\n' old-config > "$CONFIG_FILE"
  printf '%s\n' old-service > "$SERVICE_FILE"
  export "FAIL_CONFIG_${perm_case^^}=1"
  if write_config_and_restart; then
    echo "FAIL: deployment unexpectedly succeeded on config $perm_case failure" >&2
    exit 1
  fi
  grep -Fxq 'old-config' "$CONFIG_FILE" || { echo "FAIL: config $perm_case failure changed old config" >&2; exit 1; }
  grep -Fxq 'old-service' "$SERVICE_FILE" || { echo "FAIL: config $perm_case failure changed old service" >&2; exit 1; }
  if find "$CONFIG_DIR" -maxdepth 1 -name '.config.*.json' -print -quit | grep -q .; then
    echo "FAIL: config $perm_case failure left candidate temp" >&2; exit 1
  fi
  unset "FAIL_CONFIG_${perm_case^^}"
  echo "PASS: config temp $perm_case failure preserved deployment and cleaned temp"
done

# Service temp permission failures must clean candidate files and staged backups.
for perm_case in chmod chown; do
  printf '%s\n' old-config > "$CONFIG_FILE"
  printf '%s\n' old-service > "$SERVICE_FILE"
  export "FAIL_SERVICE_${perm_case^^}=1"
  if write_config_and_restart; then
    echo "FAIL: deployment unexpectedly succeeded on service $perm_case failure" >&2
    exit 1
  fi
  grep -Fxq 'old-config' "$CONFIG_FILE" || { echo "FAIL: service $perm_case failure changed old config" >&2; exit 1; }
  grep -Fxq 'old-service' "$SERVICE_FILE" || { echo "FAIL: service $perm_case failure changed old service" >&2; exit 1; }
  if find "$CONFIG_DIR" -maxdepth 1 \( -name 'config.json.bak.*' -o -name '.service.*' -o -name '.config.*.json' \) -print -quit | grep -q .; then
    echo "FAIL: service $perm_case failure left staged files" >&2; exit 1
  fi
  if find "$(dirname "$SERVICE_FILE")" -maxdepth 1 -name 'xrayH-ipv6.service.*' -print -quit | grep -q .; then
    echo "FAIL: service $perm_case failure left staged unit" >&2; exit 1
  fi
  unset "FAIL_SERVICE_${perm_case^^}"
  echo "PASS: service temp $perm_case failure preserved deployment and cleaned staged files"
done


# Config generation failure must be reported and remove the partial candidate file.
export FAIL_GENERATE_CONFIG=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/config-generation-failure.log" 2>&1; then echo 'FAIL: config generation unexpectedly succeeded' >&2; exit 1; fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: generation failure changed old config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: generation failure changed old service' >&2; exit 1; }
! compgen -G "$CONFIG_DIR/.config.*.json" >/dev/null || { echo 'FAIL: generation failure left candidate temp' >&2; exit 1; }
grep -Fq '生成 Xray 配置失败' "$tmp/config-generation-failure.log" || { echo 'FAIL: generation failure was not reported' >&2; exit 1; }
echo 'PASS: config generation failure preserved deployment and cleaned candidate'
unset FAIL_GENERATE_CONFIG

# Partial config backup copy failure must remove the incomplete backup.
export FAIL_CONFIG_CP_PARTIAL=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/config-backup-partial.log" 2>&1; then echo 'FAIL: partial config backup failure unexpectedly succeeded' >&2; exit 1; fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: partial config backup changed old config' >&2; exit 1; }
! compgen -G "$CONFIG_DIR/config.json.bak.*" >/dev/null || { echo 'FAIL: partial config backup was retained' >&2; exit 1; }
! compgen -G "$CONFIG_DIR/.config.*.json" >/dev/null || { echo 'FAIL: partial config backup left candidate' >&2; exit 1; }
echo 'PASS: partial config backup failure cleaned incomplete backup and candidate'
unset FAIL_CONFIG_CP_PARTIAL

# Partial service backup copy failure must remove both incomplete backups.
export FAIL_SERVICE_CP_PARTIAL=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/service-backup-partial.log" 2>&1; then echo 'FAIL: partial service backup failure unexpectedly succeeded' >&2; exit 1; fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: partial service backup changed old config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: partial service backup changed old service' >&2; exit 1; }
! compgen -G "$CONFIG_DIR/config.json.bak.*" >/dev/null || { echo 'FAIL: service backup failure left config backup' >&2; exit 1; }
! compgen -G "$CONFIG_DIR/.service.*" >/dev/null || { echo 'FAIL: service backup failure left service backup' >&2; exit 1; }
echo 'PASS: partial service backup failure cleaned all incomplete backups'
unset FAIL_SERVICE_CP_PARTIAL

# Config backup copy failure must remove partial backup and candidate temp config.
export FAIL_CONFIG_CP=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart; then
  echo 'FAIL: deployment unexpectedly succeeded when config backup copy failed' >&2
  exit 1
fi
[[ -f "$CONFIG_FILE" ]] || { echo 'FAIL: config backup failure removed the old config' >&2; exit 1; }
if find "$CONFIG_DIR" -maxdepth 1 -name 'config.json.bak.*' -print -quit | grep -q .; then
  echo 'FAIL: config backup copy failure left a partial backup' >&2
  exit 1
fi
if find "$CONFIG_DIR" -maxdepth 1 -name '.config.*.json' -print -quit | grep -q .; then
  echo 'FAIL: config backup copy failure left a candidate temp config' >&2
  exit 1
fi
echo 'PASS: config backup copy failure cleaned partial backup and candidate'
unset FAIL_CONFIG_CP

# Service backup copy failure must remove its temp and the config backup.
export FAIL_SERVICE_CP=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart; then
  echo 'FAIL: deployment unexpectedly succeeded when service backup copy failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: service backup failure changed old config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: service backup failure changed old service unit' >&2; exit 1; }
if find "$CONFIG_DIR" -maxdepth 1 \( -name 'config.json.bak.*' -o -name '.service.*' -o -name '.config.*.json' \) -print -quit | grep -q .; then
  echo 'FAIL: service backup copy failure left temporary backup files' >&2
  exit 1
fi
echo 'PASS: service backup copy failure cleaned all staged backups'
unset FAIL_SERVICE_CP

# Inject failure creating the staged service unit; preserve the old deployment and clean temp files.
export FAIL_SERVICE_MKTEMP=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart; then
  echo 'FAIL: deployment unexpectedly succeeded when service temp creation failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: service temp creation failure changed config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: service temp creation failure changed service unit' >&2; exit 1; }
if find "$CONFIG_DIR" -maxdepth 1 -name '.service.*' -print -quit | grep -q .; then
  echo 'FAIL: service temp creation failure left a staged backup' >&2
  exit 1
fi
echo 'PASS: service temp creation failure preserved deployment and cleaned backup'
unset FAIL_SERVICE_MKTEMP

# Inject service-unit atomic-move failure; restore config and remove the staged backup.
unset FAIL_SYSTEMCTL_ENABLE FAIL_SYSTEMCTL_DAEMON_RELOAD FAIL_SYSTEMCTL_RESTART
export FAIL_SERVICE_MV=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart; then
  echo 'FAIL: deployment unexpectedly succeeded when service-unit move failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: service-unit move failure did not restore config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: service-unit move failure changed old service unit' >&2; exit 1; }
if find "$CONFIG_DIR" -maxdepth 1 -name '.service.*' -print -quit | grep -q .; then
  echo 'FAIL: service-unit move failure left a temporary service backup' >&2
  exit 1
fi
echo 'PASS: service-unit move failure restored config and cleaned temporary backup'
unset FAIL_SERVICE_MV

# Config replacement failure must leave the previous deployment untouched and clean staged files.
# Earlier deliberate rollback-failure cases retain recovery backups; compare against the
# pre-test set so this assertion only detects a backup leaked by this operation.
before_config_backups="$(find "$CONFIG_DIR" -maxdepth 1 -name 'config.json.bak.*' -print | sort)"
export FAIL_CONFIG_MV=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/config-move-failure.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly succeeded when config replacement failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: config replacement failure changed old config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: config replacement failure changed old service' >&2; exit 1; }
! compgen -G "$CONFIG_DIR/.config.*.json" >/dev/null || { echo 'FAIL: config replacement failure left staged config' >&2; exit 1; }
after_config_backups="$(find "$CONFIG_DIR" -maxdepth 1 -name 'config.json.bak.*' -print | sort)"
[[ "$after_config_backups" == "$before_config_backups" ]] || { echo 'FAIL: config replacement failure leaked a new backup' >&2; exit 1; }
echo 'PASS: config replacement failure preserved prior deployment and cleaned staged files'
unset FAIL_CONFIG_MV

# If config restoration itself fails after service-unit move failure, preserve the backup and report it.
export FAIL_SERVICE_MV=1 FAIL_CONFIG_RESTORE=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/move-restore-failure.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly succeeded when config restoration failed' >&2
  exit 1
fi
grep -Fq '恢复旧配置失败' "$tmp/move-restore-failure.log" || { echo 'FAIL: failed config restoration was not reported' >&2; cat "$tmp/move-restore-failure.log" >&2; exit 1; }
grep -Fq '备份保留在' "$tmp/move-restore-failure.log" || { echo 'FAIL: backup retention path was not reported' >&2; cat "$tmp/move-restore-failure.log" >&2; exit 1; }
find "$CONFIG_DIR" -maxdepth 1 -name 'config.json.bak.*' -print -quit | grep -q . || { echo 'FAIL: failed restoration discarded the recovery backup' >&2; exit 1; }
echo 'PASS: failed restoration is reported and recovery backup is retained'
unset FAIL_SERVICE_MV FAIL_CONFIG_RESTORE
rm -f "$CONFIG_DIR"/config.json.bak.*
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"

# Inject enable failure; deployment must fail and restore both previous files.
export FAIL_SYSTEMCTL_ENABLE=1
if write_config_and_restart; then
  echo 'FAIL: deployment unexpectedly succeeded when systemctl enable failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: prior config was not restored' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: prior service unit was not restored' >&2; exit 1; }
grep -Fxq 'daemon-reload' "$SYSTEMCTL_CALL_LOG" || { echo 'FAIL: rollback did not reload systemd' >&2; exit 1; }
grep -Fxq 'restart xrayH-ipv6.service' "$SYSTEMCTL_CALL_LOG" || { echo 'FAIL: rollback did not restart previous service' >&2; exit 1; }

echo 'PASS: mocked systemd enable failure restored prior config and service unit'

# Inject daemon-reload failure and confirm the candidate files are rolled back.
unset FAIL_SYSTEMCTL_ENABLE
export FAIL_SYSTEMCTL_DAEMON_RELOAD=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart; then
  echo 'FAIL: deployment unexpectedly succeeded when daemon-reload failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: daemon-reload failure did not restore config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: daemon-reload failure did not restore service unit' >&2; exit 1; }
echo 'PASS: mocked daemon-reload failure restored prior config and service unit'

# Inject restart failure and confirm the old config and unit are restored.
unset FAIL_SYSTEMCTL_DAEMON_RELOAD
export FAIL_SYSTEMCTL_RESTART=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/rollback-failure.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly succeeded when restart failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: restart failure did not restore config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: restart failure did not restore service unit' >&2; exit 1; }
grep -Fq '回滚不完整' "$tmp/rollback-failure.log" || { echo 'FAIL: incomplete rollback was not clearly reported' >&2; cat "$tmp/rollback-failure.log" >&2; exit 1; }
echo 'PASS: mocked restart failure restored prior files and reported incomplete rollback'

# systemd can report active while the application listener is unavailable.
# The listener health failure must trigger rollback and preserve the previous deployment.
unset FAIL_SYSTEMCTL_ENABLE FAIL_SYSTEMCTL_DAEMON_RELOAD FAIL_SYSTEMCTL_RESTART
export FAIL_XRAY_LISTENER=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/listener-failure.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly succeeded when listener check failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: listener failure did not restore old config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: listener failure did not restore old service unit' >&2; exit 1; }
grep -Fq 'systemd active 但本地 TCP 监听不可用' "$tmp/listener-failure.log" || { echo 'FAIL: listener failure reason was not reported' >&2; cat "$tmp/listener-failure.log" >&2; exit 1; }
echo 'PASS: listener health failure triggered rollback and restored prior deployment'
unset FAIL_XRAY_LISTENER

# An IPv6 egress failure must also restore the prior deployment.
unset FAIL_SYSTEMCTL_ENABLE FAIL_SYSTEMCTL_DAEMON_RELOAD FAIL_SYSTEMCTL_RESTART
export FAIL_XRAY_EGRESS=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/egress-failure.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly succeeded when IPv6 egress verification failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: egress failure did not restore old config' >&2; cat "$tmp/egress-failure.log" >&2; cat "$CONFIG_FILE" >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: egress failure did not restore old service' >&2; cat "$tmp/egress-failure.log" >&2; cat "$SERVICE_FILE" >&2; exit 1; }
grep -Fq 'IPv6 代理端到端出口验证失败' "$tmp/egress-failure.log" || { echo 'FAIL: egress failure reason was not reported' >&2; exit 1; }
echo 'PASS: IPv6 egress failure triggered rollback and restored prior deployment'
unset FAIL_XRAY_EGRESS

# A restored old unit is not considered healthy until systemd reports it active.
export FAIL_XRAY_EGRESS=1 FAIL_SYSTEMCTL_IS_ACTIVE_AFTER_FIRST=1
: > "$SYSTEMCTL_CALL_LOG"
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/old-service-active-failure.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly succeeded after old service active check failed' >&2
  exit 1
fi
grep -Fq '旧服务恢复启动或 active 状态验证失败' "$tmp/old-service-active-failure.log" || { echo 'FAIL: rollback did not verify restored service active state' >&2; cat "$tmp/old-service-active-failure.log" >&2; exit 1; }
old_config_backup="$(sed -n 's/.*旧配置备份保留在：//p' "$tmp/old-service-active-failure.log" | tail -n 1)"
[[ -n "$old_config_backup" && -f "$old_config_backup" ]] || { echo 'FAIL: rollback recovery backup was not retained after old service active failure' >&2; exit 1; }
echo 'PASS: rollback verifies restored old service active state and retains recovery backup on failure'
unset FAIL_XRAY_EGRESS FAIL_SYSTEMCTL_IS_ACTIVE_AFTER_FIRST

# A failed upgrade must restore the previous systemd enabled/disabled state.
unset FAIL_SYSTEMCTL_ENABLE FAIL_SYSTEMCTL_DAEMON_RELOAD FAIL_SYSTEMCTL_RESTART FAIL_XRAY_LISTENER FAIL_XRAY_EGRESS
printf 'disabled\n' > "$MOCK_ENABLED_STATE"
export FAIL_SYSTEMCTL_RESTART_FIRST_ONLY=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
: > "$SYSTEMCTL_CALL_LOG"
if write_config_and_restart > "$tmp/disabled-state-rollback.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly succeeded after the candidate restart failed' >&2
  exit 1
fi
grep -Fxq disabled "$MOCK_ENABLED_STATE" || { echo 'FAIL: rollback changed a previously disabled service to enabled' >&2; cat "$SYSTEMCTL_CALL_LOG" >&2; exit 1; }
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: disabled-state rollback did not restore old config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: disabled-state rollback did not restore old service unit' >&2; exit 1; }
grep -Fxq 'disable xrayH-ipv6.service' "$SYSTEMCTL_CALL_LOG" || { echo 'FAIL: rollback did not restore the disabled state' >&2; exit 1; }
echo 'PASS: failed upgrade preserved the previously disabled systemd state'
unset FAIL_SYSTEMCTL_RESTART_FIRST_ONLY

# An is-enabled query error must stop before replacing either existing file.
unset FAIL_SYSTEMCTL_RESTART_FIRST_ONLY FAIL_SYSTEMCTL_ENABLE FAIL_SYSTEMCTL_DAEMON_RELOAD FAIL_SYSTEMCTL_RESTART
printf 'enabled\n' > "$MOCK_ENABLED_STATE"
export FAIL_SYSTEMCTL_IS_ENABLED=1
printf 'old-config\n' > "$CONFIG_FILE"
printf 'old-service\n' > "$SERVICE_FILE"
: > "$SYSTEMCTL_CALL_LOG"
if write_config_and_restart > "$tmp/is-enabled-query-failure.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly continued after systemctl is-enabled failed' >&2
  exit 1
fi
grep -Fxq 'old-config' "$CONFIG_FILE" || { echo 'FAIL: is-enabled query failure changed the old config' >&2; exit 1; }
grep -Fxq 'old-service' "$SERVICE_FILE" || { echo 'FAIL: is-enabled query failure changed the old service file' >&2; exit 1; }
grep -Fq '读取旧服务开机启用状态失败' "$tmp/is-enabled-query-failure.log" || { echo 'FAIL: is-enabled query failure was not reported clearly' >&2; cat "$tmp/is-enabled-query-failure.log" >&2; exit 1; }
if grep -Eq '^(daemon-reload|enable|restart) ' "$SYSTEMCTL_CALL_LOG"; then
  echo 'FAIL: deployment mutated systemd after is-enabled query failure' >&2
  cat "$SYSTEMCTL_CALL_LOG" >&2
  exit 1
fi
echo 'PASS: is-enabled query error stopped deployment before replacing files or mutating systemd'
unset FAIL_SYSTEMCTL_IS_ENABLED

# First-install failure must remove candidate files because no previous deployment exists.
unset FAIL_SYSTEMCTL_RESTART
export FAIL_SYSTEMCTL_ENABLE=1
rm -f "$CONFIG_FILE" "$SERVICE_FILE"
: > "$SYSTEMCTL_CALL_LOG"
if write_config_and_restart; then
  echo 'FAIL: first deployment unexpectedly succeeded when enable failed' >&2
  exit 1
fi
[[ ! -e "$CONFIG_FILE" ]] || { echo 'FAIL: first-install rollback left candidate config behind' >&2; exit 1; }
[[ ! -e "$SERVICE_FILE" ]] || { echo 'FAIL: first-install rollback left candidate service unit behind' >&2; exit 1; }
grep -Fxq 'disable xrayH-ipv6.service' "$SYSTEMCTL_CALL_LOG" || { echo 'FAIL: first-install rollback did not disable candidate service' >&2; exit 1; }
grep -Fxq 'stop xrayH-ipv6.service' "$SYSTEMCTL_CALL_LOG" || { echo 'FAIL: first-install rollback did not stop candidate service' >&2; exit 1; }
echo 'PASS: first-install failure removed candidate files and disabled candidate service'

grep -Fq 'backup="$CONFIG_FILE.bak.' "$script" && grep -Fq 'H%M%S).${BASHPID}"' "$script" || { echo 'FAIL: backup path must include a timestamp and PID suffix' >&2; exit 1; }
echo 'PASS: config backup path includes a collision-resistant suffix'

# Failed rollback restoration must retain both recovery backups and report their paths.
unset FAIL_SYSTEMCTL_ENABLE FAIL_SYSTEMCTL_DAEMON_RELOAD FAIL_SYSTEMCTL_RESTART FAIL_SYSTEMCTL_IS_ACTIVE_AFTER_FIRST
export FAIL_XRAY_EGRESS=1 FAIL_SERVICE_RESTORE=1 FAIL_SYSTEMCTL_DAEMON_RELOAD_ROLLBACK_ONLY=1
printf 'old-config\\n' > "$CONFIG_FILE"
printf 'old-service\\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/rollback-restore-failure.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly succeeded after rollback restoration failures' >&2
  exit 1
fi
grep -Fq '恢复旧服务文件失败' "$tmp/rollback-restore-failure.log" || { echo 'FAIL: service restore failure was not reported' >&2; cat "$tmp/rollback-restore-failure.log" >&2; exit 1; }
grep -Fq '回滚后的 systemd daemon-reload 失败' "$tmp/rollback-restore-failure.log" || { echo 'FAIL: rollback daemon-reload failure was not reported' >&2; cat "$tmp/rollback-restore-failure.log" >&2; exit 1; }
grep -Fq '回滚不完整' "$tmp/rollback-restore-failure.log" || { echo 'FAIL: incomplete rollback was not reported' >&2; exit 1; }
recovery_config_backup="$(sed -n 's/.*旧配置备份保留在：//p' "$tmp/rollback-restore-failure.log" | tail -n 1)"
recovery_service_backup="$(sed -n 's/.*旧服务文件备份保留在：//p' "$tmp/rollback-restore-failure.log" | tail -n 1)"
[[ -n "$recovery_config_backup" && -s "$recovery_config_backup" ]] || { echo 'FAIL: config recovery backup was not retained' >&2; exit 1; }
[[ -n "$recovery_service_backup" && -s "$recovery_service_backup" ]] || { echo 'FAIL: service recovery backup was not retained' >&2; exit 1; }
echo 'PASS: incomplete rollback reports failures and retains both recovery backups'
unset FAIL_XRAY_EGRESS FAIL_SERVICE_RESTORE FAIL_SYSTEMCTL_DAEMON_RELOAD_ROLLBACK_ONLY

# Failure to restore the old enabled state must also retain recovery backups.
export FAIL_XRAY_EGRESS=1 FAIL_SYSTEMCTL_ENABLE_RESTORE=1
printf 'enabled\\n' > "$MOCK_ENABLED_STATE"
printf 'old-config\\n' > "$CONFIG_FILE"
printf 'old-service\\n' > "$SERVICE_FILE"
if write_config_and_restart > "$tmp/rollback-enabled-state-failure.log" 2>&1; then
  echo 'FAIL: deployment unexpectedly succeeded after enabled-state restoration failed' >&2
  exit 1
fi
grep -Fq '恢复旧服务的开机启用状态失败' "$tmp/rollback-enabled-state-failure.log" || { echo 'FAIL: enabled-state restoration failure was not reported' >&2; cat "$tmp/rollback-enabled-state-failure.log" >&2; exit 1; }
grep -Fq '回滚不完整' "$tmp/rollback-enabled-state-failure.log" || { echo 'FAIL: enabled-state failure was treated as successful rollback' >&2; exit 1; }
recovery_config_backup="$(sed -n 's/.*旧配置备份保留在：//p' "$tmp/rollback-enabled-state-failure.log" | tail -n 1)"
recovery_service_backup="$(sed -n 's/.*旧服务文件备份保留在：//p' "$tmp/rollback-enabled-state-failure.log" | tail -n 1)"
[[ -n "$recovery_config_backup" && -s "$recovery_config_backup" ]] || { echo 'FAIL: config backup was not retained after enabled-state failure' >&2; exit 1; }
[[ -n "$recovery_service_backup" && -s "$recovery_service_backup" ]] || { echo 'FAIL: service backup was not retained after enabled-state failure' >&2; exit 1; }
echo 'PASS: enabled-state restoration failure retains both recovery backups'
unset FAIL_XRAY_EGRESS FAIL_SYSTEMCTL_ENABLE_RESTORE

# Successful first-install path must print the exact firewall/TLS limitation.
unset FAIL_SYSTEMCTL_ENABLE
rm -f "$CONFIG_FILE" "$SERVICE_FILE"
if ! write_config_and_restart > "$tmp/success.log" 2>&1; then
  echo 'FAIL: mocked successful first deployment was rejected' >&2
  cat "$tmp/success.log" >&2
  exit 1
fi
grep -Fq '不会检查或配置主机防火墙、云安全组或来源 IP 白名单' "$tmp/success.log" || {
  echo 'FAIL: successful deployment did not explain firewall verification limits' >&2
  cat "$tmp/success.log" >&2
  exit 1
}
grep -Fq 'TCP 21080 + UDP 21080' "$tmp/success.log" || {
  echo 'FAIL: SOCKS UDP default firewall ports were not explained' >&2
  cat "$tmp/success.log" >&2
  exit 1
}
echo 'PASS: successful deployment clearly warns about TLS, firewall limits, and SOCKS UDP ports'
