#!/usr/bin/env bash
# XrayH: public IPv4 inbound, direct IPv6 egress. Independent of legacy scripts.
# Version: 1.2.0
set -Eeuo pipefail
SCRIPT_VERSION="1.2.0"
CONFIG_DIR="/etc/xrayH-ipv6"
CONFIG_FILE="$CONFIG_DIR/config.json"
SERVICE_FILE="/etc/systemd/system/xrayH-ipv6.service"
LOG_DIR="/var/log/xrayH-ipv6"
XRAY_BIN="${XRAY_BIN:-}"

log() { printf '[XrayH-ipv6] %s\n' "$*"; }
die() { log "错误：$*" >&2; return 1; }
valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] || return 1
  (( 10#$1 >= 1024 && 10#$1 <= 65535 ))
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
valid_ipv4_bind() {
  python3 - "$1" <<'PY'
import ipaddress,sys
try:
 ip=ipaddress.IPv4Address(sys.argv[1])
 assert not (ip.is_multicast or ip.is_loopback or ip.is_link_local or ip.is_unspecified or ip.is_reserved)
except Exception:
 print("IPv4 监听地址必须是有效的单播地址",file=sys.stderr); sys.exit(1)
PY
}
local_ipv4_bind() {
 command -v ip >/dev/null 2>&1 || return 1
 ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | while read -r x; do
   python3 - "$x" <<'PY' >/dev/null 2>&1 && { echo "$x"; break; }
import ipaddress,sys
ip=ipaddress.ip_address(sys.argv[1]); assert not (ip.is_loopback or ip.is_link_local or ip.is_multicast or ip.is_unspecified)
PY
 done
}
is_local_bind_ipv4() {
 valid_ipv4_bind "$1" || return 1
 ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -Fxq -- "$1"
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
 for dependency in jq ip python3 systemctl id install mktemp cp mv chown chmod touch date awk cut grep cat rm; do
   command -v "$dependency" >/dev/null 2>&1 || { die "缺少必要依赖：$dependency"; return 1; }
 done
 if [[ "${INBOUND_PROTOCOL:-socks}" != vmess ]]; then
   command -v curl >/dev/null 2>&1 || { die "缺少 curl，无法执行 SOCKS/HTTP IPv6 代理出口验证"; return 1; }
 fi
 id -u nobody >/dev/null 2>&1 || { die "系统缺少 nobody 用户，拒绝创建低权限服务"; return 1; }
}
validate_xray_path() {
 [[ "$XRAY_BIN" == /* ]] || { die "Xray 二进制路径必须是绝对路径"; return 1; }
 case "$XRAY_BIN" in *[[:space:]]*) die "Xray 二进制路径不能包含空白或换行字符"; return 1 ;; esac
 [[ "$XRAY_BIN" =~ ^/[A-Za-z0-9_./+-]+$ ]] || { die "Xray 二进制路径包含不允许的字符"; return 1; }
}
resolve_xray_bin() {
 if [[ -n "$XRAY_BIN" ]]; then
   [[ -x "$XRAY_BIN" ]] || { die "指定的 Xray 二进制不存在或不可执行：$XRAY_BIN"; return 1; }
   return 0
 fi
 for candidate in /usr/local/bin/xrayL /usr/local/bin/xray "$(command -v xray 2>/dev/null || true)"; do
   if [[ -n "$candidate" && -x "$candidate" ]]; then XRAY_BIN="$candidate"; return 0; fi
 done
 die "未找到 Xray 二进制；请先安装 Xray，或设置 XRAY_BIN"
}

check_xray_listener() {
  # Check the configured TCP socket; this does not prove auth or IPv6 egress.
  python3 - "${INBOUND_LISTEN_IPV4:-$INBOUND_IPV4}" "$INBOUND_PORT" "${XRAY_LISTENER_ATTEMPTS:-3}" "${XRAY_LISTENER_TIMEOUT:-1.5}" <<'PY'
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

check_xray_egress() {
  local proxy_url actual curl_config
  case "$INBOUND_PROTOCOL" in
    socks)
      proxy_url="socks5h://${INBOUND_LISTEN_IPV4:-$INBOUND_IPV4}:$INBOUND_PORT"
      ;;
    http)
      proxy_url="http://${INBOUND_LISTEN_IPV4:-$INBOUND_IPV4}:$INBOUND_PORT"
      ;;
    vmess)
      log "提示：VMess 端到端出口验证需要 VMess 客户端；已完成服务与监听检查，跳过自动代理请求"
      return 0
      ;;
    *)
      die "无法对未知入站协议执行出口验证"
      return 1
      ;;
  esac
  command -v curl >/dev/null 2>&1 || { die "缺少 curl，无法执行 IPv6 代理出口验证"; return 1; }
  curl_config="$(mktemp "${TMPDIR:-/tmp}/xrayh-curl.XXXXXX")" || { die "无法创建临时 curl 凭据文件"; return 1; }
  chmod 0600 "$curl_config" || { rm -f "$curl_config"; die "无法保护临时 curl 凭据文件"; return 1; }
  if ! python3 - "$curl_config" "$INBOUND_USER" "$INBOUND_PASS" <<'PY'
import sys
path,user,password=sys.argv[1:]
if any(c in user+password for c in "\r\n"):
 print("代理凭据不能包含换行符",file=sys.stderr); sys.exit(1)
def quote(value):
 return '"' + value.replace('\\', '\\\\').replace('"', '\\"') + '"'
with open(path,"w",encoding="utf-8") as f:
 f.write("proxy-user = " + quote(user+":"+password) + "\n")
PY
  then
    rm -f "$curl_config"
    die "无法安全生成临时 curl 凭据配置"
    return 1
  fi
  if ! actual="$(curl --silent --show-error --fail --max-time "${XRAY_EGRESS_TIMEOUT:-15}" \
    --config "$curl_config" --proxy "$proxy_url" \
    https://api64.ipify.org 2>/dev/null)"; then
    rm -f "$curl_config"
    die "通过代理访问 IPv6 出口检测服务失败"
    return 1
  fi
  rm -f "$curl_config"
  if ! python3 - "$actual" "$EGRESS_IPV6" <<'PY'
import ipaddress,sys
try:
 actual=ipaddress.ip_address(sys.argv[1].strip())
 expected=ipaddress.ip_address(sys.argv[2].strip())
 assert actual.version == 6, "proxy egress is not IPv6"
 assert actual == expected, f"observed {actual}, expected {expected}"
except Exception as exc:
 print(f"IPv6 代理出口验证失败：{exc}",file=sys.stderr)
 sys.exit(1)
PY
  then
    return 1
  fi
  log "IPv6 代理出口验证通过：$actual"
}
generate_config() {
 local proto="$INBOUND_PROTOCOL" listen="${INBOUND_LISTEN_IPV4:-$INBOUND_IPV4}" port="$INBOUND_PORT" strategy="${EGRESS_STRATEGY:-ForceIPv6}" mode="${IPV4_MODE:-local}" udp="${SOCKS_UDP_ENABLED:-true}"
 case "$proto" in socks|http|vmess) ;; *) die "本地入站只支持 socks/http/vmess"; return 1 ;; esac
 valid_global_ipv4 "$INBOUND_IPV4" || { die "公网 IPv4 入站地址无效"; return 1; }
 valid_ipv4_bind "$listen" || { die "本地 IPv4 监听地址无效"; return 1; }
 case "$mode" in local) [[ "$listen" == "$INBOUND_IPV4" ]] || { die "本机绑定模式下监听地址必须等于公网 IPv4"; return 1; } ;; nat) ;; *) die "IPv4 模式只支持 local/nat"; return 1 ;; esac
 valid_port "$port" || { die "入站端口无效"; return 1; }
 port=$((10#$port))
 if [[ "$proto" == socks && "$udp" != true && "$udp" != false ]]; then
   die "SOCKS_UDP_ENABLED 只支持 true/false"; return 1
 fi
 if [[ "$proto" != vmess ]]; then
   if [[ -z "$INBOUND_USER" || -z "$INBOUND_PASS" ]]; then
     die "公网 SOCKS/HTTP 入站必须设置非空用户名和密码"; return 1
   fi
   if [[ "$INBOUND_USER" == *:* ]]; then
     die "SOCKS/HTTP 用户名不能包含冒号（代理认证使用冒号分隔用户名和密码）"; return 1
   fi
   if [[ "$INBOUND_USER$INBOUND_PASS" == *
 if [[ "$proto" == vmess ]] && ! valid_uuid "$INBOUND_UUID"; then die "本地 VMess UUID 无效"; return 1; fi
 valid_global_ipv6 "$EGRESS_IPV6" || { die "IPv6 出站地址无效"; return 1; }
 case "$strategy" in UseIPv6|ForceIPv6) ;; *) die "IPv6 出站策略只支持 UseIPv6 或 ForceIPv6"; return 1 ;; esac
 jq -n --arg proto "$proto" --arg listen "$listen" --arg user "$INBOUND_USER" --arg pass "$INBOUND_PASS" --arg uuid "$INBOUND_UUID" --arg ipv6 "$EGRESS_IPV6" --arg strategy "$strategy" --argjson port "$port" --argjson udp "$udp" '
   {log:{loglevel:"warning",access:"/var/log/xrayH-ipv6/access.log",error:"/var/log/xrayH-ipv6/error.log"},
    inbounds:[{listen:$listen,port:$port,protocol:$proto,tag:"ipv4-in",
      settings:(if $proto=="socks" then {auth:"password",accounts:[{user:$user,pass:$pass}],udp:$udp}
        elif $proto=="http" then {accounts:[{user:$user,pass:$pass}]}
        else {clients:[{id:$uuid,alterId:0}]} end)}
      + (if $proto=="vmess" then {streamSettings:{network:"tcp"}} else {} end)],
    outbounds:[{protocol:"freedom",tag:"direct-ipv6",sendThrough:$ipv6,streamSettings:{sockopt:{domainStrategy:$strategy}}}],
    routing:{rules:[{type:"field",inboundTag:["ipv4-in"],outboundTag:"direct-ipv6"}]}}'
}

write_config_and_restart() {
 [[ "$EUID" -eq 0 ]] || { die "请使用 root 运行"; return 1; }
 [[ "${INBOUND_SECURITY_ACK:-0}" == 1 ]] || { die "公网入站未启用 TLS；请先配置主机/云防火墙来源 IP 白名单，并设置 INBOUND_SECURITY_ACK=1 确认风险"; return 1; }
 local firewall_ports="TCP ${INBOUND_PORT}"
 if [[ "${INBOUND_PROTOCOL:-}" == socks && "${SOCKS_UDP_ENABLED:-true}" == true ]]; then
   firewall_ports+=" + UDP ${INBOUND_PORT}"
 fi
 log "安全警告：当前入站未启用 TLS；INBOUND_SECURITY_ACK=1 仅表示操作者确认风险，不会检查或配置主机防火墙、云安全组或来源 IP 白名单。请将 ${firewall_ports} 入站来源限制为可信客户端 IP。"
 preflight_dependencies || return 1
 resolve_xray_bin || return 1
 validate_xray_path || return 1
 IPV4_MODE="${IPV4_MODE:-local}"
 INBOUND_LISTEN_IPV4="${INBOUND_LISTEN_IPV4:-$INBOUND_IPV4}"
 valid_global_ipv4 "$INBOUND_IPV4" || { die "公网 IPv4 入站地址无效"; return 1; }
 case "$IPV4_MODE" in
   local)
     [[ "$INBOUND_LISTEN_IPV4" == "$INBOUND_IPV4" ]] || { die "本机绑定模式下监听地址必须等于公网 IPv4"; return 1; }
     is_local_ipv4 "$INBOUND_IPV4" || { die "本机绑定模式要求公网 IPv4 已配置在本机网卡"; return 1; }
     ;;
   nat)
     is_local_bind_ipv4 "$INBOUND_LISTEN_IPV4" || { die "NAT 模式要求本地监听 IPv4 已配置在本机网卡"; return 1; }
     ;;
   *) die "IPv4 模式只支持 local/nat"; return 1 ;;
 esac
 is_local_ipv6 "$EGRESS_IPV6" || { die "IPv6 出站地址必须是已配置在本机网卡上的公网 IPv6"; return 1; }
 local group temp backup="" service_temp="" service_backup="" had_service=0
 group="$(id -gn nobody)"
 if ! install -d -o root -g "$group" -m 0750 "$CONFIG_DIR"; then
   die "创建配置目录失败：$CONFIG_DIR"
   return 1
 fi
 if ! install -d -o nobody -g "$group" -m 0750 "$LOG_DIR"; then
   die "创建日志目录失败：$LOG_DIR"
   return 1
 fi
 if ! touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"; then
   die "创建 Xray 日志文件失败：$LOG_DIR"
   return 1
 fi
 if ! chown nobody:"$group" "$LOG_DIR/access.log" "$LOG_DIR/error.log"; then
   die "设置 Xray 日志文件所有权失败：$LOG_DIR"
   return 1
 fi
 if ! chmod 0640 "$LOG_DIR/access.log" "$LOG_DIR/error.log"; then
   die "设置 Xray 日志文件权限失败：$LOG_DIR"
   return 1
 fi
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
 if ! cat > "$service_temp" <<UNIT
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
 then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "写入临时 systemd 服务文件失败；现有部署未改动"
   return 1
 fi
 if ! chmod 0644 "$service_temp" || ! chown root:root "$service_temp"; then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "设置临时服务文件权限或所有权失败；现有配置未改动"
   return 1
 fi
 if ! mv -f "$temp" "$CONFIG_FILE"; then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "替换配置文件失败；现有部署未改动"
   return 1
 fi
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
   if (( had_service )); then
     if ! systemctl restart xrayH-ipv6.service || ! systemctl is-active --quiet xrayH-ipv6.service; then
       log "警告：旧服务恢复启动或 active 状态验证失败，请检查 journalctl -u xrayH-ipv6.service"
       rollback_failed=1
     fi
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
 if ! check_xray_egress; then
   rollback_deployment "IPv6 代理端到端出口验证失败"
   return 1
 fi
 [[ -n "$service_backup" ]] && rm -f "$service_backup"
 log "已配置：公网 IPv4 入站 $INBOUND_IPV4:$INBOUND_PORT（本地监听 $INBOUND_LISTEN_IPV4）；直连 IPv6 出站源地址 $EGRESS_IPV6（策略 ${EGRESS_STRATEGY:-ForceIPv6}）"
}

prompt_and_run() {
 local a
 INBOUND_PROTOCOL=socks; INBOUND_PORT=21080; INBOUND_USER=""; INBOUND_PASS=""; INBOUND_UUID=""; EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"
 IPV4_MODE=local
 INBOUND_IPV4="$(local_ipv4 2>/dev/null || true)"
 INBOUND_LISTEN_IPV4="$INBOUND_IPV4"
 EGRESS_IPV6="$(local_ipv6 2>/dev/null || true)"
 read -r -p "IPv4 模式 local/nat (默认 local): " a; [[ -n "$a" ]] && IPV4_MODE="$a"
 if [[ "$IPV4_MODE" == nat ]]; then
   INBOUND_LISTEN_IPV4="$(local_ipv4_bind 2>/dev/null || true)"
   read -r -p "公网 IPv4（NAT 映射地址）: " INBOUND_IPV4
   read -r -p "本机 IPv4 监听地址 [$INBOUND_LISTEN_IPV4]: " a; [[ -n "$a" ]] && INBOUND_LISTEN_IPV4="$a"
 elif [[ "$IPV4_MODE" == local ]]; then
   read -r -p "本机公网 IPv4 入站地址 [$INBOUND_IPV4]: " a; [[ -n "$a" ]] && INBOUND_IPV4="$a"
   INBOUND_LISTEN_IPV4="$INBOUND_IPV4"
 else
   die "IPv4 模式只支持 local/nat"; return 1
 fi
 read -r -p "本机公网 IPv6 出站源地址 [$EGRESS_IPV6]: " a; [[ -n "$a" ]] && EGRESS_IPV6="$a"
 read -r -p "IPv6 策略 UseIPv6/ForceIPv6 (默认 ForceIPv6): " a; [[ -n "$a" ]] && EGRESS_STRATEGY="$a"
 read -r -p "入站协议 socks/http/vmess (默认 socks): " a; [[ -n "$a" ]] && INBOUND_PROTOCOL="$a"
 read -r -p "入站端口 (默认 21080): " a; [[ -n "$a" ]] && INBOUND_PORT="$a"
 if [[ "$INBOUND_PROTOCOL" == socks || "$INBOUND_PROTOCOL" == http ]]; then
   read -r -p "客户端用户名（必填）: " INBOUND_USER
   read -r -s -p "客户端密码（必填）: " INBOUND_PASS; printf '\n'
 elif [[ "$INBOUND_PROTOCOL" == vmess ]]; then
   log "警告：当前 Xray Core 已将 VMess 标记为弃用；此协议仅为兼容保留，且本脚本未配置 TLS/传输加密。新部署请优先选择具备加密传输的方案。"
   read -r -p "客户端 VMess UUID（留空随机生成）: " INBOUND_UUID
   [[ -n "$INBOUND_UUID" ]] || INBOUND_UUID="$(cat /proc/sys/kernel/random/uuid)"
 fi
 if [[ "${INBOUND_SECURITY_ACK:-0}" != 1 ]]; then
   log "安全警告：当前 SOCKS/HTTP/VMess 入站未配置 TLS，账号或 UUID 不能替代传输加密。"
   read -r -p "请确认已配置主机/云防火墙来源 IP 白名单，并理解无 TLS 风险。输入 YES 继续: " a
   [[ "$a" == YES ]] || { die "未确认公网入站安全要求，取消部署"; return 1; }
   INBOUND_SECURITY_ACK=1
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
       declare -p "$required" >/dev/null 2>&1 || { die "--generate-test 缺少环境变量：$required"; return 1; }
     done
     generate_config ;;
   --help|-h) echo "用法：$0 [--version|--generate-test|--help]；公网 IPv4 入站，Xray 直接经本机 IPv6 出站" ;;
   *) die "未知参数：$1"; return 1 ;;
 esac
}
if [[ "$0" == "$BASH_SOURCE" ]]; then main "$@"; fi
\n'* || "$INBOUND_USER$INBOUND_PASS" == *
 if [[ "$proto" == vmess ]] && ! valid_uuid "$INBOUND_UUID"; then die "本地 VMess UUID 无效"; return 1; fi
 valid_global_ipv6 "$EGRESS_IPV6" || { die "IPv6 出站地址无效"; return 1; }
 case "$strategy" in UseIPv6|ForceIPv6) ;; *) die "IPv6 出站策略只支持 UseIPv6 或 ForceIPv6"; return 1 ;; esac
 jq -n --arg proto "$proto" --arg listen "$listen" --arg user "$INBOUND_USER" --arg pass "$INBOUND_PASS" --arg uuid "$INBOUND_UUID" --arg ipv6 "$EGRESS_IPV6" --arg strategy "$strategy" --argjson port "$port" --argjson udp "$udp" '
   {log:{loglevel:"warning",access:"/var/log/xrayH-ipv6/access.log",error:"/var/log/xrayH-ipv6/error.log"},
    inbounds:[{listen:$listen,port:$port,protocol:$proto,tag:"ipv4-in",
      settings:(if $proto=="socks" then {auth:"password",accounts:[{user:$user,pass:$pass}],udp:$udp}
        elif $proto=="http" then {accounts:[{user:$user,pass:$pass}]}
        else {clients:[{id:$uuid,alterId:0}]} end)}
      + (if $proto=="vmess" then {streamSettings:{network:"tcp"}} else {} end)],
    outbounds:[{protocol:"freedom",tag:"direct-ipv6",sendThrough:$ipv6,streamSettings:{sockopt:{domainStrategy:$strategy}}}],
    routing:{rules:[{type:"field",inboundTag:["ipv4-in"],outboundTag:"direct-ipv6"}]}}'
}

write_config_and_restart() {
 [[ "$EUID" -eq 0 ]] || { die "请使用 root 运行"; return 1; }
 [[ "${INBOUND_SECURITY_ACK:-0}" == 1 ]] || { die "公网入站未启用 TLS；请先配置主机/云防火墙来源 IP 白名单，并设置 INBOUND_SECURITY_ACK=1 确认风险"; return 1; }
 local firewall_ports="TCP ${INBOUND_PORT}"
 if [[ "${INBOUND_PROTOCOL:-}" == socks && "${SOCKS_UDP_ENABLED:-true}" == true ]]; then
   firewall_ports+=" + UDP ${INBOUND_PORT}"
 fi
 log "安全警告：当前入站未启用 TLS；INBOUND_SECURITY_ACK=1 仅表示操作者确认风险，不会检查或配置主机防火墙、云安全组或来源 IP 白名单。请将 ${firewall_ports} 入站来源限制为可信客户端 IP。"
 preflight_dependencies || return 1
 resolve_xray_bin || return 1
 validate_xray_path || return 1
 IPV4_MODE="${IPV4_MODE:-local}"
 INBOUND_LISTEN_IPV4="${INBOUND_LISTEN_IPV4:-$INBOUND_IPV4}"
 valid_global_ipv4 "$INBOUND_IPV4" || { die "公网 IPv4 入站地址无效"; return 1; }
 case "$IPV4_MODE" in
   local)
     [[ "$INBOUND_LISTEN_IPV4" == "$INBOUND_IPV4" ]] || { die "本机绑定模式下监听地址必须等于公网 IPv4"; return 1; }
     is_local_ipv4 "$INBOUND_IPV4" || { die "本机绑定模式要求公网 IPv4 已配置在本机网卡"; return 1; }
     ;;
   nat)
     is_local_bind_ipv4 "$INBOUND_LISTEN_IPV4" || { die "NAT 模式要求本地监听 IPv4 已配置在本机网卡"; return 1; }
     ;;
   *) die "IPv4 模式只支持 local/nat"; return 1 ;;
 esac
 is_local_ipv6 "$EGRESS_IPV6" || { die "IPv6 出站地址必须是已配置在本机网卡上的公网 IPv6"; return 1; }
 local group temp backup="" service_temp="" service_backup="" had_service=0
 group="$(id -gn nobody)"
 if ! install -d -o root -g "$group" -m 0750 "$CONFIG_DIR"; then
   die "创建配置目录失败：$CONFIG_DIR"
   return 1
 fi
 if ! install -d -o nobody -g "$group" -m 0750 "$LOG_DIR"; then
   die "创建日志目录失败：$LOG_DIR"
   return 1
 fi
 if ! touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"; then
   die "创建 Xray 日志文件失败：$LOG_DIR"
   return 1
 fi
 if ! chown nobody:"$group" "$LOG_DIR/access.log" "$LOG_DIR/error.log"; then
   die "设置 Xray 日志文件所有权失败：$LOG_DIR"
   return 1
 fi
 if ! chmod 0640 "$LOG_DIR/access.log" "$LOG_DIR/error.log"; then
   die "设置 Xray 日志文件权限失败：$LOG_DIR"
   return 1
 fi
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
 if ! cat > "$service_temp" <<UNIT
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
 then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "写入临时 systemd 服务文件失败；现有部署未改动"
   return 1
 fi
 if ! chmod 0644 "$service_temp" || ! chown root:root "$service_temp"; then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "设置临时服务文件权限或所有权失败；现有配置未改动"
   return 1
 fi
 if ! mv -f "$temp" "$CONFIG_FILE"; then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "替换配置文件失败；现有部署未改动"
   return 1
 fi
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
   if (( had_service )); then
     if ! systemctl restart xrayH-ipv6.service || ! systemctl is-active --quiet xrayH-ipv6.service; then
       log "警告：旧服务恢复启动或 active 状态验证失败，请检查 journalctl -u xrayH-ipv6.service"
       rollback_failed=1
     fi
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
 if ! check_xray_egress; then
   rollback_deployment "IPv6 代理端到端出口验证失败"
   return 1
 fi
 [[ -n "$service_backup" ]] && rm -f "$service_backup"
 log "已配置：公网 IPv4 入站 $INBOUND_IPV4:$INBOUND_PORT（本地监听 $INBOUND_LISTEN_IPV4）；直连 IPv6 出站源地址 $EGRESS_IPV6（策略 ${EGRESS_STRATEGY:-ForceIPv6}）"
}

prompt_and_run() {
 local a
 INBOUND_PROTOCOL=socks; INBOUND_PORT=21080; INBOUND_USER=""; INBOUND_PASS=""; INBOUND_UUID=""; EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"
 IPV4_MODE=local
 INBOUND_IPV4="$(local_ipv4 2>/dev/null || true)"
 INBOUND_LISTEN_IPV4="$INBOUND_IPV4"
 EGRESS_IPV6="$(local_ipv6 2>/dev/null || true)"
 read -r -p "IPv4 模式 local/nat (默认 local): " a; [[ -n "$a" ]] && IPV4_MODE="$a"
 if [[ "$IPV4_MODE" == nat ]]; then
   INBOUND_LISTEN_IPV4="$(local_ipv4_bind 2>/dev/null || true)"
   read -r -p "公网 IPv4（NAT 映射地址）: " INBOUND_IPV4
   read -r -p "本机 IPv4 监听地址 [$INBOUND_LISTEN_IPV4]: " a; [[ -n "$a" ]] && INBOUND_LISTEN_IPV4="$a"
 elif [[ "$IPV4_MODE" == local ]]; then
   read -r -p "本机公网 IPv4 入站地址 [$INBOUND_IPV4]: " a; [[ -n "$a" ]] && INBOUND_IPV4="$a"
   INBOUND_LISTEN_IPV4="$INBOUND_IPV4"
 else
   die "IPv4 模式只支持 local/nat"; return 1
 fi
 read -r -p "本机公网 IPv6 出站源地址 [$EGRESS_IPV6]: " a; [[ -n "$a" ]] && EGRESS_IPV6="$a"
 read -r -p "IPv6 策略 UseIPv6/ForceIPv6 (默认 ForceIPv6): " a; [[ -n "$a" ]] && EGRESS_STRATEGY="$a"
 read -r -p "入站协议 socks/http/vmess (默认 socks): " a; [[ -n "$a" ]] && INBOUND_PROTOCOL="$a"
 read -r -p "入站端口 (默认 21080): " a; [[ -n "$a" ]] && INBOUND_PORT="$a"
 if [[ "$INBOUND_PROTOCOL" == socks || "$INBOUND_PROTOCOL" == http ]]; then
   read -r -p "客户端用户名（必填）: " INBOUND_USER
   read -r -s -p "客户端密码（必填）: " INBOUND_PASS; printf '\n'
 elif [[ "$INBOUND_PROTOCOL" == vmess ]]; then
   log "警告：当前 Xray Core 已将 VMess 标记为弃用；此协议仅为兼容保留，且本脚本未配置 TLS/传输加密。新部署请优先选择具备加密传输的方案。"
   read -r -p "客户端 VMess UUID（留空随机生成）: " INBOUND_UUID
   [[ -n "$INBOUND_UUID" ]] || INBOUND_UUID="$(cat /proc/sys/kernel/random/uuid)"
 fi
 if [[ "${INBOUND_SECURITY_ACK:-0}" != 1 ]]; then
   log "安全警告：当前 SOCKS/HTTP/VMess 入站未配置 TLS，账号或 UUID 不能替代传输加密。"
   read -r -p "请确认已配置主机/云防火墙来源 IP 白名单，并理解无 TLS 风险。输入 YES 继续: " a
   [[ "$a" == YES ]] || { die "未确认公网入站安全要求，取消部署"; return 1; }
   INBOUND_SECURITY_ACK=1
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
       declare -p "$required" >/dev/null 2>&1 || { die "--generate-test 缺少环境变量：$required"; return 1; }
     done
     generate_config ;;
   --help|-h) echo "用法：$0 [--version|--generate-test|--help]；公网 IPv4 入站，Xray 直接经本机 IPv6 出站" ;;
   *) die "未知参数：$1"; return 1 ;;
 esac
}
if [[ "$0" == "$BASH_SOURCE" ]]; then main "$@"; fi
\r'* ]]; then
     die "SOCKS/HTTP 用户名和密码不能包含换行符"; return 1
   fi
 fi
 if [[ "$proto" == vmess ]] && ! valid_uuid "$INBOUND_UUID"; then die "本地 VMess UUID 无效"; return 1; fi
 valid_global_ipv6 "$EGRESS_IPV6" || { die "IPv6 出站地址无效"; return 1; }
 case "$strategy" in UseIPv6|ForceIPv6) ;; *) die "IPv6 出站策略只支持 UseIPv6 或 ForceIPv6"; return 1 ;; esac
 jq -n --arg proto "$proto" --arg listen "$listen" --arg user "$INBOUND_USER" --arg pass "$INBOUND_PASS" --arg uuid "$INBOUND_UUID" --arg ipv6 "$EGRESS_IPV6" --arg strategy "$strategy" --argjson port "$port" --argjson udp "$udp" '
   {log:{loglevel:"warning",access:"/var/log/xrayH-ipv6/access.log",error:"/var/log/xrayH-ipv6/error.log"},
    inbounds:[{listen:$listen,port:$port,protocol:$proto,tag:"ipv4-in",
      settings:(if $proto=="socks" then {auth:"password",accounts:[{user:$user,pass:$pass}],udp:$udp}
        elif $proto=="http" then {accounts:[{user:$user,pass:$pass}]}
        else {clients:[{id:$uuid,alterId:0}]} end)}
      + (if $proto=="vmess" then {streamSettings:{network:"tcp"}} else {} end)],
    outbounds:[{protocol:"freedom",tag:"direct-ipv6",sendThrough:$ipv6,streamSettings:{sockopt:{domainStrategy:$strategy}}}],
    routing:{rules:[{type:"field",inboundTag:["ipv4-in"],outboundTag:"direct-ipv6"}]}}'
}

write_config_and_restart() {
 [[ "$EUID" -eq 0 ]] || { die "请使用 root 运行"; return 1; }
 [[ "${INBOUND_SECURITY_ACK:-0}" == 1 ]] || { die "公网入站未启用 TLS；请先配置主机/云防火墙来源 IP 白名单，并设置 INBOUND_SECURITY_ACK=1 确认风险"; return 1; }
 local firewall_ports="TCP ${INBOUND_PORT}"
 if [[ "${INBOUND_PROTOCOL:-}" == socks && "${SOCKS_UDP_ENABLED:-true}" == true ]]; then
   firewall_ports+=" + UDP ${INBOUND_PORT}"
 fi
 log "安全警告：当前入站未启用 TLS；INBOUND_SECURITY_ACK=1 仅表示操作者确认风险，不会检查或配置主机防火墙、云安全组或来源 IP 白名单。请将 ${firewall_ports} 入站来源限制为可信客户端 IP。"
 preflight_dependencies || return 1
 resolve_xray_bin || return 1
 validate_xray_path || return 1
 IPV4_MODE="${IPV4_MODE:-local}"
 INBOUND_LISTEN_IPV4="${INBOUND_LISTEN_IPV4:-$INBOUND_IPV4}"
 valid_global_ipv4 "$INBOUND_IPV4" || { die "公网 IPv4 入站地址无效"; return 1; }
 case "$IPV4_MODE" in
   local)
     [[ "$INBOUND_LISTEN_IPV4" == "$INBOUND_IPV4" ]] || { die "本机绑定模式下监听地址必须等于公网 IPv4"; return 1; }
     is_local_ipv4 "$INBOUND_IPV4" || { die "本机绑定模式要求公网 IPv4 已配置在本机网卡"; return 1; }
     ;;
   nat)
     is_local_bind_ipv4 "$INBOUND_LISTEN_IPV4" || { die "NAT 模式要求本地监听 IPv4 已配置在本机网卡"; return 1; }
     ;;
   *) die "IPv4 模式只支持 local/nat"; return 1 ;;
 esac
 is_local_ipv6 "$EGRESS_IPV6" || { die "IPv6 出站地址必须是已配置在本机网卡上的公网 IPv6"; return 1; }
 local group temp backup="" service_temp="" service_backup="" had_service=0
 group="$(id -gn nobody)"
 if ! install -d -o root -g "$group" -m 0750 "$CONFIG_DIR"; then
   die "创建配置目录失败：$CONFIG_DIR"
   return 1
 fi
 if ! install -d -o nobody -g "$group" -m 0750 "$LOG_DIR"; then
   die "创建日志目录失败：$LOG_DIR"
   return 1
 fi
 if ! touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"; then
   die "创建 Xray 日志文件失败：$LOG_DIR"
   return 1
 fi
 if ! chown nobody:"$group" "$LOG_DIR/access.log" "$LOG_DIR/error.log"; then
   die "设置 Xray 日志文件所有权失败：$LOG_DIR"
   return 1
 fi
 if ! chmod 0640 "$LOG_DIR/access.log" "$LOG_DIR/error.log"; then
   die "设置 Xray 日志文件权限失败：$LOG_DIR"
   return 1
 fi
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
 if ! cat > "$service_temp" <<UNIT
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
 then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "写入临时 systemd 服务文件失败；现有部署未改动"
   return 1
 fi
 if ! chmod 0644 "$service_temp" || ! chown root:root "$service_temp"; then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "设置临时服务文件权限或所有权失败；现有配置未改动"
   return 1
 fi
 if ! mv -f "$temp" "$CONFIG_FILE"; then
   rm -f "$temp" "$service_temp"
   [[ -n "$service_backup" ]] && rm -f "$service_backup"
   [[ -n "$backup" ]] && rm -f "$backup"
   die "替换配置文件失败；现有部署未改动"
   return 1
 fi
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
   if (( had_service )); then
     if ! systemctl restart xrayH-ipv6.service || ! systemctl is-active --quiet xrayH-ipv6.service; then
       log "警告：旧服务恢复启动或 active 状态验证失败，请检查 journalctl -u xrayH-ipv6.service"
       rollback_failed=1
     fi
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
 if ! check_xray_egress; then
   rollback_deployment "IPv6 代理端到端出口验证失败"
   return 1
 fi
 [[ -n "$service_backup" ]] && rm -f "$service_backup"
 log "已配置：公网 IPv4 入站 $INBOUND_IPV4:$INBOUND_PORT（本地监听 $INBOUND_LISTEN_IPV4）；直连 IPv6 出站源地址 $EGRESS_IPV6（策略 ${EGRESS_STRATEGY:-ForceIPv6}）"
}

prompt_and_run() {
 local a
 INBOUND_PROTOCOL=socks; INBOUND_PORT=21080; INBOUND_USER=""; INBOUND_PASS=""; INBOUND_UUID=""; EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"
 IPV4_MODE=local
 INBOUND_IPV4="$(local_ipv4 2>/dev/null || true)"
 INBOUND_LISTEN_IPV4="$INBOUND_IPV4"
 EGRESS_IPV6="$(local_ipv6 2>/dev/null || true)"
 read -r -p "IPv4 模式 local/nat (默认 local): " a; [[ -n "$a" ]] && IPV4_MODE="$a"
 if [[ "$IPV4_MODE" == nat ]]; then
   INBOUND_LISTEN_IPV4="$(local_ipv4_bind 2>/dev/null || true)"
   read -r -p "公网 IPv4（NAT 映射地址）: " INBOUND_IPV4
   read -r -p "本机 IPv4 监听地址 [$INBOUND_LISTEN_IPV4]: " a; [[ -n "$a" ]] && INBOUND_LISTEN_IPV4="$a"
 elif [[ "$IPV4_MODE" == local ]]; then
   read -r -p "本机公网 IPv4 入站地址 [$INBOUND_IPV4]: " a; [[ -n "$a" ]] && INBOUND_IPV4="$a"
   INBOUND_LISTEN_IPV4="$INBOUND_IPV4"
 else
   die "IPv4 模式只支持 local/nat"; return 1
 fi
 read -r -p "本机公网 IPv6 出站源地址 [$EGRESS_IPV6]: " a; [[ -n "$a" ]] && EGRESS_IPV6="$a"
 read -r -p "IPv6 策略 UseIPv6/ForceIPv6 (默认 ForceIPv6): " a; [[ -n "$a" ]] && EGRESS_STRATEGY="$a"
 read -r -p "入站协议 socks/http/vmess (默认 socks): " a; [[ -n "$a" ]] && INBOUND_PROTOCOL="$a"
 read -r -p "入站端口 (默认 21080): " a; [[ -n "$a" ]] && INBOUND_PORT="$a"
 if [[ "$INBOUND_PROTOCOL" == socks || "$INBOUND_PROTOCOL" == http ]]; then
   read -r -p "客户端用户名（必填）: " INBOUND_USER
   read -r -s -p "客户端密码（必填）: " INBOUND_PASS; printf '\n'
 elif [[ "$INBOUND_PROTOCOL" == vmess ]]; then
   log "警告：当前 Xray Core 已将 VMess 标记为弃用；此协议仅为兼容保留，且本脚本未配置 TLS/传输加密。新部署请优先选择具备加密传输的方案。"
   read -r -p "客户端 VMess UUID（留空随机生成）: " INBOUND_UUID
   [[ -n "$INBOUND_UUID" ]] || INBOUND_UUID="$(cat /proc/sys/kernel/random/uuid)"
 fi
 if [[ "${INBOUND_SECURITY_ACK:-0}" != 1 ]]; then
   log "安全警告：当前 SOCKS/HTTP/VMess 入站未配置 TLS，账号或 UUID 不能替代传输加密。"
   read -r -p "请确认已配置主机/云防火墙来源 IP 白名单，并理解无 TLS 风险。输入 YES 继续: " a
   [[ "$a" == YES ]] || { die "未确认公网入站安全要求，取消部署"; return 1; }
   INBOUND_SECURITY_ACK=1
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
       declare -p "$required" >/dev/null 2>&1 || { die "--generate-test 缺少环境变量：$required"; return 1; }
     done
     generate_config ;;
   --help|-h) echo "用法：$0 [--version|--generate-test|--help]；公网 IPv4 入站，Xray 直接经本机 IPv6 出站" ;;
   *) die "未知参数：$1"; return 1 ;;
 esac
}
if [[ "$0" == "$BASH_SOURCE" ]]; then main "$@"; fi
