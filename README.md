# XrayL SOCKS / VMess / HTTP script

Current version: `2.0.0` (see [`VERSION`](VERSION) and [`CHANGELOG.md`](CHANGELOG.md)).

The script keeps the exported client connection endpoint separate from local listen addresses. Client links use one public IPv4 address for all generated ports. This deliberately does not advertise IPv6 addresses.

## Public IPv4 selection

1. Set `PUBLIC_IPV4_OVERRIDE` when the server is behind NAT or its public IPv4 is not configured on a local interface.
2. Otherwise the script looks for a public IPv4 assigned to a globally scoped local interface.
3. If none is found, it tries IPv4-only public address discovery endpoints.
4. It fails closed if no public IPv4 can be validated. It does not fall back to private IPv4 or IPv6.

Example:

```bash
PUBLIC_IPV4_OVERRIDE=151.242.11.70 sudo -E bash Xraysocks-DFauth.sh socks
```

The configuration prompt defaults to two ports, so a server address of `151.242.11.70` produces endpoints like:

```text
socks5://:@151.242.11.70:23049
socks5://:@151.242.11.70:23050
```

Run `bash Xraysocks-DFauth.sh --version` to print the script version. Run `PUBLIC_IPV4_OVERRIDE=151.242.11.70 bash Xraysocks-DFauth.sh --detect-public-ip` to validate and print the selected public IPv4.

> Note: Validate the generated Xray configuration against the installed Xray core before production use; this CI focuses on shell syntax and address selection and does not start/restart host services.
