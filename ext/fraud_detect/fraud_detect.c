#include "ruby.h"
#include <stdint.h>
#include <string.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <errno.h>
#include <signal.h>
#include <pthread.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>

#define MAX_NODES 64
#define TREE_DIM 4
#define MAX_MCC 10
#define BUF_SIZE 65536

static int      g_n_nodes = 0;
static int      g_feature[MAX_NODES];
static double   g_threshold[MAX_NODES];
static int      g_children_left[MAX_NODES];
static int      g_children_right[MAX_NODES];
static double   g_fraud_proba[MAX_NODES];
static double   g_avr;
static double   g_max_km;
static double   g_max_ma;
static int      g_loaded = 0;

static int      g_mcc_codes[MAX_MCC] = {4511, 5311, 5411, 5812, 5912, 5944, 5999, 7801, 7802, 7995};
static double   g_mcc_risk[MAX_MCC]  = {0.35, 0.25, 0.15, 0.30, 0.20, 0.45, 0.50, 0.80, 0.75, 0.85};

static inline double parse_number(const char **pp) {
    const char *s = *pp;
    int neg = 0;
    if (*s == '-') { neg = 1; s++; }
    double ip = 0;
    while (*s >= '0' && *s <= '9') {
        ip = ip * 10.0 + (*s - '0');
        s++;
    }
    if (*s == '.') {
        s++;
        double fr = 0, div = 1;
        while (*s >= '0' && *s <= '9') {
            fr = fr * 10.0 + (*s - '0');
            div *= 10.0;
            s++;
        }
        ip += fr / div;
    }
    *pp = s;
    return neg ? -ip : ip;
}

static inline void skip_value(const char **pp) {
    const char *s = *pp;
    switch (*s) {
        case '"':
            s++;
            while (*s && *s != '"') { if (*s == '\\') s++; s++; }
            if (*s) s++;
            break;
        case '{': {
            int d = 1; s++;
            while (*s && d > 0) {
                if (*s == '"') { s++; while (*s && *s != '"') { if (*s == '\\') s++; s++; } if (*s) s++; }
                else if (*s == '{') d++;
                else if (*s == '}') d--;
                if (d > 0) s++;
            }
            if (*s) s++;
            break;
        }
        case 't': s += 4; break;
        case 'f': s += 5; break;
        case 'n': s += 4; break;
        default:
            if (*s == '-') s++;
            while (*s && ((*s >= '0' && *s <= '9') || *s == '.' || *s == 'e' || *s == 'E')) s++;
            break;
    }
    *pp = s;
}

static inline double lookup_mcc(const char *s, size_t len) {
    int code = 0;
    for (size_t i = 0; i < len; i++) {
        if (s[i] >= '0' && s[i] <= '9')
            code = code * 10 + (s[i] - '0');
        else
            return 0.0;
    }
    int lo = 0, hi = MAX_MCC - 1;
    while (lo <= hi) {
        int mid = (lo + hi) / 2;
        if (g_mcc_codes[mid] == code) return g_mcc_risk[mid];
        if (code < g_mcc_codes[mid]) hi = mid - 1;
        else lo = mid + 1;
    }
    return 0.0;
}

static inline double clamp01(double v) {
    return v < 0.0 ? 0.0 : (v > 1.0 ? 1.0 : v);
}

static int score_body(const char *body, long len) {
    if (!body || len <= 0) return 50;

    const char *p = body;
    const char *end = body + len;

    double amount = 0, cust_avg = 0, km_val = 0, merch_avg = 0;
    int hour = -1;

    while (p < end && *p != '{') p++;
    if (p >= end) return 50;
    p++;

    int depth = 1;
    int ctx = 0;
    int ctx_stack[16];
    int ctx_sp = 0;

    while (p < end && depth > 0) {
        while (p < end && (*p <= ' ' || *p == ',')) p++;
        if (p >= end) break;

        if (*p == '}') {
            p++;
            depth--;
            if (ctx_sp > 0) ctx = ctx_stack[--ctx_sp];
            else ctx = 0;
            continue;
        }

        if (*p == '{') {
            p++;
            depth++;
            continue;
        }

        if (*p == '"') {
            p++;
            const char *ks = p;
            while (p < end && *p != '"') p++;
            if (p >= end) break;
            size_t klen = p - ks;
            p++;
            if (p >= end) break;

            while (p < end && *p != ':') p++;
            if (p >= end) break;
            p++;
            while (p < end && *p <= ' ') p++;
            if (p >= end) break;

            if (ctx == 0) {
                if (klen == 11 && memcmp(ks, "transaction", 11) == 0) {
                    ctx_stack[ctx_sp++] = ctx; ctx = 1;
                    continue;
                }
                if (klen == 8 && memcmp(ks, "customer", 8) == 0) {
                    ctx_stack[ctx_sp++] = ctx; ctx = 2;
                    continue;
                }
                if (klen == 8 && memcmp(ks, "merchant", 8) == 0) {
                    ctx_stack[ctx_sp++] = ctx; ctx = 3;
                    continue;
                }
                if (klen == 8 && memcmp(ks, "terminal", 8) == 0) {
                    ctx_stack[ctx_sp++] = ctx; ctx = 4;
                    continue;
                }
            }

            if (ctx == 1 && klen == 6 && memcmp(ks, "amount", 6) == 0) {
                amount = parse_number(&p);
                continue;
            }
            if (ctx == 1 && klen == 12 && memcmp(ks, "requested_at", 12) == 0) {
                if (*p == '"') {
                    p++;
                    if (p + 12 < end) {
                        int h0 = p[11];
                        int h1 = p[12];
                        if (h0 >= '0' && h0 <= '9' && h1 >= '0' && h1 <= '9')
                            hour = (h0 - '0') * 10 + (h1 - '0');
                    }
                    while (p < end && *p != '"') p++;
                    if (p < end) p++;
                }
                continue;
            }
            if (ctx == 2 && klen == 10 && memcmp(ks, "avg_amount", 10) == 0) {
                cust_avg = parse_number(&p);
                continue;
            }
            if (ctx == 3 && klen == 10 && memcmp(ks, "avg_amount", 10) == 0) {
                merch_avg = parse_number(&p);
                continue;
            }
            if (ctx == 4 && klen == 12 && memcmp(ks, "km_from_home", 12) == 0) {
                km_val = parse_number(&p);
                continue;
            }

            skip_value(&p);
        } else {
            p++;
        }
    }

    double v[TREE_DIM];
    if (cust_avg > 0) {
        double v0 = (amount / cust_avg) / g_avr;
        v[0] = v0 < 0 ? 0.0 : (v0 > 1.0 ? 1.0 : v0);
    } else {
        v[0] = 0.0;
    }
    v[1] = (hour >= 0 && hour <= 23) ? hour / 23.0 : 0.0;
    double v2 = km_val / g_max_km;
    v[2] = v2 < 0 ? 0.0 : (v2 > 1.0 ? 1.0 : v2);
    double v3 = merch_avg / g_max_ma;
    v[3] = v3 < 0 ? 0.0 : (v3 > 1.0 ? 1.0 : v3);

    int node = 0;
    while (node >= 0 && node < g_n_nodes) {
        int f = g_feature[node];
        if (f < 0) break;
        if (v[f] <= g_threshold[node])
            node = g_children_left[node];
        else
            node = g_children_right[node];
    }
    if (node < 0 || node >= g_n_nodes) node = 0;
    return (int)(g_fraud_proba[node] * 100 + 0.5);
}

// Read HTTP headers and body from socket fd.
// Returns body as a Ruby string, or nil on error.
static VALUE rb_read_http(VALUE self, VALUE rb_fd) {
    int fd = FIX2INT(rb_fd);
    char buf[BUF_SIZE];
    int off = 0;
    char *hdr_end = NULL;

    // Set socket to blocking mode (Ruby sockets are non-blocking by default)
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
    }

    // Read until headers are complete (\r\n\r\n)
    while (off < BUF_SIZE - 1) {
        int r;
        do {
            r = (int)read(fd, buf + off, BUF_SIZE - 1 - off);
        } while (r < 0 && errno == EINTR);
        if (r <= 0) break;
        off += r;
        buf[off] = '\0';
        hdr_end = strstr(buf, "\r\n\r\n");
        if (hdr_end) break;
    }

    if (!hdr_end) {
        if (off == 0) return Qnil;
        return rb_str_new(buf, off);
    }

    // Parse Content-Length (case-insensitive)
    int cl = 0;
    char *p = buf;
    while (p < hdr_end) {
        if ((*p == 'c' || *p == 'C') && (hdr_end - p) >= 16 &&
            (p[1] == 'o' || p[1] == 'O') &&
            (p[2] == 'n' || p[2] == 'N') &&
            (p[3] == 't' || p[3] == 'T') &&
            (p[4] == 'e' || p[4] == 'E') &&
            (p[5] == 'n' || p[5] == 'N') &&
            (p[6] == 't' || p[6] == 'T') &&
            p[7] == '-' &&
            (p[8] == 'l' || p[8] == 'L') &&
            (p[9] == 'e' || p[9] == 'E') &&
            (p[10] == 'n' || p[10] == 'N') &&
            (p[11] == 'g' || p[11] == 'G') &&
            (p[12] == 't' || p[12] == 'T') &&
            (p[13] == 'h' || p[13] == 'H') &&
            p[14] == ':' && p[15] == ' ') {
            const char *cs = p + 16;
            while (*cs >= '0' && *cs <= '9') {
                cl = cl * 10 + (*cs - '0');
                cs++;
            }
            break;
        }
        p++;
    }

    int body_start_off = (int)(hdr_end - buf) + 4;
    int in_buf = off - body_start_off;

    if (in_buf >= cl) {
        return rb_str_new(buf + body_start_off, cl);
    }

    // Need to read more body
    int need = cl - in_buf;
    if (need > BUF_SIZE - 1) need = BUF_SIZE - 1;
    int r = (int)read(fd, buf, need);
    if (r > 0) {
        return rb_str_new(buf + body_start_off, in_buf + (r > need ? need : r));
    }

    if (in_buf > 0) return rb_str_new(buf + body_start_off, in_buf);
    return rb_str_new("", 0);
}

// Write HTTP response with given body
static VALUE rb_write_resp(VALUE self, VALUE rb_fd, VALUE rb_body) {
    int fd = FIX2INT(rb_fd);
    Check_Type(rb_body, T_STRING);

    const char *body = RSTRING_PTR(rb_body);
    long blen = RSTRING_LEN(rb_body);

    char header[128];
    int hlen = snprintf(header, sizeof(header),
        "HTTP/1.1 200 OK\r\nContent-Length: %ld\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n",
        blen);

    // Block SIGPIPE for these writes
    sigset_t old_set, new_set;
    sigemptyset(&new_set);
    sigaddset(&new_set, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &new_set, &old_set);

    write(fd, header, hlen);
    write(fd, body, blen);

    pthread_sigmask(SIG_SETMASK, &old_set, NULL);
    return Qtrue;
}

static VALUE rb_load_model(
    VALUE self,
    VALUE rb_feature,
    VALUE rb_threshold,
    VALUE rb_children_left,
    VALUE rb_children_right,
    VALUE rb_fraud_proba,
    VALUE rb_avr,
    VALUE rb_max_km,
    VALUE rb_max_ma
) {
    Check_Type(rb_feature, T_ARRAY);
    Check_Type(rb_threshold, T_ARRAY);
    Check_Type(rb_children_left, T_ARRAY);
    Check_Type(rb_children_right, T_ARRAY);
    Check_Type(rb_fraud_proba, T_ARRAY);

    int n = (int)RARRAY_LEN(rb_feature);
    if (n > MAX_NODES) n = MAX_NODES;
    g_n_nodes = n;

    for (int i = 0; i < n; i++) {
        g_feature[i] = FIX2INT(rb_ary_entry(rb_feature, i));
        g_threshold[i] = NUM2DBL(rb_ary_entry(rb_threshold, i));
        g_children_left[i] = FIX2INT(rb_ary_entry(rb_children_left, i));
        g_children_right[i] = FIX2INT(rb_ary_entry(rb_children_right, i));
        g_fraud_proba[i] = NUM2DBL(rb_ary_entry(rb_fraud_proba, i));
    }

    g_avr = NUM2DBL(rb_avr);
    g_max_km = NUM2DBL(rb_max_km);
    g_max_ma = NUM2DBL(rb_max_ma);
    g_loaded = 1;

    return Qtrue;
}

static VALUE rb_score(VALUE self, VALUE rb_body) {
    Check_Type(rb_body, T_STRING);
    if (!g_loaded) return INT2FIX(50);

    const char *body = RSTRING_PTR(rb_body);
    long len = RSTRING_LEN(rb_body);

    return INT2FIX(score_body(body, len));
}

static VALUE rb_loaded(VALUE self) {
    return g_loaded ? Qtrue : Qfalse;
}

void Init_fraud_detect(void) {
    VALUE mod = rb_define_module("FraudDetect");
    rb_define_singleton_method(mod, "load_model", rb_load_model, 8);
    rb_define_singleton_method(mod, "score", rb_score, 1);
    rb_define_singleton_method(mod, "loaded?", rb_loaded, 0);
    rb_define_singleton_method(mod, "read_http", rb_read_http, 1);
    rb_define_singleton_method(mod, "write_resp", rb_write_resp, 2);
}
