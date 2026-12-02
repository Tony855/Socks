#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:-XrayH-ipv6-batch.sh}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/mockbin"

cat > "$tmp/mockbin/ip" <<'SH'
#!/usr/bin/env bash
printf '2001:4860::1 dev eth0 src 2001:4860::1\n'
SH
cat > "$tmp/mockbin/curl" <<'SH'
#!/usr/bin/env bash
addr=""
while (($#)); do
  case "$1" in
    --interface) addr="$2"; shift 2 ;;
    *) shift ;;
  esac
done
sleep 0.3
if [[ "$addr" == "2001:4860::10" ]]; then
  printf '2001:4860::99\n'
else
  printf '%s\n' "$addr"
fi
SH
chmod 0755 "$tmp/mockbin/ip" "$tmp/mockbin/curl"

PATH="$tmp/mockbin:$PATH" TEST_TMP="$tmp" SCRIPT_PATH="$script" bash -c '
  set -Eeuo pipefail
  unset IPV6_PROBE_JOBS IPV6_PROBE_CONNECT_TIMEOUT IPV6_PROBE_TIMEOUT IPV6_PROBE_TOTAL_TIMEOUT
  XRAYH_BATCH_LIBRARY_ONLY=1 source "$SCRIPT_PATH"
  [[ "$IPV6_PROBE_JOBS" == 32 ]]
  [[ "$IPV6_PROBE_CONNECT_TIMEOUT" == 2 ]]
  [[ "$IPV6_PROBE_TIMEOUT" == 5 ]]
  [[ "$IPV6_PROBE_TOTAL_TIMEOUT" == 20 ]]
  IPV6_PROBE_JOBS=16
  IPV6_PROBE_CONNECT_TIMEOUT=1
  IPV6_PROBE_TIMEOUT=3
  IPV6_PROBE_TOTAL_TIMEOUT=10
  MAX_INSTANCES=256
  PORT_BASE=21080
  VALID_PROTOCOLS=(socks)
  CANDIDATES=()
  for i in {1..10}; do CANDIDATES+=("2001:4860::$i"); done
  start=$(date +%s%N)
  validate_egress_pool >"$TEST_TMP/output" 2>&1
  end=$(date +%s%N)
  elapsed=$(python3 -c "print(($end-$start)/1000000000)")
  [[ "${#VALIDATED[@]}" -eq 9 ]]
  [[ "${VALIDATED[0]}" == "2001:4860::1" ]]
  [[ "${VALIDATED[8]}" == "2001:4860::9" ]]
  python3 - "$elapsed" <<PY
import sys
elapsed=float(sys.argv[1])
assert elapsed < 2.0, f"IPv6 probes appear serial: {elapsed:.2f}s"
PY
'

grep -Fq 'IPv6 探测进度：10/10' "$tmp/output"
grep -Fq '跳过 2001:4860::10：公网出口地址不匹配' "$tmp/output"
grep -Fq 'IPv6 可用：2001:4860::9' "$tmp/output"

echo "XrayH parallel IPv6 probe tests passed"
