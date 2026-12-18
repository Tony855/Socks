#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:?usage: test_xrayh_batch_start_recovery.sh /path/to/XrayH-ipv6.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/config" "$tmp/units" "$tmp/backup/configs" "$tmp/backup/units"
cat > "$tmp/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
set -u
cmd="$1"; shift
unit="${@: -1}"
printf '%s\n' "$cmd $unit" >> "$SYSTEMCTL_LOG"
case "$cmd" in
  enable)
    grep -Fxq "$unit" "$ENABLED_UNITS" || printf '%s\n' "$unit" >> "$ENABLED_UNITS"
    ;;
  disable)
    grep -Fvx "$unit" "$ENABLED_UNITS" > "$ENABLED_UNITS.tmp" || true
    mv "$ENABLED_UNITS.tmp" "$ENABLED_UNITS"
    ;;
  restart|start)
    [[ "$unit" != "${FAIL_RESTART_UNIT:-}" ]] || exit 1
    grep -Fxq "$unit" "$ACTIVE_UNITS" || printf '%s\n' "$unit" >> "$ACTIVE_UNITS"
    ;;
  stop)
    grep -Fvx "$unit" "$ACTIVE_UNITS" > "$ACTIVE_UNITS.tmp" || true
    mv "$ACTIVE_UNITS.tmp" "$ACTIVE_UNITS"
    ;;
  is-active) grep -Fxq "$unit" "$ACTIVE_UNITS" ;;
  is-enabled) grep -Fxq "$unit" "$ENABLED_UNITS" ;;
  daemon-reload) ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$tmp/bin/systemctl"
export PATH="$tmp/bin:$PATH"
export SYSTEMCTL_LOG="$tmp/systemctl.log"
export ACTIVE_UNITS="$tmp/active"
export ENABLED_UNITS="$tmp/enabled"
: > "$SYSTEMCTL_LOG"; : > "$ACTIVE_UNITS"; : > "$ENABLED_UNITS"
# Load definitions without invoking the interactive main entry point.
source "$script"
SERVICE_PREFIX="xrayH-ipv6-batch-"

# Model a three-batch deployment where batch 2 fails to start.
for n in 1 2 3; do
  printf 'candidate-config-%s\n' "$n" > "$tmp/config/batch-$n.json"
  printf 'candidate-unit-%s\n' "$n" > "$tmp/units/${SERVICE_PREFIX}$n.service"
done
printf 'old-config\n' > "$tmp/backup/configs/batch-1.json"
printf 'old-unit\n' > "$tmp/backup/units/${SERVICE_PREFIX}1.service"
printf '%s\n' "${SERVICE_PREFIX}1.service" > "$tmp/backup/old-units"
printf '%s\n' "${SERVICE_PREFIX}1.service" > "$tmp/backup/old-active"
printf '%s\n' "${SERVICE_PREFIX}1.service" > "$tmp/backup/old-enabled"
export FAIL_RESTART_UNIT="${SERVICE_PREFIX}2.service"
if start_batch_services 3; then
  echo 'FAIL: batch startup succeeded despite injected second-batch failure' >&2
  exit 1
fi
grep -Fxq 'restart ${SERVICE_PREFIX}1.service' "$SYSTEMCTL_LOG"
grep -Fxq 'restart ${SERVICE_PREFIX}2.service' "$SYSTEMCTL_LOG"
if grep -Fxq 'restart ${SERVICE_PREFIX}3.service' "$SYSTEMCTL_LOG"; then
  echo 'FAIL: later batch was started after an earlier batch failed' >&2
  exit 1
fi
grep -Fxq "${SERVICE_PREFIX}1.service" "$ACTIVE_UNITS"
[[ "$(wc -l < "$ACTIVE_UNITS")" -eq 1 ]]
# Recovery must stop the partially activated candidate and restore old state.
unset FAIL_RESTART_UNIT
rollback_batch_deployment "$tmp/backup" "$tmp/config" "$tmp/units" "$tmp/legacy.service" "$tmp/legacy.json"
grep -Fxq 'old-config' "$tmp/config/batch-1.json"
grep -Fxq 'old-unit' "$tmp/units/${SERVICE_PREFIX}1.service"
[[ ! -e "$tmp/config/batch-2.json" && ! -e "$tmp/config/batch-3.json" ]]
[[ "$(wc -l < "$ACTIVE_UNITS")" -eq 1 ]]
grep -Fxq "${SERVICE_PREFIX}1.service" "$ACTIVE_UNITS"
grep -Fxq "stop ${SERVICE_PREFIX}1.service" "$SYSTEMCTL_LOG"
echo 'PASS: ordered batch startup stops at first failure and transactionally restores the previous deployment'
