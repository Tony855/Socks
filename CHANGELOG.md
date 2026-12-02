## XrayH-ipv6.sh 1.2.0 - 2026-12-02
- Fix the Xray freedom outbound JSON: configure IPv6 domain strategy under `streamSettings.sockopt` and remove the invalid routing-level strategy.
- Default to `ForceIPv6` fail-closed behavior; expose `UseIPv6` only as an explicit compatibility mode.
- Stop candidate processes during rollback, restore prior active/enabled state, retain backups after incomplete recovery, and never restart an unverified candidate.
- Require explicit acknowledgement before exposing plaintext public inbounds; document the need for host/cloud firewall source allowlists.
- Expand real-core config and mocked systemd rollback regression coverage.
- Document the VMess deprecation warning emitted by current Xray Core and the need to migrate new deployments to a modern encrypted transport.

# Changelog

## 2.5.2 - 2026-10-29
- Put the newly generated inbound-specific direct routing rule before retained legacy rules so catch-all rules cannot intercept the new SOCKS5 listener.
- Advertise the detected public IPv4 as the SOCKS UDP relay IP instead of `0.0.0.0`.
- Add regression coverage for catch-all routing precedence and public UDP relay IP generation.

## 2.5.1 - 2026-10-28
- Fix stale routing rules when replacing an inbound on an existing port; remove the replaced inbound's tags from old rules while preserving rules for unrelated inbounds.
- Add regression coverage for SOCKS5/VMess coexistence, same-port replacement, routing preservation, and stale-route removal.


## 2.5.0 - 2026-10-28
- Default SOCKS5 configuration to port 21080 and enable username/password authentication by default.
- Preserve unrelated existing Xray inbounds and outbound/routing settings when adding or updating a protocol; replace only inbounds on the selected ports.
- Preflight selected ports for conflicts and retain staged validation plus automatic rollback on service failure.
- Add regression tests for SOCKS5 + VMess coexistence, same-port replacement, and authentication settings.

## 2.4.3 - 2026-10-28
- Preserve existing `/var/log/xrayL` logs during installation instead of recursively deleting the directory.
- Create missing access/error logs and set service-user ownership and restrictive permissions explicitly.
- Add CI regression coverage to prevent destructive log-directory cleanup from returning.

## 2.4.2 - 2026-10-28
- Fix XrayL service startup by generating Xray-compatible JSON at /etc/xrayL/config.json and using the matching `run -config` systemd command.
- Create access/error logs with ownership and permissions readable/writable by the `nobody` service account, preventing logger permission failures.
- Validate the generated configuration before restarting; report service failure with recent journal logs.
- Stop treating every address from `hostname -I` as a public endpoint; bind listeners to `0.0.0.0` and let the client use the provider's actual public IPv4.
- Add safer port/count validation, generated SOCKS passwords when omitted, and CI checks for XrayL syntax, version, JSON config path, and log permissions.

## 2.4.1 - 2026-10-28
- Keep staged runtime configuration filenames ending in `.json` so current Xray versions can identify the JSON format during `run -test`.
- Add a regression test for the staged configuration filename.

## 2.4.0 - 2026-10-24
- Align SOCKS5 and HTTP export metadata with the selected authentication mode; anonymous exports no longer contain empty credentials.
- Generate export JSON with jq to safely encode special characters, percent-encode URI userinfo, and escape Proxifier XML credentials.
- Add tests for anonymous/authenticated export consistency and URI encoding.

## 2.3.0 - 2026-10-24
- Add defensive validation for runtime protocol, port ranges, jq dependency, and VMess UUID format.
- Roll back the active JSON configuration if systemd reload or service restart fails, and attempt recovery using the previous configuration.
- Extend tests for authenticated JSON escaping and invalid runtime input rejection.

## 2.2.0 - 2026-10-24
- Replace invalid TOML-like daemon configuration with generated Xray JSON for SOCKS, VMess/WebSocket, and HTTP inbounds.
- Validate staged configuration with the Xray binary when available, back up the prior JSON config, and update the systemd unit to the JSON path.
- Restrict runtime config file permissions while keeping it readable by the `nobody` service account.
- Expand CI tests to parse and assert the generated runtime configuration for all supported protocols.

## 2.1.0 - 2026-10-24
- Keep runtime implementation in one Bash file while adding shared diagnostic, dependency, and port-range validation helpers.
- Guard the interactive entry point so tests can source the script without running installation or prompting.
- Update CI to run on refactor branches and align the repository version metadata.

## 2.0.0 - 2026-10-24
- Separate the client-facing server address from local interface/listener addresses.
- Export SOCKS5, VMess, and HTTP client endpoints using the same detected public IPv4; IPv6 is never advertised as the endpoint.
- Add `PUBLIC_IPV4_OVERRIDE` for NAT/provider environments where the public IPv4 is not assigned to a local interface.
- Reject private, loopback, link-local, carrier-grade NAT, documentation, multicast, and reserved IPv4 ranges during detection.
- Add `--version` and `--detect-public-ip` commands.
- Validate port input and add a configurable port count (default two ports, starting at 23049).
- Add GitHub Actions checks for syntax, version consistency, IP classification, and real protocol export functions.
