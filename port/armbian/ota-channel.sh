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
# ota-channel.sh OWNER/REPO FILE — points a copy of defaults.ota.env at the update repository of the Armbian port.
#
# Used by build-bundle.sh (so a release always names the repository that built it, whatever it is called) and by
# install.sh. The defaults.ota.env in the git tree is never edited, so merging the PGN6401V repository into the
# port's repository never conflicts on it.
#
# Besides the four repository keys it turns the two automatic updaters off: on this platform an update replaces the
# whole hotspot and restarts it, so it should be something the admin starts (System > Software Update), and the
# Modules page's hotspot/tailscale bundles are built for the PGN6401V. Both can still be switched on per device
# (they are written to ota.env, which wins over this file).

repo="$1"; file="$2"
case "$repo" in
    */*) ;; *) echo "usage: $0 OWNER/REPO FILE" >&2; exit 2 ;;
esac
case "$repo" in
    *[!A-Za-z0-9._/-]*|/*|*/|*/*/*) echo "bad repository name: $repo" >&2; exit 2 ;;
esac
[ -f "$file" ] || { echo "no such file: $file" >&2; exit 2; }

tmp="$file.tmp.$$"
sed -e "s#^OTA_REPO=.*#OTA_REPO=\"$repo\"#" \
    -e "s#^OTA_MANIFEST_URL=.*#OTA_MANIFEST_URL=\"https://cdn.jsdelivr.net/gh/$repo@main/manifest.txt\"#" \
    -e "s#^OTA_CHANGELOG_URL=.*#OTA_CHANGELOG_URL=\"https://cdn.jsdelivr.net/gh/$repo@main/CHANGELOG.md\"#" \
    -e 's#^OTA_AUTO=.*#OTA_AUTO="0"#' \
    -e 's#^MOD_AUTO_UPDATE=.*#MOD_AUTO_UPDATE="0"#' \
    "$file" > "$tmp" && mv "$tmp" "$file"
