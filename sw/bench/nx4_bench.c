/* ============================================================================
 * sw/bench/nx4_bench.c — Nexys 4 DDR Linux 板载综合量化跑分工具
 * ----------------------------------------------------------------------------
 * 在板载 Sv32 Linux (100 MHz RV32IMA) 上一键实测 4 项核心指标:
 *   1) CPU 综合整数基准 (矩阵乘 + 排序 + 链表/状态机 + CRC16，读取硬件 rdcycle/rdinstret)
 *   2) 128 MB DDR2 顺序读写带宽 (MB/s)
 *   3) 32 GB microSD (/mnt/sd) ext4 持久化文件读写速率 (KB/s)
 *   4) VGA /dev/fb0 (640x480 RGB565) 满屏刷新帧率 (FPS)
 *
 * 编译 (自动由 sw/linux/build_linux.sh 安装至 /usr/bin/nx4_bench):
 *   riscv32-buildroot-linux-gnu-gcc -O2 -static -march=rv32ima_zicsr_zifencei -mabi=ilp32 \
 *       -o nx4_bench sw/bench/nx4_bench.c
 * ============================================================================ */

#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static sigjmp_buf g_ill_jmp;
static void on_sigill(int sig) {
    (void)sig;
    siglongjmp(g_ill_jmp, 1);
}

static uint64_t now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ull + (uint64_t)ts.tv_nsec / 1000ull;
}

static inline uint64_t rdcycle64(void) {
    uint32_t hi1, lo, hi2;
    do {
        __asm__ volatile("rdcycleh %0" : "=r"(hi1));
        __asm__ volatile("rdcycle  %0" : "=r"(lo));
        __asm__ volatile("rdcycleh %0" : "=r"(hi2));
    } while (hi1 != hi2);
    return ((uint64_t)hi1 << 32) | lo;
}

static inline uint64_t rdinstret64(void) {
    uint32_t hi1, lo, hi2;
    do {
        __asm__ volatile("rdinstreth %0" : "=r"(hi1));
        __asm__ volatile("rdinstret  %0" : "=r"(lo));
        __asm__ volatile("rdinstreth %0" : "=r"(hi2));
    } while (hi1 != hi2);
    return ((uint64_t)hi1 << 32) | lo;
}

/* 探测 Linux 6.6+ 是否已放行 U-mode rdcycle/rdinstret (scounteren / perf_user_access=1)，
 * 未放行时通过 SIGILL 捕获优雅降级为纯 clock_gettime 计时，避免进程崩溃 */
static int probe_hw_counters(void) {
    struct sigaction sa, old_sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigill;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGILL, &sa, &old_sa) != 0) return 0;

    volatile int ok = 0;
    if (sigsetjmp(g_ill_jmp, 1) == 0) {
        (void)rdcycle64();
        (void)rdinstret64();
        ok = 1;
    }
    sigaction(SIGILL, &old_sa, NULL);
    return ok;
}

/* 1) CoreMark 风格复合整数核心 (矩阵 + 链表 + CRC16) */
static uint16_t crc16_u16(uint16_t d, uint16_t crc) {
    for (int i = 0; i < 16; ++i) {
        uint16_t carry = (uint16_t)((d ^ crc) & 1u);
        d >>= 1;
        crc >>= 1;
        if (carry) crc ^= 0xA001u;
    }
    return crc;
}

static void bench_cpu(int iters) {
    enum { N = 16 };
    static int32_t A[N * N], B[N * N], C[N * N];
    static int32_t arr[128];

    for (int i = 0; i < N * N; ++i) {
        A[i] = (i * 7 + 3) & 0xFF;
        B[i] = (i * 11 + 5) & 0xFF;
    }

    int hw_cnt = probe_hw_counters();
    uint64_t t0 = now_us();
    uint64_t c0 = hw_cnt ? rdcycle64() : 0;
    uint64_t i0 = hw_cnt ? rdinstret64() : 0;

    uint16_t crc = 0;
    for (int it = 0; it < iters; ++it) {
        /* 16x16 整数矩阵乘 */
        for (int r = 0; r < N; ++r) {
            for (int c = 0; c < N; ++c) {
                int32_t acc = 0;
                for (int k = 0; k < N; ++k) acc += A[r * N + k] * B[k * N + c];
                C[r * N + c] = acc + it;
            }
        }
        /* 128 字希尔排序 */
        uint32_t seed = 0x13579BDFu ^ (uint32_t)it;
        for (int k = 0; k < 128; ++k) {
            seed = seed * 1664525u + 1013904223u;
            arr[k] = (int32_t)(seed & 0x7FFFFFFFu);
        }
        for (int gap = 64; gap > 0; gap >>= 1) {
            for (int i = gap; i < 128; ++i) {
                int32_t tmp = arr[i];
                int j = i;
                while (j >= gap && arr[j - gap] > tmp) {
                    arr[j] = arr[j - gap];
                    j -= gap;
                }
                arr[j] = tmp;
            }
        }
        for (int k = 0; k < N * N; k += 8) crc = crc16_u16((uint16_t)C[k], crc);
        crc = crc16_u16((uint16_t)arr[64], crc);
    }

    uint64_t i1 = hw_cnt ? (rdinstret64() - i0) : 0;
    uint64_t c1 = hw_cnt ? (rdcycle64() - c0) : 0;
    uint64_t dt = now_us() - t0;
    if (dt == 0) dt = 1;

    uint64_t score_x10 = ((uint64_t)iters * 10000000ull) / dt;
    printf("[1/4 CPU] iters=%d crc=0x%04x time=%llu.%03llu ms\n",
           iters, crc, (unsigned long long)(dt / 1000ull), (unsigned long long)(dt % 1000ull));
    if (hw_cnt) {
        uint64_t ipc_x1000 = c1 ? (i1 * 1000ull / c1) : 0;
        uint64_t mips_x10  = (i1 * 10ull) / dt;
        printf("          cycles=%llu instret=%llu IPC=%llu.%03llu effective=%llu.%llu MIPS (comp=%llu.%llu iter/s)\n",
               (unsigned long long)c1, (unsigned long long)i1,
               (unsigned long long)(ipc_x1000 / 1000ull), (unsigned long long)(ipc_x1000 % 1000ull),
               (unsigned long long)(mips_x10 / 10ull), (unsigned long long)(mips_x10 % 10ull),
               (unsigned long long)(score_x10 / 10ull), (unsigned long long)(score_x10 % 10ull));
    } else {
        printf("          cycles=N/A (echo 1 > /proc/sys/kernel/perf_user_access for IPC/MIPS, comp=%llu.%llu iter/s)\n",
               (unsigned long long)(score_x10 / 10ull), (unsigned long long)(score_x10 % 10ull));
    }
}

/* 2) 128 MB DDR2 顺序写/读带宽测试 (4 MiB) */
static void bench_ddr2(void) {
    const size_t bytes = 4u * 1024u * 1024u;
    uint32_t *buf = (uint32_t *)malloc(bytes);
    if (!buf) {
        printf("[2/4 DDR2] malloc(%zu) failed\n", bytes);
        return;
    }
    const size_t words = bytes / 4u;

    uint64_t tw0 = now_us();
    for (size_t i = 0; i < words; ++i) buf[i] = (uint32_t)(i ^ 0xA5A55A5Au);
    uint64_t dtw = now_us() - tw0;
    if (dtw == 0) dtw = 1;

    uint64_t tr0 = now_us();
    volatile uint32_t sum = 0;
    uint32_t acc = 0;
    for (size_t i = 0; i < words; ++i) acc += buf[i];
    sum = acc;
    uint64_t dtr = now_us() - tr0;
    if (dtr == 0) dtr = 1;

    uint64_t wr_mb_x10 = ((uint64_t)bytes * 10ull) / dtw;
    uint64_t rd_mb_x10 = ((uint64_t)bytes * 10ull) / dtr;
    printf("[2/4 DDR2] 4 MiB seq write=%llu.%llu MB/s, read=%llu.%llu MB/s (sum=0x%08x)\n",
           (unsigned long long)(wr_mb_x10 / 10ull), (unsigned long long)(wr_mb_x10 % 10ull),
           (unsigned long long)(rd_mb_x10 / 10ull), (unsigned long long)(rd_mb_x10 % 10ull),
           (unsigned)sum);
    free(buf);
}

/* 3) 32 GB microSD (/mnt/sd) ext4 持久化文件读写速率测试 (1 MiB) */
static void bench_sd(const char *dir) {
    struct stat st;
    if (stat(dir, &st) != 0 || !S_ISDIR(st.st_mode)) {
        printf("[3/4 SD]   skipped (%s not mounted)\n", dir);
        return;
    }
    char path[256];
    snprintf(path, sizeof(path), "%s/.nx4_bench.tmp", dir);
    const size_t chunk = 64u * 1024u;
    const int blocks = 16; /* 1 MiB */
    uint8_t *buf = (uint8_t *)malloc(chunk);
    if (!buf) return;
    for (size_t i = 0; i < chunk; ++i) buf[i] = (uint8_t)(i * 13u + 7u);

    uint64_t t0 = now_us();
    int fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
    if (fd < 0) {
        printf("[3/4 SD]   open(%s) failed\n", path);
        free(buf);
        return;
    }
    for (int b = 0; b < blocks; ++b) {
        if (write(fd, buf, chunk) != (ssize_t)chunk) break;
    }
    fsync(fd);
    close(fd);
    uint64_t dtw = now_us() - t0;
    if (dtw == 0) dtw = 1;

    uint64_t t1 = now_us();
    fd = open(path, O_RDONLY);
    uint32_t csum = 0;
    if (fd >= 0) {
        for (int b = 0; b < blocks; ++b) {
            ssize_t n = read(fd, buf, chunk);
            if (n <= 0) break;
            for (ssize_t i = 0; i < n; i += 64) csum += buf[i];
        }
        close(fd);
    }
    uint64_t dtr = now_us() - t1;
    if (dtr == 0) dtr = 1;
    unlink(path);
    free(buf);

    uint64_t total_kb = (uint64_t)blocks * (chunk / 1024u);
    printf("[3/4 SD]   1 MiB %s write=%llu KB/s, read=%llu KB/s (csum=0x%x)\n",
           dir,
           (unsigned long long)(total_kb * 1000000ull / dtw),
           (unsigned long long)(total_kb * 1000000ull / dtr),
           csum);
}

/* 4) VGA /dev/fb0 (640x480 RGB565) 满屏填充速率 */
static void bench_fb(void) {
    int fd = open("/dev/fb0", O_RDWR);
    if (fd < 0) {
        printf("[4/4 FB0]  skipped (/dev/fb0 not present)\n");
        return;
    }
    const size_t fb_bytes = 640u * 480u * 2u;
    uint16_t *frame = (uint16_t *)malloc(fb_bytes);
    if (!frame) {
        close(fd);
        return;
    }
    const int frames = 10;
    uint64_t t0 = now_us();
    for (int f = 0; f < frames; ++f) {
        uint16_t col = (uint16_t)((f * 0x18E3u) ^ 0x07E0u);
        for (size_t i = 0; i < 640u * 480u; ++i) frame[i] = col;
        lseek(fd, 0, SEEK_SET);
        if (write(fd, frame, fb_bytes) != (ssize_t)fb_bytes) break;
    }
    uint64_t dt = now_us() - t0;
    if (dt == 0) dt = 1;
    free(frame);
    close(fd);

    uint64_t fps_x10 = ((uint64_t)frames * 10000000ull) / dt;
    printf("[4/4 FB0]  %d full 640x480 RGB565 frames in %llu ms -> %llu.%llu FPS\n",
           frames, (unsigned long long)(dt / 1000ull),
           (unsigned long long)(fps_x10 / 10ull), (unsigned long long)(fps_x10 % 10ull));
}

int main(int argc, char **argv) {
    int iters = (argc >= 2) ? atoi(argv[1]) : 50;
    if (iters < 1) iters = 1;
    const char *sd_dir = (argc >= 3) ? argv[2] : "/mnt/sd";

    printf("==================================================\n");
    printf("  Nexys 4 DDR RV32IMA-Sv32 Linux Benchmark Suite\n");
    printf("==================================================\n");
    bench_cpu(iters);
    bench_ddr2();
    bench_sd(sd_dir);
    bench_fb();
    return 0;
}
