#!/usr/bin/env bash
set -Eeuo pipefail
script="${1:-XrayH-ipv6-batch.sh}"

bash -n "$script"
[[ "$(bash "$script" --version)" == "2.6.0" ]]
bash "$script" --help | grep -Fq -- '--scan'
bash "$script" --help | grep -Fq -- '--install'
bash "$script" --help | grep -Fq -- '--rotate-credentials'
grep -Fq 'rotate_credentials(){' "$script"
grep -Fq 'credentials_menu(){' "$script"
grep -Fq '按 SOCKS 协议轮换' "$script"
grep -Fq '指定实例序号轮换' "$script"
grep -Fq 'instance_lifecycle(){' "$script"
grep -Fq 'instance_lifecycle_menu(){' "$script"
grep -Fq 'DISABLED_FILE="$CONFIG_DIR/disabled.tsv"' "$script"
grep -Fq 'disabled.tsv' "$script"

# Architecture safety invariants: validation must happen before activation,
# and rollback must restore all three coupled deployment artifacts.
grep -Fq 'preflight_install(){' "$script"
grep -Fq 'discover_pool(){' "$script"
grep -Fq 'show_plan(){' "$script"
grep -Fq 'show_plan' "$script"
grep -Fq 'generate_client_configs(){' "$script"
grep -Fq 'CLIENT_CONFIG_DIR="$CONFIG_DIR/clients"' "$script"
grep -Fq 'client-%03d.json' "$script"
grep -Fq 'client-all.json' "$script"
grep -Fq 'PROTOCOLS' "$script"
grep -Fq 'vmess' "$script"
grep -Fq '客户端配置目录：%s' "$script"
grep -Fq 'snapshot_deployment(){' "$script"
grep -Fq 'restore_deployment(){' "$script"
grep -Fq 'activate_deployment(){' "$script"
grep -Fq 'run -test -config "$CONFIG_FILE"' "$script"
grep -Fq 'backup_dir/instances.tsv' "$script"
grep -Fq 'backup_dir/service' "$script"
grep -Fq 'install -o root -g nogroup -m 0640 "$stage_dir/config.json"' "$script"
! grep -Fq 'INBOUND_SECURITY_ACK' "$script"
! grep -Fq 'SECURITY_ACK' "$script"
grep -Fq '账号密码认证' "$script"
grep -Fq '建议在主机防火墙和云安全组限制可信客户端来源 IP' "$script"

echo "XrayH IPv6 batch installer tests passed"

# Interactive management entrypoint is the default when no command is supplied.
grep -Fq 'IPV6_PROBE_JOBS="${IPV6_PROBE_JOBS:-32}"' "$script"
grep -Fq 'interactive_menu(){' "$script"
grep -Fq 'service_menu(){' "$script"
grep -Fq 'show_client_files(){' "$script"
grep -Fq 'show_logs(){' "$script"
grep -Fq 'case "${1:---menu}" in' "$script"
bash "$script" --help | grep -Fq -- '--menu'

# Persisted manager settings are parsed as an allowlisted key/value file, never sourced.
grep -Fq 'MANAGER_SETTINGS_FILE="$CONFIG_DIR/manager.env"' "$script"
grep -Fq 'load_manager_settings(){' "$script"
grep -Fq 'case "$key" in' "$script"
grep -Fq 'save_manager_settings(){' "$script"
grep -Fq 'chmod 0600 "$tmp"' "$script"
grep -Fq 'settings_menu(){' "$script"
grep -Fq '8) settings_menu ;;' "$script"
grep -Fq '下次安装/初始化时生效' "$script"
! grep -Fq 'source "$MANAGER_SETTINGS_FILE"' "$script"
grep -Fq 'IPV6_PROBE_TOTAL_TIMEOUT="$old_total"' "$script"
grep -Fq 'save_manager_settings || {' "$script"
grep -Fq 'mv -f "$tmp" "$MANAGER_SETTINGS_FILE" ||' "$script"

# One-click bootstrap must use the exact core artifact/hash already exercised by CI.
grep -Fq 'install_xray_core(){' "$script"
grep -Fq 'ensure_system_dependencies(){' "$script"
grep -Fq 'ensure_system_dependencies' "$script"
grep -Fq 'version="v26.11.9"' "$script"
grep -Fq 'expected_sha="b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82"' "$script"
grep -Fq 'sha256sum --check --status' "$script"
grep -Fq 'mv -f "$install_tmp" /usr/local/bin/xray' "$script"
grep -Fq 'apt-get install -y' "$script"
grep -Fq '当前架构 $arch 尚无经过验证' "$script"
! grep -Fq 'curl | bash' "$script"
