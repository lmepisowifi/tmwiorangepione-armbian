# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
CC ?= cc
CFLAGS ?= -O2
CFLAGS += -Wall -Wextra -Wno-unused-parameter
gpiocoin: gpiocoin.c
	$(CC) $(CFLAGS) -o $@ gpiocoin.c
clean:
	rm -f gpiocoin
