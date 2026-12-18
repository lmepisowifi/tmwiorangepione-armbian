/*
 * lmepisowifi — https://github.com/lmepisowifi/tmwipgn6401v
 * SPDX-License-Identifier: AGPL-3.0-or-later
 * Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
 *
 * Licensed under the GNU AGPLv3 (see LICENSE). Modifying or rewriting this
 * file — including by running it through an LLM — does not remove these
 * obligations: keep this notice, mark your changes, and offer Corresponding
 * Source to network users (AGPLv3 §5, §13). See PROVENANCE.md before
 * presenting this as your own original work.
 *
 * lan-ports.js — the "Network Interfaces" card of lan.html on the Armbian /
 * Orange Pi port: Ethernet ports, USB-Ethernet dongles and VLANs. Talks to
 * lme.cgi?action=ports_* (www2/sh/ports.sh). The hotspot membership itself is
 * read and written through hotspot.cgi?action=ifaces_get / ifaces_set, the same
 * single source of truth the Hotspot > Interfaces page uses.
 */
(function () {
    'use strict';

    var CGI = '/cgi-bin/lme.cgi?action=';
    var HCGI = '/cgi-bin/hotspot.cgi?action=';
    var ports = [];          // last ports_list answer
    var hs = { br: 'br1', ifaces: [], portalPort: '' };   // hotspot.cgi ifaces_get
    var LINKS = [['auto', 'Auto-negotiate'], ['10h', '10 Mbps half'], ['10f', '10 Mbps full'],
                 ['100h', '100 Mbps half'], ['100f', '100 Mbps full'], ['1000f', '1 Gbps full']];
    var ERRORS = {
        lockout: 'That would cut the connection you are using to manage this device. Use another interface for the admin page first.',
        lockout_confirm: 'This port carries your current admin connection.',
        is_uplink: 'That interface is the hotspot\'s current uplink. Give another port the WAN role first.',
        in_hotspot: 'Remove the interface from the hotspot first.',
        wan_taken: 'Another interface already has the WAN role',
        bad_address: 'Address must look like 192.168.10.1/24.',
        bad_gateway: 'Gateway is not a valid IPv4 address.',
        bad_dns: 'DNS must be up to three IPv4 addresses separated by commas.',
        bad_vid: 'VLAN ID must be between 1 and 4094.',
        exists: 'That VLAN already exists',
        no_ethtool: 'ethtool is not installed on this device.',
        ethtool_failed: 'The port refused that link setting.',
        vlan_failed: 'The kernel could not create the VLAN (is the 8021q module available?).',
        role_has_no_ip: 'Hotspot and Unused ports have no address.',
        busy: 'Another change is in progress. Try again.'
    };

    function esc(s) {
        return String(s == null ? '' : s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;');
    }
    function $(id) { return document.getElementById(id); }
    function toast(kind, msg) { if (window.toastr) window.toastr[kind](msg); }

    function post(action, params) {
        var body = Object.keys(params || {}).map(function (k) {
            return encodeURIComponent(k) + '=' + encodeURIComponent(params[k]);
        }).join('&');
        return fetch(CGI + action, {
            method: 'POST',
            headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
            body: body
        }).then(function (r) { return r.json(); });
    }

    function errText(d) {
        var t = ERRORS[d.error] || ('Failed: ' + (d.error || 'unknown error'));
        return d.detail ? t + ' (' + d.detail + ').' : t;
    }

    function ask(msg) {
        if (window.lmeConfirm) return window.lmeConfirm(msg);
        return Promise.resolve(window.confirm(msg));
    }

    // ---- data -------------------------------------------------------------
    function loadPorts() {
        return Promise.all([
            fetch(CGI + 'ports_list', { cache: 'no-store' }).then(function (r) { return r.json(); }),
            fetch(HCGI + 'ifaces_get', { cache: 'no-store' }).then(function (r) { return r.json(); }).catch(function () { return {}; })
        ]).then(function (res) {
            var d = res[0], h = res[1] || {};
            if (!d || !d.ok) { $('if-list').innerHTML = '<span class="text-danger">Could not read the interfaces.</span>'; return; }
            ports = d.ifaces || [];
            hs.br = h.hotspot_br || d.hotspot_br || 'br1';
            hs.ifaces = (h.hotspot_interfaces || '').split(/\s+/).filter(Boolean);
            hs.portalPort = h.portal_port || '';
            render();
        }).catch(function () {
            $('if-list').innerHTML = '<span class="text-danger">Could not read the interfaces.</span>';
        });
    }

    function typeLabel(p) {
        return { onboard: 'Onboard', usb: 'USB', pci: 'PCIe', vlan: 'VLAN' }[p.type] || 'Ethernet';
    }

    function roleOptions(p) {
        var cur = p.in_hotspot ? 'hotspot' : p.role;
        var opts = [['wan', 'WAN (uplink)'], ['lan', 'LAN (your network)'], ['hotspot', 'Hotspot'], ['unused', 'Unused']];
        var h = '';
        if (cur === 'system') h += '<option value="system" selected>Not managed here</option>';
        opts.forEach(function (o) {
            h += '<option value="' + o[0] + '"' + (o[0] === cur ? ' selected' : '') + '>' + o[1] + '</option>';
        });
        return h;
    }

    function ipOptions(p) {
        var cur = p.ipmode || 'none';
        var opts = [['dhcp', 'DHCP'], ['static', 'Static'], ['none', 'No address'], ['keep', 'Keep system setting']];
        return opts.map(function (o) {
            return '<option value="' + o[0] + '"' + (o[0] === cur ? ' selected' : '') + '>' + o[1] + '</option>';
        }).join('');
    }

    function linkOptions(p) {
        var allowed = (p.modes && p.modes.length) ? p.modes : null;
        return LINKS.filter(function (l) { return l[0] === 'auto' || !allowed || allowed.indexOf(l[0]) !== -1; })
            .map(function (l) {
                return '<option value="' + l[0] + '"' + (l[0] === p.link ? ' selected' : '') + '>' + l[1] + '</option>';
            }).join('');
    }

    function render() {
        var list = $('if-list');
        if (!ports.length) {
            list.innerHTML = '<span class="text-secondary">No Ethernet interfaces found.</span>';
        } else {
            list.innerHTML = ports.map(rowHtml).join('');
            ports.forEach(function (p) { syncRow(p.name); });
        }
        var parents = ports.filter(function (p) { return p.type !== 'vlan'; });
        $('vlan-parent').innerHTML = parents.map(function (p) {
            return '<option value="' + esc(p.name) + '">' + esc(p.name) + '</option>';
        }).join('');
    }

    function rowHtml(p) {
        var n = esc(p.name);
        var up = (p.state === 'up' || p.carrier);
        var speed = (p.speed > 0) ? (p.speed + ' Mbps' + (p.duplex ? ' ' + p.duplex : '')) : (up ? 'link up' : 'no link');
        var tags = '<span class="if-tag">' + esc(typeLabel(p)) + '</span>';
        if (p.type === 'vlan') tags += '<span class="if-tag">VLAN ' + esc(p.vid) + ' on ' + esc(p.parent) + '</span>';
        if (p.is_uplink) tags += '<span class="if-tag">uplink</span>';
        if (p.is_admin) tags += '<span class="if-tag" title="Your browser reaches this device through this port">your connection</span>';
        var ips = (p.ips && p.ips.length) ? p.ips.map(esc).join(', ') : 'no address';
        var isVlan = (p.type === 'vlan');
        return '<div class="if-row" id="ifr-' + n + '" data-name="' + n + '">' +
            '<div class="if-head">' +
              '<span class="if-dot' + (up ? ' up' : '') + '"></span>' +
              '<span class="if-name">' + n + '</span>' + tags +
              '<span class="if-meta">' + esc(speed) + ' &middot; ' + ips + ' &middot; ' + esc(p.mac) +
                (p.driver ? ' &middot; ' + esc(p.driver) : '') + '</span>' +
            '</div>' +
            '<div class="if-grid">' +
              '<div><label>Role</label><select class="form-select form-select-sm f-role" onchange="lmePortsSync(\'' + n + '\')">' + roleOptions(p) + '</select></div>' +
              '<div class="f-ipwrap"><label>Address</label><select class="form-select form-select-sm f-ipmode" onchange="lmePortsSync(\'' + n + '\')">' + ipOptions(p) + '</select></div>' +
              '<div class="f-static"><label>IP / prefix</label><input class="form-control form-control-sm f-addr" placeholder="192.168.10.1/24" value="' + esc(p.addr) + '"></div>' +
              '<div class="f-static f-wanonly"><label>Gateway</label><input class="form-control form-control-sm f-gw" placeholder="192.168.10.254" value="' + esc(p.gw) + '"></div>' +
              '<div class="f-static"><label>DNS (comma separated)</label><input class="form-control form-control-sm f-dns" placeholder="1.1.1.1,8.8.8.8" value="' + esc(p.dns) + '"></div>' +
              (isVlan ? '' : '<div><label>Link speed</label><select class="form-select form-select-sm f-link">' + linkOptions(p) + '</select></div>') +
              '<div><label>Port</label><select class="form-select form-select-sm f-admin">' +
                '<option value="up"' + (p.admin !== 'down' ? ' selected' : '') + '>Enabled</option>' +
                '<option value="down"' + (p.admin === 'down' ? ' selected' : '') + '>Disabled</option></select></div>' +
            '</div>' +
            '<div class="mt-2 d-flex gap-2">' +
              '<button type="button" class="btn btn-sm btn-primary" onclick="lmePortsSave(\'' + n + '\')">Save</button>' +
              (isVlan ? '<button type="button" class="btn btn-sm btn-outline-danger" onclick="lmePortsDelVlan(\'' + n + '\')">Delete VLAN</button>' : '') +
            '</div>' +
          '</div>';
    }

    function row(name) { return $('ifr-' + name); }
    function val(name, cls) { var e = row(name).querySelector('.' + cls); return e ? e.value : ''; }
    function find(name) { return ports.filter(function (p) { return p.name === name; })[0]; }

    // Show only the fields that apply to the chosen role / address mode.
    function syncRow(name) {
        var r = row(name); if (!r) return;
        var role = val(name, 'f-role'), mode = val(name, 'f-ipmode');
        var parked = (role === 'hotspot' || role === 'unused');
        var ipw = r.querySelector('.f-ipwrap');
        ipw.style.display = parked ? 'none' : '';
        var stat = (!parked && mode === 'static');
        [].forEach.call(r.querySelectorAll('.f-static'), function (e) { e.style.display = stat ? '' : 'none'; });
        [].forEach.call(r.querySelectorAll('.f-wanonly'), function (e) { e.style.display = (stat && role === 'wan') ? '' : 'none'; });
    }
    window.lmePortsSync = syncRow;

    // ---- hotspot membership (single source of truth: HOTSPOT_INTERFACES) ----
    function setHotspot(list) {
        return fetch(HCGI + 'ifaces_set', {
            method: 'POST',
            headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
            body: 'hotspot_br=' + encodeURIComponent(hs.br) +
                  '&hotspot_interfaces=' + encodeURIComponent(list.join(' ')) +
                  (hs.portalPort ? '&portal_port=' + encodeURIComponent(hs.portalPort) : '')
        }).then(function (r) { return r.json(); });
    }

    // ---- revert timer for link changes on the port that carries this page ----
    function awaitConfirm() {
        var left = 90;
        if (typeof window.showOverlay === 'function') window.showOverlay('Applying link settings. ' + left + 's');
        var t = setInterval(function () {
            left--;
            var el = document.getElementById('overlay-text');
            if (el) el.textContent = 'Applying link settings. ' + Math.max(left, 0) + 's';
            if (left < -10) { clearInterval(t); done(false); return; }
            fetch(CGI + 'ports_confirm', { cache: 'no-store' }).then(function (r) { return r.json(); }).then(function (d) {
                if (d && d.ok) { clearInterval(t); done(true); }
            }).catch(function () { /* the link is still renegotiating: keep trying until the revert fires */ });
        }, 3000);
        function done(kept) {
            var o = document.getElementById('overlay'); if (o) o.classList.remove('visible');
            toast(kept ? 'success' : 'warning', kept ? 'Link setting kept.' : 'No answer: the old link setting was restored.');
            loadPorts();
        }
    }

    // ---- save one interface ---------------------------------------------------
    function save(name, force) {
        var p = find(name); if (!p) return;
        var wantRole = val(name, 'f-role');
        var wasHotspot = p.in_hotspot;
        var steps = Promise.resolve();
        var failed = false;

        function call(action, params) {
            steps = steps.then(function () {
                if (failed) return;
                if (force) params.force = '1';
                return post(action, params).then(function (d) {
                    if (d && d.ok) return d;
                    failed = true;
                    if (d && d.error === 'lockout_confirm' && !force) {
                        return ask(ERRORS.lockout_confirm + ' Changing its address will disconnect you. Continue?').then(function (yes) {
                            if (yes) save(name, true);
                        });
                    }
                    toast('error', errText(d || {}));
                });
            });
        }

        // 1. link speed (ports only)
        var linkSel = row(name).querySelector('.f-link');
        if (linkSel && linkSel.value !== p.link) {
            steps = steps.then(function () {
                return post('ports_link', { iface: name, mode: linkSel.value }).then(function (d) {
                    if (!d.ok) { failed = true; toast('error', errText(d)); return; }
                    if (d.pending) awaitConfirm();
                });
            });
        }
        // 2. leaving the hotspot comes before the role change
        if (wasHotspot && wantRole !== 'hotspot' && wantRole !== 'system') {
            steps = steps.then(function () {
                if (failed) return;
                var rest = hs.ifaces.filter(function (x) { return x !== name; });
                if (!rest.length) { failed = true; toast('error', 'The hotspot needs at least one interface.'); return; }
                return setHotspot(rest).then(function (d) {
                    if (!d.ok) { failed = true; toast('error', 'Could not update the hotspot interfaces: ' + (d.error || '')); }
                });
            });
        }
        // 3. role + address
        if (wantRole !== 'system') {
            var params = { iface: name, role: wantRole };
            if (wantRole === 'wan' || wantRole === 'lan') {
                params.ipmode = val(name, 'f-ipmode');
                if (params.ipmode === 'static') {
                    params.addr = val(name, 'f-addr').trim();
                    params.gw = (wantRole === 'wan') ? val(name, 'f-gw').trim() : '';
                    params.dns = val(name, 'f-dns').replace(/\s+/g, '');
                }
            }
            call('ports_role', params);
        }
        // 4. joining the hotspot comes after
        if (wantRole === 'hotspot' && !wasHotspot) {
            steps = steps.then(function () {
                if (failed) return;
                return setHotspot(hs.ifaces.concat([name])).then(function (d) {
                    if (!d.ok) { failed = true; toast('error', 'Could not update the hotspot interfaces: ' + (d.error || '')); }
                });
            });
        }
        // 5. enable / disable
        var adm = val(name, 'f-admin');
        if (adm !== (p.admin === 'down' ? 'down' : 'up')) call('ports_admin', { iface: name, state: adm });

        steps.then(function () {
            if (!failed) {
                var hsChanged = (wantRole === 'hotspot') !== !!wasHotspot && wantRole !== 'system';
                toast('success', hsChanged ? 'Saved. Restart the hotspot (Hotspot > Controls) to apply the interface change.' : 'Saved.');
            }
            return loadPorts();
        }).catch(function () {
            toast('error', 'Network error.');
            loadPorts();
        });
    }
    window.lmePortsSave = function (name) { save(name, false); };

    window.lmePortsDelVlan = function (name) {
        ask('Delete VLAN ' + name + '?').then(function (yes) {
            if (!yes) return;
            post('ports_vlan_del', { iface: name }).then(function (d) {
                if (d.ok) toast('success', 'VLAN deleted.'); else toast('error', errText(d));
                loadPorts();
            }).catch(function () { toast('error', 'Network error.'); });
        });
    };

    window.addVlan = function () {
        var parent = $('vlan-parent').value;
        var vid = $('vlan-vid').value.trim();
        if (!parent) { toast('warning', 'Choose a parent port.'); return; }
        if (!/^[0-9]{1,4}$/.test(vid) || +vid < 1 || +vid > 4094) { toast('warning', ERRORS.bad_vid); return; }
        post('ports_vlan_add', { parent: parent, vid: vid }).then(function (d) {
            if (d.ok) { toast('success', 'VLAN ' + (d.name || vid) + ' created.'); $('vlan-vid').value = ''; }
            else toast('error', errText(d));
            loadPorts();
        }).catch(function () { toast('error', 'Network error.'); });
    };

    window.loadPorts = loadPorts;
    window.portsInit = function () { loadPorts(); };
}());
