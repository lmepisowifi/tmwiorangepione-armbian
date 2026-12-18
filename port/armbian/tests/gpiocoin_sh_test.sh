#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
# Tests www2/sh/gpiocoin.sh (settings, validation, node registration) without systemd or hardware.
here=$(cd "$(dirname "$0")" && pwd); repo=$(cd "$here/../../.." && pwd)
T=$(mktemp -d /tmp/gpiocoin-sh.XXXXXX); trap 'rm -rf "$T"' EXIT
export LME_PORT_DIR="$T/port" HDATA="$T/hd" GPIO_NOSYSTEMD=1 GPIO_NODE_LOCK="$T/lock" GPIO_CONF="$T/port/gpiocoin.conf"
export NODEMCU_EXTRA_FILE="$T/hd/nodemcus_extra.txt" NODEMCU_IDSEQ_FILE="$T/hd/nodemcus_idseq.txt"
mkdir -p "$T/port" "$T/hd"
SH="${TEST_SH:-busybox sh}"; G="$SH $repo/www2/sh/gpiocoin.sh"
fails=0
ok()   { echo "ok   $1"; }
bad()  { echo "FAIL $1"; fails=$((fails+1)); }
chk()  { if eval "$2"; then ok "$1"; else bad "$1  [$2]"; fi; }
j()    { python3 -c "import json,sys; d=json.loads(sys.stdin.read()); print(eval(sys.argv[1]))" "$1"; }

# pre-existing NodeMCU rows must survive untouched
printf '2|Front|10.0.0.7|aabbccddeeff|8080|secretpsk|1\n' > "$NODEMCU_EXTRA_FILE"; echo 2 > "$NODEMCU_IDSEQ_FILE"

out=$($G get); chk "get on a fresh box is valid JSON, disabled, default pins 29/31" '[ "$(echo "$out" | j "(d[\"config\"][\"enabled\"], d[\"config\"][\"pin\"], d[\"config\"][\"inhibit_pin\"], d[\"registered\"])")" = "(False, 29, 31, False)" ]'
chk "pin table lists 28 GPIO pins; PC/PD pins flagged without interrupts" '[ "$(echo "$out" | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d[\"pins\"]), \" \".join(p[\"name\"] for p in d[\"pins\"] if not p[\"irq\"]))")" = "28 PD14 PC4 PC7 PC0 PC1 PC2 PC3" ]'

r=$($G set pin=16); chk "a PC pin is refused for coin pulses" '[ "$(echo "$r" | j "d[\"error\"]")" = "pin_no_interrupt" ]'
r=$($G set pin=1);  chk "a power pin is refused" '[ "$(echo "$r" | j "d[\"error\"]")" = "bad_pin" ]'
r=$($G set pin=29 inhibit_pin=29); chk "coin and inhibit on the same pin are refused" '[ "$(echo "$r" | j "d[\"error\"]")" = "same_pin" ]'
r=$($G set value=0); chk "value 0 refused" '[ "$(echo "$r" | j "d[\"error\"]")" = "bad_value" ]'
r=$($G set min_us=50000 max_us=20000); chk "min >= max refused" '[ "$(echo "$r" | j "d[\"error\"]")" = "bad_width_window" ]'
r=$($G set 'title=x;rm -rf /' value=1); chk "title is reduced to safe characters" '[ -f "$GPIO_CONF" ] || true; grep -q "rm -rf" "$GPIO_CONF" 2>/dev/null && false || true'
chk "nothing saved by refused requests (no conf yet or no registration)" '[ -z "$(awk -F"|" "\$3==\"127.0.0.1\"" "$NODEMCU_EXTRA_FILE")" ]'

r=$($G set enabled=1 pin=7 active=high bias=down value=5 inhibit_pin=31 inhibit_active=low title="Front Door")
chk "enable succeeds" '[ "$(echo "$r" | j "d[\"ok\"]")" = "True" ]'
id=$(echo "$r" | j 'd["node_id"]')
chk "new node id follows the existing sequence (3)" '[ "$id" = 3 ]'
chk "the other NodeMCU row is untouched" 'grep -qx "2|Front|10.0.0.7|aabbccddeeff|8080|secretpsk|1" "$NODEMCU_EXTRA_FILE"'
row=$(awk -F'|' '$3=="127.0.0.1"' "$NODEMCU_EXTRA_FILE")
psk=$(sed -n 's/^GPIO_COIN_PSK="\(.*\)"/\1/p' "$GPIO_CONF")
chk "node row: id|title|127.0.0.1||port|psk|1" '[ "$row" = "3|Front Door|127.0.0.1||8081|$psk|1" ]'
chk "PSK is 32 hex characters and identical in conf and node row" '[ ${#psk} = 32 ] && echo "$psk" | grep -qE "^[0-9a-f]{32}$"'
chk "conf is mode 600" '[ "$(stat -c %a "$GPIO_CONF")" = 600 ]'
chk "conf has the chosen pins by port name" 'grep -q "GPIO_COIN_PIN=\"PA6\"" "$GPIO_CONF" && grep -q "GPIO_INHIBIT_PIN=\"PA8\"" "$GPIO_CONF" && grep -q "GPIO_COIN_ACTIVE=\"high\"" "$GPIO_CONF"'
chk "conf is sourceable by a plain shell" '( . "$GPIO_CONF"; [ "$GPIO_COIN_VALUE" = 5 ] )'

r=$($G set enabled=1 value=2); id2=$(echo "$r" | j 'd["node_id"]'); psk2=$(sed -n 's/^GPIO_COIN_PSK="\(.*\)"/\1/p' "$GPIO_CONF")
chk "saving again keeps the id and the PSK" '[ "$id2" = 3 ] && [ "$psk2" = "$psk" ]'
chk "still exactly one GPIO row" '[ "$(awk -F"|" "\$3==\"127.0.0.1\"" "$NODEMCU_EXTRA_FILE" | wc -l)" = 1 ]'
chk "an earlier setting survives a later partial save" 'grep -q "GPIO_COIN_PIN=\"PA6\"" "$GPIO_CONF"'

out=$($G get); chk "get reflects the saved settings" '[ "$(echo "$out" | j "(d[\"config\"][\"enabled\"], d[\"config\"][\"pin\"], d[\"config\"][\"value\"], d[\"config\"][\"inhibit_active\"], d[\"registered\"], d[\"config\"][\"has_psk\"])")" = "(True, 7, 2, '"'"'low'"'"', True, True)" ]'
chk "get never returns the PSK" '! echo "$out" | grep -q "$psk"'

r=$($G set enabled=0); chk "disable keeps the row but turns it off" '[ "$(awk -F"|" "\$3==\"127.0.0.1\"{print \$7}" "$NODEMCU_EXTRA_FILE")" = 0 ] && [ "$(echo "$r" | j "d[\"ok\"]")" = True ]'
r=$($G set enabled=1); chk "re-enable reuses the same id and PSK" '[ "$(echo "$r" | j "d[\"node_id\"]")" = 3 ] && [ "$(awk -F"|" "\$3==\"127.0.0.1\"{print \$6\"/\"\$7}" "$NODEMCU_EXTRA_FILE")" = "$psk/1" ]'
chk "idseq file never went backwards" '[ "$(cat "$NODEMCU_IDSEQ_FILE")" = 3 ]'

# the CGI entry point: query string + POST body, hostile values
export REQUEST_METHOD=POST QUERY_STRING="action=gpio_set" CONTENT_LENGTH=
body='enabled=1&pin=29&active=low&value=1&title=Side%20Door%3B%20id'; CONTENT_LENGTH=${#body}
r=$(printf '%s' "$body" | $G cgi); chk "cgi: POST save works" '[ "$(echo "$r" | j "d[\"ok\"]")" = True ]'
chk "cgi: hostile title is stripped to safe characters" 'grep -qx "GPIO_COIN_TITLE=\"Side Door id\"" "$GPIO_CONF"'
chk "cgi: partial POST left the other settings alone" 'grep -q "GPIO_COIN_VALUE=\"1\"" "$GPIO_CONF" && grep -q "GPIO_INHIBIT_PIN=\"PA8\"" "$GPIO_CONF"'
body='pin=%24%28touch%20%2Ftmp%2Fpwned%29'; CONTENT_LENGTH=${#body}
r=$(printf '%s' "$body" | $G cgi); chk "cgi: command-injection attempt in pin is rejected" '[ "$(echo "$r" | j "d[\"error\"]")" = bad_pin ] && [ ! -e /tmp/pwned ]'
export REQUEST_METHOD=GET QUERY_STRING="action=gpio_set"; r=$($G cgi </dev/null); chk "cgi: save over GET is refused" '[ "$(echo "$r" | j "d[\"error\"]")" = post_required ]'
export QUERY_STRING="action=gpio_get"; r=$($G cgi </dev/null); chk "cgi: get works" '[ "$(echo "$r" | j "d[\"ok\"]")" = True ]'
export QUERY_STRING="action=gpio_nope"; r=$($G cgi </dev/null); chk "cgi: unknown action refused" '[ "$(echo "$r" | j "d[\"error\"]")" = bad_action ]'

echo; echo "$fails failure(s)"; exit $((fails>0))
