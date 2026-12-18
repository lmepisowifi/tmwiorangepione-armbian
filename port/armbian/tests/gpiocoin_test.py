#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 The lmepisowifi Project — see AUTHORS
"""End-to-end test of gpiocoin in its test mode (no GPIO hardware needed).

A fake portal plays coin_result.sh; pulse events are fed through a FIFO with
CLOCK_MONOTONIC timestamps, the clock the real kernel events use."""
import hashlib, http.server, json, os, shutil, subprocess, sys, tempfile, threading, time, urllib.request, urllib.error

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), "..", "gpiocoin", "gpiocoin")
PSK, PORT, PPORT = "test-psk-1234", 18911, 18912
md5 = lambda s: hashlib.md5(s.encode()).hexdigest()
tmp = tempfile.mkdtemp(prefix="gpiocoin-test-")
fails = []

def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what)
    if not cond: fails.append(what)

# ── fake portal ──────────────────────────────────────────────────────────────
posts, portal_mode = [], {"mode": "ok"}
class Portal(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        posts.append({"src": self.client_address[0], "body": body, "path": self.path})
        m = portal_mode["mode"]
        if m == "ok": out = '{"ok":true,"minutes":5}'
        elif m == "fail_normal" and "recover=1" not in body: out = '{"error":"Session expired"}'
        elif m == "fail_normal": out = '{"ok":true,"minutes":5,"recovered":true}'
        else: out = '{"error":"Forbidden"}'
        self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out.encode())
srv = http.server.ThreadingHTTPServer(("127.0.0.1", PPORT), Portal)
threading.Thread(target=srv.serve_forever, daemon=True).start()

# ── daemon ───────────────────────────────────────────────────────────────────
os.mkdir(tmp + "/t"); os.mkfifo(tmp + "/t/events")
open(tmp + "/coin.env", "w").write('PORTAL_IP="127.0.0.1"\nPORTAL_PORT="%d"\n' % PPORT)
open(tmp + "/gpiocoin.conf", "w").write(
    'GPIO_COIN_PIN="PA7"\nGPIO_COIN_ACTIVE="low"\nGPIO_COIN_VALUE="1"\nGPIO_INHIBIT_PIN="PA8"\n'
    'GPIO_INHIBIT_ACTIVE="high"\nGPIO_COIN_PSK="%s"\nGPIO_COIN_PORT="%d"\nGPIO_COIN_TIMEOUT="30"\n' % (PSK, PORT))
log = open(tmp + "/daemon.log", "w")
proc = subprocess.Popen([BIN, "-c", tmp + "/gpiocoin.conf", "-e", tmp + "/coin.env", "-T", tmp + "/t"], stderr=log)
feed = os.open(tmp + "/t/events", os.O_WRONLY)

def get(path, expect_err=False):
    try:
        with urllib.request.urlopen("http://127.0.0.1:%d%s" % (PORT, path), timeout=3) as r: return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e: return e.code, json.loads(e.read())
def pulse(width_ms, level_low=True):
    """one pulse: line goes to the active level (0) and back"""
    t = time.monotonic_ns(); os.write(feed, b"%d 0\n" % t); time.sleep(width_ms / 1000)
    os.write(feed, b"%d 1\n" % time.monotonic_ns())
def inhibit(): return open(tmp + "/t/inhibit").read().strip()
def sidn(n): return ("%016x" % n)
def start(sid, timeout=30, mac="aa:bb:cc:dd:ee:ff", sig=None):
    return get("/start?sid=%s&sig=%s&timeout=%d&mac=%s" % (sid, sig or md5("%s:%s:start" % (PSK, sid)), timeout, mac))
def status(sid): return get("/status?sid=%s&sig=%s" % (sid, md5("%s:%s:poll" % (PSK, sid))))
def cancel(sid): return get("/cancel?sid=%s&sig=%s" % (sid, md5("%s:%s:cancel" % (PSK, sid))))
def wait_for(cond, secs):
    end = time.time() + secs
    while time.time() < end:
        if cond(): return True
        time.sleep(0.05)
    return cond()

try:
    time.sleep(0.5)
    check(proc.poll() is None, "daemon starts")
    check(inhibit() == "0", "acceptor blocked while idle")
    st, j = get("/version"); check(st == 200 and j["ok"] and j["fw"].startswith("gpio-"), "/version answers")

    # --- signatures / busy / resume ---
    s1 = sidn(0xabc1)
    st, j = start(s1, sig="0" * 32); check(st == 403 and j["error"] == "bad_sig", "start with a wrong signature is refused")
    st, j = get("/start?sid=zz&sig=x"); check(st == 400, "start with a malformed sid is refused")
    st, j = start(s1, timeout=30); check(st == 200 and j["ok"], "start accepted")
    check(inhibit() == "1", "acceptor opens for the session")
    st, j = start(s1); check(st == 200 and j.get("resumed"), "same sid resumes")
    st, j = start(sidn(0xabc2)); check(st == 409 and j["error"] == "busy", "second session is refused while busy")
    st, j = get("/status?sid=%s&sig=%s" % (s1, "1" * 32)); check(st == 403, "status with a wrong signature is refused")
    st, j = status(s1)
    check(st == 200 and j["ok"] and j["amount"] == 0 and j["sig"] == md5("%s:%s:0:status" % (PSK, s1)), "status: signed, amount 0")
    check(0 < j["remaining"] <= 30, "status: remaining counts down")

    # --- pulse rules ---
    pulse(30); time.sleep(0.12); pulse(30); time.sleep(0.12)         # 2 good coins
    pulse(2); time.sleep(0.05)                                         # piezo spike: too short
    pulse(300); time.sleep(0.05)                                       # stuck: too long
    time.sleep(0.1)
    st, j = status(s1)
    check(j["amount"] == 2, "2 valid pulses counted; spike and stuck pulse rejected (amount=%s)" % j["amount"])
    check(j["sig"] == md5("%s:%s:2:status" % (PSK, s1)), "status signature covers the amount")
    # debounce: the firmware measures trailing edge to trailing edge; two pulses <15 ms apart are one coin bouncing
    pulse(30); pulse(10); time.sleep(0.1)
    st, j = status(s1); check(j["amount"] == 3, "pulse <15 ms after the previous one is debounced (amount=%s)" % j["amount"])
    st, g = get("/gpio")
    check(g["accepted"] == 3 and g["rej_short"] == 1 and g["rej_long"] == 1 and g["rej_gap"] == 1, "/gpio counters: %s" % {k: g[k] for k in ("accepted", "rej_short", "rej_long", "rej_gap")})

    # --- cancel -> settle -> signed result ---
    st, j = cancel(s1); check(st == 200 and j["ok"], "cancel accepted")
    check(inhibit() == "0" or wait_for(lambda: inhibit() == "0", 1), "acceptor closes on cancel")
    check(wait_for(lambda: len(posts) >= 1, 3), "result POSTed after the 500 ms settle")
    p = posts[0]["body"]; kv = dict(x.split("=") for x in p.split("&"))
    check(kv["sid"] == s1 and kv["amount"] == "3" and kv["sig"] == md5("%s:%s:3:end" % (PSK, s1)), "result body is signed: " + p)
    check(posts[0]["src"] == "127.0.0.1" and posts[0]["path"] == "/cgi-bin/coin_result.sh", "result comes from 127.0.0.1 to coin_result.sh")
    st, j = status(s1); check(j.get("active") is False and j["amount"] == 0, "after the session: active:false, signed")
    st, j = cancel(s1); check(j.get("msg") == "already_ended", "cancel after the end is a no-op")

    # --- coin extends the window; timeout ends the session ---
    posts.clear(); s2 = sidn(0xabc3)
    st, j = start(s2, timeout=2); t0 = time.time()
    time.sleep(1.5); pulse(30)                                         # extends: window restarts at the coin
    for _ in range(3): time.sleep(0.5); status(s2)                     # keep polling (link alive) -> t0+3.0
    st, j = status(s2); check(j["ok"] and j["amount"] == 1, "a coin at 1.5 s keeps a 2 s session open past 2 s")
    check(wait_for(lambda: len(posts) >= 1, 4), "session ends by timeout and reports")
    check("amount=1&" in posts[0]["body"], "timeout result carries the coin")
    check(time.time() - t0 < 6.5, "timeout end came at about window-after-last-coin")

    # --- zero-coin session still reports (coin_result.sh handles the strike logic) ---
    posts.clear(); s3 = sidn(0xabc4); start(s3, timeout=5); cancel(s3)
    check(wait_for(lambda: len(posts) >= 1, 3) and "amount=0&" in posts[0]["body"], "empty session reports amount 0")

    # --- link loss: the countdown freezes, coins are kept ---
    posts.clear(); s4 = sidn(0xabc5); start(s4, timeout=8)
    time.sleep(10)                                                     # 8 s window, no polls: frozen from the 4 s mark, so still open at 10 s
    st, j = status(s4); check(j["ok"] and j.get("active") is not False, "no polls for >4 s: countdown paused, session still open")
    pulse(30); time.sleep(0.1); cancel(s4)
    check(wait_for(lambda: len(posts) >= 1, 3) and "amount=1&" in posts[0]["body"], "coin inserted during the pause is delivered")

    # --- result delivery: normal refused -> recovery grant ---
    wait_for(lambda: get("/gpio")[1]["queued_results"] == 0, 5)       # the previous result must be fully acknowledged first
    posts.clear(); portal_mode["mode"] = "fail_normal"
    s5 = sidn(0xabc6); start(s5, timeout=10); status(s5); pulse(30); time.sleep(0.1); pulse(30); time.sleep(0.1); cancel(s5)
    check(wait_for(lambda: len(posts) >= 1, 3), "normal result sent first")
    check(wait_for(lambda: len(posts) >= 2, 8), "refused normal result is followed by the recovery grant (after the 5 s retry)")
    rk = dict(x.split("=") for x in posts[-1]["body"].split("&"))
    check(rk.get("recover") == "1" and rk["mac"] == "aa:bb:cc:dd:ee:ff" and rk["amount"] == "2" and
          rk["sig"] == md5("%s:%s:2:aa:bb:cc:dd:ee:ff:recover" % (PSK, s5)), "recovery grant is signed over sid, amount and MAC")
    time.sleep(0.5); n = len(posts); time.sleep(6)
    check(len(posts) == n, "no further retries once the grant was accepted")
    portal_mode["mode"] = "ok"

    # --- test mode (wiring check) ---
    st, j = get("/test?on=1&sec=30"); check(st == 200 and inhibit() == "1", "test mode opens the acceptor without a session")
    pulse(30); time.sleep(0.1); st, g = get("/gpio"); check(g["test_pulses"] == 1 and g["test"] is True, "test mode counts pulses")
    st, j = start(sidn(0xabc7)); check(st == 200 and wait_for(lambda: True, 0), "a real session can start during test mode")
    cancel(sidn(0xabc7)); time.sleep(1)
    st, j = get("/test?on=0"); check(st == 200 and inhibit() == "0", "test mode off closes the acceptor")

    # --- misc endpoints ---
    st, j = get("/reboot"); check(st == 200 and j["ok"] is False, "/reboot is reported unsupported, not 404")
    st, j = get("/nonce"); check(st == 200 and len(j["nonce"]) == 16, "/nonce answers")
    st, j = get("/nope"); check(st == 404, "unknown path is 404")
finally:
    proc.terminate(); proc.wait(5); log.close()
    time.sleep(0.1)
    if fails:
        print("\n--- daemon log ---"); print(open(tmp + "/daemon.log").read())
    shutil.rmtree(tmp, ignore_errors=True)
print("\n%d failure(s)" % len(fails)); sys.exit(1 if fails else 0)
