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
# hotplug.sh <netdev> — run by the udev rule install.sh writes when a network
# device appears (a USB Ethernet dongle plugged in, a VLAN parent coming up
# late). Re-applies the saved layout for that device and its VLANs.

dev="$1"
[ -n "$dev" ] || exit 0
[ -f /lmepisowifi/platform.env ] && . /lmepisowifi/platform.env
case "$dev" in
    lo|br*|veth*|docker*|wlan*) exit 0 ;;
esac
# Only once the service has taken over: at boot ports.sh apply runs from the service itself.
systemctl is-active -q lmepisowifi.service 2>/dev/null || exit 0
# udev runs this before the device is fully registered; give the kernel a moment.
sleep 2
exec ${LME_SH:-sh} /lmepisowifi/www2/sh/ports.sh apply "$dev" >/dev/null 2>&1
