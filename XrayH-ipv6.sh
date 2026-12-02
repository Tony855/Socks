#!/usr/bin/env bash
# XrayH: public IPv4 inbound, direct IPv6 egress. Independent of legacy scripts.
# Version: 1.1.0
set -Eeuo pipefail
SCRIPT_VERSION="1.1.0"
CONFIG_DIR="/etc/xrayH-ipv6"
CONFIG_FILE="$CONFIG_DIR/config.json"
SERVICE_FILE="/etc/systemd/system/xrayH-ipv6.service"
LOG_DIR="/var/log/xrayH-ipv6"
XRAY_BIN="$(printenv XRAY_BIN 2>/dev/null || true)"

log() { printf '[XrayH-ipv6] %s\n' "$*"; }
die() { log "错误：$*" >&2; return 1; }
valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] || return 1
  (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}
valid_uuid() { [[ "$1" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]; }
valid_global_ipv4() {
  python3 - "$1" <<'PY'
import ipaddress,sys
try:
 ip=ipaddress.IPv4Address(sys.argv[1])
 assert ip.is_global and not ip.is_multicast and not ip.is_loopback and not ip.is_link_local and not ip.is_unspecified
except Exception:
 print("IPv4 必须是有效的公网全局地址",file=sys.stderr); sys.exit(1)
PY
}
valid_global_ipv6() {
  python3 - "$1" <<'PY'
import ipaddress,sys
try:
 ip=ipaddress.IPv6Address(sys.argv[1])
 assert ip.is_global and not ip.is_multicast and not ip.is_loopback and not ip.is_link_local and not ip.is_unspecified
except Exception:
 print("IPv6 必须是有效的公网全局地址",file=sys.stderr); sys.exit(1)
PY
}
local_ipv4() {
 command -v ip >/dev/null 2>&1 || return 1
 ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | while read -r x; do
   python3 - "$x" <<'PY' >/dev/null 2>&1 && { echo "$x"; break; }
import ipaddress,sys
ip=ipaddress.ip_address(sys.argv[1]); assert ip.is_global
PY
 done
}
local_ipv6() {
 command -v ip >/dev/null 2>&1 || return 1
 ip -o -6 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | while read -r x; do
   python3 - "$x" <<'PY' >/dev/null 2>&1 && { echo "$x"; break; }
import ipaddress,sys
ip=ipaddress.ip_address(sys.argv[1]); assert ip.is_global
PY
 done
}
is_local_ipv4() {
 valid_global_ipv4 "$1" || return 1
 ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -Fxq -- "$1"
}
is_local_ipv6() {
 valid_global_ipv6 "$1" || return 1
 ip -o -6 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -Fxq -- "$1"
}
preflight_dependencies() {
 local dependency
 for dependency in jq ip python3 systemctl id install mktemp cp mv chown chmod touch date; do
   command -v "$dependency" >/dev/null 2>&1 || { die "缺少必要依赖：$dependency"; return 1; }
 done
 id -u nobody >/dev/null 2>&1 || { die "系统缺少 nobody 用户，拒绝创建低权限服务"; return 1; }
}
validate_xray_path() {
 [[ "$XRAY_BIN" == /* ]] || { die "Xray 二进制路径必须是绝对路径"; return 1; }
 [[ "$XRAY_BIN" != *[
 for candidate in /usr/local/bin/xrayL /usr/local/bin/xray "$(command -v xray 2>/dev/null || true)"; do
   if [[ -n "$candidate" && -x "$candidate" ]]; then XRAY_BIN="$candidate"; return 0; fi
 done
 die "未找到 Xray 二进制；请先安装 Xray，或设置 XRAY_BIN"
}

check_xray_listener() {
  # Check the configured TCP socket; this does not prove auth or IPv6 egress.
  python3 - "$INBOUND_IPV4" "$INBOUND_PORT" "${XRAY_LISTENER_ATTEMPTS:-3}" "${XRAY_LISTENER_TIMEOUT:-1.5}" <<'PY'
import socket, sys, time
host, port = sys.argv[1], int(sys.argv[2])
attempts, timeout = int(sys.argv[3]), float(sys.argv[4])
last_error = None
for attempt in range(max(1, attempts)):
    try:
        with socket.create_connection((host, port), timeout=timeout):
            sys.exit(0)
    except OSError as exc:
        last_error = exc
        if attempt + 1 < attempts:
            time.sleep(1)
print(f"本地监听检查失败：{host}:{port} ({last_error})", file=sys.stderr)
sys.exit(1)
PY
}

generate_config() {
 local proto="$INBOUND_PROTOCOL" listen="$INBOUND_IPV4" port="$INBOUND_PORT" strategy="${EGRESS_STRATEGY:-ForceIPv6}"
 case "$proto" in socks|http|vmess) ;; *) die "本地入站只支持 socks/http/vmess"; return 1 ;; esac
 valid_global_ipv4 "$listen" || { die "入站必须使用公网 IPv4 地址"; return 1; }
 valid_port "$port" || { die "入站端口无效"; return 1; }
 port=$((10#$port))
 if [[ "$proto" != vmess && ( -z "$INBOUND_USER" || -z "$INBOUND_PASS" ) ]]; then
   die "公网 SOCKS/HTTP 入站必须设置非空用户名和密码"; return 1
 fi
 if [[ "$proto" == vmess ]] && ! valid_uuid "$INBOUND_UUID"; then die "本地 VMess UUID 无效"; return 1; fi
 valid_global_ipv6 "$EGRESS_IPV6" || { die "IPv6 出站地址无效"; return 1; }
 case "$strategy" in UseIPv6|ForceIPv6) ;; *) die "IPv6 出站策略只支持 UseIPv6 或 ForceIPv6"; return 1 ;; esac
 jq -n --arg proto "$proto" --arg listen "$listen" --arg user "$INBOUND_USER" --arg pass "$INBOUND_PASS" --arg uuid "$INBOUND_UUID" --arg ipv6 "$EGRESS_IPV6" --arg strategy "$strategy" --argjson port "$port" '
   {log:{loglevel:"warning",access:"/var/log/xrayH-ipv6/access.log",error:"/var/log/xrayH-ipv6/error.log"},
    inbounds:[{listen:$listen,port:$port,protocol:$proto,tag:"ipv4-in",
      settings:(if $proto=="socks" then {auth:"password",accounts:[{user:$user,pass:$pass}],udp:false}
        elif $proto=="http" then {accounts:[{user:$user,pass:$pass}]}
        else {clients:[{id:$uuid,alterId:0}]} end)}
      + (if $proto=="vmess" then {streamSettings:{network:"tcp"}} else {} end)],
    outbounds:[{protocol:"freedom",tag:"direct-ipv6",sendThrough:$ipv6,targetStrategy:$strategy}],
    routing:{rules:[{type:"field",inboundTag:["ipv4-in"],outboundTag:"direct-ipv6"}]}}'
}

write_config_and_restart() {
 [[ "$EUID" -eq 0 ]] || { die "请使用 root 运行"; return 1; }
 preflight_dependencies || return 1
 resolve_xray_bin || return 1
 validate_xray_path || return 1
 is_local_ipv4 "$INBOUND_IPV4" || { die "入站 IPv4 必须是已配置在本机网卡上的公网 IPv4"; return 1; }
 is_local_ipv6 "$EGRESS_IPV6" || { die "IPv6 出站地址必须是已配置在本机网卡上的公网 IPv6"; return 1; }
 local group temp backup="" service_temp="" service_backup="" had_service=0
 group="$(id -gn nobody)"
 install -d -o root -g "$group" -m 0750 "$CONFIG_DIR"
 install -d -o nobody -g "$group" -m 0750 "$LOG_DIR"
 touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
 chown nobody:"$group" "$LOG_DIR/access.log" "$LOG_DIR/error.log"; chmod 0640 "$LOG_DIR/access.log" "$LOG_DIR/error.log"
 temp="$(mktemp "$CONFIG_DIR/.config.XXXXXX.json")"
 if ! generate_config > "$temp"; then rm -f "$temp"; return 1; fi
 if ! chown root:"$group" "$temp" || ! chmod 0640 "$temp"; then
   rm -f "$temp"
   die "设置临时配置文件权限失败；现有配置未改动"
   return 1
 fi
 if ! "$XRAY_BIN" run -test -config "$temp"; then rm -f "$temp"; die "Xray 配置校验失败；现有配置未改动"; return 1; fi
 if [[ -f "$CONFIG_FILE" ]]; then backup="$CONFIG_FILE.bak.$(date +%Y%m%d_%H%M%S).${BASHPID}"; cp -a "$CONFIG_FILE" "$backup" || { rm -f "$temp" "$backup"; die "备份旧配置失败"; return 1; }; fi
 if [[ -f "$SERVICE_FILE" ]]; then service_backup="$(mktemp "$CONFIG_DIR/.service.XXXXXX")"; cp -a "$SERVICE_FILE" "$service_backup" || { rm -f "$temp" "$service_backup" "$backup"; die "备份旧服务文件失败"; return 1; }; had_service=1; fi
 if ! service_temp="$(mktemp "${SERVICE_FILE}.XXXXXX")"; then
   rm -f "$temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   die "创建临时服务文件失败；现有配置未改动"
   return 1
 fi
 cat > "$service_temp" <<UNIT
[Unit]
Description=XrayH IPv4 inbound to direct IPv6 egress
Wants=network-online.target
After=network-online.target
[Service]
Type=simple
User=nobody
Group=$group
ExecStart=$XRAY_BIN run -config $CONFIG_FILE
Restart=on-failure
RestartSec=3
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=$LOG_DIR
[Install]
WantedBy=multi-user.target
UNIT
 if ! chmod 0644 "$service_temp" || ! chown root:root "$service_temp"; then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "设置临时服务文件权限或所有权失败；现有配置未改动"
   return 1
 fi
 mv -f "$temp" "$CONFIG_FILE"
 if ! mv -f "$service_temp" "$SERVICE_FILE"; then
   local restore_failed=0
   log "错误：替换服务文件失败，开始恢复配置文件"
   if [[ -n "$backup" ]]; then
     if ! cp -a "$backup" "$CONFIG_FILE"; then
       log "严重错误：服务文件替换失败后恢复旧配置失败；备份保留在 $backup"
       restore_failed=1
     fi
   elif ! rm -f "$CONFIG_FILE"; then
     log "严重错误：首次部署服务文件替换失败后清理候选配置失败"
     restore_failed=1
   fi
   rm -f "$service_temp"
   if (( restore_failed )); then
     log "严重错误：部署未完成且回滚不完整；请人工核对配置文件和备份"
     return 1
   fi
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   log "服务文件替换失败；旧配置已恢复"
   return 1
 fi
 # Roll back both files if any systemd operation fails; never leave a failed
 # candidate unit/config installed after daemon-reload, enable, or restart errors.
 rollback_deployment() {
   local reason="$1" rollback_failed=0
   log "部署失败（$reason），先停止候选服务，再恢复旧配置和服务文件"
   if ! systemctl stop xrayH-ipv6.service; then
     if systemctl is-active --quiet xrayH-ipv6.service; then
       log "错误：无法停止候选服务，回滚状态不可信"
       rollback_failed=1
     fi
   fi
   if [[ -n "$backup" ]]; then
     if ! cp -a "$backup" "$CONFIG_FILE"; then
       log "错误：恢复旧配置失败：$CONFIG_FILE"
       rollback_failed=1
     fi
   elif ! rm -f "$CONFIG_FILE"; then
     log "错误：清理首次部署候选配置失败：$CONFIG_FILE"
     rollback_failed=1
   fi
   if (( had_service )); then
     if ! cp -a "$service_backup" "$SERVICE_FILE"; then
       log "错误：恢复旧服务文件失败：$SERVICE_FILE"
       rollback_failed=1
     fi
   else
     if ! rm -f "$SERVICE_FILE"; then
       log "错误：清理首次部署候选服务文件失败：$SERVICE_FILE"
       rollback_failed=1
     fi
     if ! systemctl disable xrayH-ipv6.service >/dev/null 2>&1; then
       log "警告：禁用首次部署候选服务失败；请检查 systemctl status xrayH-ipv6.service"
       rollback_failed=1
     fi
   fi
   if ! systemctl daemon-reload; then
     log "警告：回滚后的 systemd daemon-reload 失败"
     rollback_failed=1
   fi
   if (( had_service )) && ! systemctl restart xrayH-ipv6.service; then
     log "警告：旧服务恢复启动失败，请检查 journalctl -u xrayH-ipv6.service"
     rollback_failed=1
   fi
   if (( rollback_failed )); then
     log "严重错误：回滚不完整；请人工核对配置文件、服务文件及 systemd 状态"
     [[ -n "$backup" ]] && log "旧配置备份保留在：$backup"
     [[ -n "$service_backup" ]] && log "旧服务文件备份保留在：$service_backup"
   else
     [[ -n "$service_backup" ]] && rm -f "$service_backup"
     log "回滚操作已完成；旧服务文件和配置已恢复"
   fi
   return 1
 }
 if ! systemctl daemon-reload; then
   rollback_deployment "systemctl daemon-reload"
   return 1
 fi
 if ! systemctl enable xrayH-ipv6.service; then
   rollback_deployment "systemctl enable"
   return 1
 fi
 if ! systemctl restart xrayH-ipv6.service || ! systemctl is-active --quiet xrayH-ipv6.service; then
   rollback_deployment "服务重启或运行状态检查"
   return 1
 fi
 if ! check_xray_listener; then
   rollback_deployment "systemd active 但本地 TCP 监听不可用"
   return 1
 fi
 [[ -n "$service_backup" ]] && rm -f "$service_backup"
 log "已配置：公网 IPv4 入站 $INBOUND_IPV4:$INBOUND_PORT；直连 IPv6 出站源地址 $EGRESS_IPV6"
}

prompt_and_run() {
 local a
 INBOUND_PROTOCOL=socks; INBOUND_PORT=21080; INBOUND_USER=""; INBOUND_PASS=""; INBOUND_UUID=""; EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"
 INBOUND_IPV4="$(local_ipv4 2>/dev/null || true)"
 EGRESS_IPV6="$(local_ipv6 2>/dev/null || true)"
 read -r -p "本机公网 IPv4 入站地址 [$INBOUND_IPV4]: " a; [[ -n "$a" ]] && INBOUND_IPV4="$a"
 read -r -p "本机公网 IPv6 出站源地址 [$EGRESS_IPV6]: " a; [[ -n "$a" ]] && EGRESS_IPV6="$a"
 read -r -p "IPv6 策略 UseIPv6/ForceIPv6 (默认 ForceIPv6): " a; [[ -n "$a" ]] && EGRESS_STRATEGY="$a"
 read -r -p "入站协议 socks/http/vmess (默认 socks): " a; [[ -n "$a" ]] && INBOUND_PROTOCOL="$a"
 read -r -p "入站端口 (默认 21080): " a; [[ -n "$a" ]] && INBOUND_PORT="$a"
 if [[ "$INBOUND_PROTOCOL" == socks || "$INBOUND_PROTOCOL" == http ]]; then
   read -r -p "客户端用户名（必填）: " INBOUND_USER
   read -r -s -p "客户端密码（必填）: " INBOUND_PASS; printf '\n'
 elif [[ "$INBOUND_PROTOCOL" == vmess ]]; then
   read -r -p "客户端 VMess UUID（留空随机生成）: " INBOUND_UUID
   [[ -n "$INBOUND_UUID" ]] || INBOUND_UUID="$(cat /proc/sys/kernel/random/uuid)"
 fi
 write_config_and_restart
}
main() {
 if (( $# == 0 )); then prompt_and_run; return; fi
 case "$1" in
   --version|-v) echo "$SCRIPT_VERSION" ;;
   --generate-test)
     local required
     for required in INBOUND_PROTOCOL INBOUND_IPV4 INBOUND_PORT INBOUND_USER INBOUND_PASS INBOUND_UUID EGRESS_IPV6; do
       [[ -v "$required" ]] || { die "--generate-test 缺少环境变量：$required"; return 1; }
     done
     generate_config ;;
   --help|-h) echo "用法：$0 [--version|--generate-test|--help]；公网 IPv4 入站，Xray 直接经本机 IPv6 出站" ;;
   *) die "未知参数：$1"; return 1 ;;
 esac
}
if [[ "$0" == "$BASH_SOURCE" ]]; then main "$@"; fi
\\t\\r\\n ']* ]] || { die "Xray 二进制路径不能包含空白或换行字符"; return 1; }
 [[ "$XRAY_BIN" =~ ^/[A-Za-z0-9_./+-]+$ ]] || { die "Xray 二进制路径包含不允许的字符"; return 1; }
}
resolve_xray_bin() {
 if [[ -n "$XRAY_BIN" && -x "$XRAY_BIN" ]]; then return 0; fi
 for candidate in /usr/local/bin/xrayL /usr/local/bin/xray "$(command -v xray 2>/dev/null || true)"; do
   if [[ -n "$candidate" && -x "$candidate" ]]; then XRAY_BIN="$candidate"; return 0; fi
 done
 die "未找到 Xray 二进制；请先安装 Xray，或设置 XRAY_BIN"
}

check_xray_listener() {
  # Check the configured TCP socket; this does not prove auth or IPv6 egress.
  python3 - "$INBOUND_IPV4" "$INBOUND_PORT" "${XRAY_LISTENER_ATTEMPTS:-3}" "${XRAY_LISTENER_TIMEOUT:-1.5}" <<'PY'
import socket, sys, time
host, port = sys.argv[1], int(sys.argv[2])
attempts, timeout = int(sys.argv[3]), float(sys.argv[4])
last_error = None
for attempt in range(max(1, attempts)):
    try:
        with socket.create_connection((host, port), timeout=timeout):
            sys.exit(0)
    except OSError as exc:
        last_error = exc
        if attempt + 1 < attempts:
            time.sleep(1)
print(f"本地监听检查失败：{host}:{port} ({last_error})", file=sys.stderr)
sys.exit(1)
PY
}

generate_config() {
 local proto="$INBOUND_PROTOCOL" listen="$INBOUND_IPV4" port="$INBOUND_PORT" strategy="${EGRESS_STRATEGY:-ForceIPv6}"
 case "$proto" in socks|http|vmess) ;; *) die "本地入站只支持 socks/http/vmess"; return 1 ;; esac
 valid_global_ipv4 "$listen" || { die "入站必须使用公网 IPv4 地址"; return 1; }
 valid_port "$port" || { die "入站端口无效"; return 1; }
 port=$((10#$port))
 if [[ "$proto" != vmess && ( -z "$INBOUND_USER" || -z "$INBOUND_PASS" ) ]]; then
   die "公网 SOCKS/HTTP 入站必须设置非空用户名和密码"; return 1
 fi
 if [[ "$proto" == vmess ]] && ! valid_uuid "$INBOUND_UUID"; then die "本地 VMess UUID 无效"; return 1; fi
 valid_global_ipv6 "$EGRESS_IPV6" || { die "IPv6 出站地址无效"; return 1; }
 case "$strategy" in UseIPv6|ForceIPv6) ;; *) die "IPv6 出站策略只支持 UseIPv6 或 ForceIPv6"; return 1 ;; esac
 jq -n --arg proto "$proto" --arg listen "$listen" --arg user "$INBOUND_USER" --arg pass "$INBOUND_PASS" --arg uuid "$INBOUND_UUID" --arg ipv6 "$EGRESS_IPV6" --arg strategy "$strategy" --argjson port "$port" '
   {log:{loglevel:"warning",access:"/var/log/xrayH-ipv6/access.log",error:"/var/log/xrayH-ipv6/error.log"},
    inbounds:[{listen:$listen,port:$port,protocol:$proto,tag:"ipv4-in",
      settings:(if $proto=="socks" then {auth:"password",accounts:[{user:$user,pass:$pass}],udp:false}
        elif $proto=="http" then {accounts:[{user:$user,pass:$pass}]}
        else {clients:[{id:$uuid,alterId:0}]} end)}
      + (if $proto=="vmess" then {streamSettings:{network:"tcp"}} else {} end)],
    outbounds:[{protocol:"freedom",tag:"direct-ipv6",sendThrough:$ipv6,targetStrategy:$strategy}],
    routing:{rules:[{type:"field",inboundTag:["ipv4-in"],outboundTag:"direct-ipv6"}]}}'
}

write_config_and_restart() {
 [[ "$EUID" -eq 0 ]] || { die "请使用 root 运行"; return 1; }
 command -v jq >/dev/null 2>&1 || { die "缺少 jq"; return 1; }
 command -v ip >/dev/null 2>&1 || { die "缺少 iproute2"; return 1; }
 resolve_xray_bin || return 1
 is_local_ipv4 "$INBOUND_IPV4" || { die "入站 IPv4 必须是已配置在本机网卡上的公网 IPv4"; return 1; }
 is_local_ipv6 "$EGRESS_IPV6" || { die "IPv6 出站地址必须是已配置在本机网卡上的公网 IPv6"; return 1; }
 local group temp backup="" service_temp="" service_backup="" had_service=0
 group="$(id -gn nobody 2>/dev/null || id -gn)"
 install -d -o root -g "$group" -m 0750 "$CONFIG_DIR"
 install -d -o nobody -g "$group" -m 0750 "$LOG_DIR"
 touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
 chown nobody:"$group" "$LOG_DIR/access.log" "$LOG_DIR/error.log"; chmod 0640 "$LOG_DIR/access.log" "$LOG_DIR/error.log"
 temp="$(mktemp "$CONFIG_DIR/.config.XXXXXX.json")"
 if ! generate_config > "$temp"; then rm -f "$temp"; return 1; fi
 if ! chown root:"$group" "$temp" || ! chmod 0640 "$temp"; then
   rm -f "$temp"
   die "设置临时配置文件权限失败；现有配置未改动"
   return 1
 fi
 if ! "$XRAY_BIN" run -test -config "$temp"; then rm -f "$temp"; die "Xray 配置校验失败；现有配置未改动"; return 1; fi
 if [[ -f "$CONFIG_FILE" ]]; then backup="$CONFIG_FILE.bak.$(date +%Y%m%d_%H%M%S).${BASHPID}"; cp -a "$CONFIG_FILE" "$backup" || { rm -f "$temp" "$backup"; die "备份旧配置失败"; return 1; }; fi
 if [[ -f "$SERVICE_FILE" ]]; then service_backup="$(mktemp "$CONFIG_DIR/.service.XXXXXX")"; cp -a "$SERVICE_FILE" "$service_backup" || { rm -f "$temp" "$service_backup" "$backup"; die "备份旧服务文件失败"; return 1; }; had_service=1; fi
 if ! service_temp="$(mktemp "${SERVICE_FILE}.XXXXXX")"; then
   rm -f "$temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   die "创建临时服务文件失败；现有配置未改动"
   return 1
 fi
 cat > "$service_temp" <<UNIT
[Unit]
Description=XrayH IPv4 inbound to direct IPv6 egress
Wants=network-online.target
After=network-online.target
[Service]
Type=simple
User=nobody
Group=$group
ExecStart=$XRAY_BIN run -config $CONFIG_FILE
Restart=on-failure
RestartSec=3
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=$LOG_DIR
[Install]
WantedBy=multi-user.target
UNIT
 if ! chmod 0644 "$service_temp" || ! chown root:root "$service_temp"; then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "设置临时服务文件权限或所有权失败；现有配置未改动"
   return 1
 fi
 mv -f "$temp" "$CONFIG_FILE"
 if ! mv -f "$service_temp" "$SERVICE_FILE"; then
   local restore_failed=0
   log "错误：替换服务文件失败，开始恢复配置文件"
   if [[ -n "$backup" ]]; then
     if ! cp -a "$backup" "$CONFIG_FILE"; then
       log "严重错误：服务文件替换失败后恢复旧配置失败；备份保留在 $backup"
       restore_failed=1
     fi
   elif ! rm -f "$CONFIG_FILE"; then
     log "严重错误：首次部署服务文件替换失败后清理候选配置失败"
     restore_failed=1
   fi
   rm -f "$service_temp"
   if (( restore_failed )); then
     log "严重错误：部署未完成且回滚不完整；请人工核对配置文件和备份"
     return 1
   fi
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   log "服务文件替换失败；旧配置已恢复"
   return 1
 fi
 # Roll back both files if any systemd operation fails; never leave a failed
 # candidate unit/config installed after daemon-reload, enable, or restart errors.
 rollback_deployment() {
   local reason="$1" rollback_failed=0
   log "部署失败（$reason），先停止候选服务，再恢复旧配置和服务文件"
   if ! systemctl stop xrayH-ipv6.service; then
     if systemctl is-active --quiet xrayH-ipv6.service; then
       log "错误：无法停止候选服务，回滚状态不可信"
       rollback_failed=1
     fi
   fi
   if [[ -n "$backup" ]]; then
     if ! cp -a "$backup" "$CONFIG_FILE"; then
       log "错误：恢复旧配置失败：$CONFIG_FILE"
       rollback_failed=1
     fi
   elif ! rm -f "$CONFIG_FILE"; then
     log "错误：清理首次部署候选配置失败：$CONFIG_FILE"
     rollback_failed=1
   fi
   if (( had_service )); then
     if ! cp -a "$service_backup" "$SERVICE_FILE"; then
       log "错误：恢复旧服务文件失败：$SERVICE_FILE"
       rollback_failed=1
     fi
   else
     if ! rm -f "$SERVICE_FILE"; then
       log "错误：清理首次部署候选服务文件失败：$SERVICE_FILE"
       rollback_failed=1
     fi
     if ! systemctl disable xrayH-ipv6.service >/dev/null 2>&1; then
       log "警告：禁用首次部署候选服务失败；请检查 systemctl status xrayH-ipv6.service"
       rollback_failed=1
     fi
   fi
   if ! systemctl daemon-reload; then
     log "警告：回滚后的 systemd daemon-reload 失败"
     rollback_failed=1
   fi
   if (( had_service )) && ! systemctl restart xrayH-ipv6.service; then
     log "警告：旧服务恢复启动失败，请检查 journalctl -u xrayH-ipv6.service"
     rollback_failed=1
   fi
   if (( rollback_failed )); then
     log "严重错误：回滚不完整；请人工核对配置文件、服务文件及 systemd 状态"
     [[ -n "$backup" ]] && log "旧配置备份保留在：$backup"
     [[ -n "$service_backup" ]] && log "旧服务文件备份保留在：$service_backup"
   else
     [[ -n "$service_backup" ]] && rm -f "$service_backup"
     log "回滚操作已完成；旧服务文件和配置已恢复"
   fi
   return 1
 }
 if ! systemctl daemon-reload; then
   rollback_deployment "systemctl daemon-reload"
   return 1
 fi
 if ! systemctl enable xrayH-ipv6.service; then
   rollback_deployment "systemctl enable"
   return 1
 fi
 if ! systemctl restart xrayH-ipv6.service || ! systemctl is-active --quiet xrayH-ipv6.service; then
   rollback_deployment "服务重启或运行状态检查"
   return 1
 fi
 if ! check_xray_listener; then
   rollback_deployment "systemd active 但本地 TCP 监听不可用"
   return 1
 fi
 [[ -n "$service_backup" ]] && rm -f "$service_backup"
 log "已配置：公网 IPv4 入站 $INBOUND_IPV4:$INBOUND_PORT；直连 IPv6 出站源地址 $EGRESS_IPV6"
}

prompt_and_run() {
 local a
 INBOUND_PROTOCOL=socks; INBOUND_PORT=21080; INBOUND_USER=""; INBOUND_PASS=""; INBOUND_UUID=""; EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"
 INBOUND_IPV4="$(local_ipv4 2>/dev/null || true)"
 EGRESS_IPV6="$(local_ipv6 2>/dev/null || true)"
 read -r -p "本机公网 IPv4 入站地址 [$INBOUND_IPV4]: " a; [[ -n "$a" ]] && INBOUND_IPV4="$a"
 read -r -p "本机公网 IPv6 出站源地址 [$EGRESS_IPV6]: " a; [[ -n "$a" ]] && EGRESS_IPV6="$a"
 read -r -p "IPv6 策略 UseIPv6/ForceIPv6 (默认 ForceIPv6): " a; [[ -n "$a" ]] && EGRESS_STRATEGY="$a"
 read -r -p "入站协议 socks/http/vmess (默认 socks): " a; [[ -n "$a" ]] && INBOUND_PROTOCOL="$a"
 read -r -p "入站端口 (默认 21080): " a; [[ -n "$a" ]] && INBOUND_PORT="$a"
 if [[ "$INBOUND_PROTOCOL" == socks || "$INBOUND_PROTOCOL" == http ]]; then
   read -r -p "客户端用户名（必填）: " INBOUND_USER
   read -r -s -p "客户端密码（必填）: " INBOUND_PASS; printf '\n'
 elif [[ "$INBOUND_PROTOCOL" == vmess ]]; then
   read -r -p "客户端 VMess UUID（留空随机生成）: " INBOUND_UUID
   [[ -n "$INBOUND_UUID" ]] || INBOUND_UUID="$(cat /proc/sys/kernel/random/uuid)"
 fi
 write_config_and_restart
}
main() {
 if (( $# == 0 )); then prompt_and_run; return; fi
 case "$1" in
   --version|-v) echo "$SCRIPT_VERSION" ;;
   --generate-test) generate_config ;;
   --help|-h) echo "用法：$0 [--version|--generate-test|--help]；公网 IPv4 入站，Xray 直接经本机 IPv6 出站" ;;
   *) die "未知参数：$1"; return 1 ;;
 esac
}
if [[ "$0" == "$BASH_SOURCE" ]]; then main "$@"; fi
