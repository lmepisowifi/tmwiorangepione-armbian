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
# gpiocoin.sh — admin backend for the direct-GPIO coin slot (Armbian / Orange Pi port).
# Backend of www2/gpiocoin.html (lme.cgi?action=gpio_*). Nothing here exists on the PGN6401V.
#
#   gpiocoin.sh get                         saved settings + header pin table + daemon state
#   gpiocoin.sh set k=v ...                 validate, save, (un)register the node, (re)start the daemon
#   gpiocoin.sh status                      live counters from the daemon
#   gpiocoin.sh test <on|off>               open the acceptor without a customer, count pulses (wiring check)
#   gpiocoin.sh cgi                         (lme.cgi: action=gpio_* in QUERY_STRING)
#
# The daemon (port/armbian/gpiocoin) is a stand-in for a NodeMCU: it answers the hotspot's
# signed /start /status /cancel on 127.0.0.1:GPIO_COIN_PORT. The coin slot is therefore just
# another row in nodemcus_extra.txt (IP 127.0.0.1, no MAC), so the portal's queueing, rates,
# coin bank and power-cut recovery all work on it unchanged.

[ -f /lmepisowifi/platform.env ] && . /lmepisowifi/platform.env
LME_PORT_DIR="${LME_PORT_DIR:-/lmepisowifi/port}"
GPIO_CONF="${GPIO_CONF:-$LME_PORT_DIR/gpiocoin.conf}"
HDATA="${HDATA:-/lmepisowifi/hotspot_data}"
NODEMCU_EXTRA_FILE="${NODEMCU_EXTRA_FILE:-$HDATA/nodemcus_extra.txt}"
NODEMCU_IDSEQ_FILE="${NODEMCU_IDSEQ_FILE:-$HDATA/nodemcus_idseq.txt}"
GPIO_UNIT="${GPIO_UNIT:-lme-gpiocoin.service}"
GPIO_NODE_LOCK="${GPIO_NODE_LOCK:-/tmp/hotspot_session.lock}"   # the lock hotspot.cgi / coin.sh use for the node list
GPIO_NOSYSTEMD="${GPIO_NOSYSTEMD:-0}"                            # tests: do not touch systemctl
SELF="${SELF:-$0}"

jerr() {
    if [ -n "$2" ]; then printf '{"ok":false,"error":"%s","detail":"%s"}\n' "$1" "$2"
    else printf '{"ok":false,"error":"%s"}\n' "$1"; fi
    exit 1
}

# Orange Pi One 40-pin header: "<physical>:<port name>:<edge interrupts>". Ports C and D have no
# interrupt, so those pins can drive the inhibit output but cannot read coin pulses.
PIN_TABLE="3:PA12:1 5:PA11:1 7:PA6:1 8:PA13:1 10:PA14:1 11:PA1:1 12:PD14:0 13:PA0:1 15:PA3:1 16:PC4:0 18:PC7:0
19:PC0:0 21:PC1:0 22:PA2:1 23:PC2:0 24:PC3:0 26:PA21:1 27:PA19:1 28:PA18:1 29:PA7:1 31:PA8:1 32:PG8:1
33:PA9:1 35:PA10:1 36:PG9:1 37:PA20:1 38:PG6:1 40:PG7:1"

pin_name() {          # physical number -> port name (any GPIO pin)
    for e in $PIN_TABLE; do [ "${e%%:*}" = "$1" ] && { e=${e#*:}; echo "${e%%:*}"; return 0; }; done
    return 1
}
pin_irq() {           # port name -> 1/0
    for e in $PIN_TABLE; do n=${e#*:}; [ "${n%%:*}" = "$1" ] && { echo "${n##*:}"; return 0; }; done
    return 1
}
pin_phys() {          # port name -> physical number
    for e in $PIN_TABLE; do n=${e#*:}; [ "${n%%:*}" = "$1" ] && { echo "${e%%:*}"; return 0; }; done
    return 1
}

# ---- config -------------------------------------------------------------------------------------
load_conf() {
    GPIO_COIN_ENABLED=0; GPIO_COIN_PIN=PA7; GPIO_COIN_ACTIVE=low; GPIO_COIN_BIAS=auto; GPIO_COIN_VALUE=1
    GPIO_COIN_MIN_US=8000; GPIO_COIN_MAX_US=200000; GPIO_COIN_GAP_MS=15
    GPIO_INHIBIT_PIN=PA8; GPIO_INHIBIT_ACTIVE=high; GPIO_COIN_PSK=""; GPIO_COIN_PORT=8081
    GPIO_COIN_TITLE="GPIO Coin Slot"; GPIO_COIN_NODE_ID=""
    [ -f "$GPIO_CONF" ] && . "$GPIO_CONF"
}
save_conf() {
    local tmp="$GPIO_CONF.tmp.$$"
    mkdir -p "$(dirname "$GPIO_CONF")"
    umask 077
    {
        printf '# Written by www2/sh/gpiocoin.sh — edit via Hotspot > GPIO Coin Slot.\n'
        printf 'GPIO_COIN_ENABLED="%s"\nGPIO_COIN_PIN="%s"\nGPIO_COIN_ACTIVE="%s"\nGPIO_COIN_BIAS="%s"\nGPIO_COIN_VALUE="%s"\n' \
            "$GPIO_COIN_ENABLED" "$GPIO_COIN_PIN" "$GPIO_COIN_ACTIVE" "$GPIO_COIN_BIAS" "$GPIO_COIN_VALUE"
        printf 'GPIO_COIN_MIN_US="%s"\nGPIO_COIN_MAX_US="%s"\nGPIO_COIN_GAP_MS="%s"\n' "$GPIO_COIN_MIN_US" "$GPIO_COIN_MAX_US" "$GPIO_COIN_GAP_MS"
        printf 'GPIO_INHIBIT_PIN="%s"\nGPIO_INHIBIT_ACTIVE="%s"\nGPIO_COIN_PSK="%s"\nGPIO_COIN_PORT="%s"\n' \
            "$GPIO_INHIBIT_PIN" "$GPIO_INHIBIT_ACTIVE" "$GPIO_COIN_PSK" "$GPIO_COIN_PORT"
        printf 'GPIO_COIN_TITLE="%s"\nGPIO_COIN_NODE_ID="%s"\n' "$GPIO_COIN_TITLE" "$GPIO_COIN_NODE_ID"
    } > "$tmp" && mv "$tmp" "$GPIO_CONF" || { rm -f "$tmp"; jerr save_failed; }
    chmod 600 "$GPIO_CONF"
}

# ---- node registry (nodemcus_extra.txt rows: ID|TITLE|IP|MAC|PORT|PSK|ENABLED) -------------------
node_lock() {
    local i=0 hp
    while ! mkdir "$GPIO_NODE_LOCK" 2>/dev/null; do
        i=$((i + 1))
        if [ $((i % 10)) -eq 0 ]; then
            hp=$(cat "$GPIO_NODE_LOCK/pid" 2>/dev/null)
            { [ -z "$hp" ] || ! kill -0 "$hp" 2>/dev/null; } && { rm -f "$GPIO_NODE_LOCK/pid"; rmdir "$GPIO_NODE_LOCK" 2>/dev/null; }
        fi
        [ "$i" -gt 100 ] && jerr busy
        sleep 0.1 2>/dev/null || sleep 1
    done
    echo $$ > "$GPIO_NODE_LOCK/pid"
}
node_unlock() { rm -f "$GPIO_NODE_LOCK/pid"; rmdir "$GPIO_NODE_LOCK" 2>/dev/null; }

node_row_id() {       # id of our row (the one with IP 127.0.0.1), if any
    [ -f "$NODEMCU_EXTRA_FILE" ] || return 0
    awk -F'|' '$3 == "127.0.0.1" && $1 ~ /^[0-9]+$/ { print $1; exit }' "$NODEMCU_EXTRA_FILE"
}
next_node_id() {      # same sequence rule as hotspot.cgi's _nodemcu_next_id
    local seq max
    seq=$(cat "$NODEMCU_IDSEQ_FILE" 2>/dev/null | tr -cd '0-9')
    max=$(awk -F'|' '$1 ~ /^[0-9]+$/ && $1+0 > m { m = $1+0 } END { print m+0 }' "$NODEMCU_EXTRA_FILE" 2>/dev/null)
    case "$seq" in ''|*[!0-9]*) seq=0 ;; esac
    case "$max" in ''|*[!0-9]*) max=0 ;; esac
    [ "$max" -gt "$seq" ] && seq=$max
    [ "$seq" -lt 1 ] && seq=1
    seq=$((seq + 1))
    printf '%s\n' "$seq" > "$NODEMCU_IDSEQ_FILE.tmp" && mv "$NODEMCU_IDSEQ_FILE.tmp" "$NODEMCU_IDSEQ_FILE"
    printf '%s' "$seq"
}
node_write() {        # $1 = enabled (0/1)  — upsert our row, keep every other row byte for byte
    local id tmp="$NODEMCU_EXTRA_FILE.tmp.$$"
    mkdir -p "$HDATA"; touch "$NODEMCU_EXTRA_FILE"
    node_lock
    id=$(node_row_id)
    [ -n "$id" ] || id=$(next_node_id)
    GPIO_COIN_NODE_ID="$id"
    { awk -F'|' '!($3 == "127.0.0.1")' "$NODEMCU_EXTRA_FILE"
      printf '%s|%s|127.0.0.1||%s|%s|%s\n' "$id" "$GPIO_COIN_TITLE" "$GPIO_COIN_PORT" "$GPIO_COIN_PSK" "$1"; } > "$tmp" \
        && mv "$tmp" "$NODEMCU_EXTRA_FILE" || { rm -f "$tmp"; node_unlock; jerr save_failed; }
    chmod 600 "$NODEMCU_EXTRA_FILE" 2>/dev/null
    sync
    node_unlock
}
node_disable() {      # leave the row (and its id) but stop offering the slot to customers
    [ -f "$NODEMCU_EXTRA_FILE" ] || return 0
    [ -n "$(node_row_id)" ] || return 0
    local tmp="$NODEMCU_EXTRA_FILE.tmp.$$"
    node_lock
    awk -F'|' 'BEGIN { OFS = "|" } $3 == "127.0.0.1" { $7 = "0" } { print }' "$NODEMCU_EXTRA_FILE" > "$tmp" && mv "$tmp" "$NODEMCU_EXTRA_FILE"
    chmod 600 "$NODEMCU_EXTRA_FILE" 2>/dev/null
    node_unlock
}

# ---- daemon -----------------------------------------------------------------------------------------
svc() {
    [ "$GPIO_NOSYSTEMD" = 1 ] && return 0
    command -v systemctl >/dev/null 2>&1 && systemctl "$@" >/dev/null 2>&1
}
svc_state() {
    [ "$GPIO_NOSYSTEMD" = 1 ] && { echo test; return; }
    command -v systemctl >/dev/null 2>&1 || { echo unavailable; return; }
    systemctl is-active "$GPIO_UNIT" 2>/dev/null || true
}
daemon_get() {        # $1 = path ; prints the daemon's JSON or nothing
    wget -q -T 2 -O - "http://127.0.0.1:$GPIO_COIN_PORT$1" 2>/dev/null
}

# ---- commands ---------------------------------------------------------------------------------------
cmd_get() {
    load_conf
    local cp ip st reg="false" first=1 e n
    cp=$(pin_phys "$GPIO_COIN_PIN"); ip=$(pin_phys "$GPIO_INHIBIT_PIN")
    [ -n "$(node_row_id)" ] && reg="true"
    st=$(svc_state)
    printf '{"ok":true,"config":{"enabled":%s,"title":"%s","pin":%s,"active":"%s","bias":"%s","value":%s,"min_us":%s,"max_us":%s,"gap_ms":%s,' \
        "$([ "$GPIO_COIN_ENABLED" = 1 ] && echo true || echo false)" "$GPIO_COIN_TITLE" "${cp:-0}" "$GPIO_COIN_ACTIVE" "$GPIO_COIN_BIAS" \
        "$GPIO_COIN_VALUE" "$GPIO_COIN_MIN_US" "$GPIO_COIN_MAX_US" "$GPIO_COIN_GAP_MS"
    printf '"inhibit_pin":%s,"inhibit_active":"%s","has_psk":%s},"service":"%s","registered":%s,"node_id":"%s","pins":[' \
        "${ip:-0}" "$GPIO_INHIBIT_ACTIVE" "$([ -n "$GPIO_COIN_PSK" ] && echo true || echo false)" "$st" "$reg" "$(node_row_id)"
    for e in $PIN_TABLE; do
        n=${e#*:}
        [ "$first" = 1 ] || printf ','
        first=0
        printf '{"pin":%s,"name":"%s","irq":%s}' "${e%%:*}" "${n%%:*}" "$([ "${n##*:}" = 1 ] && echo true || echo false)"
    done
    printf ']}\n'
}

is_int() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }
in_range() { is_int "$1" && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; }

cmd_set() {
    local k v new_en new_pin new_inh
    load_conf
    new_en="$GPIO_COIN_ENABLED"
    for kv in "$@"; do
        k=${kv%%=*}; v=${kv#*=}
        case "$k" in
            enabled)  case "$v" in 1|true) new_en=1 ;; 0|false) new_en=0 ;; *) jerr bad_enabled ;; esac ;;
            title)    v=$(printf '%s' "$v" | tr -cd 'A-Za-z0-9 ._-' | cut -c1-40); [ -n "$v" ] || v="GPIO Coin Slot"; GPIO_COIN_TITLE="$v" ;;
            pin)      is_int "$v" || jerr bad_pin; new_pin=$(pin_name "$v") || jerr bad_pin
                      [ "$(pin_irq "$new_pin")" = 1 ] || jerr pin_no_interrupt "$new_pin"; GPIO_COIN_PIN="$new_pin" ;;
            active)   case "$v" in low|high|auto) GPIO_COIN_ACTIVE="$v" ;; *) jerr bad_active ;; esac ;;
            bias)     case "$v" in auto|up|down|none) GPIO_COIN_BIAS="$v" ;; *) jerr bad_bias ;; esac ;;
            value)    in_range "$v" 1 100 || jerr bad_value; GPIO_COIN_VALUE="$v" ;;
            min_us)   in_range "$v" 500 100000 || jerr bad_min; GPIO_COIN_MIN_US="$v" ;;
            max_us)   in_range "$v" 10000 1000000 || jerr bad_max; GPIO_COIN_MAX_US="$v" ;;
            gap_ms)   in_range "$v" 0 200 || jerr bad_gap; GPIO_COIN_GAP_MS="$v" ;;
            inhibit_pin)
                      if [ -z "$v" ] || [ "$v" = 0 ]; then GPIO_INHIBIT_PIN=""
                      else is_int "$v" || jerr bad_inhibit_pin; new_inh=$(pin_name "$v") || jerr bad_inhibit_pin; GPIO_INHIBIT_PIN="$new_inh"; fi ;;
            inhibit_active) case "$v" in high|low) GPIO_INHIBIT_ACTIVE="$v" ;; *) jerr bad_inhibit_active ;; esac ;;
            *) jerr unknown_field "$k" ;;
        esac
    done
    [ "$GPIO_COIN_MAX_US" -gt "$GPIO_COIN_MIN_US" ] || jerr bad_width_window
    [ -z "$GPIO_INHIBIT_PIN" ] || [ "$GPIO_INHIBIT_PIN" != "$GPIO_COIN_PIN" ] || jerr same_pin
    GPIO_COIN_ENABLED="$new_en"
    if [ "$GPIO_COIN_ENABLED" = 1 ] && [ -z "$GPIO_COIN_PSK" ]; then
        GPIO_COIN_PSK=$(dd if=/dev/urandom bs=16 count=1 2>/dev/null | od -An -v -tx1 | tr -d ' \n')
        [ "${#GPIO_COIN_PSK}" = 32 ] || jerr no_random
    fi
    if [ "$GPIO_COIN_ENABLED" = 1 ]; then
        node_write 1
    else
        node_disable
        GPIO_COIN_NODE_ID=$(node_row_id)
    fi
    save_conf
    if [ "$GPIO_COIN_ENABLED" = 1 ]; then svc enable "$GPIO_UNIT"; svc restart "$GPIO_UNIT"
    else svc disable "$GPIO_UNIT"; svc stop "$GPIO_UNIT"; fi
    printf '{"ok":true,"node_id":"%s","service":"%s"}\n' "$GPIO_COIN_NODE_ID" "$(svc_state)"
}

cmd_status() {
    load_conf
    local d; d=$(daemon_get /gpio)
    printf '{"ok":true,"service":"%s","daemon":%s}\n' "$(svc_state)" "${d:-null}"
}
cmd_test() {
    load_conf
    case "$1" in
        on)  d=$(daemon_get "/test?on=1&sec=60") ;;
        off) d=$(daemon_get "/test?on=0") ;;
        *)   jerr bad_state ;;
    esac
    [ -n "$d" ] || jerr daemon_down
    printf '%s\n' "$d"
}

# ---- cgi ----------------------------------------------------------------------------------------------
urldec() { printf '%b' "$(printf '%s' "$1" | sed 's/+/ /g; s/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')"; }
cmd_cgi() {
    local body="" all act
    if [ "$REQUEST_METHOD" = POST ] && [ "${CONTENT_LENGTH:-0}" -gt 0 ] && [ "${CONTENT_LENGTH:-0}" -le 4096 ]; then
        body=$(busybox dd bs=1 count="$CONTENT_LENGTH" 2>/dev/null)
    fi
    all="$QUERY_STRING&$body"
    fld() { urldec "$(printf '%s' "$all" | tr '&' '\n' | sed -n "s/^$1=//p" | head -n 1)"; }
    act=$(printf '%s' "$QUERY_STRING" | tr '&' '\n' | sed -n 's/^action=//p' | head -n 1)
    case "$act" in
        gpio_get)    cmd_get ;;
        gpio_status) cmd_status ;;
        gpio_test)   cmd_test "$(fld state)" ;;
        gpio_set)
            [ "$REQUEST_METHOD" = POST ] || jerr post_required
            # Only the fields the page sent: a partial save (just "enabled") must not blank the rest.
            set --
            for f in enabled title pin active bias value min_us max_us gap_ms inhibit_pin inhibit_active; do
                printf '%s' "$all" | tr '&' '\n' | grep -q "^$f=" && set -- "$@" "$f=$(fld "$f")"
            done
            cmd_set "$@" ;;
        *) jerr bad_action ;;
    esac
}

cmd="$1"; shift 2>/dev/null
case "$cmd" in
    get)    cmd_get ;;
    set)    cmd_set "$@" ;;
    status) cmd_status ;;
    test)   cmd_test "$1" ;;
    cgi)    cmd_cgi ;;
    *)      jerr usage ;;
esac
