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

# verify() must read the address from the fourth field of ip -o output.
sed -n '/^verify() {/,/^}/p' "$SCRIPT" > "$tmp/verify.sh"
cat >> "$tmp/verify.sh" <<'SH'
ip() { printf '%s\n' '2: eth0 inet6 2001:db8::1/64 scope global'; }
sleep() { :; }
IFACE=eth0
verify '2001:db8::1/64'
SH
bash "$tmp/verify.sh" >/dev/null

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

# A symlink target must not be replaced or followed during atomic writes.
cp "$tmp/netplan.yaml" "$tmp/symlink-target.yaml"
ln -s "$tmp/symlink-target.yaml" "$tmp/netplan-link.yaml"
if python3 "$tmp/helper.py" write --file "$tmp/netplan-link.yaml" --key eth0 --mode append --addrs 2001:db8::7/64; then
  echo "ERROR: write unexpectedly accepted a Netplan symlink" >&2
  exit 1
fi
[[ -L "$tmp/netplan-link.yaml" ]]
cmp -s "$tmp/netplan.yaml" "$tmp/symlink-target.yaml"

# Interface discovery must fail closed on malformed Netplan instead of skipping it.
printf 'network: [broken\n' > "$tmp/malformed.yaml"
if python3 "$tmp/helper.py" find --iface eth0 --file "$tmp/malformed.yaml"; then
  echo "ERROR: interface discovery ignored malformed Netplan" >&2
  exit 1
fi

# Duplicate YAML mapping keys must be rejected instead of silently keeping the last value.
cat > "$tmp/duplicate-keys.yaml" <<'YAML'
network:
  version: 2
  ethernets:
    eth0:
      addresses:
        - 2001:db8::10/64
      addresses:
        - 2001:db8::20/64
YAML
if python3 "$tmp/helper.py" find --iface eth0 --file "$tmp/duplicate-keys.yaml"; then
  echo "ERROR: duplicate YAML mapping keys were accepted" >&2
  exit 1
fi

# Discovery scans every fragment and rejects ambiguous duplicate interface definitions.
python3 - "$tmp/helper.py" "$tmp/netplan.yaml" "$tmp/malformed.yaml" <<'PY'
import argparse, ast, glob, sys, yaml
tree = ast.parse(open(sys.argv[1]).read())
node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "cmd_find")
class FakeGlob:
    @staticmethod
    def glob(_pattern): return sys.argv[2:4]
ns = {"glob": FakeGlob, "load": lambda p: yaml.safe_load(open(p)), "sys": sys}
exec(compile(ast.Module(body=[node], type_ignores=[]), "<cmd_find>", "exec"), ns)
try:
    ns["cmd_find"](argparse.Namespace(file="", iface="eth0", mac=""))
except ValueError:
    pass
else:
    raise AssertionError("discovery did not fail closed on a malformed later fragment")
PY
cat > "$tmp/duplicate-interface.yaml" <<'YAML'
network:
  version: 2
  ethernets:
    eth0:
      dhcp4: true
YAML
python3 - "$tmp/helper.py" "$tmp/netplan.yaml" "$tmp/duplicate-interface.yaml" <<'PY'
import argparse, ast, sys, yaml
tree = ast.parse(open(sys.argv[1]).read())
node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "cmd_find")
class FakeGlob:
    @staticmethod
    def glob(_pattern): return sys.argv[2:4]
ns = {"glob": FakeGlob, "load": lambda p: yaml.safe_load(open(p)), "sys": sys}
exec(compile(ast.Module(body=[node], type_ignores=[]), "<cmd_find>", "exec"), ns)
try:
    ns["cmd_find"](argparse.Namespace(file="", iface="eth0", mac=""))
except ValueError:
    pass
else:
    raise AssertionError("discovery accepted duplicate interface definitions")
PY

# The reserved subnet-router anycast address is excluded exactly once.
python3 - "$tmp/helper.py" <<'PY'
import ast, ipaddress, sys
tree = ast.parse(open(sys.argv[1]).read())
node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "available_count")
ns = {"ipaddress": ipaddress}
exec(compile(ast.Module(body=[node], type_ignores=[]), "<available_count>", "exec"), ns)
net = ipaddress.IPv6Network("2001:db8::/126")
assert ns["available_count"](net, set()) == 3
assert ns["available_count"](net, {net.network_address}) == 3
assert ns["available_count"](net, {net.network_address + 1}) == 2
net127 = ipaddress.IPv6Network("2001:db8::/127")
assert ns["available_count"](net127, set()) == 2
assert ns["available_count"](net127, {net127.network_address}) == 1
assert ns["available_count"](net127, {net127.network_address + 1}) == 1
PY

# A /127 point-to-point subnet has two usable addresses (RFC 6164).
python3 - "$tmp/helper.py" <<'PY'
import ast, ipaddress, sys
tree = ast.parse(open(sys.argv[1]).read())
node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "cmd_gen")
src = open(sys.argv[1]).read()
gen_node = next(n for n in ast.parse(src).body if isinstance(n, ast.FunctionDef) and n.name == "cmd_gen")
assert "if host == 0 and net.prefixlen != 127" in ast.get_source_segment(src, gen_node)
PY

# Failed live-address discovery must propagate instead of returning an empty set.
python3 - "$tmp/helper.py" <<'PY'
import ast, subprocess, sys
tree = ast.parse(open(sys.argv[1]).read())
node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "live_used")
class BrokenSubprocess:
    @staticmethod
    def run(*args, **kwargs):
        raise subprocess.CalledProcessError(1, args[0])
ns = {"subprocess": BrokenSubprocess, "ipaddress": __import__("ipaddress")}
exec(compile(ast.Module(body=[node], type_ignores=[]), "<live_used>", "exec"), ns)
try:
    ns["live_used"]("eth0")
except subprocess.CalledProcessError:
    pass
else:
    raise AssertionError("live address discovery failure was silently ignored")
PY

# Atomic writes must reject directories and other non-regular targets.
mkdir "$tmp/netplan-dir"
python3 - "$tmp/helper.py" "$tmp/netplan-dir" <<'PY'
import ast, os, sys, tempfile
tree = ast.parse(open(sys.argv[1]).read())
node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "atomic_write")
ns = {"os": os, "tempfile": tempfile}
exec(compile(ast.Module(body=[node], type_ignores=[]), "<atomic_write>", "exec"), ns)
try:
    ns["atomic_write"](sys.argv[2], "not a file")
except ValueError:
    pass
else:
    raise AssertionError("atomic_write accepted a directory target")
PY


# Netplan structure must be validated strictly; scalar/list/null nodes and
# non-list addresses must not be treated as empty configuration.
for bad_yaml in \
  '[]' \
  'false' \
  'network: []' \
  'network: null' \
  'network: {ethernets: []}' \
  'network: {ethernets: {eth0: {addresses: "2001:db8::1/64"}}}' \
  'network: {ethernets: {eth0: {addresses: [42]}}}' \
  'network: {ethernets: {eth0: {match: invalid}}}' \
  'network: {ethernets: {eth0: {match: {macaddress: [aa:bb]}}}}' \
  'network: {ethernets: {eth0: {set-name: 42}}}'; do
  printf '%s\n' "$bad_yaml" > "$tmp/bad-structure.yaml"
  if python3 "$tmp/helper.py" find --iface eth0 --file "$tmp/bad-structure.yaml"; then
    echo "ERROR: malformed Netplan structure was accepted: $bad_yaml" >&2
    exit 1
  fi
done


# Live address inventory parsing must fail closed on malformed ip output.
python3 - "$tmp/helper.py" <<'PY'
import ast, ipaddress, sys
tree = ast.parse(open(sys.argv[1]).read())
node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "parse_live_addresses")
ns = {"ipaddress": ipaddress}
exec(compile(ast.Module(body=[node], type_ignores=[]), "<parse_live_addresses>", "exec"), ns)
parse = ns["parse_live_addresses"]
assert parse("2: eth0 inet6 2001:db8::1/64 scope global") == {ipaddress.IPv6Address("2001:db8::1")}
assert parse("") == set()
for malformed in ("2: eth0 inet6", "2: eth0 inet6 not-an-address/64 scope global"):
    try:
        parse(malformed)
    except ValueError:
        pass
    else:
        raise AssertionError(f"malformed ip output was ignored: {malformed!r}")
PY

cat > "$tmp/bridge-conflict.yaml" <<'YAML'
network:
  version: 2
  bridges:
    eth0:
      interfaces: [eth1]
YAML

# Overwrite conflict detection must inspect every Netplan device section,
# not only ethernets, because the same physical NIC may be bound elsewhere.
python3 - "$tmp/helper.py" "$tmp/netplan.yaml" "$tmp/bridge-conflict.yaml" <<'PY'
import argparse, ast, os, sys, yaml
tree = ast.parse(open(sys.argv[1]).read())
node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "cmd_check_overwrite")
def load(path): return yaml.safe_load(open(path))
class FakeGlob:
    @staticmethod
    def glob(pattern):
        if pattern.startswith("/etc/netplan/"):
            return []
        if pattern.endswith("/*.yaml") or pattern.endswith("/*.yml"):
            return [sys.argv[2], sys.argv[3]] if pattern.endswith("/*.yaml") else []
        return []
ns = {"os": os, "glob": FakeGlob, "load": load, "ValueError": ValueError}
exec(compile(ast.Module(body=[node], type_ignores=[]), "<cmd_check_overwrite>", "exec"), ns)
try:
    ns["cmd_check_overwrite"](argparse.Namespace(file=sys.argv[2], key="eth0", iface="eth0", mac=""))
except ValueError:
    pass
else:
    raise AssertionError("overwrite ignored a duplicate bridge device definition")
PY

# Missing or malformed target Ethernet entries must produce a controlled failure.
for bad_key in missing; do
  if python3 "$tmp/helper.py" write --file "$tmp/netplan.yaml" --key "$bad_key" --mode append --addrs 2001:db8::8/64 2>/dev/null; then
    echo "ERROR: write accepted a missing Ethernet entry" >&2
    exit 1
  fi
done
python3 - "$tmp/helper.py" <<'PY'
import argparse, ast, sys
tree = ast.parse(open(sys.argv[1]).read())
node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "ethernet_entry")
ns = {}
exec(compile(ast.Module(body=[node], type_ignores=[]), "<ethernet_entry>", "exec"), ns)
for doc in ({"network": {}}, {"network": {"ethernets": {"eth0": []}}}):
    try:
        ns["ethernet_entry"](doc, "eth0", "test.yaml")
    except ValueError:
        pass
    else:
        raise AssertionError("invalid target Ethernet entry was accepted")
assert ns["ethernet_entry"]({"network": {"ethernets": {"eth0": {}}}}, "eth0", "test.yaml") == {}
PY


# Identical YAML keys do not imply identical interfaces across fragments.
cat > "$tmp/target-profile.yaml" <<'YAML'
network:
  version: 2
  ethernets:
    profile0:
      match:
        macaddress: aa:bb:cc:dd:ee:ff
      set-name: eth0
YAML
cat > "$tmp/unrelated-profile.yaml" <<'YAML'
network:
  version: 2
  ethernets:
    profile0:
      set-name: eth9
YAML
python3 - "$tmp/helper.py" "$tmp/target-profile.yaml" "$tmp/unrelated-profile.yaml" <<'PY'
import argparse, ast, os, sys, yaml
tree = ast.parse(open(sys.argv[1]).read())
node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "cmd_check_overwrite")
class FakeGlob:
    @staticmethod
    def glob(pattern):
        if pattern.startswith("/etc/netplan/"): return []
        if pattern.endswith("/*.yaml"): return sys.argv[2:4]
        return []
ns = {"os": os, "glob": FakeGlob, "load": lambda p: yaml.safe_load(open(p)), "ValueError": ValueError}
exec(compile(ast.Module(body=[node], type_ignores=[]), "<cmd_check_overwrite>", "exec"), ns)
ns["cmd_check_overwrite"](argparse.Namespace(file=sys.argv[2], key="profile0", iface="eth0", mac="aa:bb:cc:dd:ee:ff"))
PY

echo "ipv6gen static and helper regression tests passed"
