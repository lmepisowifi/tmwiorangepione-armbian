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
# ota-port.sh — `ota.sh apply` and `ota.sh rollback` on the Armbian / Orange Pi port. Installed as
# /lmepisowifi/port/ota-port.sh and sourced by ota.sh when /lmepisowifi/platform.env exists; ota.sh supplies ROOT, DL,
# LOG, LOCK, log, set_status, fetch, mval, _url_ok, notify, sync_nodemcu and now_ver. Checking for an update is
# ota.sh's own `check`, unchanged: it reads manifest.txt of the port's repository (defaults.ota.env, see ota-channel.sh).
#
# What an update is here. The PGN6401V swaps a handful of directories on a read-only-rootfs device. This board is an
# ordinary Linux system, so an update is the port's own installer run from the new release:
#
#   1. download the release bundle, check its sha256 against manifest.txt (and that the manifest is for this platform),
#   2. unpack it, check it is the Armbian port and carries the version the manifest announced,
#   3. back up the current code (never the data: hotspot_data, globals.env, ota.env, the interface layout, the coin
#      slot's config, the BusyBox binary),
#   4. run `port/armbian/install.sh` from the bundle in update mode (no apt, no netplan), which copies the tree, keeps
#      the admin's portal images / sounds / uploads, installs the port files, the shims and the systemd units,
#   5. restart lmepisowifi.service (and lme-gpiocoin.service if the coin slot is enabled) and wait for the admin UI,
#   6. if it does not answer, restore the backup and restart again. The backup stays for a manual rollback until the
#      next update.
#
# The restart would kill this very script, because a CGI's child lives in the service's cgroup, so the work is handed
# to a transient systemd unit (lme-ota-apply) first.
#
# ash / BusyBox compatible. Status tokens are the ones ota.cgi and the System > Software Update page already know.

PORT_STAGE="$ROOT/.ota_stage"
PORT_BACKUP="$ROOT/.ota_backup"
PORT_HEALTH_TRIES="${PORT_HEALTH_TRIES:-10}"
PORT_HEALTH_SLEEP="${PORT_HEALTH_SLEEP:-2}"

# Re-run `ota.sh <verb> [arg]` in its own transient unit. Returns 0 when it was handed over (or is already running
# there), 1 when this process should do the work itself (no systemd, or already in the unit).
port_detach() {
    [ -z "$LME_OTA_DETACHED" ] || return 1
    [ -d /run/systemd/system ] && command -v systemd-run >/dev/null 2>&1 || return 1
    if systemctl is-active -q lme-ota-apply.service 2>/dev/null; then
        log "another OTA run is in progress - aborting"; return 0
    fi
    : > "$LOG"; set_status "checking"
    systemd-run --quiet --collect --unit=lme-ota-apply -E LME_OTA_DETACHED=1 -E "PATH=$PATH" \
        /lmepisowifi/bin/sh "$ROOT/ota.sh" "$@" >/dev/null 2>&1 && return 0
    log "systemd-run failed - doing the update in this process"
    return 1
}

port_backup_make() {
    rm -rf "$PORT_BACKUP"; mkdir -p "$PORT_BACKUP" || return 1
    ( cd "$ROOT" && tar -czf "$PORT_BACKUP/code.tar.gz" \
        --exclude=./hotspot_data --exclude=./globals.env --exclude=./ota.env \
        --exclude=./port/ifaces.conf --exclude=./port/mib.env --exclude=./port/gpiocoin.conf \
        --exclude=./bin/busybox --exclude=./.ota_backup --exclude=./.ota_stage . ) 2>>"$LOG" || return 1
    # the units and the udev rule are outside /lmepisowifi
    _pu=""
    for _f in etc/systemd/system/lmepisowifi.service etc/systemd/system/lme-gpiocoin.service \
              etc/systemd/system/lme-net@.service etc/udev/rules.d/90-lme-net.rules; do
        [ -f "/$_f" ] && _pu="$_pu $_f"
    done
    # shellcheck disable=SC2086
    [ -z "$_pu" ] || ( cd / && tar -czf "$PORT_BACKUP/system.tar.gz" $_pu ) 2>>"$LOG"
    return 0
}

port_restore() {
    [ -f "$PORT_BACKUP/code.tar.gz" ] || return 1
    _rb="$PORT_STAGE/rb"
    rm -rf "$_rb"; mkdir -p "$_rb"
    tar -xzf "$PORT_BACKUP/code.tar.gz" -C "$_rb" 2>>"$LOG" || { rm -rf "$_rb"; return 1; }
    for _p in "$_rb"/* "$_rb"/.[!.]*; do
        [ -e "$_p" ] || continue
        _n=${_p##*/}
        case "$_n" in
            # these also hold data that is not in the backup: put the old files back over them
            port|bin) mkdir -p "$ROOT/$_n"; cp -a "$_p"/. "$ROOT/$_n"/ ;;
            *)        rm -rf "${ROOT:?}/$_n"; mv "$_p" "$ROOT/$_n" ;;
        esac
    done
    rm -rf "$_rb"
    [ ! -f "$PORT_BACKUP/system.tar.gz" ] || tar -xzf "$PORT_BACKUP/system.tar.gz" -C / 2>>"$LOG"
    log "  restored the previous version ($(now_ver))"
    return 0
}

port_restart() {
    systemctl daemon-reload >/dev/null 2>&1
    systemctl restart lmepisowifi.service >>"$LOG" 2>&1 || { log "lmepisowifi.service failed to restart"; return 1; }
    if systemctl is-enabled -q lme-gpiocoin.service 2>/dev/null; then
        systemctl restart lme-gpiocoin.service >>"$LOG" 2>&1 || log "lme-gpiocoin.service failed to restart"
    fi
    return 0
}

# The admin UI answers (the port is platform.env's WWW2_PORT).
port_health_ok() {
    _wp=$(sed -n 's/^WWW2_PORT="\([0-9]*\)".*/\1/p' "$ROOT/platform.env" 2>/dev/null | head -n 1)
    _t=0
    while [ "$_t" -lt "$PORT_HEALTH_TRIES" ]; do
        wget -q -T 3 -O /dev/null "http://127.0.0.1:${_wp:-8080}/login.html" 2>/dev/null && return 0
        sleep "$PORT_HEALTH_SLEEP"; _t=$((_t + 1))
    done
    return 1
}

port_do_apply() {
    _want="$1"
    port_detach apply "$_want" && return 0

    if ! ( set -C; : > "$LOCK" ) 2>/dev/null; then
        log "another OTA run is in progress - aborting"; return 1
    fi
    trap 'rm -f "$LOCK"' EXIT
    : > "$LOG"
    set_status "checking"
    log "OTA apply started (installed=$(now_ver), platform=$LME_PLATFORM)"
    mkdir -p "$DL"

    if ! fetch "$OTA_MANIFEST_URL" "$DL/manifest.txt"; then
        set_status "failed"; log "ERROR: cannot fetch manifest"; return 1
    fi
    _lat=$(mval version); _url=$(mval url); _sum=$(mval sha256); _murl=$(mval url_mirror); _mplat=$(mval platform)
    if [ -z "$_lat" ] || [ -z "$_url" ] || [ -z "$_sum" ]; then
        set_status "failed"; log "ERROR: manifest incomplete (need version/url/sha256)"; return 1
    fi
    if [ "$_mplat" != "$LME_PLATFORM" ]; then
        set_status "failed"; log "ERROR: this release is for platform '${_mplat:-pgn6401v}', not '$LME_PLATFORM' - OTA_REPO must be the Armbian port's repository"
        return 1
    fi
    [ -z "$_want" ] || [ "$_want" = "$_lat" ] || log "NOTE: requested $_want but manifest latest is $_lat - installing manifest version"
    if ! _url_ok "$_url"; then
        set_status "failed"; log "ERROR: refusing url outside repo (Releases or jsDelivr): $_url"; return 1
    fi

    set_status "downloading"; log "downloading $_lat"
    _dl_ok=1
    if [ -n "$_murl" ] && _url_ok "$_murl"; then
        log "downloading via jsDelivr mirror"
        if fetch "$_murl" "$DL/bundle.tar.gz"; then _dl_ok=0; else log "mirror download failed - falling back to $_url"; fi
    fi
    if [ "$_dl_ok" -ne 0 ] && ! fetch "$_url" "$DL/bundle.tar.gz"; then
        set_status "failed"; log "ERROR: download failed"; notify "OTA: download of $_lat failed"; return 1
    fi

    set_status "verifying"; log "verifying sha256"
    _got=$(sha256sum "$DL/bundle.tar.gz" 2>/dev/null | awk '{print $1}')
    if [ -z "$_got" ] || [ "$_got" != "$_sum" ]; then
        set_status "failed"
        log "ERROR: sha256 MISMATCH - want=$_sum got=${_got:-<empty>} - discarding download"
        rm -f "$DL/bundle.tar.gz"; notify "OTA: $_lat FAILED checksum (rejected)"; return 1
    fi

    set_status "staging"; log "extracting"
    rm -rf "$PORT_STAGE"; mkdir -p "$PORT_STAGE/tree"
    if ! tar -xzf "$DL/bundle.tar.gz" -C "$PORT_STAGE/tree" 2>>"$LOG"; then
        set_status "failed"; log "ERROR: extract failed"; rm -rf "$PORT_STAGE"; return 1
    fi
    _tree="$PORT_STAGE/tree"
    if [ ! -f "$_tree/lmehspt.sh" ]; then
        _inner=$(find "$_tree" -maxdepth 2 -name lmehspt.sh 2>/dev/null | head -n 1)
        [ -z "$_inner" ] || _tree=$(dirname "$_inner")
    fi
    if [ ! -f "$_tree/port/armbian/install.sh" ] || [ ! -f "$_tree/lmehspt.sh" ] || [ ! -d "$_tree/www2" ] || [ ! -d "$_tree/hotspot" ]; then
        set_status "failed"; log "ERROR: bundle is not the Armbian port (no port/armbian/install.sh)"; rm -rf "$PORT_STAGE"; return 1
    fi
    _bv=$(tr -d ' \t\r\n' < "$_tree/VERSION" 2>/dev/null)
    if [ "$_bv" != "$_lat" ]; then
        set_status "failed"; log "ERROR: bundle says version '${_bv:-none}', manifest says '$_lat' - refusing"; rm -rf "$PORT_STAGE"; return 1
    fi

    set_status "applying"; log "backing up the current version"
    if ! port_backup_make; then
        set_status "failed"; log "ERROR: could not back up the current version - nothing was changed"; rm -rf "$PORT_STAGE" "$PORT_BACKUP"; return 1
    fi

    log "running the installer from the bundle"
    # PORT_INSTALL_DEST is for tests only (install under DIR instead of /).
    # shellcheck disable=SC2086
    if ! bash "$_tree/port/armbian/install.sh" --no-apt --no-netplan --keep-timesyncd --no-start ${PORT_INSTALL_DEST:+--dest "$PORT_INSTALL_DEST"} >>"$LOG" 2>&1 \
       || [ "$(now_ver)" != "$_lat" ]; then
        log "ERROR: the installer failed - restoring the previous version"
        port_restore; port_restart
        rm -rf "$PORT_STAGE"
        set_status "rolledback"; notify "OTA: $_lat failed to install - rolled back"; return 1
    fi

    set_status "restarting"; log "restarting services"
    port_restart
    log "health check"
    if port_health_ok; then
        rm -rf "$PORT_STAGE"
        set_status "success"; log "OTA success - now on $_lat (previous version kept for rollback)"
        notify "OTA: updated to $_lat"
        sync_nodemcu >>"$LOG" 2>&1
        return 0
    fi

    log "health check FAILED - rolling back"
    port_restore
    port_restart
    rm -rf "$PORT_STAGE"
    set_status "rolledback"; log "rolled back after failed health check"
    notify "OTA: $_lat unhealthy - rolled back"
    return 1
}

port_do_rollback() {
    port_detach rollback && return 0
    : > "$LOG"; set_status "restarting"; log "manual rollback requested"
    if [ ! -f "$PORT_BACKUP/code.tar.gz" ]; then set_status "failed"; log "no backup to roll back to"; return 1; fi
    mkdir -p "$PORT_STAGE"
    if ! port_restore; then set_status "failed"; log "ERROR: could not restore the backup"; rm -rf "$PORT_STAGE"; return 1; fi
    rm -rf "$PORT_STAGE" "$PORT_BACKUP"
    port_restart
    set_status "success"; log "rollback complete - now on $(now_ver)"
    return 0
}
