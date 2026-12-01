/* ============================================================================
 * sw/linux/ov5640_demo.c — Nexys 4 DDR OV5640 摄像头 + VGA 预览 + 32 GB SD 抓拍工具
 * ----------------------------------------------------------------------------
 * 面向 Linux 用户态 (/dev/mem)，直接操作:
 *   - 0x1000_2000 : VGA 640x480 Read DMA 控制器 (FB_BASE = 0x87F0_0000)
 *   - 0x1000_3000 : OV5640 SCCB + 75 MHz MIG 双缓冲 Write DMA (0x87E0_0000 / 0x87F0_0000)
 *   - 0x87E0_0000 .. 0x87FF_FFFF : 2 MiB 硬件非缓存 DDR2 帧缓冲窗口
 *
 * 编译 (Linux / WSL2 RV32IMA 静态链接):
 *   riscv32-buildroot-linux-gnu-gcc -O2 -static -march=rv32ima_zicsr_zifencei -mabi=ilp32 \
 *       -o ov5640_demo sw/linux/ov5640_demo.c
 *
 * 用法 (板载 Linux Shell):
 *   ov5640_demo init                    # SCCB 探测 ChipID=0x5640 并下发 640x480 RGB565 配置
 *   ov5640_demo preview                 # OV5640 Write DMA -> VGA Read DMA 零 CPU 实时预览
 *   ov5640_demo preview --double-buf    # 乒乓双缓冲 (0x87E0_0000 <-> 0x87F0_0000) 无撕裂预览
 *   ov5640_demo snap /mnt/sd/photo.ppm  # 单帧 ONESHOT 抓拍并存至 32 GB microSD ext4 分区
 *   ov5640_demo pattern                 # 写入 640x480 彩条渐变图至 /dev/fb0 (免摄像头验屏)
 *   ov5640_demo status                  # 打印 VGA 与 OV5640 寄存器状态
 * ============================================================================ */

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define VGA_PHYS_BASE  0x10002000u
#define CAM_PHYS_BASE  0x10003000u
#define FB_BUF0_PHYS   0x87E00000u   /* 缓冲 A: 拍照 / 双缓冲 */
#define FB_BUF1_PHYS   0x87F00000u   /* 缓冲 B: 默认 Linux /dev/fb0 */
#define FB_W           640u
#define FB_H           480u
#define FB_BYTES       (FB_W * FB_H * 2u)

/* VGA 寄存器偏移 (word 索引) */
#define VGA_CTRL       0
#define VGA_STAT       1
#define VGA_FB_BASE    2
#define VGA_RES_ID     3

/* OV5640 寄存器偏移 (word 索引) */
#define CAM_CTRL       0
#define CAM_STAT       1
#define CAM_SCCB_OP    2
#define CAM_SCCB_RD    3
#define CAM_PIXEL      4
#define CAM_FRAMES     5
#define CAM_DMA_BASE0  6
#define CAM_DMA_BASE1  7

/* CAM_CTRL 位定义 */
#define CAM_C_SCCB_WR   (1u << 0)
#define CAM_C_SCCB_RD   (1u << 1)
#define CAM_C_PWDN      (1u << 2)
#define CAM_C_RST_N     (1u << 3)
#define CAM_C_CAP_EN    (1u << 4)
#define CAM_C_IRQ_EN    (1u << 5)
#define CAM_C_VSYNC_INV (1u << 6)
#define CAM_C_BYTE_SWAP (1u << 7)
#define CAM_C_FIFO_CLR  (1u << 8)
#define CAM_C_DMA_EN    (1u << 9)
#define CAM_C_DMA_DBL   (1u << 10)
#define CAM_C_ONESHOT   (1u << 11)

/* CAM_STAT 位定义 */
#define CAM_S_BUSY      (1u << 0)
#define CAM_S_NACK      (1u << 1)
#define CAM_S_FRAME_IRQ (1u << 2)
#define CAM_S_DMA_BUSY  (1u << 6)
#define CAM_S_DMA_DONE  (1u << 7)
#define CAM_S_DMA_OVF   (1u << 8)
#define CAM_S_LAST_BUF  (1u << 9)

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int sig) { (void)sig; g_stop = 1; }

struct reg_kv {
    uint16_t addr;
    uint8_t  val;
};

/* 实板验证对齐 AF-OV5640-U1.0 的 640x480 RGB565 DVP 初始化表 (XCLK = 24 MHz)
 * 融合实板采通寄存器序列 (DVP 并口使能 0x300E=0x18、ISP/DVP 时钟与复位释放 0x3000..0x3006/0x302E、
 * 分频 PCLK 适配非 MRCC JB8/F13、有界 VSYNC 与 HREF 门控 0x4709..0x471D) */
static const struct reg_kv ov5640_vga_rgb565[] = {
    /* 1. 系统时钟与分频 PLL (24 MHz XCLK -> 稳健分频 PCLK，保护非 MRCC JB8 采样与 DDR2 共享带宽) */
    {0x3103, 0x11}, {0x3008, 0x82}, /* 软复位 (写后延时 20ms) */
    {0x3008, 0x42},                 /* 软件待机以便配置 */
    {0x3103, 0x03},
    {0x3034, 0x1A}, {0x3035, 0x41}, {0x3036, 0x46}, {0x3037, 0x13},
    {0x3108, 0x01},
    /* 2. 模拟与 4:3 Binning 传感器时序基线 */
    {0x3630, 0x36}, {0x3631, 0x0E}, {0x3632, 0xE2}, {0x3633, 0x12},
    {0x3621, 0xE0}, {0x3704, 0xA0}, {0x3703, 0x5A}, {0x3715, 0x78},
    {0x3717, 0x01}, {0x370B, 0x60}, {0x3705, 0x1A}, {0x3905, 0x02},
    {0x3906, 0x10}, {0x3901, 0x0A}, {0x3731, 0x12}, {0x3600, 0x08},
    {0x3601, 0x33}, {0x302D, 0x60}, {0x3620, 0x52}, {0x371B, 0x20},
    {0x471C, 0x50}, {0x3618, 0x00}, {0x3612, 0x29}, {0x3708, 0x64},
    {0x3709, 0x52}, {0x370C, 0x03}, {0x3A13, 0x43}, {0x3A18, 0x00},
    {0x3A19, 0xF8}, {0x3635, 0x13}, {0x3636, 0x03}, {0x3634, 0x40},
    {0x3622, 0x01},
    /* 3. 输出窗口 640x480 */
    {0x3820, 0x41}, {0x3821, 0x07}, {0x3814, 0x31}, {0x3815, 0x31},
    {0x3800, 0x00}, {0x3801, 0x00}, {0x3802, 0x00}, {0x3803, 0x04},
    {0x3804, 0x0A}, {0x3805, 0x3F}, {0x3806, 0x07}, {0x3807, 0x9B},
    {0x3808, 0x02}, {0x3809, 0x80}, /* 宽 = 640 (0x0280) */
    {0x380A, 0x01}, {0x380B, 0xE0}, /* 高 = 480 (0x01E0) */
    {0x380C, 0x07}, {0x380D, 0x68}, /* HTS = 1896 */
    {0x380E, 0x03}, {0x380F, 0xD8}, /* VTS = 984 */
    {0x3810, 0x00}, {0x3811, 0x10}, {0x3812, 0x00}, {0x3813, 0x06},
    /* 4. 黑电平校准 (BLC) + ISP / AWB / AEC / 色彩矩阵 */
    {0x4001, 0x02}, {0x4004, 0x02}, {0x4005, 0x1A},
    {0x5000, 0xA7}, {0x5001, 0xA3},
    {0x5180, 0xFF}, {0x5181, 0xF2}, {0x5182, 0x00}, {0x5183, 0x14},
    {0x5184, 0x25}, {0x5185, 0x24}, {0x5186, 0x09}, {0x5187, 0x09},
    {0x5188, 0x09}, {0x5189, 0x75}, {0x518A, 0x54}, {0x518B, 0xE0},
    {0x518C, 0xB2}, {0x518D, 0x42}, {0x518E, 0x3D}, {0x518F, 0x56},
    {0x5190, 0x46}, {0x5191, 0xF8}, {0x5192, 0x04}, {0x5193, 0x70},
    {0x5194, 0xF0}, {0x5195, 0xF0}, {0x5196, 0x03}, {0x5197, 0x01},
    {0x5198, 0x04}, {0x5199, 0x12}, {0x519A, 0x04}, {0x519B, 0x00},
    {0x519C, 0x06}, {0x519D, 0x82}, {0x519E, 0x38},
    {0x3A00, 0x38}, {0x3503, 0x00}, {0x503D, 0x00},
    /* 5. RGB565 (高字节先出) + DVP 并行输出引脚/极性/手动 PCLK 分频 */
    {0x4300, 0x61}, {0x501F, 0x01},
    {0x300E, 0x18},                 /* 使能 DVP 并行输出 (退出默认 MIPI 模式!) */
    {0x3017, 0x7F}, {0x3018, 0xFC}, /* 使能 VSYNC/HREF/PCLK + D[9:2] 输出驱动 */
    {0x4740, 0x20},                 /* PCLK 上升沿、HREF 高有效、VSYNC 高有效 */
    {0x460B, 0x35}, {0x460C, 0x23}, {0x3824, 0x04},
    /* 6. 释放 ISP 与 DVP 各子模块时钟/复位并开启标准 VSYNC/HREF 时序 */
    {0x3000, 0x00}, {0x3002, 0x1C}, {0x3004, 0xFF}, {0x3006, 0xC3},
    {0x302E, 0x00}, {0x4713, 0x03}, {0x4407, 0x04}, {0x440E, 0x00},
    {0x4730, 0x00}, {0x4202, 0x00},
    {0x4709, 0x04}, {0x470A, 0x00}, {0x470B, 0x40}, {0x471D, 0x02},
    /* 7. 退出睡眠并启动连续视频流 */
    {0x3008, 0x02},
};

static volatile uint32_t *map_phys(int fd, uint32_t phys, size_t len) {
    void *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)phys);
    if (p == MAP_FAILED) {
        fprintf(stderr, "mmap(0x%08x, %zu) failed: %s\n", phys, len, strerror(errno));
        exit(1);
    }
    return (volatile uint32_t *)p;
}

static int sccb_wait(volatile uint32_t *cam) {
    for (int t = 0; t < 100000; ++t) {
        uint32_t st = cam[CAM_STAT];
        if ((st & CAM_S_BUSY) == 0) {
            return (st & CAM_S_NACK) ? -1 : 0;
        }
    }
    return -2;
}

static int sccb_read(volatile uint32_t *cam, uint16_t addr, uint8_t *out) {
    uint32_t ctrl = cam[CAM_CTRL] & ~(CAM_C_SCCB_WR | CAM_C_SCCB_RD | CAM_C_FIFO_CLR);
    cam[CAM_SCCB_OP] = (uint32_t)addr;
    cam[CAM_CTRL]    = ctrl | CAM_C_SCCB_RD;
    int rc = sccb_wait(cam);
    if (rc == 0) *out = (uint8_t)(cam[CAM_SCCB_RD] & 0xFFu);
    return rc;
}

static int sccb_write(volatile uint32_t *cam, uint16_t addr, uint8_t val) {
    uint32_t ctrl = cam[CAM_CTRL] & ~(CAM_C_SCCB_WR | CAM_C_SCCB_RD | CAM_C_FIFO_CLR);
    cam[CAM_SCCB_OP] = ((uint32_t)val << 16) | (uint32_t)addr;
    cam[CAM_CTRL]    = ctrl | CAM_C_SCCB_WR;
    return sccb_wait(cam);
}

static int cmd_init(volatile uint32_t *cam) {
    /* 硬件上电复位序列: PWDN=0, RST_N 0 -> 1 */
    cam[CAM_CTRL] = 0;
    usleep(10000);
    cam[CAM_CTRL] = CAM_C_RST_N;
    usleep(20000);

    uint8_t id_h = 0, id_l = 0;
    if (sccb_read(cam, 0x300A, &id_h) != 0 || sccb_read(cam, 0x300B, &id_l) != 0) {
        fprintf(stderr, "[ov5640] SCCB NACK/timeout! Check JA+JB Pmod wiring.\n");
        return 1;
    }
    printf("[ov5640] Chip ID = 0x%02X%02X (expected 0x5640)\n", id_h, id_l);
    if (id_h != 0x56 || id_l != 0x40) {
        fprintf(stderr, "[ov5640] Unexpected Chip ID!\n");
        return 1;
    }

    size_t n = sizeof(ov5640_vga_rgb565) / sizeof(ov5640_vga_rgb565[0]);
    for (size_t i = 0; i < n; ++i) {
        if (sccb_write(cam, ov5640_vga_rgb565[i].addr, ov5640_vga_rgb565[i].val) != 0) {
            fprintf(stderr, "[ov5640] SCCB write failed @ 0x%04X\n", ov5640_vga_rgb565[i].addr);
            return 1;
        }
        if (ov5640_vga_rgb565[i].addr == 0x3008 && ov5640_vga_rgb565[i].val == 0x82) {
            usleep(20000);
        }
    }
    printf("[ov5640] Initialized %zu registers -> 640x480 RGB565 DVP OK.\n", n);
    return 0;
}

static int cmd_preview(volatile uint32_t *vga, volatile uint32_t *cam, int dbl_buf) {
    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);

    cam[CAM_DMA_BASE0] = dbl_buf ? FB_BUF0_PHYS : FB_BUF1_PHYS;
    cam[CAM_DMA_BASE1] = FB_BUF1_PHYS;
    cam[CAM_STAT]      = CAM_S_DMA_DONE | CAM_S_DMA_OVF | CAM_S_FRAME_IRQ;

    vga[VGA_FB_BASE]   = FB_BUF1_PHYS;
    vga[VGA_CTRL]      = 0x3u; /* EN=1, MODE=DMA */

    uint32_t ctrl = CAM_C_RST_N | CAM_C_DMA_EN | (dbl_buf ? CAM_C_DMA_DBL : 0u);
    cam[CAM_CTRL] = ctrl;
    printf("[ov5640] Live VGA preview started (%s). Press Ctrl-C to stop...\n",
           dbl_buf ? "double-buffered 0x87E00000<->0x87F00000" : "direct 0x87F00000");

    uint32_t frames = 0;
    while (!g_stop) {
        uint32_t st = cam[CAM_STAT];
        if (st & CAM_S_DMA_DONE) {
            cam[CAM_STAT] = CAM_S_DMA_DONE;
            ++frames;
            if (dbl_buf) {
                vga[VGA_FB_BASE] = (st & CAM_S_LAST_BUF) ? FB_BUF1_PHYS : FB_BUF0_PHYS;
            }
            if ((frames % 30u) == 0u) {
                printf("[ov5640] frames=%u stat=0x%03x\n", frames, st);
            }
        }
        usleep(1000);
    }

    cam[CAM_CTRL]    = CAM_C_RST_N;
    vga[VGA_FB_BASE] = FB_BUF1_PHYS;
    printf("\n[ov5640] Stopped after %u DMA frames.\n", frames);
    return 0;
}

static int cmd_snap(int mem_fd, volatile uint32_t *cam, const char *out_path) {
    cam[CAM_DMA_BASE0] = FB_BUF0_PHYS;
    cam[CAM_STAT]      = CAM_S_DMA_DONE | CAM_S_DMA_OVF;
    cam[CAM_CTRL]      = CAM_C_RST_N | CAM_C_DMA_EN | CAM_C_ONESHOT;

    printf("[ov5640] Triggered ONESHOT DMA -> 0x%08x, waiting for frame...\n", FB_BUF0_PHYS);
    int ok = 0;
    for (int t = 0; t < 2000; ++t) {
        if (cam[CAM_STAT] & CAM_S_DMA_DONE) {
            cam[CAM_STAT] = CAM_S_DMA_DONE;
            ok = 1;
            break;
        }
        usleep(1000);
    }
    if (!ok) {
        cam[CAM_CTRL] = CAM_C_RST_N;
        fprintf(stderr, "[ov5640] Timeout waiting for frame (is camera initialized?)\n");
        return 1;
    }

    const volatile uint16_t *fb = (const volatile uint16_t *)map_phys(mem_fd, FB_BUF0_PHYS, 0x100000);
    FILE *fp = fopen(out_path, "wb");
    if (!fp) {
        fprintf(stderr, "[ov5640] Cannot open %s: %s\n", out_path, strerror(errno));
        return 1;
    }
    fprintf(fp, "P6\n%u %u\n255\n", FB_W, FB_H);
    uint8_t row[FB_W * 3];
    for (uint32_t y = 0; y < FB_H; ++y) {
        for (uint32_t x = 0; x < FB_W; ++x) {
            uint16_t px = fb[y * FB_W + x];
            row[x * 3 + 0] = (uint8_t)(((px >> 11) & 0x1Fu) * 255u / 31u);
            row[x * 3 + 1] = (uint8_t)(((px >> 5)  & 0x3Fu) * 255u / 63u);
            row[x * 3 + 2] = (uint8_t)(( px        & 0x1Fu) * 255u / 31u);
        }
        fwrite(row, 1, sizeof(row), fp);
    }
    fclose(fp);
    printf("[ov5640] Saved 640x480 RGB24 PPM snapshot -> %s\n", out_path);
    return 0;
}

static int cmd_pattern(int mem_fd, volatile uint32_t *vga) {
    volatile uint16_t *fb = (volatile uint16_t *)map_phys(mem_fd, FB_BUF1_PHYS, 0x100000);
    static const uint16_t bars[8] = {
        0xFFFF, 0xFFE0, 0x07FF, 0x07E0, 0xF81F, 0xF800, 0x001F, 0x0000
    };
    for (uint32_t y = 0; y < FB_H; ++y) {
        for (uint32_t x = 0; x < FB_W; ++x) {
            uint16_t px;
            if (y < 320u) {
                px = bars[(x * 8u) / FB_W];
            } else {
                uint16_t r = (uint16_t)((x * 31u) / (FB_W - 1u));
                uint16_t g = (uint16_t)(((y - 320u) * 63u) / 159u);
                uint16_t b = (uint16_t)(31u - r);
                px = (uint16_t)((r << 11) | (g << 5) | b);
            }
            fb[y * FB_W + x] = px;
        }
    }
    vga[VGA_FB_BASE] = FB_BUF1_PHYS;
    vga[VGA_CTRL]    = 0x3u;
    printf("[ov5640] Wrote 640x480 RGB565 test pattern -> 0x%08x (VGA DMA ON)\n", FB_BUF1_PHYS);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr,
                "Usage: %s <init | preview [--double-buf] | snap <out.ppm> | pattern | status>\n",
                argv[0]);
        return 2;
    }

    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (fd < 0) {
        fprintf(stderr, "open(/dev/mem) failed: %s (run as root)\n", strerror(errno));
        return 1;
    }

    volatile uint32_t *vga = map_phys(fd, VGA_PHYS_BASE, 4096);
    volatile uint32_t *cam = map_phys(fd, CAM_PHYS_BASE, 4096);

    if (strcmp(argv[1], "init") == 0) {
        return cmd_init(cam);
    } else if (strcmp(argv[1], "preview") == 0) {
        int dbl = (argc >= 3 && strcmp(argv[2], "--double-buf") == 0);
        return cmd_preview(vga, cam, dbl);
    } else if (strcmp(argv[1], "snap") == 0) {
        const char *path = (argc >= 3) ? argv[2] : "/mnt/sd/photo.ppm";
        return cmd_snap(fd, cam, path);
    } else if (strcmp(argv[1], "pattern") == 0) {
        return cmd_pattern(fd, vga);
    } else if (strcmp(argv[1], "status") == 0) {
        printf("VGA: CTRL=0x%08x STAT=0x%08x FB_BASE=0x%08x RES=0x%08x\n",
               vga[VGA_CTRL], vga[VGA_STAT], vga[VGA_FB_BASE], vga[VGA_RES_ID]);
        printf("CAM: CTRL=0x%08x STAT=0x%08x FRAMES=%u BASE0=0x%08x BASE1=0x%08x\n",
               cam[CAM_CTRL], cam[CAM_STAT], cam[CAM_FRAMES], cam[CAM_DMA_BASE0], cam[CAM_DMA_BASE1]);
        return 0;
    }

    fprintf(stderr, "Unknown subcommand: %s\n", argv[1]);
    return 2;
}
