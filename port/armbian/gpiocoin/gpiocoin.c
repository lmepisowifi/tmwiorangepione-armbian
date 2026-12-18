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
/*
 * gpiocoin — a coin acceptor wired straight to the board's GPIO header.
 *
 * It stands in for a NodeMCU: it counts the acceptor's pulses and answers the
 * hotspot's signed /start /status /cancel requests on 127.0.0.1, then POSTs the
 * signed result to coin_result.sh, exactly as hotspot/nodemcucodeholder (the
 * NodeMCU firmware) does. Everything behind that — queueing, rate tiers, the
 * coin bank, power-cut recovery — is the existing hotspot code, unchanged.
 * The rules below (pulse width window, debounce, 500 ms settle, per-coin window
 * extension, countdown pause while the portal is silent, result queue and
 * recovery grant) are the firmware's; read that file when changing any of them.
 *
 * Linux GPIO character device (uapi v2, kernel >= 5.10); no libgpiod needed.
 *
 *   gpiocoin [-c CONFIG] [-e COIN_CONFIG_ENV]        run
 *   gpiocoin -p PIN                                  print "chip line" for PIN (PA7, PG6, gpiochip0:7)
 *   gpiocoin -T DIR ...                              test mode (no GPIO; see below)
 *
 * Test mode: events are read from DIR/events as "<CLOCK_MONOTONIC ns> <0|1>" lines
 * (the level the line went to) and the inhibit output is written to DIR/inhibit.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/gpio.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define FW_VERSION "gpio-1.0.0"

/* ── MD5 (RFC 1321) — the protocol signs with md5(PSK:...) ─────────────────── */
typedef struct { uint32_t a, b, c, d; uint64_t len; uint8_t buf[64]; size_t n; } md5_t;
#define ROL(x, s) (((x) << (s)) | ((x) >> (32 - (s))))
static const uint32_t K5[64] = {
    0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,0xa8304613,0xfd469501,
    0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,0x6b901122,0xfd987193,0xa679438e,0x49b40821,
    0xf61e2562,0xc040b340,0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
    0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,0x676f02d9,0x8d2a4c8a,
    0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,
    0x289b7ec6,0xeaa127fa,0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
    0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,0xffeff47d,0x85845dd1,
    0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391 };
static const uint8_t R5[64] = {
    7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22, 5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
    4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23, 6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21 };

static void md5_block(md5_t *m, const uint8_t *p) {
    uint32_t w[16], a = m->a, b = m->b, c = m->c, d = m->d, f, t;
    for (int i = 0; i < 16; i++)
        w[i] = (uint32_t)p[i*4] | (uint32_t)p[i*4+1] << 8 | (uint32_t)p[i*4+2] << 16 | (uint32_t)p[i*4+3] << 24;
    for (int i = 0; i < 64; i++) {
        int g;
        if (i < 16)      { f = (b & c) | (~b & d); g = i; }
        else if (i < 32) { f = (d & b) | (~d & c); g = (5*i + 1) & 15; }
        else if (i < 48) { f = b ^ c ^ d;          g = (3*i + 5) & 15; }
        else             { f = c ^ (b | ~d);       g = (7*i) & 15; }
        t = d; d = c; c = b;
        b = b + ROL(a + f + K5[i] + w[g], R5[i]);
        a = t;
    }
    m->a += a; m->b += b; m->c += c; m->d += d;
}
static void md5_init(md5_t *m) { m->a = 0x67452301; m->b = 0xefcdab89; m->c = 0x98badcfe; m->d = 0x10325476; m->len = 0; m->n = 0; }
static void md5_add(md5_t *m, const void *data, size_t n) {
    const uint8_t *p = data;
    m->len += n;
    while (n--) { m->buf[m->n++] = *p++; if (m->n == 64) { md5_block(m, m->buf); m->n = 0; } }
}
static void md5_hex(const char *s, char out[33]) {
    md5_t m; md5_init(&m); md5_add(&m, s, strlen(s));
    uint64_t bits = m.len * 8; uint8_t pad = 0x80, z = 0;
    md5_add(&m, &pad, 1);
    while (m.n != 56) md5_add(&m, &z, 1);
    uint8_t lb[8]; for (int i = 0; i < 8; i++) lb[i] = (uint8_t)(bits >> (8*i));
    md5_add(&m, lb, 8);
    uint32_t v[4] = { m.a, m.b, m.c, m.d };
    for (int i = 0; i < 4; i++) for (int j = 0; j < 4; j++) sprintf(out + i*8 + j*2, "%02x", (v[i] >> (8*j)) & 0xff);
    out[32] = 0;
}

/* ── clock / log ───────────────────────────────────────────────────────────── */
static uint64_t now_ns(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (uint64_t)t.tv_sec * 1000000000ull + t.tv_nsec; }
static uint64_t now_ms(void) { return now_ns() / 1000000ull; }
static void logf_(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
#include <stdarg.h>
static void logf_(const char *fmt, ...) { va_list ap; va_start(ap, fmt); fputs("gpiocoin: ", stderr); vfprintf(stderr, fmt, ap); fputc('\n', stderr); va_end(ap); }

/* ── configuration (KEY="VALUE" lines, shell-sourceable; written by www2/sh/gpiocoin.sh) ── */
static struct {
    char coin_pin[32];  int active;          /* 0 low, 1 high, 2 auto */
    int bias;                                /* 0 auto, 1 up, 2 down, 3 none */
    int value; long min_us, max_us; int gap_ms;
    char inhibit_pin[32]; int inhibit_active;
    char psk[128]; int port; int timeout_sec;
    char portal_ip[64]; int portal_port;
} C = { "PA7", 0, 0, 1, 8000, 200000, 15, "", 1, "", 8081, 30, "10.0.0.1", 80 };

static void cfg_set(const char *k, const char *v) {
    if (!strcmp(k, "GPIO_COIN_PIN")) snprintf(C.coin_pin, sizeof C.coin_pin, "%s", v);
    else if (!strcmp(k, "GPIO_COIN_ACTIVE")) C.active = !strcmp(v, "high") ? 1 : !strcmp(v, "auto") ? 2 : 0;
    else if (!strcmp(k, "GPIO_COIN_BIAS")) C.bias = !strcmp(v, "up") ? 1 : !strcmp(v, "down") ? 2 : !strcmp(v, "none") ? 3 : 0;
    else if (!strcmp(k, "GPIO_COIN_VALUE")) C.value = atoi(v);
    else if (!strcmp(k, "GPIO_COIN_MIN_US")) C.min_us = atol(v);
    else if (!strcmp(k, "GPIO_COIN_MAX_US")) C.max_us = atol(v);
    else if (!strcmp(k, "GPIO_COIN_GAP_MS")) C.gap_ms = atoi(v);
    else if (!strcmp(k, "GPIO_INHIBIT_PIN")) snprintf(C.inhibit_pin, sizeof C.inhibit_pin, "%s", v);
    else if (!strcmp(k, "GPIO_INHIBIT_ACTIVE")) C.inhibit_active = !strcmp(v, "low") ? 0 : 1;
    else if (!strcmp(k, "GPIO_COIN_PSK")) snprintf(C.psk, sizeof C.psk, "%s", v);
    else if (!strcmp(k, "GPIO_COIN_PORT")) C.port = atoi(v);
    else if (!strcmp(k, "GPIO_COIN_TIMEOUT")) C.timeout_sec = atoi(v);
    else if (!strcmp(k, "GPIO_COIN_PORTAL_IP")) snprintf(C.portal_ip, sizeof C.portal_ip, "%s", v);
    else if (!strcmp(k, "GPIO_COIN_PORTAL_PORT")) C.portal_port = atoi(v);
}
/* Reads KEY="VALUE" / KEY=VALUE lines; calls set(key, value). Returns 0 if the file could be opened. */
static int read_env_file(const char *path, void (*set)(const char *, const char *)) {
    FILE *f = fopen(path, "r"); char line[512];
    if (!f) return -1;
    while (fgets(line, sizeof line, f)) {
        char *p = line, *eq, *e;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == '\n' || !*p) continue;
        if (!(eq = strchr(p, '='))) continue;
        *eq = 0; char *k = p, *v = eq + 1;
        e = v + strlen(v); while (e > v && (e[-1] == '\n' || e[-1] == '\r' || e[-1] == ' ')) *--e = 0;
        if (e - v >= 2 && ((v[0] == '"' && e[-1] == '"') || (v[0] == '\'' && e[-1] == '\''))) { v++; *--e = 0; }
        set(k, v);
    }
    fclose(f);
    return 0;
}

/* The portal's current address; coin_config.env is rewritten by the hotspot whenever it changes. */
static char COIN_ENV[256] = "/tmp/coin_config.env";
static char env_ip[64], env_port[16];
static void envcb(const char *k, const char *v) {
    if (!strcmp(k, "PORTAL_IP")) snprintf(env_ip, sizeof env_ip, "%s", v);
    else if (!strcmp(k, "PORTAL_PORT")) snprintf(env_port, sizeof env_port, "%s", v);
}
static void portal_addr(char *ip, size_t n, int *port) {
    env_ip[0] = env_port[0] = 0;
    read_env_file(COIN_ENV, envcb);
    snprintf(ip, n, "%s", env_ip[0] ? env_ip : C.portal_ip);
    *port = env_port[0] ? atoi(env_port) : C.portal_port;
    if (*port <= 0 || *port > 65535) *port = 80;
}

/* ── GPIO ──────────────────────────────────────────────────────────────────── */
static char TESTDIR[256] = "";            /* non-empty: test mode */
static int  test_fifo = -1;

struct line { int fd; };                  /* line request fd; -1 when unused */

/* "PA7" / "PG6" / "PL3" / "gpiochip1:12" -> chip device path + line offset. */
static int resolve_pin(const char *name, char *path, size_t pl, unsigned *off) {
    const char *want = NULL; unsigned bank = 0, n = 0;
    if (!strncmp(name, "gpiochip", 8)) {
        char *colon; long c = strtol(name + 8, &colon, 10);
        if (*colon != ':' || c < 0 || c > 63) return -1;
        n = (unsigned)strtoul(colon + 1, NULL, 10);
        snprintf(path, pl, "/dev/gpiochip%ld", c); *off = n; return 0;
    }
    if (name[0] != 'P' || !isupper((unsigned char)name[1]) || !isdigit((unsigned char)name[2])) return -1;
    bank = name[1] - 'A'; n = (unsigned)strtoul(name + 2, NULL, 10);
    if (name[1] >= 'A' && name[1] <= 'G') { want = "1c20800.pinctrl"; *off = bank * 32 + n; if (n > 31) return -1; }
    else if (name[1] == 'L') { want = "1f02c00.pinctrl"; *off = n; if (n > 31) return -1; }
    else return -1;
    if (TESTDIR[0]) { snprintf(path, pl, "%s", "/dev/null"); return 0; }
    for (int i = 0; i < 32; i++) {
        struct gpiochip_info info; char p[32]; int fd;
        snprintf(p, sizeof p, "/dev/gpiochip%d", i);
        if ((fd = open(p, O_RDONLY | O_CLOEXEC)) < 0) continue;
        memset(&info, 0, sizeof info);
        int ok = ioctl(fd, GPIO_GET_CHIPINFO_IOCTL, &info) == 0 && strstr(info.label, want);
        close(fd);
        if (ok) { snprintf(path, pl, "%s", p); return 0; }
    }
    /* Mainline sunxi always registers the main bank first. */
    if (name[1] != 'L') { snprintf(path, pl, "/dev/gpiochip0"); return 0; }
    return -1;
}

static int line_request(const char *pin, int output, int out_value, int bias, int edges, struct line *ln) {
    char path[64]; unsigned off; int cfd;
    ln->fd = -1;
    if (resolve_pin(pin, path, sizeof path, &off) < 0) { logf_("bad pin '%s'", pin); return -1; }
    if (TESTDIR[0]) return 0;
    if ((cfd = open(path, O_RDWR | O_CLOEXEC)) < 0) { logf_("%s: %s", path, strerror(errno)); return -1; }
    struct gpio_v2_line_request rq; memset(&rq, 0, sizeof rq);
    rq.offsets[0] = off; rq.num_lines = 1; rq.event_buffer_size = 256;
    snprintf(rq.consumer, sizeof rq.consumer, "lme-gpiocoin");
    uint64_t fl = output ? GPIO_V2_LINE_FLAG_OUTPUT : GPIO_V2_LINE_FLAG_INPUT;
    if (!output) {
        if (edges) fl |= GPIO_V2_LINE_FLAG_EDGE_RISING | GPIO_V2_LINE_FLAG_EDGE_FALLING;
        if (bias == 1) fl |= GPIO_V2_LINE_FLAG_BIAS_PULL_UP;
        else if (bias == 2) fl |= GPIO_V2_LINE_FLAG_BIAS_PULL_DOWN;
        else if (bias == 3) fl |= GPIO_V2_LINE_FLAG_BIAS_DISABLED;
    } else {
        rq.config.num_attrs = 1;
        rq.config.attrs[0].attr.id = GPIO_V2_LINE_ATTR_ID_OUTPUT_VALUES;
        rq.config.attrs[0].attr.values = out_value ? 1 : 0;
        rq.config.attrs[0].mask = 1;
    }
    rq.config.flags = fl;
    if (ioctl(cfd, GPIO_V2_GET_LINE_IOCTL, &rq) < 0) {
        logf_("%s line %u (%s): %s%s", path, off, pin, strerror(errno),
              (!output && errno == ENXIO) ? " (this pin has no interrupt: use a PA or PG pin)" : "");
        close(cfd); return -1;
    }
    close(cfd);
    ln->fd = rq.fd;
    fcntl(ln->fd, F_SETFL, fcntl(ln->fd, F_GETFL) | O_NONBLOCK);
    return 0;
}
static int line_get(struct line *ln, int fallback) {
    if (ln->fd < 0) return fallback;
    struct gpio_v2_line_values v = { 0, 1 };
    if (ioctl(ln->fd, GPIO_V2_LINE_GET_VALUES_IOCTL, &v) < 0) return fallback;
    return (int)(v.bits & 1);
}
static void line_set(struct line *ln, int v) {
    struct gpio_v2_line_values x = { v ? 1u : 0u, 1 };
    if (ln->fd >= 0) { ioctl(ln->fd, GPIO_V2_LINE_SET_VALUES_IOCTL, &x); }
}

/* ── state ─────────────────────────────────────────────────────────────────── */
static struct line coin_ln = { -1 }, inh_ln = { -1 };

static struct {
    volatile int active, finalizing, cancel_req, paused;
    char sid[17], mac[18];
    int pesos;
    uint64_t start_ms, timeout_ms, last_pulse_ms, last_poll_ms, pause_start_ms, last_loop_ms, last_heal_ms;
} S;

static struct {
    int cur_level, rest_level, active_level, in_progress; uint64_t fall_ns, last_edge_ms;
    unsigned long accepted, rej_short, rej_long, rej_gap, ignored_idle, valid_total, test_pulses;
    unsigned long last_width_us;
} P;

static int acceptor_on = 0;
static uint64_t test_until_ms = 0;
static volatile sig_atomic_t stop_flag = 0;

static void set_acceptor(int en) {
    int level = en ? C.inhibit_active : !C.inhibit_active;
    acceptor_on = en;
    if (TESTDIR[0]) {
        char p[300]; snprintf(p, sizeof p, "%s/inhibit", TESTDIR);
        FILE *f = fopen(p, "w"); if (f) { fprintf(f, "%d\n", en); fclose(f); }
        return;
    }
    line_set(&inh_ln, level);
}

/* ── pulse engine (mirror of onCoinPulse() in the NodeMCU firmware) ───────── */
static void on_edge(uint64_t ts_ns, int level) {
    uint64_t ts_ms = ts_ns / 1000000ull;
    P.last_edge_ms = ts_ms; P.cur_level = level;
    if (level == P.active_level) { P.fall_ns = ts_ns; P.in_progress = 1; return; }
    if (!P.in_progress) return;
    P.in_progress = 0;
    unsigned long width = (unsigned long)((ts_ns - P.fall_ns) / 1000ull);
    P.last_width_us = width;
    if ((long)width < C.min_us) { P.rej_short++; return; }     /* piezo spark / spike */
    if ((long)width > C.max_us) { P.rej_long++;  return; }     /* stuck line / noise */
    P.valid_total++;
    if (!S.active) { if (acceptor_on) P.test_pulses++; else P.ignored_idle++; return; }
    if (ts_ms - S.last_pulse_ms < (uint64_t)C.gap_ms) { P.rej_gap++; return; }
    S.last_pulse_ms = ts_ms;
    S.pesos += C.value;
    S.start_ms = ts_ms;            /* each valid coin extends the window */
    P.accepted++;
}

static void drain_events(void) {
    if (TESTDIR[0]) {
        static char buf[4096]; static size_t have = 0; ssize_t n;
        if (test_fifo < 0) return;
        while ((n = read(test_fifo, buf + have, sizeof buf - have - 1)) > 0) {
            have += n; buf[have] = 0;
            char *nl, *p = buf;
            while ((nl = strchr(p, '\n'))) {
                *nl = 0; unsigned long long ns; int lv;
                if (sscanf(p, "%llu %d", &ns, &lv) == 2) on_edge(ns, lv ? 1 : 0);
                p = nl + 1;
            }
            have -= (size_t)(p - buf); memmove(buf, p, have);
        }
        return;
    }
    if (coin_ln.fd < 0) return;
    struct gpio_v2_line_event ev[16]; ssize_t n;
    while ((n = read(coin_ln.fd, ev, sizeof ev)) > 0)
        for (size_t i = 0; i < (size_t)n / sizeof ev[0]; i++)
            on_edge(ev[i].timestamp_ns, ev[i].id == GPIO_V2_LINE_EVENT_RISING_EDGE);
}

/* ── result queue (mirror of endSession()/post_result()) ───────────────────── */
#define RQ_LEN 4
#define NORMAL_TRIES 3
#define FAST_TRIES 6
#define RESULT_MAX_AGE_MS (10ull * 60 * 1000)
struct pending { char body[160], recover[224]; unsigned tries; int coins; uint64_t queued_ms; };
static struct pending RQ[RQ_LEN]; static int rq_n = 0; static uint64_t last_try_ms = 0;
static void rq_pop(void) { if (rq_n > 0) { memmove(&RQ[0], &RQ[1], sizeof(RQ[0]) * (rq_n - 1)); rq_n--; } }

/* One POST to coin_result.sh. 0 = no usable answer, 1 = delivered, 2 = refused (may clear), 3 = refused for good. */
static int http_post_result(const char *body) {
    char ip[64], resp[2048]; int port, fd, n = 0, got;
    portal_addr(ip, sizeof ip, &port);
    struct sockaddr_in dst = { .sin_family = AF_INET, .sin_port = htons(port) };
    if (inet_pton(AF_INET, ip, &dst.sin_addr) != 1) return 0;
    if ((fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0)) < 0) return 0;
    struct timeval tv = { 1, 500000 };
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    /* Come from 127.0.0.1: coin_result.sh identifies a coin slot by its source address. */
    struct sockaddr_in src = { .sin_family = AF_INET }; inet_pton(AF_INET, "127.0.0.1", &src.sin_addr);
    if (bind(fd, (struct sockaddr *)&src, sizeof src) < 0 || connect(fd, (struct sockaddr *)&dst, sizeof dst) < 0) { close(fd); return 0; }
    char req[640];
    int rl = snprintf(req, sizeof req, "POST /cgi-bin/coin_result.sh HTTP/1.0\r\nHost: %s:%d\r\n"
        "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n%s",
        ip, port, strlen(body), body);
    if (write(fd, req, rl) != rl) { close(fd); return 0; }
    while (n < (int)sizeof resp - 1 && (got = read(fd, resp + n, sizeof resp - 1 - n)) > 0) n += got;
    close(fd); resp[n] = 0;
    if (strstr(resp, "\"ok\":true")) return 1;
    if (strstr(resp, "\"error\"") || strstr(resp, "\"ok\":false")) {
        static const char *fin[] = { "Bad sig", "Invalid sid", "Invalid amount", "Invalid mac", "Missing params", "Session expired", "Session not found" };
        for (size_t i = 0; i < sizeof fin / sizeof *fin; i++) if (strstr(resp, fin[i])) return 3;
        return 2;
    }
    return 0;
}

static void post_result(void) {
    if (rq_n == 0) return;
    struct pending *r = &RQ[0];
    int use_rec = r->recover[0] && r->tries >= NORMAL_TRIES;
    if (r->tries < 255) r->tries++;
    last_try_ms = now_ms();
    int rc = http_post_result(use_rec ? r->recover : r->body);
    if (rc == 1) { logf_("result delivered (%s)", use_rec ? "recovery grant" : "normal"); rq_pop(); }
    else if (rc >= 2) {
        if (!use_rec && r->recover[0]) r->tries = NORMAL_TRIES;      /* go straight to the recovery grant */
        else if (rc == 3 || !r->coins) { logf_("result dropped (refused for good)"); rq_pop(); }
    }
}

static void end_session(void) {
    set_acceptor(0);
    S.active = S.finalizing = S.paused = 0; S.start_ms = 0;
    int amount = S.pesos; S.pesos = 0;
    if (rq_n >= RQ_LEN) rq_pop();
    struct pending *e = &RQ[rq_n]; memset(e, 0, sizeof *e);
    e->queued_ms = now_ms(); e->coins = amount > 0;
    char plain[400], sig[33];
    snprintf(plain, sizeof plain, "%s:%s:%d:end", C.psk, S.sid, amount); md5_hex(plain, sig);
    snprintf(e->body, sizeof e->body, "sid=%s&amount=%d&sig=%s", S.sid, amount, sig);
    if (amount > 0 && S.mac[0]) {
        snprintf(plain, sizeof plain, "%s:%s:%d:%s:recover", C.psk, S.sid, amount, S.mac); md5_hex(plain, sig);
        snprintf(e->recover, sizeof e->recover, "sid=%s&amount=%d&sig=%s&recover=1&mac=%s", S.sid, amount, sig, S.mac);
    }
    rq_n++;
    logf_("session %s ended: P%d", S.sid, amount);
    S.sid[0] = S.mac[0] = 0;
    post_result();
}

#define LINK_STALE_MS 4000ull
#define MAX_PAUSE_MS (5ull * 60 * 1000)
static void tick(void) {
    uint64_t now = now_ms();
    /* idle: learn the resting level of an auto-polarity acceptor, expire test mode */
    if (C.active == 2 && !P.in_progress && now - P.last_edge_ms >= 1000) { P.rest_level = P.cur_level; P.active_level = !P.rest_level; }
    if (test_until_ms && now >= test_until_ms) { test_until_ms = 0; if (!S.active) set_acceptor(0); }
    /* anti-EMI: re-assert the enable line once a second while a session is open */
    if (S.active && !S.finalizing && now - S.last_heal_ms > 1000) { S.last_heal_ms = now; set_acceptor(1); }
    /* link-loss countdown pause */
    if (S.active && !S.finalizing) {
        int stale = now - S.last_poll_ms > LINK_STALE_MS;
        if (stale && !S.paused) { S.paused = 1; S.pause_start_ms = now; }
        if (S.paused) {
            if (S.last_loop_ms) S.start_ms += now - S.last_loop_ms;
            if (now - S.pause_start_ms >= MAX_PAUSE_MS) { S.paused = 0; S.finalizing = 1; set_acceptor(0); }
        }
    }
    S.last_loop_ms = now;
    /* phase 1: Done/Cancel or the window ran out */
    if (S.active && !S.finalizing && (S.cancel_req || now - S.start_ms >= S.timeout_ms)) { S.finalizing = 1; set_acceptor(0); }
    /* phase 2: 500 ms of silence = the coin has passed */
    if (S.active && S.finalizing && now - S.last_pulse_ms > 500) { S.cancel_req = 0; S.finalizing = 0; end_session(); now = now_ms(); }
    /* `now` is re-read after end_session(): it stamps the queued result and the try with a later clock, and an unsigned
     * `now - stamp` on the older value wrapped around, so a result queued in the same millisecond tick was dropped as "expired". */
    if (rq_n > 0) {
        if (now > RQ[0].queued_ms && now - RQ[0].queued_ms > RESULT_MAX_AGE_MS) { logf_("result expired"); rq_pop(); }
        else if (now - last_try_ms > (RQ[0].tries < FAST_TRIES ? 5000ull : 20000ull)) post_result();
    }
}

/* ── HTTP (127.0.0.1 only) ─────────────────────────────────────────────────── */
static void urldecode(char *s) {
    char *o = s;
    for (; *s; s++) {
        if (*s == '%' && isxdigit((unsigned char)s[1]) && isxdigit((unsigned char)s[2])) { char h[3] = { s[1], s[2], 0 }; *o++ = (char)strtol(h, NULL, 16); s += 2; }
        else if (*s == '+') *o++ = ' ';
        else *o++ = *s;
    }
    *o = 0;
}
static int qs_get(const char *q, const char *key, char *out, size_t n) {
    size_t kl = strlen(key); out[0] = 0;
    while (q && *q) {
        if (!strncmp(q, key, kl) && q[kl] == '=') {
            const char *v = q + kl + 1; size_t l = strcspn(v, "&");
            if (l >= n) l = n - 1;
            memcpy(out, v, l); out[l] = 0; urldecode(out); return 1;
        }
        q = strchr(q, '&'); if (q) q++;
    }
    return 0;
}
static int sig_ok(const char *got, const char *fmt_tail, const char *sid, int amount, int with_amount) {
    char plain[400], want[33];
    if (with_amount) snprintf(plain, sizeof plain, "%s:%s:%d:%s", C.psk, sid, amount, fmt_tail);
    else snprintf(plain, sizeof plain, "%s:%s:%s", C.psk, sid, fmt_tail);
    md5_hex(plain, want);
    unsigned char d = 0; size_t l = strlen(got);
    if (l != 32) return 0;
    for (int i = 0; i < 32; i++) d |= (unsigned char)(got[i] ^ want[i]);
    return d == 0;
}
static int sid_shape(const char *s) {
    if (strlen(s) != 16) return 0;
    for (int i = 0; i < 16; i++) if (!((s[i] >= '0' && s[i] <= '9') || (s[i] >= 'a' && s[i] <= 'f'))) return 0;
    return 1;
}
static void reply(int fd, int code, const char *json) {
    char h[256]; const char *txt = code == 200 ? "OK" : code == 400 ? "Bad Request" : code == 403 ? "Forbidden" : code == 409 ? "Conflict" : "Not Found";
    int hl = snprintf(h, sizeof h, "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n", code, txt, strlen(json));
    if (write(fd, h, hl) < 0) return;
    if (write(fd, json, strlen(json)) < 0) return;
}

static void h_start(int fd, const char *q) {
    char sid[64], sig[64], to[16], mac[64];
    qs_get(q, "sid", sid, sizeof sid); qs_get(q, "sig", sig, sizeof sig); qs_get(q, "timeout", to, sizeof to); qs_get(q, "mac", mac, sizeof mac);
    if (S.active && !strcmp(sid, S.sid)) { reply(fd, 200, "{\"ok\":true,\"resumed\":true}"); return; }
    if (S.active) { reply(fd, 409, "{\"ok\":false,\"error\":\"busy\"}"); return; }
    if (!sid_shape(sid)) { reply(fd, 400, "{\"ok\":false,\"error\":\"bad_sid\"}"); return; }
    if (!sig_ok(sig, "start", sid, 0, 0)) { logf_("start refused: bad signature (PSK differs from the node's)"); reply(fd, 403, "{\"ok\":false,\"error\":\"bad_sig\"}"); return; }
    snprintf(S.sid, sizeof S.sid, "%s", sid);
    S.mac[0] = 0;
    if (strlen(mac) == 17) { int ok = 1; for (int i = 0; i < 17; i++) { char c = mac[i]; if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || c == ':')) ok = 0; } if (ok) snprintf(S.mac, sizeof S.mac, "%s", mac); }
    uint64_t now = now_ms();
    S.pesos = 0; S.finalizing = 0; S.cancel_req = 0; S.paused = 0;
    S.start_ms = now; S.last_poll_ms = now; S.last_loop_ms = now; S.last_heal_ms = now;
    S.last_pulse_ms = now - 1000;    /* back-dated: the first coin is never debounced against session start */
    S.timeout_ms = (to[0] ? (uint64_t)atoi(to) : (uint64_t)C.timeout_sec) * 1000ull;
    P.in_progress = 0;
    test_until_ms = 0;
    S.active = 1;
    set_acceptor(1);
    logf_("session %s started (timeout %llus)", S.sid, (unsigned long long)(S.timeout_ms / 1000));
    reply(fd, 200, "{\"ok\":true}");
}
static void h_cancel(int fd, const char *q) {
    char sid[64], sig[64];
    qs_get(q, "sid", sid, sizeof sid); qs_get(q, "sig", sig, sizeof sig);
    if (!S.active || strcmp(sid, S.sid)) { reply(fd, 200, "{\"ok\":true,\"msg\":\"already_ended\"}"); return; }
    if (!sig_ok(sig, "cancel", sid, 0, 0)) { reply(fd, 403, "{\"ok\":false,\"error\":\"bad_sig\"}"); return; }
    S.cancel_req = 1;
    reply(fd, 200, "{\"ok\":true}");
}
static void h_status(int fd, const char *q) {
    char sid[64], sig[64], out[200], sg[33], plain[400];
    qs_get(q, "sid", sid, sizeof sid); qs_get(q, "sig", sig, sizeof sig);
    if (!sid_shape(sid)) { reply(fd, 400, "{\"ok\":false,\"error\":\"bad_sid\"}"); return; }
    if (!S.active || strcmp(sid, S.sid)) {
        snprintf(plain, sizeof plain, "%s:%s:0:status", C.psk, sid); md5_hex(plain, sg);
        snprintf(out, sizeof out, "{\"ok\":false,\"active\":false,\"amount\":0,\"sig\":\"%s\"}", sg);
        reply(fd, 200, out); return;
    }
    if (!sig_ok(sig, "poll", sid, 0, 0)) { reply(fd, 403, "{\"ok\":false,\"error\":\"bad_sig\"}"); return; }
    S.last_poll_ms = now_ms(); S.paused = 0;
    int amt = S.pesos;
    long rem = (long)S.timeout_ms - (long)(now_ms() - S.start_ms); if (rem < 0) rem = 0;
    snprintf(plain, sizeof plain, "%s:%s:%d:status", C.psk, sid, amt); md5_hex(plain, sg);
    snprintf(out, sizeof out, "{\"ok\":true,\"amount\":%d,\"remaining\":%ld,\"sig\":\"%s\"}", amt, rem / 1000, sg);
    reply(fd, 200, out);
}
static void h_gpio(int fd) {
    char out[700];
    snprintf(out, sizeof out,
        "{\"ok\":true,\"fw\":\"" FW_VERSION "\",\"pin\":\"%s\",\"level\":%d,\"active_level\":%d,\"in_pulse\":%d,"
        "\"session\":%s,\"pesos\":%d,\"inhibit\":%s,\"inhibit_pin\":\"%s\",\"test\":%s,"
        "\"accepted\":%lu,\"valid_total\":%lu,\"test_pulses\":%lu,\"rej_short\":%lu,\"rej_long\":%lu,\"rej_gap\":%lu,\"ignored_idle\":%lu,"
        "\"last_width_us\":%lu,\"queued_results\":%d}",
        C.coin_pin, P.cur_level, P.active_level, P.in_progress, S.active ? "true" : "false", S.pesos,
        acceptor_on ? "true" : "false", C.inhibit_pin, test_until_ms ? "true" : "false",
        P.accepted, P.valid_total, P.test_pulses, P.rej_short, P.rej_long, P.rej_gap, P.ignored_idle, P.last_width_us, rq_n);
    reply(fd, 200, out);
}
static void h_test(int fd, const char *q) {
    char on[8], sec[8];
    qs_get(q, "on", on, sizeof on); qs_get(q, "sec", sec, sizeof sec);
    if (S.active) { reply(fd, 409, "{\"ok\":false,\"error\":\"busy\"}"); return; }
    if (!strcmp(on, "1")) {
        int s = atoi(sec); if (s < 5 || s > 300) s = 60;
        test_until_ms = now_ms() + (uint64_t)s * 1000; P.test_pulses = 0; set_acceptor(1);
    } else { test_until_ms = 0; set_acceptor(0); }
    reply(fd, 200, "{\"ok\":true}");
}
static void handle_conn(int cfd) {
    char buf[2048]; int n = 0, got;
    struct timeval tv = { 0, 300000 };
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv); setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    /* Read the whole header block: closing with unread request bytes would RST the connection and the client could lose the reply. */
    while (n < (int)sizeof buf - 1 && (got = read(cfd, buf + n, sizeof buf - 1 - n)) > 0) { n += got; buf[n] = 0; if (strstr(buf, "\r\n\r\n") || strstr(buf, "\n\n")) break; }
    buf[n > 0 ? n : 0] = 0;
    if (n <= 0 || strncmp(buf, "GET ", 4)) { reply(cfd, 400, "{\"ok\":false,\"error\":\"bad_request\"}"); return; }
    char *path = buf + 4, *sp = strpbrk(path, " \r\n"); if (sp) *sp = 0;
    char *q = strchr(path, '?'); if (q) *q++ = 0; else q = path + strlen(path);
    if (!strcmp(path, "/start")) h_start(cfd, q);
    else if (!strcmp(path, "/status")) h_status(cfd, q);
    else if (!strcmp(path, "/cancel")) h_cancel(cfd, q);
    else if (!strcmp(path, "/gpio")) h_gpio(cfd);
    else if (!strcmp(path, "/test")) h_test(cfd, q);
    else if (!strcmp(path, "/version")) reply(cfd, 200, "{\"ok\":true,\"fw\":\"" FW_VERSION "\",\"cpu_mhz\":0}");
    else if (!strcmp(path, "/nonce")) {
        unsigned char r[8]; char nb[40]; int rf = open("/dev/urandom", O_RDONLY);
        if (rf < 0 || read(rf, r, 8) != 8) memset(r, 0, 8);
        if (rf >= 0) close(rf);
        snprintf(nb, sizeof nb, "{\"ok\":true,\"nonce\":\"%02x%02x%02x%02x%02x%02x%02x%02x\"}", r[0], r[1], r[2], r[3], r[4], r[5], r[6], r[7]);
        reply(cfd, 200, nb);
    }
    else if (!strcmp(path, "/reset") || !strcmp(path, "/setwifi") || !strcmp(path, "/update") || !strcmp(path, "/setfreq") || !strcmp(path, "/reboot"))
        reply(cfd, 200, "{\"ok\":false,\"error\":\"unsupported\"}");
    else reply(cfd, 404, "{\"ok\":false,\"error\":\"not_found\"}");
}

/* ── main ──────────────────────────────────────────────────────────────────── */
static void on_sig(int s) { (void)s; stop_flag = 1; }

int main(int argc, char **argv) {
    const char *cfgpath = "/lmepisowifi/port/gpiocoin.conf"; const char *probe = NULL; int opt;
    while ((opt = getopt(argc, argv, "c:e:p:T:")) != -1) {
        switch (opt) {
        case 'c': cfgpath = optarg; break;
        case 'e': snprintf(COIN_ENV, sizeof COIN_ENV, "%s", optarg); break;
        case 'p': probe = optarg; break;
        case 'T': snprintf(TESTDIR, sizeof TESTDIR, "%s", optarg); break;
        default: fprintf(stderr, "usage: gpiocoin [-c CONFIG] [-e COIN_ENV] [-p PIN] [-T TESTDIR]\n"); return 2;
        }
    }
    if (probe) {
        char path[64]; unsigned off;
        if (resolve_pin(probe, path, sizeof path, &off) < 0) { fprintf(stderr, "bad pin\n"); return 1; }
        printf("%s %u\n", path, off); return 0;
    }
    if (read_env_file(cfgpath, cfg_set) < 0) { logf_("cannot read %s", cfgpath); return 1; }
    if (!C.psk[0] || strlen(C.psk) < 8) { logf_("GPIO_COIN_PSK missing or too short"); return 1; }
    if (C.value < 1 || C.value > 1000 || C.min_us < 100 || C.max_us <= C.min_us || C.gap_ms < 0 || C.port < 1 || C.port > 65535) { logf_("bad numeric setting in %s", cfgpath); return 1; }
    if (C.timeout_sec < 5) C.timeout_sec = 30;

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa = { .sa_handler = on_sig }; sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL);

    if (TESTDIR[0]) {
        char p[300]; snprintf(p, sizeof p, "%s/events", TESTDIR);
        test_fifo = open(p, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (test_fifo < 0) { logf_("test mode: cannot open %s", p); return 1; }
    }
    int bias = C.bias;
    if (bias == 0) bias = (C.active == 1) ? 2 : 1;             /* auto: hold the line at its resting level */
    /* Output (inhibit) first, in the blocked state, so the acceptor never opens by accident. */
    if (C.inhibit_pin[0]) {
        if (line_request(C.inhibit_pin, 1, !C.inhibit_active, 0, 0, &inh_ln) < 0) return 1;
    }
    set_acceptor(0);
    if (line_request(C.coin_pin, 0, 0, bias, 1, &coin_ln) < 0) return 1;
    P.cur_level = line_get(&coin_ln, C.active == 1 ? 0 : 1);
    P.rest_level = C.active == 2 ? P.cur_level : (C.active == 1 ? 0 : 1);
    P.active_level = !P.rest_level;
    P.last_edge_ms = now_ms();

    int ls = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0), one = 1;
    setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(C.port) }; inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
    if (bind(ls, (struct sockaddr *)&a, sizeof a) < 0 || listen(ls, 8) < 0) { logf_("127.0.0.1:%d: %s", C.port, strerror(errno)); return 1; }
    logf_("%s up: coin pin %s (%s, %.0f..%.0f ms), inhibit %s, listening on 127.0.0.1:%d",
          FW_VERSION, C.coin_pin, C.active == 2 ? "auto" : C.active ? "active high" : "active low", C.min_us / 1000.0, C.max_us / 1000.0,
          C.inhibit_pin[0] ? C.inhibit_pin : "none", C.port);

    while (!stop_flag) {
        struct pollfd pf[3]; int np = 0, ie = -1;
        pf[np].fd = ls; pf[np].events = POLLIN; np++;
        int evfd = TESTDIR[0] ? test_fifo : coin_ln.fd;
        if (evfd >= 0) { ie = np; pf[np].fd = evfd; pf[np].events = POLLIN; np++; }
        int tmo = S.active ? 10 : (rq_n ? 200 : 100);
        if (TESTDIR[0]) tmo = 5;
        int r = poll(pf, np, tmo);
        if (r < 0 && errno != EINTR) break;
        drain_events();                       /* always: test-mode FIFOs report no POLLIN reliably, and it is cheap */
        (void)ie;
        if (r > 0 && (pf[0].revents & POLLIN)) {
            int c = accept4(ls, NULL, NULL, SOCK_CLOEXEC);
            if (c >= 0) { handle_conn(c); shutdown(c, SHUT_WR); close(c); }
        }
        drain_events();
        tick();
    }
    set_acceptor(0);
    logf_("stopping");
    return 0;
}
