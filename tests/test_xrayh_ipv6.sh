#!/usr/bin/env bash
set -euo pipefail
script="$1"
xray_bin_override="${2:-${XRAY_BIN:-}}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
command -v jq >/dev/null
source "$script"
fail() { echo "FAIL: $*" >&2; exit 1; }
if [[ -n "$xray_bin_override" ]]; then XRAY_BIN="$xray_bin_override"; fi
[[ "$(bash "$script" --version)" == "1.4.7" ]] || fail 'XrayH version mismatch'
grep -Fq '# Version: 1.4.7' "$script" || fail 'XrayH version comment mismatch'
grep -Fq 'tmp_config="$(mktemp --suffix=.json "$CONFIG_DIR/.batch-$((i+1)).XXXXXX")"' "$script" || fail 'staged Xray config must have a .json extension'
grep -Fq '"$XRAY_BIN" run -test -format json -config "$tmp_config"' "$script" || fail 'staged Xray config must be explicitly validated as JSON'
pass=0
# Exercise the real listener probe against a temporary loopback TCP server.
grep -Fq 'check_xray_listener() {' "$script" || fail 'listener health-check function missing'
INBOUND_IPV4=127.0.0.1
python3 - "$tmp/listener-port" <<'PY' &
import socket, sys
server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", 0))
server.listen(1)
with open(sys.argv[1], "w") as f:
    f.write(str(server.getsockname()[1]))
conn, _ = server.accept()
conn.close()
server.close()
PY
listener_pid=$!
for _ in $(seq 1 100); do [[ -s "$tmp/listener-port" ]] && break; sleep 0.02; done
[[ -s "$tmp/listener-port" ]] || fail 'temporary TCP listener did not start'
INBOUND_PORT="$(cat "$tmp/listener-port")"
check_xray_listener || fail 'listener probe rejected an available local TCP socket'
wait "$listener_pid" || fail 'temporary TCP listener failed'
# A closed local port must be reported as unhealthy; shorten retries for CI.
INBOUND_PORT=1 XRAY_LISTENER_ATTEMPTS=1 XRAY_LISTENER_TIMEOUT=0.2
if check_xray_listener >/dev/null 2>&1; then fail 'listener probe accepted a closed TCP port'; fi
unset XRAY_LISTENER_ATTEMPTS XRAY_LISTENER_TIMEOUT
pass=$((pass+2))

# Port validation must stay within the unprivileged systemd service range.
valid_port 1024 || fail 'unprivileged lower port boundary rejected'
valid_port 65535 || fail 'maximum TCP port rejected'
if valid_port 1023; then fail 'privileged port accepted by nobody service'; fi
if valid_port 65536; then fail 'port above TCP range accepted'; fi
if valid_port 999999999999999999999; then fail 'oversized port accepted'; fi
XRAY_BIN=/usr/local/bin/xray
validate_xray_path || fail 'valid absolute Xray path rejected'
XRAY_BIN='relative/xray'
if validate_xray_path >/dev/null 2>&1; then fail 'relative Xray path accepted'; fi
XRAY_BIN='/tmp/xray binary'
if validate_xray_path >/dev/null 2>&1; then fail 'whitespace Xray path accepted'; fi
# XRAY_BIN is an internal resolved path, not a user-facing override.
XRAY_BIN="$xray_bin_override"
grep -Fq 'install_xray_core() {' "$script" || fail 'automatic Xray installer missing'
grep -Fq 'sha256sum --check --status' "$script" || fail 'Xray archive checksum verification missing'
grep -Fq 'verify_xray_archive_checksum() {' "$script" || fail 'checksum verifier helper missing'
printf 'xrayh-checksum-regression\n' > "$tmp/xray-test-archive.zip"
XRAY_RELEASE_SHA256="$(sha256sum "$tmp/xray-test-archive.zip" | awk '{print $1}')"
verify_xray_archive_checksum "$tmp/xray-test-archive.zip" || fail 'valid SHA256 manifest rejected'
XRAY_RELEASE_SHA256="$(printf '%064d' 0)"
if verify_xray_archive_checksum "$tmp/xray-test-archive.zip" >/dev/null 2>&1; then fail 'invalid SHA256 manifest accepted'; fi
unset XRAY_RELEASE_SHA256
grep -Fq 'Xray-linux-arm64-v8a.zip' "$script" || fail 'ARM64 release asset mapping missing'
grep -Fq 'Xray-linux-64.zip' "$script" || fail 'AMD64 release asset mapping missing'
grep -Fq 'ln "$work_dir/xray.install" "$XRAY_INSTALL_PATH"' "$script" || fail 'Xray install must not overwrite an existing binary'
grep -Fq 'XRAY_BIN=""' "$script" || fail 'user XRAY_BIN override must not be imported'
preflight_dependencies || fail 'required host dependencies unavailable in CI'
pass=$((pass+9))

# VMess skips the curl-based proxy egress probe, so curl is not a VMess dependency.
# Simulate curl being absent while keeping the other host commands available.
command() {
  if [[ "${1:-}" == -v && "${2:-}" == curl ]]; then return 1; fi
  builtin command "$@"
}
INBOUND_PROTOCOL=vmess
preflight_dependencies || fail 'VMess preflight must not require curl'
INBOUND_PROTOCOL=socks
if preflight_dependencies >/dev/null 2>&1; then fail 'SOCKS preflight accepted missing curl'; fi
unset -f command
# jq is only needed by the legacy single-instance config helper, not batch deployment.
command() {
  if [[ "${1:-}" == -v && "${2:-}" == jq ]]; then return 1; fi
  builtin command "$@"
}
preflight_dependencies || fail 'batch deployment must not require jq'
unset -f command
# Defaults are stable within one invocation and environment overrides are preserved.
(
  unset INBOUND_USER INBOUND_PASS
  initialize_inbound_credentials || exit 1
  [[ "$INBOUND_USER" == socksadmin && "$INBOUND_PASS" =~ ^[A-Za-z0-9_-]{32}$ ]] || exit 1
)
(
  INBOUND_USER=custom-user INBOUND_PASS=custom-secret
  initialize_inbound_credentials || exit 1
  [[ "$INBOUND_USER" == custom-user && "$INBOUND_PASS" == custom-secret ]] || exit 1
)
pass=$((pass+5))

INBOUND_PROTOCOL=socks
INBOUND_IPV4=8.8.8.8
INBOUND_PORT=21080
INBOUND_USER=test-user
INBOUND_PASS='p@ss:/?#'
INBOUND_UUID=11111111-1111-4111-8111-111111111111
EGRESS_IPV6=2001:4860:4860::8888

grep -Fq 'if ! "$XRAY_BIN" run -test -format json -config "$tmp_config"; then' "$script" || fail 'every staged batch config must be validated before installation'
grep -Fq 'staged_configs+=("$tmp_config|$config_file")' "$script" || fail 'all batch configs must be staged before activation'
grep -Fq 'mv -f "$src" "$dst"' "$script" || fail 'staged batch config installation must use atomic rename'
grep -Fq 'sendThrough:$ipv6' "$script" || fail 'egress must bind selected IPv6 source'
grep -Fq 'sockopt:{domainStrategy:$strategy}' "$script" || fail 'egress must use the outbound targetStrategy'
grep -Fq 'preflight_dependencies || return 1' "$script" || fail 'deployment must run dependency preflight'
grep -Fq '当前 Xray Core 已将 VMess 标记为弃用' "$script" || fail 'VMess selection must warn about upstream deprecation'
grep -Fq '本脚本未配置 TLS/传输加密' "$script" || fail 'VMess warning must disclose missing transport encryption'
grep -Fq 'validate_xray_path || return 1' "$script" || fail 'deployment must validate Xray binary path'
! grep -Fq -- '--proxy-user' "$script" || fail 'proxy credentials must not be passed on curl command line'
! grep -Fq 'routing:{domainStrategy:' "$script" || fail 'routing domainStrategy must not contain outbound DNS policy'
! grep -Fq 'upstream-proxy' "$script" || fail 'upstream proxy chain must be removed'
! grep -Fq 'sendThrough:"0.0.0.0"' "$script" || fail 'IPv4 egress binding must not return'
pass=$((pass+5))

# The plaintext-ingress warning remains visible, but deployment must not
# block on an interactive YES acknowledgement or an acknowledgement env flag.
grep -Fq '当前 SOCKS/HTTP/VMess 入站未配置 TLS' "$script" || fail 'plaintext ingress warning missing'
grep -Fq '来源 IP' "$script" || fail 'firewall source allowlist guidance missing'
! grep -Fq 'INBOUND_SECURITY_ACK' "$script" || fail 'obsolete security acknowledgement gate remains'
! grep -Fq '输入 YES 继续' "$script" || fail 'interactive YES confirmation must be removed'
! grep -Fq '公网入站未启用 TLS；请确认防火墙来源白名单并设置' "$script" || fail 'deployment still blocks on security acknowledgement'
pass=$((pass+5))

# Deployment safety invariants: validate before replacement, preserve prior files,
# run as an unprivileged account, and keep the writable surface limited to logs.
grep -Fq 'local -a staged_configs=() staged_units=()' "$script" || fail 'batch deployment must stage every config and unit'
grep -Fq 'systemctl is-active --quiet "$unit_name"' "$script" || fail 'each batch service must be checked independently'
grep -Fq 'systemctl is-active --quiet xrayH-ipv6.service' "$script" || fail 'legacy singleton must be detected before batch activation'
grep -Fq 'User=nobody' "$script" || fail 'service must not run as root'
grep -Fq 'NoNewPrivileges=true' "$script" || fail 'service must disable privilege escalation'
grep -Fq 'ProtectSystem=full' "$script" || fail 'service filesystem protection missing'
grep -Fq 'ProtectHome=true' "$script" || fail 'service home protection missing'
grep -Fq 'ReadWritePaths=$LOG_DIR' "$script" || fail 'service writable paths must be restricted to logs'
! grep -Eq 'rm[[:space:]]+-rf[[:space:]]+/(var/lib/docker|var/lib/containers|etc|usr|var/log)' "$script" || fail 'dangerous broad cleanup detected'
pass=$((pass+9))

# Every batch systemd activation and stale-service cleanup step must be checked.
grep -Fq 'systemctl daemon-reload || { abort_batch_deployment "systemd daemon-reload 失败"' "$script" || fail 'daemon-reload failure must be surfaced'
grep -Fq 'systemctl enable "$unit_name" || { die "启用服务失败：$unit_name"' "$script" || fail 'each batch enable failure must be surfaced by the ordered activation helper'
grep -Fq 'systemctl restart "$unit_name" || { die "启动服务失败：$unit_name"' "$script" || fail 'each batch restart failure must be surfaced by the ordered activation helper'
grep -Fq 'start_batch_services "$batches" || { abort_batch_deployment "批次服务按顺序启动失败"' "$script" || fail 'ordered activation failures must invoke transactional rollback'
grep -Fq 'check_batch_egress ||' "$script" || fail 'deployment must verify every batch egress'
pass=$((pass+6))

# Exercise the proxy egress verifier with a deterministic curl stub (no external network).
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
config=''
while (($#)); do
  if [[ "$1" == --config ]]; then config="$2"; shift 2; else shift; fi
done
[[ -f "$config" ]] || exit 2
grep -Fq 'proxy-user = "test-user:test-pass"' "$config" || exit 3
[[ "${MOCK_CURL_FAIL:-0}" != 1 ]] || exit 22
printf '%s\n' "${MOCK_EGRESS_IP:-2001:4860:4860::8888}"
CURL
chmod +x "$tmp/bin/curl"
PATH="$tmp/bin:$PATH"
INBOUND_PROTOCOL=socks
INBOUND_LISTEN_IPV4=127.0.0.1
INBOUND_PORT=21080
INBOUND_USER=test-user
INBOUND_PASS=test-pass
EGRESS_IPV6=2001:4860:4860::8888
mkdir -p "$tmp/curl-tmp"
TMPDIR="$tmp/curl-tmp" check_xray_egress || fail 'valid IPv6 proxy egress was rejected'
if MOCK_EGRESS_IP=192.0.2.1 check_xray_egress >/dev/null 2>&1; then fail 'IPv4 proxy egress was accepted'; fi
if MOCK_CURL_FAIL=1 TMPDIR="$tmp/curl-tmp" check_xray_egress >/dev/null 2>&1; then fail 'curl transport failure was accepted'; fi
[[ -z "$(find "$tmp/curl-tmp" -mindepth 1 -maxdepth 1 -print -quit)" ]] || fail 'curl credentials temp file was not cleaned after failure'
INBOUND_PASS='p@ss:/?#'
INBOUND_LISTEN_IPV4=8.8.8.8
pass=$((pass+2))

# Verify the optional IPv6-preferred strategy remains distinct from strict IPv6-only mode.
EGRESS_STRATEGY=UseIPv6
INBOUND_PROTOCOL=socks
generate_config > "$tmp/use-ipv6.json" || fail 'UseIPv6 config generation'
jq -e '.outbounds[0].streamSettings.sockopt.domainStrategy=="UseIPv6"' "$tmp/use-ipv6.json" >/dev/null || fail 'UseIPv6 strategy was not emitted'
EGRESS_STRATEGY=ForceIPv6
if EGRESS_STRATEGY=Invalid generate_config >/dev/null 2>&1; then fail 'unsupported IPv6 strategy accepted'; fi
pass=$((pass+2))

if env -u INBOUND_PROTOCOL -u INBOUND_IPV4 -u INBOUND_PORT -u INBOUND_USER -u INBOUND_PASS -u INBOUND_UUID -u EGRESS_IPV6 bash "$script" --generate-test > "$tmp/generate-test.err" 2>&1; then fail '--generate-test accepted missing environment inputs'; fi
grep -Fq -- '--generate-test 缺少环境变量' "$tmp/generate-test.err" || fail '--generate-test did not explain missing inputs'
pass=$((pass+1))

# NAT mode must bind the private/local interface while retaining the public endpoint as metadata.
IPV4_MODE=nat
INBOUND_IPV4=8.8.8.8
INBOUND_LISTEN_IPV4=10.0.0.2
INBOUND_PROTOCOL=socks
generate_config > "$tmp/nat.json" || fail 'NAT-mode config generation'
jq -e '.inbounds[0].listen=="10.0.0.2" and .inbounds[0].port==21080' "$tmp/nat.json" >/dev/null || fail 'NAT mode did not bind the local interface address'
IPV4_MODE=local
INBOUND_LISTEN_IPV4=8.8.8.8
pass=$((pass+2))

for proto in socks http vmess; do
 INBOUND_PROTOCOL="$proto"
 generate_config > "$tmp/$proto.json" || fail "$proto generation"
 jq -e --arg proto "$proto" '
   (.inbounds|length==1) and
   (.inbounds[0].listen=="8.8.8.8") and
   (.inbounds[0].protocol==$proto) and
   (.inbounds[0].port==21080) and
   (.outbounds|length==1) and
   (.outbounds[0].protocol=="freedom") and
   (.outbounds[0].tag=="direct-ipv6") and
   (.outbounds[0].sendThrough=="2001:4860:4860::8888") and
   ((.outbounds[0].streamSettings.sockopt.domainStrategy=="ForceIPv6")) and
   (.routing.rules[0].outboundTag=="direct-ipv6") and
   (.routing.rules[0].inboundTag==["ipv4-in"])
 ' "$tmp/$proto.json" >/dev/null || fail "$proto architecture invariant"
 if [[ -n "${XRAY_BIN:-}" && -x "$XRAY_BIN" ]]; then
   # Redirect log paths to the temporary test directory; CI should not need /var/log privileges or files.
   jq --arg access "$tmp/access.log" --arg error "$tmp/error.log" '.log.access=$access | .log.error=$error' "$tmp/$proto.json" > "$tmp/$proto.validate.json" || fail "$proto validation config preparation"
   touch "$tmp/access.log" "$tmp/error.log"
   xray_test_output="$("$XRAY_BIN" run -test -config "$tmp/$proto.validate.json" 2>&1)" || { printf '%s\\n' "$xray_test_output" >&2; fail "$proto rejected by real Xray Core"; }
   if grep -Eq 'outbound.targetStrategy|freedom.domainStrategy' <<<"$xray_test_output"; then
     printf '%s\\n' "$xray_test_output" >&2
     fail "$proto config uses a deprecated IPv6 strategy placement"
   fi
 fi
 pass=$((pass+1))
done
if [[ -n "${XRAY_BIN:-}" && -x "$XRAY_BIN" ]]; then
 echo "PASS: official Xray Core accepted SOCKS, HTTP, and VMess configs"
else
 echo "SKIP: XRAY_BIN unavailable; real-core config validation not run"
fi
jq -e '.inbounds[0].settings.accounts[0]=={user:"test-user",pass:"p@ss:/?#"} and .inbounds[0].settings.udp==true' "$tmp/socks.json" >/dev/null || fail 'SOCKS auth/default UDP settings'
INBOUND_PROTOCOL=socks
SOCKS_UDP_ENABLED=false generate_config > "$tmp/socks-no-udp.json" || fail 'SOCKS UDP opt-out config generation'
jq -e '.inbounds[0].settings.udp==false' "$tmp/socks-no-udp.json" >/dev/null || fail 'SOCKS UDP opt-out setting'
SOCKS_UDP_ENABLED=invalid
if generate_config >/dev/null 2>&1; then fail 'invalid SOCKS UDP setting accepted'; fi
unset SOCKS_UDP_ENABLED
INBOUND_PROTOCOL=http
generate_config > "$tmp/http-auth.json"
jq -e '.inbounds[0].settings.accounts[0]=={user:"test-user",pass:"p@ss:/?#"}' "$tmp/http-auth.json" >/dev/null || fail 'HTTP auth settings'
INBOUND_PROTOCOL=vmess
generate_config > "$tmp/vmess-auth.json"
jq -e '.inbounds[0].settings.clients[0].id=="11111111-1111-4111-8111-111111111111" and .inbounds[0].streamSettings.network=="tcp"' "$tmp/vmess-auth.json" >/dev/null || fail 'VMess settings'
pass=$((pass+3))

INBOUND_PROTOCOL=socks; INBOUND_USER=""; INBOUND_PASS=secret
if generate_config >/dev/null 2>&1; then fail 'empty SOCKS username accepted'; fi
INBOUND_USER=test-user; INBOUND_PASS=""
if generate_config >/dev/null 2>&1; then fail 'empty SOCKS password accepted'; fi
INBOUND_PROTOCOL=http; INBOUND_USER=""; INBOUND_PASS=""
if generate_config >/dev/null 2>&1; then fail 'unauthenticated HTTP accepted'; fi
INBOUND_PROTOCOL=socks; INBOUND_USER='bad:user'; INBOUND_PASS=secret
if generate_config >/dev/null 2>&1; then fail 'SOCKS username containing colon accepted'; fi
INBOUND_USER="$(python3 -c 'print("bad" + chr(10) + "user", end="")')"; INBOUND_PASS=secret
if generate_config >/dev/null 2>&1; then fail 'SOCKS username containing newline accepted'; fi
INBOUND_USER=test-user; INBOUND_PASS="$(python3 -c 'print("bad" + chr(13) + "pass", end="")')"
if generate_config >/dev/null 2>&1; then fail 'SOCKS password containing carriage return accepted'; fi
INBOUND_USER=test-user; INBOUND_PASS='colon:password'
generate_config > "$tmp/socks-colon-password.json" || fail 'SOCKS password containing colon should remain valid'
jq -e '.inbounds[0].settings.accounts[0].pass=="colon:password"' "$tmp/socks-colon-password.json" >/dev/null || fail 'SOCKS colon password was changed'
INBOUND_PROTOCOL=vmess; INBOUND_UUID=bad-uuid
if generate_config >/dev/null 2>&1; then fail 'invalid VMess UUID accepted'; fi
INBOUND_UUID=11111111-1111-4111-8111-111111111111; INBOUND_PORT=0
if generate_config >/dev/null 2>&1; then fail 'invalid port accepted'; fi
INBOUND_PORT=21080; EGRESS_IPV6=fe80::1
if generate_config >/dev/null 2>&1; then fail 'link-local IPv6 egress accepted'; fi
EGRESS_IPV6=2001:4860:4860::8888; INBOUND_IPV4=2001:4860:4860::8888
if generate_config >/dev/null 2>&1; then fail 'IPv6 inbound accepted'; fi
INBOUND_IPV4=proxy.example.com
if generate_config >/dev/null 2>&1; then fail 'domain inbound accepted'; fi
pass=$((pass+8))
echo "PASS: $pass XrayH IPv4-in/IPv6-direct-out configuration tests"
