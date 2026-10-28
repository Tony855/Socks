# XrayL SOCKS / VMess / HTTP script

Current version: `2.4.1` (`VERSION`, `CHANGELOG.md`).

Client-facing configuration exports use a single public IPv4 address, independent of local interface and listener addresses. IPv6 and private/local addresses are not exported as the client connection endpoint.

## Public IPv4 selection

- Set `PUBLIC_IPV4_OVERRIDE` when the server is behind NAT or the public IPv4 is not configured on a local interface.
- Otherwise the script checks globally scoped local IPv4 addresses, then IPv4-only public discovery endpoints.
- If no public IPv4 can be validated, configuration generation stops rather than falling back to a private address or IPv6.

Example:

```bash
PUBLIC_IPV4_OVERRIDE=151.242.11.70 bash Xraysocks-DFauth.sh socks
```

The default start port is `23049` and the default port count is `2`, yielding endpoints such as:

```text
socks5://:@151.242.11.70:23049
socks5://:@151.242.11.70:23050
```

Use `bash Xraysocks-DFauth.sh --version` to print the version. Use `PUBLIC_IPV4_OVERRIDE=151.242.11.70 bash Xraysocks-DFauth.sh --detect-public-ip` to validate and print the endpoint address.

The CI suite validates shell syntax, version consistency, IPv4 classification, client exports, and the actual runtime JSON shape for SOCKS, VMess, and HTTP. It does not install Xray or start/restart host services. Runtime configuration is staged and JSON-generated with jq, validated with Xray when available, and backed up before activation. Staged runtime filenames end in `.json` so Xray can detect the format during validation. If the service fails to start after an update, the script restores the previous configuration and attempts to restart the previous service state. Invalid protocol, port range, and VMess UUID inputs are rejected.


## Script structure (v2.4.1)

The runtime remains a single Bash file, `Xraysocks-DFauth.sh`. Shared diagnostics, dependency checks, and port-range validation helpers live in that file; no runtime modules need to be installed separately. The CI tests source the functions without executing the interactive entry point.


## Exported authentication consistency (v2.4.1)

SOCKS5 and HTTP exports now reflect the selected authentication mode: anonymous exports omit credentials, while authenticated exports include JSON credentials and percent-encoded URI userinfo. JSON output is produced with `jq` so special characters do not corrupt the document; Proxifier XML credentials are escaped before writing.
