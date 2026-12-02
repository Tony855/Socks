# XrayH IPv6 Batch — production acceptance

Run this checklist on the deployed Debian/Ubuntu server after installation or after changing instance credentials/lifecycle state.

## 1. Read-only server audit

Copy or pull the current repository version, then run:

```bash
sudo bash scripts/xrayh-production-acceptance.sh
```

The script checks:

- `instances.tsv`, `disabled.tsv`, server inbound/routing/outbound mappings.
- Every enabled instance maps to its configured `sendThrough` IPv6.
- Individual client JSON and `client-all.json` include the expected protocol and port without printing credentials.
- Xray validates the server config, aggregate client config, and each enabled individual client config.
- Client directory/file permissions are `0700`/`0600`.
- systemd service is active and enabled, and each enabled TCP port is listening.
- Each enabled IPv6 is assigned locally and, by default, a real HTTPS request bound to that source address returns the exact same IPv6 from `api64.ipify.org`.

For a config/service-only check that does not contact the public Internet:

```bash
sudo bash scripts/xrayh-production-acceptance.sh --quick
```

Optional path overrides:

```bash
sudo XRAYH_CONFIG_DIR=/etc/xrayH-ipv6-batch XRAY_BIN=/usr/local/bin/xray \
  bash scripts/xrayh-production-acceptance.sh
```

This is a read-only checker. It does not restart Xray, modify configuration, rotate credentials, or change host/cloud firewall rules. It does not display usernames, passwords, or UUIDs.

## 2. External IPv4 ingress and protocol acceptance

The server-side checker cannot prove that a remote network can reach the public IPv4/NAT path. From a separate client network:

1. Import the matching `client-NNN.json` file or use the corresponding values from the protected client export.
2. For SOCKS and HTTP, request `https://api64.ipify.org` through that specific proxy. The returned IPv6 must equal the instance's IPv6 in `instances.tsv`.
3. For VMess, run the client config on the remote device and request the same IPv6 endpoint through its local SOCKS listener. Do not substitute a loopback-only CI test for this public-path check.
4. Test an incorrect credential and confirm the server rejects it.
5. Confirm a disabled instance no longer accepts new connections, while enabled instances remain usable.

Do not paste client JSON, passwords, or UUIDs into tickets or public logs. Current SOCKS/HTTP/VMess transports do not provide transport encryption by default; restrict source IPs using your existing host/cloud firewall policy and use a protected transport for public production exposure.

## 3. Acceptance evidence

Record, without secrets:

- Date/time and server hostname.
- Script version/commit SHA.
- Number of enabled and disabled instances.
- PASS/FAIL output for each server-side check.
- External client network used, protocol, instance index, and observed IPv6.
- Whether invalid credentials and disabled instances were rejected.

A `PRODUCTION CHECK: PASS` result covers the checks performed by this script only. It does not certify external firewall/NAT reachability, client compatibility on every device, or the security of plaintext transports.
