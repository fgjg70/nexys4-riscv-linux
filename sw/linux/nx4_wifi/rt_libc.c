/* ============================================================================
 * sw/linux/nx4_wifi/rt_libc.c
 * Global freestanding libc primitives (needed by BearSSL + nx4_wifi) and entry
 * ============================================================================ */
#include "rt_syscalls.h"

void *memcpy(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    while (n--) *d++ = *s++;
    return dst;
}

void *memmove(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    if (d < s) {
        while (n--) *d++ = *s++;
    } else if (d > s) {
        d += n;
        s += n;
        while (n--) *--d = *--s;
    }
    return dst;
}

void *memset(void *dst, int c, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    uint8_t v = (uint8_t)c;
    while (n--) *d++ = v;
    return dst;
}

int memcmp(const void *a, const void *b, size_t n) {
    const uint8_t *pa = (const uint8_t *)a;
    const uint8_t *pb = (const uint8_t *)b;
    while (n--) {
        if (*pa != *pb) return (int)*pa - (int)*pb;
        pa++;
        pb++;
    }
    return 0;
}

size_t strlen(const char *s) {
    size_t n = 0;
    while (s && s[n]) n++;
    return n;
}

int strcmp(const char *a, const char *b) {
    while (*a && (*a == *b)) { a++; b++; }
    return (int)(uint8_t)*a - (int)(uint8_t)*b;
}

int strncmp(const char *a, const char *b, size_t n) {
    while (n && *a && (*a == *b)) { a++; b++; n--; }
    return n ? ((int)(uint8_t)*a - (int)(uint8_t)*b) : 0;
}

char *strchr(const char *s, int c) {
    while (s && *s) {
        if (*s == (char)c) return (char *)s;
        s++;
    }
    return (c == 0 && s) ? (char *)s : NULL;
}

const char *rt_strstr(const char *hay, const char *needle) {
    if (!hay || !needle) return NULL;
    size_t nlen = strlen(needle);
    if (nlen == 0) return hay;
    for (; *hay; hay++) {
        if (*hay == *needle && strncmp(hay, needle, nlen) == 0) return hay;
    }
    return NULL;
}

static void _emit(char *buf, size_t sz, size_t *pos, char c) {
    if (*pos + 1 < sz) buf[*pos] = c;
    (*pos)++;
}

int rt_vsnprintf(char *buf, size_t sz, const char *fmt, va_list ap) {
    size_t pos = 0;
    if (!buf || sz == 0) return 0;
    for (const char *p = fmt; *p; p++) {
        if (*p != '%') {
            _emit(buf, sz, &pos, *p);
            continue;
        }
        p++;
        char pad = ' ';
        int width = 0, prec = -1;
        if (*p == '0') { pad = '0'; p++; }
        while (*p >= '0' && *p <= '9') { width = width * 10 + (*p - '0'); p++; }
        if (*p == '.') {
            p++;
            prec = 0;
            if (*p == '*') { prec = va_arg(ap, int); p++; }
            else { while (*p >= '0' && *p <= '9') { prec = prec * 10 + (*p - '0'); p++; } }
        }
        if (*p == 'l' || *p == 'z') p++;
        if (*p == '%') {
            _emit(buf, sz, &pos, '%');
        } else if (*p == 's') {
            const char *s = va_arg(ap, const char *);
            if (!s) s = "(null)";
            int len = 0;
            while (s[len] && (prec < 0 || len < prec)) len++;
            for (int i = len; i < width; i++) _emit(buf, sz, &pos, ' ');
            for (int i = 0; i < len; i++) _emit(buf, sz, &pos, s[i]);
        } else if (*p == 'd' || *p == 'u' || *p == 'x' || *p == 'X') {
            char tmp[24];
            int n = 0, neg = 0;
            uint32_t v = 0;
            unsigned base = (*p == 'x' || *p == 'X') ? 16u : 10u;
            const char *digs = (*p == 'X') ? "0123456789ABCDEF" : "0123456789abcdef";
            if (*p == 'd') {
                int sv = va_arg(ap, int);
                if (sv < 0) { neg = 1; v = (uint32_t)(-(sv + 1)) + 1u; }
                else v = (uint32_t)sv;
            } else {
                v = va_arg(ap, uint32_t);
            }
            if (v == 0) tmp[n++] = '0';
            while (v > 0 && n < 20) { tmp[n++] = digs[v % base]; v /= base; }
            if (neg) tmp[n++] = '-';
            for (int i = n; i < width; i++) _emit(buf, sz, &pos, pad);
            while (n > 0) _emit(buf, sz, &pos, tmp[--n]);
        } else if (*p == 'c') {
            _emit(buf, sz, &pos, (char)va_arg(ap, int));
        }
    }
    buf[(pos < sz) ? pos : (sz - 1)] = '\0';
    return (int)pos;
}

int rt_snprintf(char *buf, size_t sz, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int r = rt_vsnprintf(buf, sz, fmt, ap);
    va_end(ap);
    return r;
}

int rt_fdprintf(int fd, const char *fmt, ...) {
    char tmp[1024];
    va_list ap;
    va_start(ap, fmt);
    int r = rt_vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    size_t n = (r < 0) ? 0 : ((size_t)r < sizeof(tmp) ? (size_t)r : sizeof(tmp) - 1);
    rt_write_all(fd, tmp, n);
    return r;
}

/* Called by start.S (_start) */
int _nx4_rt_start(int argc, char **argv, char **envp) {
    (void)envp;
    return main(argc, argv);
}
