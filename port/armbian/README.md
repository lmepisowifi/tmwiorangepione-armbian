<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- Copyright (C) 2026 The lmepisowifi Project — see AUTHORS -->

# lmepisowifi on an Orange Pi One (Armbian)

This directory is a platform layer. It lets the unchanged hotspot (`lmehspt.sh`, the portal, the www2 admin UI) run on a
regular Linux board. It is switched on by one file, `/lmepisowifi/platform.env`; the PGN6401V image never has it, so
every hook added to the shared scripts is a no-op there.

Tested only in a sandbox (emulated ARM BusyBox, network namespaces, a stand-in for the GPIO chip). **Nothing here has run on
a real board yet.** Read "Known limits" before you put customers on it.

## What it adds

| | |
|---|---|
| **BusyBox with the project's changes** | `build-busybox.sh` builds stock BusyBox 1.37.0 for armhf with the project's C changes applied: the patched `httpd` (`httpd.c` at the repository root: `404to302`, `CacheControl`, web terminal), `udhcpd` lease control, `dumpleases -j/-D/-R`, and the `/etc/TZ` import (`port/armbian/busybox/patches/`). The vendor SDK is not needed. Only the `tc` applet is turned off: it does not compile against current kernel headers and iproute2's `tc` is used instead. |
| **Interfaces card in `lan.html`** | Ethernet link mode (ethtool), admin up/down, role (WAN / LAN / hotspot / unused), address (DHCP or static), USB-Ethernet dongles, 802.1Q VLANs on any port. NetworkManager if it runs, else systemd-networkd, else plain `ip` + BusyBox `udhcpc`. A link change on the port you are logged in through reverts after 90 s unless you confirm it. You cannot park the port that carries your own session or the WAN. |
| **GPIO coin slot** (`Hotspot > GPIO Coin Slot`) | A coin acceptor wired straight to the header, instead of or next to a NodeMCU. See below. |
| **Shims** | `mib`, `flash` and `iwpriv` stand-ins in `/lmepisowifi/bin`, so scripts written for the Realtek SDK find what they expect. |

## Install

On the board, as root, from a checkout of this repository:

    sudo port/armbian/install.sh
    # or, with a BusyBox you built earlier (port/armbian/build-busybox.sh -o busybox-lme):
    sudo port/armbian/install.sh --busybox ./busybox-lme

The installer installs the packages it needs (`apt`), copies the hotspot to `/lmepisowifi`, puts the hotspot on `wlan0` only,
sets a random admin password (printed once), changes netplan so only the onboard NIC is DHCP'd (the old file is kept as
`*.lme-orig`), enables the service and starts it. `--dest DIR` stages everything under `DIR` without touching the system.
Re-running it updates; it never overwrites `globals.env`, `hotspot_data/`, `port/ifaces.conf`, `port/mib.env` or
`port/gpiocoin.conf`.

The first install builds BusyBox on the board: it downloads `busybox-1.37.0.tar.bz2` (checksum pinned), applies the patches in
`port/armbian/busybox/patches/`, copies in the repository's `httpd.c` and builds with `make defconfig` (a few minutes; needs
network, gcc, make, patch, bzip2 and curl, which the script installs with apt). `-t FILE` or `-b DIR` use a stock tarball or tree you
already have, `-c CONFIG` your own `.config`. These patches are the only BusyBox code that is not upstream, and they are the
project's own: nothing from the vendor SDK is in this repository. The SDK path (`install.sh --sdk-overlay FILE`,
`build-busybox.sh -s FILE`) still works for a build that must match the firmware's applet set exactly; do not commit the SDK, or
anything extracted from it, to the public repository.

## GPIO coin slot

A small C daemon, `gpiocoin`, pretends to be a NodeMCU on `127.0.0.1:8081`. The portal's `coin.sh` talks to it exactly as it
talks to a NodeMCU (`/start`, `/status`, `/cancel`, same signatures), and the daemon posts the result to `coin_result.sh`
the same way. So tiers, banking, recovery, the countdown and the NodeMCUs page all behave as they do now. Both kinds can be
used at once; the GPIO slot shows up as an extra node.

Set it up in the admin UI: pick the pulse pin, the pulse polarity and the pull resistor, the pesos per pulse, optionally an
inhibit pin, press **Save**, then use **Wiring test** (60 s: it counts pulses and shows each width without crediting anyone).
Nothing runs until the slot is enabled there.

- **Defaults:** pulse input physical pin 29 (PA7), inhibit output pin 31 (PA8, high = accepting). Both are configurable.
- **Which pins:** any of the 28 GPIO pins of the 40-pin header; power, ground and anything else are refused. The pulse input must be on port A or G (only those have interrupts); ports C and D (physical 12, 16, 18, 19, 21, 23, 24) can be used for the inhibit output only. Pins that double as I2C/UART/SPI (3 and 5, 8 and 10, and others) are accepted: just make sure nothing else on the board uses them. Pins 3, 5, 27 and 28 have 2 kΩ pull-ups on the board, which matters for a "pulls low" acceptor.
- **Voltage:** the header is 3.3 V and not 5 V tolerant. Most acceptors pulse a 12 V supply or an open collector. Use an optocoupler (or a transistor with a 3.3 V pull-up) between the acceptor's signal and the pin, and a common ground. Never connect 5 V or 12 V to a pin.
- **Pulses:** a valid pulse is 8–200 ms long (adjustable under Advanced), with 15 ms debounce. Each coin extends the window, and a coin is final after 500 ms of silence, the same rules the NodeMCU firmware uses. Polarity can be learned automatically.
- **Inhibit:** the output is high only while a customer's session is open, so the acceptor swallows no coins otherwise. If the board loses power or the daemon stops, the line is released and floats; pick an acceptor input that treats "no signal" as "do not accept" or add a pull-down.
- **Reset, reboot, WiFi and firmware-update buttons** of the NodeMCUs page report "unsupported" for this node.

Pin map (Orange Pi One 40-pin header, physical pin = SoC pin): 3 PA12, 5 PA11, 7 PA6, 8 PA13, 10 PA14, 11 PA1, 12 PD14,
13 PA0, 15 PA3, 16 PC4, 18 PC7, 19 PC0, 21 PC1, 22 PA2, 23 PC2, 24 PC3, 26 PA21, 27 PA19, 28 PA18, 29 PA7, 31 PA8, 32 PG8,
33 PA9, 35 PA10, 36 PG9, 37 PA20, 38 PG6, 40 PG7 (pinout from deepbluembedded.com's Orange Pi One page).

The daemon talks to the kernel's GPIO character device (`/dev/gpiochipN`, uapi v2) directly; no libgpiod is needed. It is built
by the installer (`gcc`) or taken from `--gpiocoin FILE`.

One change outside `port/`: `hotspot/cgi-bin/coin_result.sh` skips the ARP-MAC check (Guard 2) when the request comes from
`127.0.0.1`, because a loopback node has no MAC. The registered-node and signature checks (Guards 1 and 3) still apply, and
only a process on the board itself can have a loopback source address.

## Roles and VLANs

- **WAN** is the uplink: at most one. **LAN** is a separate network for the admin side (it is never bridged into the hotspot). **Hotspot** means "parked for the hotspot bridge" and is shown as a label only: what is actually bridged is `HOTSPOT_INTERFACES` (Hotspot > Interfaces). **Unused** removes addresses and tells the network manager to leave it alone.
- A VLAN is created on a parent port, becomes `<port>.<id>`, and starts parked. Give it a role like any other interface. Use VLANs with a managed switch instead of USB-Ethernet dongles; the single onboard 10/100 NIC is then shared by everything.
- The layout is stored in `port/ifaces.conf` and re-applied at boot and when a USB NIC is plugged in (udev rule `90-lme-net.rules`).

## Own repository and OTA updates

The port updates from its own GitHub repository, so PGN6401V boards never see its releases and the other way round.
`System > Software Update` (and `ota.sh`) work as on the PGN6401V; only the payload differs: a bundle of this source tree, which
the board unpacks and installs with its own `install.sh` (update mode: no apt, no netplan, services restarted by the OTA).
The old code is kept in `/lmepisowifi/.ota_backup` for **Rollback**, and a failed health check (the admin page does not answer
after the restart) rolls back by itself.

Set up, once:

1. Create a public repository (any name) and push a copy of this repository plus the port commits into it. Use `--no-tags`
   so the upstream tags do not come along: the port has its own version series.

       git clone --no-tags https://github.com/lmepisowifi/tmwipgn6401v.git armbian && cd armbian
       git am lmepisowifi-armbian-port.patch lmepisowifi-armbian-ota-channel.patch
       git remote rename origin upstream
       git remote add origin https://github.com/OWNER/REPO.git
       git push -u origin HEAD:main

2. In the new repository: **Settings > Actions > General > Workflow permissions > Read and write permissions**. The release
   workflow commits `manifest.txt` and the `dist/` mirror back to `main`.
3. Publish the first release: `./release.sh "Armbian port 1.0.0" 1.0.0`. The tag starts `.github/workflows/release-armbian.yml`,
   which builds the NodeMCU firmware and the armhf `gpiocoin`, runs the quick tests, publishes the GitHub Release, and writes
   `manifest.txt` (`platform=armbian`) and `dist/lmepisowifi-armbian-<version>.tar.gz` (the jsDelivr mirror).
4. Install the first board from the release bundle (it builds its BusyBox, or pass one with `--busybox`):

       tar xzf lmepisowifi-armbian-1.0.0.tar.gz && sudo port/armbian/install.sh

   The bundle already carries your repository name in `defaults.ota.env`. Installing from a git checkout works too: the
   repository is taken from its `origin` (or give `--ota-repo OWNER/REPO`).

Every later release is `./release.sh "message"`; boards see it under **Check for updates**.

Notes:

- The upstream workflows are guarded (`github.repository == 'lmepisowifi/tmwipgn6401v'`), so only `release-armbian.yml` runs in your copy.
- A board whose `OTA_REPO` points at the PGN6401V repository, or the other way round, is refused with "OTA_REPO is wrong".
- **BusyBox is not part of an update.** It is built once, at the first install, from stock BusyBox plus `port/armbian/busybox/`, and stays as installed. To pick up a changed patch, rebuild it with `build-busybox.sh` and install with `--busybox`.
- `OTA_AUTO` and automatic module updates are off by default on this port, and the Modules page and Tailscale are not available.
- The prebuilt `gpiocoin` in the bundle is armhf only (the Orange Pi One); other boards compile it with `--gpiocoin`.
- Merging upstream later: the port touches nine shared files (`lmehspt.sh`, `startup.sh`, `ota.sh`, `hotspot.cgi`, `lme.cgi`,
  `nav.js`, `lan.html`, `coin_result.sh`, `release.yml`), so expect small conflicts unless the no-op hooks are also taken upstream.

## Known limits

- **Untested on hardware**, including the real GPIO ioctl path and VLANs (the sandbox kernel has no 8021q).
- **No Tailscale** on this port (it ships MIPS binaries). OTA runs from the port's own repository (above); re-running `install.sh` also updates.
- **The OTA is untested on hardware and in real GitHub Actions**: the tests drive `ci-release.sh` and the board side with stand-ins for `gh`, `wget` and `systemctl`, and the `systemd-run` hand-over is not exercised.
- The H3 board has one 10/100 Ethernet port; it is also the ceiling for everything routed through it.
- Wi-Fi radio settings (hostapd) are not managed by the UI. The timezone page is hidden; the vendor BusyBox reads `/etc/TZ`.
- The admin UI listens on every interface, not only the LAN: firewall it if the uplink is public.
- `iptables` runs in legacy mode (the installer selects the legacy alternative), as the hotspot's rules expect.

## Tests

`port/armbian/tests/run.sh` runs everything that does not need a board: shell syntax, the GPIO daemon's end-to-end test
(`gpiocoin_test.py`), the admin backend's test (`gpiocoin_sh_test.sh`), the interface backend in a network namespace
(`ports_test.sh`), the real portal CGIs against the daemon (`coin_e2e.sh`), and the whole update channel (`ota_test.sh`: release, bundle, install, update, rollback, refusals). `run.sh --quick` skips the three slow ones. Needs root, `unshare`, `gcc`, `python3`
and a BusyBox in `TEST_BUSYBOX` (default `/usr/bin/busybox`).
