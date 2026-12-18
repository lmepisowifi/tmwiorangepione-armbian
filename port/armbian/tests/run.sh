#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
#
# Runs every test of the Armbian port that needs no board. Run as root (network / mount namespaces).
#   TEST_BUSYBOX=/path/to/busybox  port/armbian/tests/run.sh
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../../.." && pwd)
BB="${TEST_BUSYBOX:-/usr/bin/busybox}"; export TEST_BUSYBOX="$BB"
bad=0
step() { echo; echo "== $1"; shift; "$@" || { echo "!! FAILED: $*"; bad=$((bad+1)); }; }

syn() {   # sh -n on every shell script of the port and of everything it touches
    local f rc=0
    for f in "$repo"/lmehspt.sh "$repo"/startup.sh "$repo"/ota.sh "$repo"/hotspot/cgi-bin/coin_result.sh \
             "$repo"/www2/cgi-bin/hotspot.cgi "$repo"/www2/cgi-bin/lme.cgi "$repo"/www2/sh/ports.sh "$repo"/www2/sh/gpiocoin.sh \
             "$here"/../lib.sh "$here"/../overrides.sh "$here"/../hotspot_cgi_hooks.sh "$here"/../prepare.sh "$here"/../stop.sh \
             "$here"/../hotplug.sh "$here"/../udhcpc.script "$here"/../bin/*; do
        "$BB" sh -n "$f" 2>/dev/null || { echo "busybox sh -n: $f"; rc=1; }
    done
    for f in "$here"/../install.sh "$here"/../build-busybox.sh "$here"/*.sh; do bash -n "$f" || { echo "bash -n: $f"; rc=1; }; done
    for f in "$repo"/www2/js/gpiocoin.js "$repo"/www2/js/lan-ports.js "$repo"/www2/js/nav.js; do
        command -v node >/dev/null && { node --check "$f" || rc=1; }
    done
    return $rc
}

step "build gpiocoin" make -C "$here/../gpiocoin" -s
step "syntax" syn
step "gpiocoin daemon (pulse rules, sessions, results)" python3 -I "$here/gpiocoin_test.py"
step "gpiocoin admin backend" env TEST_SH="$BB sh" bash "$here/gpiocoin_sh_test.sh"
step "interfaces backend (namespaces)" "$here/ports_test.sh"
step "portal CGIs against the daemon" "$here/coin_e2e.sh"
echo; [ "$bad" = 0 ] && echo "ALL TESTS PASSED" || echo "$bad test group(s) FAILED"
exit $((bad>0))
