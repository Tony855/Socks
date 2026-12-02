# XrayH-ipv6.sh

Version: `1.2.0` (release candidate)

独立中继脚本：**客户端通过本机公网 IPv4 入站，Xray Core 直接通过本机公网 IPv6 出站访问目标网站**。不连接上游代理，不修改 `Xraysocks-DFauth.sh`、`XrayL.sh` 或仓库现有 `VERSION`。

## 流程

客户端设备（浏览器/手机/电脑代理客户端）
→ 本机公网 IPv4 地址:端口（SOCKS5 / HTTP / VMess）
→ 本地 Xray Core（认证与路由）
→ `freedom` 直连出站，`sendThrough` 指定本机公网 IPv6 地址
→ 目标网站；响应沿连接返回客户端。

**IPv4 只作为客户端入口，出站明确绑定 IPv6 源地址；不存在上游代理或 IPv4 上游地址。** 本机绑定模式要求公网 IPv4 配置在本机网卡；NAT 模式允许公网 IPv4 是上游映射地址，本机只绑定实际本地 IPv4。IPv6 出站源地址必须配置在本机网卡。目标网站必须有可用 IPv6 地址；DNS 目标地址策略由 outbound 的 `targetStrategy` 控制：`UseIPv6` 优先 IPv6，`ForceIPv6` 强制使用 IPv6，IPv4-only 目标在强制模式下无法连接。默认采用 `ForceIPv6`。

## 支持

- 本地 IPv4 入站：SOCKS5、HTTP、VMess（VMess 使用 TCP）。
- IPv4 入站支持本机公网地址直接绑定（`local`）和公网 IPv4 经上游 NAT 映射到本机地址（`nat`）；NAT 模式需要用户自行配置端口转发和云防火墙。
- 出站：Xray freedom 直连，源地址为指定的本机全局 IPv6；通过 outbound `targetStrategy` 选择 `UseIPv6` 或 `ForceIPv6`。
- 独立配置、systemd 服务和日志路径：`/etc/xrayH-ipv6/config.json`、`xrayH-ipv6.service`、`/var/log/xrayH-ipv6/`。
- 写入前运行官方 Xray Core 的 `run -test`；原子替换配置并在服务、监听或 IPv6 代理出口验证失败时回滚。
- SOCKS5/HTTP 部署后通过本地代理访问 `api64.ipify.org`，核对实际出口 IPv6 与配置的源地址；VMess 因需客户端协议栈，自动跳过此项并提示人工验证。

## 安装与使用

需要 Linux/systemd、Bash、`jq`、`python3`、`iproute2` 和已安装的 Xray Core。以 root 执行：

```bash
bash -n XrayH-ipv6.sh
./XrayH-ipv6.sh --help
./XrayH-ipv6.sh
```

交互时填写本机公网 IPv4 入站地址、IPv6 出站源地址、入站协议/端口和客户端认证。本机绑定模式要求公网 IPv4 配置在本机网卡；NAT 模式则填写公网映射地址和本机实际监听地址。NAT 模式不会自动修改上游路由器或云 NAT 规则，必须提前配置端口转发。请在主机和云防火墙仅开放需要的 IPv4 入站端口。

## 限制与安全

- SOCKS5/HTTP/VMess 当前均未配置 TLS；认证不等于加密。公网部署必须先配置主机/云防火墙来源 IP 白名单，并在交互提示中输入 `YES` 确认风险；自动化部署需显式设置 `INBOUND_SECURITY_ACK=1`。更安全的生产方案应增加 TLS/安全传输层。
- VMess 当前使用 TCP，脚本未配置 TLS/WS。不要把它视为默认安全的公网传输。
- `UseIPv6` 是 IPv6 优先策略，不等于严格 IPv6-only；需要禁止 IPv4 回退时选择 `ForceIPv6`。
- 服务以 `nobody` 运行，因此入站端口限制为 1024–65535，不授予绑定特权端口的额外 capability。
- Xray 配置测试仅验证配置结构。SOCKS5/HTTP 会自动执行真实代理出口检测；VMess 需要使用 VMess 客户端进行端到端验证。出口检测服务不可达、IPv6 路由异常或实际出口地址与配置不一致时，部署会失败并回滚。

## CI

```bash
bash -n XrayH-ipv6.sh
bash tests/test_xrayh_ipv6.sh XrayH-ipv6.sh
```
