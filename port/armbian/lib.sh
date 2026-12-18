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
# lib.sh — helpers shared by the Armbian / Orange Pi platform layer:
#   overrides.sh (sourced inside lmehspt.sh), www2/sh/ports.sh, bin/iwpriv.
# Source it; it defines functions only. BusyBox ash compatible.
#
# Interface identity. Physical NICs are keyed by MAC (so a USB dongle keeps
# its role when the kernel renames it); a VLAN sub-interface is keyed
# "<parent key>.<vid>". The saved layout lives in $PORT_CONF:
#
#   IF|<key>|<role>|<ipmode>|<addr/prefix>|<gateway>|<dns,dns>|<link>|<admin>
#   VLAN|<parent key>|<vid>
#
#   role    wan | lan | hotspot | unused
#           ("hotspot" is a label only: what is actually bridged into the
#            hotspot is HOTSPOT_INTERFACES, the single source of truth)
#   ipmode  none | dhcp | static
#   link    auto | 10h | 10f | 100h | 100f | 1000f
#   admin   up | down

LME_PORT_DIR="${LME_PORT_DIR:-/lmepisowifi/port}"
PORT_CONF="${PORT_CONF:-$LME_PORT_DIR/ifaces.conf}"
SYS_NET="${SYS_NET:-/sys/class/net}"

# --- identity -----------------------------------------------------------------

# Physical ethernet NIC (onboard or USB). PORT_EXTRA_PHYS lets tests treat
# dummy/veth devices as physical.
port_is_physical() {
    [ -d "$SYS_NET/$1" ] || return 1
    [ -d "$SYS_NET/$1/wireless" ] && return 1
    case " $PORT_EXTRA_PHYS " in *" $1 "*) return 0 ;; esac
    [ -e "$SYS_NET/$1/device" ]
}

port_is_vlan() { [ -r "/proc/net/vlan/$1" ]; }

port_mac() {
    tr 'A-Z' 'a-z' < "$SYS_NET/$1/address" 2>/dev/null | tr -d ':\n'
}

# "<parent> <vid>" for a VLAN device, nothing otherwise.
port_vlan_info() {
    port_is_vlan "$1" || return 1
    awk '/^Device:/ { d = $2 } /VID:/ { for (i = 1; i < NF; i++) if ($i == "VID:") v = $(i + 1) } END { if (d != "" && v != "") print d, v }' "/proc/net/vlan/$1"
}

port_name_by_mac() {
    for _d in "$SYS_NET"/*; do
        _n=${_d##*/}
        port_is_physical "$_n" || continue
        [ "$(port_mac "$_n")" = "$1" ] && { echo "$_n"; return 0; }
    done
    return 1
}

# Deterministic VLAN netdev name that fits IFNAMSIZ (15): "<parent>.<vid>",
# or "u<last 6 of mac>.<vid>" when the parent's name is too long (enx<mac>).
port_vlan_name() {   # $1 parent name, $2 parent key (mac), $3 vid
    _vn="$1.$3"
    if [ ${#_vn} -gt 15 ]; then
        _k=$2
        _vn="u${_k#"${_k%??????}"}.$3"
    fi
    echo "$_vn"
}

# Key for a live interface name.
port_key_for() {
    if _vi=$(port_vlan_info "$1"); then
        set -- $_vi
        _pk=$(port_key_for "$1") || return 1
        echo "$_pk.$2"
        return 0
    fi
    port_is_physical "$1" || return 1
    port_mac "$1"
}

# Live interface name for a key ("" when the device is not present now).
port_name_for() {
    case "$1" in
        *.*)
            _pk=${1%.*}; _vid=${1##*.}
            _pn=$(port_name_by_mac "$_pk") || return 1
            port_vlan_name "$_pn" "$_pk" "$_vid"
            ;;
        *) port_name_by_mac "$1" ;;
    esac
}

# --- saved layout -------------------------------------------------------------

# Field $2 (1 = record type) of the IF record for key $1.
port_conf_field() {
    [ -f "$PORT_CONF" ] || return 0
    awk -F'|' -v k="$1" -v f="$2" '$1 == "IF" && $2 == k { print $f; exit }' "$PORT_CONF"
}

port_conf_role() { _r=$(port_conf_field "$1" 3); echo "${_r:-unused}"; }

# Keys of every IF record with role $1.
port_keys_with_role() {
    [ -f "$PORT_CONF" ] || return 0
    awk -F'|' -v r="$1" '$1 == "IF" && $3 == r { print $2 }' "$PORT_CONF"
}

# Live interface names whose saved role is $1 (devices that are absent are skipped).
port_ifaces_with_role() {
    for _k in $(port_keys_with_role "$1"); do
        _n=$(port_name_for "$_k") || continue
        [ -d "$SYS_NET/$_n" ] && echo "$_n"
    done
}

# --- routing ------------------------------------------------------------------

# Netdev carrying the lowest-metric IPv4 default route, ignoring $1 (default:
# the hotspot bridge). Prints nothing when there is no default route.
port_default_route_if() {
    ip -4 route show default 2>/dev/null | awk -v ex="${1:-${HOTSPOT_BR:-br1}}" '
        {
            d = ""; m = 0
            for (i = 1; i < NF; i++) { if ($i == "dev") d = $(i + 1); if ($i == "metric") m = $(i + 1) }
            if (d == "" || d == "lo" || d == ex) next
            if (best == "" || m + 0 < bm + 0) { best = d; bm = m }
        }
        END { if (best != "") print best }'
}

# Default gateway of netdev $1 (or of the best default route when omitted).
port_default_gw() {
    ip -4 route show default 2>/dev/null | awk -v dev="$1" '
        {
            g = ""; d = ""; m = 0
            for (i = 1; i < NF; i++) { if ($i == "via") g = $(i + 1); if ($i == "dev") d = $(i + 1); if ($i == "metric") m = $(i + 1) }
            if (g == "" || (dev != "" && d != dev)) next
            if (best == "" || m + 0 < bm + 0) { best = g; bm = m }
        }
        END { if (best != "") print best }'
}

# The hotspot's upstream netdev: the saved WAN role, else whatever carries the
# default route, else the onboard NIC.
port_uplink_if() {
    for _n in $(port_ifaces_with_role wan); do
        echo "$_n"; return 0
    done
    _d=$(port_default_route_if) && [ -n "$_d" ] && { echo "$_d"; return 0; }
    for _n in end0 eth0; do
        [ -d "$SYS_NET/$_n" ] && { echo "$_n"; return 0; }
    done
    return 1
}

# --- wireless stations --------------------------------------------------------

# Deauthenticate station $2 (12 hex digits, any case/separators) on wlan $1.
port_kick_mac() {
    _kif="$1"
    _kmac=$(printf '%s' "$2" | tr 'A-Z' 'a-z' | tr -cd '0-9a-f')
    [ ${#_kmac} -eq 12 ] || return 1
    _kcol=$(printf '%s' "$_kmac" | sed 's/\(..\)/\1:/g; s/:$//')
    if command -v hostapd_cli >/dev/null 2>&1 && hostapd_cli -i "$_kif" ping >/dev/null 2>&1; then
        hostapd_cli -i "$_kif" deauthenticate "$_kcol" >/dev/null 2>&1 && return 0
    fi
    command -v iw >/dev/null 2>&1 && iw dev "$_kif" station del "$_kcol" >/dev/null 2>&1
}

# MACs (12 hex digits) of every station associated to wlan $1.
port_list_stations() {
    command -v iw >/dev/null 2>&1 || return 0
    iw dev "$1" station dump 2>/dev/null | awk '/^Station / { gsub(":", "", $2); print tolower($2) }'
}
