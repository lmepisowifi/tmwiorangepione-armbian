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
# build-busybox.sh — builds the BusyBox the hotspot needs: stock BusyBox 1.37.0 plus the project's own C changes.
#
# Those changes are the only parts of BusyBox that are not upstream, and they live in this repository:
#
#   httpd.c (repository root)                   httpd: 404to302, CacheControl, WebTerm ... (replaces networking/httpd.c)
#   port/armbian/busybox/patches/0001-*.patch   udhcpd: lease control socket
#   port/armbian/busybox/patches/0002-*.patch   dumpleases: -j (JSON), -D (delete) and -R (renew) a lease
#   port/armbian/busybox/patches/0003-*.patch   libbb: take the time zone from /etc/TZ (glibc does not read it)
#
# The hotspot's lease page and its "kick lease" actions need dumpleases -D/-R, and the scripts need the httpd
# directives; stock BusyBox has neither. Everything else is stock: nothing from the vendor SDK is needed.
#
#   build-busybox.sh [-t busybox-1.37.0.tar.bz2 | -b /path/to/stock/busybox-1.37.0] [-c CONFIG] [-o OUTPUT]
#   build-busybox.sh -s pgn6401v-sdk-overlay.tar.gz [-o OUTPUT]
#
#   (no source)  downloads busybox-1.37.0.tar.bz2 (sha256 checked) from busybox.net, or the Ubuntu archive if that fails
#   -t, -b       a tarball or an unpacked tree of stock BusyBox 1.37.0 instead of the download
#   -c CONFIG    a BusyBox .config to use; default: `make defconfig`
#   -s SDK       the old way: the SDK overlay's own (already modified) tree and its config_busybox_1370. The vendor
#                SDK is private; this path stays for builds that must match the firmware's applet set exactly.
#   -o OUTPUT    binary to write (default ./busybox-lme)
#   env: CROSS_COMPILE=arm-linux-gnueabihf-   cross build (default: native, on the board)
#        STATIC=1                              link statically (default: the board's own glibc)
#        JOBS=2
#
# BusyBox is GPLv2: this repository (the patches, httpd.c and this recipe) together with the stock tarball is the
# corresponding source of the binary. Keep them with any binary you pass on.
set -e

here=$(cd "$(dirname "$0")" && pwd)
out="busybox-lme"; overlay=""; bbdir=""; bbcfg=""; bbtar=""
BB_VERSION=1.37.0
BB_SHA256=3311dff32e746499f4df0d5df04d7eb396382d7e108bb9250e7b519b837043a4
BB_URLS="https://busybox.net/downloads/busybox-$BB_VERSION.tar.bz2 http://archive.ubuntu.com/ubuntu/pool/main/b/busybox/busybox_$BB_VERSION.orig.tar.bz2"
while getopts "s:t:b:c:o:" o; do
    case "$o" in
        s) overlay="$OPTARG" ;;
        t) bbtar="$OPTARG" ;;
        b) bbdir="$OPTARG" ;;
        c) bbcfg="$OPTARG" ;;
        o) out="$OPTARG" ;;
        *) sed -n '/^# Usage/,/^set -e/p' "$0" >&2; exit 2 ;;
    esac
done
overlay="${overlay:-$SDK_OVERLAY}"
case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
jobs="${JOBS:-$(nproc 2>/dev/null || echo 2)}"


if [ -z "$CROSS_COMPILE" ]; then
    tools="gcc make"; [ -n "$overlay" ] || tools="$tools patch bzip2 curl"
    for t in $tools; do
        command -v "$t" >/dev/null 2>&1 && continue
        if [ "$(id -u)" = 0 ] && command -v apt-get >/dev/null 2>&1; then
            echo "Installing build tools (build-essential, libc6-dev, patch, bzip2, curl)..."
            apt-get update -qq && apt-get install -y -qq build-essential libc6-dev patch bzip2 curl ca-certificates
            break
        fi
        echo "Missing $t. Install build-essential, patch, bzip2 and curl (apt install ...)." >&2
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
    [ -d "$bbdir" ] && [ -f "$bbdir/networking/httpd.c" ] || { echo "BusyBox tree not found ($bbdir)" >&2; exit 1; }
    [ -f "$bbcfg" ] || { echo "config_busybox_1370 not found ($bbcfg)" >&2; exit 1; }
    # The tree must be the project's: the lease-control socket and TZ import are what the scripts rely on.
    grep -q FEATURE_UDHCPD_CTL "$bbdir/networking/udhcp/Config.src" || { echo "this BusyBox tree lacks the project's udhcpd changes" >&2; exit 1; }
    cp -a "$bbdir" "$work/src"
else
    # stock BusyBox + this repository's changes
    pdir="$here/busybox/patches"; hsrc="$here/../../httpd.c"
    ls "$pdir"/*.patch >/dev/null 2>&1 && [ -f "$hsrc" ] || { echo "the project's BusyBox changes are missing ($pdir, $hsrc): run this from a checkout of the repository" >&2; exit 1; }
    for t in patch bzip2; do command -v "$t" >/dev/null 2>&1 || { echo "Missing $t (apt install $t)." >&2; exit 1; }; done
    if [ -n "$bbdir" ]; then
        [ -f "$bbdir/Makefile" ] || { echo "not a BusyBox tree: $bbdir" >&2; exit 1; }
        cp -a "$bbdir" "$work/src"
    else
        if [ -z "$bbtar" ]; then
            bbtar="$work/busybox-$BB_VERSION.tar.bz2"
            for u in $BB_URLS; do
                echo "Downloading $u ..."
                if command -v curl >/dev/null 2>&1; then curl -fsSL --max-time 300 -o "$bbtar" "$u" || continue
                else wget -q -O "$bbtar" "$u" || continue; fi
                [ "$(sha256sum "$bbtar" | cut -d' ' -f1)" = "$BB_SHA256" ] && break
                echo "  checksum mismatch, trying the next source" >&2; rm -f "$bbtar"
            done
            [ -f "$bbtar" ] || { echo "could not download BusyBox $BB_VERSION (pass -t <tarball> or -b <tree>)" >&2; exit 1; }
        else
            [ -f "$bbtar" ] || { echo "not found: $bbtar" >&2; exit 1; }
            [ "$(sha256sum "$bbtar" | cut -d' ' -f1)" = "$BB_SHA256" ] || echo "note: $bbtar is not the pristine $BB_VERSION tarball (sha256 differs)" >&2
        fi
        mkdir "$work/src"
        tar -xjf "$bbtar" -C "$work/src" --strip-components=1 --no-same-owner --no-same-permissions
    fi
    cd "$work/src"
    grep -q '^VERSION = 1$' Makefile && grep -q '^PATCHLEVEL = 37$' Makefile && grep -q '^SUBLEVEL = 0$' Makefile || { echo "the patches are for BusyBox $BB_VERSION" >&2; exit 1; }
    for p in "$pdir"/*.patch; do
        patch -p1 -s --no-backup-if-mismatch < "$p" || { echo "patch failed: $p (is this a pristine BusyBox $BB_VERSION?)" >&2; exit 1; }
    done
    cp "$hsrc" networking/httpd.c
fi
cd "$work/src"
if [ -n "$bbcfg" ]; then
    [ -f "$bbcfg" ] || { echo "BusyBox config not found: $bbcfg" >&2; exit 1; }
    cp "$bbcfg" .config
else
    make defconfig >/dev/null 2>&1 || { echo "make defconfig failed" >&2; exit 1; }
fi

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
# defconfig made on an x86 build host turns on x86-only SHA acceleration, which does not compile for ARM.
setcfg SHA1_HWACCEL n
setcfg SHA256_HWACCEL n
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
grep -q 404to302 "$out" || { echo "built BusyBox lacks the project's httpd (404to302)" >&2; exit 1; }
echo "Built $out ($(du -h "$out" | cut -f1))"
