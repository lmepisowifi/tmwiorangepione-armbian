#!/bin/sh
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
# ports.sh — Ethernet ports, USB-Ethernet dongles and VLANs on the Armbian /
# Orange Pi port. Backend of the "Interfaces" card on www2/lan.html
# (lme.cgi?action=ports_*); also run at boot (`ports.sh apply`) and from the
# udev hook (`ports.sh apply <netdev>`). Nothing here exists on the PGN6401V.
#
#   ports.sh list
#   ports.sh link <if> <auto|10h|10f|100h|100f|1000f>   ethtool; reverts in 90 s unless confirmed
#   ports.sh admin <if> <up|down>
#   ports.sh role <if> <wan|lan|hotspot|unused> [<none|dhcp|static> <addr/prefix> <gw> <dns,dns>]
#   ports.sh ip <if> <none|dhcp|static|keep> [<addr/prefix> <gw> <dns,dns>]
#   ports.sh vlan-add <parent-if> <vid>
#   ports.sh vlan-del <vlan-if>
#   ports.sh apply [<if>]                                boot / hotplug
#   ports.sh confirm | status
#   ports.sh cgi                                         (lme.cgi: action=ports_* in QUERY_STRING)
#
# Every command prints one JSON object: {"ok":true,...} or {"ok":false,"error":"code"[,"detail":"..."]}.
#
# Addressing is done by whichever network manager the board runs, so this
# never fights it: NetworkManager (nmcli) when it is running, else
# systemd-networkd (stock Armbian), else plain `ip` + BusyBox udhcpc.
# Interfaces the hotspot or the admin parked (role hotspot / unused, or
# address mode "none") are told to the manager as "unmanaged".
#
# The saved layout is $LME_PORT_DIR/ifaces.conf (format: port/armbian/lib.sh).

[ -n "$LME_PORT_DIR" ] || [ ! -f /lmepisowifi/platform.env ] || . /lmepisowifi/platform.env
LME_PORT_DIR="${LME_PORT_DIR:-/lmepisowifi/port}"
LME_ROOT="${LME_ROOT:-/lmepisowifi}"
. "$LME_PORT_DIR/lib.sh"

PORT_LOCK="${PORT_LOCK:-/tmp/lme_ports.lock}"
PORT_REVERT="${PORT_REVERT:-/tmp/lme_ports_revert}"
PORT_REVERT_TIMEOUT="${PORT_REVERT_TIMEOUT:-90}"
PORT_UDHCPC_SCRIPT="${PORT_UDHCPC_SCRIPT:-$LME_PORT_DIR/udhcpc.script}"
PORT_RUN_DIR="${PORT_RUN_DIR:-/run}"
NETWORKD_DIR="${NETWORKD_DIR:-/etc/systemd/network}"
NM_CONF_FILE="${NM_CONF_FILE:-/etc/NetworkManager/conf.d/90-lme-ports.conf}"
WAN_METRIC=100
SELF=$(readlink -f "$0" 2>/dev/null || echo "$0")

# ── output ──────────────────────────────────────────────────────────────────
HAVE_LOCK=0
cleanup() { [ "$HAVE_LOCK" = 1 ] && rmdir "$PORT_LOCK" 2>/dev/null; }
trap cleanup EXIT
jerr() {
    if [ -n "$2" ]; then printf '{"ok":false,"error":"%s","detail":"%s"}\n' "$1" "$2"
    else printf '{"ok":false,"error":"%s"}\n' "$1"; fi
    exit 1
}
jok() { printf '{"ok":true%s}\n' "$1"; }

lock() {
    local i=0
    while ! mkdir "$PORT_LOCK" 2>/dev/null; do
        i=$((i + 1))
        [ "$i" -gt 100 ] && jerr busy
        sleep 0.1 2>/dev/null || sleep 1
    done
    HAVE_LOCK=1
}

# ── validation ──────────────────────────────────────────────────────────────
v_name() { case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac; [ ${#1} -le 15 ]; }
v_vid()  { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ ${#1} -le 4 ] && [ "$1" -ge 1 ] && [ "$1" -le 4094 ]; }
v_ip4()  { printf '%s' "$1" | awk -F. 'NF == 4 { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || length($i) > 3 || $i + 0 > 255) exit 1; exit 0 } { exit 1 }'; }
v_cidr() {
    local a="${1%/*}" p="${1#*/}"
    [ "$a/$p" = "$1" ] || return 1
    v_ip4 "$a" || return 1
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    [ "$p" -ge 1 ] && [ "$p" -le 32 ]
}
v_dns() {
    local d
    [ -n "$1" ] || return 0
    case "$1" in *[!0-9.,]*) return 1 ;; esac
    for d in $(printf '%s' "$1" | tr ',' ' '); do v_ip4 "$d" || return 1; done
    [ "$(printf '%s' "$1" | tr ',' ' ' | wc -w)" -le 3 ]
}
v_link() { case "$1" in auto|10h|10f|100h|100f|1000f) return 0 ;; esac; return 1; }

# Resolves $1 to a managed interface: IFN IFKEY IS_VLAN IFPAR IFVID.
require_iface() {
    local vi
    IFN="$1"
    v_name "$IFN" || jerr bad_iface
    [ -d "$SYS_NET/$IFN" ] || jerr no_such_iface
    IFKEY=$(port_key_for "$IFN") || jerr not_a_port
    IS_VLAN=0; IFPAR=""; IFVID=""
    if vi=$(port_vlan_info "$IFN"); then
        set -- $vi
        IFPAR="$1"; IFVID="$2"; IS_VLAN=1
    fi
}

# ── saved layout ────────────────────────────────────────────────────────────
# Loads the record for key $1 / netdev $2 into R_*. R_have=0 when there is none
# (then the defaults below are what the interface effectively is today).
rec_load() {
    local line
    line=$(awk -F'|' -v k="$1" '$1 == "IF" && $2 == k { print; exit }' "$PORT_CONF" 2>/dev/null)
    R_have=0
    if [ -n "$line" ]; then
        R_have=1
        IFS='|' read -r _t _k R_role R_ipmode R_addr R_gw R_dns R_link R_admin <<EOF
$line
EOF
        [ -n "$R_role" ]   || R_role=unused
        [ -n "$R_ipmode" ] || R_ipmode=none
        [ -n "$R_link" ]   || R_link=auto
        [ -n "$R_admin" ]  || R_admin=up
    else
        R_addr=""; R_gw=""; R_dns=""; R_link=auto; R_admin=up
        if [ "$2" = "$(port_uplink_if)" ]; then R_role=wan; R_ipmode=keep
        else R_role=unused; R_ipmode=none; fi
    fi
}

rec_save() {
    local tmp
    mkdir -p "$LME_PORT_DIR"
    tmp="$PORT_CONF.tmp.$$"
    {
        [ -f "$PORT_CONF" ] && awk -F'|' -v k="$1" '!($1 == "IF" && $2 == k)' "$PORT_CONF"
        printf 'IF|%s|%s|%s|%s|%s|%s|%s|%s\n' "$1" "$R_role" "$R_ipmode" "$R_addr" "$R_gw" "$R_dns" "$R_link" "$R_admin"
    } > "$tmp" && mv "$tmp" "$PORT_CONF" || { rm -f "$tmp"; jerr save_failed; }
    R_have=1
}

rec_delete() {
    local tmp="$PORT_CONF.tmp.$$"
    [ -f "$PORT_CONF" ] || return 0
    awk -F'|' -v k="$1" '!($1 == "IF" && $2 == k)' "$PORT_CONF" > "$tmp" && mv "$tmp" "$PORT_CONF"
}

vlan_rec_add() {
    awk -F'|' -v p="$1" -v v="$2" '$1 == "VLAN" && $2 == p && $3 == v { f = 1 } END { exit !f }' "$PORT_CONF" 2>/dev/null && return 0
    mkdir -p "$LME_PORT_DIR"
    printf 'VLAN|%s|%s\n' "$1" "$2" >> "$PORT_CONF"
}

vlan_rec_del() {
    local tmp="$PORT_CONF.tmp.$$"
    [ -f "$PORT_CONF" ] || return 0
    awk -F'|' -v p="$1" -v v="$2" '!($1 == "VLAN" && $2 == p && $3 == v)' "$PORT_CONF" > "$tmp" && mv "$tmp" "$PORT_CONF"
}

hotspot_iface_list() {
    local v
    v=$(sed -n 's/^HOTSPOT_INTERFACES="\(.*\)".*/\1/p' "$LME_ROOT/globals.env" 2>/dev/null | tail -n 1)
    [ -n "$v" ] || v=$(sed -n 's/^HOTSPOT_INTERFACES="\(.*\)".*/\1/p' "$LME_ROOT/lmehspt.sh" 2>/dev/null | head -n 1)
    printf '%s' "$v"
}

in_hotspot() {
    case " $(hotspot_iface_list) " in *" $1 "*) return 0 ;; esac
    [ -e "$SYS_NET/${HOTSPOT_BR:-br1}/brif/$1" ]
}

# ── who is looking at this page ─────────────────────────────────────────────
admin_dev() {
    [ -n "$REMOTE_ADDR" ] || return 0
    ip route get "$REMOTE_ADDR" 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

# True when the browser's own connection runs through netdev $1 (or through a
# VLAN on it).
carries_admin() {
    local ad vi
    ad=$(admin_dev)
    [ -n "$ad" ] && [ "$ad" != lo ] || return 1
    [ "$ad" = "$1" ] && return 0
    if vi=$(port_vlan_info "$ad"); then
        set -- $vi "$1"
        [ "$1" = "$3" ] && return 0
    fi
    return 1
}

# ── link (ethtool) ──────────────────────────────────────────────────────────
mode_mask() {
    case "$1" in
        10h) echo 0x001 ;; 10f) echo 0x002 ;; 100h) echo 0x004 ;; 100f) echo 0x008 ;; 1000f) echo 0x020 ;;
    esac
}

supported_mask() {
    ethtool "$1" 2>/dev/null | awk '
        /Supported link modes:/ { on = 1; sub(/.*modes:/, "") }
        /Supported pause|Supports auto-negotiation|Supported FEC/ { on = 0 }
        on { for (i = 1; i <= NF; i++) { t = $i
            if (t == "10baseT/Half") m += 1; else if (t == "10baseT/Full") m += 2
            else if (t == "100baseT/Half") m += 4; else if (t == "100baseT/Full") m += 8
            else if (t == "1000baseT/Half") m += 16; else if (t == "1000baseT/Full") m += 32 } }
        END { if (m > 0) printf "0x%x\n", m }'
}

# auto = advertise everything the PHY supports; any other mode = auto-negotiate
# advertising only that one (reliable on USB dongles, where forcing is not).
do_link() {
    local n="$1" m="$2" mask
    command -v ethtool >/dev/null 2>&1 || return 1
    port_is_vlan "$n" && return 0
    if [ "$m" = auto ]; then
        mask=$(supported_mask "$n")
        if [ -n "$mask" ]; then ethtool -s "$n" autoneg on advertise "$mask" >/dev/null 2>&1
        else ethtool -s "$n" autoneg on >/dev/null 2>&1; fi
    else
        ethtool -s "$n" autoneg on advertise "$(mode_mask "$m")" >/dev/null 2>&1
    fi
}

# "speed duplex autoneg link modes..." from ethtool, as shell assignments.
read_ethtool() {
    E_speed=0; E_duplex=""; E_auto=false; E_link=false; E_modes=""
    command -v ethtool >/dev/null 2>&1 || return 0
    port_is_vlan "$1" && return 0
    eval "$(ethtool "$1" 2>/dev/null | awk '
        /Supported link modes:/ { on = 1; sub(/.*modes:/, "") }
        /Supported pause|Supports auto-negotiation|Supported FEC|Advertised link modes:/ { on = 0 }
        on { for (i = 1; i <= NF; i++) { t = $i
            if (t == "10baseT/Half") md = md " 10h"; else if (t == "10baseT/Full") md = md " 10f"
            else if (t == "100baseT/Half") md = md " 100h"; else if (t == "100baseT/Full") md = md " 100f"
            else if (t == "1000baseT/Full") md = md " 1000f" } }
        /^[ \t]*Speed:/ { s = $2; gsub(/[^0-9]/, "", s) }
        /^[ \t]*Duplex:/ { d = tolower($2) }
        /^[ \t]*Auto-negotiation:/ { a = ($2 == "on") ? "true" : "false" }
        /^[ \t]*Link detected:/ { l = ($3 == "yes") ? "true" : "false" }
        END { printf "E_speed=%d; E_duplex=\"%s\"; E_auto=%s; E_link=%s; E_modes=\"%s\"\n",
              s + 0, (d == "full" || d == "half") ? d : "", (a == "" ? "false" : a), (l == "" ? "false" : l), md }')"
}

# ── addressing backends ─────────────────────────────────────────────────────
be_detect() {
    [ -n "$PORT_BACKEND" ] && { echo "$PORT_BACKEND"; return; }
    if command -v nmcli >/dev/null 2>&1 && [ "$(nmcli -t -f RUNNING general 2>/dev/null)" = running ]; then
        echo nm; return
    fi
    if command -v networkctl >/dev/null 2>&1 && [ -d /run/systemd/netif ]; then
        echo networkd; return
    fi
    echo runtime
}

dns_to_runtime() {   # n dns,dns
    command -v resolvectl >/dev/null 2>&1 || return 0
    if [ -n "$2" ]; then resolvectl dns "$1" $(printf '%s' "$2" | tr ',' ' ') >/dev/null 2>&1
    else resolvectl revert "$1" >/dev/null 2>&1; fi
}

stop_udhcpc() {
    local pf="$PORT_RUN_DIR/lme-udhcpc-$1.pid" p
    [ -f "$pf" ] || return 0
    p=$(cat "$pf" 2>/dev/null)
    [ -n "$p" ] && kill "$p" 2>/dev/null
    rm -f "$pf"
}

parked() { [ "$R_role" = hotspot ] || [ "$R_role" = unused ] || [ "$R_ipmode" = none ]; }

be_runtime() {
    local n="$1"
    stop_udhcpc "$n"
    if parked; then
        ip -4 addr flush dev "$n" 2>/dev/null
        return 0
    fi
    case "$R_ipmode" in
        static)
            ip -4 addr flush dev "$n" 2>/dev/null
            ip addr add "$R_addr" dev "$n" 2>/dev/null
            if [ "$R_role" = wan ] && [ -n "$R_gw" ]; then
                ip route replace default via "$R_gw" dev "$n" metric "$WAN_METRIC" 2>/dev/null
            fi
            dns_to_runtime "$n" "$R_dns"
            ;;
        dhcp)
            ip -4 addr flush dev "$n" 2>/dev/null
            command -v udhcpc >/dev/null 2>&1 || return 1
            LME_ROLE="$R_role" LME_METRIC="$WAN_METRIC" udhcpc -b -t 5 -T 3 -A 5 -S -i "$n" \
                -p "$PORT_RUN_DIR/lme-udhcpc-$n.pid" -s "$PORT_UDHCPC_SCRIPT" >/dev/null 2>&1
            ;;
    esac
    return 0
}

nm_write_unmanaged() {
    local list="" k n
    for k in $(awk -F'|' '$1 == "IF" && ($3 == "hotspot" || $3 == "unused" || $4 == "none") { print $2 }' "$PORT_CONF" 2>/dev/null); do
        n=$(port_name_for "$k") || continue
        list="$list${list:+;}interface-name:$n"
    done
    mkdir -p "$(dirname "$NM_CONF_FILE")" 2>/dev/null
    {
        printf '[main]\nno-auto-default=*\n'
        [ -n "$list" ] && printf '[keyfile]\nunmanaged-devices=%s\n' "$list"
    } > "$NM_CONF_FILE.tmp" && mv "$NM_CONF_FILE.tmp" "$NM_CONF_FILE"
}

be_nm() {
    local n="$1" con="lme-$1" ng=""
    nmcli -t connection delete "$con" >/dev/null 2>&1
    nm_write_unmanaged
    if parked; then
        nmcli device set "$n" managed no >/dev/null 2>&1
        ip -4 addr flush dev "$n" 2>/dev/null
        nmcli general reload conf >/dev/null 2>&1
        return 0
    fi
    nmcli general reload conf >/dev/null 2>&1
    nmcli device set "$n" managed yes >/dev/null 2>&1
    [ "$R_role" = wan ] || ng="yes"
    if [ "$IS_VLAN" = 1 ]; then
        nmcli connection add type vlan con-name "$con" ifname "$n" dev "$IFPAR" id "$IFVID" >/dev/null 2>&1 || return 1
    else
        nmcli connection add type ethernet con-name "$con" ifname "$n" >/dev/null 2>&1 || return 1
    fi
    nmcli connection modify "$con" connection.autoconnect yes ipv6.method ignore \
        ipv4.route-metric "$WAN_METRIC" ${ng:+ipv4.never-default yes} >/dev/null 2>&1
    case "$R_ipmode" in
        dhcp)   nmcli connection modify "$con" ipv4.method auto ;;
        static) nmcli connection modify "$con" ipv4.method manual ipv4.addresses "$R_addr" \
                    ipv4.gateway "${R_gw:-}" ipv4.dns "$(printf '%s' "$R_dns" | tr ',' ' ')" ;;
    esac >/dev/null 2>&1
    nmcli connection up "$con" >/dev/null 2>&1
    return 0
}

networkd_forget() { rm -f "$NETWORKD_DIR/05-lme-$1.network"; }

be_networkd() {
    local n="$1" f="$NETWORKD_DIR/05-lme-$1.network"
    mkdir -p "$NETWORKD_DIR"
    {
        printf '[Match]\nName=%s\n\n' "$n"
        if parked; then
            printf '[Link]\nUnmanaged=yes\n'
        else
            printf '[Network]\nLinkLocalAddressing=no\nIPv6AcceptRA=no\n'
            case "$R_ipmode" in
                dhcp)
                    printf 'DHCP=ipv4\n\n[DHCPv4]\nUseDNS=yes\nRouteMetric=%s\n' "$WAN_METRIC"
                    [ "$R_role" = wan ] || printf 'UseRoutes=no\nUseGateway=no\n'
                    ;;
                static)
                    printf 'Address=%s\n' "$R_addr"
                    [ -n "$R_dns" ] && printf 'DNS=%s\n' "$(printf '%s' "$R_dns" | tr ',' ' ')"
                    [ "$R_role" = wan ] && [ -n "$R_gw" ] && printf '\n[Route]\nGateway=%s\nMetric=%s\n' "$R_gw" "$WAN_METRIC"
                    ;;
            esac
        fi
    } > "$f.tmp" && mv "$f.tmp" "$f"
    chmod 644 "$f"
    ip -4 addr flush dev "$n" 2>/dev/null
    stop_udhcpc "$n"
    command -v networkctl >/dev/null 2>&1 && { networkctl reload >/dev/null 2>&1; networkctl reconfigure "$n" >/dev/null 2>&1; }
    return 0
}

# Pushes the record loaded in R_* onto the network manager (and the kernel).
addr_sync() {
    local n="$1" be
    be=$(be_detect)
    if [ "$R_ipmode" = keep ] && [ "$R_role" != hotspot ] && [ "$R_role" != unused ]; then
        # "keep": the board's own configuration owns the address; just stop managing it.
        networkd_forget "$n"
        [ "$be" = networkd ] && command -v networkctl >/dev/null 2>&1 && networkctl reload >/dev/null 2>&1
        return 0
    fi
    case "$be" in
        nm)       be_nm "$n" ;;
        networkd) be_networkd "$n" ;;
        *)        be_runtime "$n" ;;
    esac
}

# Brings one interface to its saved state.
apply_iface() {
    local n="$1" k="$2" vi
    rec_load "$k" "$n"
    [ "$R_have" = 1 ] || return 0
    IS_VLAN=0; IFPAR=""; IFVID=""
    if vi=$(port_vlan_info "$n"); then
        IS_VLAN=1; IFPAR=${vi% *}; IFVID=${vi#* }
    fi
    if [ "$R_admin" = down ]; then ip link set dev "$n" down 2>/dev/null
    else ip link set dev "$n" up 2>/dev/null; fi
    [ "$IS_VLAN" = 1 ] || do_link "$n" "$R_link"
    addr_sync "$n"
}

# ── confirm / revert timer ──────────────────────────────────────────────────
revert_arm() {   # name previous-link
    printf '%s|%s|%s\n' "$1" "$2" "$(date +%s)" > "$PORT_REVERT"
    ( sleep "$PORT_REVERT_TIMEOUT"; ${LME_SH:-sh} "$SELF" revert-now ) </dev/null >/dev/null 2>&1 &
}

cmd_revert_now() {
    local n prev
    [ -f "$PORT_REVERT" ] || { jok ',"reverted":false'; return; }
    IFS='|' read -r n prev _ < "$PORT_REVERT"
    rm -f "$PORT_REVERT"
    lock
    if require_iface_soft "$n"; then
        rec_load "$IFKEY" "$n"
        R_link="$prev"; rec_save "$IFKEY"
        do_link "$n" "$prev"
    fi
    jok ',"reverted":true'
}

require_iface_soft() {
    v_name "$1" && [ -d "$SYS_NET/$1" ] || return 1
    IFKEY=$(port_key_for "$1") || return 1
}

cmd_confirm() { rm -f "$PORT_REVERT"; jok; }

cmd_status() {
    local n prev t now rem=0 pend=false
    if [ -f "$PORT_REVERT" ]; then
        IFS='|' read -r n prev t < "$PORT_REVERT"
        now=$(date +%s); rem=$((PORT_REVERT_TIMEOUT - (now - t)))
        [ "$rem" -lt 0 ] && rem=0
        pend=true
    fi
    jok ",\"pending\":$pend,\"remaining\":$rem"
}

# ── list ────────────────────────────────────────────────────────────────────
nic_type() {
    local sub
    port_is_vlan "$1" && { echo vlan; return; }
    sub=$(readlink "$SYS_NET/$1/device/subsystem" 2>/dev/null)
    case "${sub##*/}" in
        usb) echo usb ;;
        platform) echo onboard ;;
        pci) echo pci ;;
        *) echo ethernet ;;
    esac
}

cmd_list() {
    local d n k sep="" ad up hs rolejson ips ipsep a drv st carrier mac vi par vid isup isad inhs
    up=$(port_uplink_if)
    ad=$(admin_dev)
    hs=$(hotspot_iface_list)
    printf '{"ok":true,"backend":"%s","uplink":"%s","admin_if":"%s","hotspot_br":"%s","ifaces":[' \
        "$(be_detect)" "$up" "$ad" "${HOTSPOT_BR:-br1}"
    for d in "$SYS_NET"/*; do
        n=${d##*/}
        k=$(port_key_for "$n" 2>/dev/null) || continue
        rec_load "$k" "$n"
        par=""; vid=0
        if vi=$(port_vlan_info "$n"); then set -- $vi; par="$1"; vid="$2"; fi
        read_ethtool "$n"
        drv=""
        [ "$(nic_type "$n")" != vlan ] && drv=$(ethtool -i "$n" 2>/dev/null | awk '/^driver:/ { print $2 }' | tr -cd 'A-Za-z0-9_.-')
        st=$(cat "$d/operstate" 2>/dev/null)
        carrier=false; [ "$(cat "$d/carrier" 2>/dev/null)" = 1 ] && carrier=true
        mac=$(cat "$d/address" 2>/dev/null)
        ips=""; ipsep=""
        for a in $(ip -4 -o addr show dev "$n" 2>/dev/null | awk '{ print $4 }'); do
            ips="$ips$ipsep\"$a\""; ipsep=","
        done
        modes=""; msep=""
        for a in $E_modes; do modes="$modes$msep\"$a\""; msep=","; done
        isup=false; [ "$n" = "$up" ] && isup=true
        isad=false; [ "$n" = "$ad" ] && isad=true
        inhs=false; case " $hs " in *" $n "*) inhs=true ;; esac
        [ -e "$SYS_NET/${HOTSPOT_BR:-br1}/brif/$n" ] && inhs=true
        rolejson="$R_role"; [ "$R_have" = 1 ] || rolejson=system
        [ "$inhs" = true ] && [ "$R_have" = 0 ] && rolejson=hotspot
        printf '%s{"name":"%s","key":"%s","type":"%s","driver":"%s","mac":"%s","state":"%s","carrier":%s,' \
            "$sep" "$n" "$k" "$(nic_type "$n")" "$drv" "$mac" "$st" "$carrier"
        printf '"speed":%s,"duplex":"%s","autoneg":%s,"modes":[%s],' "${E_speed:-0}" "$E_duplex" "$E_auto" "$modes"
        printf '"role":"%s","managed":%s,"ipmode":"%s","addr":"%s","gw":"%s","dns":"%s","link":"%s","admin":"%s",' \
            "$rolejson" "$([ "$R_have" = 1 ] && echo true || echo false)" "$R_ipmode" "$R_addr" "$R_gw" "$R_dns" "$R_link" "$R_admin"
        printf '"ips":[%s],"parent":"%s","vid":%s,"is_uplink":%s,"is_admin":%s,"in_hotspot":%s}' \
            "$ips" "$par" "$vid" "$isup" "$isad" "$inhs"
        sep=","
    done
    printf ']}\n'
}

# ── mutating commands ───────────────────────────────────────────────────────
cmd_link() {
    local n="$1" m="$2" prev
    require_iface "$n"
    v_link "$m" || jerr bad_link
    [ "$IS_VLAN" = 0 ] || jerr vlan_has_no_link
    command -v ethtool >/dev/null 2>&1 || jerr no_ethtool
    lock
    rec_load "$IFKEY" "$n"
    prev="$R_link"
    do_link "$n" "$m" || jerr ethtool_failed
    R_link="$m"
    rec_save "$IFKEY"
    if carries_admin "$n" && [ "$prev" != "$m" ]; then
        revert_arm "$n" "$prev"
        jok ",\"pending\":true,\"timeout\":$PORT_REVERT_TIMEOUT"
    else
        jok ',"pending":false'
    fi
}

cmd_admin() {
    local n="$1" s="$2"
    require_iface "$n"
    case "$s" in up|down) ;; *) jerr bad_state ;; esac
    if [ "$s" = down ]; then
        carries_admin "$n" && jerr lockout
        [ "$n" = "$(port_uplink_if)" ] && [ "$FORCE" != 1 ] && jerr is_uplink
    fi
    lock
    rec_load "$IFKEY" "$n"
    R_admin="$s"
    rec_save "$IFKEY"
    ip link set dev "$n" "$s" 2>/dev/null || jerr ip_failed
    jok
}

# Shared validation of address fields (already in A_mode A_addr A_gw A_dns).
check_addr_args() {
    case "$A_mode" in
        none|dhcp|keep) A_addr=""; A_gw=""; A_dns="" ;;
        static)
            v_cidr "$A_addr" || jerr bad_address
            [ -z "$A_gw" ] || v_ip4 "$A_gw" || jerr bad_gateway
            v_dns "$A_dns" || jerr bad_dns
            ;;
        *) jerr bad_ipmode ;;
    esac
}

cmd_role() {
    local n="$1" r="$2" k other
    require_iface "$n"
    case "$r" in wan|lan|hotspot|unused) ;; *) jerr bad_role ;; esac
    A_mode="${3:-}"; A_addr="${4:-}"; A_gw="${5:-}"; A_dns="${6:-}"
    lock
    rec_load "$IFKEY" "$n"
    if [ "$r" = hotspot ] || [ "$r" = unused ]; then
        carries_admin "$n" && jerr lockout
        [ "$n" = "$(port_uplink_if)" ] && [ "$FORCE" != 1 ] && jerr is_uplink "$n"
        A_mode=none
    else
        in_hotspot "$n" && jerr in_hotspot
        if [ -z "$A_mode" ]; then
            # No address mode given: keep what the interface has, else ask DHCP.
            if [ "$R_ipmode" = none ]; then
                A_mode=dhcp
            else
                A_mode="$R_ipmode"; A_addr="$R_addr"; A_gw="$R_gw"; A_dns="$R_dns"
            fi
        fi
        if carries_admin "$n" && [ "$A_mode" != keep ] && [ "$FORCE" != 1 ]; then jerr lockout_confirm; fi
    fi
    if [ "$r" = wan ]; then
        for k in $(port_keys_with_role wan); do
            [ "$k" = "$IFKEY" ] && continue
            other=$(port_name_for "$k") || continue
            jerr wan_taken "$other"
        done
    fi
    check_addr_args
    R_role="$r"; R_ipmode="$A_mode"; R_addr="$A_addr"; R_gw="$A_gw"; R_dns="$A_dns"
    rec_save "$IFKEY"
    ip link set dev "$n" up 2>/dev/null
    addr_sync "$n"
    jok
}

cmd_ip() {
    local n="$1"
    require_iface "$n"
    A_mode="$2"; A_addr="${3:-}"; A_gw="${4:-}"; A_dns="${5:-}"
    lock
    rec_load "$IFKEY" "$n"
    case "$R_role" in hotspot|unused) jerr role_has_no_ip ;; esac
    check_addr_args
    if carries_admin "$n" && [ "$FORCE" != 1 ]; then jerr lockout_confirm; fi
    R_ipmode="$A_mode"; R_addr="$A_addr"; R_gw="$A_gw"; R_dns="$A_dns"
    rec_save "$IFKEY"
    addr_sync "$n"
    jok
}

cmd_vlan_add() {
    local p="$1" vid="$2" pk vname
    require_iface "$p"
    [ "$IS_VLAN" = 0 ] || jerr vlan_on_vlan
    v_vid "$vid" || jerr bad_vid
    pk="$IFKEY"
    vname=$(port_vlan_name "$p" "$pk" "$vid")
    [ -d "$SYS_NET/$vname" ] && jerr exists "$vname"
    lock
    modprobe 8021q 2>/dev/null
    ip link set dev "$p" up 2>/dev/null
    ip link add link "$p" name "$vname" type vlan id "$vid" 2>/dev/null || jerr vlan_failed
    ip link set dev "$vname" up 2>/dev/null
    vlan_rec_add "$pk" "$vid"
    # A new VLAN starts parked: no address, not in the hotspot, until it is given a role.
    R_have=0; rec_load "$pk.$vid" "$vname"
    R_role=unused; R_ipmode=none; R_addr=""; R_gw=""; R_dns=""
    rec_save "$pk.$vid"
    IS_VLAN=1; IFPAR="$p"; IFVID="$vid"
    addr_sync "$vname"
    jok ",\"name\":\"$vname\""
}

cmd_vlan_del() {
    local n="$1" pk
    require_iface "$n"
    [ "$IS_VLAN" = 1 ] || jerr not_a_vlan
    carries_admin "$n" && jerr lockout
    in_hotspot "$n" && jerr in_hotspot
    lock
    pk=${IFKEY%.*}
    rec_load "$IFKEY" "$n"
    case "$(be_detect)" in
        nm) nmcli connection delete "lme-$n" >/dev/null 2>&1 ;;
        networkd) networkd_forget "$n" ;;
    esac
    stop_udhcpc "$n"
    ip link del dev "$n" 2>/dev/null
    vlan_rec_del "$pk" "$IFVID"
    rec_delete "$IFKEY"
    [ "$(be_detect)" = nm ] && nm_write_unmanaged
    [ "$(be_detect)" = networkd ] && command -v networkctl >/dev/null 2>&1 && networkctl reload >/dev/null 2>&1
    jok
}

# Boot / hotplug: recreate VLANs, then bring every present interface to its saved state.
cmd_apply() {
    local only="$1" k n pk vid vname
    lock
    modprobe 8021q 2>/dev/null
    if [ -f "$PORT_CONF" ]; then
        awk -F'|' '$1 == "VLAN" { print $2, $3 }' "$PORT_CONF" | while read -r pk vid; do
            n=$(port_name_by_mac "$pk") || continue
            [ -z "$only" ] || [ "$only" = "$n" ] || continue
            vname=$(port_vlan_name "$n" "$pk" "$vid")
            [ -d "$SYS_NET/$vname" ] && continue
            ip link set dev "$n" up 2>/dev/null
            ip link add link "$n" name "$vname" type vlan id "$vid" 2>/dev/null
        done
        for k in $(awk -F'|' '$1 == "IF" { print $2 }' "$PORT_CONF"); do
            n=$(port_name_for "$k") || continue
            [ -d "$SYS_NET/$n" ] || continue
            case "$only" in ''|"$n") ;; *) case "$n" in "$only".*) ;; *) continue ;; esac ;; esac
            apply_iface "$n" "$k"
        done
    fi
    jok
}

# ── CGI entry (called from lme.cgi) ─────────────────────────────────────────
urldec() {
    printf '%b' "$(printf '%s' "$1" | sed 's/+/ /g; s/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')"
}

cmd_cgi() {
    local body="" all act f
    if [ "$REQUEST_METHOD" = POST ] && [ "${CONTENT_LENGTH:-0}" -gt 0 ] && [ "${CONTENT_LENGTH:-0}" -le 4096 ]; then
        body=$(busybox dd bs=1 count="$CONTENT_LENGTH" 2>/dev/null)
    fi
    all="$QUERY_STRING&$body"
    fld() { urldec "$(printf '%s' "$all" | tr '&' '\n' | sed -n "s/^$1=//p" | head -n 1)"; }
    act=$(printf '%s' "$QUERY_STRING" | tr '&' '\n' | sed -n 's/^action=//p' | head -n 1)
    FORCE=0; [ "$(fld force)" = 1 ] && FORCE=1
    case "$act" in
        ports_list)      cmd_list ;;
        ports_status)    cmd_status ;;
        ports_confirm)   cmd_confirm ;;
        ports_link)      cmd_link "$(fld iface)" "$(fld mode)" ;;
        ports_admin)     cmd_admin "$(fld iface)" "$(fld state)" ;;
        ports_role)      cmd_role "$(fld iface)" "$(fld role)" "$(fld ipmode)" "$(fld addr)" "$(fld gw)" "$(fld dns)" ;;
        ports_ip)        cmd_ip "$(fld iface)" "$(fld ipmode)" "$(fld addr)" "$(fld gw)" "$(fld dns)" ;;
        ports_vlan_add)  cmd_vlan_add "$(fld parent)" "$(fld vid)" ;;
        ports_vlan_del)  cmd_vlan_del "$(fld iface)" ;;
        *) jerr bad_action ;;
    esac
}

# ── main ────────────────────────────────────────────────────────────────────
FORCE="${FORCE:-0}"
cmd="$1"; shift
case "$cmd" in
    list)       cmd_list ;;
    link)       cmd_link "$@" ;;
    admin)      cmd_admin "$@" ;;
    role)       cmd_role "$@" ;;
    ip)         cmd_ip "$@" ;;
    vlan-add)   cmd_vlan_add "$@" ;;
    vlan-del)   cmd_vlan_del "$@" ;;
    apply)      cmd_apply "$@" ;;
    confirm)    cmd_confirm ;;
    status)     cmd_status ;;
    revert-now) cmd_revert_now ;;
    cgi)        cmd_cgi ;;
    *) echo "usage: ports.sh list|link|admin|role|ip|vlan-add|vlan-del|apply|confirm|status|cgi" >&2; exit 2 ;;
esac
