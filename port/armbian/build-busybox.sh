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
# build-busybox.sh — builds the BusyBox the hotspot needs, from the SDK's own
# tree and config: the PGN6401V SDK overlay carries busybox-1.37.0 with the
# project's modifications (httpd.c with the WebSocket terminal / CacheControl /
# 404to302, udhcpd lease control socket + `dumpleases -j/-D/-R`, /etc/TZ import
# in libbb/appletlib.c) and config_busybox_1370, the applet set the firmware
# ships. Building from them gives the Orange Pi the same applets, with the same
# behaviour, the scripts were written against; stock BusyBox lacks several of
# them (the hotspot's lease page and "kick lease" actions need dumpleases -D/-R).
#
# The SDK is not part of the public repository, so it is an INPUT here:
#
#   build-busybox.sh -s pgn6401v-sdk-overlay.tar.gz [-o OUTPUT]
#   build-busybox.sh -b /path/to/busybox-1.37.0 -c /path/to/config_busybox_1370 [-o OUTPUT]
#
#   -o OUTPUT   binary to write (default ./busybox-lme)
#   env: CROSS_COMPILE=arm-linux-gnueabihf-   cross build (default: native, on the board)
#        STATIC=1                              link statically (default: the board's own glibc)
#        JOBS=2
#
# BusyBox is GPLv2 and the SDK overlay is its (modified) corresponding source.
# Keep this recipe and the overlay together with any binary you pass on.
set -e

here=$(cd "$(dirname "$0")" && pwd)
out="busybox-lme"; overlay=""; bbdir=""; bbcfg=""
while getopts "s:b:c:o:" o; do
    case "$o" in
        s) overlay="$OPTARG" ;;
        b) bbdir="$OPTARG" ;;
        c) bbcfg="$OPTARG" ;;
        o) out="$OPTARG" ;;
        *) sed -n '/^# Usage/,/^set -e/p' "$0" >&2; exit 2 ;;
    esac
done
overlay="${overlay:-$SDK_OVERLAY}"
case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
jobs="${JOBS:-$(nproc 2>/dev/null || echo 2)}"

if [ -z "$overlay" ] && [ -z "$bbdir" ]; then
    echo "Need the SDK: -s <pgn6401v-sdk-overlay.tar.gz> (or -b <busybox-1.37.0 dir> -c <config_busybox_1370>)." >&2
    exit 2
fi

if [ -z "$CROSS_COMPILE" ]; then
    for t in gcc make; do
        command -v "$t" >/dev/null 2>&1 && continue
        if [ "$(id -u)" = 0 ] && command -v apt-get >/dev/null 2>&1; then
            echo "Installing build tools (build-essential, libc6-dev)..."
            apt-get update -qq && apt-get install -y -qq build-essential libc6-dev
            break
        fi
        echo "Missing $t. Install build-essential (apt install build-essential)." >&2
        exit 1
    done
fi

work=$(mktemp -d /tmp/lme-busybox.XXXXXX)
trap 'rm -rf "$work"' EXIT

if [ -n "$overlay" ]; then
    [ -f "$overlay" ] || { echo "SDK overlay not found: $overlay" >&2; exit 1; }
    echo "Extracting BusyBox tree and config from $overlay ..."
    mkdir "$work/sdk"
    tar -xzf "$overlay" -C "$work/sdk" --no-same-owner --no-same-permissions --wildcards \
        '*/user/busybox-1.37.0/*' '*/config_busybox_1370'
    bbdir=$(find "$work/sdk" -type d -name busybox-1.37.0 -path '*/user/*' | head -n 1)
    bbcfg=$(find "$work/sdk" -type f -name config_busybox_1370 | head -n 1)
fi
[ -d "$bbdir" ] && [ -f "$bbdir/networking/httpd.c" ] || { echo "BusyBox tree not found ($bbdir)" >&2; exit 1; }
[ -f "$bbcfg" ] || { echo "config_busybox_1370 not found ($bbcfg)" >&2; exit 1; }

# The tree must be the project's: the lease-control socket and TZ import are what the scripts rely on.
grep -q FEATURE_UDHCPD_CTL "$bbdir/networking/udhcp/Config.src" || { echo "this BusyBox tree lacks the project's udhcpd changes" >&2; exit 1; }

cp -a "$bbdir" "$work/src"
cd "$work/src"
cp "$bbcfg" .config

setcfg() {   # setcfg SYMBOL y|n|"string"
    sed -i "/^# CONFIG_$1 is not set\$/d; /^CONFIG_$1=/d" .config
    case "$2" in
        y) echo "CONFIG_$1=y" >> .config ;;
        n) echo "# CONFIG_$1 is not set" >> .config ;;
        *) echo "CONFIG_$1=\"$2\"" >> .config ;;
    esac
}
# Only what differs between the ONT's toolchain and a normal Linux box:
setcfg CROSS_COMPILER_PREFIX "$CROSS_COMPILE"
setcfg PREFIX "$work/install"
# BusyBox's own `tc` does not compile against current kernel headers (CBQ was removed from them), and the
# hotspot must use the board's iproute2 tc anyway (cake, fq_codel, htb filters).
setcfg TC n
setcfg FEATURE_TC_INGRESS n
[ "$STATIC" = 1 ] && setcfg STATIC y || setcfg STATIC n
yes "" | make oldconfig >/dev/null 2>&1 || true

echo "Building BusyBox ($jobs jobs)..."
make -j"$jobs" ${CROSS_COMPILE:+CROSS_COMPILE=$CROSS_COMPILE} busybox >"$work/build.log" 2>&1 || {
    tail -n 40 "$work/build.log" >&2
    echo "BusyBox build failed (log above)." >&2
    exit 1
}
${CROSS_COMPILE}strip busybox 2>/dev/null || true
cp busybox "$out"
chmod 755 "$out"
make ${CROSS_COMPILE:+CROSS_COMPILE=$CROSS_COMPILE} busybox.links >/dev/null 2>&1 || true
cp busybox.links "$out.links" 2>/dev/null || true

# What the hotspot needs from it, checked now rather than at 3 a.m. (only possible when the binary can run here).
if [ -z "$CROSS_COMPILE" ]; then
    miss=""
    for a in ash httpd udhcpd udhcpc dumpleases ntpd brctl ifconfig nslookup crond awk sed grep killall pidof timeout base64; do
        "$out" --list | grep -qx "$a" || miss="$miss $a"
    done
    [ -z "$miss" ] || { echo "built BusyBox lacks applets:$miss" >&2; exit 1; }
    "$out" dumpleases --help 2>&1 | grep -q -- '-D' || { echo "built BusyBox lacks the project's dumpleases -D/-R" >&2; exit 1; }
fi
echo "Built $out ($(du -h "$out" | cut -f1))"
