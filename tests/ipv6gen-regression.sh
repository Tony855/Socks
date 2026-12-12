#!/usr/bin/env bash
set -euo pipefail
SCRIPT=${1:-"$(git rev-parse --show-toplevel 2>/dev/null)/ipv6gen.sh"}
command -v python3 >/dev/null
command -v bash >/dev/null
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

bash -n "$SCRIPT"
bash "$SCRIPT" -h >/dev/null
awk '/^cat > "\$TMPPY" <<'\''PY'\''$/ { inside=1; next } inside && /^PY$/ { exit } inside { print }' "$SCRIPT" > "$tmp/helper.py"
python3 -m py_compile "$tmp/helper.py"

cat > "$tmp/netplan.yaml" <<'YAML'
network:
  version: 2
  ethernets:
    eth0:
      addresses:
        - 192.0.2.10/24
        - 2001:db8::1/64
YAML

python3 "$tmp/helper.py" write --file "$tmp/netplan.yaml" --key eth0 --mode append --addrs 2001:db8::2/64
python3 - "$tmp/netplan.yaml" <<'PY'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
values = doc["network"]["ethernets"]["eth0"]["addresses"]
assert "192.0.2.10/24" in values
assert "2001:db8::1/64" in values
assert "2001:db8::2/64" in values
PY

python3 "$tmp/helper.py" write --file "$tmp/netplan.yaml" --key eth0 --mode overwrite --addrs 2001:db8::3/64
python3 - "$tmp/netplan.yaml" <<'PY'
import sys, yaml
values = yaml.safe_load(open(sys.argv[1]))["network"]["ethernets"]["eth0"]["addresses"]
assert values == ["192.0.2.10/24", "2001:db8::3/64"], values
PY

if python3 "$tmp/helper.py" write --file "$tmp/netplan.yaml" --key eth0 --mode append --addrs 192.0.2.20/24; then
  echo "ERROR: non-IPv6 address was accepted" >&2
  exit 1
fi

python3 "$tmp/helper.py" export --iface eth0 --key eth0 --file "$tmp/netplan.yaml" --out "$tmp/export.yaml" --addrs 2001:db8::4/64
if grep -qi 'macaddress' "$tmp/export.yaml"; then
  echo "ERROR: export unexpectedly pins source MAC" >&2
  exit 1
fi



# Overwrite must refuse a device split across multiple Netplan fragments.
cat > "$tmp/secondary.yaml" <<'YAML'
network:
  version: 2
  ethernets:
    eth0:
      addresses:
        - 2001:db8::99/64
YAML
if python3 "$tmp/helper.py" check-overwrite --file "$tmp/netplan.yaml" --key eth0 --iface eth0 --mac ''; then
  echo "ERROR: overwrite accepted a device split across Netplan files" >&2
  exit 1
fi

# Existing export targets must never be overwritten.
printf 'user-owned file\n' > "$tmp/protected.yaml"
if python3 "$tmp/helper.py" export --iface eth0 --key eth0 --file "$tmp/netplan.yaml" --out "$tmp/protected.yaml" --addrs 2001:db8::5/64; then
  echo "ERROR: export overwrote an existing file" >&2
  exit 1
fi
grep -qx 'user-owned file' "$tmp/protected.yaml"

# Failed writes must leave the original YAML unchanged.
cp "$tmp/netplan.yaml" "$tmp/before-invalid.yaml"
if python3 "$tmp/helper.py" write --file "$tmp/netplan.yaml" --key eth0 --mode append --addrs not-an-ipv6-address; then
  echo "ERROR: invalid address was accepted" >&2
  exit 1
fi
cmp -s "$tmp/netplan.yaml" "$tmp/before-invalid.yaml"

# Atomic replacement preserves the original permission bits.
chmod 640 "$tmp/netplan.yaml"
python3 "$tmp/helper.py" write --file "$tmp/netplan.yaml" --key eth0 --mode append --addrs 2001:db8::6/64
[[ $(stat -c '%a' "$tmp/netplan.yaml") == 640 ]]

echo "ipv6gen static and helper regression tests passed"
