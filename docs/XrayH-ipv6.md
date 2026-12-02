# XrayH-ipv6.sh

Script version: `1.2.0`.

独立中继脚本：**客户端通过本机公网 IPv4 入站，Xray Core 直接通过本机公网 IPv6 出站访问目标网站**。不连接上游代理，不修改 `Xraysocks-DFauth.sh`、`XrayL.sh` 或仓库现有 `VERSION`。

## 流程

客户端设备（浏览器/手机/电脑代理客户端）
→ 本机公网 IPv4 地址:端口（SOCKS5 / HTTP / VMess）
→ 本地 Xray Core（认证与路由）
→ `freedom` 直连出站，`sendThrough` 指定本机公网 IPv6 地址
→ 目标网站；响应沿连接返回客户端。

**IPv4 只作为客户端入口，出站明确绑定 IPv6 源地址；不存在上游代理或 IPv4 上游地址。** 脚本要求 IPv4 和 IPv6 都是本机网卡上已配置的公网地址。默认使用 `ForceIPv6`：目标域名必须解析到 IPv6，否则连接失败，不回退 IPv4。可通过 `EGRESS_IPV6_STRATEGY=UseIPv6` 选择兼容模式；该模式在 IPv6 解析不满足条件时可能回退到 `AsIs`，不保证 IPv6-only。

## 支持

- 本地 IPv4 入站：SOCKS5、HTTP、VMess（VMess 使用 TCP）。
- 出站：Xray freedom 直连，源地址为指定的本机全局 IPv6；默认 `streamSettings.sockopt.domainStrategy=ForceIPv6`，可选 `UseIPv6` 兼容模式。
- 独立配置、systemd 服务和日志路径：`/etc/xrayH-ipv6/config.json`、`xrayH-ipv6.service`、`/var/log/xrayH-ipv6/`。
- 写入前运行官方 Xray Core 的 `run -test`；原子替换配置并在服务重启失败时尝试回滚。

## 安装与使用

需要 Linux/systemd、Bash、`jq`、`python3`、`iproute2` 和已安装的 Xray Core。以 root 执行：

```bash
bash -n XrayH-ipv6.sh
./XrayH-ipv6.sh --help
./XrayH-ipv6.sh
```

交互时填写本机公网 IPv4 入站地址、IPv6 出站源地址、入站协议/端口和客户端认证。地址必须配置在本机网卡上。由于所有当前入站协议都没有 TLS，交互部署还必须确认已配置来源 IP 白名单。非交互部署默认拒绝；仅在已配置云安全组和主机防火墙来源白名单后，显式设置 `INBOUND_ALLOW_INSECURE_PUBLIC=1` 才允许继续。该变量只是风险确认，不会替你创建防火墙规则。

## 限制与安全

- SOCKS5/HTTP 入站本身不加密；认证不等于加密。VMess 当前使用 TCP，也未配置 TLS/WS。三种入口都不能视为安全的加密公网传输。公网使用前必须设置云安全组和主机防火墙来源白名单；不要在不可信网络中传输凭据。
- Xray 26.11.9 对当前 VMess 配置会输出弃用警告，指出其缺少前向保密且不推荐继续使用。VMess 仅为兼容保留；新接入应规划迁移到 VLESS Encryption 等现代安全传输。
- 目标网站若仅有 IPv4 地址，默认 `ForceIPv6` 会拒绝连接；`UseIPv6` 兼容模式可能回退到 `AsIs`，不适用于要求严格 IPv6-only 的场景。
- Xray 配置测试仅验证配置结构。真实验证代理流量出口，需要通过实际入站代理请求 IPv6 检测站点，并核对返回地址与指定的 `EGRESS_IPV6`；单独执行服务器上的 `curl -6` 不能证明代理流量走了该出口。还需检查防火墙、IPv6 路由和目标站点是否支持 IPv6。

## CI

```bash
bash -n XrayH-ipv6.sh
bash tests/test_xrayh_ipv6.sh XrayH-ipv6.sh
```
