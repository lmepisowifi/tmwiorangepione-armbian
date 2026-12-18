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
# overrides.sh — the Armbian / Orange Pi flavour of lmehspt.sh.
#
# lmehspt.sh sources this file once, after it has defined all its functions and
# before its main sequence (and also in --lib mode, so hotspot.cgi sees the same
# functions). It redefines only what depends on the Realtek RTL9607C SDK; the
# hotspot logic itself (sessions, QoS, DHCP, data meter, portal) is untouched.
#
#   Realtek                              this file
#   -----------------------------------  ---------------------------------------
#   br0 = LAN bridge / upstream          the uplink is the saved WAN role, else
#                                        whatever carries the default route
#   vendor WAN profile owns the default  the default-route netdev is "shared
#   route (nas0_N / pppN)                upstream": the shaper attaches there and
#                                        shapes only hotspot-marked packets,
#                                        the route is never rewritten
#   `startup` SDK process, boa, hwnat    nothing to wait for
#   iwpriv del_sta / /proc/wlan*/sta_info  hostapd_cli / iw
#   ebtables / physdev client isolation  bridge port isolation (kernel >= 5.2)
#   LAN isolation by br0's subnet        + per-LAN-interface egress DROP
#   (vendor ACL chains guard the box)    + an INPUT chain for the hotspot bridge

[ -n "$LME_PORT_DIR" ] || LME_PORT_DIR="/lmepisowifi/port"
[ -f "$LME_PORT_DIR/lib.sh" ] || return 0 2>/dev/null
. "$LME_PORT_DIR/lib.sh"

# ── uplink ──────────────────────────────────────────────────────────────────
# Used as the fallback when no default route exists yet and as the "not
# repurposed" marker resolve_wan_int() compares against.
WAN_INT_DEFAULT=$(port_uplink_if)
[ -n "$WAN_INT_DEFAULT" ] || WAN_INT_DEFAULT="end0"
WAN_INT="$WAN_INT_DEFAULT"

# The device that carries the default route is the upstream. Reporting it here
# is what makes set_qos_wan_int() attach the upload shaper to it (as a shared
# interface) and what stops the watchdog from ever rewriting the route.
wanprofile_default_iface() {
    local _d
    _d=$(port_default_route_if)
    # No default route right now (cable pulled, DHCP renewing): keep reporting the
    # configured uplink. The shaper then stays where it is, and the watchdog does
    # not "repair" a route it has no gateway for.
    [ -n "$_d" ] || _d=$(port_uplink_if)
    echo "$_d"
}

# Stock Armbian roots are the kernel defaults (fq_codel / mq / pfifo_fast /
# noqueue). None of them is a shaper somebody configured, so the HTB tree may
# replace them, exactly as the Realtek build replaces its stock prio qdisc.
_qos_root_free() {
    local _q
    _q=$(tc qdisc show dev "$1" 2>/dev/null | $BB head -n 1)
    case "$_q" in
        *"qdisc htb 1: root"*|*" 0: root"*) return 0 ;;
        "qdisc mq "*" root "*|"qdisc fq_codel "*" root "*|"qdisc pfifo_fast "*" root "*|"qdisc noqueue "*" root"*|"qdisc pfifo "*" root "*) return 0 ;;
    esac
    return 1
}

# Gateway of the upstream. lmehspt.sh derives the "LAN subnet" it blocks hotspot
# clients from by replacing this address's last octet.
resolve_br0_gateway() {
    local _g
    _g=$(port_default_gw "$(port_uplink_if)")
    [ -n "$_g" ] || _g=$(port_default_gw)
    echo "${_g:-$BR0_GATEWAY}"
}

# ── nothing to wait for / claim ─────────────────────────────────────────────
sdk_startup_running() { return 1; }
wait_for_sdk_startup() { SDK_STARTUP_WAITED=0; return 0; }
wan_claimed_lan_iface() { return 0; }
refresh_wan_claim() { WAN_CLAIM_IF=""; return 0; }

# The distribution's resolver (systemd-resolved) owns /etc/resolv.conf, which is
# a symlink into /run. Rewriting it is not this script's job here.
check_and_fix_dns() { return 0; }

# Boot-time wait: VLAN sub-interfaces and USB NICs are created by
# www2/sh/ports.sh (run by the service before this script), but a USB dongle can
# still be a few seconds late. Bounded, never fatal: the watchdog re-binds an
# interface that shows up later (setup_network).
wait_for_wlan_ready() {
    local _w=0 _max="${PORT_IFACE_WAIT:-30}" _if _miss=""
    while :; do
        _miss=""
        for _if in $(hotspot_ifaces); do
            [ -d "/sys/class/net/$_if" ] || _miss="$_miss $_if"
        done
        [ -z "$_miss" ] && return 0
        [ "$_w" -ge "$_max" ] && break
        sleep 1
        _w=$((_w + 1))
    done
    logger -t lmehspt "hotspot interface(s) not present after ${_max}s:$_miss - continuing; they are bound when they appear" 2>/dev/null
    return 0
}

# ── stations ────────────────────────────────────────────────────────────────
# Keep every bridge port isolated from its siblings (HOTSPOT_ISOLATE). Called
# for a port right after it is enslaved, so a re-bound port is covered too.
_port_isolate_one() {
    case "${HOTSPOT_ISOLATE:-1}" in 1|yes|true) ;; *) return 0 ;; esac
    [ -d "/sys/class/net/$HOTSPOT_BR/brif/$1" ] || return 0
    bridge link set dev "$1" isolated on 2>/dev/null || return 0
    $BB grep -qx "$1" "$HOTSPOT_ISOLATE_FW_MARK" 2>/dev/null || printf '%s\n' "$1" >> "$HOTSPOT_ISOLATE_FW_MARK"
}

kick_iface_stas() {
    local _if="$1" _m
    _port_isolate_one "$_if"
    case "$_if" in wlan*) ;; *) return 0 ;; esac
    for _m in $(port_list_stations "$_if"); do
        logger -t lmehspt "kick STA $_m on $_if after br1 bind (was on another bridge)" 2>/dev/null
        port_kick_mac "$_if" "$_m"
    done
    return 0
}

kick_sta_mac() {
    local _target _if
    _target=$(printf '%s' "$1" | $BB tr 'A-Z' 'a-z' | $BB sed 's/[^0-9a-f]//g')
    [ ${#_target} -eq 12 ] || return 1
    for _if in $HOTSPOT_INTERFACES; do
        case "$_if" in wlan*) ;; *) continue ;; esac
        port_kick_mac "$_if" "$_target"
    done
    return 0
}

# ── client isolation (client <-> client inside the hotspot bridge) ─────────────
teardown_hotspot_isolate() {
    local _p
    if [ -f "$HOTSPOT_ISOLATE_FW_MARK" ]; then
        while IFS= read -r _p; do
            [ -n "$_p" ] && bridge link set dev "$_p" isolated off 2>/dev/null
        done < "$HOTSPOT_ISOLATE_FW_MARK"
    fi
    : > "$HOTSPOT_ISOLATE_FW_MARK" 2>/dev/null
    return 0
}

apply_hotspot_isolate() {
    local _pp
    teardown_hotspot_isolate
    case "${HOTSPOT_ISOLATE:-1}" in 1|yes|true) ;; *) return 0 ;; esac
    for _pp in /sys/class/net/"$HOTSPOT_BR"/brif/*; do
        [ -e "$_pp" ] || continue
        _port_isolate_one "${_pp##*/}"
    done
    return 0
}

# ── firewall additions ──────────────────────────────────────────────────────
PORT_LAN_MARK="/tmp/hotspot_port_lan.mark"
PORT_IN_CHAIN="LME_HS_IN"

platform_firewall_cleanup() {
    local _l
    if [ -f "$PORT_LAN_MARK" ]; then
        while IFS= read -r _l; do
            [ -n "$_l" ] && iptables -t filter -D FORWARD -i "$HOTSPOT_BR" -o "$_l" -j DROP 2>/dev/null
        done < "$PORT_LAN_MARK"
        : > "$PORT_LAN_MARK"
    fi
    while iptables -t filter -D INPUT -i "$HOTSPOT_BR" -j "$PORT_IN_CHAIN" 2>/dev/null; do :; done
    iptables -t filter -F "$PORT_IN_CHAIN" 2>/dev/null
    iptables -t filter -X "$PORT_IN_CHAIN" 2>/dev/null
    if command -v ip6tables >/dev/null 2>&1; then
        while ip6tables -t filter -D INPUT -i "$HOTSPOT_BR" -j "$PORT_IN_CHAIN" 2>/dev/null; do :; done
        ip6tables -t filter -F "$PORT_IN_CHAIN" 2>/dev/null
        ip6tables -t filter -X "$PORT_IN_CHAIN" 2>/dev/null
    fi
    return 0
}

# Called at the end of setup_firewall (boot, and every time the watchdog
# rebuilds the firewall), so it must be idempotent.
platform_firewall_extra() {
    local _l
    platform_firewall_cleanup

    # Hotspot clients may not reach the networks behind LAN-role interfaces.
    # The RFC1918 blanket in setup_firewall already covers private ranges; this
    # also covers a LAN that uses public or CGNAT space, and it follows the
    # interface instead of a guessed subnet.
    case "${LAN_ISOLATE:-1}" in
        1|yes|true)
            for _l in $(port_ifaces_with_role lan); do
                iptables -t filter -I FORWARD 1 -i "$HOTSPOT_BR" -o "$_l" -j DROP 2>/dev/null \
                    && printf '%s\n' "$_l" >> "$PORT_LAN_MARK"
            done
            ;;
    esac

    # What hotspot clients may reach ON the router itself. Armbian has no
    # firewall of its own, so without this a customer could try SSH and every
    # other listening service on the portal address. Appended (not inserted):
    # the rate limit and the www2 ACCEPT that setup_firewall put at the top of
    # INPUT keep applying first.
    iptables -t filter -N "$PORT_IN_CHAIN" 2>/dev/null
    iptables -t filter -F "$PORT_IN_CHAIN"
    iptables -t filter -A "$PORT_IN_CHAIN" -m state --state ESTABLISHED,RELATED -j ACCEPT
    iptables -t filter -A "$PORT_IN_CHAIN" -p udp --dport 67:68 -j ACCEPT
    iptables -t filter -A "$PORT_IN_CHAIN" -p icmp --icmp-type echo-request -j ACCEPT
    iptables -t filter -A "$PORT_IN_CHAIN" -p tcp --dport "$PORTAL_PORT" -j ACCEPT
    iptables -t filter -A "$PORT_IN_CHAIN" -p tcp --dport "$WWW2_PORT" -j ACCEPT
    case " $DHCP_DNS " in
        *" $PORTAL_IP "*)
            iptables -t filter -A "$PORT_IN_CHAIN" -p udp --dport 53 -j ACCEPT
            iptables -t filter -A "$PORT_IN_CHAIN" -p tcp --dport 53 -j ACCEPT
            ;;
    esac
    iptables -t filter -A "$PORT_IN_CHAIN" -j DROP
    iptables -t filter -A INPUT -i "$HOTSPOT_BR" -j "$PORT_IN_CHAIN"

    # Same for IPv6 link-local: neighbour discovery must keep working, nothing else.
    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -t filter -N "$PORT_IN_CHAIN" 2>/dev/null
        ip6tables -t filter -F "$PORT_IN_CHAIN"
        ip6tables -t filter -A "$PORT_IN_CHAIN" -m state --state ESTABLISHED,RELATED -j ACCEPT
        ip6tables -t filter -A "$PORT_IN_CHAIN" -p ipv6-icmp -j ACCEPT
        ip6tables -t filter -A "$PORT_IN_CHAIN" -j DROP
        ip6tables -t filter -A INPUT -i "$HOTSPOT_BR" -j "$PORT_IN_CHAIN"
    fi
    return 0
}
