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
# prepare.sh — runs as ExecStartPre of lmepisowifi.service, before anything else.
# POSIX sh only: on the first boot after an install it still runs under dash.

[ -f /lmepisowifi/platform.env ] && . /lmepisowifi/platform.env

# Kernel pieces the hotspot uses (all are modules or built in on Armbian; missing ones are fine).
for m in 8021q bridge sch_htb sch_fq_codel sch_cake sch_sfq sch_ingress cls_fw cls_u32 act_mirred ifb \
         xt_HL xt_hl xt_TCPMSS xt_mark xt_MARK xt_CLASSIFY xt_connmark xt_CONNMARK xt_comment xt_mac \
         xt_limit xt_conntrack xt_state xt_physdev iptable_filter iptable_nat iptable_mangle nf_nat tun; do
    modprobe -q "$m" 2>/dev/null
done
sysctl -q -w net.ipv4.ip_forward=1 2>/dev/null

mkdir -p /lmepisowifi/hotspot_data /lmepisowifi/port /tmp/sessions /run/lmepisowifi
chmod 700 /lmepisowifi/port

# The scripts need BusyBox ash (read -n, $RANDOM, ...), not dash. Point every shebang at it.
# Re-done on every boot so files copied in by hand (or by a later install) are covered.
if [ -x /lmepisowifi/bin/sh ]; then
    find /lmepisowifi -path /lmepisowifi/hotspot_data -prune -o -type f \
        \( -name '*.sh' -o -name '*.cgi' -o -path '/lmepisowifi/bin/*' \) -print 2>/dev/null |
    while read -r f; do
        case "$f" in /lmepisowifi/bin/busybox*) continue ;; esac
        first=$(head -n 1 "$f" 2>/dev/null)
        [ "$first" = '#!/bin/sh' ] && sed -i '1s|.*|#!/lmepisowifi/bin/sh|' "$f"
    done
fi
exit 0
