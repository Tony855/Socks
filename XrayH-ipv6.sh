#!/usr/bin/env bash
# XrayH: public IPv4 inbound, direct IPv6 egress. Independent of legacy scripts.
# Version: 1.4.7
set -Eeuo pipefail
SCRIPT_VERSION="1.4.7"
CONFIG_DIR="/etc/xrayH-ipv6"
CONFIG_FILE="$CONFIG_DIR/config.json"
SYSTEMD_UNIT_DIR="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
SERVICE_FILE="$SYSTEMD_UNIT_DIR/xrayH-ipv6.service"
LOG_DIR="/var/log/xrayH-ipv6"
# Resolved internally; users do not need to set a binary path.
XRAY_BIN=""
XRAY_INSTALL_PATH="/usr/local/bin/xray"
XRAY_CORE_VERSION="26.11.9"
# Maximum IPv6 egresses handled by each independent Xray process.
IP_PER_PROCESS="${IP_PER_PROCESS:-50}"
SERVICE_PREFIX="xrayH-ipv6-batch-"
EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"
SOCKS_UDP_ENABLED="${SOCKS_UDP_ENABLED:-true}"
INBOUND_PORT="${INBOUND_PORT:-21080}"
INBOUND_PROTOCOL="${INBOUND_PROTOCOL:-socks}"

log() { printf '[XrayH-ipv6] %s\n' "$*"; }
die() { log "错误：$*" >&2; return 1; }
validate_ip_per_process() {
  [[ "$IP_PER_PROCESS" =~ ^[1-9][0-9]*$ ]] || { die "IP_PER_PROCESS 必须是正整数"; return 1; }
  (( 10#$IP_PER_PROCESS <= 65535 )) || { die "IP_PER_PROCESS 不能超过 65535"; return 1; }
  IP_PER_PROCESS=$((10#$IP_PER_PROCESS))
}
batch_count() {
  local total="$1"
  (( total == 0 )) && { echo 0; return; }
  echo $(( (total + IP_PER_PROCESS - 1) / IP_PER_PROCESS ))
}
batch_start_port() {
  local batch_index="$1"
  echo $(( 10#$INBOUND_PORT + (batch_index * IP_PER_PROCESS) ))
}
batch_size() {
  local total="$1" batch_index="$2" remaining
  remaining=$(( total - batch_index * IP_PER_PROCESS ))
  (( remaining > IP_PER_PROCESS )) && remaining="$IP_PER_PROCESS"
  echo "$remaining"
}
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
normalize_ipv6() {
  python3 - "$1" <<'PY'
import ipaddress,sys
try:
    address=ipaddress.IPv6Address(sys.argv[1])
    if not address.is_global:
        raise ValueError("not a globally routable IPv6 address")
    print(address.compressed)
except Exception as exc:
    print(f"IPv6 规范化失败：{exc}", file=sys.stderr)
    sys.exit(1)
PY
}
ipv6_addresses_equal() {
  python3 - "$1" "$2" <<'PY'
import ipaddress,sys
try:
    left=ipaddress.IPv6Address(sys.argv[1])
    right=ipaddress.IPv6Address(sys.argv[2])
    sys.exit(0 if left == right else 1)
except ValueError:
    sys.exit(1)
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
 python3 - "$1" <<'PY'
import ipaddress
import subprocess
import sys

try:
    wanted = ipaddress.IPv6Address(sys.argv[1])
    result = subprocess.run(
        ["ip", "-o", "-6", "addr", "show", "scope", "global"],
        check=True, capture_output=True, text=True)
except (ValueError, OSError, subprocess.CalledProcessError):
    sys.exit(1)

for line in result.stdout.splitlines():
    fields = line.split()
    for index, field in enumerate(fields[:-1]):
        if field == "inet6":
            try:
                configured = ipaddress.IPv6Address(fields[index + 1].split("/", 1)[0])
            except ValueError:
                continue
            if configured == wanted:
                sys.exit(0)
sys.exit(1)
PY
}
preflight_dependencies() {
 local dependency
 for dependency in ip python3 systemctl id install mktemp cp mv chown chmod touch date awk cut grep cat rm; do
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
xray_release_asset() {
 case "$(uname -m)" in
   x86_64|amd64)
     XRAY_RELEASE_ASSET="Xray-linux-64.zip"
     XRAY_RELEASE_SHA256="b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82"
     ;;
   aarch64|arm64)
     XRAY_RELEASE_ASSET="Xray-linux-arm64-v8a.zip"
     XRAY_RELEASE_SHA256="64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be"
     ;;
   *) die "暂不支持自动安装 Xray 的 CPU 架构：$(uname -m)"; return 1 ;;
 esac
}
verify_xray_archive_checksum() {
 local archive_path="$1"
 printf '%s  %s\n' "$XRAY_RELEASE_SHA256" "$archive_path" | sha256sum --check --status
}
install_xray_core() {
 local work_dir staged archive_url version_output
 [[ "$(id -u)" -eq 0 ]] || { die "自动安装 Xray Core 需要 root 权限"; return 1; }
 local dependency
 for dependency in curl sha256sum uname ln install python3 mktemp; do
   command -v "$dependency" >/dev/null 2>&1 || { die "自动安装 Xray Core 缺少必要依赖：$dependency"; return 1; }
 done
 xray_release_asset || return 1
 install -d -m 0755 "$(dirname "$XRAY_INSTALL_PATH")" || { die "无法创建 Xray 安装目录"; return 1; }
 work_dir="$(mktemp -d "$(dirname "$XRAY_INSTALL_PATH")/.xrayh-core.XXXXXX")" || { die "无法创建 Xray 安装临时目录"; return 1; }
 staged="$work_dir/xray"
 archive_url="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_CORE_VERSION}/${XRAY_RELEASE_ASSET}"
 if ! curl -fsSL --retry 3 --connect-timeout 15 "$archive_url" -o "$work_dir/xray.zip"; then
   rm -rf "$work_dir"
   die "下载 Xray Core ${XRAY_CORE_VERSION} 失败"
   return 1
 fi
 if ! verify_xray_archive_checksum "$work_dir/xray.zip"; then
   rm -rf "$work_dir"
   die "Xray Core 压缩包 SHA256 校验失败，拒绝安装"
   return 1
 fi
 if ! python3 - "$work_dir/xray.zip" "$staged" <<'PY'
import stat,sys,zipfile
archive,destination=sys.argv[1:]
try:
    with zipfile.ZipFile(archive) as zf:
        matches=[item for item in zf.infolist() if item.filename == "xray"]
        if len(matches)!=1 or not stat.S_ISREG(matches[0].external_attr >> 16):
            raise ValueError("archive must contain exactly one regular xray binary")
        with zf.open(matches[0]) as source, open(destination,"xb") as target:
            while True:
                chunk=source.read(1024*1024)
                if not chunk: break
                target.write(chunk)
except Exception as exc:
    print(f"无法安全提取 Xray Core：{exc}",file=sys.stderr)
    sys.exit(1)
PY
 then
   rm -rf "$work_dir"
   die "提取 Xray Core 失败"
   return 1
 fi
 chmod 0755 "$staged" || { rm -rf "$work_dir"; die "无法设置 Xray 二进制权限"; return 1; }
 if ! version_output="$("$staged" version 2>&1)" || ! grep -Eq "(^|[[:space:]])${XRAY_CORE_VERSION}([[:space:]]|$)" <<<"$version_output"; then
   rm -rf "$work_dir"
   die "Xray Core 版本验证失败，预期 ${XRAY_CORE_VERSION}"
   return 1
 fi
 if ! install -m 0755 "$staged" "$work_dir/xray.install"; then
   rm -rf "$work_dir"
   die "无法准备 Xray 安装文件"
   return 1
 fi
 # Hard-link creation is atomic and never overwrites an existing binary.
 if ! ln "$work_dir/xray.install" "$XRAY_INSTALL_PATH"; then
   rm -rf "$work_dir"
   die "安装目标已存在或无法创建：$XRAY_INSTALL_PATH；未覆盖现有文件"
   return 1
 fi
 rm -rf "$work_dir"
 XRAY_BIN="$XRAY_INSTALL_PATH"
 log "已安装并验证 Xray Core ${XRAY_CORE_VERSION}：$XRAY_BIN"
}
resolve_xray_bin() {
 local candidate
 for candidate in /usr/local/bin/xrayL /usr/local/bin/xray "$(command -v xray 2>/dev/null || true)"; do
   if [[ -n "$candidate" && -x "$candidate" ]]; then XRAY_BIN="$candidate"; return 0; fi
 done
 log "未检测到已安装的 Xray Core，开始自动安装 ${XRAY_CORE_VERSION}"
 install_xray_core || return 1
 [[ -x "$XRAY_BIN" ]] || { die "自动安装后未找到可执行的 Xray Core"; return 1; }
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
discover_public_ipv6s() {
  ip -o -6 addr show scope global 2>/dev/null | while read -r line; do
    local addr flags
    addr="$(awk '{print $4}' <<<"$line" | cut -d/ -f1)"
    flags=" $line "
    [[ "$flags" == *" temporary "* || "$flags" == *" tentative "* || "$flags" == *" dadfailed "* || "$flags" == *" deprecated "* ]] && continue
    valid_global_ipv6 "$addr" && printf '%s\n' "$addr"
  done | awk '!seen[$0]++'
}
load_egress_ipv6s() {
  local raw addr
  EGRESS_IPV6_LIST=()
  if [[ -n "${EGRESS_IPV6S:-}" ]]; then
    raw="${EGRESS_IPV6S//,/ }"
    for addr in $raw; do valid_global_ipv6 "$addr" || { die "EGRESS_IPV6S 包含无效公网 IPv6：$addr"; return 1; }; EGRESS_IPV6_LIST+=("$addr"); done
  else
    mapfile -t EGRESS_IPV6_LIST < <(discover_public_ipv6s)
  fi
  ((${#EGRESS_IPV6_LIST[@]} > 0)) || { die "未发现有效公网 IPv6"; return 1; }
  local -A seen=()
  local -a normalized_list=()
  local normalized
  for addr in "${EGRESS_IPV6_LIST[@]}"; do
    normalized="$(normalize_ipv6 "$addr")" || { die "无法规范化 IPv6 地址：$addr"; return 1; }
    [[ -z "${seen[$normalized]+x}" ]] || { die "IPv6 列表存在重复地址（规范化后）：$normalized"; return 1; }
    seen[$normalized]=1
    normalized_list+=("$normalized")
  done
  EGRESS_IPV6_LIST=("${normalized_list[@]}")
}
validate_batch_port_range() {
  local total="$1" last
  valid_port "$INBOUND_PORT" || { die "起始端口无效"; return 1; }
  last=$(( 10#$INBOUND_PORT + total - 1 ))
  (( last <= 65535 )) || { die "批量代理端口范围超过 65535"; return 1; }
}
create_batch_recovery_dir() {
  local backup_dir
  backup_dir="$(mktemp -d "${TMPDIR:-/tmp}/xrayh-ipv6-batch-deploy.XXXXXX")" || {
    die "无法创建批次部署恢复点"
    return 1
  }
  if ! mkdir -p "$backup_dir/configs" "$backup_dir/units"; then
    rm -rf -- "$backup_dir"
    die "无法创建批次部署恢复目录"
    return 1
  fi
  printf '%s\n' "$backup_dir"
}
validate_batch_inbound_settings() {
  case "$INBOUND_PROTOCOL" in
    socks|http)
      [[ -n "${INBOUND_USER:-}" && -n "${INBOUND_PASS:-}" ]] || { die "公网 SOCKS/HTTP 入站必须设置非空用户名和密码"; return 1; }
      [[ "$INBOUND_USER" != *:* ]] || { die "SOCKS/HTTP 用户名不能包含冒号"; return 1; }
      python3 - "${INBOUND_USER}" "${INBOUND_PASS}" <<'PY'
import sys
if any(ord(char) in (10, 13) for value in sys.argv[1:] for char in value):
    print("SOCKS/HTTP 用户名和密码不能包含换行符", file=sys.stderr)
    sys.exit(1)
PY
      ;;
    vmess)
      valid_uuid "${INBOUND_UUID:-}" || { die "本地 VMess UUID 无效"; return 1; }
      ;;
    *)
      die "本地入站只支持 socks/http/vmess"
      return 1
      ;;
  esac
}

generate_batch_config() {
  validate_batch_inbound_settings || return 1
  valid_ipv4_bind "$INBOUND_LISTEN_IPV4" || { die "批次 IPv4 监听地址无效"; return 1; }
  local batch_index="$1" output="$2" start count
  start="$(batch_start_port "$batch_index")"
  count="$(batch_size "${#EGRESS_IPV6_LIST[@]}" "$batch_index")"
  python3 - "$output" "$start" "$count" "$INBOUND_LISTEN_IPV4" "$INBOUND_PROTOCOL" "$INBOUND_USER" "$INBOUND_PASS" "$INBOUND_UUID" "$EGRESS_STRATEGY" "$SOCKS_UDP_ENABLED" "${EGRESS_IPV6_LIST[@]:$((batch_index * IP_PER_PROCESS)):count}" <<'PY'
import json,sys
path,start,count,listen,proto,user,password,uuid,strategy,udp,*ipv6=sys.argv[1:]
start,count=int(start),int(count)
if len(ipv6)!=count: raise SystemExit('IPv6 batch size mismatch')
if proto not in ('socks','http','vmess'): raise SystemExit('unsupported inbound protocol')
if strategy not in ('UseIPv6','ForceIPv6'): raise SystemExit('unsupported IPv6 strategy')
if proto=='socks' and udp not in ('true','false'): raise SystemExit('SOCKS_UDP_ENABLED must be true/false')
inbounds=[]; outbounds=[]; rules=[]
for index,address in enumerate(ipv6):
    port=start+index; itag=f'ipv4-in-{port}'; otag=f'ipv6-out-{port}'
    if proto=='socks': settings={'auth':'password','accounts':[{'user':user,'pass':password}],'udp':udp=='true'}
    elif proto=='http': settings={'accounts':[{'user':user,'pass':password}]}
    else: settings={'clients':[{'id':uuid,'alterId':0}]}
    inbound={'listen':listen,'port':port,'protocol':proto,'tag':itag,'settings':settings}
    if proto=='vmess': inbound['streamSettings']={'network':'tcp'}
    inbounds.append(inbound)
    outbounds.append({'protocol':'freedom','tag':otag,'sendThrough':address,'streamSettings':{'sockopt':{'domainStrategy':strategy}}})
    rules.append({'type':'field','inboundTag':[itag],'outboundTag':otag})
config={'log':{'loglevel':'warning','access':'/var/log/xrayH-ipv6/access.log','error':'/var/log/xrayH-ipv6/error.log'},'inbounds':inbounds,'outbounds':outbounds,'routing':{'rules':rules}}
with open(path,'w',encoding='utf-8') as f: json.dump(config,f,ensure_ascii=False,indent=2); f.write('\n')
PY
}

generate_client_exports() {
  local output_dir="${1:-${CLIENT_EXPORT_DIR:-/root/XrayH-exports}}"
  XRAYH_EXPORT_OUTPUT_DIR="$output_dir" \
  XRAYH_EXPORT_PROTOCOL="$INBOUND_PROTOCOL" \
  XRAYH_EXPORT_PUBLIC_IPV4="$INBOUND_IPV4" \
  XRAYH_EXPORT_BASE_PORT="$INBOUND_PORT" \
  XRAYH_EXPORT_USERNAME="${INBOUND_USER:-}" \
  XRAYH_EXPORT_PASSWORD="${INBOUND_PASS:-}" \
  XRAYH_EXPORT_UUID="${INBOUND_UUID:-}" \
  XRAYH_EXPORT_SOCKS_UDP="${SOCKS_UDP_ENABLED:-true}" \
  XRAYH_EXPORT_IPV6S="$(printf '%s\n' "${EGRESS_IPV6_LIST[@]}")" \
  python3 <<'PY'
import base64
import ipaddress
import json
import os
import shutil
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import quote

def required(name):
    value = os.environ.get(name, "")
    if not value:
        raise ValueError(f"导出缺少必要参数：{name}")
    return value

target = Path(required("XRAYH_EXPORT_OUTPUT_DIR")).expanduser()
if not target.is_absolute():
    raise ValueError("客户端导出目录必须是绝对路径")
target = Path(os.path.abspath(target))
parent = target.parent
parent.mkdir(mode=0o700, parents=True, exist_ok=True)
if target.is_symlink():
    raise ValueError("客户端导出目录不能是符号链接")
if target.exists() and not target.is_dir():
    raise ValueError("客户端导出路径已存在且不是目录")
managed_names = {
    ".xrayh-managed",
    "socks_import.txt", "socks_config.json",
    "http_import.txt", "http_config.json",
    "vmess_import.txt", "v2rayn_config.json",
}
if target.exists():
    unexpected = sorted(item.name for item in target.iterdir() if item.name not in managed_names)
    if unexpected:
        raise ValueError("导出目录包含非 XrayH 文件；为避免覆盖用户数据，拒绝替换：" + ", ".join(unexpected))

protocol = required("XRAYH_EXPORT_PROTOCOL")
if protocol not in ("socks", "http", "vmess"):
    raise ValueError(f"不支持的客户端导出协议：{protocol}")
public_ipv4 = str(ipaddress.IPv4Address(required("XRAYH_EXPORT_PUBLIC_IPV4")))
if not ipaddress.IPv4Address(public_ipv4).is_global:
    raise ValueError("客户端入口必须是公网 IPv4 地址")
base_port = int(required("XRAYH_EXPORT_BASE_PORT"))
if not 1024 <= base_port <= 65535:
    raise ValueError("客户端入口端口无效")
egresses = [str(ipaddress.IPv6Address(x)) for x in required("XRAYH_EXPORT_IPV6S").splitlines() if x]
if not egresses:
    raise ValueError("没有可导出的 IPv6 节点")
if base_port + len(egresses) - 1 > 65535:
    raise ValueError("客户端导出端口范围超过 65535")

def write_private(directory, name, content):
    path = directory / name
    data = content if isinstance(content, bytes) else content.encode("utf-8")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    os.chmod(path, 0o600)

files = {}
if protocol in ("socks", "http"):
    username = required("XRAYH_EXPORT_USERNAME")
    password = required("XRAYH_EXPORT_PASSWORD")
    if ":" in username or any(c in username + password for c in "\r\n"):
        raise ValueError("代理用户名/密码包含不支持的字符")
    udp_value = required("XRAYH_EXPORT_SOCKS_UDP")
    if udp_value not in ("true", "false"):
        raise ValueError("SOCKS_UDP_ENABLED 必须是 true/false")
    udp = udp_value == "true"
    scheme = "socks5" if protocol == "socks" else "http"
    txt_lines = []
    servers = []
    for index, egress in enumerate(egresses, 1):
        port = base_port + index - 1
        userinfo = f"{quote(username, safe='')}:{quote(password, safe='')}"
        txt_lines.append(f"{scheme}://{userinfo}@{public_ipv4}:{port}")
        servers.append({
            "server": public_ipv4,
            "port": port,
            "username": username,
            "password": password,
            "udp": udp if protocol == "socks" else False,
        })
    json_config = {
        "protocol": "socks5" if protocol == "socks" else "http",
        "timestamp": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "authentication": {
            "enabled": True,
            "username": username,
            "password": password,
        },
        "servers": servers,
    }
    prefix = "socks" if protocol == "socks" else "http"
    files[f"{prefix}_import.txt"] = "\n".join(txt_lines) + "\n"
    files[f"{prefix}_config.json"] = json.dumps(json_config, ensure_ascii=False, indent=4) + "\n"
else:
    uuid = required("XRAYH_EXPORT_UUID")
    parsed_uuid = __import__("uuid").UUID(uuid)
    if str(parsed_uuid) != uuid.lower():
        raise ValueError("VMess UUID 格式无效")
    servers = []
    share_lines = []
    for index, egress in enumerate(egresses, 1):
        port = base_port + index - 1
        remark = f"XrayH-{public_ipv4}-{port}"
        servers.append({
            "address": public_ipv4,
            "port": port,
            "id": uuid,
            "alterId": 0,
            "security": "auto",
            "network": "tcp",
            "path": "",
            "remarks": f"服务器 {index} - {public_ipv4}:{port}（IPv6 出口 {egress}）",
        })
        share = {
            "v": "2",
            "ps": remark,
            "add": public_ipv4,
            "port": str(port),
            "id": uuid,
            "aid": "0",
            "scy": "auto",
            "net": "tcp",
            "type": "none",
            "host": "",
            "path": "",
            "tls": "",
        }
        payload = json.dumps(share, ensure_ascii=False, indent=2).encode("utf-8")
        share_lines.append("vmess://" + base64.b64encode(payload).decode("ascii"))
    json_config = {
        "version": "1.0",
        "remarks": "XrayH VMess 配置",
        "servers": servers,
    }
    files["vmess_import.txt"] = "\n".join(share_lines) + "\n"
    files["v2rayn_config.json"] = json.dumps(json_config, ensure_ascii=False, indent=4) + "\n"

stage = Path(tempfile.mkdtemp(prefix=f".{target.name}.stage.", dir=str(parent)))
backup = None
try:
    os.chmod(stage, 0o700)
    write_private(stage, ".xrayh-managed", "managed by XrayH-ipv6.sh\n")
    for name, content in files.items():
        write_private(stage, name, content)
    if target.exists():
        backup = Path(tempfile.mkdtemp(prefix=f".{target.name}.backup.", dir=str(parent)))
        backup.rmdir()
        os.replace(target, backup)
    try:
        os.replace(stage, target)
    except Exception:
        if backup is not None and backup.exists() and not target.exists():
            os.replace(backup, target)
            backup = None
        raise
    if backup is not None:
        shutil.rmtree(backup)
        backup = None
    print(f"客户端配置已导出：{target}（{len(egresses)} 个节点，{protocol}）")
except Exception:
    if stage.exists():
        shutil.rmtree(stage, ignore_errors=True)
    if backup is not None and backup.exists() and not target.exists():
        os.replace(backup, target)
    raise
PY
}


generate_config() {
 command -v jq >/dev/null 2>&1 || { die "使用旧版单实例配置生成时需要 jq；批量部署不依赖 jq"; return 1; }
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
   if ! python3 - "$INBOUND_USER" "$INBOUND_PASS" <<'PY'
import sys
if any(ord(char) in (10, 13) for value in sys.argv[1:] for char in value):
    print("SOCKS/HTTP 用户名和密码不能包含换行符", file=sys.stderr)
    sys.exit(1)
PY
   then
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

check_batch_egress() {
  [[ "$INBOUND_PROTOCOL" == socks || "$INBOUND_PROTOCOL" == http ]] || { log "VMess 暂不执行自动端到端出口探测"; return 0; }
  local i port expected actual proxy_url curl_config
  curl_config="$(mktemp "${TMPDIR:-/tmp}/xrayh-batch-curl.XXXXXX")" || { die "无法创建批次 curl 凭据文件"; return 1; }
  chmod 0600 "$curl_config" || { rm -f "$curl_config"; die "无法保护批次 curl 凭据文件"; return 1; }
  if ! python3 - "$curl_config" "$INBOUND_USER" "$INBOUND_PASS" <<'PY'
import sys
path,user,password=sys.argv[1:]
if any(c in user+password for c in "\r\n"):
 print("代理凭据不能包含换行符",file=sys.stderr); sys.exit(1)
def quote(value):
 return '"' + value.replace('\\', '\\\\').replace('"', '\\"' ) + '"'
with open(path,"w",encoding="utf-8") as f:
 f.write("proxy-user = " + quote(user+":"+password) + "\n")
PY
  then
    rm -f "$curl_config"
    die "无法安全生成批次 curl 凭据文件"
    return 1
  fi
  for ((i=0; i<${#EGRESS_IPV6_LIST[@]}; i++)); do
    port=$((10#$INBOUND_PORT+i)); expected="${EGRESS_IPV6_LIST[$i]}"
    if [[ "$INBOUND_PROTOCOL" == socks ]]; then proxy_url="socks5h://$INBOUND_LISTEN_IPV4:$port"; else proxy_url="http://$INBOUND_LISTEN_IPV4:$port"; fi
    actual="$(curl --silent --show-error --fail --max-time "${XRAY_EGRESS_TIMEOUT:-12}" --config "$curl_config" --proxy "$proxy_url" https://api64.ipify.org 2>/dev/null)" || {
      rm -f "$curl_config"
      die "端口 $port IPv6 出口探测失败"
      return 1
    }
    if ! ipv6_addresses_equal "$actual" "$expected"; then
      rm -f "$curl_config"
      die "端口 $port 出口不匹配：期望 $expected，实际 $actual"
      return 1
    fi
  done
  rm -f "$curl_config"
  log "全部 ${#EGRESS_IPV6_LIST[@]} 个代理端口的 IPv6 出口验证通过"
}

rollback_batch_deployment() {
  local backup_dir="$1" config_dir="$2" unit_dir="$3" legacy_service="$4" legacy_config="$5"
  local path unit legacy_active=0 legacy_enabled=0 legacy_service_exists=0 legacy_config_exists=0 failed=0
  [[ -f "$backup_dir/legacy-active" ]] && read -r legacy_active < "$backup_dir/legacy-active"
  [[ -f "$backup_dir/legacy-enabled" ]] && read -r legacy_enabled < "$backup_dir/legacy-enabled"
  [[ -f "$backup_dir/legacy-service-exists" ]] && read -r legacy_service_exists < "$backup_dir/legacy-service-exists"
  [[ -f "$backup_dir/legacy-config-exists" ]] && read -r legacy_config_exists < "$backup_dir/legacy-config-exists"
  shopt -s nullglob
  local -a managed_units=()
  # Never remove candidate configs or unit files until every candidate process
  # is confirmed stopped. A failed stop leaves the recovery point untouched.
  for path in "$unit_dir"/${SERVICE_PREFIX}*.service; do
    unit="${path##*/}"
    managed_units+=("$unit")
    if systemctl is-active --quiet "$unit"; then
      systemctl stop "$unit" >/dev/null 2>&1 || failed=1
    fi
    systemctl is-active --quiet "$unit" && failed=1
  done
  if (( failed )); then
    shopt -u nullglob
    log "回滚保护：至少一个候选批次服务无法确认已停止；保留当前配置、服务文件及恢复点"
    return 1
  fi
  for unit in "${managed_units[@]}"; do
    systemctl disable "$unit" >/dev/null 2>&1 || failed=1
  done
  if (( failed )); then
    shopt -u nullglob
    log "回滚保护：无法禁用全部候选批次服务；保留配置、服务文件及恢复点"
    return 1
  fi
  for unit in "${managed_units[@]}"; do
    systemctl is-active --quiet "$unit" && failed=1
  done
  if (( failed )); then
    shopt -u nullglob
    log "回滚保护：候选批次服务仍处于活动状态；保留配置、服务文件及恢复点"
    return 1
  fi
  rm -f "$config_dir"/batch-*.json "$unit_dir"/${SERVICE_PREFIX}*.service
  [[ ! -d "$backup_dir/configs" ]] || cp -a "$backup_dir/configs/." "$config_dir/" || failed=1
  [[ ! -d "$backup_dir/units" ]] || cp -a "$backup_dir/units/." "$unit_dir/" || failed=1
  if (( legacy_service_exists )); then cp -a "$backup_dir/legacy-service" "$legacy_service" || failed=1; else rm -f "$legacy_service"; fi
  if (( legacy_config_exists )); then cp -a "$backup_dir/legacy-config" "$legacy_config" || failed=1; else rm -f "$legacy_config"; fi
  systemctl daemon-reload || failed=1
  if [[ -f "$backup_dir/old-units" ]]; then
    while IFS= read -r unit; do
      [[ -n "$unit" ]] || continue
      if grep -Fxq "$unit" "$backup_dir/old-enabled"; then systemctl enable "$unit" >/dev/null 2>&1 || failed=1
      else systemctl disable "$unit" >/dev/null 2>&1 || failed=1; fi
      if grep -Fxq "$unit" "$backup_dir/old-active"; then
        systemctl restart "$unit" >/dev/null 2>&1 || failed=1
        systemctl is-active --quiet "$unit" || failed=1
      fi
    done < "$backup_dir/old-units"
  fi
  if (( legacy_service_exists )); then
    if (( legacy_enabled )); then systemctl enable xrayH-ipv6.service >/dev/null 2>&1 || failed=1
    else systemctl disable xrayH-ipv6.service >/dev/null 2>&1 || failed=1; fi
    if (( legacy_active )); then
      systemctl restart xrayH-ipv6.service >/dev/null 2>&1 || failed=1
      systemctl is-active --quiet xrayH-ipv6.service || failed=1
    fi
  fi
  shopt -u nullglob
  return "$failed"
}


# Activate batches in a deterministic order. Stop at the first failed enable,
# restart, or active-state check so the caller can run transactional rollback.
start_batch_services() {
  local batches="$1" index unit_name
  for ((index=1; index<=batches; index++)); do
    unit_name="${SERVICE_PREFIX}${index}.service"
    log "启动批次 ${index}/${batches}：${unit_name}"
    systemctl enable "$unit_name" || { die "启用服务失败：$unit_name"; return 1; }
    systemctl restart "$unit_name" || { die "启动服务失败：$unit_name"; return 1; }
    systemctl is-active --quiet "$unit_name" || { die "服务未进入 active：$unit_name"; return 1; }
  done
}

write_config_and_restart() {
 [[ "$EUID" -eq 0 ]] || { die "请使用 root 运行"; return 1; }
 preflight_dependencies || return 1
 resolve_xray_bin || return 1
 validate_xray_path || return 1
 validate_ip_per_process || return 1
 IPV4_MODE="${IPV4_MODE:-local}"
 INBOUND_LISTEN_IPV4="${INBOUND_LISTEN_IPV4:-$INBOUND_IPV4}"
 valid_global_ipv4 "$INBOUND_IPV4" || { die "公网 IPv4 入站地址无效"; return 1; }
 case "$IPV4_MODE" in
   local) [[ "$INBOUND_LISTEN_IPV4" == "$INBOUND_IPV4" ]] && is_local_ipv4 "$INBOUND_IPV4" || { die "local 模式要求公网 IPv4 已绑定本机网卡且作为监听地址"; return 1; } ;;
   nat) is_local_bind_ipv4 "$INBOUND_LISTEN_IPV4" || { die "NAT 模式要求监听 IPv4 已绑定本机网卡"; return 1; } ;;
   *) die "IPV4_MODE 只支持 local/nat"; return 1 ;;
 esac
 load_egress_ipv6s || return 1
 local discovered_ipv6
 for discovered_ipv6 in "${EGRESS_IPV6_LIST[@]}"; do
   is_local_ipv6 "$discovered_ipv6" || { die "指定的 IPv6 未配置在本机网卡：$discovered_ipv6"; return 1; }
 done
 local total batches i count first last config_file unit_file unit_name group backup_dir item src dst old_unit old_index
 local -a staged_configs=() staged_units=()


 total="${#EGRESS_IPV6_LIST[@]}"
 validate_batch_port_range "$total" || return 1
 batches="$(batch_count "$total")"
 group="$(id -gn nobody)"
 install -d -o root -g "$group" -m 0750 "$CONFIG_DIR" || { die "创建配置目录失败"; return 1; }
 install -d -o nobody -g "$group" -m 0750 "$LOG_DIR" || { die "创建日志目录失败"; return 1; }
 touch "$LOG_DIR/access.log" "$LOG_DIR/error.log" || { die "创建日志文件失败"; return 1; }
 chown nobody:"$group" "$LOG_DIR/access.log" "$LOG_DIR/error.log" || return 1
 chmod 0640 "$LOG_DIR/access.log" "$LOG_DIR/error.log" || return 1
 backup_dir="$(create_batch_recovery_dir)" || return 1
  : > "$backup_dir/old-units"; : > "$backup_dir/old-active"; : > "$backup_dir/old-enabled"
 local legacy_service_exists=0 legacy_config_exists=0 legacy_active=0 legacy_enabled=0
 shopt -s nullglob
 for old_unit in "$SYSTEMD_UNIT_DIR"/${SERVICE_PREFIX}*.service; do
   unit_name="${old_unit##*/}"
   cp -a "$old_unit" "$backup_dir/units/" || { rm -rf "$backup_dir"; die "备份旧批次服务文件失败"; return 1; }
   printf '%s\n' "$unit_name" >> "$backup_dir/old-units"
   systemctl is-active --quiet "$unit_name" && printf '%s\n' "$unit_name" >> "$backup_dir/old-active" || true
   systemctl is-enabled --quiet "$unit_name" && printf '%s\n' "$unit_name" >> "$backup_dir/old-enabled" || true
 done
 for old_unit in "$CONFIG_DIR"/batch-*.json; do cp -a "$old_unit" "$backup_dir/configs/" || { rm -rf "$backup_dir"; die "备份旧批次配置失败"; return 1; }; done
 if [[ -f "$SERVICE_FILE" ]]; then legacy_service_exists=1; cp -a "$SERVICE_FILE" "$backup_dir/legacy-service" || { rm -rf "$backup_dir"; die "备份旧单实例服务文件失败"; return 1; }; fi
 if [[ -f "$CONFIG_FILE" ]]; then legacy_config_exists=1; cp -a "$CONFIG_FILE" "$backup_dir/legacy-config" || { rm -rf "$backup_dir"; die "备份旧单实例配置失败"; return 1; }; fi
 if systemctl is-active --quiet xrayH-ipv6.service; then legacy_active=1; fi
 if systemctl is-enabled --quiet xrayH-ipv6.service; then legacy_enabled=1; fi
 shopt -u nullglob
 printf '%s\n' "$legacy_service_exists" > "$backup_dir/legacy-service-exists"
 printf '%s\n' "$legacy_config_exists" > "$backup_dir/legacy-config-exists"
 printf '%s\n' "$legacy_active" > "$backup_dir/legacy-active"
 printf '%s\n' "$legacy_enabled" > "$backup_dir/legacy-enabled"
 abort_batch_deployment() {
   local reason="$1" cleanup_item cleanup_src
   for cleanup_item in "${staged_configs[@]}" "${staged_units[@]}"; do cleanup_src="${cleanup_item%%|*}"; rm -f "$cleanup_src"; done
   if rollback_batch_deployment "$backup_dir" "$CONFIG_DIR" "$SYSTEMD_UNIT_DIR" "$SERVICE_FILE" "$CONFIG_FILE"; then
     rm -rf "$backup_dir"
     die "$reason；已恢复部署前的批次服务和配置"
   else
     die "$reason；批次回滚不完整，恢复文件保留在：$backup_dir"
   fi
   return 1
 }

 for ((i=0; i<batches; i++)); do
   count="$(batch_size "$total" "$i")"
   first="$(batch_start_port "$i")"
   last=$((first+count-1))
   config_file="$CONFIG_DIR/batch-$((i+1)).json"
   unit_name="${SERVICE_PREFIX}$((i+1)).service"
   unit_file="$SYSTEMD_UNIT_DIR/$unit_name"
   local tmp_config tmp_unit
   tmp_config="$(mktemp --suffix=.json "$CONFIG_DIR/.batch-$((i+1)).XXXXXX")" || { abort_batch_deployment "创建批次临时配置失败"; return 1; }
   if ! generate_batch_config "$i" "$tmp_config"; then rm -f "$tmp_config"; abort_batch_deployment "生成第 $((i+1)) 批配置失败"; return 1; fi
   chown root:"$group" "$tmp_config" && chmod 0640 "$tmp_config" || { rm -f "$tmp_config"; abort_batch_deployment "设置批次配置权限失败"; return 1; }
   if ! "$XRAY_BIN" run -test -format json -config "$tmp_config"; then rm -f "$tmp_config"; abort_batch_deployment "第 $((i+1)) 批 Xray 配置校验失败"; return 1; fi
   tmp_unit="$(mktemp "$SYSTEMD_UNIT_DIR/.${SERVICE_PREFIX}$((i+1)).XXXXXX")" || { rm -f "$tmp_config"; abort_batch_deployment "创建 systemd 临时文件失败"; return 1; }
   if ! cat > "$tmp_unit" <<UNIT
[Unit]
Description=XrayH IPv6 batch $((i+1)) ($count egresses)
Wants=network-online.target
After=network-online.target
[Service]
Type=simple
User=nobody
Group=$group
ExecStart=$XRAY_BIN run -config $config_file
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
   then rm -f "$tmp_config" "$tmp_unit"; abort_batch_deployment "写入临时 systemd 服务文件失败"; return 1; fi
   chmod 0644 "$tmp_unit" || { rm -f "$tmp_config" "$tmp_unit"; abort_batch_deployment "设置 systemd 服务文件权限失败"; return 1; }
   staged_configs+=("$tmp_config|$config_file")
   staged_units+=("$tmp_unit|$unit_file")
   log "已生成批次 $((i+1))：$count 个 IPv6，端口 $first-$last"
 done
 # Install all validated configs and unit files before restarting any batch.
 local item src dst
 for item in "${staged_configs[@]}"; do src="${item%%|*}"; dst="${item#*|}"; mv -f "$src" "$dst" || { abort_batch_deployment "安装配置失败：$dst"; return 1; }; done
 for item in "${staged_units[@]}"; do src="${item%%|*}"; dst="${item#*|}"; mv -f "$src" "$dst" || { abort_batch_deployment "安装服务文件失败：$dst"; return 1; }; done
 systemctl daemon-reload || { abort_batch_deployment "systemd daemon-reload 失败"; return 1; }
 # Stop the legacy singleton first because it owns the base port.
 if systemctl is-active --quiet xrayH-ipv6.service; then
   systemctl disable --now xrayH-ipv6.service || { abort_batch_deployment "无法停止旧版单实例服务，避免端口冲突"; return 1; }
 fi
 start_batch_services "$batches" || { abort_batch_deployment "批次服务按顺序启动失败"; return 1; }
 if ! python3 - "$INBOUND_LISTEN_IPV4" "$INBOUND_PORT" "$total" "${XRAY_LISTENER_WAIT_TIMEOUT:-30}" "${XRAY_LISTENER_CONNECT_TIMEOUT:-0.5}" "${XRAY_LISTENER_CHECK_INTERVAL:-0.25}" <<'PY'
import concurrent.futures
import socket
import sys
import time

host, base, total = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
wait_timeout = float(sys.argv[4])
connect_timeout = float(sys.argv[5])
check_interval = float(sys.argv[6])
if total < 1 or not (0 < wait_timeout <= 300):
    raise SystemExit("监听等待参数无效：端口数量必须大于 0，等待时间须在 0-300 秒")
if not (0.05 <= connect_timeout <= 5) or not (0.05 <= check_interval <= 2):
    raise SystemExit("监听检查参数无效：连接超时须为 0.05-5 秒，检查间隔须为 0.05-2 秒")

pending = set(range(base, base + total))
last_errors = {}
deadline = time.monotonic() + wait_timeout
workers = min(64, total)

def probe(port, remaining):
    try:
        with socket.create_connection((host, port), timeout=min(connect_timeout, max(0.05, remaining))):
            return port, None
    except OSError as exc:
        return port, str(exc)

with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
    while pending:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        results = pool.map(lambda port: probe(port, remaining), sorted(pending))
        for port, error in results:
            if error is None:
                pending.discard(port)
                last_errors.pop(port, None)
            else:
                last_errors[port] = error
        if pending:
            remaining = deadline - time.monotonic()
            if remaining > 0:
                time.sleep(min(check_interval, remaining))

if pending:
    details = "; ".join(f"{port} ({last_errors.get(port, '尚未监听')})" for port in sorted(pending))
    print(f"监听就绪检查超时：等待 {wait_timeout:g} 秒后仍有 {len(pending)}/{total} 个端口未就绪：{details}", file=sys.stderr)
    sys.exit(1)
print(f"已验证全部 {total} 个 TCP 入站端口就绪（并发检查，等待上限 {wait_timeout:g} 秒）")
PY
 then abort_batch_deployment "批次监听验证失败"; return 1; fi
 check_batch_egress || { abort_batch_deployment "批次出口验证失败"; return 1; }
 # Remove obsolete managed batch units only after all desired units are active.
 local old_unit old_index
 shopt -s nullglob
 for old_unit in "$SYSTEMD_UNIT_DIR"/${SERVICE_PREFIX}*.service; do
   old_index="${old_unit##*${SERVICE_PREFIX}}"; old_index="${old_index%.service}"
   [[ "$old_index" =~ ^[0-9]+$ ]] || continue
   if (( old_index > batches )); then
     systemctl disable --now "${SERVICE_PREFIX}${old_index}.service" >/dev/null 2>&1 || { abort_batch_deployment "停止废弃批次服务失败：${SERVICE_PREFIX}${old_index}.service"; return 1; }
     rm -f "$old_unit" "$CONFIG_DIR/batch-${old_index}.json"
   fi
 done
 shopt -u nullglob
 systemctl daemon-reload || { abort_batch_deployment "清理旧批次后 daemon-reload 失败"; return 1; }
 # Disable the legacy single-instance unit after batch services are healthy.
 if [[ -f "$SERVICE_FILE" ]]; then
   rm -f "$SERVICE_FILE" "$CONFIG_FILE"
   systemctl daemon-reload || { abort_batch_deployment "移除旧版服务后 daemon-reload 失败"; return 1; }
 fi
 generate_client_exports "${CLIENT_EXPORT_DIR:-/root/XrayH-exports}" || { abort_batch_deployment "生成客户端导出文件失败"; return 1; }
 rm -rf "$backup_dir"
 local last_port=$((10#$INBOUND_PORT + total - 1))
 log "批量部署完成：$total 个 IPv6，$batches 个 Xray 进程，每进程最多 $IP_PER_PROCESS 个 IPv6；入站端口范围 $INBOUND_PORT-$last_port"
}

initialize_inbound_credentials() {
  INBOUND_USER="${INBOUND_USER:-socksadmin}"
  if [[ -z "${INBOUND_PASS:-}" ]]; then
    INBOUND_PASS="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')" || { die "生成随机代理密码失败"; return 1; }
  fi
}

prompt_and_run() {
 local a
 INBOUND_PROTOCOL=socks; INBOUND_PORT=21080; INBOUND_UUID=""; EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"
 initialize_inbound_credentials || return 1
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
 log "将自动扫描本机全部有效公网 IPv6；如需手动指定，请设置 EGRESS_IPV6S（逗号或空格分隔）"
 read -r -p "IPv6 策略 UseIPv6/ForceIPv6 (默认 ForceIPv6): " a; [[ -n "$a" ]] && EGRESS_STRATEGY="$a"
 read -r -p "入站协议 socks/http/vmess (默认 socks): " a; [[ -n "$a" ]] && INBOUND_PROTOCOL="$a"
 read -r -p "入站端口 (默认 21080): " a; [[ -n "$a" ]] && INBOUND_PORT="$a"
 if [[ "$INBOUND_PROTOCOL" == socks || "$INBOUND_PROTOCOL" == http ]]; then
   read -r -p "客户端用户名 [${INBOUND_USER}]: " a; [[ -n "$a" ]] && INBOUND_USER="$a"
   read -r -s -p "客户端密码（留空使用默认随机密码）: " a; [[ -n "$a" ]] && INBOUND_PASS="$a"; printf '\n'
 elif [[ "$INBOUND_PROTOCOL" == vmess ]]; then
   log "警告：当前 Xray Core 已将 VMess 标记为弃用；此协议仅为兼容保留，且本脚本未配置 TLS/传输加密。新部署请优先选择具备加密传输的方案。"
   read -r -p "客户端 VMess UUID（留空随机生成）: " INBOUND_UUID
   [[ -n "$INBOUND_UUID" ]] || INBOUND_UUID="$(cat /proc/sys/kernel/random/uuid)"
 fi
 log "安全警告：当前 SOCKS/HTTP/VMess 入站未配置 TLS，账号或 UUID 不能替代传输加密。"
 log "请提前在主机/云防火墙限制可信来源 IP；脚本不会自动配置或验证防火墙规则。"
 write_config_and_restart || return 1
 if [[ "$INBOUND_PROTOCOL" == socks || "$INBOUND_PROTOCOL" == http ]]; then
   log "客户端连接账号：用户名=$INBOUND_USER 密码=$INBOUND_PASS"
   log "请妥善保存密码；脚本不会将明文密码写入独立凭据文件。"
 fi
}
main() {
 validate_ip_per_process || return 1
 if (( $# == 0 )); then prompt_and_run; return; fi
 case "$1" in
   --version|-v) echo "$SCRIPT_VERSION" ;;
   --generate-test)
     local required
     for required in INBOUND_PROTOCOL INBOUND_IPV4 INBOUND_PORT INBOUND_USER INBOUND_PASS INBOUND_UUID EGRESS_IPV6; do
       declare -p "$required" >/dev/null 2>&1 || { die "--generate-test 缺少环境变量：$required"; return 1; }
     done
     generate_config ;;
   --generate-batch-test)
     local tmp index batches
     for required in INBOUND_PROTOCOL INBOUND_LISTEN_IPV4 INBOUND_PORT INBOUND_USER INBOUND_PASS INBOUND_UUID; do
       declare -p "$required" >/dev/null 2>&1 || { die "--generate-batch-test 缺少环境变量：$required"; return 1; }
     done
     EGRESS_STRATEGY="${EGRESS_STRATEGY:-ForceIPv6}"; SOCKS_UDP_ENABLED="${SOCKS_UDP_ENABLED:-true}"
     load_egress_ipv6s || return 1
     validate_batch_port_range "${#EGRESS_IPV6_LIST[@]}" || return 1
     batches="$(batch_count "${#EGRESS_IPV6_LIST[@]}")"
     for ((index=0; index<batches; index++)); do
       tmp="$(mktemp)" || return 1
       generate_batch_config "$index" "$tmp" || { rm -f "$tmp"; return 1; }
       printf '=== batch %s ===\n' "$((index+1))"
       cat "$tmp"; rm -f "$tmp"
     done
     ;;
   --help|-h) echo "用法：$0 [--version|--generate-test|--generate-batch-test|--help]；默认每个 Xray 进程最多处理 IP_PER_PROCESS=50 个本机公网 IPv6；可用 EGRESS_IPV6S 手动指定" ;;
   *) die "未知参数：$1"; return 1 ;;
 esac
}
if [[ "$0" == "$BASH_SOURCE" ]]; then main "$@"; fi
