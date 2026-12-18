# XrayH-ipv6.sh

Version: `1.4.7`

独立中继脚本：**客户端通过本机公网 IPv4 入站，Xray Core 直接通过本机公网 IPv6 出站访问目标网站**。不连接上游代理，不修改 `Xraysocks-DFauth.sh`、`XrayL.sh` 或仓库现有 `VERSION`。

## 流程

客户端设备（浏览器/手机/电脑代理客户端）
→ 本机公网 IPv4 地址:端口（SOCKS5 / HTTP / VMess）
→ 本地 Xray Core（认证与路由）
→ `freedom` 直连出站，`sendThrough` 指定本机公网 IPv6 地址
→ 目标网站；响应沿连接返回客户端。

**IPv4 只作为客户端入口，出站明确绑定 IPv6 源地址；不存在上游代理或 IPv4 上游地址。** 本机绑定模式要求公网 IPv4 配置在本机网卡；NAT 模式允许公网 IPv4 是上游映射地址，本机只绑定实际本地 IPv4。IPv6 出站源地址必须配置在本机网卡。目标网站必须有可用 IPv6 地址；DNS 目标地址策略由 `streamSettings.sockopt.domainStrategy` 控制：`UseIPv6` 优先 IPv6，`ForceIPv6` 强制使用 IPv6，IPv4-only 目标在强制模式下无法连接。默认采用 `ForceIPv6`。

## 支持

- 本地 IPv4 入站：SOCKS5、HTTP、VMess（VMess 使用 TCP）。
- IPv4 入站支持本机公网地址直接绑定（`local`）和公网 IPv4 经上游 NAT 映射到本机地址（`nat`）；NAT 模式需要用户自行配置端口转发和云防火墙。
- 出站：Xray freedom 直连，源地址为指定的本机全局 IPv6；通过 `streamSettings.sockopt.domainStrategy` 选择 `UseIPv6` 或 `ForceIPv6`。
- 自动发现本机网卡上的全局公网 IPv6 地址；过滤 temporary、tentative、deprecated、dadfailed 和重复地址。可通过 `EGRESS_IPV6S` 手动指定地址（逗号或空格分隔），每个地址必须真实配置在本机网卡上。
- 多进程批量部署：每个 Xray 进程最多负责 `IP_PER_PROCESS` 个 IPv6，默认 50；进程数为 `ceil(IPv6 数量 / IP_PER_PROCESS)`。例如 120 个 IPv6、每进程 50 个，会创建 3 个独立 Xray 进程。
- 每批拥有独立配置和 systemd 服务：`/etc/xrayH-ipv6/batch-N.json`、`xrayH-ipv6-batch-N.service`；所有批次共用日志目录 `/var/log/xrayH-ipv6/`。端口按 IPv6 顺序连续分配，从 `INBOUND_PORT` 开始。
- 新配置先全部生成并通过 Xray `run -test`，再逐批启动和检查；失败时恢复部署前的批次配置、服务文件及 active/enabled 状态。只有新批次健康后才清理多余旧批次。
- 写入前运行官方 Xray Core 的 `run -test`；原子替换配置并在服务、监听或 IPv6 代理出口验证失败时回滚。
- SOCKS5/HTTP 部署后通过本地代理访问 `api64.ipify.org`，核对实际出口 IPv6 与配置的源地址；VMess 因需客户端协议栈，自动跳过此项并提示人工验证。

## 客户端配置导出

部署成功并通过监听与出口检查后，脚本会自动将当前协议的客户端配置写入 `/root/XrayH-exports/`（可用 `CLIENT_EXPORT_DIR` 指定其他绝对路径）。目录权限为 `0700`，导出文件权限为 `0600`；目录由脚本管理，切换协议时会整体替换为当前协议文件集，避免遗留旧协议节点。

- SOCKS5：`socks_import.txt`（逐行 URI）和 `socks_config.json`（包含 `protocol`、`timestamp`、`authentication`、`servers`）。
- HTTP：`http_import.txt` 和 `http_config.json`，字段结构与 SOCKS5 样例一致，协议标识为 `http`。
- VMess：`vmess_import.txt`（标准 `vmess://` Base64 分享链接）和 `v2rayn_config.json`（`version/remarks/servers` 结构，兼容你提供的 v2rayN 样例）。

客户端连接地址始终是公网 IPv4 入站地址，端口按 IPv6 出口列表顺序递增；IPv6 出口地址用于区分节点，不会错误地写成客户端连接地址。VMess 导出采用当前服务端实际配置的 TCP、无 TLS 参数，不会套用 WebSocket 示例。导出文件含明文凭据/UUID，请勿公开分享。

## 安装与使用

需要 Linux/systemd、Bash、`python3` 和 `iproute2`。SOCKS5/HTTP 需要 `curl` 用于出口检测；若未检测到 Xray Core，自动安装还需要 `curl` 和 `sha256sum`。脚本会自动检测 Xray Core；未安装时自动下载官方固定版本 `v26.11.9`，按 AMD64/ARM64 选择官方压缩包，并在 SHA256 校验及版本验证通过后安装到 `/usr/local/bin/xray`。已有 `/usr/local/bin/xrayL`、`/usr/local/bin/xray` 或 PATH 中的 Xray 会优先使用，不会覆盖或升级已有二进制。自动安装失败会停止部署，不修改现有服务配置。以 root 执行：

Requirements: Linux/systemd, Bash, `python3`, and `iproute2`. SOCKS5/HTTP require `curl` for egress probing; if Xray Core is missing, automatic installation additionally requires `curl` and `sha256sum`. The script detects Xray Core and automatically installs the pinned official `v26.11.9` release when missing, selecting the AMD64 or ARM64 archive and verifying its SHA-256 digest and binary version before installing to `/usr/local/bin/xray`. Existing Xray binaries are preferred and are never overwritten or upgraded. A failed installation stops deployment without changing existing service configuration. Run as root:

```bash
bash -n XrayH-ipv6.sh
./XrayH-ipv6.sh --help
./XrayH-ipv6.sh

# Optional: override the default maximum IPv6 addresses per Xray process.
IP_PER_PROCESS=100 ./XrayH-ipv6.sh

# Optional: manually provide the local public IPv6 addresses to use.
EGRESS_IPV6S="2606:4700:4700::1111,2606:4700:4700::1001" ./XrayH-ipv6.sh

# Preview generated batch JSON without installing systemd services.
INBOUND_PROTOCOL=socks INBOUND_LISTEN_IPV4=10.0.0.2 INBOUND_PORT=21080 \
INBOUND_USER=test INBOUND_PASS=change-me INBOUND_UUID=11111111-1111-4111-8111-111111111111 \
EGRESS_IPV6S="2606:4700:4700::1111,2606:4700:4700::1001" ./XrayH-ipv6.sh --generate-batch-test
```

默认会扫描本机所有有效公网 IPv6，无需逐个手工配置。默认 `IP_PER_PROCESS=50`，可直接修改脚本顶部变量，或在运行前通过环境变量覆盖（例如 `IP_PER_PROCESS=100 ./XrayH-ipv6.sh`）。如需手动指定 IPv6，使用 `EGRESS_IPV6S`，多个地址用逗号或空格分隔；示例地址仅用于说明格式，实际必须替换为已绑定在本机网卡上的全局公网 IPv6。批次端口从 `INBOUND_PORT` 开始按地址连续分配，端口范围必须完整落在 1024–65535。

交互时填写本机公网 IPv4 入站地址、IPv6 出站源地址、入站协议/端口和客户端认证。本机绑定模式要求公网 IPv4 配置在本机网卡；NAT 模式则填写公网映射地址和本机实际监听地址。NAT 模式不会自动修改上游路由器或云 NAT 规则，必须提前配置端口转发。请在主机和云防火墙仅开放需要的 IPv4 入站端口。

## 限制与安全

- SOCKS5/HTTP/VMess 当前均未配置 TLS；认证不等于加密。脚本会显示安全警告，但不会要求输入 `YES`，也不会验证防火墙状态。部署前仍应在主机/云防火墙配置可信来源 IP 白名单；更安全的生产方案应增加 TLS/安全传输层。
- VMess 当前使用 TCP，脚本未配置 TLS/WS。不要把它视为默认安全的公网传输。
- Xray Core 已将 VMess 标记为弃用；脚本仍保留它以兼容现有客户端。选择 VMess 时安装器会显示提示。新部署应优先采用具有加密传输的方案；本脚本当前不会自动配置 TLS。
- Xray Core 对 VMess 入站默认启用私有目标地址防护，访问 loopback、RFC1918/ULA 等私有地址可能被拦截。这是防止代理被滥用访问内网的安全保护；不要为了测试或图方便在生产中全局放开私有地址。
- `UseIPv6` 是 IPv6 优先策略，不等于严格 IPv6-only；需要禁止 IPv4 回退时选择 `ForceIPv6`。
- 服务以 `nobody` 运行，因此入站端口限制为 1024–65535，不授予绑定特权端口的额外 capability。
- Xray 配置测试仅验证配置结构。SOCKS5/HTTP 会自动执行真实代理出口检测；VMess 需要使用 VMess 客户端进行端到端验证。出口检测服务不可达、IPv6 路由异常或实际出口地址与配置不一致时，部署会失败并回滚。

## VMess 客户端端到端验证（生产部署必做）

VMess 安装阶段只检查 Xray 服务进程和 TCP 监听，不会自动验证客户端认证或公网 IPv6 出口。请在**另一台真实客户端设备**执行以下步骤；不要在中继服务器本机用 loopback 测试代替公网验证。

1. 在客户端安装 Xray Core，创建 `client.json`。将 `SERVER_PUBLIC_IPV4`、`21080` 和 `VMESS_UUID` 替换为服务端实际公网 IPv4、端口和安装时生成/填写的 UUID：

```json
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": 10808,
      "protocol": "socks",
      "settings": { "auth": "noauth", "udp": false }
    }
  ],
  "outbounds": [
    {
      "protocol": "vmess",
      "settings": {
        "vnext": [
          {
            "address": "SERVER_PUBLIC_IPV4",
            "port": 21080,
            "users": [
              {
                "id": "VMESS_UUID",
                "alterId": 0,
                "security": "auto"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "none"
      }
    }
  ]
}
```

2. 在客户端终端先检查配置，再启动客户端：

```bash
xray run -test -config client.json
xray run -config client.json
```

3. 在客户端另一个终端通过本地 SOCKS 端口访问 IPv6 检测服务：

```bash
curl --fail --show-error --proxy socks5h://127.0.0.1:10808 https://api64.ipify.org
```

返回值必须是端口 `21080` 对应的第一条 `EGRESS_IPV6S` 地址，且必须是 IPv6 地址。若返回其他地址、连接失败或认证失败，VMess 端到端验证不通过。再检查 IPv4-only 目标在 `ForceIPv6` 下不能经此代理成功：

```bash
curl --fail --max-time 10 --proxy socks5h://127.0.0.1:10808 https://ipv4.icanhazip.com
```

此 IPv4-only 请求预期失败；如果成功，需调查是否存在 IPv4 回退或配置未生效。完成后停止客户端进程。测试前确保客户端能访问服务端 TCP 端口，云防火墙和主机防火墙已限制来源 IP。

> 安全提示：当前 VMess 入站未启用 TLS，以上示例的 `security: none` 是明文 TCP 传输。仅在受信任网络或已严格限制来源 IP 的测试环境使用，不应将其视为安全的公网传输方案。

### CI VMess 集成测试边界

CI 使用真实 Xray Core 客户端与服务端进行 VMess 握手。测试在 loopback 网卡配置两个不同的全局 IPv6 地址：服务端通过 `sendThrough` 绑定源地址 `2606:4700:4700::1111`，并访问仅监听目标地址 `2606:4700:4700::2222` 的 HTTP 服务。这样同时覆盖 VMess 协议、认证、IPv6 源地址绑定和 IPv6-only 出站；但仍不等同于真实公网 IPv6 路由、NAT 或云防火墙验证，生产公网测试仍需按上面的步骤执行。

## 多进程批次生产验收 / Multi-process production acceptance

核心安装脚本部署完成后，可使用独立的只读验收工具检查每个批次。它会核对批次配置与 systemd 单元是否一一对应、服务是否 active/enabled、Xray 配置是否通过 `run -test`、端口是否监听、每个 `sendThrough` IPv6 是否仍绑定本机网卡，以及 SOCKS/HTTP 代理的实际公网出口是否与配置一致。

快速检查（跳过外部网络探测）：

```bash
sudo python3 scripts/xrayh-ipv6-production-acceptance.py --quick
```

完整检查（默认；逐个验证 SOCKS/HTTP 入站的公网 IPv6 出口）：

```bash
sudo python3 scripts/xrayh-ipv6-production-acceptance.py --network
```

可通过 `--config-dir`、`--unit-dir`、`--xray-bin` 指定非默认路径。VMess 不会由该工具伪造客户端探测；它会验证服务、配置和监听，并明确提示仍需真实 VMess 客户端端到端验收。该工具只读，不会重启/启用/停止服务，不会修改配置或防火墙，也不会输出代理密码。

## CI

```bash
bash -n XrayH-ipv6.sh
bash tests/test_xrayh_ipv6.sh XrayH-ipv6.sh
```

### Xray Core compatibility and CI verification

- The generated freedom outbound places the IPv6 policy at `streamSettings.sockopt.domainStrategy`, alongside the explicit `sendThrough` source address. This avoids the deprecated `outbound.targetStrategy` and `freedom.domainStrategy` compatibility migrations.
- The installer pins official Xray Core `v26.11.9`; AMD64 and ARM64 release archive SHA-256 digests are embedded and verified before extraction. CI independently pins the AMD64 digest for real-core tests.
- CI starts a real VMess server and client, then requests a target bound only to IPv6. This proves VMess can carry traffic through the IPv4 listener to an IPv6-only destination in the isolated runner.
- Xray Core 26.11.9 itself emits a deprecation warning for VMess. The protocol remains supported for compatibility in this script, but operators should consider VLESS with encryption for new deployments.


## 公网入站安全与防火墙端口 / Public ingress security and firewall ports

**当前脚本没有配置 TLS。** SOCKS5/HTTP 用户名密码以及 VMess UUID 只用于认证，不会加密客户端到服务器之间的传输。不要将未加密代理端口无条件开放给整个互联网。

**TLS is not configured by this script.** SOCKS5/HTTP credentials and the VMess UUID provide authentication, not encryption between the client and server. Do not expose an unencrypted proxy port to the entire Internet.

- 脚本显示明文入站安全警告，但不要求输入 `YES`；它不会读取、创建或验证 UFW、nftables、iptables 规则，也不会验证云安全组或来源 IP 白名单。
- 请在主机防火墙和云安全组同时限制来源为可信客户端公网 IP/CIDR。NAT 模式还要在上游 NAT/路由器设置相同的端口转发与访问限制。
- SOCKS5 默认 `SOCKS_UDP_ENABLED=true`，因此默认端口需要同时允许 TCP 和 UDP。HTTP/VMess 只需要 TCP。若设置 `SOCKS_UDP_ENABLED=false`，SOCKS5 只需要 TCP。
- SOCKS/HTTP 用户名不能包含冒号，用户名和密码不能包含 CR/LF 换行符；密码可以包含冒号。
- 若部署 N 个 IPv6，必须开放从 `INBOUND_PORT` 到 `INBOUND_PORT + N - 1` 的连续端口；例如起始端口 21080、3 个 IPv6，对应 TCP 21080–21082。SOCKS5 且 UDP 开启时，同一范围还必须开放 UDP。脚本部署完成时会输出完整端口范围。

- The script displays a plaintext-ingress warning but does not require typing `YES`. It does not read, create, or verify UFW, nftables, or iptables rules, and does not verify cloud security groups or source IP allowlists.
- Restrict inbound sources to trusted client public IP/CIDR in both the host firewall and cloud security group. In NAT mode, apply matching port forwarding and access restrictions on the upstream NAT/router.
- SOCKS5 defaults to `SOCKS_UDP_ENABLED=true`, so the default listener needs both TCP and UDP. HTTP and VMess need TCP only. With `SOCKS_UDP_ENABLED=false`, SOCKS5 needs TCP only.
- For N IPv6 egresses, open the consecutive range `INBOUND_PORT` through `INBOUND_PORT + N - 1`; for example, start port 21080 with 3 IPv6 addresses uses TCP 21080–21082. When SOCKS5 UDP is enabled, open the same UDP range. The installer prints the full range after deployment.

| 协议 / Protocol | 默认需要开放 / Default inbound rules |
|---|---|
| SOCKS5（UDP 默认开启 / UDP enabled by default） | TCP + UDP：起始端口至起始端口 + IPv6 数量 - 1（单 IPv6 示例：21080） |
| SOCKS5（UDP 关闭 / UDP disabled） | TCP：起始端口至起始端口 + IPv6 数量 - 1 |
| HTTP | TCP：起始端口至起始端口 + IPv6 数量 - 1 |
| VMess TCP | TCP：起始端口至起始端口 + IPv6 数量 - 1 |

### 安全部署建议 / Safer deployment recommendations

1. 首先只允许自己的客户端公网 IP/CIDR 访问代理端口；不要设置为 `0.0.0.0/0`。
2. 若客户端公网 IP 会变化，优先通过 VPN/安全隧道接入，而不是取消来源限制。
3. 在真实客户端分别验证 SOCKS/HTTP TCP 与 SOCKS5 UDP。CI 的 loopback 测试不能验证云安全组、公网 NAT 或真实运营商路由。
4. 对需要在不可信网络中使用的部署，应先在脚本外配置并验证可靠的加密传输层；不要把当前明文入站当作 TLS 已启用。

1. Allow only your client public IP/CIDR to reach the proxy port; do not use `0.0.0.0/0`.
2. If client public IPs change, prefer access through a VPN/secure tunnel rather than removing source restrictions.
3. Verify SOCKS/HTTP TCP and SOCKS5 UDP separately from a real client. Loopback CI tests cannot validate cloud security groups, public NAT, or real carrier routing.
4. For use over untrusted networks, configure and verify a reliable encrypted transport outside this script first; do not treat the current plaintext inbound as TLS-enabled.


## SOCKS/HTTP credentials / 代理账号密码

For SOCKS5 and HTTP deployments, the installer defaults to username `socksadmin` and generates a cryptographically secure random password when `INBOUND_PASS` is unset. The generated credentials are printed after a successful deployment; save them securely.

Override either value with environment variables:

```bash
INBOUND_USER="myuser" INBOUND_PASS="my-strong-password" sudo -E bash XrayH-ipv6.sh
```

Or export them before running the installer:

```bash
export INBOUND_USER="myuser"
export INBOUND_PASS="my-strong-password"
sudo -E bash XrayH-ipv6.sh
```

Leaving `INBOUND_PASS` unset or empty generates a new random password. Interactive deployment also allows accepting the defaults or entering overrides. Avoid putting passwords in shell history or sharing terminal output.
