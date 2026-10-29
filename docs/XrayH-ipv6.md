# XrayH-ipv6.sh

独立的 IPv6 入站 / IPv4 上游出站中继脚本。它不会修改 `Xraysocks-DFauth.sh`、`XrayL.sh` 或仓库现有 `VERSION`。

## 工作方式

- 本机客户端只通过明确指定的全局 IPv6 地址连接入站端口。
- 上游代理入口必须填写可路由的 IPv4 地址。
- 上游 outbound 显式设置 `sendThrough: 0.0.0.0`，将出站源地址约束为本机 IPv4。
- 入站流量路由到唯一的 `upstream-proxy` 出站；不生成 `freedom` 直连出站。
- 配置、服务和日志使用独立路径，避免与原脚本冲突。

## 协议支持

| 方向 | 协议 |
| --- | --- |
| 本地 IPv6 入站 | SOCKS5、HTTP、VMess |
| 上游 IPv4 出站 | SOCKS5、HTTP、VMess、VLESS、Trojan、Shadowsocks |
| VMess / VLESS / Trojan 传输 | TCP、WebSocket、gRPC |
| TLS | 上游支持 TLS/SNI；SOCKS/HTTP 上游可选 TLS |

当前不支持 VLESS REALITY、TLS 证书自动签发、Hysteria、MASQUE、WireGuard 出站，也不提供 Shadowsocks/VLESS/Trojan 本地入站。不能把“多协议上游”理解成已实现 Xray 的所有协议。

## 要求

- Linux，systemd
- Bash、`jq`、`python3`、`iproute2`
- 已安装可运行的 Xray Core
- 本机已配置可用的全局 IPv6 地址和公网 IPv4
- 上游代理服务已运行，协议、端口、认证信息和 TLS/SNI 必须匹配

## 使用

以 root 执行：

```bash
chmod +x XrayH-ipv6.sh
./XrayH-ipv6.sh --help
./XrayH-ipv6.sh
```

交互流程会询问本地 IPv6 监听地址/端口、本地入站协议和认证信息、上游 IPv4/端口、上游协议和认证/TLS 参数。默认本地入站协议为 VMess，避免默认选择不加密传输的 SOCKS5/HTTP。脚本在写入正式配置前先运行 Xray 配置测试；通过后以同目录临时文件原子替换配置，并备份已有配置与服务单元。若服务重启失败，会尝试恢复旧配置和旧服务单元。

生成配置位置：`/etc/xrayH-ipv6/config.json`  
systemd 服务：`xrayH-ipv6.service`  
日志位置：`/var/log/xrayH-ipv6/`

## 安全注意事项

- 公网 SOCKS5/HTTP 入站强制要求非空用户名和密码，不能留空；但协议本身不加密；认证信息仍可能被链路监听。只在可信链路使用，或通过防火墙限制可信客户端来源。需要公网安全访问时优先使用有适当加密配置的协议。
- 当前版本关闭 SOCKS 入站 UDP，以避免未验证的 UDP relay 行为造成 IPv4 暴露。
- 上游 SOCKS/HTTP 若关闭 TLS，会有明文传输风险；脚本会显示警告。
- 请在云防火墙和主机防火墙中只开放所需 IPv6 入站端口；不要直接开放所有管理端口。
- `xray run -test` 只能验证配置结构，不能验证真实上游凭据、服务器可达性、TLS 证书和实际吞吐。
- 服务使用 `nobody` 运行。配置文件仅 root 可写，服务组可读；日志目录归服务用户管理。

## CI 测试

```bash
bash -n XrayH-ipv6.sh
bash tests/test_xrayh_ipv6.sh XrayH-ipv6.sh
```

GitHub Actions 下载官方 Xray Core 后，测试生成的六种上游协议配置及 SOCKS/HTTP TLS 配置，并检查 IPv6 监听、IPv4 上游源地址、路由目标、认证字段和非法参数拒绝逻辑。
