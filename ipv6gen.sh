#!/usr/bin/env bash
# IPv6 随机地址工具
# - 自动识别网卡与 netplan 条目
# - 随机生成 IPv6，前缀保持不变
# - 追加 / 覆盖两种模式写入 netplan，或导出独立配置文件
# - 无参数进入交互面板；带 -m 为非交互模式
set -euo pipefail

# ---------- 默认设置 ----------
PREFIX_LEN=64
COUNT=1
RESTART_NIC=0
ASSUME_YES=0
IFACE_OPT=""
FILE_OPT=""
MODE=""
EXPORT_OUT=""
CHECK_NET=1                       # 写入后是否做连通性检测（-N 关闭）
TARGET="2606:4700:4700::1111"     # 连通性检测目标（IPv6，可用 -t 修改）
JOBS=20                           # 并发检测数

# 运行时变量（由 refresh_info 填充）
IFACE=""; MAC=""; CUR=""; NETPLAN_FILE=""; ETH_KEY=""

usage() {
  cat <<EOF
用法: $0                      进入交互面板
      $0 -m 模式 [选项]        非交互运行

模式 -m:
  append     生成并追加到 netplan 配置
  overwrite  生成并替换配置中的 IPv6 地址（保留 IPv4）
  export     导出独立的 netplan 配置文件（不改动主配置）
  check      检测网卡上所有全局 IPv6 地址的连通性

选项:
  -p N   保持不变的前缀长度，如 64 或 56，默认 64
  -n N   生成数量，默认 1
  -r     应用后 down/up 网卡
  -i IF  指定网卡（默认自动检测）
  -f F   指定 netplan 文件（默认自动查找）
  -o F   导出文件路径（仅 export 模式）
  -y     跳过确认
  -N     写入后不做连通性检测
  -t H   连通性检测目标 IPv6，默认 2606:4700:4700::1111
  -h     显示帮助
EOF
  exit "${1:-0}"
}

# ---------- 内嵌 Python 辅助脚本 ----------
TMPPY=$(mktemp /tmp/ipv6gen.XXXXXX.py)
trap 'rm -f "$TMPPY"' EXIT
cat > "$TMPPY" <<'PY'
import argparse, glob, ipaddress, os, secrets, stat, subprocess, sys, tempfile, yaml

def load(path):
    with open(path) as f:
        return yaml.safe_load(f) or {}

def dump(doc):
    return yaml.safe_dump(doc, default_flow_style=False, sort_keys=False)

def cmd_find(a):
    # Netplan accepts both .yaml and .yml. Scan all files unless explicitly pinned.
    files = [a.file] if a.file else sorted(
        set(glob.glob("/etc/netplan/*.yaml") + glob.glob("/etc/netplan/*.yml"))
    )
    matches = []
    for path in files:
        try:
            doc = load(path)
            if not isinstance(doc, dict):
                continue
            network = doc.get("network") or {}
            if not isinstance(network, dict):
                continue
            eths = network.get("ethernets") or {}
            if not isinstance(eths, dict):
                continue
            for key, cfg in eths.items():
                if not isinstance(cfg, dict):
                    continue
                match = cfg.get("match") or {}
                if not isinstance(match, dict):
                    match = {}
                mac = str(match.get("macaddress") or "").lower()
                set_name = str(cfg.get("set-name") or "")
                # Prefer exact Netplan ID / set-name, then a MAC match.
                score = 3 if key == a.iface else 2 if set_name == a.iface else 1 if a.mac and mac == a.mac.lower() else 0
                if score:
                    matches.append((score, path, str(key)))
        except (OSError, ValueError, TypeError):
            continue

    if not matches:
        sys.exit(
            f"未找到与系统网卡 {a.iface}（MAC: {a.mac or '未知'}）匹配的 Netplan ethernets 条目。"
            "请检查 /etc/netplan/*.yaml 和 *.yml，或使用 -f 指定正确配置文件。"
        )
    matches.sort(key=lambda item: (-item[0], item[1], item[2]))
    best_score = matches[0][0]
    best = {(path, key) for score, path, key in matches if score == best_score}
    if len(best) != 1:
        choices = "；".join(f"{path}: {key}" for path, key in sorted(best))
        sys.exit(f"发现多个同等级 Netplan 匹配项，拒绝自动选择：{choices}。请使用 -f 指定配置文件。")
    path, key = next(iter(best))
    print(path)
    print(key)

def live_used(iface):
    result = subprocess.run(
        ["ip", "-6", "-o", "addr", "show", "dev", iface],
        capture_output=True, text=True, check=True
    )
    used = set()
    for line in result.stdout.splitlines():
        fields = line.split()
        if len(fields) < 4:
            continue
        try:
            used.add(ipaddress.ip_interface(fields[3]).ip)
        except ValueError:
            continue
    return used

def cmd_gen(a):
    if not 1 <= a.plen <= 127:
        raise SystemExit("前缀长度必须在 1 到 127 之间；/128 不存在可随机生成的主机位")
    if a.count < 1 or a.count > 10000:
        raise SystemExit("生成数量必须在 1 到 10000 之间")

    net = ipaddress.IPv6Network(f"{a.cur.split('/')[0]}/{a.plen}", strict=False)
    host_bits = 128 - a.plen
    eth = load(a.file)["network"]["ethernets"][a.key]
    used = live_used(a.iface)
    for value in (eth.get("addresses") or []):
        try:
            used.add(ipaddress.ip_interface(value).ip)
        except (ValueError, TypeError):
            raise SystemExit(f"netplan 中存在无效地址: {value!r}")

    # RFC 6164 的 /127 点到点链路两端均可使用；其他前缀跳过全零主机位。
    first_host = 0 if a.plen == 127 else 1
    host_limit = 1 << host_bits
    available = host_limit - first_host
    used_in_net = {
        int(addr) - int(net.network_address)
        for addr in used
        if addr in net and first_host <= int(addr) - int(net.network_address) < host_limit
    }
    available -= len(used_in_net)
    if a.count > available:
        raise SystemExit(
            f"地址数量超出可用范围：请求 {a.count} 个，当前前缀最多还可生成 {available} 个"
        )

    new = []
    attempts = 0
    max_attempts = max(1000, a.count * 100)
    while len(new) < a.count and attempts < max_attempts:
        attempts += 1
        host = secrets.randbelow(host_limit - first_host) + first_host
        addr = net.network_address + host
        if addr in used:
            continue
        used.add(addr)
        new.append(f"{addr}/{a.plen}")

    if len(new) != a.count:
        raise SystemExit("随机地址生成未能在安全尝试次数内完成，请减少数量或检查前缀")
    print("\n".join(new))

def atomic_dump(path, content):
    directory = os.path.dirname(os.path.abspath(path))
    mode = stat.S_IMODE(os.stat(path).st_mode) if os.path.exists(path) else 0o600
    fd, temp_path = tempfile.mkstemp(prefix=".ipv6gen.", suffix=".tmp", dir=directory)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp_path, path)
        dir_fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except BaseException:
        try:
            os.unlink(temp_path)
        except FileNotFoundError:
            pass
        raise

def cmd_write(a):
    doc = load(a.file)
    try:
        eth = doc["network"]["ethernets"][a.key]
    except (KeyError, TypeError):
        raise SystemExit(f"netplan 配置中不存在网卡条目: {a.key}")
    addrs = list(eth.get("addresses") or [])
    if a.mode == "overwrite":
        addrs = [x for x in addrs if ipaddress.ip_interface(x).version == 4]
    eth["addresses"] = addrs + a.addrs
    atomic_dump(a.file, dump(doc))

def cmd_dns(a):
    doc = load(a.file)
    try:
        eth = doc["network"]["ethernets"][a.key]
    except (KeyError, TypeError):
        raise SystemExit(f"netplan 配置中不存在网卡条目: {a.key}")
    if not isinstance(eth, dict):
        raise SystemExit("网卡配置格式无效，拒绝修改")
    nameservers = eth.setdefault("nameservers", {})
    if not isinstance(nameservers, dict):
        raise SystemExit("nameservers 配置格式无效，拒绝修改")
    raw = nameservers.get("addresses", [])
    if raw is None:
        raw = []
    if not isinstance(raw, list):
        raise SystemExit("nameservers.addresses 必须是列表，拒绝修改")
    current = []
    seen = set()
    for value in raw:
        try:
            parsed = ipaddress.ip_address(str(value))
        except ValueError:
            raise SystemExit(f"现有 DNS 地址格式无效，拒绝覆盖: {value!r}")
        identity = str(parsed)
        if identity not in seen:
            current.append(str(value))
            seen.add(identity)
    if a.clear:
        nameservers["addresses"] = [
            value for value in current
            if ipaddress.ip_address(str(value)).version != a.family
        ]
    else:
        requested = []
        for token in a.dns:
            requested.extend(part for part in token.replace(",", " ").split() if part)
        for value in requested:
            try:
                parsed = ipaddress.ip_address(value)
                if parsed.version != a.family:
                    raise ValueError()
            except ValueError:
                family_name = "IPv4" if a.family == 4 else "IPv6"
                raise SystemExit(f"无效 {family_name} DNS 地址: {value}")
            identity = str(parsed)
            if identity not in seen:
                current.append(value)
                seen.add(identity)
        nameservers["addresses"] = current
    atomic_dump(a.file, dump(doc))


def cmd_export(a):
    eth = load(a.file)["network"]["ethernets"].get(a.key) or {}
    mac = a.mac or (eth.get("match") or {}).get("macaddress")
    entry = {}
    if mac:
        entry["match"] = {"macaddress": mac}
        entry["set-name"] = a.iface
    entry["addresses"] = a.addrs
    doc = {"network": {"version": 2, "ethernets": {a.key: entry}}}
    header = ("# 由 IPv6 工具导出的独立配置（未应用）。\n"
              "# 仅包含新地址；不要与主配置同时放在 /etc/netplan 下，否则地址会重复。\n")
    atomic_dump(a.out, header + dump(doc))
    os.chmod(a.out, 0o600)

def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)

    f = sub.add_parser("find")
    f.add_argument("--iface", required=True)
    f.add_argument("--mac", default="")
    f.add_argument("--file", default="")

    g = sub.add_parser("gen")
    g.add_argument("--iface", required=True)
    g.add_argument("--key", required=True)
    g.add_argument("--file", required=True)
    g.add_argument("--cur", required=True)
    g.add_argument("--plen", type=int, required=True)
    g.add_argument("--count", type=int, required=True)

    w = sub.add_parser("write")
    w.add_argument("--file", required=True)
    w.add_argument("--key", required=True)
    w.add_argument("--mode", choices=["append", "overwrite"], required=True)
    w.add_argument("--addrs", nargs="+", required=True)

    d = sub.add_parser("dns")
    d.add_argument("--file", required=True)
    d.add_argument("--key", required=True)
    d.add_argument("--dns", nargs="*", default=[])
    d.add_argument("--family", type=int, choices=[4, 6], default=6)
    d.add_argument("--clear", action="store_true")
    e = sub.add_parser("export")
    e.add_argument("--iface", required=True)
    e.add_argument("--key", required=True)
    e.add_argument("--file", required=True)
    e.add_argument("--mac", default="")
    e.add_argument("--out", required=True)
    e.add_argument("--addrs", nargs="+", required=True)

    a = p.parse_args()
    {"find": cmd_find, "gen": cmd_gen, "write": cmd_write, "dns": cmd_dns, "export": cmd_export}[a.cmd](a)

main()
PY

py() { python3 "$TMPPY" "$@"; }

# ---------- 网卡与配置识别 ----------
detect_iface() {
  local dev=""
  dev=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)
  [[ -z $dev ]] && dev=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)
  [[ -z $dev ]] && dev=$(ip -6 -o addr show scope global 2>/dev/null | awk '$2!="lo"{print $2; exit}' || true)
  echo "$dev"
}

refresh_info() {
  IFACE=${IFACE_OPT:-$(detect_iface)}
  if [[ -z $IFACE ]]; then
    echo "无法自动检测网卡，请用 -i 指定" >&2
    return 1
  fi
  MAC=$(cat "/sys/class/net/$IFACE/address" 2>/dev/null || true)
  CUR=$(ip -6 -o addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4; exit}' || true)
  local loc
  loc=$(py find --iface "$IFACE" --mac "$MAC" --file "$FILE_OPT") || return 1
  NETPLAN_FILE=$(sed -n 1p <<< "$loc")
  ETH_KEY=$(sed -n 2p <<< "$loc")
  return 0
}

need_cur() {
  if [[ -z $CUR ]]; then
    echo "$IFACE 上没有全局 IPv6 地址" >&2
    return 1
  fi
}

gen_addrs() {
  py gen --iface "$IFACE" --key "$ETH_KEY" --file "$NETPLAN_FILE" \
         --cur "$CUR" --plen "$PREFIX_LEN" --count "$COUNT"
}

# ---------- 工具函数 ----------
validate() {
  if ! [[ $PREFIX_LEN =~ ^[0-9]+$ ]] || (( PREFIX_LEN < 1 || PREFIX_LEN > 127 )); then
    echo "前缀长度无效，已恢复为 64" >&2; PREFIX_LEN=64
  fi
  if ! [[ $COUNT =~ ^[0-9]+$ ]] || (( COUNT < 1 )); then
    echo "数量无效，已恢复为 1" >&2; COUNT=1
  fi
}

confirm() {
  (( ASSUME_YES )) && return 0
  local r
  read -rp "$1 [y/N] " r || return 1
  [[ $r =~ ^[Yy]$ ]]
}

restart_nic() {
  ip link set dev "$IFACE" down
  sleep 1
  ip link set dev "$IFACE" up
  echo "网卡 $IFACE 已重启"
}

verify() {
  local want=$1 total ok=0 live="" a i
  local -a missing=()
  total=$(grep -c . <<< "$want" || true)
  for i in $(seq 1 30); do
    live=$(ip -6 -o addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)
    ok=0
    while read -r a; do
      [[ -z $a ]] && continue
      grep -Fxq -- "${a%/*}" <<< "$live" && ok=$((ok+1))
    done <<< "$want"
    echo "  等待地址生效... $ok / $total"
    (( ok == total )) && break
    sleep 2
  done
  echo "  最终生效: $ok / $total"
  while read -r a; do
    [[ -z $a ]] && continue
    grep -Fxq -- "${a%/*}" <<< "$live" || missing+=("$a")
  done <<< "$want"
  if (( ${#missing[@]} > 0 )); then
    echo "  未生效地址 ${#missing[@]} 个（前 10 个）:" >&2
    printf '    %s\\n' "${missing[@]:0:10}" >&2
    return 1
  fi
  return 0
}

# 单个地址检测：仅报告 ICMPv6 回显可达性，不把 HTTP 服务响应混作网络连通性。
check_one() {
  local src=${1%/*}
  if ping -6 -c 2 -W 2 -I "$src" "$TARGET" >/dev/null 2>&1; then
    echo "OK $src"
  else
    echo "FAIL $src"
  fi
}

# 并发检测一组地址并汇总
check_connectivity() {
  local list=$1 tmp ok fail
  list=$(grep . <<< "$list" || true)
  [[ -z $list ]] && { echo "没有需要检测的地址"; return 0; }
  tmp=$(mktemp)
  export -f check_one
  export TARGET
  echo "ICMPv6 可达性检测（目标 $TARGET，并发 $JOBS，共 $(grep -c . <<< "$list") 个；目标可能禁 ping）..."
  printf '%s\n' "$list" | xargs -P "$JOBS" -I{} bash -c 'check_one "$1"' _ {} > "$tmp" || true
  ok=$(grep -c '^OK ' "$tmp" || true)
  fail=$(grep -c '^FAIL ' "$tmp" || true)
  echo "  连通: $ok    不通: $fail"
  if (( fail > 0 )); then
    echo "  不通地址（前 20 个）:"
    grep '^FAIL ' "$tmp" | head -n 20 | sed 's/^FAIL /    /'
  fi
  rm -f "$tmp"
  (( fail == 0 ))
}

# 检测网卡上所有全局 IPv6 地址
check_all() {
  refresh_info || return 1
  local list
  list=$(ip -6 -o addr show dev "$IFACE" scope global | awk '{print $4}' | sed 's#/.*##')
  check_connectivity "$list"
}

pause() {
  if [[ -t 0 ]]; then read -rp "按回车继续..." _ || true; fi
}

# ---------- 核心动作 ----------
# $1 = append | overwrite
apply_config() {
  local mode=$1 new bak
  refresh_info || return 1
  need_cur || return 1
  if [[ $mode == overwrite ]]; then
    confirm "覆盖会删除 $NETPLAN_FILE 中条目 $ETH_KEY 的所有 IPv6 地址（保留 IPv4），确认？" \
      || { echo "已取消"; return 0; }
  fi

  new=$(gen_addrs) || return 1
  echo "新生成的地址:"
  sed 's/^/  /' <<< "$new"

  bak="$NETPLAN_FILE.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$NETPLAN_FILE" "$bak"
  echo "已备份到: $bak"

  local -a addrs
  mapfile -t addrs <<< "$new"
  py write --file "$NETPLAN_FILE" --key "$ETH_KEY" --mode "$mode" --addrs "${addrs[@]}"

  if ! netplan generate; then
    cp -a "$bak" "$NETPLAN_FILE"
    echo "netplan 校验失败，已恢复备份" >&2
    return 1
  fi
  if ! netplan apply; then
    echo "netplan apply 失败，正在恢复原配置" >&2
    cp -a "$bak" "$NETPLAN_FILE"
    if netplan generate; then
      netplan apply || echo "警告：原配置已恢复，但重新应用失败，请检查网络状态" >&2
    else
      echo "严重：原配置已恢复，但 netplan generate 仍失败" >&2
    fi
    return 1
  fi
  echo "netplan 已应用"

  if (( RESTART_NIC )); then restart_nic; fi
  verify "$new"
  if (( CHECK_NET )); then
    check_connectivity "$new"
  fi
}

set_ipv6_dns() {
  refresh_info || return 1
  local input bak
  local default_dns="2001:4860:4860::8888 2606:4700:4700::1111"
  echo "请输入 IPv6 DNS 地址（可用空格或逗号分隔多个地址）。"
  echo "默认 DNS：$default_dns"
  echo "直接回车使用默认 DNS；输入 none 清除 IPv6 DNS。"
  read -rp "IPv6 DNS [默认]: " input || return 0
  [[ -z "$input" ]] && input=$default_dns
  confirm "更新 $NETPLAN_FILE 中 $ETH_KEY 的 IPv6 DNS，并保留现有 IPv4 DNS？" || { echo "已取消"; return 0; }
  bak="$NETPLAN_FILE.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$NETPLAN_FILE" "$bak"
  if [[ "$input" == none || "$input" == NONE ]]; then
    py dns --file "$NETPLAN_FILE" --key "$ETH_KEY" --clear
  else
    py dns --file "$NETPLAN_FILE" --key "$ETH_KEY" --dns "$input"
  fi || { cp -a "$bak" "$NETPLAN_FILE"; return 1; }
  if ! netplan generate; then
    cp -a "$bak" "$NETPLAN_FILE"
    echo "Netplan 校验失败，已恢复备份" >&2
    return 1
  fi
  if ! netplan apply; then
    echo "Netplan 应用失败，正在恢复原配置" >&2
    cp -a "$bak" "$NETPLAN_FILE"
    if netplan generate; then
      if ! netplan apply; then
        echo "警告：原配置文件已恢复，但重新应用失败，请检查 DNS/网络状态" >&2
      fi
    else
      echo "严重：原配置文件已恢复，但 netplan generate 仍失败" >&2
    fi
    echo "未重启网卡" >&2
    return 1
  fi
  echo "IPv6 DNS 已写入并由 Netplan 应用；原 IPv4 DNS 保留。"
  echo "提示：应用成功不等于上游 DNS 可达，可用 resolvectl status $IFACE 检查当前解析器。"
}

set_ipv4_dns() {
  refresh_info || return 1
  local input bak
  local default_dns="8.8.8.8 1.1.1.1"
  echo "请输入 IPv4 DNS 地址（可用空格或逗号分隔多个地址）。"
  echo "默认 DNS：$default_dns"
  echo "直接回车使用默认 DNS；输入 none 清除 IPv4 DNS。"
  read -rp "IPv4 DNS [默认]: " input || return 0
  [[ -z "$input" ]] && input=$default_dns
  confirm "更新 $NETPLAN_FILE 中 $ETH_KEY 的 IPv4 DNS，并保留现有 IPv6 DNS？" || { echo "已取消"; return 0; }
  bak="$NETPLAN_FILE.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$NETPLAN_FILE" "$bak"
  if [[ "$input" == none || "$input" == NONE ]]; then
    py dns --file "$NETPLAN_FILE" --key "$ETH_KEY" --family 4 --clear
  else
    py dns --file "$NETPLAN_FILE" --key "$ETH_KEY" --family 4 --dns "$input"
  fi || { cp -a "$bak" "$NETPLAN_FILE"; return 1; }
  if ! netplan generate; then
    cp -a "$bak" "$NETPLAN_FILE"
    echo "Netplan 校验失败，已恢复备份" >&2
    return 1
  fi
  if ! netplan apply; then
    echo "Netplan 应用失败，正在恢复原配置" >&2
    cp -a "$bak" "$NETPLAN_FILE"
    if netplan generate; then
      if ! netplan apply; then
        echo "警告：原配置文件已恢复，但重新应用失败，请检查 DNS/网络状态" >&2
      fi
    else
      echo "严重：原配置文件已恢复，但 netplan generate 仍失败" >&2
    fi
    echo "未重启网卡" >&2
    return 1
  fi
  echo "IPv4 DNS 已写入并由 Netplan 应用；原 IPv6 DNS 保留。"
  echo "提示：应用成功不等于上游 DNS 可达，可用 resolvectl status $IFACE 检查当前解析器。"
}

export_config() {
  refresh_info || return 1
  need_cur || return 1

  local new out
  local -a addrs
  new=$(gen_addrs) || return 1
  mapfile -t addrs <<< "$new"

  out=${EXPORT_OUT:-$HOME/ipv6-$IFACE-$(date +%Y%m%d%H%M%S).yaml}
  py export --iface "$IFACE" --key "$ETH_KEY" --file "$NETPLAN_FILE" \
            --mac "$MAC" --out "$out" --addrs "${addrs[@]}"

  echo "新地址:"
  sed 's/^/  /' <<< "$new"
  echo "已导出独立配置: $out （未应用，主配置未改动）"
  echo "在其他机器使用: 复制到 /etc/netplan/ 后执行 netplan apply"
}

restore_backup() {
  refresh_info || return 1
  local -a baks
  mapfile -t baks < <(ls -1t "$NETPLAN_FILE".bak.* 2>/dev/null || true)
  if (( ${#baks[@]} == 0 )); then
    echo "没有可用备份"
    return 0
  fi
  local i=1 b n
  for b in "${baks[@]}"; do
    echo "  $i) $b"
    i=$((i+1))
  done
  read -rp "选择要恢复的备份编号（回车取消）: " n || return 0
  if ! [[ $n =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#baks[@]} )); then
    echo "已取消"; return 0
  fi
  b=${baks[$((n-1))]}
  confirm "用 $b 覆盖当前 $NETPLAN_FILE？" || { echo "已取消"; return 0; }
  cp -a "$NETPLAN_FILE" "$NETPLAN_FILE.before-restore.$(date +%s)"
  cp -a "$b" "$NETPLAN_FILE"
  netplan generate && netplan apply && echo "已恢复并应用"
}

set_options() {
  local v
  read -rp "网卡 [当前: ${IFACE_OPT:-自动}]（回车保持，输入 auto 恢复自动）: " v || true
  if [[ $v == auto ]]; then
    IFACE_OPT=""
  elif [[ -n $v ]]; then
    IFACE_OPT=$v
  fi
  read -rp "前缀长度 [当前: $PREFIX_LEN]: " v || true
  if [[ -n $v ]]; then PREFIX_LEN=$v; fi
  read -rp "生成数量 [当前: $COUNT]: " v || true
  if [[ -n $v ]]; then COUNT=$v; fi
  read -rp "应用后重启网卡 y/n [当前: $([[ $RESTART_NIC == 1 ]] && echo y || echo n)]: " v || true
  case $v in
    y|Y) RESTART_NIC=1 ;;
    n|N) RESTART_NIC=0 ;;
  esac
  validate
}

ask_count() {
  local v
  read -rp "生成数量 [默认: $COUNT]: " v || true
  if [[ -n $v ]]; then COUNT=$v; validate; fi
}

run() { "$@" || true; pause; }

# ---------- 交互面板 ----------
menu() {
  while true; do
    echo
    echo "================ IPv6 随机地址工具 ================"
    if refresh_info 2>/dev/null; then
      echo " 网卡:     $IFACE  (MAC: ${MAC:-未知})"
      echo " 当前地址: ${CUR:-无}"
      echo " 配置文件: $NETPLAN_FILE  (条目: $ETH_KEY)"
    else
      echo " 网卡或配置文件未识别（可在设置中指定网卡，或用 -f 指定文件）"
    fi
    echo " 设置:     前缀 /$PREFIX_LEN  数量 $COUNT  重启网卡 $([[ $RESTART_NIC == 1 ]] && echo 是 || echo 否)"
    echo "---------------------------------------------------"
    echo " 1) 追加模式：生成并追加到配置"
    echo " 2) 覆盖模式：替换配置中的 IPv6 地址（保留 IPv4）"
    echo " 3) 导出独立配置文件（不改动主配置）"
    echo " 4) 修改设置"
    echo " 5) 查看当前 netplan 配置"
    echo " 6) 从备份恢复"
    echo " 7) 检测所有 IPv6 地址的连通性"
    echo " 8) 配置 IPv6 DNS"
    echo " 9) 配置 IPv4 DNS"
    echo " 0) 退出"
    read -rp "请选择: " c || exit 0
    case $c in
      1) ask_count; run apply_config append ;;
      2) ask_count; run apply_config overwrite ;;
      3) ask_count; run export_config ;;
      4) set_options ;;
      5) if [[ -n $NETPLAN_FILE ]]; then cat "$NETPLAN_FILE"; else echo "未找到配置文件"; fi; pause ;;
      6) run restore_backup ;;
      7) run check_all ;;
      8) run set_ipv6_dns ;;
      9) run set_ipv4_dns ;;
      0) exit 0 ;;
      *) echo "无效选择" ;;
    esac
  done
}

# ---------- 入口 ----------
while getopts "m:p:n:ri:f:o:yhNt:" opt; do
  case $opt in
    m) MODE=$OPTARG ;;
    p) PREFIX_LEN=$OPTARG ;;
    n) COUNT=$OPTARG ;;
    r) RESTART_NIC=1 ;;
    i) IFACE_OPT=$OPTARG ;;
    f) FILE_OPT=$OPTARG ;;
    o) EXPORT_OUT=$OPTARG ;;
    y) ASSUME_YES=1 ;;
    N) CHECK_NET=0 ;;
    t) TARGET=$OPTARG ;;
    h) usage ;;
    *) usage 1 ;;
  esac
done

[[ $EUID -eq 0 ]] || { echo "请用 root 运行" >&2; exit 1; }
validate

if [[ -z $MODE ]]; then
  menu
else
  case $MODE in
    append|overwrite) apply_config "$MODE" ;;
    export)           export_config ;;
    check)            check_all ;;
    *)                echo "无效模式: $MODE" >&2; usage 1 ;;
  esac
fi
