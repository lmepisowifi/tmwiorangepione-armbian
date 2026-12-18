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
# hotspot_cgi_hooks.sh — sourced by www2/cgi-bin/hotspot.cgi (and lme.cgi) on
# the Armbian / Orange Pi port, after /lmepisowifi/platform.env.
#
# hotspot.cgi decides what a "WLAN interface" is from the Realtek MIB
# (wlanDisabled / wlanMode, default "disabled" when the MIB is silent). On this
# board the wireless cards are ordinary mac80211 devices managed by hostapd, so
# an interface that exists is an interface that is on, and none of them is a
# client (station) uplink unless the admin turned it into one with iw/wpa.

[ -n "$LME_PORT_DIR" ] || LME_PORT_DIR="/lmepisowifi/port"
[ -f "$LME_PORT_DIR/lib.sh" ] || return 0 2>/dev/null
. "$LME_PORT_DIR/lib.sh"

# 0 = enabled, 1 = disabled (the Realtek helper prints this).
wlan_iface_disabled() {
    [ -d "/sys/class/net/$1" ] && echo 0 || echo 1
}

# 1 = station/client mode (the interface is an uplink, not a hotspot radio).
wlan_iface_is_client() {
    if command -v iw >/dev/null 2>&1; then
        case "$(iw dev "$1" info 2>/dev/null | awk '$1 == "type" { print $2 }')" in
            managed) [ -n "$(iw dev "$1" link 2>/dev/null | awk '/^Connected/ { print 1 }')" ] && { echo 1; return 0; } ;;
        esac
    fi
    echo 0
}

# Interfaces the "hotspot interfaces" picker must not offer (returns 0 = hide):
# everything that is neither a radio, a physical NIC nor a VLAN on one
# (docker0, veth*, tun*, wg*, ifb*, ...), every NIC the admin gave the wan / lan /
# unused role, and the default uplink while it has no saved role yet.
# (The upstream filter already hides lo, br*, ... before this runs.)
platform_iface_skip() {
    local _n="$1" _k _r
    case "$_n" in wlan*) return 1 ;; esac      # radios: wlan_iface_disabled / _is_client decide
    _k=$(port_key_for "$_n" 2>/dev/null) || return 0
    _r=$(port_conf_field "$_k" 3)
    case "$_r" in
        wan|lan|unused) return 0 ;;
        hotspot) return 1 ;;
    esac
    [ "$_n" = "$(port_uplink_if)" ] && return 0
    return 1
}
