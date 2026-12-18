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
# stop.sh — ExecStop of lmepisowifi.service: take the hotspot down the way the
# admin UI's Stop button does (QoS, firewall chains, bridge users, daemons).

[ -f /lmepisowifi/platform.env ] && . /lmepisowifi/platform.env
if [ -f /lmepisowifi/lmehspt.sh ]; then
    . /lmepisowifi/lmehspt.sh --lib
    cleanup_old_hotspot
fi
exit 0
