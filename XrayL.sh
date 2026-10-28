#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
VERSION="$(cat "${SCRIPT_DIR}/VERSION" 2>/dev/null || printf 'dev')"
XRAY_VERSION="${XRAY_VERSION:-25.3.6}"
DEFAULT_START_PORT=21090
DEFAULT_SOCKS_USERNAME="socksadmin"
DEFAULT_WS_PATH="/ws"
DEFAULT_UUID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)"
CONFIG_DIR="/etc/xrayL"
CONFIG_FILE="${CONFIG_DIR}/config.json"
LOG_DIR="/var/log/xrayL"
SERVICE_FILE="/etc/systemd/system/xrayL.service"
BIN="/usr/local/bin/xrayL"

log() { printf '[XrayL] %s\n' "$*"; }
die() { log "错误：$*" >&2; exit 1; }

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "请使用 root 或 sudo 运行。"
  command -v systemctl >/dev/null 2>&1 || die "当前系统未检测到 systemd。"
  command -v python3 >/dev/null 2>&1 || die "缺少 python3，请先安装。"
  getent group nogroup >/dev/null 2>&1 || die "当前系统缺少 nogroup 组；请确认目标系统为 Debian/Ubuntu。"
}

install_dependencies() {
  if ! command -v unzip >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update
      DEBIAN_FRONTEND=noninteractive apt-get install -y unzip curl ca-certificates
    else
      die "当前安装脚本仅支持 Debian/Ubuntu，请手动安装 unzip、curl、ca-certificates。"
    fi
  fi
}

install_xray() {
  install_dependencies
  local arch asset tmpdir
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64) asset="Xray-linux-64.zip" ;;
    aarch64|arm64) asset="Xray-linux-arm64-v8a.zip" ;;
    *) die "暂不支持 CPU 架构：$arch" ;;
  esac

  tmpdir="$(mktemp -d)"
  local url="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/${asset}"
  log "下载 Xray-core v${XRAY_VERSION}（${arch}）"
  if ! curl --fail --location --retry 3 --connect-timeout 15 "$url" -o "$tmpdir/xray.zip"; then
    rm -rf "$tmpdir"
    die "下载 Xray-core 失败，请检查版本号、网络或 GitHub 可用性。"
  fi
  if ! unzip -oq "$tmpdir/xray.zip" xray -d "$tmpdir"; then
    rm -rf "$tmpdir"
    die "解压 Xray-core 失败。"
  fi
  install -m 0755 "$tmpdir/xray" "$BIN"
  rm -rf "$tmpdir"
  "$BIN" version
}

prepare_service() {
  install -d -o nobody -g nogroup -m 0750 "$CONFIG_DIR" "$LOG_DIR"
  touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
  chown nobody:nogroup "$LOG_DIR/access.log" "$LOG_DIR/error.log"
  chmod 0640 "$LOG_DIR/access.log" "$LOG_DIR/error.log"

  cat >"$SERVICE_FILE" <<'UNIT'
[Unit]
Description=XrayL Proxy Service
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=nobody
Group=nogroup
ExecStart=/usr/local/bin/xrayL run -config /etc/xrayL/config.json
Restart=on-failure
RestartSec=3
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=/var/log/xrayL

[Install]
WantedBy=multi-user.target
UNIT

  systemctl daemon-reload
  systemctl enable xrayL.service
}

valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 ))
}

config_xray() {
  local config_type="$1" start_port count username password uuid ws_path
  [[ "$config_type" == "socks" || "$config_type" == "vmess" ]] || die "仅支持 socks 或 vmess。"

  read -r -p "起始端口（默认 ${DEFAULT_START_PORT}）: " start_port
  start_port="${start_port:-$DEFAULT_START_PORT}"
  valid_port "$start_port" || die "端口必须是 1-65535 的整数。"

  read -r -p "生成几个入站端口（默认 1）: " count
  count="${count:-1}"
  [[ "$count" =~ ^[1-9][0-9]*$ ]] || die "数量必须是正整数。"
  (( start_port + count - 1 <= 65535 )) || die "端口范围超出 65535。"

  username="" password="" uuid="" ws_path=""
  if [[ "$config_type" == "socks" ]]; then
    read -r -p "SOCKS 账号（默认 ${DEFAULT_SOCKS_USERNAME}）: " username
    username="${username:-$DEFAULT_SOCKS_USERNAME}"
    read -r -s -p "SOCKS 密码（留空则随机生成）: " password
    printf '\n'
    if [[ -z "$password" ]]; then
      password="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
    fi
  else
    read -r -p "UUID（默认随机）: " uuid
    uuid="${uuid:-$DEFAULT_UUID}"
    [[ "$uuid" =~ ^[0-9a-fA-F-]{36}$ ]] || die "UUID 格式无效。"
    read -r -p "WebSocket 路径（默认 ${DEFAULT_WS_PATH}）: " ws_path
    ws_path="${ws_path:-$DEFAULT_WS_PATH}"
    [[ "$ws_path" == /* ]] || die "WebSocket 路径必须以 / 开头。"
  fi

  install -d -o nobody -g nogroup -m 0750 "$CONFIG_DIR" "$LOG_DIR"
  touch "$LOG_DIR/access.log" "$LOG_DIR/error.log"
  chown nobody:nogroup "$LOG_DIR/access.log" "$LOG_DIR/error.log"
  chmod 0640 "$LOG_DIR/access.log" "$LOG_DIR/error.log"

  CONFIG_TYPE="$config_type" START_PORT="$start_port" COUNT="$count" \
    SOCKS_USERNAME="$username" SOCKS_PASSWORD="$password" UUID="$uuid" WS_PATH="$ws_path" \
    CONFIG_FILE="$CONFIG_FILE" python3 <<'PY'
import grp, json, os, tempfile
kind = os.environ["CONFIG_TYPE"]
start = int(os.environ["START_PORT"])
count = int(os.environ["COUNT"])
inbounds = []
for i in range(count):
    port = start + i
    inbound = {
        "listen": "0.0.0.0",
        "port": port,
        "protocol": kind,
        "tag": f"{kind}-{port}",
        "settings": {},
    }
    if kind == "socks":
        inbound["settings"] = {
            "auth": "password",
            "udp": True,
            "accounts": [{
                "user": os.environ["SOCKS_USERNAME"],
                "pass": os.environ["SOCKS_PASSWORD"],
            }],
        }
    else:
        inbound["settings"] = {
            "clients": [{"id": os.environ["UUID"], "alterId": 0}]
        }
        inbound["streamSettings"] = {
            "network": "ws",
            "wsSettings": {"path": os.environ["WS_PATH"]},
        }
    inbounds.append(inbound)
config = {
    "log": {
        "access": "/var/log/xrayL/access.log",
        "error": "/var/log/xrayL/error.log",
        "loglevel": "warning",
    },
    "inbounds": inbounds,
    "outbounds": [{"protocol": "freedom", "tag": "direct"}],
}
path = os.environ["CONFIG_FILE"]
fd, tmp = tempfile.mkstemp(prefix=".config.", dir=os.path.dirname(path), text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(config, f, indent=2)
        f.write("\n")
    os.chmod(tmp, 0o640)
    os.chown(tmp, 0, grp.getgrnam("nogroup").gr_gid)
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
PY

  "$BIN" run -test -config "$CONFIG_FILE"
  if ! systemctl restart xrayL.service; then
    journalctl -u xrayL.service -n 60 --no-pager || true
    die "XrayL 服务重启失败。"
  fi
  if ! systemctl is-active --quiet xrayL.service; then
    journalctl -u xrayL.service -n 60 --no-pager || true
    die "XrayL 服务未进入 active 状态。"
  fi

  log "配置生成完成：类型=$config_type，端口范围=$start_port-$((start_port + count - 1))"
  if [[ "$config_type" == "socks" ]]; then
    log "SOCKS 用户名：$username"
    log "SOCKS 密码：$password"
  else
    log "VMess UUID：$uuid"
    log "WebSocket 路径：$ws_path"
  fi
  log "服务监听 0.0.0.0；请确认云厂商防火墙已放行对应 TCP 端口。"
}

main() {
  require_root
  if [[ ! -x "$BIN" ]]; then
    install_xray
  else
    log "检测到已有 XrayL 二进制，跳过覆盖；版本如下："
    "$BIN" version || true
  fi
  prepare_service

  local config_type="${1:-}"
  if [[ -z "$config_type" ]]; then
    read -r -p "选择节点类型（socks/vmess，默认 socks）: " config_type
    config_type="${config_type:-socks}"
  fi
  config_xray "$config_type"
}

if [[ "${1:-}" == "--version" ]]; then
  echo "$VERSION"
  exit 0
fi
main "$@"
