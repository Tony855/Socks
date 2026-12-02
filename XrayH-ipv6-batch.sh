#!/usr/bin/env bash
# XrayH IPv6 Batch: one public IPv4 ingress, automatically discovered IPv6 egress pool.
# Version: 2.2.0
set -Eeuo pipefail
umask 077

VERSION="2.2.0"
CONFIG_DIR="/etc/xrayH-ipv6-batch"
CONFIG_FILE="$CONFIG_DIR/config.json"
SERVICE_FILE="/etc/systemd/system/xrayH-ipv6-batch.service"
LOG_DIR="/var/log/xrayH-ipv6-batch"
STATE_FILE="$CONFIG_DIR/instances.tsv"
CLIENT_CONFIG_DIR="$CONFIG_DIR/clients"
XRAY_BIN="${XRAY_BIN:-}"
PUBLIC_IPV4="${PUBLIC_IPV4:-}"
LISTEN_IPV4="${LISTEN_IPV4:-}"
PORT_BASE="${PORT_BASE:-21080}"
PROTOCOL="${PROTOCOL:-socks}"
PROTOCOLS="${PROTOCOLS:-$PROTOCOL}"
UUID="${UUID:-}"
USERNAME="${USERNAME:-}"
PASSWORD="${PASSWORD:-}"
EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"
MAX_INSTANCES="${MAX_INSTANCES:-256}"
IPV6_PROBE_JOBS="${IPV6_PROBE_JOBS:-16}"
IPV6_PROBE_CONNECT_TIMEOUT="${IPV6_PROBE_CONNECT_TIMEOUT:-2}"
IPV6_PROBE_TIMEOUT="${IPV6_PROBE_TIMEOUT:-5}"
IPV6_PROBE_TOTAL_TIMEOUT="${IPV6_PROBE_TOTAL_TIMEOUT:-20}"
OLD_ENABLED=0
OLD_ACTIVE=0
CANDIDATES=()
VALIDATED=()
VALID_PROTOCOLS=()

log(){ printf '[XrayH-batch] %s\n' "$*"; }
die(){ log "错误：$*" >&2; exit 1; }
usage(){
cat <<'EOF'
XrayH IPv6 Batch 2.1.0
自动读取网卡全部可用公网 IPv6：每个 IPv6 对应一个独立入站端口。
所有客户端连接同一公网 IPv4，使用不同端口选择不同 IPv6 出口。

用法：
  sudo ./XrayH-ipv6-batch.sh [--scan|--install|--status|--help]

可选环境变量：
  PUBLIC_IPV4       客户端连接的公网 IPv4（自动探测失败时必填）
  LISTEN_IPV4       本机绑定 IPv4；NAT 环境可设为本机私网 IPv4
  PORT_BASE         起始端口，默认 21080，后续 IPv6 递增
  PROTOCOL          兼容旧配置：单协议 socks/http/vmess，默认 socks
  PROTOCOLS         多协议列表，逗号分隔：socks,http,vmess
  USERNAME/PASSWORD SOCKS/HTTP 账号密码（不提供则自动生成）
  UUID              VMess 用户 UUID（不提供则自动生成）
  EGRESS_STRATEGY   ForceIPv6（默认）或 UseIPv6
  MAX_INSTANCES     最大实例数，默认 256
  XRAY_BIN          Xray 二进制绝对路径

示例：
  sudo ./XrayH-ipv6-batch.sh --scan
  sudo ./XrayH-ipv6-batch.sh --install
EOF
}
need_root(){ [[ $EUID -eq 0 ]] || die "请使用 root 运行"; }
deps(){
 local x
 for x in ip python3 curl systemctl install mktemp awk sed grep cut chmod chown cp mv; do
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
validate_protocols(){
 local item existing
 VALID_PROTOCOLS=()
 IFS=',' read -r -a requested_protocols <<< "$PROTOCOLS"
 (("${#requested_protocols[@]}" > 0)) || die "PROTOCOLS 不能为空"
 for item in "${requested_protocols[@]}"; do
   item="${item//[[:space:]]/}"
   [[ -n "$item" ]] || die "PROTOCOLS 包含空协议项"
   case "$item" in socks|http|vmess) ;; *) die "不支持的协议：$item（仅支持 socks,http,vmess）" ;; esac
   for existing in "${VALID_PROTOCOLS[@]}"; do [[ "$existing" == "$item" ]] && die "PROTOCOLS 不应重复：$item"; done
   VALID_PROTOCOLS+=("$item")
 done
 PROTOCOL="${VALID_PROTOCOLS[0]}"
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
 local line addr
 CANDIDATES=()
 while IFS= read -r line; do
   addr="$(awk '{print $4}' <<<"$line" | cut -d/ -f1)"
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
validate_probe_settings(){
 [[ "$IPV6_PROBE_JOBS" =~ ^[1-9][0-9]*$ ]] && (( 10#$IPV6_PROBE_JOBS <= 64 )) || die "IPV6_PROBE_JOBS 必须为 1-64"
 [[ "$IPV6_PROBE_CONNECT_TIMEOUT" =~ ^[1-9][0-9]*$ ]] && (( 10#$IPV6_PROBE_CONNECT_TIMEOUT <= 10 )) || die "IPV6_PROBE_CONNECT_TIMEOUT 必须为 1-10 秒"
 [[ "$IPV6_PROBE_TIMEOUT" =~ ^[1-9][0-9]*$ ]] && (( 10#$IPV6_PROBE_TIMEOUT <= 20 )) || die "IPV6_PROBE_TIMEOUT 必须为 1-20 秒"
 (( 10#$IPV6_PROBE_CONNECT_TIMEOUT < 10#$IPV6_PROBE_TIMEOUT )) || die "IPV6_PROBE_TIMEOUT 必须大于连接超时"
 [[ "$IPV6_PROBE_TOTAL_TIMEOUT" =~ ^[1-9][0-9]*$ ]] && (( 10#$IPV6_PROBE_TOTAL_TIMEOUT <= 120 )) || die "IPV6_PROBE_TOTAL_TIMEOUT 必须为 1-120 秒"
}
validate_egress_pool(){
 VALIDATED=()
 local probe_output status addr reason
 (("${#CANDIDATES[@]}" > 0)) || die "没有发现公网 IPv6 地址"
 validate_probe_settings
 log "并发验证 IPv6 出口：${#CANDIDATES[@]} 个（并发 ${IPV6_PROBE_JOBS}，单地址超时 ${IPV6_PROBE_TIMEOUT}s，总等待上限 ${IPV6_PROBE_TOTAL_TIMEOUT}s）"
 probe_output="$(python3 - "$IPV6_PROBE_JOBS" "$IPV6_PROBE_CONNECT_TIMEOUT" "$IPV6_PROBE_TIMEOUT" "$IPV6_PROBE_TOTAL_TIMEOUT" "${CANDIDATES[@]}" <<'PY'
import concurrent.futures
import ipaddress
import subprocess
import sys
import time

jobs, connect_timeout, probe_timeout, total_timeout = map(int, sys.argv[1:5])
addresses = sys.argv[5:]
target = "2606:4700:4700::1111"

def probe(addr):
    try:
        route = subprocess.run(
            ["ip", "-6", "route", "get", target, "from", addr],
            capture_output=True, text=True, timeout=2, check=False)
    except subprocess.TimeoutExpired:
        return False, "路由查询超时"
    if route.returncode != 0 or "unreachable" in route.stdout.lower():
        return False, "没有可用 IPv6 路由"
    try:
        result = subprocess.run(
            ["curl", "-6fsS", "--interface", addr,
             "--connect-timeout", str(connect_timeout),
             "--max-time", str(probe_timeout), "--retry", "0",
             "https://api64.ipify.org"],
            capture_output=True, text=True, timeout=probe_timeout + 1,
            check=False)
    except subprocess.TimeoutExpired:
        return False, "公网出口检测超时"
    if result.returncode != 0:
        return False, "公网出口连接失败"
    try:
        observed = ipaddress.ip_address(result.stdout.strip())
        expected = ipaddress.ip_address(addr)
    except ValueError:
        return False, "公网出口返回无效地址"
    if observed != expected:
        return False, "公网出口地址不匹配"
    return True, ""

executor = concurrent.futures.ThreadPoolExecutor(max_workers=jobs)
future_to_addr = {executor.submit(probe, addr): addr for addr in addresses}
pending = set(future_to_addr)
results = {}
deadline = time.monotonic() + total_timeout
completed = 0
timed_out = False
while pending:
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        timed_out = True
        break
    done, pending = concurrent.futures.wait(
        pending, timeout=remaining,
        return_when=concurrent.futures.FIRST_COMPLETED)
    if not done:
        timed_out = True
        break
    for future in done:
        addr = future_to_addr[future]
        try:
            results[addr] = future.result()
        except Exception:
            results[addr] = (False, "检测进程异常")
        completed += 1
    good = sum(1 for ok, _ in results.values() if ok)
    print(f"[XrayH-batch] IPv6 探测进度：{completed}/{len(addresses)}（成功 {good}，失败 {completed-good}）",
          file=sys.stderr, flush=True)

if timed_out:
    for future in pending:
        addr = future_to_addr[future]
        results[addr] = (False, "达到本轮总检测等待上限")
        future.cancel()
    executor.shutdown(wait=False, cancel_futures=True)
else:
    executor.shutdown(wait=True)

for addr in addresses:
    ok, reason = results.get(addr, (False, "未完成检测"))
    if ok:
        print(f"OK\\t{addr}")
    else:
        print(f"FAIL\\t{addr}\\t{reason}")
PY
)" || die "IPv6 并发检测器执行失败"
 while IFS=
scan(){
 discover_ipv6
 log "网卡发现公网 IPv6：${#CANDIDATES[@]} 个"
 validate_egress_pool
 printf '\n%-5s %-40s %-8s %-8s %s\n' "序号" "IPv6 出口" "协议" "端口" "客户端入口"
 local i=0 addr port
 for addr in "${VALIDATED[@]}"; do
    local proto_index=0 proto
    for proto in "${VALID_PROTOCOLS[@]}"; do
      port=$((10#$PORT_BASE+i* ${#VALID_PROTOCOLS[@]} + proto_index))
      printf '%-5s %-40s %-8s %-8s %s:%s\n' $((i* ${#VALID_PROTOCOLS[@]}+proto_index+1)) "$addr" "$proto" "$port" "$PUBLIC_IPV4" "$port"
      ((proto_index+=1))
    done
    ((i+=1))
 done
}
generate_config(){
 (("${#VALID_PROTOCOLS[@]}" > 0)) || validate_protocols
 python3 - "$CONFIG_FILE" "$LISTEN_IPV4" "$PORT_BASE" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$USERNAME" "$PASSWORD" "$UUID" "$EGRESS_STRATEGY" "$LOG_DIR" "${VALIDATED[@]}" <<'PY'
import json,sys
path,listen,base,protocols,user,password,vmess_uuid,strategy,log_dir,*addresses=sys.argv[1:]
base=int(base); protocols=protocols.split(',')
inbounds=[]; outbounds=[]; rules=[]; state=[]; index=0
for addr in addresses:
  for proto in protocols:
    index+=1; port=base+index-1
    tag=f"ipv4-in-{index}"; out=f"ipv6-out-{index}"
    if proto=='socks':
      settings={"auth":"password","accounts":[{"user":user,"pass":password}],"udp":False}; stream={}
    elif proto=='http':
      settings={"accounts":[{"user":user,"pass":password}]}; stream={}
    elif proto=='vmess':
      settings={"clients":[{"id":vmess_uuid,"alterId":0}]}; stream={"network":"tcp"}
    else: raise SystemExit(f"unsupported protocol: {proto}")
    inbound={"listen":listen,"port":port,"protocol":proto,"tag":tag,"settings":settings}
    if stream: inbound["streamSettings"]=stream
    inbounds.append(inbound)
    outbounds.append({"protocol":"freedom","tag":out,"sendThrough":addr,
                      "streamSettings":{"sockopt":{"domainStrategy":strategy}}})
    rules.append({"type":"field","inboundTag":[tag],"outboundTag":out})
    state.append({"index":index,"ipv6":addr,"port":port,"protocol":proto})
config={"log":{"loglevel":"warning","access":f"{log_dir}/access.log",
               "error":f"{log_dir}/error.log"},
        "inbounds":inbounds,"outbounds":outbounds,"routing":{"rules":rules}}
with open(path,"w",encoding="utf-8") as f: json.dump(config,f,ensure_ascii=False,indent=2)
with open(path+".instances","w",encoding="utf-8") as f:
    for x in state: f.write(f'{x["index"]}\t{x["ipv6"]}\t{x["port"]}\t{x["protocol"]}\n')
PY
}
generate_client_configs(){
 (("${#VALID_PROTOCOLS[@]}" > 0)) || validate_protocols
 local output_dir="$1"
 python3 - "$output_dir" "$PUBLIC_IPV4" "$PORT_BASE" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$USERNAME" "$PASSWORD" "$UUID" "${#VALIDATED[@]}" <<'PY'
import json,os,sys
out_dir,server,base,protocols,user,password,vmess_uuid,count=sys.argv[1:]
base=int(base); protocols=protocols.split(','); count=int(count)
os.makedirs(out_dir,mode=0o700,exist_ok=True)
def make_outbound(proto,port,index):
    tag=f"proxy-out-{index}"
    if proto in ('socks','http'):
        return {"protocol":proto,"tag":tag,"settings":{"servers":[
            {"address":server,"port":port,"users":[{"user":user,"pass":password}]}]}}
    if proto=='vmess':
        return {"protocol":"vmess","tag":tag,"settings":{"vnext":[
            {"address":server,"port":port,"users":[{"id":vmess_uuid,"alterId":0,"security":"auto"}]}]},
            "streamSettings":{"network":"tcp"}}
    raise ValueError(proto)
all_inbounds=[]; all_outbounds=[]; all_rules=[]; index=0
for addr_index in range(count):
  for proto in protocols:
    index+=1; port=base+index-1; local_port=10799+index
    tag=f"proxy-out-{index}"; inbound_tag=f"local-socks-{index}"
    client={"log":{"loglevel":"warning"},
      "inbounds":[{"listen":"127.0.0.1","port":local_port,"protocol":"socks",
        "settings":{"auth":"noauth","udp":True},"tag":inbound_tag}],
      "outbounds":[make_outbound(proto,port,index),{"protocol":"freedom","tag":"direct"}],
      "routing":{"rules":[{"type":"field","inboundTag":[inbound_tag],"outboundTag":tag}]}}
    path=os.path.join(out_dir,"client-%03d.json"%index)
    with open(path,"w",encoding="utf-8") as f: json.dump(client,f,ensure_ascii=False,indent=2)
    os.chmod(path,0o600)
    all_inbounds.extend(client["inbounds"]); all_outbounds.append(client["outbounds"][0])
    all_rules.extend(client["routing"]["rules"])
combined={"log":{"loglevel":"warning"},"inbounds":all_inbounds,
          "outbounds":all_outbounds+[{"protocol":"freedom","tag":"direct"}],
          "routing":{"rules":all_rules}}
combined_path=os.path.join(out_dir,"client-all.json")
with open(combined_path,"w",encoding="utf-8") as f: json.dump(combined,f,ensure_ascii=False,indent=2)
os.chmod(combined_path,0o600)
PY
}
preflight_install(){
 need_root
 deps
 resolve_xray
validate_protocols
 valid_port "$PORT_BASE" || die "PORT_BASE 必须在 1024-65535"
 [[ "$EGRESS_STRATEGY" == ForceIPv6 || "$EGRESS_STRATEGY" == UseIPv6 ]] || die "EGRESS_STRATEGY 无效"
 [[ "$MAX_INSTANCES" =~ ^[1-9][0-9]*$ ]] || die "MAX_INSTANCES 必须为正整数"
 if [[ -z "$PUBLIC_IPV4" ]]; then PUBLIC_IPV4="$(discover_public_ipv4 || true)"; fi
 is_global4 "$PUBLIC_IPV4" || die "无法确定公网 IPv4；请设置 PUBLIC_IPV4"
 if [[ -z "$LISTEN_IPV4" ]]; then
   LISTEN_IPV4="$(ip -o -4 addr show scope global | awk 'NR==1{split($4,a,"/");print a[1]}')"
 fi
 [[ -n "$LISTEN_IPV4" ]] || die "无法确定本机 IPv4；NAT 环境请设置 LISTEN_IPV4"
 ip -o -4 addr show | awk '{split($4,a,"/");print a[1]}' | grep -Fxq "$LISTEN_IPV4" || die "LISTEN_IPV4 不是本机地址"
 [[ -n "$USERNAME" ]] || USERNAME="xrayh$(python3 -c 'import secrets;print(secrets.token_hex(4))')"
[[ -n "$PASSWORD" ]] || PASSWORD="$(python3 -c 'import secrets;print(secrets.token_urlsafe(24))')"
 [[ -n "$UUID" ]] || UUID="$(python3 -c 'import uuid;print(uuid.uuid4())')"
}
discover_pool(){
 discover_ipv6
 log "开始验证每个 IPv6 的独立出口"
 validate_egress_pool
 (( 10#$PORT_BASE + ${#VALIDATED[@]} * ${#VALID_PROTOCOLS[@]} - 1 <= 65535 )) || die "IPv6 与协议组合数量超出 TCP 端口范围"
}
snapshot_deployment(){
 local backup_dir="$1"
 [[ -f "$CONFIG_DIR/config.json" ]] && cp -a "$CONFIG_DIR/config.json" "$backup_dir/config.json"
 [[ -d "$CLIENT_CONFIG_DIR" ]] && cp -a "$CLIENT_CONFIG_DIR" "$backup_dir/clients"
 [[ -f "$STATE_FILE" ]] && cp -a "$STATE_FILE" "$backup_dir/instances.tsv"
 [[ -f "$SERVICE_FILE" ]] && cp -a "$SERVICE_FILE" "$backup_dir/service"
}
restore_deployment(){
 local backup_dir="$1" had_unit="$2"
 systemctl stop xrayH-ipv6-batch.service >/dev/null 2>&1 || true
 if [[ -f "$backup_dir/config.json" ]]; then cp -a "$backup_dir/config.json" "$CONFIG_DIR/config.json"; else rm -f "$CONFIG_DIR/config.json"; fi
 rm -rf "$CLIENT_CONFIG_DIR"
 [[ -d "$backup_dir/clients" ]] && cp -a "$backup_dir/clients" "$CLIENT_CONFIG_DIR"
 if [[ -f "$backup_dir/instances.tsv" ]]; then cp -a "$backup_dir/instances.tsv" "$STATE_FILE"; else rm -f "$STATE_FILE"; fi
 if [[ -f "$backup_dir/service" ]]; then cp -a "$backup_dir/service" "$SERVICE_FILE"; else rm -f "$SERVICE_FILE"; fi
 systemctl daemon-reload || true
 if (( had_unit )); then
   if (( OLD_ENABLED )); then systemctl enable xrayH-ipv6-batch.service >/dev/null 2>&1 || true
   else systemctl disable xrayH-ipv6-batch.service >/dev/null 2>&1 || true; fi
   if (( OLD_ACTIVE )); then systemctl restart xrayH-ipv6-batch.service || true
   else systemctl stop xrayH-ipv6-batch.service >/dev/null 2>&1 || true; fi
 else systemctl disable xrayH-ipv6-batch.service >/dev/null 2>&1 || true; fi
}
activate_deployment(){
 local stage_dir="$1" config_tmp="$CONFIG_DIR/.config.new.${BASHPID}" state_tmp="$CONFIG_DIR/.instances.new.${BASHPID}" unit_tmp="$SERVICE_FILE.tmp.${BASHPID}" clients_tmp="$CONFIG_DIR/.clients.new.${BASHPID}"
 install -o root -g nogroup -m 0640 "$stage_dir/config.json" "$config_tmp" || return 1
 install -o root -g root -m 0600 "$stage_dir/config.json.instances" "$state_tmp" || return 1
 install -d -o root -g root -m 0700 "$clients_tmp" || return 1
 cp -a "$stage_dir/clients/." "$clients_tmp/" || return 1
 chmod 0700 "$clients_tmp" || return 1
 cat > "$unit_tmp" <<UNIT || return 1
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
 chmod 0644 "$unit_tmp" || return 1
 mv -f "$config_tmp" "$CONFIG_DIR/config.json" || return 1
 mv -f "$state_tmp" "$STATE_FILE" || return 1
 rm -rf "$CLIENT_CONFIG_DIR.old.${BASHPID}"
 if [[ -d "$CLIENT_CONFIG_DIR" ]]; then mv "$CLIENT_CONFIG_DIR" "$CLIENT_CONFIG_DIR.old.${BASHPID}" || return 1; fi
 mv "$clients_tmp" "$CLIENT_CONFIG_DIR" || return 1
 rm -rf "$CLIENT_CONFIG_DIR.old.${BASHPID}"
 mv -f "$unit_tmp" "$SERVICE_FILE" || return 1
 systemctl daemon-reload || return 1
 systemctl enable xrayH-ipv6-batch.service || return 1
 systemctl restart xrayH-ipv6-batch.service || return 1
 systemctl is-active --quiet xrayH-ipv6-batch.service || return 1
 "$XRAY_BIN" run -test -config "$CONFIG_DIR/config.json" || return 1
}
show_plan(){
  local i=0 addr port proto proto_index
  printf '公网 IPv4：%s\n协议：%s\n实例数量：%s\n客户端配置目录：%s\n整合客户端配置：%s/client-all.json\n' "$PUBLIC_IPV4" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$((${#VALIDATED[@]} * ${#VALID_PROTOCOLS[@]}))" "$CLIENT_CONFIG_DIR" "$CLIENT_CONFIG_DIR"
  printf '%-5s %-40s %-8s %-8s %s\n' "序号" "IPv6 出口" "协议" "端口" "客户端入口"
  for addr in "${VALIDATED[@]}"; do
    proto_index=0
    for proto in "${VALID_PROTOCOLS[@]}"; do
      port=$((10#$PORT_BASE+i* ${#VALID_PROTOCOLS[@]} + proto_index))
      printf '%-5s %-40s %-8s %-8s %s:%s\n' "$((i* ${#VALID_PROTOCOLS[@]}+proto_index+1))" "$addr" "$proto" "$port" "$PUBLIC_IPV4" "$port"
      ((proto_index+=1))
    done
    ((i+=1))
  done
}

install_all(){
 need_root
 deps
 resolve_xray
 preflight_install
 log "安全提示：SOCKS/HTTP 入站使用账号密码认证，VMess 使用 UUID 认证；这些认证均不提供传输加密，建议在主机防火墙和云安全组限制可信客户端来源 IP。安装器不会修改现有防火墙规则。"
 discover_pool
 log "生成部署计划"
 show_plan
 install -d -o root -g nogroup -m 0750 "$CONFIG_DIR"
 install -d -o nobody -g nogroup -m 0750 "$LOG_DIR"
 touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
 chown nobody:nogroup "$LOG_DIR"/*.log
 chmod 0640 "$LOG_DIR"/*.log
 local oldunit="$SERVICE_FILE"
 # EXIT traps run after function-local variables have gone out of scope under set -u.
 # Keep cleanup/rollback paths in globals so every failure path can safely restore state.
 DEPLOY_STAGE_DIR="$(mktemp -d "$CONFIG_DIR/.stage.XXXXXX")"
 DEPLOY_BACKUP_DIR="$(mktemp -d "$CONFIG_DIR/.backup.XXXXXX")"
 DEPLOY_HAD_UNIT=0
 SNAPSHOT_READY=0
 trap 'rc=$?; if (( rc != 0 && SNAPSHOT_READY == 1 )); then restore_deployment "$DEPLOY_BACKUP_DIR" "$DEPLOY_HAD_UNIT"; fi; rm -rf "$DEPLOY_STAGE_DIR" "$DEPLOY_BACKUP_DIR"; exit "$rc"' EXIT
 CONFIG_FILE="$DEPLOY_STAGE_DIR/config.json"
 generate_config
 generate_client_configs "$DEPLOY_STAGE_DIR/clients"
 "$XRAY_BIN" run -test -config "$CONFIG_FILE" || die "Xray 服务端配置校验失败；现有服务未变更"
 # Validate the combined client configuration with the same Xray core before activation.
 "$XRAY_BIN" run -test -config "$DEPLOY_STAGE_DIR/clients/client-all.json" || die "Xray 整合客户端配置校验失败；现有服务未变更"
 snapshot_deployment "$DEPLOY_BACKUP_DIR"
 SNAPSHOT_READY=1
 [[ -f "$oldunit" ]] && DEPLOY_HAD_UNIT=1
 systemctl is-enabled --quiet xrayH-ipv6-batch.service && OLD_ENABLED=1 || true
 systemctl is-active --quiet xrayH-ipv6-batch.service && OLD_ACTIVE=1 || true
 activate_deployment "$DEPLOY_STAGE_DIR" || die "部署或健康检查失败；正在回滚配置、客户端文件、状态文件和 systemd unit"
 trap - EXIT
 rm -rf "$DEPLOY_STAGE_DIR" "$DEPLOY_BACKUP_DIR"
 CONFIG_FILE="$CONFIG_DIR/config.json"
 local i=0 addr port proto
 printf '\n部署完成：\n'
 printf '公网 IPv4 入口：%s\n协议：%s\nSOCKS/HTTP 账号：%s\nSOCKS/HTTP 密码：%s\nVMess UUID：%s\n客户端配置目录：%s\n整合客户端配置：%s/client-all.json\n' "$PUBLIC_IPV4" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$USERNAME" "$PASSWORD" "$UUID" "$CLIENT_CONFIG_DIR" "$CLIENT_CONFIG_DIR"
 printf '%-5s %-40s %-8s %-8s %s\n' "序号" "IPv6 出口" "协议" "端口" "代理入口"
 while IFS=$'\t' read -r i addr port proto; do
   printf '%-5s %-40s %-8s %-8s %s:%s  客户端配置：%s/client-%03d.json\n' "$i" "$addr" "$proto" "$port" "$PUBLIC_IPV4" "$port" "$CLIENT_CONFIG_DIR" "$i"
 done < "$STATE_FILE"
 log "部署及服务健康检查通过；已启用开机启动"
}
status(){
 if [[ -f "$STATE_FILE" ]]; then
   printf 'IPv4 入口配置及 IPv6 分配：\n'
   while IFS=$'\t' read -r i addr port proto; do printf '%s  %s  protocol=%s  port=%s\n' "$i" "$addr" "$proto" "$port"; done < "$STATE_FILE"
   [[ ! -f "$CLIENT_CONFIG_DIR/client-all.json" ]] || printf '整合客户端配置：%s/client-all.json\n' "$CLIENT_CONFIG_DIR"
 else log "尚无部署状态文件"; fi
 systemctl --no-pager --full status xrayH-ipv6-batch.service 2>&1 | sed -n '1,18p' || true
}
if [[ "${XRAYH_BATCH_LIBRARY_ONLY:-0}" != 1 ]]; then
case "${1:---install}" in
 --help|-h) usage ;;
 --version|-v) echo "$VERSION" ;;
 --scan) need_root; deps; validate_protocols; [[ -n "$PUBLIC_IPV4" ]] || PUBLIC_IPV4="$(discover_public_ipv4 || true)"; is_global4 "$PUBLIC_IPV4" || die "无法自动确定公网 IPv4，请设置 PUBLIC_IPV4"; valid_port "$PORT_BASE" || die "PORT_BASE 无效"; scan ;;
 --install) install_all ;;
 --status) status ;;
 *) usage; die "未知参数：$1" ;;
esac
fi
\\t' read -r status addr reason; do
   [[ -n "$addr" ]] || continue
   if [[ "$status" == OK ]]; then
     VALIDATED+=("$addr")
     log "IPv6 可用：$addr"
   else
     log "跳过 $addr：${reason:-检测失败}"
   fi
 done <<< "$probe_output"
 if (("${#VALIDATED[@]}" > MAX_INSTANCES)); then
   VALIDATED=("${VALIDATED[@]:0:MAX_INSTANCES}")
   log "达到 MAX_INSTANCES=$MAX_INSTANCES 上限"
 fi
 (( ${#VALIDATED[@]} > 0 )) || die "没有通过路由及真实公网出口验证的 IPv6 地址"
 (( 10#$PORT_BASE + ${#VALIDATED[@]} * ${#VALID_PROTOCOLS[@]} - 1 <= 65535 )) || die "IPv6 与协议组合数量超出 TCP 端口范围"
}
scan(){
 discover_ipv6
 log "网卡发现公网 IPv6：${#CANDIDATES[@]} 个"
 validate_egress_pool
 printf '\n%-5s %-40s %-8s %-8s %s\n' "序号" "IPv6 出口" "协议" "端口" "客户端入口"
 local i=0 addr port
 for addr in "${VALIDATED[@]}"; do
    local proto_index=0 proto
    for proto in "${VALID_PROTOCOLS[@]}"; do
      port=$((10#$PORT_BASE+i* ${#VALID_PROTOCOLS[@]} + proto_index))
      printf '%-5s %-40s %-8s %-8s %s:%s\n' $((i* ${#VALID_PROTOCOLS[@]}+proto_index+1)) "$addr" "$proto" "$port" "$PUBLIC_IPV4" "$port"
      ((proto_index+=1))
    done
    ((i+=1))
 done
}
generate_config(){
 (("${#VALID_PROTOCOLS[@]}" > 0)) || validate_protocols
 python3 - "$CONFIG_FILE" "$LISTEN_IPV4" "$PORT_BASE" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$USERNAME" "$PASSWORD" "$UUID" "$EGRESS_STRATEGY" "$LOG_DIR" "${VALIDATED[@]}" <<'PY'
import json,sys
path,listen,base,protocols,user,password,vmess_uuid,strategy,log_dir,*addresses=sys.argv[1:]
base=int(base); protocols=protocols.split(',')
inbounds=[]; outbounds=[]; rules=[]; state=[]; index=0
for addr in addresses:
  for proto in protocols:
    index+=1; port=base+index-1
    tag=f"ipv4-in-{index}"; out=f"ipv6-out-{index}"
    if proto=='socks':
      settings={"auth":"password","accounts":[{"user":user,"pass":password}],"udp":False}; stream={}
    elif proto=='http':
      settings={"accounts":[{"user":user,"pass":password}]}; stream={}
    elif proto=='vmess':
      settings={"clients":[{"id":vmess_uuid,"alterId":0}]}; stream={"network":"tcp"}
    else: raise SystemExit(f"unsupported protocol: {proto}")
    inbound={"listen":listen,"port":port,"protocol":proto,"tag":tag,"settings":settings}
    if stream: inbound["streamSettings"]=stream
    inbounds.append(inbound)
    outbounds.append({"protocol":"freedom","tag":out,"sendThrough":addr,
                      "streamSettings":{"sockopt":{"domainStrategy":strategy}}})
    rules.append({"type":"field","inboundTag":[tag],"outboundTag":out})
    state.append({"index":index,"ipv6":addr,"port":port,"protocol":proto})
config={"log":{"loglevel":"warning","access":f"{log_dir}/access.log",
               "error":f"{log_dir}/error.log"},
        "inbounds":inbounds,"outbounds":outbounds,"routing":{"rules":rules}}
with open(path,"w",encoding="utf-8") as f: json.dump(config,f,ensure_ascii=False,indent=2)
with open(path+".instances","w",encoding="utf-8") as f:
    for x in state: f.write(f'{x["index"]}\t{x["ipv6"]}\t{x["port"]}\t{x["protocol"]}\n')
PY
}
generate_client_configs(){
 (("${#VALID_PROTOCOLS[@]}" > 0)) || validate_protocols
 local output_dir="$1"
 python3 - "$output_dir" "$PUBLIC_IPV4" "$PORT_BASE" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$USERNAME" "$PASSWORD" "$UUID" "${#VALIDATED[@]}" <<'PY'
import json,os,sys
out_dir,server,base,protocols,user,password,vmess_uuid,count=sys.argv[1:]
base=int(base); protocols=protocols.split(','); count=int(count)
os.makedirs(out_dir,mode=0o700,exist_ok=True)
def make_outbound(proto,port,index):
    tag=f"proxy-out-{index}"
    if proto in ('socks','http'):
        return {"protocol":proto,"tag":tag,"settings":{"servers":[
            {"address":server,"port":port,"users":[{"user":user,"pass":password}]}]}}
    if proto=='vmess':
        return {"protocol":"vmess","tag":tag,"settings":{"vnext":[
            {"address":server,"port":port,"users":[{"id":vmess_uuid,"alterId":0,"security":"auto"}]}]},
            "streamSettings":{"network":"tcp"}}
    raise ValueError(proto)
all_inbounds=[]; all_outbounds=[]; all_rules=[]; index=0
for addr_index in range(count):
  for proto in protocols:
    index+=1; port=base+index-1; local_port=10799+index
    tag=f"proxy-out-{index}"; inbound_tag=f"local-socks-{index}"
    client={"log":{"loglevel":"warning"},
      "inbounds":[{"listen":"127.0.0.1","port":local_port,"protocol":"socks",
        "settings":{"auth":"noauth","udp":True},"tag":inbound_tag}],
      "outbounds":[make_outbound(proto,port,index),{"protocol":"freedom","tag":"direct"}],
      "routing":{"rules":[{"type":"field","inboundTag":[inbound_tag],"outboundTag":tag}]}}
    path=os.path.join(out_dir,"client-%03d.json"%index)
    with open(path,"w",encoding="utf-8") as f: json.dump(client,f,ensure_ascii=False,indent=2)
    os.chmod(path,0o600)
    all_inbounds.extend(client["inbounds"]); all_outbounds.append(client["outbounds"][0])
    all_rules.extend(client["routing"]["rules"])
combined={"log":{"loglevel":"warning"},"inbounds":all_inbounds,
          "outbounds":all_outbounds+[{"protocol":"freedom","tag":"direct"}],
          "routing":{"rules":all_rules}}
combined_path=os.path.join(out_dir,"client-all.json")
with open(combined_path,"w",encoding="utf-8") as f: json.dump(combined,f,ensure_ascii=False,indent=2)
os.chmod(combined_path,0o600)
PY
}
preflight_install(){
 need_root
 deps
 resolve_xray
validate_protocols
 valid_port "$PORT_BASE" || die "PORT_BASE 必须在 1024-65535"
 [[ "$EGRESS_STRATEGY" == ForceIPv6 || "$EGRESS_STRATEGY" == UseIPv6 ]] || die "EGRESS_STRATEGY 无效"
 [[ "$MAX_INSTANCES" =~ ^[1-9][0-9]*$ ]] || die "MAX_INSTANCES 必须为正整数"
 if [[ -z "$PUBLIC_IPV4" ]]; then PUBLIC_IPV4="$(discover_public_ipv4 || true)"; fi
 is_global4 "$PUBLIC_IPV4" || die "无法确定公网 IPv4；请设置 PUBLIC_IPV4"
 if [[ -z "$LISTEN_IPV4" ]]; then
   LISTEN_IPV4="$(ip -o -4 addr show scope global | awk 'NR==1{split($4,a,"/");print a[1]}')"
 fi
 [[ -n "$LISTEN_IPV4" ]] || die "无法确定本机 IPv4；NAT 环境请设置 LISTEN_IPV4"
 ip -o -4 addr show | awk '{split($4,a,"/");print a[1]}' | grep -Fxq "$LISTEN_IPV4" || die "LISTEN_IPV4 不是本机地址"
 [[ -n "$USERNAME" ]] || USERNAME="xrayh$(python3 -c 'import secrets;print(secrets.token_hex(4))')"
[[ -n "$PASSWORD" ]] || PASSWORD="$(python3 -c 'import secrets;print(secrets.token_urlsafe(24))')"
 [[ -n "$UUID" ]] || UUID="$(python3 -c 'import uuid;print(uuid.uuid4())')"
}
discover_pool(){
 discover_ipv6
 log "开始验证每个 IPv6 的独立出口"
 validate_egress_pool
 (( 10#$PORT_BASE + ${#VALIDATED[@]} * ${#VALID_PROTOCOLS[@]} - 1 <= 65535 )) || die "IPv6 与协议组合数量超出 TCP 端口范围"
}
snapshot_deployment(){
 local backup_dir="$1"
 [[ -f "$CONFIG_DIR/config.json" ]] && cp -a "$CONFIG_DIR/config.json" "$backup_dir/config.json"
 [[ -d "$CLIENT_CONFIG_DIR" ]] && cp -a "$CLIENT_CONFIG_DIR" "$backup_dir/clients"
 [[ -f "$STATE_FILE" ]] && cp -a "$STATE_FILE" "$backup_dir/instances.tsv"
 [[ -f "$SERVICE_FILE" ]] && cp -a "$SERVICE_FILE" "$backup_dir/service"
}
restore_deployment(){
 local backup_dir="$1" had_unit="$2"
 systemctl stop xrayH-ipv6-batch.service >/dev/null 2>&1 || true
 if [[ -f "$backup_dir/config.json" ]]; then cp -a "$backup_dir/config.json" "$CONFIG_DIR/config.json"; else rm -f "$CONFIG_DIR/config.json"; fi
 rm -rf "$CLIENT_CONFIG_DIR"
 [[ -d "$backup_dir/clients" ]] && cp -a "$backup_dir/clients" "$CLIENT_CONFIG_DIR"
 if [[ -f "$backup_dir/instances.tsv" ]]; then cp -a "$backup_dir/instances.tsv" "$STATE_FILE"; else rm -f "$STATE_FILE"; fi
 if [[ -f "$backup_dir/service" ]]; then cp -a "$backup_dir/service" "$SERVICE_FILE"; else rm -f "$SERVICE_FILE"; fi
 systemctl daemon-reload || true
 if (( had_unit )); then
   if (( OLD_ENABLED )); then systemctl enable xrayH-ipv6-batch.service >/dev/null 2>&1 || true
   else systemctl disable xrayH-ipv6-batch.service >/dev/null 2>&1 || true; fi
   if (( OLD_ACTIVE )); then systemctl restart xrayH-ipv6-batch.service || true
   else systemctl stop xrayH-ipv6-batch.service >/dev/null 2>&1 || true; fi
 else systemctl disable xrayH-ipv6-batch.service >/dev/null 2>&1 || true; fi
}
activate_deployment(){
 local stage_dir="$1" config_tmp="$CONFIG_DIR/.config.new.${BASHPID}" state_tmp="$CONFIG_DIR/.instances.new.${BASHPID}" unit_tmp="$SERVICE_FILE.tmp.${BASHPID}" clients_tmp="$CONFIG_DIR/.clients.new.${BASHPID}"
 install -o root -g nogroup -m 0640 "$stage_dir/config.json" "$config_tmp" || return 1
 install -o root -g root -m 0600 "$stage_dir/config.json.instances" "$state_tmp" || return 1
 install -d -o root -g root -m 0700 "$clients_tmp" || return 1
 cp -a "$stage_dir/clients/." "$clients_tmp/" || return 1
 chmod 0700 "$clients_tmp" || return 1
 cat > "$unit_tmp" <<UNIT || return 1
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
 chmod 0644 "$unit_tmp" || return 1
 mv -f "$config_tmp" "$CONFIG_DIR/config.json" || return 1
 mv -f "$state_tmp" "$STATE_FILE" || return 1
 rm -rf "$CLIENT_CONFIG_DIR.old.${BASHPID}"
 if [[ -d "$CLIENT_CONFIG_DIR" ]]; then mv "$CLIENT_CONFIG_DIR" "$CLIENT_CONFIG_DIR.old.${BASHPID}" || return 1; fi
 mv "$clients_tmp" "$CLIENT_CONFIG_DIR" || return 1
 rm -rf "$CLIENT_CONFIG_DIR.old.${BASHPID}"
 mv -f "$unit_tmp" "$SERVICE_FILE" || return 1
 systemctl daemon-reload || return 1
 systemctl enable xrayH-ipv6-batch.service || return 1
 systemctl restart xrayH-ipv6-batch.service || return 1
 systemctl is-active --quiet xrayH-ipv6-batch.service || return 1
 "$XRAY_BIN" run -test -config "$CONFIG_DIR/config.json" || return 1
}
show_plan(){
  local i=0 addr port proto proto_index
  printf '公网 IPv4：%s\n协议：%s\n实例数量：%s\n客户端配置目录：%s\n整合客户端配置：%s/client-all.json\n' "$PUBLIC_IPV4" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$((${#VALIDATED[@]} * ${#VALID_PROTOCOLS[@]}))" "$CLIENT_CONFIG_DIR" "$CLIENT_CONFIG_DIR"
  printf '%-5s %-40s %-8s %-8s %s\n' "序号" "IPv6 出口" "协议" "端口" "客户端入口"
  for addr in "${VALIDATED[@]}"; do
    proto_index=0
    for proto in "${VALID_PROTOCOLS[@]}"; do
      port=$((10#$PORT_BASE+i* ${#VALID_PROTOCOLS[@]} + proto_index))
      printf '%-5s %-40s %-8s %-8s %s:%s\n' "$((i* ${#VALID_PROTOCOLS[@]}+proto_index+1))" "$addr" "$proto" "$port" "$PUBLIC_IPV4" "$port"
      ((proto_index+=1))
    done
    ((i+=1))
  done
}

install_all(){
 need_root
 deps
 resolve_xray
 preflight_install
 log "安全提示：SOCKS/HTTP 入站使用账号密码认证，VMess 使用 UUID 认证；这些认证均不提供传输加密，建议在主机防火墙和云安全组限制可信客户端来源 IP。安装器不会修改现有防火墙规则。"
 discover_pool
 log "生成部署计划"
 show_plan
 install -d -o root -g nogroup -m 0750 "$CONFIG_DIR"
 install -d -o nobody -g nogroup -m 0750 "$LOG_DIR"
 touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
 chown nobody:nogroup "$LOG_DIR"/*.log
 chmod 0640 "$LOG_DIR"/*.log
 local oldunit="$SERVICE_FILE"
 # EXIT traps run after function-local variables have gone out of scope under set -u.
 # Keep cleanup/rollback paths in globals so every failure path can safely restore state.
 DEPLOY_STAGE_DIR="$(mktemp -d "$CONFIG_DIR/.stage.XXXXXX")"
 DEPLOY_BACKUP_DIR="$(mktemp -d "$CONFIG_DIR/.backup.XXXXXX")"
 DEPLOY_HAD_UNIT=0
 SNAPSHOT_READY=0
 trap 'rc=$?; if (( rc != 0 && SNAPSHOT_READY == 1 )); then restore_deployment "$DEPLOY_BACKUP_DIR" "$DEPLOY_HAD_UNIT"; fi; rm -rf "$DEPLOY_STAGE_DIR" "$DEPLOY_BACKUP_DIR"; exit "$rc"' EXIT
 CONFIG_FILE="$DEPLOY_STAGE_DIR/config.json"
 generate_config
 generate_client_configs "$DEPLOY_STAGE_DIR/clients"
 "$XRAY_BIN" run -test -config "$CONFIG_FILE" || die "Xray 服务端配置校验失败；现有服务未变更"
 # Validate the combined client configuration with the same Xray core before activation.
 "$XRAY_BIN" run -test -config "$DEPLOY_STAGE_DIR/clients/client-all.json" || die "Xray 整合客户端配置校验失败；现有服务未变更"
 snapshot_deployment "$DEPLOY_BACKUP_DIR"
 SNAPSHOT_READY=1
 [[ -f "$oldunit" ]] && DEPLOY_HAD_UNIT=1
 systemctl is-enabled --quiet xrayH-ipv6-batch.service && OLD_ENABLED=1 || true
 systemctl is-active --quiet xrayH-ipv6-batch.service && OLD_ACTIVE=1 || true
 activate_deployment "$DEPLOY_STAGE_DIR" || die "部署或健康检查失败；正在回滚配置、客户端文件、状态文件和 systemd unit"
 trap - EXIT
 rm -rf "$DEPLOY_STAGE_DIR" "$DEPLOY_BACKUP_DIR"
 CONFIG_FILE="$CONFIG_DIR/config.json"
 local i=0 addr port proto
 printf '\n部署完成：\n'
 printf '公网 IPv4 入口：%s\n协议：%s\nSOCKS/HTTP 账号：%s\nSOCKS/HTTP 密码：%s\nVMess UUID：%s\n客户端配置目录：%s\n整合客户端配置：%s/client-all.json\n' "$PUBLIC_IPV4" "$(IFS=,; printf '%s' "${VALID_PROTOCOLS[*]}")" "$USERNAME" "$PASSWORD" "$UUID" "$CLIENT_CONFIG_DIR" "$CLIENT_CONFIG_DIR"
 printf '%-5s %-40s %-8s %-8s %s\n' "序号" "IPv6 出口" "协议" "端口" "代理入口"
 while IFS=$'\t' read -r i addr port proto; do
   printf '%-5s %-40s %-8s %-8s %s:%s  客户端配置：%s/client-%03d.json\n' "$i" "$addr" "$proto" "$port" "$PUBLIC_IPV4" "$port" "$CLIENT_CONFIG_DIR" "$i"
 done < "$STATE_FILE"
 log "部署及服务健康检查通过；已启用开机启动"
}
status(){
 if [[ -f "$STATE_FILE" ]]; then
   printf 'IPv4 入口配置及 IPv6 分配：\n'
   while IFS=$'\t' read -r i addr port proto; do printf '%s  %s  protocol=%s  port=%s\n' "$i" "$addr" "$proto" "$port"; done < "$STATE_FILE"
   [[ ! -f "$CLIENT_CONFIG_DIR/client-all.json" ]] || printf '整合客户端配置：%s/client-all.json\n' "$CLIENT_CONFIG_DIR"
 else log "尚无部署状态文件"; fi
 systemctl --no-pager --full status xrayH-ipv6-batch.service 2>&1 | sed -n '1,18p' || true
}
if [[ "${XRAYH_BATCH_LIBRARY_ONLY:-0}" != 1 ]]; then
case "${1:---install}" in
 --help|-h) usage ;;
 --version|-v) echo "$VERSION" ;;
 --scan) need_root; deps; validate_protocols; [[ -n "$PUBLIC_IPV4" ]] || PUBLIC_IPV4="$(discover_public_ipv4 || true)"; is_global4 "$PUBLIC_IPV4" || die "无法自动确定公网 IPv4，请设置 PUBLIC_IPV4"; valid_port "$PORT_BASE" || die "PORT_BASE 无效"; scan ;;
 --install) install_all ;;
 --status) status ;;
 *) usage; die "未知参数：$1" ;;
esac
fi
