#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:-XrayH-ipv6-batch.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/mockbin" "$tmp/systemd"
cat > "$tmp/mockbin/xray" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$tmp/mockbin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod 0755 "$tmp/mockbin/xray" "$tmp/mockbin/systemctl"

if TEST_TMP="$tmp" SCRIPT_PATH="$script" PATH="$tmp/mockbin:$PATH" bash -c '
  set -Eeuo pipefail
  XRAYH_BATCH_LIBRARY_ONLY=1 source "$SCRIPT_PATH"
  CONFIG_DIR="$TEST_TMP/etc"
  CONFIG_FILE="$CONFIG_DIR/config.json"
  SERVICE_FILE="$TEST_TMP/systemd/xrayH-ipv6-batch.service"
  LOG_DIR="$TEST_TMP/log"
  STATE_FILE="$CONFIG_DIR/instances.tsv"
  DISABLED_FILE="$CONFIG_DIR/disabled.tsv"
  CLIENT_CONFIG_DIR="$CONFIG_DIR/clients"
  XRAY_BIN="$TEST_TMP/mockbin/xray"
  PUBLIC_IPV4="109.176.19.70"
  PORT_BASE=21080
  need_root(){ :; }
  deps(){ :; }
  resolve_xray(){ :; }
  preflight_install(){ :; }
  discover_pool(){ VALIDATED=("2001:4860:4860::8888"); }
  show_plan(){ :; }
  generate_config(){ printf "{}\\n" > "$CONFIG_FILE"; }
  generate_client_configs(){ mkdir -p "$1"; printf "{}\\n" > "$1/client-all.json"; }
  snapshot_deployment(){ :; }
  activate_deployment(){ return 1; }
  restore_deployment(){ printf "%s\\n%s\\n" "$1" "$2" > "$TEST_TMP/restore.args"; }
  install_all
' >"$tmp/output" 2>&1; then
  echo "Expected deployment activation failure" >&2
  exit 1
fi

if grep -Fq "unbound variable" "$tmp/output"; then
  cat "$tmp/output" >&2
  echo "EXIT trap referenced an out-of-scope local variable" >&2
  exit 1
fi
if [[ ! -s "$tmp/restore.args" ]]; then cat "$tmp/output" >&2; echo "Rollback handler was not invoked" >&2; exit 1; fi
grep -Fq "$tmp/etc/.backup." "$tmp/restore.args"
if find "$tmp/etc" -mindepth 1 -maxdepth 1 -type d \( -name '.stage.*' -o -name '.backup.*' \) | grep -q .; then
  echo "Staging or backup directory was not cleaned up" >&2
  exit 1
fi

echo "XrayH batch EXIT trap scope and rollback cleanup test passed"
