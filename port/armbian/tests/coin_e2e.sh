#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
#
# End to end: the REAL portal scripts (coin.sh run as the customer; coin_result.sh served by BusyBox httpd on a bridge
# address, which is where the daemon posts) against the gpiocoin daemon in test mode. A fake customer with an ARP entry presses Insert Coin, coins arrive as pulses,
# the customer presses Done, and the time must land in the hotspot's session/user files.
# Needs root + unshare (network and mount namespaces); changes nothing outside them.
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../../.." && pwd)
BB="${TEST_BUSYBOX:-/usr/bin/busybox}"
[ "$1" != "--inner" ] || { shift; inner=1; }
if [ -z "$inner" ]; then
    S=$(mktemp -d /tmp/coin-e2e.XXXXXX)
    make -C "$here/../gpiocoin" -s >/dev/null || exit 1
    "$here/../install.sh" --dest "$S" --busybox "$BB" --gpiocoin "$here/../gpiocoin/gpiocoin" >/dev/null || exit 1
    "$here/../install.sh" --dest "$S" --busybox "$BB" --gpiocoin "$here/../gpiocoin/gpiocoin" >/dev/null || exit 1   # twice: an update must not disturb anything
    unshare -n -m "$0" --inner "$S"; rc=$?
    rm -rf "$S"; exit $rc
fi
S="$1"
fails=0
chk() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1   [$2]"; fails=$((fails+1)); fi; }

mkdir -p /lmepisowifi && mount --bind "$S/lmepisowifi" /lmepisowifi || { echo "need root + mount namespaces"; exit 2; }
export PATH=/lmepisowifi/bin:$PATH
ip link set lo up
ip link add br1 type bridge; ip addr add 10.0.0.1/24 dev br1; ip link set br1 up
ip neigh add 10.0.0.50 lladdr aa:bb:cc:dd:ee:ff dev br1 nud permanent
CLIENT=aa:bb:cc:dd:ee:ff

# the shebangs the way the service's prepare.sh sets them, and the config the way lmehspt.sh writes it
/lmepisowifi/port/prepare.sh >/dev/null 2>&1
export GPIO_NOSYSTEMD=1
r=$(sh /lmepisowifi/www2/sh/gpiocoin.sh set enabled=1 pin=29 inhibit_pin=31 value=1 title="Test Slot")
chk "coin slot enabled through the admin backend" 'echo "$r" | grep -q "\"ok\":true"'
NID=$(echo "$r" | sed -n 's/.*"node_id":"\([0-9]*\)".*/\1/p')
sh -c '. /lmepisowifi/platform.env; . /lmepisowifi/lmehspt.sh --lib; COIN_ENABLED=1; COIN_TIMEOUT=30; write_coin_config' >/dev/null 2>&1
chk "write_coin_config produced coin_config.env with the portal address" 'grep -q "^PORTAL_IP=\"10.0.0.1\"" /tmp/coin_config.env && grep -q "^NODEMCU_1_ENABLED=\"0\"" /tmp/coin_config.env'
touch /tmp/coin_enabled
mkdir -p /lmepisowifi/hotspot_data /tmp/coin_sessions

# portal httpd: the real CGIs, as the hotspot serves them
# (404to302 is a directive of the vendor's patched httpd; the stand-in BusyBox does not know it, so it is dropped for the test)
D=$(mktemp -d /tmp/gc-e2e.XXXXXX); mkfifo $D/events
sed '/404to302/d' /lmepisowifi/hotspot/httpd.conf > $D/httpd.conf
busybox httpd -h /lmepisowifi/hotspot -p 10.0.0.1:80 -c $D/httpd.conf
# the daemon, in test mode, fed through a FIFO
/lmepisowifi/port/gpiocoin -c /lmepisowifi/port/gpiocoin.conf -e /tmp/coin_config.env -T $D 2>$D/log &
GPID=$!
exec 7<>$D/events      # keep the FIFO open so the daemon never sees EOF
sleep 0.7
chk "daemon is up" 'kill -0 $GPID 2>/dev/null'

cgi() {  # cgi <script> <query>   — runs a portal CGI the way httpd does, as the customer
    env -i PATH="$PATH" REMOTE_ADDR=10.0.0.50 REQUEST_METHOD=GET QUERY_STRING="$2" SERVER_PORT=80 HTTP_COOKIE="" \
        /lmepisowifi/bin/sh /lmepisowifi/hotspot/cgi-bin/$1
}
body() { sed -n '/^\r\?$/,$p' | tail -n +2; }
pulse() { local w=$1; python3 - "$D/events" "$w" <<'PY'
import os,sys,time
f=os.open(sys.argv[1],os.O_WRONLY); w=float(sys.argv[2])/1000
os.write(f,b"%d 0\n"%time.monotonic_ns()); time.sleep(w); os.write(f,b"%d 1\n"%time.monotonic_ns())
PY
}

out=$(cgi coin.sh "action=config" | body); chk "portal coin config answers" 'echo "$out" | grep -q "enabled\|\"ok\"\|true"'
out=$(cgi coin.sh "action=start&nodemcu=$NID" | body)
SID=$(echo "$out" | sed -n 's/.*"sid":"\([0-9a-f]\{16\}\)".*/\1/p')
chk "Insert Coin: coin.sh started a session on the GPIO node (sid $SID)" '[ -n "$SID" ]'
[ -n "$SID" ] || { echo "start reply: $out"; cat /tmp/coin_debug.log 2>/dev/null | tail -5; cat $D/log; }
chk "the daemon opened the acceptor" 'grep -q "session $SID started" $D/log && [ "$(cat $D/inhibit)" = 1 ]'

for i in 1 2 3 4 5; do pulse 30; sleep 0.12; done
sleep 0.2
out=$(cgi coin.sh "action=poll&sid=$SID" | body)
chk "live poll shows 5 pesos and some minutes" 'echo "$out" | grep -q "\"amount\":5" && echo "$out" | grep -q "\"minutes\":[1-9]"'
[ "$fails" = 0 ] || echo "poll reply: $out"

out=$(cgi coin.sh "action=cancel&sid=$SID" | body)
chk "Done: cancel accepted" '! echo "$out" | grep -q "\"error\""'
sleep 1.6
out=$(cgi coin.sh "action=poll&sid=$SID" | body)
chk "after Done the poll reports the session complete with 5 pesos" 'echo "$out" | grep -q "complete" && echo "$out" | grep -q "\"amount\":5"'
[ "$fails" = 0 ] || { echo "poll reply: $out"; echo "--- daemon log"; cat $D/log; echo "--- coin debug"; tail -15 /tmp/coin_debug.log 2>/dev/null; }
chk "the daemon's result was accepted by the real coin_result.sh" 'grep -q "result delivered (normal)" $D/log'
chk "the customer MAC got time in the hotspot's files" 'grep -qi "$CLIENT" /lmepisowifi/hotspot_data/users.txt /tmp/active_sessions.txt 2>/dev/null'
chk "the acceptor was closed again" '[ "$(cat $D/inhibit)" = 0 ]'

# a second customer-less check: a forged result from somewhere else is refused (source address must be a registered node)
PSK=$(sed -n 's/^GPIO_COIN_PSK="\(.*\)"/\1/p' /lmepisowifi/port/gpiocoin.conf)
SID2=0123456789abcdef; SIG=$(printf '%s' "$PSK:$SID2:5:end" | md5sum | cut -d' ' -f1)
forged=$(printf 'sid=%s&amount=5&sig=%s' "$SID2" "$SIG" | env -i PATH="$PATH" REMOTE_ADDR=10.0.0.50 REQUEST_METHOD=POST CONTENT_LENGTH=$(printf 'sid=%s&amount=5&sig=%s' "$SID2" "$SIG" | wc -c) /lmepisowifi/bin/sh /lmepisowifi/hotspot/cgi-bin/coin_result.sh | body)
chk "a result posted by a customer address is refused (Forbidden)" 'echo "$forged" | grep -q Forbidden'

kill $GPID 2>/dev/null; wait $GPID 2>/dev/null
echo; echo "$fails failure(s)"; exit $((fails>0))
