#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
#
# ports.sh (Ethernet ports / USB-Ethernet / VLAN backend) against real `ip` inside a throwaway network namespace,
# with a stub ethtool and the "runtime" backend (no NetworkManager / networkd needed).
# Run as root. Nothing outside the namespace is touched. VLAN checks are skipped if the kernel has no 8021q.
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../../.." && pwd)
BB="${TEST_BUSYBOX:-/usr/bin/busybox}"
if [ "$1" != "--inner" ]; then
    T=$(mktemp -d /tmp/ports-test.XXXXXX)
    mkdir -p "$T/port" "$T/stub" "$T/www2sh"
    cp "$here"/../lib.sh "$here"/../udhcpc.script "$T/port/"
    cp "$repo/www2/sh/ports.sh" "$T/www2sh/"
    cat > "$T/stub/ethtool" <<'STUB'
#!/bin/sh
case "$1" in
  -s) echo "$*" >> "$ETHTOOL_LOG"; exit 0 ;;
  -*) exit 1 ;;
esac
cat <<OUT
Settings for $1:
	Supported link modes:   10baseT/Half 10baseT/Full
	                        100baseT/Half 100baseT/Full
	Supports auto-negotiation: Yes
	Speed: 100Mb/s
	Duplex: Full
	Auto-negotiation: on
	Link detected: yes
OUT
STUB
    chmod +x "$T/stub/ethtool"
    unshare -n -m "$0" --inner "$T"; rc=$?
    rm -rf "$T"; exit $rc
fi
T="$2"
fails=0
chk() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1   [$2]"; fails=$((fails+1)); fi; }
mount -t sysfs none /sys || { echo "need root + namespaces"; exit 2; }
export PATH="$T/stub:$PATH" ETHTOOL_LOG="$T/eth.log" LME_PORT_DIR="$T/port" PORT_BACKEND=runtime PORT_LOCK="$T/lock" \
       PORT_REVERT="$T/revert" PORT_EXTRA_PHYS="e0 e1 e2" PORT_RUN_DIR="$T" PORT_REVERT_TIMEOUT=3 LME_ROOT="$T"
P() { "$BB" sh "$T/www2sh/ports.sh" "$@"; }
j() { python3 -c 'import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1],{"d":d}))' "$1"; }

ip link set lo up
for n in 0 1 2; do ip link add e$n type veth peer name p$n; ip link set p$n up; done
ip addr add 10.9.0.2/24 dev e0; ip link set e0 up; ip route add default via 10.9.0.254 dev e0 onlink
# the admin session arrives over e0 (10.9.0.77 is "somewhere on e0's LAN")
export REMOTE_ADDR=10.9.0.77

r=$(P list)
chk "list sees the three NICs" '[ "$(echo "$r" | j "\" \".join(sorted(i[\"name\"] for i in d[\"ifaces\"] if i[\"name\"].startswith(\"e\")))")" = "e0 e1 e2" ]'
chk "list reports e0 (default route) as the uplink" '[ "$(echo "$r" | j "d[\"uplink\"]")" = e0 ]'
chk "list reports ethtool speed/duplex/modes" '[ "$(echo "$r" | j "[i for i in d[\"ifaces\"] if i[\"name\"]==\"e0\"][0][\"speed\"]")" = 100 ]'

# --- roles -----------------------------------------------------------------------------------------------------
r=$(P role e1 lan static 192.168.77.1/24); chk "role lan/static is accepted" 'echo "$r" | grep -q "\"ok\":true"'
chk "the static address is on the interface" 'ip -4 addr show e1 | grep -q "192.168.77.1/24"'
r=$(P role e1 lan static 192.168.77.1/99); chk "bad prefix is refused" 'echo "$r" | grep -q "bad_address"'
r=$(P role e1 lan static "192.168.77.1/24;reboot"); chk "address injection is refused" 'echo "$r" | grep -q "\"ok\":false"'
r=$(P role e2 wan dhcp); chk "role wan is accepted for e2" 'echo "$r" | grep -q "\"ok\":true"'
r=$(P role e1 wan dhcp); chk "a second WAN is refused" 'echo "$r" | grep -q "wan_taken"'
r=$(P role e1 hotspot); chk "role hotspot parks the interface (address removed)" 'echo "$r" | grep -q "\"ok\":true" && ! ip -4 addr show e1 | grep -q "inet "'
r=$(P role e0 unused); chk "the interface carrying the admin session can not be parked" 'echo "$r" | grep -q "lockout"'
r=$(P role e2 unused); chk "the WAN uplink can not be parked" 'echo "$r" | grep -q "is_uplink"'
r=$(P admin e0 down); chk "the interface carrying the admin session can not be taken down" 'echo "$r" | grep -q "lockout"'
r=$(P admin e2 down); chk "the WAN uplink can not be taken down" 'echo "$r" | grep -q "is_uplink"'
r=$(P admin e1 down); chk "admin down on an idle port works" 'echo "$r" | grep -q "\"ok\":true" && ip link show e1 | grep -q "state DOWN\|NO-CARRIER"'
r=$(P admin e1 up); chk "admin up works" 'echo "$r" | grep -q "\"ok\":true"'
r=$(P role nope0 lan); chk "unknown interface is refused" 'echo "$r" | grep -q "\"ok\":false"'
r=$(P role e1 bogus); chk "unknown role is refused" 'echo "$r" | grep -q "bad_role"'

# --- link (ethtool) ----------------------------------------------------------------------------------------------
: > "$ETHTOOL_LOG"
r=$(P link e1 10h); chk "link 10h advertises only 10 half (autoneg stays on) and applies immediately" 'echo "$r" | grep -q "\"pending\":false" && grep -q "^-s e1 autoneg on advertise 0x001" "$ETHTOOL_LOG"'
r=$(P link e1 auto); chk "link auto re-advertises everything the NIC supports" 'echo "$r" | grep -q "\"ok\":true" && grep -q "^-s e1 autoneg on advertise 0xf" "$ETHTOOL_LOG"'
r=$(P link e1 "10h;id"); chk "bad link mode is refused" 'echo "$r" | grep -q "bad_link"'
: > "$ETHTOOL_LOG"
r=$(P link e0 10f); chk "a link change on the admin port is pending and armed" 'echo "$r" | grep -q "\"pending\":true" && [ -f "$PORT_REVERT" ]'
sleep 0.2
r=$(P status); chk "status shows the pending change" 'echo "$r" | grep -q "pending\":true\|\"pending\": true"'
r=$(P revert-now); chk "revert-now puts the old mode back" 'echo "$r" | grep -q "\"ok\":true" && tail -1 "$ETHTOOL_LOG" | grep -q "^-s e0 autoneg on advertise 0xf" && [ ! -f "$PORT_REVERT" ]'
r=$(P link e0 100f); r=$(P confirm); chk "confirm cancels the revert" 'echo "$r" | grep -q "\"ok\":true" && [ ! -f "$PORT_REVERT" ]'

# --- boot-time apply restores what was saved ---------------------------------------------------------------------
ip addr flush dev e1
r=$(P apply); chk "apply re-applies the saved addresses" 'echo "$r" | grep -q "\"ok\":true"'
chk "ifaces.conf persisted the layout" 'grep -q "^IF|" "$T/port/ifaces.conf"'

# --- VLANs -------------------------------------------------------------------------------------------------------
if ip link add link e1 name vtest type vlan id 99 2>/dev/null; then
    ip link del vtest
    r=$(P vlan-add e1 20); chk "vlan-add creates a tagged interface" 'echo "$r" | grep -q "\"ok\":true" && ip link show | grep -q "@e1"'
    r=$(P vlan-add e1 20); chk "a duplicate VLAN is refused" 'echo "$r" | grep -q "exists"'
    r=$(P vlan-add e1 5000); chk "an out-of-range VID is refused" 'echo "$r" | grep -q "bad_vid"'
    vn=$(echo "$(P list)" | j "[i[\"name\"] for i in d[\"ifaces\"] if i[\"vid\"]==20][0]")
    r=$(P role "$vn" lan static 10.20.0.1/24); chk "a VLAN can be given an address" 'echo "$r" | grep -q "\"ok\":true" && ip -4 addr show "$vn" | grep -q "10.20.0.1/24"'
    r=$(P vlan-del "$vn"); chk "vlan-del removes it" 'echo "$r" | grep -q "\"ok\":true" && ! ip link show "$vn" 2>/dev/null | grep -q "$vn"'
else
    echo "skip VLAN checks: this kernel has no 8021q"
fi

pkill -f "sleep $PORT_REVERT_TIMEOUT" 2>/dev/null
echo; echo "$fails failure(s)"; exit $((fails>0))
