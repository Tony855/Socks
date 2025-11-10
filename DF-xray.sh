#!/bin/bash

DEFAULT_START_PORT=23049                         # 默认起始端口
DEFAULT_WS_PATH="/ws"                            # 默认ws路径
DEFAULT_UUID=$(cat /proc/sys/kernel/random/uuid) # 默认随机UUID
DEFAULT_USERNAME="user$(openssl rand -hex 3)"    # 默认随机用户名
DEFAULT_PASSWORD=$(openssl rand -base64 12)      # 默认随机密码
IP_ADDRESSES=($(hostname -I))                    # 获取本机所有IP地址
CONFIG_DIR="/etc/xrayL"                          # 配置文件目录
CLIENT_CONFIG_DIR="$HOME/xray_client_configs"    # 客户端配置保存目录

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

install_dependencies() {
    echo "安装必要依赖..."
    
    # 检测系统类型
    if [ -f /etc/debian_version ]; then
        # Debian/Ubuntu
        apt-get update
        apt-get install -y unzip jq curl wget openssl
        echo "安装二维码生成工具..."
        apt-get install -y qrencode
        echo "安装终端图像显示工具..."
        apt-get install -y caca-utils # 包含img2txt
    elif [ -f /etc/redhat-release ]; then
        # CentOS/RHEL
        yum install -y unzip jq curl wget openssl
        echo "安装二维码生成工具..."
        # 对于CentOS，可能需要EPEL仓库
        if ! yum install -y qrencode; then
            echo "尝试启用EPEL仓库..."
            yum install -y epel-release
            yum install -y qrencode
        fi
        echo "安装终端图像显示工具..."
        # 在CentOS上安装img2txt可能需要额外的仓库或编译安装
        if ! yum install -y caca-utils; then
            echo "警告: 无法安装caca-utils (img2txt)，二维码预览功能将不可用"
            echo "您可以手动编译安装: https://github.com/cacalabs/libcaca"
        fi
    else
        echo "无法识别的系统类型，尝试通用安装方法..."
        # 尝试使用通用包管理器
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update
            apt-get install -y unzip jq curl wget openssl qrencode caca-utils
        elif command -v yum >/dev/null 2>&1; then
            yum install -y unzip jq curl wget openssl
            yum install -y epel-release
            yum install -y qrencode
            yum install -y caca-utils || echo "警告: 无法安装caca-utils"
        else
            echo "错误: 无法确定包管理器，请手动安装依赖: unzip, jq, curl, wget, openssl, qrencode, caca-utils"
            exit 1
        fi
    fi
    
    echo "依赖安装完成"
}

install_xray() {
    echo "安装 Xray..."
    sudo rm -rf /var/log/xrayL
    
    if ! mkdir -p /var/log/xrayL; then
        echo "错误：无法创建日志目录" >&2
        exit 1
    fi
    
    # 安装必要依赖
    install_dependencies
    
    TARGET_GROUP=$(detect_group)
    
    if ! chown -R nobody:$TARGET_GROUP /var/log/xrayL; then
        echo "错误：权限设置失败，请手动检查系统组配置" >&2
        exit 1
    fi
    chmod 750 /var/log/xrayL
    
    # 下载并安装Xray
    wget https://github.com/XTLS/Xray-core/releases/download/v25.10.15/Xray-linux-64.zip
    unzip Xray-linux-64.zip
    mv xray /usr/local/bin/xrayL
    chmod +x /usr/local/bin/xrayL
    
    # 创建日志目录并设置权限（动态获取组名）
    TARGET_GROUP=$(detect_group)
    mkdir -p /var/log/xrayL
    chown nobody:$TARGET_GROUP /var/log/xrayL
    chmod 750 /var/log/xrayL

    cat <<EOF >/etc/systemd/system/xrayL.service
[Unit]
Description=XrayL Service
After=network.target

[Service]
ExecStart=/usr/local/bin/xrayL -c /etc/xrayL/config.toml
Restart=on-failure
User=nobody
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable xrayL.service
    systemctl start xrayL.service
    echo "Xray 安装完成."
}

config_xray() {
    config_type=$1
    mkdir -p /etc/xrayL
    
    # 日志配置（JSON格式）
    config_content="[log]\n"
    config_content+="loglevel = \"info\"\n"
    config_content+="access = \"/var/log/xrayL/access.log\"\n"
    config_content+="format = \"json\"\n\n"

    if [ "$config_type" != "socks" ] && [ "$config_type" != "vmess" ] && [ "$config_type" != "http" ]; then
        echo "类型错误！仅支持socks、vmess和http."
        exit 1
    fi

    read -p "起始端口 (默认 $DEFAULT_START_PORT): " START_PORT
    START_PORT=${START_PORT:-$DEFAULT_START_PORT}

    # 对于SOCKS和HTTP代理，询问是否启用认证
    if [ "$config_type" == "socks" ] || [ "$config_type" == "http" ]; then
        read -p "是否启用认证? (y/N): " ENABLE_AUTH
        ENABLE_AUTH=${ENABLE_AUTH:-n}
        
        if [[ "$ENABLE_AUTH" == "y" || "$ENABLE_AUTH" == "Y" ]]; then
            read -p "用户名 (默认随机: $DEFAULT_USERNAME): " USERNAME
            USERNAME=${USERNAME:-$DEFAULT_USERNAME}
            read -p "密码 (默认随机): " PASSWORD
            PASSWORD=${PASSWORD:-$DEFAULT_PASSWORD}
        fi
    fi

    if [ "$config_type" == "vmess" ]; then
        read -p "UUID (默认随机): " UUID
        UUID=${UUID:-$DEFAULT_UUID}
        read -p "WebSocket 路径 (默认 $DEFAULT_WS_PATH): " WS_PATH
        WS_PATH=${WS_PATH:-$DEFAULT_WS_PATH}
    fi

    for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
        config_content+="[[inbounds]]\n"
        config_content+="port = $((START_PORT + i))\n"
        config_content+="protocol = \"$config_type\"\n"
        config_content+="tag = \"tag_$((i + 1))\"\n"
        config_content+="[inbounds.settings]\n"
        
        if [ "$config_type" == "socks" ]; then
            if [[ "$ENABLE_AUTH" == "y" || "$ENABLE_AUTH" == "Y" ]]; then
                config_content+="auth = \"password\"\n"
                config_content+="udp = true\n"
                config_content+="ip = \"${IP_ADDRESSES[i]}\"\n"
                config_content+="[[inbounds.settings.accounts]]\n"
                config_content+="user = \"$USERNAME\"\n"
                config_content+="pass = \"$PASSWORD\"\n"
            else
                config_content+="auth = \"noauth\"\n"  # 关闭认证
                config_content+="udp = true\n"
                config_content+="ip = \"${IP_ADDRESSES[i]}\"\n"
            fi
        elif [ "$config_type" == "http" ]; then
            config_content+="allowTransparent = false\n"
            config_content+="userLevel = 0\n"
            config_content+="ip = \"${IP_ADDRESSES[i]}\"\n"
            if [[ "$ENABLE_AUTH" == "y" || "$ENABLE_AUTH" == "Y" ]]; then
                config_content+="[[inbounds.settings.accounts]]\n"
                config_content+="user = \"$USERNAME\"\n"
                config_content+="pass = \"$PASSWORD\"\n"
            else
                config_content+="auth = \"noauth\"\n"  # HTTP代理无认证
            fi
        elif [ "$config_type" == "vmess" ]; then
            config_content+="[[inbounds.settings.clients]]\n"
            config_content+="id = \"$UUID\"\n"
            config_content+="[inbounds.streamSettings]\n"
            config_content+="network = \"ws\"\n"
            config_content+="[inbounds.streamSettings.wsSettings]\n"
            config_content+="path = \"$WS_PATH\"\n\n"
        fi

        config_content+="[[outbounds]]\n"
        config_content+="sendThrough = \"${IP_ADDRESSES[i]}\"\n"
        config_content+="protocol = \"freedom\"\n"
        config_content+="tag = \"tag_$((i + 1))\"\n\n"

        config_content+="[[routing.rules]]\n"
        config_content+="type = \"field\"\n"
        config_content+="inboundTag = \"tag_$((i + 1))\"\n"
        config_content+="outboundTag = \"tag_$((i + 1))\"\n\n"
    done

    echo -e "$config_content" >/etc/xrayL/config.toml
    systemctl restart xrayL.service
    systemctl --no-pager status xrayL.service

    # 输出配置信息
    echo -e "\n\033[32m=== 配置已生成 ===\033[0m"
    echo "协议类型: $config_type"
    echo "起始端口: $START_PORT"
    echo "结束端口: $(($START_PORT + ${#IP_ADDRESSES[@]} - 1))"
    echo "有效IP列表: ${IP_ADDRESSES[*]}"
    
    if [ "$config_type" == "socks" ]; then
        if [[ "$ENABLE_AUTH" == "y" || "$ENABLE_AUTH" == "Y" ]]; then
            echo -e "\033[33m认证方式: 用户名/密码认证\033[0m"
            echo "用户名: $USERNAME"
            echo "密码: $PASSWORD"
        else
            echo -e "\033[33m认证方式: 无认证 (匿名访问)\033[0m"
        fi
    elif [ "$config_type" == "http" ]; then
        if [[ "$ENABLE_AUTH" == "y" || "$ENABLE_AUTH" == "Y" ]]; then
            echo -e "\033[33m认证方式: 用户名/密码认证\033[0m"
            echo "用户名: $USERNAME"
            echo "密码: $PASSWORD"
        else
            echo -e "\033[33m认证方式: 无认证 (匿名访问)\033[0m"
        fi
        echo -e "\033[33m注意: HTTP代理不支持UDP转发\033[0m"
    elif [ "$config_type" == "vmess" ]; then
        echo -e "\033[33mVmess配置:\033[0m"
        echo "UUID: $UUID"
        echo "WebSocket路径: $WS_PATH"
    fi
    
    echo -e "\n\033[36m访问日志路径: /var/log/xrayL/access.log\033[0m"
    echo "使用以下命令查看实时日志:"
    echo "tail -f /var/log/xrayL/access.log | jq -r '. | select(.msg == \"inbound connection accepted\") | .remoteAddr'"
    
    # 生成客户端配置
    generate_client_config "$config_type" "$START_PORT" "$UUID" "$WS_PATH" "$ENABLE_AUTH" "$USERNAME" "$PASSWORD"
}

generate_client_config() {
    config_type=$1
    start_port=$2
    uuid=$3
    ws_path=$4
    enable_auth=$5
    username=$6
    password=$7
    
    # 创建客户端配置目录
    mkdir -p "$CLIENT_CONFIG_DIR"
    timestamp=$(date +%Y%m%d_%H%M%S)
    
    if [ "$config_type" == "socks" ]; then
        # 生成SOCKS客户端配置
        client_file="$CLIENT_CONFIG_DIR/socks_config_$timestamp.txt"
        
        echo "=== SOCKS 客户端配置 ===" > "$client_file"
        echo "生成时间: $(date)" >> "$client_file"
        echo "" >> "$client_file"
        
        for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
            port=$((start_port + i))
            ip=${IP_ADDRESSES[i]}
            
            echo "服务器 $((i+1)):" >> "$client_file"
            echo "地址: $ip" >> "$client_file"
            echo "端口: $port" >> "$client_file"
            echo "协议: SOCKS5" >> "$client_file"
            
            if [[ "$enable_auth" == "y" || "$enable_auth" == "Y" ]]; then
                echo "认证: 用户名/密码" >> "$client_file"
                echo "用户名: $username" >> "$client_file"
                echo "密码: $password" >> "$client_file"
            else
                echo "认证: 无" >> "$client_file"
            fi
            
            echo "UDP支持: 是" >> "$client_file"
            echo "" >> "$client_file"
            
            # 生成分享链接 (socks://格式)
            if [[ "$enable_auth" == "y" || "$enable_auth" == "Y" ]]; then
                share_url="socks://$ip:$port:username:$password"
            else
                share_url="socks://$ip:$port"
            fi
            echo "指纹浏览器: $share_url" >> "$client_file"
            echo "" >> "$client_file"
        done
        
        echo "客户端配置已保存到: $client_file"
        
    elif [ "$config_type" == "http" ]; then
        # 生成HTTP代理客户端配置
        client_file="$CLIENT_CONFIG_DIR/http_config_$timestamp.txt"
        
        echo "=== Xray HTTP 代理客户端配置 ===" > "$client_file"
        echo "生成时间: $(date)" >> "$client_file"
        echo "" >> "$client_file"
        
        for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
            port=$((start_port + i))
            ip=${IP_ADDRESSES[i]}
            
            echo "服务器 $((i+1)):" >> "$client_file"
            echo "地址: $ip" >> "$client_file"
            echo "端口: $port" >> "$client_file"
            echo "协议: HTTP" >> "$client_file"
            
            if [[ "$enable_auth" == "y" || "$enable_auth" == "Y" ]]; then
                echo "认证: 用户名/密码" >> "$client_file"
                echo "用户名: $username" >> "$client_file"
                echo "密码: $password" >> "$client_file"
            else
                echo "认证: 无" >> "$client_file"
            fi
            
            echo "UDP支持: 否" >> "$client_file"
            echo "" >> "$client_file"
            
            # 生成使用示例
            echo "使用示例:" >> "$client_file"
            if [[ "$enable_auth" == "y" || "$enable_auth" == "Y" ]]; then
                echo "1. 浏览器设置: HTTP代理 $ip:$port (需要设置认证)" >> "$client_file"
                echo "2. curl命令: curl -x http://$username:$password@$ip:$port http://example.com" >> "$client_file"
                echo "3. wget命令: wget -e use_proxy=yes -e http_proxy=http://$username:$password@$ip:$port http://example.com" >> "$client_file"
            else
                echo "1. 浏览器设置: HTTP代理 $ip:$port" >> "$client_file"
                echo "2. curl命令: curl -x http://$ip:$port http://example.com" >> "$client_file"
                echo "3. wget命令: wget -e use_proxy=yes -e http_proxy=$ip:$port http://example.com" >> "$client_file"
            fi
            echo "" >> "$client_file"
        done
        
        echo "客户端配置已保存到: $client_file"
        
    elif [ "$config_type" == "vmess" ]; then
        # 生成VMess客户端配置
        client_file="$CLIENT_CONFIG_DIR/vmess_config_$timestamp.txt"
        qr_file="$CLIENT_CONFIG_DIR/vmess_qr_$timestamp.png"
        
        echo "=== Xray VMess 客户端配置 ===" > "$client_file"
        echo "生成时间: $(date)" >> "$client_file"
        echo "" >> "$client_file"
        
        for ((i = 0; i < ${#IP_ADDRESSES[@]}; i++)); do
            port=$((start_port + i))
            ip=${IP_ADDRESSES[i]}
            
            echo "服务器 $((i+1)):" >> "$client_file"
            echo "地址: $ip" >> "$client_file"
            echo "端口: $port" >> "$client_file"
            echo "用户ID: $uuid" >> "$client_file"
            echo "加密方式: auto" >> "$client_file"
            echo "传输协议: WebSocket" >> "$client_file"
            echo "路径: $ws_path" >> "$client_file"
            echo "" >> "$client_file"
            
            # 生成VMess分享链接 (vmess://格式)
            vmess_json=$(cat <<EOF
{
  "v": "2",
  "ps": "Xray_Server_$((i+1))",
  "add": "$ip",
  "port": "$port",
  "id": "$uuid",
  "aid": "0",
  "net": "ws",
  "type": "none",
  "host": "",
  "path": "$ws_path",
  "tls": ""
}
EOF
            )
            # Base64编码并生成分享链接
            base64_str=$(echo "$vmess_json" | base64 -w 0)
            share_url="vmess://$base64_str"
            echo "分享链接: $share_url" >> "$client_file"
            echo "" >> "$client_file"
            
            # 尝试生成二维码
            if command -v qrencode >/dev/null 2>&1; then
                qrencode -o "${qr_file%.png}_$((i+1)).png" -s 6 -l H "$share_url"
                echo "二维码已保存到: ${qr_file%.png}_$((i+1)).png" >> "$client_file"
            else
                echo "提示: 安装 qrencode 可生成二维码 (运行脚本时已尝试自动安装)" >> "$client_file"
            fi
            echo "" >> "$client_file"
        done
        
        echo "客户端配置已保存到: $client_file"
        
        # 提示安装qrencode
        if ! command -v qrencode >/dev/null 2>&1; then
            echo "提示: 二维码生成失败，请手动安装 qrencode:"
            echo "Ubuntu/Debian: sudo apt-get install qrencode"
            echo "CentOS/RHEL: sudo yum install qrencode"
        fi
    fi
    
    echo -e "\n\033[32m客户端配置文件已生成到: $CLIENT_CONFIG_DIR/\033[0m"
}

show_client_config() {
    if [ ! -d "$CLIENT_CONFIG_DIR" ] || [ -z "$(ls -A $CLIENT_CONFIG_DIR)" ]; then
        echo "没有找到客户端配置文件，请先运行配置生成。"
        return 1
    fi
    
    latest_file=$(ls -t "$CLIENT_CONFIG_DIR" | head -n 1)
    echo -e "\n\033[36m=== 最新的客户端配置文件 ===\033[0m"
    echo "文件: $CLIENT_CONFIG_DIR/$latest_file"
    echo -e "\033[33m内容:\033[0m"
    cat "$CLIENT_CONFIG_DIR/$latest_file"
    
    # 如果是vmess配置，尝试显示二维码
    if [[ "$latest_file" == *vmess* ]]; then
        qr_files=($(find "$CLIENT_CONFIG_DIR" -name "*vmess_qr*" -type f | sort -r | head -n 3))
        for qr_file in "${qr_files[@]}"; do
            echo -e "\n\033[32m二维码预览 ($(basename $qr_file)):\033[0m"
            if command -v img2txt >/dev/null 2>&1; then
                img2txt "$qr_file" 2>/dev/null || echo "无法显示二维码预览"
            else
                echo "安装 img2txt 可以显示二维码预览:"
                echo "Ubuntu/Debian: sudo apt-get install caca-utils"
                echo "CentOS/RHEL: sudo yum install caca-utils"
            fi
        done
    fi
}

stats_ips() {
    echo -e "\n\033[34m=== 连接统计功能 ===\033[0m"
    if ! command -v jq &> /dev/null; then
        echo "检测到系统未安装jq，正在自动安装..."
        apt-get install -y jq || yum install -y jq
    fi
    
    echo -e "\033[36m最近500个连接IP:\033[0m"
    tail -n 100 /var/log/xrayL/access.log | jq -r 'select(.msg == "inbound connection accepted") | .remoteAddr' | cut -d':' -f1 | sort | uniq -c | sort -nr | head -n 500
    
    echo -e "\n\033[36m历史连接TOP500:\033[0m"
    jq -r 'select(.msg == "inbound connection accepted") | .remoteAddr' /var/log/xrayL/access.log | cut -d':' -f1 | sort | uniq -c | sort -nr | head -n 500
}

main() {
    if [ "$1" == "stats" ]; then
        stats_ips
        exit 0
    fi

    if [ "$1" == "client" ]; then
        show_client_config
        exit 0
    fi

    [ -x "$(command -v xrayL)" ] || install_xray

    if [ $# -ge 1 ]; then
        config_type="$1"
    else
        read -p "请选择节点类型 (socks/http/vmess): " config_type
    fi

    case $config_type in
        "socks"|"http"|"vmess")
            config_xray "$config_type"
            ;;
        *)
            echo -e "\033[31m错误: 不支持的协议类型!\033[0m"
            echo "使用示例:"
            echo "$0          # 交互式配置"
            echo "$0 socks    # 快速配置SOCKS"
            echo "$0 http     # 快速配置HTTP代理"
            echo "$0 vmess    # 快速配置VMess"
            echo "$0 stats    # 查看连接统计"
            echo "$0 client   # 显示客户端配置"
            exit 1
            ;;
    esac
}

main "$@"