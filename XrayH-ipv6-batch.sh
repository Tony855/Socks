#!/usr/bin/env bash
# XrayH IPv6 Batch: one public IPv4 ingress, automatically discovered IPv6 egress pool.
# Version: 1.0.0
set -Eeuo pipefail
umask 077

VERSION="1.0.0"
CONFIG_DIR="/etc/xrayH-ipv6-batch"
CONFIG_FILE="$CONFIG_DIR/config.json"
SERVICE_FILE="/etc/systemd/system/xrayH-ipv6-batch.service"
LOG_DIR="/var/log/xrayH-ipv6-batch"
STATE_FILE="$CONFIG_DIR/instances.tsv"
XRAY_BIN="${XRAY_BIN:-}"
PUBLIC_IPV4="${PUBLIC_IPV4:-}"
LISTEN_IPV4="${LISTEN_IPV4:-}"
PORT_BASE="${PORT_BASE:-21080}"
PROTOCOL="${PROTOCOL:-socks}"
USERNAME="${USERNAME:-}"
PASSWORD="${PASSWORD:-}"
EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"
MAX_INSTANCES="${MAX_INSTANCES:-256}"
SECURITY_ACK="${INBOUND_SECURITY_ACK:-0}"
CANDIDATES=()
VALIDATED=()

log(){ printf '[XrayH-batch] %s\n' "$*"; }
die(){ log "错误：$*" >&2; exit 1; }
usage(){
cat <<'EOF'
XrayH IPv6 Batch 1.0.0
自动读取网卡全部可用公网 IPv6：每个 IPv6 对应一个独立入站端口。
所有客户端连接同一公网 IPv4，使用不同端口选择不同 IPv6 出口。

用法：
  sudo ./XrayH-ipv6-batch.sh [--scan|--install|--status|--help]

可选环境变量：
  PUBLIC_IPV4       客户端连接的公网 IPv4（自动探测失败时必填）
  LISTEN_IPV4       本机绑定 IPv4；NAT 环境可设为本机私网 IPv4
  PORT_BASE         起始端口，默认 21080，后续 IPv6 递增
  PROTOCOL          socks 或 http，默认 socks
  USERNAME/PASSWORD 代理账号密码（不提供则自动生成）
  EGRESS_STRATEGY   ForceIPv6（默认）或 UseIPv6
  MAX_INSTANCES     最大实例数，默认 256
  XRAY_BIN          Xray 二进制绝对路径
  INBOUND_SECURITY_ACK=1 确认已配置防火墙来源 IP 白名单

示例：
  sudo ./XrayH-ipv6-batch.sh --scan
  sudo INBOUND_SECURITY_ACK=1 ./XrayH-ipv6-batch.sh --install
EOF
}
need_root(){ [[ $EUID -eq 0 ]] || die "请使用 root 运行"; }
deps(){
 local x
 for x in ip python3 jq curl systemctl install mktemp awk sed grep cut chmod chown cp mv; do
   command -v "$x" >/dev/null 2>&1 || die "缺少依赖：$x"
 done
}
resolve_xray(){
 if [[ -z "$XRAY_BIN" ]]; then
   XRAY_BIN="$(command -v xray || true)"
   [[ -n "$XRAY_BIN" ]] || [[ ! -x /usr/local/bin/xray ]] || XRAY_BIN=/usr/local/bin/xray
 fi
 [[ "$XRAY_BIN" == /* && -x "$XRAY_BIN" ]] || die "找不到可执行 Xray，请设置 XRAY_BIN"
}
valid_port(){
 [[ "$1" =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1024 && 10#$1 <= 65535))
}
is_global4(){
 python3 - "$1" <<'PY'
import ipaddress,sys
try:
 a=ipaddress.ip_address(sys.argv[1]); assert a.version==4 and a.is_global
except Exception: sys.exit(1)
PY
}
discover_public_ipv4(){
 local found
 found="$(curl -4fsS --connect-timeout 4 --max-time 8 https://api.ipify.org 2>/dev/null || true)"
 if is_global4 "$found"; then printf '%s' "$found"; return 0; fi
 return 1
}
discover_ipv6(){
 local line addr flags
 CANDIDATES=()
 while IFS= read -r line; do
   addr="$(awk '{print $4}' <<<"$line" | cut -d/ -f1)"
   flags=" $line "
   [[ "$line" == *" tentative "* || "$line" == *" dadfailed "* || "$line" == *" deprecated "* || "$line" == *" temporary "* ]] && continue
   python3 - "$addr" <<'PY' >/dev/null 2>&1 || continue
import ipaddress,sys
a=ipaddress.ip_address(sys.argv[1])
assert a.version==6 and a.is_global and not a.is_multicast and not a.is_link_local and not a.is_loopback and not a.is_unspecified
PY
   CANDIDATES+=("$addr")
 done < <(ip -o -6 addr show scope global 2>/dev/null || true)
 # Deduplicate while preserving kernel enumeration order.
 mapfile -t CANDIDATES < <(printf '%s\n' "${CANDIDATES[@]}" | awk 'NF && !seen[$0]++')
}
validate_egress_pool(){
 VALIDATED=()
 local addr observed route
 for addr in "${CANDIDATES[@]}"; do
   route="$(ip -6 route get 2606:4700:4700::1111 from "$addr" 2>&1 || true)"
   [[ -n "$route" && "$route" != *" unreachable "* && "$route" != *" Network is unreachable"* ]] || {
     log "跳过 $addr：没有可用 IPv6 路由"; continue;
   }
   observed="$(curl -6fsS --interface "$addr" --connect-timeout 4 --max-time 10 https://api64.ipify.org 2>/dev/null || true)"
   [[ "$observed" == "$addr" ]] || {
     log "跳过 $addr：公网出口校验不匹配（观测：${observed:-失败}）"; continue;
   }
   VALIDATED+=("$addr")
   log "IPv6 可用：$addr"
   (( ${#VALIDATED[@]} < MAX_INSTANCES )) || { log "达到 MAX_INSTANCES=$MAX_INSTANCES 上限"; break; }
 done
 (( ${#VALIDATED[@]} > 0 )) || die "没有通过路由及真实公网出口验证的 IPv6 地址"
}
scan(){
 discover_ipv6
 log "网卡发现公网 IPv6：${#CANDIDATES[@]} 个"
 validate_egress_pool
 printf '\n%-5s %-40s %-8s %s\n' "序号" "IPv6 出口" "端口" "客户端入口"
 local i=0 addr port
 for addr in "${VALIDATED[@]}"; do
   port=$((10#$PORT_BASE+i))
   printf '%-5s %-40s %-8s %s:%s\n' "$((i+1))" "$addr" "$port" "$PUBLIC_IPV4" "$port"
   ((i+=1))
 done
}
generate_config(){
 python3 - "$CONFIG_FILE" "$LISTEN_IPV4" "$PORT_BASE" "$PROTOCOL" "$USERNAME" "$PASSWORD" "$EGRESS_STRATEGY" "${VALIDATED[@]}" <<'PY'
import json,sys
path,listen,base,proto,user,password,strategy,*addresses=sys.argv[1:]
base=int(base)
inbounds=[]; outbounds=[]; rules=[]; state=[]
for i,addr in enumerate(addresses):
    port=base+i
    tag=f"ipv4-in-{i+1}"
    out=f"ipv6-out-{i+1}"
    settings=({"auth":"password","accounts":[{"user":user,"pass":password}],"udp":False}
              if proto=="socks" else {"accounts":[{"user":user,"pass":password}]})
    inbounds.append({"listen":listen,"port":port,"protocol":proto,"tag":tag,"settings":settings})
    outbounds.append({"protocol":"freedom","tag":out,"sendThrough":addr,
                      "streamSettings":{"sockopt":{"domainStrategy":strategy}}})
    rules.append({"type":"field","inboundTag":[tag],"outboundTag":out})
    state.append({"index":i+1,"ipv6":addr,"port":port,"inbound_tag":tag,"outbound_tag":out})
config={"log":{"loglevel":"warning","access":"/var/log/xrayH-ipv6-batch/access.log",
               "error":"/var/log/xrayH-ipv6-batch/error.log"},
        "inbounds":inbounds,"outbounds":outbounds,"routing":{"rules":rules}}
with open(path,"w",encoding="utf-8") as f: json.dump(config,f,ensure_ascii=False,indent=2)
with open(path+".instances","w",encoding="utf-8") as f:
    for x in state: f.write(f'{x["index"]}\t{x["ipv6"]}\t{x["port"]}\n')
PY
}
install_all(){
 need_root; deps; resolve_xray
 [[ "$SECURITY_ACK" == 1 ]] || die "公网代理没有 TLS。先配置主机及云防火墙来源 IP 白名单，再设置 INBOUND_SECURITY_ACK=1"
 [[ "$PROTOCOL" == socks || "$PROTOCOL" == http ]] || die "PROTOCOL 只支持 socks/http"
 valid_port "$PORT_BASE" || die "PORT_BASE 必须在 1024-65535"
 [[ "$EGRESS_STRATEGY" == ForceIPv6 || "$EGRESS_STRATEGY" == UseIPv6 ]] || die "EGRESS_STRATEGY 无效"
 [[ "$MAX_INSTANCES" =~ ^[1-9][0-9]*$ ]] || die "MAX_INSTANCES 必须为正整数"
 if [[ -z "$PUBLIC_IPV4" ]]; then PUBLIC_IPV4="$(discover_public_ipv4 || true)"; fi
 is_global4 "$PUBLIC_IPV4" || die "无法自动确定公网 IPv4；请设置 PUBLIC_IPV4"
 if [[ -z "$LISTEN_IPV4" ]]; then
   LISTEN_IPV4="$(ip -o -4 addr show scope global | awk 'NR==1{split($4,a,"/");print a[1]}')"
 fi
 [[ -n "$LISTEN_IPV4" ]] || die "无法确定本机 IPv4 监听地址；NAT 环境请设置 LISTEN_IPV4"
 ip -o -4 addr show | awk '{split($4,a,"/");print a[1]}' | grep -Fxq "$LISTEN_IPV4" || die "LISTEN_IPV4 必须是本机网卡地址"
 if [[ -z "$USERNAME" ]]; then USERNAME="xrayh$(openssl rand -hex 3 2>/dev/null || date +%s)"; fi
 if [[ -z "$PASSWORD" ]]; then PASSWORD="$(python3 -c 'import secrets;print(secrets.token_urlsafe(24))')"; fi
 discover_ipv6
 log "发现公网 IPv6：${#CANDIDATES[@]} 个"
 validate_egress_pool
 (( 10#$PORT_BASE + ${#VALIDATED[@]} - 1 <= 65535 )) || die "IPv6 数量超出 TCP 端口范围"
 install -d -o root -g root -m 0750 "$CONFIG_DIR"
 install -d -o nobody -g nogroup -m 0750 "$LOG_DIR"
 touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
 chown nobody:nogroup "$LOG_DIR"/*.log; chmod 0640 "$LOG_DIR"/*.log
 local tmp oldcfg="" oldunit="" had_unit=0
 tmp="$(mktemp "$CONFIG_DIR/.config.XXXXXX")"
 CONFIG_FILE="$tmp"
 generate_config
 "$XRAY_BIN" run -test -config "$tmp" || { rm -f "$tmp" "$tmp.instances"; die "Xray 配置校验失败"; }
 if [[ -f "$CONFIG_DIR/config.json" ]]; then oldcfg="$CONFIG_DIR/config.json.bak.$(date +%s)"; cp -a "$CONFIG_DIR/config.json" "$oldcfg"; fi
 if [[ -f "$SERVICE_FILE" ]]; then oldunit="$(mktemp "$CONFIG_DIR/.unit.XXXXXX")"; cp -a "$SERVICE_FILE" "$oldunit"; had_unit=1; fi
 mv -f "$tmp" "$CONFIG_DIR/config.json"
 mv -f "$tmp.instances" "$STATE_FILE"
 cat > "$SERVICE_FILE" <<UNIT
[Unit]
Description=XrayH IPv4 ingress to automatic IPv6 pool
Wants=network-online.target
After=network-online.target
[Service]
Type=simple
User=nobody
Group=nogroup
ExecStart=$XRAY_BIN run -config $CONFIG_DIR/config.json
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
 chmod 0644 "$SERVICE_FILE"
 if ! systemctl daemon-reload || ! systemctl enable xrayH-ipv6-batch.service || ! systemctl restart xrayH-ipv6-batch.service; then
   log "部署失败，开始回滚"
   systemctl stop xrayH-ipv6-batch.service || true
   if [[ -n "$oldcfg" ]]; then cp -a "$oldcfg" "$CONFIG_DIR/config.json"; else rm -f "$CONFIG_DIR/config.json"; fi
   if (( had_unit )); then cp -a "$oldunit" "$SERVICE_FILE"; else rm -f "$SERVICE_FILE"; systemctl disable xrayH-ipv6-batch.service >/dev/null 2>&1 || true; fi
   systemctl daemon-reload || true
   (( had_unit )) && systemctl restart xrayH-ipv6-batch.service || true
   die "systemd 部署失败；已尝试恢复旧配置"
 fi
 systemctl is-active --quiet xrayH-ipv6-batch.service || die "服务未进入 active 状态"
 local i=0 addr port
 printf '\n部署完成：\n'
 printf '公网 IPv4 入口：%s\n协议：%s\n账号：%s\n密码：%s\n' "$PUBLIC_IPV4" "$PROTOCOL" "$USERNAME" "$PASSWORD"
 printf '%-5s %-40s %-8s %s\n' "序号" "IPv6 出口" "端口" "代理入口"
 while IFS=$'\t' read -r i addr port; do printf '%-5s %-40s %-8s %s:%s\n' "$i" "$addr" "$port" "$PUBLIC_IPV4" "$port"; done < "$STATE_FILE"
 log "已启用开机启动。注意：IPv6 地址池发生变化时重新运行本脚本即可重新生成配置。"
 [[ -n "$oldcfg" ]] && log "旧配置备份：$oldcfg"
}
status(){
 if [[ -f "$STATE_FILE" ]]; then
   printf 'IPv4 入口配置及 IPv6 分配：\n'
   while IFS=$'\t' read -r i addr port; do printf '%s  %s  port=%s\n' "$i" "$addr" "$port"; done < "$STATE_FILE"
 else log "尚无部署状态文件"; fi
 systemctl --no-pager --full status xrayH-ipv6-batch.service 2>&1 | sed -n '1,18p' || true
}
case "${1:---install}" in
 --help|-h) usage ;;
 --version|-v) echo "$VERSION" ;;
 --scan) need_root; deps; [[ -n "$PUBLIC_IPV4" ]] || PUBLIC_IPV4="$(discover_public_ipv4 || true)"; is_global4 "$PUBLIC_IPV4" || die "无法自动确定公网 IPv4，请设置 PUBLIC_IPV4"; valid_port "$PORT_BASE" || die "PORT_BASE 无效"; scan ;;
 --install) install_all ;;
 --status) status ;;
 *) usage; die "未知参数：$1" ;;
esac
