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
# ci-release.sh — what .github/workflows/release-armbian.yml runs once the NodeMCU firmware is built (and, optionally,
# gpiocoin cross-compiled to $GPIOCOIN_BIN). Kept in a script so it can be tested without GitHub.
#
# Environment: GITHUB_REPOSITORY (owner/repo), GITHUB_REF_NAME (the tag, vX.Y.Z), GH_TOKEN (for gh), optional GPIOCOIN_BIN.
#
#   1. pack dist/lmepisowifi-armbian-<ver>.tar.gz (build-bundle.sh) for the repository that is building it,
#   2. publish the GitHub Release with that bundle,
#   3. download it again from the release URL and hash THAT (what the devices will get),
#   4. only then write manifest.txt with that hash and commit manifest + bundle (the jsDelivr mirror) + firmware to main,
#   5. purge jsDelivr's copies.
# The manifest is committed last, so no device ever sees a hash for a file that is not uploaded yet.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
top=$(cd "$here/../.." && pwd)
cd "$top"

REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY not set}"
TAG="${GITHUB_REF_NAME:?GITHUB_REF_NAME not set}"
VER="${TAG#v}"
KEEP="${KEEP_BUNDLES:-3}"           # bundles kept in dist/ (the jsDelivr mirror); older ones stay on the Releases page

mkdir -p dist
TAR="dist/lmepisowifi-armbian-$VER.tar.gz"
gc=()
if [ -n "${GPIOCOIN_BIN:-}" ] && [ -f "$GPIOCOIN_BIN" ]; then gc=(--gpiocoin "$GPIOCOIN_BIN"); fi
sh port/armbian/build-bundle.sh "$VER" "$TAR" --repo "$REPO" "${gc[@]}"

FW=$(sed -n 's/.*#define[[:space:]]\+FW_VERSION[[:space:]]\+"\([^"]*\)".*/\1/p' hotspot/nodemcucodeholder)
MD5=""
[ -f hotspot/firmware/coin_nodemcu.bin ] && MD5=$(md5sum hotspot/firmware/coin_nodemcu.bin | awk '{print $1}')

ASSET_URL="https://github.com/$REPO/releases/download/$TAG/lmepisowifi-armbian-$VER.tar.gz"
MIRROR_URL="https://cdn.jsdelivr.net/gh/$REPO@main/$TAR"

# 1: publish the release first
gh release create "$TAG" "$TAR" --title "$TAG" \
    --notes "Armbian / Orange Pi release $VER. Boards update from System > Software Update; a first install unpacks this bundle and runs port/armbian/install.sh."

# 2: hash what GitHub actually serves
curl -fsSL -L "$ASSET_URL" -o /tmp/verify.tar.gz
SHA=$(sha256sum /tmp/verify.tar.gz | awk '{print $1}')
LOCAL=$(sha256sum "$TAR" | awk '{print $1}')
if [ "$SHA" != "$LOCAL" ]; then
    echo "ERROR: GitHub served a different file than what was uploaded!" >&2
    echo "  uploaded sha256: $LOCAL" >&2
    echo "  served sha256:   $SHA" >&2
    exit 1
fi

# 3: manifest (the same fields ota.sh reads for the PGN6401V, plus platform)
{
    echo "version=$VER"
    echo "url=$ASSET_URL"
    echo "url_mirror=$MIRROR_URL"
    echo "sha256=$SHA"
    echo "notes=Release $VER"
    echo "platform=armbian"
    if [ -n "$FW" ] && [ -n "$MD5" ]; then
        echo "nodemcu_version=$FW"
        echo "nodemcu_md5=$MD5"
    fi
} > manifest.txt

git config user.name  github-actions
git config user.email github-actions@github.com
# keep the new bundle and the newest $((KEEP - 1)) others in dist/ (never the one just built, whatever its number)
others=$(ls dist/lmepisowifi-armbian-*.tar.gz 2>/dev/null | grep -vxF "$TAR" | sort -V || true)
old=$(printf '%s\n' "$others" | head -n "-$((KEEP - 1))" || true)
if [ -n "$old" ]; then
    git rm -q -f --ignore-unmatch $old
    rm -f $old
fi
files=(manifest.txt "$TAR")
[ -z "$MD5" ] || files+=(hotspot/firmware/coin_nodemcu.bin)
git add -f "${files[@]}"
git commit -m "release $VER (armbian bundle, nodemcu fw ${FW:-none})" || echo "nothing to commit"
git push origin HEAD:main

# 4: refresh the CDN's copies
for f in manifest.txt CHANGELOG.md "$TAR"; do
    echo "Purging $f..."
    curl -sL "https://purge.jsdelivr.net/gh/${REPO}@main/$f" || true
    echo
done
