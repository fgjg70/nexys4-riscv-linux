/* ============================================================================
 * sw/linux/nx4_cc/rt_lib.c — Compact RV32IMA Linux Runtime Embedded in nx4cc
 * ----------------------------------------------------------------------------
 * Compiled once with riscv-none-elf-gcc to a fixed-address blob @ 0x00010080
 * so binaries compiled ON THE FPGA by /usr/bin/cc get zero-dependency printf,
 * msleep/usleep, LED, 7-Seg, SW/BTN, 800x600 VGA framebuffer, and rdcycle!
 * ============================================================================ */
typedef unsigned char  u8;
typedef unsigned short u16;
typedef unsigned int   u32;

static long sc6(long n, long x0, long x1, long x2, long x3, long x4, long x5) {
    register long a0 __asm__("a0") = x0;
    register long a1 __asm__("a1") = x1;
    register long a2 __asm__("a2") = x2;
    register long a3 __asm__("a3") = x3;
    register long a4 __asm__("a4") = x4;
    register long a5 __asm__("a5") = x5;
    register long a7 __asm__("a7") = n;
    __asm__ volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3),
                     "r"(a4), "r"(a5), "r"(a7) : "memory");
    return a0;
}

static void write_all(const char *s, int n) {
    int off = 0;
    while (off < n) {
        long r = sc6(64, 1, (long)(s + off), n - off, 0, 0, 0);
        if (r <= 0) break;
        off += (int)r;
    }
}

/* Keep pointers in .data (non-zero sentinel 1 = unmapped) so flat .bin includes them cleanly */
static volatile u32 *g_gpio = (volatile u32 *)1;
static volatile u16 *g_fb   = (volatile u16 *)1;

static volatile u32 *ensure_gpio(void) {
    if (g_gpio != (volatile u32 *)1) return g_gpio;
    long fd = sc6(56, -100, (long)"/dev/mem", 0x101002, 0, 0, 0);
    if (fd < 0) { g_gpio = (volatile u32 *)0; return 0; }
    long m = sc6(222, 0, 4096, 3, 1, fd, 0x10004);
    sc6(57, fd, 0, 0, 0, 0, 0);
    g_gpio = ((u32)m >= 0xFFFFF001u) ? (volatile u32 *)0 : (volatile u32 *)m;
    return g_gpio;
}

static volatile u16 *ensure_fb(void) {
    if (g_fb != (volatile u16 *)1) return g_fb;
    long fd = sc6(56, -100, (long)"/dev/mem", 2, 0, 0, 0);
    if (fd < 0) { g_fb = (volatile u16 *)0; return 0; }
    long m = sc6(222, 0, 800 * 600 * 2, 3, 1, fd, 0x87F00);
    sc6(57, fd, 0, 0, 0, 0, 0);
    g_fb = ((u32)m >= 0xFFFFF001u) ? (volatile u16 *)0 : (volatile u16 *)m;
    return g_fb;
}

int rt_putchar(int c) {
    char ch = (char)c;
    write_all(&ch, 1);
    return (u8)ch;
}

int rt_strlen(const char *s) {
    int n = 0;
    while (s && s[n]) n++;
    return n;
}

void *rt_memcpy(void *dst, const void *src, u32 n) {
    u8 *d = (u8 *)dst;
    const u8 *s = (const u8 *)src;
    while (n--) *d++ = *s++;
    return dst;
}

void *rt_memset(void *dst, int c, u32 n) {
    u8 *d = (u8 *)dst;
    while (n--) *d++ = (u8)c;
    return dst;
}

int rt_puts(const char *s) {
    if (s) write_all(s, rt_strlen(s));
    rt_putchar('\n');
    return 0;
}

int rt_printf(const char *fmt, int a1, int a2, int a3, int a4, int a5, int a6, int a7) {
    int args[7];
    args[0] = a1; args[1] = a2; args[2] = a3; args[3] = a4;
    args[4] = a5; args[5] = a6; args[6] = a7;
    int ai = 0;
    char out[512];
    int pos = 0;
    if (!fmt) return 0;
    for (const char *p = fmt; *p; p++) {
        if (*p != '%') {
            if (pos < 510) out[pos++] = *p;
            continue;
        }
        p++;
        if (*p == '%') { if (pos < 510) out[pos++] = '%'; continue; }
        char pad = ' ';
        int w = 0;
        if (*p == '0') { pad = '0'; p++; }
        while (*p >= '0' && *p <= '9') { w = w * 10 + (*p - '0'); p++; }
        if (*p == 'l') p++;
        int v = (ai < 7) ? args[ai++] : 0;
        if (*p == 's') {
            const char *s = v ? (const char *)v : "(null)";
            int len = rt_strlen(s);
            for (int i = len; i < w && pos < 510; i++) out[pos++] = ' ';
            for (int i = 0; i < len && pos < 510; i++) out[pos++] = s[i];
        } else if (*p == 'c') {
            if (pos < 510) out[pos++] = (char)v;
        } else if (*p == 'd' || *p == 'u' || *p == 'x' || *p == 'X') {
            char tmp[16];
            int n = 0, neg = 0;
            u32 u = (u32)v;
            u32 base = (*p == 'x' || *p == 'X') ? 16u : 10u;
            const char *dg = (*p == 'X') ? "0123456789ABCDEF" : "0123456789abcdef";
            if (*p == 'd' && v < 0) { neg = 1; u = (u32)(-(v + 1)) + 1u; }
            if (u == 0) tmp[n++] = '0';
            while (u > 0 && n < 14) { tmp[n++] = dg[u % base]; u /= base; }
            if (neg) tmp[n++] = '-';
            for (int i = n; i < w && pos < 510; i++) out[pos++] = pad;
            while (n > 0 && pos < 510) out[pos++] = tmp[--n];
        }
    }
    if (pos > 0) write_all(out, pos);
    return pos;
}

int rt_usleep(u32 usec) {
    long long ts[2];
    ts[0] = (long long)(usec / 1000000u);
    ts[1] = (long long)((usec % 1000000u) * 1000u);
    sc6(414, 0, 0, (long)ts, 0, 0, 0);
    return 0;
}

int rt_msleep(u32 ms) {
    long long ts[2];
    ts[0] = (long long)(ms / 1000u);
    ts[1] = (long long)((ms % 1000u) * 1000000u);
    sc6(414, 0, 0, (long)ts, 0, 0, 0);
    return 0;
}

int rt_sleep(u32 sec) {
    long long ts[2];
    ts[0] = (long long)sec;
    ts[1] = 0;
    sc6(414, 0, 0, (long)ts, 0, 0, 0);
    return 0;
}

int rt_led_write(u32 mask) {
    volatile u32 *g = ensure_gpio();
    if (!g) return -1;
    g[1] = (g[1] & ~0xFFFFu) | (mask & 0xFFFFu);
    g[0] |= 0xFFFFu;
    return 0;
}

int rt_led_auto(void) {
    volatile u32 *g = ensure_gpio();
    if (!g) return -1;
    g[0] &= ~0xFFFFu;
    return 0;
}

int rt_seg_write(u32 val) {
    volatile u32 *g = ensure_gpio();
    if (!g) return -1;
    g[3] = val;
    g[4] = 1u;
    return 0;
}

int rt_seg_pc(void) {
    volatile u32 *g = ensure_gpio();
    if (!g) return -1;
    g[4] = 0u;
    return 0;
}

int rt_hw_sw(void) {
    volatile u32 *g = ensure_gpio();
    if (!g) return 0;
    return (int)((g[2] >> 16) & 0xFFu);
}

int rt_hw_btn(void) {
    volatile u32 *g = ensure_gpio();
    if (!g) return 0;
    return (int)((g[2] >> 24) & 0x1Fu);
}

int rt_fb_pixel(int x, int y, u32 rgb565) {
    volatile u16 *fb = ensure_fb();
    if (!fb || x < 0 || x >= 800 || y < 0 || y >= 600) return -1;
    fb[y * 800 + x] = (u16)rgb565;
    return 0;
}

int rt_fb_fill(int x, int y, int w, int h, u32 rgb565) {
    volatile u16 *fb = ensure_fb();
    if (!fb) return -1;
    if (x < 0) { w += x; x = 0; }
    if (y < 0) { h += y; y = 0; }
    if (x + w > 800) w = 800 - x;
    if (y + h > 600) h = 600 - y;
    for (int j = 0; j < h; j++) {
        volatile u16 *row = fb + (y + j) * 800 + x;
        for (int i = 0; i < w; i++) row[i] = (u16)rgb565;
    }
    return 0;
}

u32 rt_rdcycle(void) {
    /* Linux 6.19 RISC-V blocks U-mode cycle CSR (SIGILL); return monotonic microseconds via clock_gettime64 */
    long long ts[2];
    ts[0] = 0;
    ts[1] = 0;
    sc6(403, 1, (long)ts, 0, 0, 0, 0);
    return (u32)ts[0] * 1000000u + (u32)((u32)ts[1] / 1000u);
}

long rt_syscall(long n, long a0, long a1, long a2, long a3, long a4) {
    return sc6(n, a0, a1, a2, a3, a4, 0);
}

void rt_exit(int code) {
    sc6(93, code, 0, 0, 0, 0, 0);
    for (;;) {}
}

int rt_fflush(int stream) {
    (void)stream;
    return 0;
}

int rt_atoi(const char *s) {
    if (!s) return 0;
    while (*s == ' ' || *s == '\t' || *s == '\n' || *s == '\r') s++;
    int neg = 0;
    if (*s == '-') { neg = 1; s++; }
    else if (*s == '+') { s++; }
    int v = 0;
    while (*s >= '0' && *s <= '9') { v = v * 10 + (*s - '0'); s++; }
    return neg ? -v : v;
}

int rt_abs(int x) {
    return (x < 0) ? -x : x;
}
