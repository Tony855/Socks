#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:-XrayH-ipv6.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/mockbin" "$tmp/config" "$tmp/units" "$tmp/backup/configs" "$tmp/backup/units"

# IPv6 membership must compare parsed addresses, not their textual spelling.
cat > "$tmp/mockbin/ip" <<'SH'
#!/usr/bin/env bash
[[ "$*" == "-o -6 addr show scope global" ]] || exit 2
printf '%s\n' '2: eth0 inet6 2606:4700:4700::1111/64 scope global'
SH
chmod 0755 "$tmp/mockbin/ip"
export PATH="$tmp/mockbin:$PATH"
source "$script"
is_local_ipv6 '2606:4700:4700:0:0:0:0:1111' || {
  echo "FAIL: equivalent IPv6 spelling was not recognized" >&2; exit 1;
}
if is_local_ipv6 '2606:4700:4700::1001'; then
  echo "FAIL: unrelated IPv6 was accepted as local" >&2; exit 1
fi

# A failed stop must preserve all candidate artifacts and the recovery point.
cat > "$tmp/mockbin/systemctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SYSTEMCTL_LOG"
unit="${@: -1}"
case "$1" in
  is-active)
    grep -Fxq "$unit" "$ACTIVE_UNITS"
    ;;
  stop)
    if [[ "$unit" == "${FAIL_STOP_UNIT:-}" ]]; then exit 1; fi
    grep -Fvx "$unit" "$ACTIVE_UNITS" > "$ACTIVE_UNITS.tmp" || true
    mv "$ACTIVE_UNITS.tmp" "$ACTIVE_UNITS"
    ;;
  disable|daemon-reload)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
SH
chmod 0755 "$tmp/mockbin/systemctl"
export SYSTEMCTL_LOG="$tmp/systemctl.log"
export ACTIVE_UNITS="$tmp/active-units"
: > "$SYSTEMCTL_LOG"
printf '%s\n' 'xrayH-ipv6-batch-1.service' 'xrayH-ipv6-batch-2.service' > "$ACTIVE_UNITS"

printf 'candidate-one\n' > "$tmp/config/batch-1.json"
printf 'candidate-two\n' > "$tmp/config/batch-2.json"
printf 'candidate-unit-one\n' > "$tmp/units/xrayH-ipv6-batch-1.service"
printf 'candidate-unit-two\n' > "$tmp/units/xrayH-ipv6-batch-2.service"
printf 'previous-config\n' > "$tmp/backup/configs/batch-1.json"
printf 'previous-unit\n' > "$tmp/backup/units/xrayH-ipv6-batch-1.service"
export FAIL_STOP_UNIT="xrayH-ipv6-batch-2.service"

if rollback_batch_deployment "$tmp/backup" "$tmp/config" "$tmp/units" "$tmp/legacy.service" "$tmp/legacy.json"; then
  echo "FAIL: rollback succeeded despite an unconfirmed stop" >&2; exit 1
fi
grep -Fxq 'candidate-one' "$tmp/config/batch-1.json"
grep -Fxq 'candidate-two' "$tmp/config/batch-2.json"
grep -Fxq 'candidate-unit-one' "$tmp/units/xrayH-ipv6-batch-1.service"
grep -Fxq 'candidate-unit-two' "$tmp/units/xrayH-ipv6-batch-2.service"
[[ -d "$tmp/backup/configs" && -d "$tmp/backup/units" ]]
grep -Fxq 'xrayH-ipv6-batch-2.service' "$ACTIVE_UNITS"

# Once all candidates can be stopped, rollback may safely restore the snapshot.
unset FAIL_STOP_UNIT
rollback_batch_deployment "$tmp/backup" "$tmp/config" "$tmp/units" "$tmp/legacy.service" "$tmp/legacy.json"
grep -Fxq 'previous-config' "$tmp/config/batch-1.json"
grep -Fxq 'previous-unit' "$tmp/units/xrayH-ipv6-batch-1.service"
[[ ! -e "$tmp/config/batch-2.json" ]]
[[ ! -e "$tmp/units/xrayH-ipv6-batch-2.service" ]]
echo "XrayH IPv6 review findings tests passed"
