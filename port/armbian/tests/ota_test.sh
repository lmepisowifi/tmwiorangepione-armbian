#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
#
# The Armbian port's update channel, end to end and offline:
#   ci-release.sh (what the release workflow runs; gh/curl stubbed, a local bare repo as origin) produces the bundle and
#   manifest.txt; a board installed from the first bundle then checks, applies, rolls back and survives a failed health
#   check using the real ota.sh + port/ota-port.sh + install.sh (wget/systemctl stubbed). Needs root (mount namespace).
# It releases from the COMMITTED tree (git archive HEAD), like CI does: commit before running it.
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../../.." && pwd)
BB="${TEST_BUSYBOX:-$(command -v busybox || echo /usr/bin/busybox)}"
if [ "$1" != "--inner" ]; then
    T=$(mktemp -d /tmp/ota-test.XXXXXX)
    make -C "$here/../gpiocoin" -s >/dev/null || exit 1
    unshare -m "$0" --inner "$T"; rc=$?
    [ -n "$OTA_TEST_KEEP" ] && echo "kept: $T" || rm -rf "$T"; exit $rc
fi
T="$2"
fails=0
chk() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1   [$2]"; fails=$((fails+1)); fi; }
GC="$here/../gpiocoin/gpiocoin"
SERVE="$T/serve"; STUB="$T/stub"; S="$T/s"
mkdir -p "$SERVE" "$STUB" "$S"

# ---- stubs --------------------------------------------------------------------------------------------------
cat > "$STUB/wget" <<'STUB'
#!/bin/sh
# Answers the update repository's URLs from $OTA_TEST_SERVE and the admin UI's health check.
out=""; url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -O) out="$2"; shift 2 ;;
        -t|-T|-U) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
echo "$url" >> "$OTA_TEST_SERVE/requests.log"
case "$url" in
    http://127.0.0.1:*) [ ! -f "$OTA_TEST_SERVE/health_fail" ] && exit 0; exit 4 ;;
    */manifest.txt)    f="$OTA_TEST_SERVE/manifest.txt" ;;
    */CHANGELOG.md)    f="$OTA_TEST_SERVE/CHANGELOG.md" ;;
    */dist/*.tar.gz) [ -f "$OTA_TEST_SERVE/no_mirror" ] && exit 8; f="$OTA_TEST_SERVE/${url##*/}" ;;
    */releases/download/*.tar.gz) f="$OTA_TEST_SERVE/${url##*/}" ;;
    *) exit 8 ;;
esac
[ -f "$f" ] || exit 8
cp "$f" "$out"
STUB
cat > "$STUB/systemctl" <<'STUB'
#!/bin/sh
echo "$*" >> "$OTA_TEST_SERVE/systemctl.log"
case "$1" in
    is-active) exit 1 ;;
    is-enabled) case "$*" in *lme-gpiocoin*) exit 0 ;; *) exit 0 ;; esac ;;
esac
exit 0
STUB
cat > "$STUB/gh" <<'STUB'
#!/bin/sh
# gh release create TAG FILE... : "uploads" the files by copying them to the release area
[ "$1 $2" = "release create" ] || exit 0
shift 3
while [ $# -gt 0 ]; do
    case "$1" in --title|--notes) shift 2 ;; *) cp "$1" "$OTA_TEST_SERVE/"; shift ;; esac
done
STUB
cat > "$STUB/curl" <<'STUB'
#!/bin/sh
out=""; url=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac; done
[ -n "$out" ] || exit 0                                  # a purge request
f="$OTA_TEST_SERVE/${url##*/}"
[ -f "$f" ] || exit 22
if [ -f "$OTA_TEST_SERVE/tamper" ]; then echo tampered > "$out"; else cp "$f" "$out"; fi
STUB
chmod +x "$STUB"/*
export OTA_TEST_SERVE="$SERVE" ENSURE_DNS_NSLOOKUP=true ENSURE_DNS_RESOLV="$T/resolv.conf" LME_OTA_DETACHED=1
: > "$T/resolv.conf"
export PORT_HEALTH_TRIES=2 PORT_HEALTH_SLEEP=0

# ---- the port repository: a clone of this checkout with its own origin -----------------------------------------------
mkdir "$T/work"
git -C "$repo" archive HEAD | tar -C "$T/work" -xf - || exit 1       # no history needed (and a shallow checkout cannot push)
git init -q --bare "$T/origin.git"
(
  cd "$T/work" && git init -q -b main && git config user.name t && git config user.email t@t \
  && git add -A && git commit -q -m "port tree" && git remote add origin "$T/origin.git" && git push -q origin HEAD:main 2>/dev/null
) || exit 1
release() {   # release <tag> [KEEP]  — ci-release.sh as the workflow runs it
    ( cd "$T/work" && GITHUB_REPOSITORY=test/armbian GITHUB_REF_NAME="$1" GPIOCOIN_BIN="$GC" KEEP_BUNDLES="${2:-3}" \
        PATH="$STUB:$PATH" bash port/armbian/ci-release.sh ) > "$T/ci.log" 2>&1
}
publish() { git -C "$T/origin.git" show main:manifest.txt > "$SERVE/manifest.txt"; }   # what jsDelivr serves
jget() { python3 -c 'import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1],{"d":d}))' "$1"; }

release v1.0.0; rc=$?
chk "ci-release.sh runs (tag v1.0.0)" '[ $rc = 0 ] || { tail -15 "$T/ci.log"; false; }'
publish
chk "manifest.txt names the platform, the repository and the hash of the released file" \
    'grep -qx "platform=armbian" "$SERVE/manifest.txt" && grep -qx "version=1.0.0" "$SERVE/manifest.txt" \
     && grep -q "^url=https://github.com/test/armbian/releases/download/v1.0.0/lmepisowifi-armbian-1.0.0.tar.gz$" "$SERVE/manifest.txt" \
     && grep -q "^url_mirror=https://cdn.jsdelivr.net/gh/test/armbian@main/dist/lmepisowifi-armbian-1.0.0.tar.gz$" "$SERVE/manifest.txt" \
     && [ "$(sed -n s/^sha256=//p "$SERVE/manifest.txt")" = "$(sha256sum "$SERVE/lmepisowifi-armbian-1.0.0.tar.gz" | cut -d" " -f1)" ]'
chk "the manifest also carries the NodeMCU firmware version and md5" 'grep -q "^nodemcu_version=." "$SERVE/manifest.txt" && grep -q "^nodemcu_md5=[0-9a-f]\{32\}$" "$SERVE/manifest.txt"'
chk "manifest and bundle were committed to main of the port repository" \
    'git -C "$T/origin.git" show main:dist/lmepisowifi-armbian-1.0.0.tar.gz >/dev/null && git -C "$T/origin.git" show main:manifest.txt | grep -qx version=1.0.0'
B=$T/b1; mkdir -p "$B"; tar -xzf "$SERVE/lmepisowifi-armbian-1.0.0.tar.gz" -C "$B"
chk "the bundle is the port: installer, gpiocoin prebuilt, VERSION, its own update repository, no tests, no MIPS payload" \
    '[ -x "$B/port/armbian/install.sh" ] && [ -x "$B/port/armbian/prebuilt/gpiocoin" ] && [ "$(cat "$B/VERSION")" = 1.0.0 ] \
     && grep -qx "OTA_REPO=\"test/armbian\"" "$B/defaults.ota.env" && grep -qx "OTA_AUTO=\"0\"" "$B/defaults.ota.env" \
     && [ ! -e "$B/port/armbian/tests" ] && [ ! -e "$B/tailscale" ] && [ ! -e "$B/sch" ] && [ ! -e "$B/dist" ] && [ ! -e "$B/.github" ]'
chk "the bundle carries what build-busybox.sh needs (the BusyBox patches and httpd.c)," \
    '[ -f "$B/httpd.c" ] && [ "$(ls "$B"/port/armbian/busybox/patches/*.patch | wc -l)" = 3 ]'
chk "the repository's own defaults.ota.env is untouched (it still names the PGN6401V channel)" 'grep -qx "OTA_REPO=\"lmepisowifi/tmwipgn6401v\"" "$T/work/defaults.ota.env"'

# a tampered download must stop the release before anything is committed
touch "$SERVE/tamper"; before=$(git -C "$T/origin.git" rev-parse main)
( cd "$T/work" && GITHUB_REPOSITORY=test/armbian GITHUB_REF_NAME=v1.0.9 GPIOCOIN_BIN="$GC" PATH="$STUB:$PATH" bash port/armbian/ci-release.sh ) >"$T/ci2.log" 2>&1; rc=$?
chk "a release whose served file differs from the uploaded one is aborted before manifest.txt is written" \
    '[ $rc != 0 ] && grep -q "different file" "$T/ci2.log" && [ "$(git -C "$T/origin.git" rev-parse main)" = "$before" ]'
rm -f "$SERVE/tamper" "$SERVE/lmepisowifi-armbian-1.0.9.tar.gz" "$T/work/dist/lmepisowifi-armbian-1.0.9.tar.gz"; git -C "$T/work" checkout -q -- . ; git -C "$T/work" clean -fdq -e dist

# ---- first install from the bundle -----------------------------------------------------------------------------------
PATH="$STUB:$PATH" "$B/port/armbian/install.sh" --dest "$T/s" --busybox "$BB" --gpiocoin "$GC" > "$T/install.log" 2>&1
chk "first install from the bundle works and reports the bundle's version (httpd.c, a build input, is not copied to the board)" '[ "$(cat "$S/lmepisowifi/VERSION")" = 1.0.0 ] && [ -x "$S/lmepisowifi/port/ota-port.sh" ] && [ ! -e "$S/lmepisowifi/httpd.c" ]'
chk "the board's update channel is the bundle's repository, automatic updates are off" \
    'grep -qx "OTA_REPO=\"test/armbian\"" "$S/lmepisowifi/defaults.ota.env" && grep -qx "OTA_AUTO=\"0\"" "$S/lmepisowifi/defaults.ota.env"'

mkdir -p /lmepisowifi && mount --bind "$S/lmepisowifi" /lmepisowifi || { echo "need root + mount namespaces"; exit 2; }
# /lmepisowifi/bin goes last: a staged install links every BusyBox applet there (a real board only gets the missing ones), and tar/wget must be the real ones
export PATH="$STUB:$PATH:/lmepisowifi/bin" PORT_INSTALL_DEST="$T/s"
L=/lmepisowifi
# the admin's data and customisations
printf 'MY_SETTING="1"\n' >> $L/globals.env
mkdir -p $L/hotspot_data; echo keep > $L/hotspot_data/users.txt
echo 'IF|aabbcc|lan|static|10.1.1.1/24|||auto|up' > $L/port/ifaces.conf
printf 'GPIO_COIN_PSK="pskpskpsk"\n' > $L/port/gpiocoin.conf
echo 'SUSER_PASSWORD=secret' > $L/port/mib.env.keep; cp $L/port/mib.env.keep $L/port/mib.env 2>/dev/null
printf 'OTA_NOTIFY="0"\n' > $L/ota.env
echo mine > $L/hotspot/img/promo1.webp; echo mylogo > $L/hotspot/img/favicon.ico
rm -f $L/hotspot/audio/coin_sound.mp3; echo mysound > $L/hotspot/audio/coin_sound.ogg
cp -a $L/hotspot_data $L/port/ifaces.conf $L/port/gpiocoin.conf $L/ota.env $L/globals.env "$T/" 2>/dev/null

# bash, not the stand-in BusyBox's ash: that ash runs its own wget applet instead of the stub in PATH (the vendor build has
# no wget applet, and on the board GNU wget is found through PATH). The ash syntax of the scripts is checked by run.sh.
OTA() { bash /lmepisowifi/ota.sh "$@"; }
st() { cat /tmp/ota_status 2>/dev/null; }

r=$(OTA check); chk "check: same version offered as no update" '[ "$(echo "$r" | jget "d[\"update_available\"]")" = False ] && [ "$(echo "$r" | jget "d[\"current\"]")" = 1.0.0 ]'

# ---- the second release -----------------------------------------------------------------------------------------------
( cd "$T/work" && echo "release two" > www2/ota-marker.txt && echo "// two" >> port/armbian/lib.sh && git add -A && git commit -q -m two ) || exit 1
release v1.0.1 1; rc=$?
chk "ci-release.sh runs again (tag v1.0.1, keep 1 bundle)" '[ $rc = 0 ] || { tail -15 "$T/ci.log"; false; }'
chk "old bundles are pruned from dist/ on main" '! git -C "$T/origin.git" show main:dist/lmepisowifi-armbian-1.0.0.tar.gz >/dev/null 2>&1 && git -C "$T/origin.git" show main:dist/lmepisowifi-armbian-1.0.1.tar.gz >/dev/null'
publish
r=$(OTA check); chk "check: 1.0.1 is offered" '[ "$(echo "$r" | jget "d[\"update_available\"]")" = True ] && [ "$(echo "$r" | jget "d[\"latest\"]")" = 1.0.1 ]'

# ---- apply ------------------------------------------------------------------------------------------------------------
: > "$SERVE/requests.log"; : > "$SERVE/systemctl.log"
OTA apply 1.0.1 >"$T/apply.out" 2>&1
chk "apply: status success, now on 1.0.1" '[ "$(st)" = success ] && [ "$(cat $L/VERSION)" = 1.0.1 ] || { cat /tmp/ota.log; false; }'
chk "apply: the new code is in place" '[ "$(cat $L/www2/ota-marker.txt)" = "release two" ] && grep -q "^// two" $L/port/lib.sh 2>/dev/null || grep -q "release two" $L/www2/ota-marker.txt'
chk "apply: downloaded through the jsDelivr mirror first" 'grep -q "cdn.jsdelivr.net/gh/test/armbian@main/dist/lmepisowifi-armbian-1.0.1.tar.gz" "$SERVE/requests.log"'
chk "apply: data untouched (globals.env, hotspot_data, interface layout, coin slot config, ota.env)" \
    'cmp -s $L/globals.env "$T/globals.env" && [ "$(cat $L/hotspot_data/users.txt)" = keep ] && cmp -s $L/port/ifaces.conf "$T/ifaces.conf" && cmp -s $L/port/gpiocoin.conf "$T/gpiocoin.conf" && cmp -s $L/ota.env "$T/ota.env"'
chk "apply: the admin's portal image, logo and custom sound survive (and the stock sound does not return)" \
    '[ "$(cat $L/hotspot/img/promo1.webp)" = mine ] && [ "$(cat $L/hotspot/img/favicon.ico)" = mylogo ] && [ "$(cat $L/hotspot/audio/coin_sound.ogg)" = mysound ] && [ ! -e $L/hotspot/audio/coin_sound.mp3 ]'
chk "apply: services restarted, coin slot daemon too" 'grep -q "restart lmepisowifi.service" "$SERVE/systemctl.log" && grep -q "restart lme-gpiocoin.service" "$SERVE/systemctl.log"'
chk "apply: a backup of the old code was kept, without any data in it" \
    '[ -f $L/.ota_backup/code.tar.gz ] && ! tar tzf $L/.ota_backup/code.tar.gz | grep -qE "(^|/)(hotspot_data|globals\.env|ifaces\.conf|gpiocoin\.conf|ota\.env)(/|$)" && [ ! -e $L/.ota_stage ]'
chk "apply: the board still points at the same repository after the update" 'grep -qx "OTA_REPO=\"test/armbian\"" $L/defaults.ota.env'

# ---- rollback ---------------------------------------------------------------------------------------------------------
: > "$SERVE/systemctl.log"
OTA rollback >"$T/rb.out" 2>&1
chk "rollback: back on 1.0.0, new code gone, data intact" \
    '[ "$(st)" = success ] && [ "$(cat $L/VERSION)" = 1.0.0 ] && [ ! -e $L/www2/ota-marker.txt ] && cmp -s $L/globals.env "$T/globals.env" && [ "$(cat $L/hotspot_data/users.txt)" = keep ] && cmp -s $L/port/ifaces.conf "$T/ifaces.conf" && [ "$(cat $L/hotspot/img/promo1.webp)" = mine ]'
chk "rollback: services restarted" 'grep -q "restart lmepisowifi.service" "$SERVE/systemctl.log"'
OTA rollback >/dev/null 2>&1
chk "rollback with nothing to roll back to fails cleanly" '[ "$(st)" = failed ] && [ "$(cat $L/VERSION)" = 1.0.0 ]'

# ---- a failed health check rolls back by itself ---------------------------------------------------------------------------
touch "$SERVE/health_fail"; : > "$SERVE/systemctl.log"
OTA apply >"$T/apply2.out" 2>&1
chk "failed health check: rolled back automatically, still on 1.0.0" \
    '[ "$(st)" = rolledback ] && [ "$(cat $L/VERSION)" = 1.0.0 ] && [ ! -e $L/www2/ota-marker.txt ] && [ "$(cat $L/hotspot_data/users.txt)" = keep ] && cmp -s $L/globals.env "$T/globals.env"'
chk "failed health check: the services were restarted again on the old code" '[ "$(grep -c "restart lmepisowifi.service" "$SERVE/systemctl.log")" -ge 2 ]'
rm -f "$SERVE/health_fail"

# ---- refusals -----------------------------------------------------------------------------------------------------------------
good=$SERVE/manifest.txt; cp "$good" "$T/manifest.good"
sed -i 's/^sha256=.*/sha256=0000000000000000000000000000000000000000000000000000000000000000/' "$good"
OTA apply >/dev/null 2>&1; chk "a bundle that does not match the manifest's sha256 is rejected, nothing changes" '[ "$(st)" = failed ] && [ "$(cat $L/VERSION)" = 1.0.0 ] && grep -q "MISMATCH" /tmp/ota.log'
cp "$T/manifest.good" "$good"; sed -i '/^platform=/d' "$good"
OTA apply >/dev/null 2>&1; chk "a manifest for another platform (the PGN6401V channel) is rejected" '[ "$(st)" = failed ] && [ "$(cat $L/VERSION)" = 1.0.0 ] && grep -q "is for platform" /tmp/ota.log'
r=$(OTA check); chk "check says the channel is wrong instead of offering the update" 'echo "$r" | grep -q "update channel is not for this device"'
cp "$T/manifest.good" "$good"; sed -i 's#^url=.*#url=https://evil.example/x.tar.gz#; /^url_mirror=/d' "$good"
OTA apply >/dev/null 2>&1; chk "a download URL outside the repository is refused" '[ "$(st)" = failed ] && grep -q "refusing url" /tmp/ota.log'
cp "$T/manifest.good" "$good"; sed -i 's/^version=.*/version=1.0.7/' "$good"
OTA apply >/dev/null 2>&1; chk "a bundle that carries another version than the manifest announced is refused" '[ "$(st)" = failed ] && [ "$(cat $L/VERSION)" = 1.0.0 ] && grep -q "bundle says version" /tmp/ota.log'
cp "$T/manifest.good" "$good"; touch "$SERVE/no_mirror"
OTA apply >/dev/null 2>&1; chk "without the jsDelivr mirror the GitHub release URL is used" '[ "$(st)" = success ] && [ "$(cat $L/VERSION)" = 1.0.1 ] && grep -q "releases/download/v1.0.1" "$SERVE/requests.log"'

echo; echo "$fails failure(s)"; exit $((fails>0))
