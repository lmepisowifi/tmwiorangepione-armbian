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
 */
// www2/gpiocoin.html — direct-GPIO coin slot (Orange Pi port). Talks to lme.cgi?action=gpio_*
// (www2/sh/gpiocoin.sh). Everything from the server is put on the page with textContent.
(function () {
    'use strict';
    toastr.options = { positionClass: 'toast-bottom-right', timeOut: 3500, progressBar: true, closeButton: true };
    var $ = function (id) { return document.getElementById(id); };
    var CGI = '/cgi-bin/lme.cgi?action=';
    var pins = [];
    var pollTimer = null, testing = false;

    var ERR = {
        bad_pin: 'That is not a GPIO pin.',
        pin_no_interrupt: 'That pin cannot detect pulses (ports C and D have no interrupts). Use a PA or PG pin.',
        same_pin: 'The pulse pin and the inhibit pin must be different.',
        bad_value: 'Pesos per pulse must be 1 to 100.',
        bad_min: 'Shortest pulse must be 0.5 to 100 ms.',
        bad_max: 'Longest pulse must be 10 to 1000 ms.',
        bad_gap: 'Debounce must be 0 to 200 ms.',
        bad_width_window: 'The longest valid pulse must be longer than the shortest.',
        bad_inhibit_pin: 'That is not a GPIO pin.',
        busy: 'Another change is in progress; try again.',
        daemon_down: 'The coin service is not running. Enable and save first.',
        save_failed: 'Could not write the settings.'
    };
    function errText(d) { return (d && ERR[d.error]) || (d && d.error) || 'Request failed'; }

    function getJSON(action) {
        return fetch(CGI + action, { cache: 'no-store', credentials: 'same-origin' }).then(function (r) { return r.json(); });
    }
    function postForm(action, obj) {
        var b = Object.keys(obj).map(function (k) { return encodeURIComponent(k) + '=' + encodeURIComponent(obj[k]); }).join('&');
        return fetch(CGI + action, { method: 'POST', cache: 'no-store', credentials: 'same-origin',
            headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, body: b }).then(function (r) { return r.json(); });
    }
    function opt(value, text) { var o = document.createElement('option'); o.value = value; o.textContent = text; return o; }

    function fillPinSelects() {
        var coin = $('f-pin'), inh = $('f-inh');
        coin.textContent = ''; inh.textContent = '';
        inh.appendChild(opt('0', 'None'));
        pins.forEach(function (p) {
            var label = 'Pin ' + p.pin + ' — ' + p.name + (p.irq ? '' : ' (output only)');
            if (p.irq) coin.appendChild(opt(String(p.pin), label));
            inh.appendChild(opt(String(p.pin), label));
        });
    }

    function pinHint() {
        var n = parseInt($('f-pin').value, 10), h = $('pin-hint');
        var pulled = [3, 5, 27, 28].indexOf(n) >= 0;
        h.textContent = pulled
            ? 'This pin has a 2 kΩ pull-up on the board (it idles high): use Pulse level “Low”.'
            : 'Only PA and PG pins can detect pulses (ports C and D have no interrupts).';
    }

    function applyEnabledState() {
        $('cfg-wrap').classList.toggle('gpio-only-off', !$('f-enabled').checked);
    }

    function setPill(service, daemon) {
        var p = $('svc-pill');
        p.className = 'pill';
        if (service === 'active' && daemon) { p.textContent = 'Running'; p.classList.add('on'); }
        else if (service === 'active') { p.textContent = 'Starting…'; }
        else if (service === 'failed') { p.textContent = 'Failed — see the service log'; p.classList.add('bad'); }
        else { p.textContent = 'Stopped'; }
    }

    function load() {
        return getJSON('gpio_get').then(function (d) {
            if (!d.ok) { toastr.error(errText(d)); return; }
            pins = d.pins || [];
            fillPinSelects();
            var c = d.config;
            $('f-title').value = c.title;
            $('f-enabled').checked = !!c.enabled;
            $('f-pin').value = String(c.pin);
            $('f-active').value = c.active;
            $('f-bias').value = c.bias;
            $('f-value').value = c.value;
            $('f-min').value = c.min_us / 1000;
            $('f-max').value = c.max_us / 1000;
            $('f-gap').value = c.gap_ms;
            $('f-inh').value = String(c.inhibit_pin || 0);
            $('f-inha').value = c.inhibit_active;
            $('reg-hint').textContent = d.registered
                ? 'Registered as coin slot #' + d.node_id + ' (the portal lists it with the NodeMCUs).'
                : 'Not registered yet: it is added to the portal when you enable and save.';
            setPill(d.service, false);
            pinHint(); applyEnabledState();
            return getJSON('gpio_status').then(function (s) { setPill(s.service, s.daemon); });
        }).catch(function () { toastr.error('Network error'); });
    }

    function save() {
        var minUs = Math.round(parseFloat($('f-min').value) * 1000), maxUs = Math.round(parseFloat($('f-max').value) * 1000);
        if (!isFinite(minUs) || !isFinite(maxUs)) { toastr.warning('Check the pulse filter values.'); return; }
        var body = {
            enabled: $('f-enabled').checked ? 1 : 0,
            title: $('f-title').value,
            pin: $('f-pin').value,
            active: $('f-active').value,
            bias: $('f-bias').value,
            value: $('f-value').value,
            min_us: minUs,
            max_us: maxUs,
            gap_ms: $('f-gap').value,
            inhibit_pin: $('f-inh').value,
            inhibit_active: $('f-inha').value
        };
        $('btn-save').disabled = true;
        postForm('gpio_set', body).then(function (d) {
            $('btn-save').disabled = false;
            if (!d.ok) { toastr.error(errText(d) + (d.detail ? ' (' + d.detail + ')' : '')); return; }
            toastr.success(body.enabled ? 'Saved. The coin service was restarted.' : 'Saved. The coin slot is switched off.');
            setTimeout(load, 1200);
        }).catch(function () { $('btn-save').disabled = false; toastr.error('Network error'); });
    }

    // ── wiring test ──────────────────────────────────────────
    var LIVE = [
        ['level', 'Pin level now'], ['test_pulses', 'Valid pulses'], ['last_width_us', 'Last pulse (µs)'],
        ['rej_short', 'Too short'], ['rej_long', 'Too long'], ['inhibit', 'Acceptor open']
    ];
    function drawLive(g) {
        var grid = $('live-grid');
        grid.textContent = '';
        LIVE.forEach(function (row) {
            var cell = document.createElement('div'); cell.className = 'live-cell';
            var k = document.createElement('div'); k.className = 'k'; k.textContent = row[1];
            var v = document.createElement('div'); v.className = 'v';
            var val = g ? g[row[0]] : '–';
            v.textContent = (row[0] === 'inhibit') ? (val === true ? 'yes' : val === false ? 'no' : '–') : String(val);
            cell.appendChild(k); cell.appendChild(v); grid.appendChild(cell);
        });
    }
    function poll() {
        getJSON('gpio_status').then(function (s) {
            setPill(s.service, s.daemon);
            if (!s.daemon) { $('live-note').textContent = 'The coin service is not running.'; drawLive(null); return; }
            drawLive(s.daemon);
            $('live-note').textContent = s.daemon.session
                ? 'A customer is using this coin slot right now.'
                : (s.daemon.test ? 'Test mode is on: insert a coin.' : '');
            if (testing && !s.daemon.test && !s.daemon.session) stopTest(true);
        }).catch(function () {});
    }
    function startTest() {
        postForm('gpio_test', { state: 'on' }).then(function (d) {
            if (!d.ok) { toastr.error(errText(d)); return; }
            testing = true; $('btn-test').textContent = 'Stop test';
            poll(); pollTimer = setInterval(poll, 500);
        }).catch(function () { toastr.error('Network error'); });
    }
    function stopTest(auto) {
        testing = false; $('btn-test').textContent = 'Start test (60 s)';
        if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
        if (!auto) postForm('gpio_test', { state: 'off' }).catch(function () {});
    }

    document.addEventListener('DOMContentLoaded', function () {
        drawLive(null);
        load();
        $('btn-save').addEventListener('click', save);
        $('btn-reload').addEventListener('click', load);
        $('f-enabled').addEventListener('change', applyEnabledState);
        $('f-pin').addEventListener('change', pinHint);
        $('btn-test').addEventListener('click', function () { testing ? stopTest(false) : startTest(); });
        window.addEventListener('beforeunload', function () { if (testing) navigator.sendBeacon && navigator.sendBeacon(CGI + 'gpio_test&state=off'); });
    });
})();
