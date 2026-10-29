#!/usr/bin/env bash
# XrayH IPv6-only relay; independent copy of the existing script.
# Version: 1.0.0
set -Eeuo pipefail
SCRIPT_VERSION="1.0.0"
CONFIG_DIR="/etc/xrayH-ipv6"
CONFIG_FILE="$CONFIG_DIR/config.json"
SERVICE_FILE="/etc/systemd/system/xrayH-ipv6.service"
LOG_DIR="/var/log/xrayH-ipv6"
XRAY_BIN="$(printenv XRAY_BIN 2>/dev/null || true)"

log() { printf '[XrayH-ipv6] %s\n' "$*"; }
die() { log "错误：$*" >&2; return 1; }
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
valid_ipv4_literal() {
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$1" <<'PYIPV4'
import ipaddress, sys
try:
    ip = ipaddress.IPv4Address(sys.argv[1])
    if not ip.is_global or ip.is_unspecified or ip.is_multicast or ip.is_loopback or ip.is_link_local:
        raise ValueError("not a usable upstream address")
except Exception as exc:
    print(f"上游地址必须是可用的 IPv4 地址：{exc}", file=sys.stderr)
    sys.exit(1)
PYIPV4
}
valid_uuid() { [[ "$1" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]; }
valid_global_ipv6_literal() {
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "$1" <<'PYIPV6'
import ipaddress, sys
try:
    ip = ipaddress.IPv6Address(sys.argv[1])
    if not ip.is_global or ip.is_multicast or ip.is_loopback or ip.is_link_local or ip.is_unspecified:
        raise ValueError("not global unicast")
except Exception as exc:
    print(f"IPv6 地址无效：{exc}", file=sys.stderr)
    sys.exit(1)
PYIPV6
}
valid_local_global_ipv6() {
  valid_global_ipv6_literal "$1" || return 1
  command -v ip >/dev/null 2>&1 || return 1
  ip -o -6 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | awk -v target="$1" '$0 == target {found=1} END {exit !found}'
}
detect_global_ipv6() {
  command -v ip >/dev/null 2>&1 || return 1
  ip -o -6 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | sed -n '1p'
}

resolve_xray_bin() {
  if [[ -n "$XRAY_BIN" && -x "$XRAY_BIN" ]]; then return 0; fi
  for candidate in /usr/local/bin/xrayL /usr/local/bin/xray "$(command -v xray 2>/dev/null || true)"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then XRAY_BIN="$candidate"; return 0; fi
  done
  die "未找到 Xray 二进制；请先安装 Xray，或设置 XRAY_BIN"
}

generate_config() {
  local ip="$INBOUND_PROTOCOL" listen="$INBOUND_LISTEN" iport="$INBOUND_PORT" iu="$INBOUND_USER" ipass="$INBOUND_PASS" iuuid="$INBOUND_UUID"
  local up="$UPSTREAM_PROTOCOL" address="$UPSTREAM_ADDRESS" port="$UPSTREAM_PORT" user="$UPSTREAM_USER" pass="$UPSTREAM_PASS"
  local uuid="$UPSTREAM_UUID" method="$UPSTREAM_METHOD" flow="$UPSTREAM_FLOW" network="$UPSTREAM_NETWORK"
  local security="$UPSTREAM_SECURITY" sni="$UPSTREAM_SNI" path="$UPSTREAM_PATH" service_name="$UPSTREAM_SERVICE_NAME" stream='{}'

  case "$ip" in socks|http|vmess) ;; *) die "本地入站只支持 socks/http/vmess"; return 1 ;; esac
  valid_port "$iport" || { die "本地监听端口无效"; return 1; }
  valid_global_ipv6_literal "$listen" || { die "监听地址必须是有效的公网全局 IPv6 地址"; return 1; }
  case "$up" in socks|http|vmess|vless|trojan|shadowsocks) ;; *) die "上游只支持 socks/http/vmess/vless/trojan/shadowsocks"; return 1 ;; esac
  valid_ipv4_literal "$address" || { die "上游入口必须填写 IPv4 地址；本机 IPv4 仅用于连接上游，不作为客户端代理入口"; return 1; }
  valid_port "$port" || { die "上游端口无效"; return 1; }
  iport=$((10#$iport)); port=$((10#$port))
  [[ "$network" == tcp || "$network" == ws || "$network" == grpc ]] || { die "上游传输只支持 tcp/ws/grpc"; return 1; }
  [[ "$security" == none || "$security" == tls ]] || { die "上游安全参数无效"; return 1; }
  if [[ "$ip" == vmess ]] && ! valid_uuid "$iuuid"; then die "本地 VMess UUID 无效"; return 1; fi
  if [[ ( "$ip" == socks || "$ip" == http ) && ( -z "$iu" || -z "$ipass" ) ]]; then
    die "公网 IPv6 入站必须设置用户名和密码，禁止创建无认证的公开代理"
    return 1
  fi
  if [[ "$up" == vmess || "$up" == vless ]] && ! valid_uuid "$uuid"; then die "上游 VMess/VLESS UUID 无效"; return 1; fi
  if [[ ( "$up" == trojan || "$up" == shadowsocks ) && -z "$pass" ]]; then die "上游密码不能为空"; return 1; fi
  if [[ "$up" == socks || "$up" == http ]]; then
    if [[ -n "$user" && -z "$pass" ]]; then die "填写上游用户名后必须提供密码"; return 1; fi
    if [[ -z "$user" && -n "$pass" ]]; then die "填写上游密码时必须同时提供用户名"; return 1; fi
  fi
  if [[ "$up" == shadowsocks && -z "$method" ]]; then die "Shadowsocks 加密方法不能为空"; return 1; fi
  if [[ "$up" == trojan && "$security" != tls ]]; then die "公网 Trojan 上游必须启用 TLS"; return 1; fi
  if [[ "$up" == vless && "$security" != tls ]]; then die "VLESS 上游必须启用 TLS（本脚本未配置 VLESS Encryption/REALITY）"; return 1; fi
  if [[ ( "$up" == vmess || "$up" == vless || "$up" == trojan ) && "$network" != tcp && "$security" != tls ]]; then die "VMess/VLESS/Trojan 的 WS/gRPC 传输必须启用 TLS"; return 1; fi

  if [[ "$up" == vmess || "$up" == vless || "$up" == trojan ]]; then
    case "$network" in
      tcp) stream="$(jq -cn --arg sec "$security" --arg sni "$sni" --arg a "$address" 'if $sec=="tls" then {network:"tcp",security:"tls",tlsSettings:{serverName:(if $sni=="" then $a else $sni end),allowInsecure:false}} else {network:"tcp",security:"none"} end')" ;;
      ws) stream="$(jq -cn --arg sec "$security" --arg sni "$sni" --arg a "$address" --arg p "$path" '{network:"ws",security:$sec,wsSettings:{path:$p}} + (if $sec=="tls" then {tlsSettings:{serverName:(if $sni=="" then $a else $sni end),allowInsecure:false}} else {} end)')" ;;
      grpc) stream="$(jq -cn --arg sec "$security" --arg sni "$sni" --arg a "$address" --arg n "$service_name" '{network:"grpc",security:$sec,grpcSettings:{serviceName:$n}} + (if $sec=="tls" then {tlsSettings:{serverName:(if $sni=="" then $a else $sni end),allowInsecure:false}} else {} end)')" ;;
    esac
  elif [[ ( "$up" == http || "$up" == socks ) && "$security" == tls ]]; then
    stream="$(jq -cn --arg sni "$sni" --arg a "$address" '{security:"tls",tlsSettings:{serverName:(if $sni=="" then $a else $sni end),allowInsecure:false}}')"
  fi

  jq -n --arg ip "$ip" --arg listen "$listen" --arg iu "$iu" --arg ipass "$ipass" --arg iuuid "$iuuid" --arg up "$up" \
    --arg address "$address" --arg user "$user" --arg pass "$pass" --arg uuid "$uuid" --arg method "$method" --arg flow "$flow" \
    --argjson iport "$iport" --argjson port "$port" --argjson stream "$stream" '
    def inbound: {
      listen:$listen,port:$iport,protocol:$ip,tag:("ipv6-in-" + ($iport|tostring)),
      settings: (if $ip=="socks" then (if $iu!="" then {auth:"password",users:[{user:$iu,pass:$ipass}],udp:false} else {auth:"noauth",udp:false} end)
      elif $ip=="http" then (if $iu!="" then {accounts:[{user:$iu,pass:$ipass}],allowTransparent:false} else {allowTransparent:false} end)
      else {clients:[{id:$iuuid,alterId:0}]} end)
    } + (if $ip=="vmess" then {streamSettings:{network:"ws",wsSettings:{path:"/ws"}}} else {} end);
    def outbound: {tag:"upstream-proxy",protocol:$up,sendThrough:"0.0.0.0",
      settings: (if $up=="socks" then {address:$address,port:$port} + (if $user!="" then {user:$user,pass:$pass} else {} end)
      elif $up=="http" then {address:$address,port:$port} + (if $user!="" then {user:$user,pass:$pass} else {} end)
      elif $up=="vmess" then {vnext:[{address:$address,port:$port,users:[{id:$uuid,alterId:0,security:"auto"}]}]}
      elif $up=="vless" then {vnext:[{address:$address,port:$port,users:[{id:$uuid,encryption:"none"} + (if $flow!="" then {flow:$flow} else {} end)]}]}
      elif $up=="trojan" then {address:$address,port:$port,password:$pass}
      else {address:$address,port:$port,method:$method,password:$pass} end)
    } + (if ($stream|length)>0 then {streamSettings:$stream} else {} end);
    {log:{loglevel:"warning",access:"/var/log/xrayH-ipv6/access.log",error:"/var/log/xrayH-ipv6/error.log"},
     inbounds:[inbound],outbounds:[outbound],routing:{domainStrategy:"AsIs",rules:[{type:"field",inboundTag:[("ipv6-in-" + ($iport|tostring))],outboundTag:"upstream-proxy"}]}}
  '
}

write_config_and_restart() {
  [[ "$EUID" -eq 0 ]] || { die "请使用 root 运行"; return 1; }
  command -v jq >/dev/null 2>&1 || { die "缺少 jq"; return 1; }
  resolve_xray_bin || return 1
  valid_local_global_ipv6 "$INBOUND_LISTEN" || { die "监听地址必须是已配置在本机网卡上的公网全局 IPv6 地址"; return 1; }
  local temp backup="" group service_temp="" service_backup="" had_service=0
  group="$(id -gn nobody 2>/dev/null || id -gn)"
  install -d -o root -g "$group" -m 0750 "$CONFIG_DIR"
  install -d -o nobody -g "$group" -m 0750 "$LOG_DIR"
  touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
  chown nobody:"$group" "$LOG_DIR/access.log" "$LOG_DIR/error.log"
  chmod 0640 "$LOG_DIR/access.log" "$LOG_DIR/error.log"
  temp="$(mktemp "$CONFIG_DIR/.config.XXXXXX.json")"
  if ! generate_config > "$temp"; then rm -f "$temp"; return 1; fi
  chmod 0640 "$temp"
  if ! "$XRAY_BIN" run -test -config "$temp"; then rm -f "$temp"; die "Xray 配置校验失败；现有配置未改动"; return 1; fi
  if [[ -f "$CONFIG_FILE" ]]; then backup="$CONFIG_FILE.bak.$(date +%Y%m%d_%H%M%S)"; cp -a "$CONFIG_FILE" "$backup" || { rm -f "$temp"; die "备份旧配置失败"; return 1; }; fi
  if [[ -f "$SERVICE_FILE" ]]; then
    service_backup="$(mktemp "$CONFIG_DIR/.service.XXXXXX")"
    cp -a "$SERVICE_FILE" "$service_backup" || { rm -f "$temp" "$service_backup"; die "备份旧服务文件失败；旧配置未修改"; return 1; }
    had_service=1
  fi
  service_temp="$(mktemp "${SERVICE_FILE}.XXXXXX")"
  cat > "$service_temp" <<UNIT
[Unit]
Description=XrayH IPv6 upstream relay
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
  chmod 0644 "$service_temp"
  chown root:root "$service_temp"
  chown root:"$group" "$temp"
  chmod 0640 "$temp"
  mv -f "$temp" "$CONFIG_FILE"
  if ! mv -f "$service_temp" "$SERVICE_FILE"; then
    log "写入服务单元失败；恢复旧配置"
    if [[ -n "$backup" ]]; then cp -a "$backup" "$CONFIG_FILE"; else rm -f "$CONFIG_FILE"; fi
    [[ -n "$service_backup" ]] && rm -f "$service_backup"
    rm -f "$service_temp"
    return 1
  fi
  systemctl daemon-reload
  systemctl enable xrayH-ipv6.service
  if ! systemctl restart xrayH-ipv6.service || ! systemctl is-active --quiet xrayH-ipv6.service; then
    log "服务启动失败；执行配置和服务文件回滚，查看 journalctl -u xrayH-ipv6.service"
    if [[ -n "$backup" ]]; then
      local restore_config
      restore_config="$(mktemp "$CONFIG_DIR/.restore-config.XXXXXX")"
      cp -a "$backup" "$restore_config" && mv -f "$restore_config" "$CONFIG_FILE"
    else
      rm -f "$CONFIG_FILE"
    fi
    if (( had_service )); then
      cp -a "$service_backup" "$SERVICE_FILE"
    else
      rm -f "$SERVICE_FILE"
      systemctl disable xrayH-ipv6.service >/dev/null 2>&1 || true
    fi
    systemctl daemon-reload
    systemctl restart xrayH-ipv6.service || true
    [[ -n "$service_backup" ]] && rm -f "$service_backup"
    return 1
  fi
  [[ -n "$service_backup" ]] && rm -f "$service_backup"
  log "配置已通过 Xray -test 并启动：$CONFIG_FILE"
}

prompt_and_run() {
  local a
  INBOUND_PROTOCOL="vmess"; INBOUND_PORT="21080"; INBOUND_USER=""; INBOUND_PASS=""; INBOUND_UUID=""
  INBOUND_LISTEN="$(detect_global_ipv6 2>/dev/null || true)"
  if [[ -z "$INBOUND_LISTEN" ]]; then read -r -p "本机公网 IPv6 监听地址（必须是 2000::/3 全局单播地址）: " INBOUND_LISTEN; else log "自动检测到 IPv6 监听地址：$INBOUND_LISTEN"; fi
  UPSTREAM_PROTOCOL="socks"; UPSTREAM_ADDRESS=""; UPSTREAM_PORT=""; UPSTREAM_USER=""; UPSTREAM_PASS=""
  UPSTREAM_UUID=""; UPSTREAM_METHOD="aes-256-gcm"; UPSTREAM_FLOW=""; UPSTREAM_NETWORK="tcp"
  UPSTREAM_SECURITY="tls"; UPSTREAM_SNI=""; UPSTREAM_PATH="/"; UPSTREAM_SERVICE_NAME=""
  read -r -p "IPv6 入站协议 (socks/http/vmess，默认 vmess): " a; [[ -n "$a" ]] && INBOUND_PROTOCOL="$a"
  read -r -p "IPv6 入站端口 (默认 21080): " a; [[ -n "$a" ]] && INBOUND_PORT="$a"
  if [[ "$INBOUND_PROTOCOL" == socks || "$INBOUND_PROTOCOL" == http ]]; then
    read -r -p "本地入站用户名（必填）: " INBOUND_USER
    if [[ -n "$INBOUND_USER" ]]; then read -r -s -p "本地入站密码（必填）: " INBOUND_PASS; printf '\n'; fi
  elif [[ "$INBOUND_PROTOCOL" == vmess ]]; then
    read -r -p "本地 VMess UUID（留空随机生成）: " INBOUND_UUID
    [[ -n "$INBOUND_UUID" ]] || INBOUND_UUID="$(cat /proc/sys/kernel/random/uuid)"
  fi
  printf '上游支持：SOCKS5 / HTTP / VMess / VLESS / Trojan / Shadowsocks\n'
  read -r -p "上游协议: " UPSTREAM_PROTOCOL; UPSTREAM_PROTOCOL="$(printf '%s' "$UPSTREAM_PROTOCOL" | tr '[:upper:]' '[:lower:]')"
  read -r -p "上游代理服务器公网 IPv4 地址（必填）: " UPSTREAM_ADDRESS
  read -r -p "上游服务器端口: " UPSTREAM_PORT
  case "$UPSTREAM_PROTOCOL" in
    socks|http)
      read -r -p "上游用户名（无认证留空）: " UPSTREAM_USER
      if [[ -n "$UPSTREAM_USER" ]]; then read -r -s -p "上游密码: " UPSTREAM_PASS; printf '\n'; fi
      read -r -p "上游启用 TLS? (y/N；若上游未配置 TLS 服务端请选 N): " a; [[ "$a" =~ ^[Yy]$ ]] && UPSTREAM_SECURITY="tls" || UPSTREAM_SECURITY="none" ;;
    vmess|vless)
      read -r -p "上游 UUID: " UPSTREAM_UUID
      if [[ "$UPSTREAM_PROTOCOL" == vless ]]; then read -r -p "VLESS flow（通常留空）: " UPSTREAM_FLOW; fi ;;
    trojan) read -r -s -p "Trojan 密码: " UPSTREAM_PASS; printf '\n' ;;
    shadowsocks)
      read -r -p "加密方法（默认 aes-256-gcm）: " a; [[ -n "$a" ]] && UPSTREAM_METHOD="$a"
      read -r -s -p "Shadowsocks 密码: " UPSTREAM_PASS; printf '\n' ;;
    *) die "未知上游协议"; return 1 ;;
  esac
  if [[ ( "$UPSTREAM_PROTOCOL" == socks || "$UPSTREAM_PROTOCOL" == http ) && "$UPSTREAM_SECURITY" == none ]]; then
    log "安全警告：上游连接未启用 TLS，公网传输可能暴露认证信息；确认上游链路可信后再继续。"
  fi
  if [[ "$UPSTREAM_PROTOCOL" == vmess || "$UPSTREAM_PROTOCOL" == vless || "$UPSTREAM_PROTOCOL" == trojan ]]; then
    read -r -p "上游传输 tcp/ws/grpc（默认 tcp）: " a; [[ -n "$a" ]] && UPSTREAM_NETWORK="$a"
    read -r -p "上游 TLS? (Y/n，公网建议启用): " a; [[ "$a" =~ ^[Nn]$ ]] && UPSTREAM_SECURITY="none" || UPSTREAM_SECURITY="tls"
    if [[ "$UPSTREAM_SECURITY" == tls ]]; then read -r -p "TLS serverName（留空使用上游地址）: " UPSTREAM_SNI; fi
    if [[ "$UPSTREAM_NETWORK" == ws ]]; then read -r -p "WebSocket path（默认 /）: " a; [[ -n "$a" ]] && UPSTREAM_PATH="$a"; fi
    if [[ "$UPSTREAM_NETWORK" == grpc ]]; then read -r -p "gRPC serviceName: " UPSTREAM_SERVICE_NAME; fi
  fi
  write_config_and_restart
}

main() {
  if (( $# == 0 )); then prompt_and_run; return; fi
  case "$1" in
    --version|-v) echo "$SCRIPT_VERSION" ;;
    --generate-test) generate_config ;;
    --help|-h) echo "用法：$0 [--version|--generate-test|--help]；交互模式配置 IPv6 入站和多协议上游" ;;
    *) die "未知参数：$1"; return 1 ;;
  esac
}
if [[ "$0" == "$BASH_SOURCE" ]]; then main "$@"; fi
