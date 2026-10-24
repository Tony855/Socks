# Changelog

## 2.0.0 - 2026-10-24
- Separate the client-facing server address from local interface/listener addresses.
- Export endpoints exclusively with the first detected public IPv4 address; never publish IPv6 or private/local interface IPs in client links.
- Add an explicit `PUBLIC_IPV4_OVERRIDE` option for NAT or provider environments where local interfaces do not carry the public IPv4.
- Reject private, loopback, link-local, carrier-grade NAT, documentation, multicast, and reserved IPv4 ranges during automatic detection.
- Add `--version` and `--detect-public-ip` commands.
- Validate start port and configurable port count; default endpoint range is 23049-23050.
- Add CI checks for Bash syntax, version recording, and public IPv4 detection.
