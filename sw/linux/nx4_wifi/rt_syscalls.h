/* ============================================================================
 * sw/linux/nx4_wifi/rt_syscalls.h
 * Minimal zero-dependency RV32IMA Linux 6.x raw-syscall runtime for nx4-wifi
 * ============================================================================ */
#ifndef NX4_WIFI_RT_SYSCALLS_H
#define NX4_WIFI_RT_SYSCALLS_H

#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

typedef long off_t;

#define SYS_fcntl           25
#define SYS_unlinkat        35
#define SYS_openat          56
#define SYS_close           57
#define SYS_pipe2           59
#define SYS_read            63
#define SYS_write           64
#define SYS_exit            93
#define SYS_waitid          95
#define SYS_kill            129
#define SYS_getpid          172
#define SYS_munmap          215
#define SYS_clone           220
#define SYS_mmap2           222
#define SYS_clock_gettime64 403
#define SYS_ppoll64         414

#define AT_FDCWD      (-100)
#define O_RDONLY      0
#define O_WRONLY      1
#define O_RDWR        2
#define O_CREAT       0x40
#define O_EXCL        0x80
#define O_TRUNC       0x200
#define O_NONBLOCK    0x800
#define O_SYNC        0x101000

#define PROT_READ     1
#define PROT_WRITE    2
#define MAP_SHARED    1
#define MAP_ANONYMOUS 0x20
#define MAP_FAILED    ((void *)-1)

static inline long rt_sc6(long n, long x0, long x1, long x2, long x3, long x4, long x5) {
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

static inline long rt_sc3(long n, long a, long b, long c) {
    return rt_sc6(n, a, b, c, 0, 0, 0);
}

static inline int rt_open(const char *path, int flags, int mode) {
    long r = rt_sc6(SYS_openat, AT_FDCWD, (long)path, flags, mode, 0, 0);
    return (r < 0) ? -1 : (int)r;
}

static inline int rt_close(int fd) {
    return (int)rt_sc3(SYS_close, fd, 0, 0);
}

static inline long rt_read(int fd, void *buf, size_t n) {
    for (;;) {
        long r = rt_sc3(SYS_read, fd, (long)buf, (long)n);
        if (r == -4) continue; /* EINTR */
        return r;
    }
}

static inline long rt_write(int fd, const void *buf, size_t n) {
    for (;;) {
        long r = rt_sc3(SYS_write, fd, (long)buf, (long)n);
        if (r == -4) continue; /* EINTR */
        return r;
    }
}

static inline void rt_write_all(int fd, const void *buf, size_t n) {
    const uint8_t *p = (const uint8_t *)buf;
    while (n > 0) {
        long r = rt_write(fd, p, n);
        if (r <= 0) break;
        p += r;
        n -= (size_t)r;
    }
}

static inline void *rt_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    long r = rt_sc6(SYS_mmap2, (long)addr, (long)len, prot, flags, fd, (long)((uint32_t)off >> 12));
    if ((uint32_t)r >= 0xFFFFF001u) return MAP_FAILED;
    return (void *)r;
}

static inline int rt_munmap(void *addr, size_t len) {
    return (int)rt_sc3(SYS_munmap, (long)addr, (long)len, 0);
}

static inline int rt_pipe2(int fds[2], int flags) {
    return (int)rt_sc3(SYS_pipe2, (long)fds, (long)flags, 0);
}

static inline long rt_fork(void) {
    return rt_sc6(SYS_clone, 17, 0, 0, 0, 0, 0); /* SIGCHLD */
}

static inline int rt_kill(long pid, int sig) {
    return (int)rt_sc3(SYS_kill, pid, (long)sig, 0);
}

static inline long rt_getpid(void) {
    return rt_sc3(SYS_getpid, 0, 0, 0);
}

static inline int rt_unlink(const char *path) {
    return (int)rt_sc3(SYS_unlinkat, AT_FDCWD, (long)path, 0);
}

static inline void rt_waitpid_reap(long pid) {
    if (pid <= 0) return;
    uint32_t siginfo[32];
    for (int i = 0; i < 32; i++) siginfo[i] = 0;
    rt_sc6(SYS_waitid, 1, pid, (long)siginfo, 4, 0, 0); /* P_PID=1, WEXITED=4 */
}

static inline void rt_exit_now(int code) {
    rt_sc3(SYS_exit, (long)code, 0, 0);
}

static inline void rt_usleep(unsigned int usec) {
    long long ts[2];
    ts[0] = (long long)(usec / 1000000u);
    ts[1] = (long long)((usec % 1000000u) * 1000u);
    rt_sc6(SYS_ppoll64, 0, 0, (long)ts, 0, 0, 0);
}

static inline uint32_t rt_monotonic_ms(void) {
    uint32_t ts[4] = { 0, 0, 0, 0 };
    rt_sc3(SYS_clock_gettime64, 1, (long)ts, 0);
    return ts[0] * 1000u + (ts[2] / 1000000u);
}

static inline int rt_fd_readable(int fd, int timeout_ms) {
    struct { int fd; short events; short revents; } pfd = { fd, 1, 0 };
    long long ts[2];
    ts[0] = (long long)(timeout_ms / 1000);
    ts[1] = (long long)((timeout_ms % 1000) * 1000000);
    long r = rt_sc6(SYS_ppoll64, (long)&pfd, 1, (long)ts, 0, 0, 0);
    return (r > 0 && (pfd.revents & 0x39)) ? 1 : 0;
}

/* Global C library primitives (shared with BearSSL) */
void  *memcpy(void *dst, const void *src, size_t n);
void  *memmove(void *dst, const void *src, size_t n);
void  *memset(void *dst, int c, size_t n);
int    memcmp(const void *a, const void *b, size_t n);
size_t strlen(const char *s);
int    strcmp(const char *a, const char *b);
int    strncmp(const char *a, const char *b, size_t n);
char  *strchr(const char *s, int c);
const char *rt_strstr(const char *hay, const char *needle);

int rt_vsnprintf(char *buf, size_t sz, const char *fmt, va_list ap);
int rt_snprintf(char *buf, size_t sz, const char *fmt, ...);
int rt_fdprintf(int fd, const char *fmt, ...);
#define out_printf(...) rt_fdprintf(1, __VA_ARGS__)
#define err_printf(...) rt_fdprintf(2, __VA_ARGS__)

int main(int argc, char **argv);

#endif /* NX4_WIFI_RT_SYSCALLS_H */
