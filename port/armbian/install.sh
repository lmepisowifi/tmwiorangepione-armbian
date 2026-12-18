#!/bin/bash
# ---------------------------------------------------------------------------
# lmepisowifi — https://github.com/lmepisowifi/tmwipgn6401v
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
#
# Licensed under the GNU AGPLv3 (see LICENSE). Modifying or rewriting this
# file — including by running it through an LLM — does not remove these
# obligations: keep this notice, mark your changes, and offer Corresponding
# Source to network users (AGPLv3 §5, §13). See PROVENANCE.md before
# presenting this as your own original work.
# ---------------------------------------------------------------------------
#
# install.sh — installs (or updates) the hotspot on an Orange Pi / Armbian board.
# Run as root from a checkout of the repository:
#
#   sudo port/armbian/install.sh                                  # first install: builds BusyBox 1.37.0 + the project's changes
#   sudo port/armbian/install.sh --busybox ./busybox-lme          # or use one built earlier by build-busybox.sh
#
# Re-run it to update: it never touches /lmepisowifi/globals.env, hotspot_data/,
# port/ifaces.conf or port/mib.env.
#
# Options:
#   --busybox FILE         use this BusyBox binary (built by build-busybox.sh)
#   --sdk-overlay FILE     build the BusyBox from the vendor SDK's own tree instead of stock BusyBox + port/armbian/busybox/
#   --gpiocoin FILE        use this prebuilt gpiocoin binary (default: the bundle's prebuilt/gpiocoin on ARM, else it is
#                          compiled here: needs gcc, installed by apt)
#   --ota-repo OWNER/REPO  the GitHub repository this board polls for updates (default: the checkout's own `origin`
#                          when it is not the PGN6401V repository; a release bundle already names its repository)
#   --www2-port N          admin UI port (default 8080)
#   --admin-password PW    set the admin password (default: random, printed once)
#   --hotspot-ifaces "a b" first-install hotspot interfaces (default: wlan0)
#   --no-apt               do not install packages
#   --no-netplan           leave /etc/netplan alone
#   --keep-timesyncd       keep systemd-timesyncd (the hotspot runs its own BusyBox ntpd)
#   --no-start             enable the service but do not start it now
#   --dest DIR             stage the files under DIR and do nothing else (tests, image building)
set -e

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)

overlay=""; bbfile=""; gcfile=""; otarepo=""; www2port=""; adminpw=""; hsifaces="wlan0"
do_apt=1; do_netplan=1; keep_ts=0; do_start=1; dest=""
while [ $# -gt 0 ]; do
    case "$1" in
        --sdk-overlay) overlay="$2"; shift 2 ;;
        --busybox) bbfile="$2"; shift 2 ;;
        --gpiocoin) gcfile="$2"; shift 2 ;;
        --ota-repo) otarepo="$2"; shift 2 ;;
        --www2-port) www2port="$2"; shift 2 ;;
        --admin-password) adminpw="$2"; shift 2 ;;
        --hotspot-ifaces) hsifaces="$2"; shift 2 ;;
        --no-apt) do_apt=0; shift ;;
        --no-netplan) do_netplan=0; shift ;;
        --keep-timesyncd) keep_ts=1; shift ;;
        --no-start) do_start=0; shift ;;
        --dest) dest="${2%/}"; shift 2 ;;
        -h|--help) sed -n '/^# install.sh/,/^set -e/p' "$0" | sed 's/^# \{0,1\}//; /^set -e/d'; exit 0 ;;
        *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
done

if [ -z "$dest" ]; then
    [ "$(id -u)" = 0 ] || { echo "Run as root (sudo)." >&2; exit 1; }
    case "$(uname -m)" in arm*|aarch64) ;; *) echo "warning: this is $(uname -m), not an ARM board" >&2 ;; esac
else
    do_apt=0; do_netplan=0; do_start=0
fi
L="$dest/lmepisowifi"
note() { echo "==> $*"; }

# --- BusyBox: stock 1.37.0 + the project's own C changes (port/armbian/busybox/, httpd.c) --------------
if [ -z "$bbfile" ] && [ ! -x "$L/bin/busybox" ]; then
    bbfile=$(mktemp /tmp/lme-bb.XXXXXX)
    if [ -n "$overlay" ]; then
        note "Building BusyBox from the SDK overlay (a few minutes)"
        "$here/build-busybox.sh" -s "$overlay" -o "$bbfile"
    else
        note "Building BusyBox 1.37.0 with the project's changes (downloads the source; a few minutes)"
        "$here/build-busybox.sh" -o "$bbfile"
    fi
elif [ -z "$bbfile" ] && [ -n "$overlay" ]; then
    bbfile=$(mktemp /tmp/lme-bb.XXXXXX)
    note "Rebuilding BusyBox from the SDK overlay"
    "$here/build-busybox.sh" -s "$overlay" -o "$bbfile"
fi

# --- packages -----------------------------------------------------------------------------------------
if [ "$do_apt" = 1 ] && command -v apt-get >/dev/null 2>&1; then
    need=""
    for pair in iptables:iptables ethtool:ethtool ip:iproute2 iw:iw tc:iproute2 wget:wget update-ca-certificates:ca-certificates; do
        command -v "${pair%%:*}" >/dev/null 2>&1 || need="$need ${pair##*:}"
    done
    if [ -n "$need" ]; then
        note "Installing packages:$need"
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $need
    fi
    # The hotspot's rules use the classic iptables tables; the legacy backend matches what the scripts were written against.
    if [ -x /usr/sbin/iptables-legacy ] && command -v update-alternatives >/dev/null 2>&1; then
        update-alternatives --set iptables /usr/sbin/iptables-legacy >/dev/null 2>&1 || true
        update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy >/dev/null 2>&1 || true
    fi
fi

# --- files --------------------------------------------------------------------------------------------
note "Copying the hotspot to /lmepisowifi"
mkdir -p "$L" "$L/bin" "$L/port"

# Files the admin may have replaced (portal images, sounds, uploads) exist in the repository too, so copying the tree
# over an existing install would put the stock ones back. Keep the admin's, the way ota.sh's PRESERVE list does.
keep="www2/data/dashboard_layout.json www2/data/nodemcu_iface.json www2/data/nodemcu_ifaces.txt www2/data/br0_static.env www2/uploads hotspot/audio"
keepdir=$(mktemp -d /tmp/lme-keep.XXXXXX)
for rel in $keep; do
    [ -e "$L/$rel" ] && { mkdir -p "$keepdir/$(dirname "$rel")"; cp -a "$L/$rel" "$keepdir/$(dirname "$rel")/"; }
done
for f in "$L"/hotspot/img/promo[1-5].* "$L"/hotspot/img/portal_logo.* "$L/hotspot/img/favicon.ico"; do
    [ -e "$f" ] && { mkdir -p "$keepdir/hotspot/img"; cp -a "$f" "$keepdir/hotspot/img/"; }
done

excl=""
while read -r x; do
    case "$x" in ''|'#'*) continue ;; esac
    excl="$excl --exclude=./$x"
done < "$here/payload.excludes"
# shellcheck disable=SC2086
tar -C "$repo" -cf - $excl --exclude=./VERSION . | tar -C "$L" -xf -

# Put the admin's files back; a custom audio file replaces the stock file of the same slot whatever its extension.
if [ -d "$keepdir/hotspot/audio" ]; then
    for f in "$keepdir"/hotspot/audio/*; do
        [ -e "$f" ] || continue
        b=${f##*/}; rm -f "$L/hotspot/audio/${b%.*}".* 2>/dev/null
    done
fi
[ -z "$(ls -A "$keepdir" 2>/dev/null)" ] || cp -a "$keepdir"/. "$L"/
rm -rf "$keepdir"

# The version this board reports (System > Software Update compares it with the repository's manifest.txt).
if [ -f "$repo/VERSION" ]; then
    cp "$repo/VERSION" "$L/VERSION"
elif [ ! -f "$L/VERSION" ]; then
    echo "0.0.0" > "$L/VERSION"
fi

# The platform layer. platform.env is what switches every hook on; replace it only if the port is being updated, but keep an edited WWW2_PORT.
for f in lib.sh overrides.sh hotspot_cgi_hooks.sh prepare.sh stop.sh hotplug.sh udhcpc.script ota-port.sh; do
    install -m 755 "$here/$f" "$L/port/$f"
done
oldport=""
[ -f "$L/platform.env" ] && oldport=$(sed -n 's/^WWW2_PORT="\([0-9]*\)".*/\1/p' "$L/platform.env" | head -n 1)
install -m 644 "$here/platform.env" "$L/platform.env"
[ -n "$www2port" ] || www2port="$oldport"
if [ -n "$www2port" ]; then
    case "$www2port" in ''|*[!0-9]*) echo "bad --www2-port" >&2; exit 1 ;; esac
    sed -i "s/^WWW2_PORT=.*/WWW2_PORT=\"$www2port\"/" "$L/platform.env"
fi
for f in mib flash iwpriv; do install -m 755 "$here/bin/$f" "$L/bin/$f"; done

# Update channel. A release bundle already names the repository it was built in; from a checkout of the port's own
# repository the name is read from `origin`. The PGN6401V repository is never a valid channel for this board.
if [ -z "$otarepo" ] && [ -d "$repo/.git" ] && command -v git >/dev/null 2>&1; then
    otarepo=$(git -C "$repo" remote get-url origin 2>/dev/null | sed -n 's#^\(https://github.com/\|git@github.com:\)\([A-Za-z0-9._-]*/[A-Za-z0-9._-]*\)$#\2#p' | sed 's#\.git$##')
    [ "$otarepo" != "lmepisowifi/tmwipgn6401v" ] || otarepo=""
fi
if [ -n "$otarepo" ]; then
    note "Software updates will come from github.com/$otarepo"
    sh "$here/ota-channel.sh" "$otarepo" "$L/defaults.ota.env"
fi
chmod 700 "$L/port"

if [ -n "$bbfile" ]; then
    install -m 755 "$bbfile" "$L/bin/busybox"
fi
[ -x "$L/bin/busybox" ] || { echo "no BusyBox at $L/bin/busybox" >&2; exit 1; }

# --- direct-GPIO coin slot daemon -----------------------------------------------------------------------
# Small C program (port/armbian/gpiocoin). Installed always; it only runs once it is enabled on the GPIO Coin Slot page.
if [ -z "$gcfile" ] && [ -x "$here/prebuilt/gpiocoin" ] && case "$(uname -m)" in armv7*|armv6*|armhf) true ;; *) false ;; esac; then
    gcfile="$here/prebuilt/gpiocoin"
fi
if [ -z "$gcfile" ]; then
    if [ -z "$dest" ] && ! command -v cc >/dev/null 2>&1 && [ "$do_apt" = 1 ] && command -v apt-get >/dev/null 2>&1; then
        note "Installing a C compiler for the GPIO coin daemon"
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq gcc libc6-dev make || true
    fi
    if command -v cc >/dev/null 2>&1; then
        gcfile=$(mktemp /tmp/lme-gc.XXXXXX)
        if ! cc -O2 -Wall -o "$gcfile" "$here/gpiocoin/gpiocoin.c"; then
            echo "warning: could not build the GPIO coin daemon; the GPIO Coin Slot page will not work" >&2; rm -f "$gcfile"; gcfile=""
        fi
    else
        echo "warning: no C compiler and no --gpiocoin FILE; the GPIO Coin Slot page will not work" >&2
    fi
fi
[ -n "$gcfile" ] && install -m 755 "$gcfile" "$L/port/gpiocoin"

# --- applet links ---------------------------------------------------------------------------------------
# Forced: the applets the scripts need to be BusyBox's own (ash, and the ones Debian does not ship in this form;
# dumpleases/udhcpd carry the project's lease-control changes). Gap fill: any other applet the board does not
# have at all. Never linked, whatever the board lacks: networking tools that must stay iproute2's / the init system's.
FORCE=" sh ash ifconfig brctl udhcpd udhcpc dumpleases nslookup ntpd httpd "
NEVER=" tc ip iptables ip6tables ethtool bridge ss init halt poweroff reboot shutdown mount umount swapon swapoff su login getty passwd sulogin modprobe insmod rmmod lsmod depmod mdev nologin fsck mkswap pivot_root switch_root "
if [ -z "$dest" ]; then
    SYSPATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    ver_ok=$("$L/bin/busybox" --list 2>/dev/null | wc -l)
    [ "$ver_ok" -gt 20 ] || { echo "the BusyBox at $L/bin/busybox does not run on this board" >&2; exit 1; }
    list=$("$L/bin/busybox" --list)
else
    list=$(cat "$bbfile.links" 2>/dev/null | sed 's|.*/||' || true)
    [ -n "$list" ] || list="sh ash ifconfig brctl udhcpd udhcpc dumpleases nslookup ntpd httpd"
    SYSPATH="/nonexistent"
fi
for a in $list; do
    case "$NEVER" in *" $a "*) continue ;; esac
    link=0
    case "$FORCE" in *" $a "*) link=1 ;; esac
    if [ "$link" = 0 ] && [ -z "$dest" ]; then
        PATH="$SYSPATH" command -v "$a" >/dev/null 2>&1 || link=1
    elif [ "$link" = 0 ]; then
        link=1
    fi
    [ "$link" = 1 ] && ln -sf busybox "$L/bin/$a"
done

# --- first-install state ------------------------------------------------------------------------------------
if [ ! -f "$L/globals.env" ]; then
    # Only the interface list differs from the PGN6401V's built-in default (eth0.2.0 is a Realtek switch port).
    # The built-in primary NodeMCU (10.0.0.2) is a placeholder; start with it off so customers are not offered a slot that is not there.
    # Enable it (Hotspot > NodeMCUs) if you have a NodeMCU, or enable the GPIO coin slot (Hotspot > GPIO Coin Slot).
    printf 'HOTSPOT_INTERFACES="%s"\nNODEMCU_1_ENABLED="0"\n' "$hsifaces" > "$L/globals.env"
fi
if [ -z "$dest" ]; then
    export PATH="$L/bin:$PATH" MIB_FILE="$L/port/mib.env"
    if ! grep -q '^SUSER_PASSWORD=.' "$L/port/mib.env" 2>/dev/null || [ -n "$adminpw" ]; then
        [ -n "$adminpw" ] || adminpw=$(dd if=/dev/urandom bs=12 count=1 2>/dev/null | od -An -v -tx1 | tr -d ' \n')
        "$L/bin/mib" set SUSER_NAME admin
        "$L/bin/mib" set SUSER_PASSWORD "$adminpw"
        shown_pw="$adminpw"
    fi
else
    export MIB_FILE="$L/port/mib.env"
fi

# The scripts' own shebangs (/bin/sh is dash here); prepare.sh repeats this on every boot.
if [ -z "$dest" ]; then "$L/port/prepare.sh"; fi

# --- the system side ------------------------------------------------------------------------------------------
if [ -n "$dest" ]; then
    note "Staged under $dest (no system changes made)"
    exit 0
fi

install -m 644 "$here/lmepisowifi.service" /etc/systemd/system/lmepisowifi.service
install -m 644 "$here/lme-net@.service" /etc/systemd/system/lme-net@.service
install -m 644 "$here/lme-gpiocoin.service" /etc/systemd/system/lme-gpiocoin.service
install -m 644 "$here/90-lme-net.rules" /etc/udev/rules.d/90-lme-net.rules
udevadm control --reload 2>/dev/null || true
systemctl daemon-reload

# netplan on stock Armbian DHCPs EVERY e* interface, which would grab USB dongles and VLANs before the
# hotspot can claim them. Hand DHCP to the onboard NIC only; the hotspot manages the rest (Hotspot > LAN > Network Interfaces).
nplan=/etc/netplan/10-dhcp-all-interfaces.yaml
if [ "$do_netplan" = 1 ] && [ -f "$nplan" ] && grep -q 'e\*' "$nplan" && [ ! -f "$nplan.lme-orig" ]; then
    onb=""
    for d in /sys/class/net/*; do
        n=${d##*/}
        [ "$(basename "$(readlink "$d/device/subsystem" 2>/dev/null)")" = platform ] && [ ! -d "$d/wireless" ] && { onb="$n"; break; }
    done
    onb="${onb:-end0}"
    note "netplan: DHCP on $onb only (original kept as $nplan.lme-orig)"
    cp -a "$nplan" "$nplan.lme-orig"
    cat > "$nplan" <<NP
# Written by the lmepisowifi installer: DHCP on the onboard NIC only.
# Other Ethernet ports, USB dongles and VLANs are managed from the admin UI.
network:
  version: 2
  renderer: networkd
  ethernets:
    $onb:
      dhcp4: true
      dhcp6: true
NP
    chmod 600 "$nplan"
    netplan generate 2>/dev/null && netplan apply 2>/dev/null || true
fi

# The hotspot runs its own BusyBox ntpd (session clocks depend on it).
if [ "$keep_ts" = 0 ] && systemctl is-enabled systemd-timesyncd >/dev/null 2>&1; then
    note "Disabling systemd-timesyncd"
    systemctl disable --now systemd-timesyncd >/dev/null 2>&1 || true
fi

# A dnsmasq on the board would answer on the hotspot bridge too.
if [ -d /etc/dnsmasq.d ]; then
    printf '# lmepisowifi: the hotspot bridge has its own DHCP/DNS\nexcept-interface=br1\n' > /etc/dnsmasq.d/90-lme-hotspot.conf
fi

port=$(sed -n 's/^WWW2_PORT="\([0-9]*\)".*/\1/p' "$L/platform.env")
if command -v ss >/dev/null 2>&1 && ss -ltn 2>/dev/null | awk '{print $4}' | grep -q ":$port\$"; then
    echo "warning: something already listens on port $port; re-run with --www2-port <other port>." >&2
fi

systemctl enable lmepisowifi.service >/dev/null 2>&1
if [ "$do_start" = 1 ]; then
    note "Starting the hotspot"
    systemctl restart lmepisowifi.service
    # An update replaces the gpiocoin binary; if the coin slot is already in use, run the new one.
    if systemctl is-enabled -q lme-gpiocoin.service 2>/dev/null; then systemctl restart lme-gpiocoin.service; fi
fi

ip4=$(ip -4 -o addr show scope global 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4; exit }')
echo
echo "Installed. Admin UI:  http://${ip4:-<board address>}:$port/"
if [ -n "$shown_pw" ]; then
    echo "Login:                admin / $shown_pw   (shown once; change it under System > Accounts)"
else
    echo "Login:                unchanged (the existing admin password is kept)"
fi
echo "Hotspot interfaces:   $(sed -n 's/^HOTSPOT_INTERFACES="\(.*\)".*/\1/p' "$L/globals.env" | tail -n 1)  (change under Hotspot > Interfaces)"
