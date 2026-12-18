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
# build-bundle.sh VERSION OUT.tar.gz [--repo OWNER/REPO] [--gpiocoin FILE]
#
# Packs the release bundle of the Armbian port from the committed tree (HEAD) of the git checkout it lives in. The
# bundle is what `install.sh` installs, plus install.sh itself: devices unpack it and run it in update mode
# (port/ota-port.sh), and it can be unpacked by hand for a first install.
#
#   --repo OWNER/REPO    the update repository the devices will poll (default: $GITHUB_REPOSITORY, else left as shipped)
#   --gpiocoin FILE      a prebuilt gpiocoin for armhf, shipped as port/armbian/prebuilt/gpiocoin
#
# What is left out is listed in payload.excludes (MIPS binaries, CI, old release tarballs, ...); the tests are left out too.
# The output is reproducible: same commit, same options, same bytes.
set -e

here=$(cd "$(dirname "$0")" && pwd)
top=$(cd "$here/../.." && pwd)

ver="$1"; out="$2"
[ -n "$ver" ] && [ -n "$out" ] || { echo "usage: $0 VERSION OUT.tar.gz [--repo OWNER/REPO] [--gpiocoin FILE]" >&2; exit 2; }
shift 2
case "$ver" in *[!0-9.]*|.*|*.|*..*) echo "bad version: $ver (digits and dots, e.g. 1.0.0)" >&2; exit 2 ;; esac

chan="${GITHUB_REPOSITORY:-}"; gcfile=""
while [ $# -gt 0 ]; do
    case "$1" in
        --repo) chan="$2"; shift 2 ;;
        --gpiocoin) gcfile="$2"; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

W=$(mktemp -d /tmp/lme-bundle.XXXXXX)
trap 'rm -rf "$W"' EXIT
mkdir "$W/tree"

git -C "$top" archive --format=tar HEAD | tar -C "$W/tree" -xf -
while read -r x; do
    case "$x" in ''|'#'*|port|httpd.c) continue ;; esac     # port/ is the point of the bundle; httpd.c (not installed on
                                                            # the board, install.sh still skips it) is an input to build-busybox.sh
    rm -rf "${W:?}/tree/$x"
done < "$here/payload.excludes"
rm -rf "$W/tree/port/armbian/tests"

[ -f "$W/tree/port/armbian/install.sh" ] && [ -f "$W/tree/lmehspt.sh" ] && [ -d "$W/tree/www2" ] && [ -d "$W/tree/hotspot" ] \
    || { echo "this checkout is not the Armbian port (no port/armbian/install.sh)" >&2; exit 1; }

printf '%s\n' "$ver" > "$W/tree/VERSION"
[ -z "$chan" ] || sh "$here/ota-channel.sh" "$chan" "$W/tree/defaults.ota.env"
if [ -n "$gcfile" ]; then
    mkdir -p "$W/tree/port/armbian/prebuilt"
    install -m 755 "$gcfile" "$W/tree/port/armbian/prebuilt/gpiocoin"
fi

ct=$(git -C "$top" log -1 --format=%ct HEAD)
mkdir -p "$(dirname "$out")"
tar -C "$W/tree" --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$ct" -cf - . | gzip -9n > "$out"
echo "$out  $(wc -c < "$out") bytes  sha256 $(sha256sum "$out" | cut -d' ' -f1)"
