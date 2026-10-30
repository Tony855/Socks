#!/usr/bin/env bash
# XrayL configuration utility
# Version: 2.5.2
# Change log: see CHANGELOG.md in repository.

SCRIPT_VERSION="2.5.2"
# -----------------------------------------------------------------------------
# Shared helpers: diagnostics, dependency checks, and safe entry-point behavior
# -----------------------------------------------------------------------------
log_info() { printf '[INFO] %s\n' "$*"; }
log_warn() { printf '[WARN] %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

require_command() {
    local command_name="${1:-}"
    if [[ -z "$command_name" ]] || ! command -v "$command_name" >/dev/null 2>&1; then
        log_error "缺少必要命令: ${command_name:-<empty>}"
        return 1
    fi
}

require_root() {
    if (( EUID != 0 )); then
        log_error "此操作需要 root 权限，请使用 sudo 或 root 账户运行"
        return 1
    fi
}

validate_port_range() {
    local start="${1:-}" count="${2:-}"
    [[ "$start" =~ ^[0-9]+$ && "$count" =~ ^[0-9]+$ ]] || return 1
    (( start >= 1 && start <= 65535 && count >= 1 && count <= 1000 )) || return 1
    (( start + count - 1 <= 65535 ))
}


xml_escape() {
    sed -e 's/\&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}

url_encode() {
    jq -nr --arg value "${1:-}" '$value | @uri'
}

DEFAULT_START_PORT=21080                         # 默认 SOCKS5 起始端口
DEFAULT_WS_PATH="/ws"                            # 默认ws路径
DEFAULT_HTTP_PATH="/http"                        # 默认http路径
DEFAULT_UUID=$(cat /proc/sys/kernel/random/uuid) # 默认随机UUID
# Public connection address is deliberately separate from local interface/listener addresses.
# All exported client endpoints use the first detected public IPv4 address.
PUBLIC_IPV4=""
IP_ADDRESSES=()                                  # local address list retained for legacy display only
CONFIG_BASE_DIR="./xrayL"                        # 配置文件基础目录

# 全局变量存储认证信息
PROXY_USER=""
PROXY_PASS=""
UUID=""
WS_PATH=""
HTTP_PATH=""
ALLOWED_TRANSPORTS=""
START_PORT=""


# Return a public IPv4 address only. Private, loopback, link-local, CGNAT,
# documentation, multicast and reserved IPv4 ranges are rejected.
is_public_ipv4() {
    local ip="$1" a b c d
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}; c=${BASH_REMATCH[3]}; d=${BASH_REMATCH[4]}
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
    (( a != 0 && a != 10 && a != 127 && a < 224 )) || return 1
    (( a != 169 || b != 254 )) || return 1
    (( a != 172 || b < 16 || b > 31 )) || return 1
    (( a != 192 || b != 168 )) || return 1
    (( a != 100 || b < 64 || b > 127 )) || return 1
    (( a != 192 || b != 0 || c != 0 )) || return 1
    (( a != 192 || b != 0 || c != 2 )) || return 1
    (( a != 192 || b != 88 || c != 99 )) || return 1
    (( a != 198 || (b != 18 && b != 19) )) || return 1
    (( a != 198 || b != 51 || c != 100 )) || return 1
    (( a != 203 || b != 0 || c != 113 )) || return 1
    return 0
}

# Select the public IPv4 used for client-facing endpoints.
# By default the first public IPv4 found on local interfaces is skipped and the
# next public IPv4 is used. Set SKIP_FIRST_PUBLIC_IPV4=0 to use the first one.
# An explicit PUBLIC_IPV4_OVERRIDE always wins over both rules.
detect_public_ipv4() {
    local candidate source skip_first="${SKIP_FIRST_PUBLIC_IPV4:-1}" first_ip=""
    if [[ -n "${PUBLIC_IPV4_OVERRIDE:-}" ]]; then
        if is_public_ipv4 "$PUBLIC_IPV4_OVERRIDE"; then
            printf '%s\n' "$PUBLIC_IPV4_OVERRIDE"
            return 0
        fi
        echo "错误：PUBLIC_IPV4_OVERRIDE 不是有效的公网 IPv4 地址" >&2
        return 1
    fi

    if command -v ip >/dev/null 2>&1; then
        while IFS= read -r candidate; do
            candidate=${candidate%%/*}
            is_public_ipv4 "$candidate" || continue
            if [[ "$skip_first" == "1" && -z "$first_ip" ]]; then
                first_ip="$candidate"
                echo "已跳过第一个公网 IPv4：$first_ip" >&2
                continue
            fi
            printf '%s\n' "$candidate"
            return 0
        done < <(ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}')
    fi

    for source in https://api.ipify.org https://ipv4.icanhazip.com https://checkip.amazonaws.com; do
        if command -v curl >/dev/null 2>&1; then
            candidate=$(curl -4 -fsS --connect-timeout 3 --max-time 6 "$source" 2>/dev/null | tr -d '[:space:]' || true)
            # Never fall back to the skipped address, even if discovery reports it.
            if is_public_ipv4 "$candidate" && [[ "$candidate" != "$first_ip" ]]; then
                printf '%s\n' "$candidate"
                return 0
            fi
        fi
    done

    if [[ -n "$first_ip" ]]; then
        echo "错误：除第一个公网 IPv4 ($first_ip) 外未找到其他可用公网 IPv4。可设置 PUBLIC_IPV4_OVERRIDE=你的公网IPv4，或 SKIP_FIRST_PUBLIC_IPV4=0 后重试。" >&2
    else
        echo "错误：无法自动检测公网 IPv4。请设置 PUBLIC_IPV4_OVERRIDE=你的公网IPv4 后重试。" >&2
    fi
    return 1
}

initialize_server_addresses() {
    PUBLIC_IPV4=$(detect_public_ipv4) || return 1
    # Bind all proxy listeners on IPv4 wildcard so routing/NAT can reach them;
    # never bind a listener to the public endpoint as if it were a local address.
    IP_ADDRESSES=("0.0.0.0")
    echo "对外连接服务器 IPv4：$PUBLIC_IPV4"
}

detect_group() {
    if grep -q '^nobody:' /etc/group; then
        echo "nobody"
    elif grep -q '^nogroup:' /etc/group; then
        echo "nogroup"
    else
        echo "root"
        echo "警告：未找到标准无主组，使用 root 组可能存在安全风险" >&2
    fi
}

install_xray() {
    echo "安装最新版 Xray..."
    
    # Preserve existing logs; only create missing paths and repair required permissions.
    TARGET_GROUP=$(id -gn nobody 2>/dev/null || detect_group)
    if ! install -d -o nobody -g "$TARGET_GROUP" -m 0750 /var/log/xrayL; then
        echo "错误：无法创建或设置日志目录权限" >&2
        return 1
    fi
    if ! touch /var/log/xrayL/access.log /var/log/xrayL/error.log; then
        echo "错误：无法创建 XrayL 日志文件" >&2
        return 1
    fi
    if ! chown nobody:"$TARGET_GROUP" /var/log/xrayL/access.log /var/log/xrayL/error.log ||
       ! chmod 0640 /var/log/xrayL/access.log /var/log/xrayL/error.log; then
        echo "错误：日志文件权限设置失败，请检查系统账户和目录权限" >&2
        return 1
    fi
    
    # 安装依赖
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update
        apt-get install unzip jq wget curl qrencode -y
    elif command -v yum >/dev/null 2>&1; then
        yum install unzip jq wget curl qrencode -y
    else
        echo "错误：不支持的包管理器" >&2
        exit 1
    fi
    
    # 使用官方脚本安装最新版Xray
    echo "使用官方脚本安装最新版Xray..."
    bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
    
    # 检查安装是否成功
    if [ ! -f "/usr/local/bin/xray" ]; then
        echo "错误：Xray安装失败，尝试备用安装方法..." >&2
        # 备用安装方法
        LATEST_VERSION=$(curl -s https://api.github.com/repos/XTLS/Xray-core/releases/latest | grep '"tag_name":' | sed -E 's/.*\"([^\"]+)\".*/\1/')
        if [ -z "$LATEST_VERSION" ]; then
            LATEST_VERSION="v1.8.11"
        fi
        
        DOWNLOAD_URL="https://github.com/XTLS/Xray-core/releases/download/${LATEST_VERSION}/Xray-linux-64.zip"
        echo "下载Xray: $DOWNLOAD_URL"
        wget -q "$DOWNLOAD_URL" -O Xray-linux-64.zip
        
        if [ $? -ne 0 ]; then
            echo "错误：Xray下载失败" >&2
            exit 1
        fi
        
        unzip -q Xray-linux-64.zip
        mv xray /usr/local/bin/xrayL
        chmod +x /usr/local/bin/xrayL
        # 创建符号链接
        ln -sf /usr/local/bin/xrayL /usr/local/bin/xray
    else
        # 创建符号链接以兼容脚本
        ln -sf /usr/local/bin/xray /usr/local/bin/xrayL
    fi
    
    # 创建systemd服务
    cat <<EOF >/etc/systemd/system/xrayL.service
[Unit]
Description=XrayL Service
After=network.target

[Service]
ExecStart=/usr/local/bin/xrayL run -config /etc/xrayL/config.json
Restart=on-failure
User=nobody
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    
    systemctl daemon-reload
    systemctl enable xrayL.service
    echo "Xray 安装完成."
}

install_bbr() {
    echo "安装 BBR 暴力加速..."
    
    # 检查是否已安装
    if lsmod | grep -q bbr; then
        echo "BBR 已经安装并启用"
        return 0
    fi
    
    # 安装BBR
    wget --no-check-certificate -O bbr.sh https://github.com/teddysun/across/raw/master/bbr.sh
    chmod +x bbr.sh
    ./bbr.sh
    
    echo -e "\033[33mBBR 安装完成，需要重启系统生效。\033[0m"
    read -p "是否立即重启系统? (y/N): " REBOOT_NOW
    if [[ $REBOOT_NOW =~ ^[Yy]$ ]]; then
        echo "系统即将重启..."
        reboot
    else
        echo "请稍后手动重启系统以使BBR生效"
    fi
}

enable_bbr_manual() {
    echo "手动开启 BBR 加速..."
    
    # 检查当前拥塞控制算法
    CURRENT_CC=$(sysctl net.ipv4.tcp_congestion_control | awk '{print $3}')
    if [ "$CURRENT_CC" = "bbr" ]; then
        echo "BBR 已经启用"
        return 0
    fi
    
    # 启用BBR
    echo "net.core.default_qdisc=fq" >> /etc/sysctl.conf
    echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf
    
    # 应用设置
    sysctl -p
    
    echo -e "\033[32mBBR 已启用，建议重启系统以确保设置完全生效\033[0m"
    
    # 验证
    echo "当前拥塞控制算法:"
    sysctl net.ipv4.tcp_congestion_control
    
    echo "BBR 模块状态:"
    lsmod | grep bbr
}

generate_config_files() {
    local config_type=$1
    local share_dir=$2
    local share_file=$3
    
    # 创建各种格式的配置目录
    mkdir -p "$share_dir/json"
    mkdir -p "$share_dir/clients"
    mkdir -p "$share_dir/qrcodes"
    mkdir -p "$share_dir/import"
    
    # 生成时间戳
    local timestamp=$(date +%Y%m%d_%H%M%S)
    
    case $config_type in
        "socks")
            generate_socks_configs "$share_dir" "$timestamp"
            ;;
        "vmess")
            generate_vmess_configs "$share_dir" "$timestamp"
            ;;
        "http")
            generate_http_configs "$share_dir" "$timestamp"
            ;;
    esac
    
    echo -e "\033[32m=== 配置文件已生成 ===\033[0m"
    echo "文本格式: $share_file"
    echo "JSON格式: $share_dir/json/"
    echo "客户端配置: $share_dir/clients/"
    echo "二维码: $share_dir/qrcodes/"
    echo "导入文件: $share_dir/import/"
}

generate_socks_configs() {
    local share_dir="$1" timestamp="$2"
    local json_file="$share_dir/json/socks_config_$timestamp.json"
    local proxifier_file="$share_dir/clients/socks_proxifier_$timestamp.ppx"
    local import_file="$share_dir/import/socks_import_$timestamp.txt"
    local tmp_servers="$share_dir/json/.socks_servers_$timestamp.jsonl"
    local auth_enabled=false user_uri="" pass_uri="" xml_user="" xml_pass=""
    [[ -n "$PROXY_USER" ]] && auth_enabled=true
    if [[ "$auth_enabled" == true ]]; then
        user_uri=$(url_encode "$PROXY_USER") || return 1
        pass_uri=$(url_encode "$PROXY_PASS") || return 1
        xml_user=$(printf '%s' "$PROXY_USER" | xml_escape)
        xml_pass=$(printf '%s' "$PROXY_PASS" | xml_escape)
    fi

    : > "$tmp_servers"
    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        local current_port=$((START_PORT + i))
        jq -cn --arg server "$PUBLIC_IPV4" --argjson port "$current_port" \
            --arg user "$PROXY_USER" --arg pass "$PROXY_PASS" --argjson auth "$auth_enabled" \
            '{server:$server,port:$port,udp:true} + (if $auth then {username:$user,password:$pass} else {} end)' \
            >> "$tmp_servers" || { rm -f "$tmp_servers"; return 1; }
    done
    jq -s --arg timestamp "$(date -Iseconds)" --argjson auth "$auth_enabled" \
        --arg user "$PROXY_USER" --arg pass "$PROXY_PASS" \
        '{protocol:"socks5",timestamp:$timestamp,
          authentication:({enabled:$auth} + (if $auth then {username:$user,password:$pass} else {} end)),
          servers:.}' "$tmp_servers" > "$json_file" || { rm -f "$tmp_servers"; return 1; }
    rm -f "$tmp_servers"

    cat > "$proxifier_file" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<ProxifierProfile version="101" platform="Windows">
    <Options><Resolve>1</Resolve><Mode>5</Mode><Logging>0</Logging></Options>
    <ProxyList>
XML
    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        local current_port=$((START_PORT + i))
        {
            printf '        <Proxy id="%s" type="SOCKS5">\n' "$((i + 1))"
            printf '            <Address>%s</Address>\n            <Port>%s</Port>\n            <Options>48</Options>\n' "$PUBLIC_IPV4" "$current_port"
            if [[ "$auth_enabled" == true ]]; then
                printf '            <Authentication><Username>%s</Username><Password>%s</Password></Authentication>\n' "$xml_user" "$xml_pass"
            fi
            printf '        </Proxy>\n'
        } >> "$proxifier_file"
    done
    cat >> "$proxifier_file" <<'XML'
    </ProxyList>
    <RuleList>
        <Rule enabled="true"><Name>Localhost</Name><Targets>localhost;127.0.0.1</Targets><Action>Direct</Action></Rule>
        <Rule enabled="true"><Name>Default</Name><Action>Proxy</Action></Rule>
    </RuleList>
</ProxifierProfile>
XML

    : > "$import_file"
    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        local current_port=$((START_PORT + i)) link
        if [[ "$auth_enabled" == true ]]; then
            link="socks5://$user_uri:$pass_uri@$PUBLIC_IPV4:$current_port"
        else
            link="socks5://$PUBLIC_IPV4:$current_port"
        fi
        printf '%s\n' "$link" >> "$import_file"
        if command -v qrencode >/dev/null 2>&1; then
            qrencode -s 6 -l H -o "$share_dir/qrcodes/socks_$((i + 1))_$timestamp.png" "$link"
        fi
    done
}

generate_vmess_configs() {
    local share_dir=$1
    local timestamp=$2
    
    # JSON格式配置文件
    local json_file="$share_dir/json/vmess_config_$timestamp.json"
    
    # 开始写入JSON文件
    cat > "$json_file" <<EOF
{
    "protocol": "vmess",
    "timestamp": "$(date -Iseconds)",
    "uuid": "$UUID",
    "websocket_path": "$WS_PATH",
    "servers": [
EOF
    
    # 写入服务器列表
    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        local current_port=$((START_PORT + i))
        local current_ip=$PUBLIC_IPV4
        
        # 判断是否需要添加逗号
        if [ $i -gt 0 ]; then
            echo "," >> "$json_file"
        fi
        
        # 生成VMess配置
        local vmess_json=$(cat <<VMESS
{
  "v": "2",
  "ps": "XrayL-${current_ip}-${current_port}",
  "add": "$current_ip",
  "port": "$current_port",
  "id": "$UUID",
  "aid": "0",
  "scy": "auto",
  "net": "ws",
  "type": "none",
  "host": "",
  "path": "$WS_PATH",
  "tls": ""
}
VMESS
        )
        local vmess_base64=$(echo "$vmess_json" | base64 -w 0)
        
        cat >> "$json_file" <<EOF
        {
            "server": "$current_ip",
            "port": $current_port,
            "uuid": "$UUID",
            "path": "$WS_PATH",
            "vmess_link": "vmess://$vmess_base64"
        }
EOF
    done
    
    # 结束JSON文件
    cat >> "$json_file" <<EOF
    ]
}
EOF

    # 生成v2rayN配置文件
    local v2rayn_file="$share_dir/clients/v2rayn_config_$timestamp.json"
    cat > "$v2rayn_file" <<EOF
{
    "version": "1.0",
    "remarks": "XrayL VMess 配置",
    "servers": [
EOF

    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        local current_port=$((START_PORT + i))
        local current_ip=$PUBLIC_IPV4
        
        # 判断是否需要添加逗号
        if [ $i -gt 0 ]; then
            echo "," >> "$v2rayn_file"
        fi
        
        cat >> "$v2rayn_file" <<EOF
        {
            "address": "$current_ip",
            "port": $current_port,
            "id": "$UUID",
            "alterId": 0,
            "security": "auto",
            "network": "ws",
            "path": "$WS_PATH",
            "remarks": "服务器 $((i + 1)) - $current_ip"
        }
EOF
    done

    cat >> "$v2rayn_file" <<EOF
    ]
}
EOF

    # 生成导入文件
    local import_file="$share_dir/import/vmess_import_$timestamp.txt"
    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        local current_port=$((START_PORT + i))
        local current_ip=$PUBLIC_IPV4
        
        local vmess_json=$(cat <<VMESS
{
  "v": "2",
  "ps": "XrayL-${current_ip}-${current_port}",
  "add": "$current_ip",
  "port": "$current_port",
  "id": "$UUID",
  "aid": "0",
  "scy": "auto",
  "net": "ws",
  "type": "none",
  "host": "",
  "path": "$WS_PATH",
  "tls": ""
}
VMESS
        )
        local vmess_base64=$(echo "$vmess_json" | base64 -w 0)
        echo "vmess://$vmess_base64" >> "$import_file"
    done

    # 生成二维码
    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        local current_port=$((START_PORT + i))
        local current_ip=$PUBLIC_IPV4
        
        local vmess_json=$(cat <<VMESS
{
  "v": "2",
  "ps": "XrayL-${current_ip}-${current_port}",
  "add": "$current_ip",
  "port": "$current_port",
  "id": "$UUID",
  "aid": "0",
  "scy": "auto",
  "net": "ws",
  "type": "none",
  "host": "",
  "path": "$WS_PATH",
  "tls": ""
}
VMESS
        )
        local vmess_base64=$(echo "$vmess_json" | base64 -w 0)
        local qr_file="$share_dir/qrcodes/vmess_$((i + 1))_$timestamp.png"
        
        if command -v qrencode >/dev/null 2>&1; then
            qrencode -s 6 -l H -o "$qr_file" "vmess://$vmess_base64"
            echo "二维码已生成: $qr_file"
        else
            echo "提示: 安装 qrencode 可以生成二维码: apt-get install qrencode 或 yum install qrencode"
            break
        fi
    done
}

generate_http_configs() {
    local share_dir="$1" timestamp="$2"
    local json_file="$share_dir/json/http_config_$timestamp.json"
    local import_file="$share_dir/import/http_import_$timestamp.txt"
    local tmp_servers="$share_dir/json/.http_servers_$timestamp.jsonl"
    local auth_enabled=false user_uri="" pass_uri=""
    [[ -n "$PROXY_USER" ]] && auth_enabled=true
    if [[ "$auth_enabled" == true ]]; then
        user_uri=$(url_encode "$PROXY_USER") || return 1
        pass_uri=$(url_encode "$PROXY_PASS") || return 1
    fi

    : > "$tmp_servers"
    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        local current_port=$((START_PORT + i))
        jq -cn --arg server "$PUBLIC_IPV4" --argjson port "$current_port" \
            --arg user "$PROXY_USER" --arg pass "$PROXY_PASS" --arg path "$HTTP_PATH" --argjson auth "$auth_enabled" \
            '{server:$server,port:$port,path:$path} + (if $auth then {username:$user,password:$pass} else {} end)' \
            >> "$tmp_servers" || { rm -f "$tmp_servers"; return 1; }
    done
    jq -s --arg timestamp "$(date -Iseconds)" --arg path "$HTTP_PATH" --argjson auth "$auth_enabled" \
        --arg user "$PROXY_USER" --arg pass "$PROXY_PASS" \
        '{protocol:"http",timestamp:$timestamp,http_path:$path,
          authentication:({enabled:$auth} + (if $auth then {username:$user,password:$pass} else {} end)),
          servers:.}' "$tmp_servers" > "$json_file" || { rm -f "$tmp_servers"; return 1; }
    rm -f "$tmp_servers"

    : > "$import_file"
    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        local current_port=$((START_PORT + i)) link
        if [[ "$auth_enabled" == true ]]; then
            link="http://$user_uri:$pass_uri@$PUBLIC_IPV4:$current_port"
        else
            link="http://$PUBLIC_IPV4:$current_port"
        fi
        printf '%s\n' "$link" >> "$import_file"
        if command -v qrencode >/dev/null 2>&1; then
            qrencode -s 6 -l H -o "$share_dir/qrcodes/http_$((i + 1))_$timestamp.png" "$link"
        fi
    done
}


# Build valid Xray JSON. Xray's native configuration format is JSON, not TOML.
# Xray detects JSON format from the file extension when -format is not set.
# Keep staged config files suffixed with .json so current Xray releases can test them.
create_staged_config_path() {
    local runtime_config="${1:-/etc/xrayL/config.json}"
    mktemp --suffix=.json "${runtime_config}.XXXXXX"
}

generate_runtime_config() {
    local config_type="${1:-}" start_port="${2:-}" port_count="${3:-}" output_file="${4:-}"
    local temp_dir inbound_file port_index port tag
    case "$config_type" in socks|vmess|http) ;; *) log_error "不支持的运行配置类型"; return 1 ;; esac
    validate_port_range "$start_port" "$port_count" || { log_error "运行配置端口范围无效"; return 1; }
    [[ -n "$output_file" ]] || { log_error "运行配置输出路径不能为空"; return 1; }
    require_command jq || return 1
    if [[ "$config_type" == "vmess" && ! "${PROXY_UUID_OVERRIDE:-${UUID:-}}" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]; then
        log_error "VMess UUID 格式无效"
        return 1
    fi
    temp_dir=$(mktemp -d) || return 1

    for ((port_index = 0; port_index < port_count; port_index++)); do
        port=$((start_port + port_index))
        tag="in-$port"
        inbound_file="$temp_dir/inbound_$port_index.json"
        if ! jq -n \
            --arg protocol "$config_type" \
            --arg tag "$tag" \
            --arg user "${PROXY_USER:-}" \
            --arg password "${PROXY_PASS:-}" \
            --arg uuid "${UUID:-}" \
            --arg ws_path "${WS_PATH:-/ws}" \
            --arg udp_ip "${PUBLIC_IPV4:-0.0.0.0}" \
            --argjson port "$port" '
            {
              listen: "0.0.0.0",
              port: $port,
              protocol: $protocol,
              tag: $tag,
              settings: (if $protocol == "socks" then
                  (if $user != "" then
                    {auth:"password", accounts:[{user:$user, pass:$password}], udp:true, ip:$udp_ip}
                   else {auth:"noauth", udp:true, ip:$udp_ip} end)
                elif $protocol == "vmess" then
                  {clients:[{id:$uuid, alterId:0}]}
                else
                  (if $user != "" then
                    {accounts:[{user:$user, pass:$password}], allowTransparent:false, userLevel:0}
                   else {allowTransparent:false, userLevel:0} end)
                end)
            } + (if $protocol == "vmess" then
                  {streamSettings:{network:"ws", wsSettings:{path:$ws_path}}}
                else {} end)
        ' > "$inbound_file"; then
            rm -rf "$temp_dir"
            log_error "无法生成 Xray inbound JSON（端口 $port）"
            return 1
        fi
    done

    if ! jq -s '
        . as $all
        | {
            log: {
              loglevel: "warning",
              access: "/var/log/xrayL/access.log",
              error: "/var/log/xrayL/error.log"
            },
            inbounds: $all,
            outbounds: [{protocol:"freedom", tag:"direct"}],
            routing: {
              rules: [{
                type:"field",
                inboundTag: [$all[].tag],
                outboundTag:"direct"
              }]
            }
          }
    ' "$temp_dir"/inbound_*.json > "$output_file"; then
        rm -rf "$temp_dir"
        log_error "无法生成 Xray JSON 配置"
        return 1
    fi
    rm -rf "$temp_dir"
    jq -e '.inbounds | length > 0' "$output_file" >/dev/null
}

# Check selected ports before touching the active configuration. Existing xrayL
# listeners are allowed because same-port inbounds are replaced during the merge.
check_port_conflicts() {
    local start="${1:-}" count="${2:-}" i port line local_addr
    validate_port_range "$start" "$count" || return 1
    if ! command -v ss >/dev/null 2>&1; then
        log_warn "未找到 ss，跳过预检；Xray 启动失败时仍会自动回滚配置"
        return 0
    fi
    for ((i=0; i<count; i++)); do
        port=$((start+i))
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            local_addr=$(awk '{print $5}' <<< "$line")
            [[ "$local_addr" == *":$port" ]] || continue
            if [[ "$line" != *'"xrayL"'* && "$line" != *'"xray"'* ]]; then
                log_error "端口 $port 已被其他进程占用：$line"
                return 1
            fi
        done < <(ss -H -lntup 2>/dev/null || true)
    done
}

# Merge generated inbounds into the previous config. Inbounds on the newly
# selected ports are replaced; all unrelated VMess/SOCKS/HTTP inbounds remain.
# Existing outbound/routing configuration is retained and new inbounds route direct.
merge_runtime_config() {
    local previous_config="${1:-}" generated_config="${2:-}" output_config="${3:-}"
    [[ -s "$previous_config" && -s "$generated_config" && -n "$output_config" ]] || {
        log_error "合并配置参数无效或输入文件为空"
        return 1
    }
    require_command jq || return 1
    jq -e -s '
      length == 2 and
      (.[0] | (.inbounds | type == "array") and (.outbounds | type == "array")) and
      (.[1] | (.inbounds | type == "array") and (.outbounds | type == "array"))
    ' "$previous_config" "$generated_config" >/dev/null || {
        log_error "旧配置或新配置不是有效的 Xray JSON，拒绝覆盖"
        return 1
    }
    jq -s '
      .[0] as $old | .[1] as $new |
      ($new.inbounds | map(.port)) as $new_ports |
      (($old.inbounds // [])
        | map(select(.port as $p | ($new_ports | index($p)) != null) | .tag)
        | map(select(. != null))) as $replaced_tags |
      (($old.inbounds // []) | map(select((.port as $p | ($new_ports | index($p)) == null)))) as $kept |
      ($kept + ($new.inbounds // [])) as $all_inbounds |
      ($old.outbounds // $new.outbounds // []) as $old_outbounds |
      (if any($old_outbounds[]?; .tag == "direct") then $old_outbounds
       else $old_outbounds + [{protocol:"freedom",tag:"direct"}] end) as $outbounds |
      (($old.routing.rules // []) | map(
        if (.inboundTag? | type) == "array" then
          (.inboundTag = ([.inboundTag[] | select(. as $tag | ($replaced_tags | index($tag)) == null)])
           | if (.inboundTag | length) > 0 then . else empty end)
        else . end
      )) as $old_rules |
      ([{type:"field", inboundTag:($new.inbounds | map(.tag)), outboundTag:"direct"}] + $old_rules) as $rules |
      {
        log: ($new.log // $old.log // {loglevel:"warning"}),
        inbounds: $all_inbounds,
        outbounds: $outbounds,
        routing: (($old.routing // {}) + {rules:$rules})
      }
    ' "$previous_config" "$generated_config" > "$output_config" || {
        log_error "合并 Xray 配置失败"
        return 1
    }
    jq -e '.inbounds | length > 0' "$output_config" >/dev/null
}

config_xray() {
    config_type=$1
    mkdir -p /etc/xrayL
    
    if [ "$config_type" != "socks" ] && [ "$config_type" != "vmess" ] && [ "$config_type" != "http" ]; then
        echo "类型错误！支持的类型: socks, vmess, http"
        exit 1
    fi

    read -p "起始端口 (默认 $DEFAULT_START_PORT): " START_PORT
    START_PORT=${START_PORT:-$DEFAULT_START_PORT}
    read -r -p "生成端口数量 (默认 1): " PORT_COUNT
    PORT_COUNT=${PORT_COUNT:-1}
    if ! validate_port_range "$START_PORT" "$PORT_COUNT"; then
        log_error "端口范围无效：起始端口必须为 1-65535，数量为 1-1000，且结束端口不能超过 65535"
        return 1
    fi
    check_port_conflicts "$START_PORT" "$PORT_COUNT" || return 1
    IP_ADDRESSES=()
    for ((port_index=0; port_index<PORT_COUNT; port_index++)); do IP_ADDRESSES+=("0.0.0.0"); done

    # 认证开关
    if [ "$config_type" == "socks" ] || [ "$config_type" == "http" ]; then
        read -p "启用认证? (Y/n): " ENABLE_AUTH
        ENABLE_AUTH=${ENABLE_AUTH:-y}
        
        if [[ $ENABLE_AUTH =~ ^[Yy]$ ]]; then
            read -p "用户名 (默认: socksadmin): " PROXY_USER
            PROXY_USER=${PROXY_USER:-socksadmin}
            
            # 预先生成默认密码，确保所有地方使用相同的密码
            DEFAULT_PASS=$(openssl rand -base64 8 | tr -d '=')
            read -p "密码 (默认: $DEFAULT_PASS): " input_pass
            PROXY_PASS=${input_pass:-$DEFAULT_PASS}
            
            echo -e "\033[33m已设置认证信息 - 用户名: $PROXY_USER 密码: $PROXY_PASS\033[0m"
        else
            PROXY_USER=""
            PROXY_PASS=""
        fi
    fi

    if [ "$config_type" == "vmess" ]; then
        read -p "UUID (默认随机): " UUID
        UUID=${UUID:-$DEFAULT_UUID}
        read -p "WebSocket 路径 (默认 $DEFAULT_WS_PATH): " WS_PATH
        WS_PATH=${WS_PATH:-$DEFAULT_WS_PATH}
        WS_PATH="/${WS_PATH#/}"  # 标准化路径
        echo -e "\033[33m已设置VMess配置 - UUID: $UUID WebSocket路径: $WS_PATH\033[0m"
    fi

    if [ "$config_type" == "http" ]; then
        read -p "HTTP 路径 (默认 $DEFAULT_HTTP_PATH): " HTTP_PATH
        read -p "允许传输类型 (默认 http,https): " ALLOWED_TRANSPORTS
        ALLOWED_TRANSPORTS=${ALLOWED_TRANSPORTS:-http,https}
        echo -e "\033[33m已设置HTTP配置 - 路径: $HTTP_PATH 允许传输: $ALLOWED_TRANSPORTS\033[0m"
    fi

    # 创建配置目录
    mkdir -p "$CONFIG_BASE_DIR"
    local timestamp=$(date +%Y%m%d_%H%M%S)
    SHARE_DIR="$CONFIG_BASE_DIR/${config_type}_config_$timestamp"
    mkdir -p "$SHARE_DIR"
    SHARE_FILE="$SHARE_DIR/${config_type}_config.txt"
    
    # 写入配置头信息
    echo "=== Xray ${config_type^^} 配置信息 ===" > $SHARE_FILE
    echo "生成时间: $(date)" >> $SHARE_FILE
    echo "协议类型: $config_type" >> $SHARE_FILE
    echo "起始端口: $START_PORT" >> $SHARE_FILE
    echo "结束端口: $(($START_PORT + ${#IP_ADDRESSES[@]} - 1))" >> $SHARE_FILE
    echo "对外连接服务器 IPv4: $PUBLIC_IPV4" >> "$SHARE_FILE"
    echo "" >> $SHARE_FILE

    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        CURRENT_PORT=$((START_PORT + i))
        CURRENT_IP=$PUBLIC_IPV4
        
        # 生成分享链接信息
        echo "=== 配置 $((i + 1)) ===" >> $SHARE_FILE
        echo "服务器: $CURRENT_IP" >> $SHARE_FILE
        echo "端口: $CURRENT_PORT" >> $SHARE_FILE
        
        case $config_type in
            "socks")
                if [[ $ENABLE_AUTH =~ ^[Yy]$ ]]; then
                    echo "协议: SOCKS5 (带认证)" >> $SHARE_FILE
                    echo "用户名: $PROXY_USER" >> $SHARE_FILE
                    echo "密码: $PROXY_PASS" >> $SHARE_FILE
                    echo "分享链接: socks5://$PROXY_USER:$PROXY_PASS@$CURRENT_IP:$CURRENT_PORT" >> $SHARE_FILE
                else
                    echo "协议: SOCKS5 (无认证)" >> $SHARE_FILE
                    echo "分享链接: socks5://$CURRENT_IP:$CURRENT_PORT" >> $SHARE_FILE
                fi
                echo "支持UDP: 是" >> $SHARE_FILE
                ;;
            "vmess")
                echo "协议: VMess + WebSocket" >> $SHARE_FILE
                echo "UUID: $UUID" >> $SHARE_FILE
                echo "WebSocket路径: $WS_PATH" >> $SHARE_FILE
                
                # 生成VMess分享链接 (Base64编码)
                VMESS_JSON=$(cat <<EOF
{
  "v": "2",
  "ps": "XrayL-${CURRENT_IP}-${CURRENT_PORT}",
  "add": "$CURRENT_IP",
  "port": "$CURRENT_PORT",
  "id": "$UUID",
  "aid": "0",
  "scy": "auto",
  "net": "ws",
  "type": "none",
  "host": "",
  "path": "$WS_PATH",
  "tls": ""
}
EOF
                )
                VMESS_BASE64=$(echo "$VMESS_JSON" | base64 -w 0)
                echo "vmess分享链接: vmess://$VMESS_BASE64" >> $SHARE_FILE
                ;;
            "http")
                if [[ $ENABLE_AUTH =~ ^[Yy]$ ]]; then
                    echo "协议: HTTP代理 (带认证)" >> $SHARE_FILE
                    echo "用户名: $PROXY_USER" >> $SHARE_FILE
                    echo "密码: $PROXY_PASS" >> $SHARE_FILE
                    echo "分享链接: http://$PROXY_USER:$PROXY_PASS@$CURRENT_IP:$CURRENT_PORT" >> $SHARE_FILE
                else
                    echo "协议: HTTP代理 (无认证)" >> $SHARE_FILE
                    echo "分享链接: http://$CURRENT_IP:$CURRENT_PORT" >> $SHARE_FILE
                fi
                echo "HTTP路径: $HTTP_PATH" >> $SHARE_FILE
                echo "允许传输: $ALLOWED_TRANSPORTS" >> $SHARE_FILE
                ;;
        esac
        echo "" >> $SHARE_FILE
    done

    # Stage and validate the new JSON before replacing the active config.
    local runtime_config="/etc/xrayL/config.json"
    local staged_config
    staged_config=$(create_staged_config_path "$runtime_config") || return 1
    if ! generate_runtime_config "$config_type" "$START_PORT" "${#IP_ADDRESSES[@]}" "$staged_config"; then
        rm -f "$staged_config"
        return 1
    fi
    if [[ -s "$runtime_config" ]]; then
        local merged_config
        merged_config=$(create_staged_config_path "$runtime_config") || {
            rm -f "$staged_config"
            return 1
        }
        if ! merge_runtime_config "$runtime_config" "$staged_config" "$merged_config"; then
            rm -f "$staged_config" "$merged_config"
            return 1
        fi
        mv -f "$merged_config" "$staged_config" || {
            rm -f "$staged_config" "$merged_config"
            log_error "无法替换为合并后的暂存配置"
            return 1
        }
    fi
    if [[ -x /usr/local/bin/xrayL ]]; then
        if ! /usr/local/bin/xrayL run -test -config "$staged_config"; then
            log_error "Xray 配置校验失败，旧配置保持不变"
            rm -f "$staged_config"
            return 1
        fi
    elif command -v xray >/dev/null 2>&1; then
        if ! xray run -test -config "$staged_config"; then
            log_error "Xray 配置校验失败，旧配置保持不变"
            rm -f "$staged_config"
            return 1
        fi
    fi
    chown "nobody:$(detect_group)" "$staged_config" || { rm -f "$staged_config"; log_error "无法设置配置文件所有者"; return 1; }
    chmod 640 "$staged_config"
    local backup_config="" had_previous_config=0
    if [[ -f "$runtime_config" ]]; then
        backup_config="${runtime_config}.bak.$(date +%Y%m%d_%H%M%S)"
        cp -a "$runtime_config" "$backup_config" || {
            rm -f "$staged_config"
            log_error "备份旧配置失败，取消更新"
            return 1
        }
        had_previous_config=1
    fi
    mv -f "$staged_config" "$runtime_config" || {
        rm -f "$staged_config"
        return 1
    }

    # Refresh the service unit so upgrades from the legacy TOML path use JSON.
    cat > /etc/systemd/system/xrayL.service <<'UNIT'
[Unit]
Description=XrayL Service
After=network.target

[Service]
ExecStart=/usr/local/bin/xrayL run -config /etc/xrayL/config.json
Restart=on-failure
User=nobody
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
    if ! systemctl daemon-reload; then
        log_error "systemd 重新加载失败，开始回滚配置"
        if (( had_previous_config )); then cp -a "$backup_config" "$runtime_config"; else rm -f "$runtime_config"; fi
        systemctl daemon-reload >/dev/null 2>&1 || true
        return 1
    fi

    # If the new service fails, restore the previous config and try to recover service.
    if ! systemctl restart xrayL.service || ! systemctl is-active --quiet xrayL.service; then
        log_error "新配置启动失败，正在回滚"
        journalctl -u xrayL.service -n 20 --no-pager >&2 || true
        if (( had_previous_config )); then
            cp -a "$backup_config" "$runtime_config" || {
                log_error "严重错误：旧配置回滚失败，备份仍保留在 $backup_config"
                return 1
            }
            log_warn "已恢复旧配置：$backup_config"
            systemctl restart xrayL.service || log_error "旧配置恢复后服务仍未启动，请检查 journalctl"
        else
            rm -f "$runtime_config"
            systemctl stop xrayL.service >/dev/null 2>&1 || true
            log_warn "没有可恢复的旧配置，已移除失败配置"
        fi
        return 1
    fi
    echo -e "\033[32mXray服务启动成功\033[0m"
    systemctl --no-pager status xrayL.service || true

    # 生成多种格式的配置文件
    generate_config_files "$config_type" "$SHARE_DIR" "$SHARE_FILE"

    # 输出配置信息
    echo -e "\n\033[32m=== 配置已生成 ===\033[0m"
    echo "协议类型: $config_type"
    echo "起始端口: $START_PORT"
    echo "结束端口: $(($START_PORT + ${#IP_ADDRESSES[@]} - 1))"
    echo "对外连接服务器 IPv4: $PUBLIC_IPV4"
    
    case $config_type in
        "socks")
            if [[ $ENABLE_AUTH =~ ^[Yy]$ ]]; then
                echo -e "\033[33m认证方式: 用户名密码认证\033[0m"
                echo "用户名: $PROXY_USER"
                echo "密码: $PROXY_PASS"
            else
                echo -e "\033[33m认证方式: 无认证 (匿名访问)\033[0m"
            fi
            ;;
        "vmess")
            echo -e "\033[33mVmess配置:\033[0m"
            echo "UUID: $UUID"
            echo "WebSocket路径: $WS_PATH"
            ;;
        "http")
            if [[ $ENABLE_AUTH =~ ^[Yy]$ ]]; then
                echo -e "\033[33m认证方式: 用户名密码认证\033[0m"
                echo "用户名: $PROXY_USER"
                echo "密码: $PROXY_PASS"
            else
                echo -e "\033[33m认证方式: 无认证\033[0m"
            fi
            echo "HTTP路径: $HTTP_PATH"
            echo "允许传输: $ALLOWED_TRANSPORTS"
            ;;
    esac
    
    echo -e "\n\033[36m配置详情已保存至: $SHARE_DIR\033[0m"
    echo -e "\033[36m访问日志路径: /var/log/xrayL/access.log\033[0m"
    echo "使用以下命令查看实时日志:"
    echo "tail -f /var/log/xrayL/access.log | jq -r '. | select(.msg == \"inbound connection accepted\") | .remoteAddr'"
    
    # 显示分享文件内容
    echo -e "\n\033[35m=== 文本配置详情 ===\033[0m"
    cat $SHARE_FILE
    
    # 显示JSON文件内容作为验证
    echo -e "\n\033[35m=== JSON配置验证 ===\033[0m"
    if [ -f "$share_dir/json/${config_type}_config_$timestamp.json" ]; then
        cat "$share_dir/json/${config_type}_config_$timestamp.json"
    fi
}

stats_ips() {
    echo -e "\n\033[34m=== 连接统计功能 \033[0m"
    if ! command -v jq &> /dev/null; then
        echo "检测到系统未安装jq，正在自动安装..."
        if command -v apt-get >/dev/null 2>&1; then
            apt-get install -y jq
        elif command -v yum >/dev/null 2>&1; then
            yum install -y jq
        else
            echo "错误：无法安装jq，请手动安装" >&2
            exit 1
        fi
    fi
    
    if [ ! -f "/var/log/xrayL/access.log" ]; then
        echo "错误：访问日志文件不存在" >&2
        exit 1
    fi
    
    echo -e "\033[36m最近100个连接IP:\033[0m"
    tail -n 100 /var/log/xrayL/access.log | jq -r 'select(.msg == "inbound connection accepted") | .remoteAddr' | cut -d':' -f1 | sort | uniq -c | sort -nr | head -n 20
    
    echo -e "\n\033[36m历史连接TOP20:\033[0m"
    jq -r 'select(.msg == "inbound connection accepted") | .remoteAddr' /var/log/xrayL/access.log 2>/dev/null | cut -d':' -f1 | sort | uniq -c | sort -nr | head -n 20
}

list_configs() {
    echo -e "\n\033[34m=== 现有配置文件 ===\033[0m"
    if [ -d "$CONFIG_BASE_DIR" ]; then
        find "$CONFIG_BASE_DIR" -name "*.txt" -type f | while read file; do
            echo "文件: $file"
            echo "生成时间: $(grep "生成时间:" "$file" | head -1 | cut -d: -f2-)"
            echo "协议类型: $(grep "协议类型:" "$file" | head -1 | cut -d: -f2-)"
            echo "目录: $(dirname "$file")"
            echo "---"
        done
    else
        echo "未找到任何配置文件"
    fi
}

check_bbr_status() {
    echo -e "\n\033[34m=== BBR 状态检查 ===\033[0m"
    
    # 检查当前拥塞控制算法
    CURRENT_CC=$(sysctl net.ipv4.tcp_congestion_control 2>/dev/null | awk '{print $3}')
    if [ "$CURRENT_CC" = "bbr" ]; then
        echo -e "\033[32m✓ BBR 已启用\033[0m"
    else
        echo -e "\033[31m✗ BBR 未启用\033[0m"
        echo "当前拥塞控制算法: $CURRENT_CC"
    fi
    
    # 检查BBR模块是否加载
    if lsmod | grep -q bbr; then
        echo -e "\033[32m✓ BBR 模块已加载\033[0m"
    else
        echo -e "\033[31m✗ BBR 模块未加载\033[0m"
    fi
    
    # 显示当前队列规则
    CURRENT_QDISC=$(sysctl net.core.default_qdisc 2>/dev/null | awk '{print $3}')
    echo "当前队列规则: $CURRENT_QDISC"
}

main() {
    case "${1:-}" in
        "--version"|"version")
            echo "$SCRIPT_VERSION"
            return 0
            ;;
        "--detect-public-ip")
            detect_public_ipv4
            return $?
            ;;
        "stats")
            stats_ips
            exit 0
            ;;
        "list")
            list_configs
            exit 0
            ;;
        "bbr")
            install_bbr
            exit 0
            ;;
        "bbr-status")
            check_bbr_status
            exit 0
            ;;
        "bbr-manual")
            enable_bbr_manual
            exit 0
            ;;
    esac

    # Resolve a single public IPv4 before generating client-facing endpoints.
    # IP detection is required only for configuration generation, not stats/list/BBR utilities.
    if [[ "${1:-}" == "socks" || "${1:-}" == "vmess" || "${1:-}" == "http" || $# -eq 0 ]]; then
        initialize_server_addresses || exit 1
    fi

    # 显示欢迎信息
    echo -e "\033[36m=== XrayL 配置脚本 v${SCRIPT_VERSION} ===\033[0m"
    echo "支持功能:"
    echo "  - 安装最新版 Xray"
    echo "  - 配置 SOCKS/VMess/HTTP 代理"
    echo "  - 安装 BBR 暴力加速"
    echo "  - 连接统计和配置管理"
    echo "  - 多种格式配置文件导出"
    echo "  - 二维码生成"
    echo ""

    # 检查Xray是否已安装
    if ! command -v xrayL &> /dev/null && [ ! -f "/usr/local/bin/xrayL" ] && ! command -v xray &> /dev/null; then
        echo -e "\033[33m检测到系统未安装Xray，开始安装...\033[0m"
        install_xray
    fi

    if [ $# -ge 1 ]; then
        config_type="$1"
    else
        echo "请选择要执行的操作:"
        echo "1) 配置 SOCKS 代理"
        echo "2) 配置 VMess 代理" 
        echo "3) 配置 HTTP 代理"
        echo "4) 安装 BBR 加速"
        echo "5) 检查 BBR 状态"
        echo "6) 连接统计"
        echo "7) 列出配置文件"
        read -p "请输入选择 (1-7): " choice
        
        case $choice in
            1) config_type="socks" ;;
            2) config_type="vmess" ;;
            3) config_type="http" ;;
            4) 
                install_bbr
                exit 0
                ;;
            5)
                check_bbr_status
                exit 0
                ;;
            6)
                stats_ips
                exit 0
                ;;
            7)
                list_configs
                exit 0
                ;;
            *)
                echo "无效选择"
                exit 1
                ;;
        esac
    fi

    case $config_type in
        "socks"|"vmess"|"http")
            config_xray "$config_type"
            ;;
        *)
            echo -e "\033[31m错误: 不支持的协议类型!\033[0m"
            echo "使用示例:"
            echo "$0          # 交互式配置"
            echo "$0 socks    # 快速配置SOCKS"
            echo "$0 vmess    # 快速配置VMess" 
            echo "$0 http     # 快速配置HTTP代理"
            echo "$0 bbr      # 安装BBR加速"
            echo "$0 bbr-status # 检查BBR状态"
            echo "$0 bbr-manual # 手动启用BBR"
            echo "$0 stats    # 查看连接统计"
            echo "$0 list     # 列出所有配置文件"
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
