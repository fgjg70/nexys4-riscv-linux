/* ============================================================================
 * sw/linux/nx4_agent/rv32_linux_freestanding.h
 * ----------------------------------------------------------------------------
 * Minimal zero-dependency RV32IMA Linux 6.x raw-syscall C runtime allowing
 * nx4_agent.c to compile natively with bare-metal riscv-none-elf-gcc (-nostdlib)
 * into a tiny static RV32IMA Linux ELF (~30 KB) with real /dev/mem MMIO,
 * termios raw UART, pipe2+clone+execve shell tools, and buffered stdio.
 * ============================================================================ */
#ifndef RV32_LINUX_FREESTANDING_H
#define RV32_LINUX_FREESTANDING_H

#ifndef __linux__
#define __linux__ 1
#endif

#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

typedef long off_t;

/* ---- Linux RV32 asm-generic syscall numbers ---- */
#define SYS_getcwd   17
#define SYS_dup3     24
#define SYS_ioctl    29
#define SYS_chdir    49
#define SYS_openat   56
#define SYS_close    57
#define SYS_pipe2    59
#define SYS_read     63
#define SYS_write    64
#define SYS_exit     93
#define SYS_waitid   95
#define SYS_kill     129
#define SYS_setpgid  154
#define SYS_munmap   215
#define SYS_clone    220
#define SYS_execve   221
#define SYS_mmap2           222
#define SYS_clock_gettime64 403
#define SYS_ppoll64         414

#define AT_FDCWD     (-100)
#define O_RDONLY     0
#define O_WRONLY     1
#define O_RDWR       2
#define O_CREAT      0x40
#define O_NOCTTY     0x100
#define O_TRUNC      0x200
#define O_SYNC       0x101000

#define PROT_READ    1
#define PROT_WRITE   2
#define MAP_SHARED   1
#define MAP_FAILED   ((void *)-1)

#define TCGETS       0x5401L
#define TCSETS       0x5402L
#define TCSANOW      0
#define VTIME        5
#define VMIN         6
#define B115200      0x1002u

struct termios {
    unsigned int  c_iflag;
    unsigned int  c_oflag;
    unsigned int  c_cflag;
    unsigned int  c_lflag;
    unsigned char c_line;
    unsigned char c_cc[19];
};

static long _sc6(long n, long x0, long x1, long x2, long x3, long x4, long x5) {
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

static long _sc3(long n, long a, long b, long c) { return _sc6(n, a, b, c, 0, 0, 0); }

/* ---- Basic POSIX wrappers ---- */
static int open(const char *path, int flags, ...) {
    long mode = 0644;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = va_arg(ap, int);
        va_end(ap);
    }
    long r = _sc6(SYS_openat, AT_FDCWD, (long)path, flags, mode, 0, 0);
    return (r < 0) ? -1 : (int)r;
}

static int close(int fd) { return (int)_sc3(SYS_close, fd, 0, 0); }

static int chdir(const char *path) { return (int)_sc3(SYS_chdir, (long)path, 0, 0); }

static char *getcwd(char *buf, size_t sz) {
    long r = _sc3(SYS_getcwd, (long)buf, (long)sz, 0);
    return (r > 0) ? buf : NULL;
}

static long read(int fd, void *buf, size_t n) {
    for (;;) {
        long r = _sc3(SYS_read, fd, (long)buf, (long)n);
        if (r == -4) continue; /* EINTR */
        return r;
    }
}

static long write(int fd, const void *buf, size_t n) {
    for (;;) {
        long r = _sc3(SYS_write, fd, (long)buf, (long)n);
        if (r == -4) continue; /* EINTR */
        return r;
    }
}

static int dup2(int oldfd, int newfd) {
    if (oldfd == newfd) return newfd;
    return (int)_sc3(SYS_dup3, oldfd, newfd, 0);
}

static void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    long r = _sc6(SYS_mmap2, (long)addr, (long)len, prot, flags, fd, (long)((uint32_t)off >> 12));
    if ((uint32_t)r >= 0xFFFFF001u) return MAP_FAILED;
    return (void *)r;
}

static int munmap(void *addr, size_t len) { return (int)_sc3(SYS_munmap, (long)addr, (long)len, 0); }

static int usleep(unsigned int usec) {
    long long ts[2];
    ts[0] = (long long)(usec / 1000000u);
    ts[1] = (long long)((usec % 1000000u) * 1000u);
    _sc6(SYS_ppoll64, 0, 0, (long)ts, 0, 0, 0);
    return 0;
}

static uint32_t nx4_monotonic_ms(void) {
    uint32_t ts[4] = { 0, 0, 0, 0 }; /* __kernel_timespec: s64 tv_sec, s64 tv_nsec (LE) */
    _sc3(SYS_clock_gettime64, 1, (long)ts, 0); /* CLOCK_MONOTONIC = 1 */
    return ts[0] * 1000u + (ts[2] / 1000000u);
}

static int nx4_fd_wait_readable(int fd, int timeout_ms) {
    struct { int fd; short events; short revents; } pfd = { fd, 1, 0 };
    long long ts[2];
    ts[0] = (long long)(timeout_ms / 1000);
    ts[1] = (long long)((timeout_ms % 1000) * 1000000);
    long r = _sc6(SYS_ppoll64, (long)&pfd, 1, (long)ts, 0, 0, 0);
    /* Include POLLERR(0x08)|POLLHUP(0x10)|POLLNVAL(0x20) so closed pipes trigger EOF read */
    return (r > 0 && (pfd.revents & 0x39)) ? 1 : 0;
}

static int nx4_fd_wait_link_or_abort(int link_fd, int stdin_fd, int timeout_ms) {
    struct { int fd; short events; short revents; } pfds[2];
    pfds[0].fd = link_fd;  pfds[0].events = 1; pfds[0].revents = 0;
    pfds[1].fd = stdin_fd; pfds[1].events = 1; pfds[1].revents = 0;
    long nfds = (stdin_fd >= 0) ? 2 : 1;
    long long ts[2];
    ts[0] = (long long)(timeout_ms / 1000);
    ts[1] = (long long)((timeout_ms % 1000) * 1000000);
    long r = _sc6(SYS_ppoll64, (long)pfds, nfds, (long)ts, 0, 0, 0);
    if (r <= 0) return 0;
    if (nfds == 2 && (pfds[1].revents & 1)) {
        unsigned char kb[16];
        long kn = read(stdin_fd, kb, sizeof(kb));
        if (kn > 0) {
            for (long i = 0; i < kn; i++) {
                if (kb[i] == 0x03u) return -2; /* Ctrl+C */
            }
            if (kn == 1 && kb[0] == 0x1Bu) return -2; /* Standalone Esc */
        }
    }
    /* Linux pipes return POLLHUP(0x10) WITHOUT POLLIN(0x01) once empty & closed! */
    return (pfds[0].revents & 0x39) ? 1 : 0;
}

static int tcgetattr(int fd, struct termios *t) {
    long r = _sc3(SYS_ioctl, fd, TCGETS, (long)t);
    return (r < 0) ? -1 : 0;
}

static int tcsetattr(int fd, int act, const struct termios *t) {
    (void)act;
    long r = _sc3(SYS_ioctl, fd, TCSETS, (long)t);
    return (r < 0) ? -1 : 0;
}

static void cfmakeraw(struct termios *t) {
    t->c_iflag &= ~(0x001u | 0x002u | 0x008u | 0x020u | 0x040u | 0x080u | 0x100u | 0x400u);
    t->c_oflag &= ~0x001u;
    t->c_lflag &= ~(0x0008u | 0x0040u | 0x0002u | 0x0001u | 0x8000u);
    t->c_cflag &= ~(0x0030u | 0x0100u);
    t->c_cflag |= 0x0030u; /* CS8 */
    t->c_cc[VMIN]  = 1;
    t->c_cc[VTIME] = 0;
}

static void cfsetispeed(struct termios *t, unsigned int spd) { t->c_cflag = (t->c_cflag & ~0x100Fu) | spd; }
static void cfsetospeed(struct termios *t, unsigned int spd) { t->c_cflag = (t->c_cflag & ~0x100Fu) | spd; }

static void nx4_tty_ensure_cooked_echo(int fd) {
    struct termios t;
    if (tcgetattr(fd, &t) == 0) {
        t.c_iflag |= 0x0100u | 0x4000u; /* ICRNL | IUTF8 */
        t.c_oflag |= 0x0001u | 0x0004u; /* OPOST | ONLCR */
        t.c_lflag |= 0x0001u | 0x0002u | 0x0008u | 0x0010u | 0x0020u; /* ISIG|ICANON|ECHO|ECHOE|ECHOK */
        t.c_cc[VMIN]  = 1;
        t.c_cc[VTIME] = 0;
        tcsetattr(fd, TCSANOW, &t);
    }
}

static void nx4_tty_set_interrupt_mode(int fd) {
    struct termios t;
    if (tcgetattr(fd, &t) == 0) {
        t.c_lflag &= ~(0x0001u | 0x0002u | 0x0008u); /* ~ISIG & ~ICANON & ~ECHO */
        t.c_cc[VMIN]  = 0;
        t.c_cc[VTIME] = 0;
        tcsetattr(fd, TCSANOW, &t);
    }
}

static int nx4_isatty(int fd) {
    struct termios t;
    return tcgetattr(fd, &t) == 0;
}

/* ---- Core string & memory primitives ---- */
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
        d += n; s += n;
        while (n--) *--d = *--s;
    }
    return dst;
}

void *memset(void *dst, int c, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    while (n--) *d++ = (uint8_t)c;
    return dst;
}

static size_t strlen(const char *s) {
    const char *p = s;
    while (*p) p++;
    return (size_t)(p - s);
}

static int strcmp(const char *a, const char *b) {
    while (*a && (*a == *b)) { a++; b++; }
    return (int)(uint8_t)*a - (int)(uint8_t)*b;
}

static int strncmp(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (a[i] != b[i]) return (int)(uint8_t)a[i] - (int)(uint8_t)b[i];
        if (!a[i]) return 0;
    }
    return 0;
}

static char *strchr(const char *s, int c) {
    while (*s) {
        if (*s == (char)c) return (char *)s;
        s++;
    }
    return (c == 0) ? (char *)s : NULL;
}

static unsigned long strtoul(const char *s, char **endp, int base) {
    while (*s == ' ' || *s == '\t') s++;
    if (base == 0) {
        if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) { base = 16; s += 2; }
        else if (s[0] == '0') { base = 8; }
        else { base = 10; }
    } else if (base == 16 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
        s += 2;
    }
    unsigned long v = 0;
    while (*s) {
        int d = -1;
        if (*s >= '0' && *s <= '9') d = *s - '0';
        else if (*s >= 'a' && *s <= 'f') d = 10 + (*s - 'a');
        else if (*s >= 'A' && *s <= 'F') d = 10 + (*s - 'A');
        if (d < 0 || d >= base) break;
        v = v * (unsigned long)base + (unsigned long)d;
        s++;
    }
    if (endp) *endp = (char *)s;
    return v;
}

/* ---- Minimal envp & getenv ---- */
static char **_rt_envp = NULL;
static const char *getenv(const char *name) {
    if (!_rt_envp || !name) return NULL;
    size_t nlen = strlen(name);
    for (char **e = _rt_envp; *e; e++) {
        if (strncmp(*e, name, nlen) == 0 && (*e)[nlen] == '=') return (*e) + nlen + 1;
    }
    return NULL;
}

/* ---- Compact buffered stdio + popen/fopen ---- */
typedef struct {
    int  fd;
    long pid;
    int  in_use;
} FILE;

static FILE _rt_stdin_obj  = { 0, -1, 1 };
static FILE _rt_stdout_obj = { 1, -1, 1 };
static FILE _rt_stderr_obj __attribute__((unused)) = { 2, -1, 1 };
static FILE _rt_aux_file   = { -1, -1, 0 };

#define stdin  (&_rt_stdin_obj)
#define stdout (&_rt_stdout_obj)
#define stderr (&_rt_stderr_obj)

static char _out_buf[1024];
static size_t _out_len = 0;

static int fileno(FILE *f) { return f ? f->fd : -1; }

static int fflush(FILE *f) {
    if ((f == stdout || f == NULL) && _out_len > 0) {
        size_t off = 0;
        while (off < _out_len) {
            long r = write(1, _out_buf + off, _out_len - off);
            if (r <= 0) break;
            off += (size_t)r;
        }
        _out_len = 0;
    }
    return 0;
}

static size_t fwrite(const void *ptr, size_t sz, size_t nmemb, FILE *f) {
    size_t total = sz * nmemb;
    const uint8_t *p = (const uint8_t *)ptr;
    if (!f || total == 0) return 0;
    if (f == stdout) {
        size_t rem = total;
        while (rem > 0) {
            size_t avail = sizeof(_out_buf) - _out_len;
            size_t take = (rem < avail) ? rem : avail;
            memcpy(_out_buf + _out_len, p, take);
            _out_len += take;
            p += take;
            rem -= take;
            if (_out_len >= sizeof(_out_buf)) fflush(stdout);
        }
        return nmemb;
    }
    size_t off = 0;
    while (off < total) {
        long r = write(f->fd, p + off, total - off);
        if (r <= 0) break;
        off += (size_t)r;
    }
    return off / sz;
}

static inline size_t fread(void *ptr, size_t sz, size_t nmemb, FILE *f) {
    if (!f || sz == 0 || nmemb == 0) return 0;
    long r = read(f->fd, ptr, sz * nmemb);
    return (r > 0) ? ((size_t)r / sz) : 0;
}

static int fputs(const char *s, FILE *f) {
    size_t n = strlen(s);
    if (n > 0) fwrite(s, 1, n, f);
    return 0;
}

static char *fgets(char *buf, int size, FILE *f) {
    if (!buf || size <= 1 || !f) return NULL;
    int pos = 0;
    while (pos + 1 < size) {
        char c = 0;
        long r = read(f->fd, &c, 1);
        if (r <= 0) {
            if (pos == 0) return NULL;
            break;
        }
        buf[pos++] = c;
        if (c == '\n') break;
    }
    buf[pos] = 0;
    return buf;
}

static FILE *fopen(const char *path, const char *mode) {
    int flags = O_RDONLY;
    if (mode && mode[0] == 'w') flags = O_WRONLY | O_CREAT | O_TRUNC;
    int fd = open(path, flags, 0644);
    if (fd < 0) return NULL;
    _rt_aux_file.fd = fd;
    _rt_aux_file.pid = -1;
    _rt_aux_file.in_use = 1;
    return &_rt_aux_file;
}

static int fclose(FILE *f) {
    if (!f || f->fd < 0) return -1;
    int r = close(f->fd);
    f->fd = -1;
    f->in_use = 0;
    return r;
}

static FILE *popen(const char *cmd, const char *mode) {
    (void)mode;
    int fds[2] = { -1, -1 };
    if (_sc3(SYS_pipe2, (long)fds, 0, 0) < 0) return NULL;
    long pid = _sc6(SYS_clone, 17, 0, 0, 0, 0, 0); /* SIGCHLD */
    if (pid < 0) {
        close(fds[0]);
        close(fds[1]);
        return NULL;
    }
    if (pid == 0) {
        _sc3(SYS_setpgid, 0, 0, 0); /* isolate child command in its own process group */
        close(fds[0]);
        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) {
            dup2(devnull, 0);
            if (devnull > 2) close(devnull);
        }
        dup2(fds[1], 1);
        dup2(fds[1], 2);
        if (fds[1] > 2) close(fds[1]);
        char *argv[] = { (char *)"sh", (char *)"-c", (char *)cmd, NULL };
        char *env[]  = { (char *)"PATH=/bin:/sbin:/usr/bin:/usr/sbin", (char *)"HOME=/root", NULL };
        _sc3(SYS_execve, (long)"/bin/sh", (long)argv, (long)env);
        _sc3(SYS_exit, 127, 0, 0);
    }
    close(fds[1]);
    _rt_aux_file.fd = fds[0];
    _rt_aux_file.pid = pid;
    _rt_aux_file.in_use = 1;
    return &_rt_aux_file;
}

static void nx4_kill_pgrp(long pid) {
    if (pid > 0) {
        _sc3(SYS_kill, -pid, 9, 0);
        _sc3(SYS_kill, pid, 9, 0);
    }
}

static int pclose(FILE *f) {
    if (!f) return -1;
    if (f->fd >= 0) { close(f->fd); f->fd = -1; }
    int status = 0;
    if (f->pid > 0) {
        uint32_t siginfo[32];
        memset(siginfo, 0, sizeof(siginfo));
        _sc6(SYS_waitid, 1, f->pid, (long)siginfo, 4, 0, 0); /* P_PID=1, WEXITED=4 */
        /* Linux siginfo_t: si_status is at offset 20 (u32[5]) on 32-bit riscv */
        status = (int)siginfo[5];
        f->pid = -1;
    }
    f->in_use = 0;
    return status;
}

/* ---- Compact vsnprintf / snprintf / printf / sscanf ---- */
static void _emit_ch(char *buf, size_t sz, size_t *pos, char c) {
    if (*pos + 1 < sz) buf[*pos] = c;
    (*pos)++;
}

static int vsnprintf(char *buf, size_t sz, const char *fmt, va_list ap) {
    size_t pos = 0;
    if (sz == 0) return 0;
    for (const char *p = fmt; *p; p++) {
        if (*p != '%') { _emit_ch(buf, sz, &pos, *p); continue; }
        p++;
        if (*p == '%') { _emit_ch(buf, sz, &pos, '%'); continue; }
        char pad = ' ';
        int width = 0, prec = -1;
        if (*p == '0') { pad = '0'; p++; }
        while (*p >= '0' && *p <= '9') { width = width * 10 + (*p - '0'); p++; }
        if (*p == '.') {
            p++; prec = 0;
            while (*p >= '0' && *p <= '9') { prec = prec * 10 + (*p - '0'); p++; }
        }
        if (*p == 's') {
            const char *s = va_arg(ap, const char *);
            if (!s) s = "(null)";
            int len = (int)strlen(s);
            if (prec >= 0 && len > prec) len = prec;
            for (int i = len; i < width; i++) _emit_ch(buf, sz, &pos, ' ');
            for (int i = 0; i < len; i++) _emit_ch(buf, sz, &pos, s[i]);
        } else if (*p == 'd' || *p == 'u' || *p == 'x' || *p == 'X') {
            char tmp[24];
            int neg = 0, n = 0;
            uint32_t v = 0;
            uint32_t base = (*p == 'x' || *p == 'X') ? 16u : 10u;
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
            for (int i = n; i < width; i++) _emit_ch(buf, sz, &pos, pad);
            while (n > 0) _emit_ch(buf, sz, &pos, tmp[--n]);
        } else if (*p == 'c') {
            _emit_ch(buf, sz, &pos, (char)va_arg(ap, int));
        }
    }
    buf[(pos < sz) ? pos : (sz - 1)] = 0;
    return (int)pos;
}

static int snprintf(char *buf, size_t sz, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int r = vsnprintf(buf, sz, fmt, ap);
    va_end(ap);
    return r;
}

static int printf(const char *fmt, ...) {
    char tmp[1024];
    va_list ap;
    va_start(ap, fmt);
    int r = vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    size_t n = (r < 0) ? 0 : ((size_t)r < sizeof(tmp) ? (size_t)r : sizeof(tmp) - 1);
    fwrite(tmp, 1, n, stdout);
    return r;
}

static int sscanf(const char *str, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int matched = 0;
    const char *s = str;
    for (const char *f = fmt; *f && *s; f++) {
        if (*f == ' ') {
            while (*s == ' ' || *s == '\t') s++;
        } else if (*f == '%' && f[1] == 'd') {
            f++;
            while (*s == ' ' || *s == '\t') s++;
            int neg = 0, val = 0, any = 0;
            if (*s == '-') { neg = 1; s++; }
            while (*s >= '0' && *s <= '9') { val = val * 10 + (*s - '0'); s++; any = 1; }
            if (!any) break;
            *va_arg(ap, int *) = neg ? -val : val;
            matched++;
        } else {
            if (*s != *f) break;
            s++;
        }
    }
    va_end(ap);
    return matched;
}

int main(int argc, char **argv);

int _nx4_rt_start(int argc, char **argv, char **envp) {
    _rt_envp = envp;
    int rc = main(argc, argv);
    fflush(stdout);
    return rc;
}

#endif /* RV32_LINUX_FREESTANDING_H */
