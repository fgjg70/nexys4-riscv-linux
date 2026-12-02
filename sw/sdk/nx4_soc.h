/* ============================================================================
 * sw/sdk/nx4_soc.h — Nexys 4 DDR RV32IMA-Sv32 统一 C 硬件外设 SDK (单头文件)
 * ----------------------------------------------------------------------------
 * 同时支持两种运行模式:
 *   1) Linux 用户态模式 (默认): 经 /dev/mem 映射 MMIO 外设 + /dev/fb0 显存
 *   2) 裸机模式 (#define NX4_BAREMETAL): 直接访问物理地址，零 OS 依赖
 *
 * 严格对齐 rtl/cpu/rv32_defs.vh、rtl/soc/rv32_soc.v 与 nexys4_rv32_sv32.dts:
 *   - 0x0200_0000 : CLINT (mtime @ +0xBFF8, 1 MHz 时基)
 *   - 0x1000_0000 : NS16550A UART (PLIC IRQ 1)
 *   - 0x1000_1000 : SPI microSD (+0x000 Legacy, +0x100 sifive,spi0, PLIC IRQ 2)
 *   - 0x1000_2000 : VGA 640x480 RGB565 控制器 (PLIC IRQ 3)
 *   - 0x1000_3000 : OV5640 SCCB + 双缓冲 Write DMA (PLIC IRQ 4)
 *   - 0x1000_4000 : 29-bit GPIO (LED[15:0]+SW[7:0]+BTN[4:0]) + 8 位数码管控制
 *   - 0x1000_5000 : USB-HID -> PS/2 键盘 (altr,ps2-1.0, PLIC IRQ 5)
 *   - 0x87E0_0000 / 0x87F0_0000 : 2 MiB 非缓存 DDR2 双帧缓冲窗口
 * ============================================================================ */

#ifndef NX4_SOC_H
#define NX4_SOC_H

#include <stdint.h>
#include <stddef.h>

#ifndef NX4_BAREMETAL
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#endif

/* ---- 物理基址映射 ---- */
#define NX4_CLINT_BASE       0x02000000u
#define NX4_PLIC_BASE        0x0C000000u
#define NX4_UART_BASE        0x10000000u
#define NX4_SPI_BASE         0x10001000u
#define NX4_SIFIVE_SPI_BASE  0x10001100u
#define NX4_VGA_BASE         0x10002000u
#define NX4_CAM_BASE         0x10003000u
#define NX4_GPIO_BASE        0x10004000u
#define NX4_PS2_BASE         0x10005000u
#define NX4_FB_BUF0_PHYS     0x87E00000u
#define NX4_FB_BUF1_PHYS     0x87F00000u

#define NX4_MMIO_SPAN        0x00006000u   /* 覆盖 0x1000_0000 .. 0x1000_5FFF (6 页) */
#define NX4_FB_W             800u
#define NX4_FB_H             600u
#define NX4_FB_BYTES         (NX4_FB_W * NX4_FB_H * 2u)

/* ---- 外设寄存器字节偏移 ---- */
/* GPIO + 7-Seg (0x1000_4000) */
#define NX4_GPIO_DIROUT      0x00u   /* [28:0] 1=软件输出使能, 0=硬件诊断/输入 */
#define NX4_GPIO_DAT         0x04u   /* 写输出值; 读返回混合 IO 电平 */
#define NX4_GPIO_RAW         0x08u   /* 只读 29 路同步后物理输入 */
#define NX4_SEG_VAL          0x0Cu   /* 8 位十六进制数码管显示值 */
#define NX4_SEG_CTRL         0x10u   /* [0]=sw_en, [15:8]=dp_mask, [23:16]=blank_mask */

/* 5 向按键位掩码 (对应 GPIO bit 24..28) */
#define NX4_BTN_C            (1u << 0)
#define NX4_BTN_U            (1u << 1)
#define NX4_BTN_L            (1u << 2)
#define NX4_BTN_R            (1u << 3)
#define NX4_BTN_D            (1u << 4)

/* PS/2 键盘控制器 (0x1000_5000, altr,ps2-1.0) */
#define NX4_PS2_DATA         0x00u   /* R: [7:0]byte,[15]RVALID,[31:16]RAVAIL; W: TX byte */
#define NX4_PS2_CTRL         0x04u   /* [0]RE, [8]RI, [9]TX_BUSY, [10]CE */

/* VGA 控制器 (0x1000_2000) */
#define NX4_VGA_CTRL         0x00u
#define NX4_VGA_STAT         0x04u
#define NX4_VGA_FB_BASE      0x08u
#define NX4_VGA_RES_ID       0x0Cu

/* ---- 硬件周期与指令计数器 (RV32IMA Zicntr) ---- */
static inline uint64_t nx4_rdcycle64(void) {
#ifdef __riscv
    uint32_t hi1, lo, hi2;
    do {
        __asm__ volatile("rdcycleh %0" : "=r"(hi1));
        __asm__ volatile("rdcycle  %0" : "=r"(lo));
        __asm__ volatile("rdcycleh %0" : "=r"(hi2));
    } while (hi1 != hi2);
    return ((uint64_t)hi1 << 32) | lo;
#else
    return 0;
#endif
}

static inline uint64_t nx4_rdinstret64(void) {
#ifdef __riscv
    uint32_t hi1, lo, hi2;
    do {
        __asm__ volatile("rdinstreth %0" : "=r"(hi1));
        __asm__ volatile("rdinstret  %0" : "=r"(lo));
        __asm__ volatile("rdinstreth %0" : "=r"(hi2));
    } while (hi1 != hi2);
    return ((uint64_t)hi1 << 32) | lo;
#else
    return 0;
#endif
}

/* ---- SDK 统一上下文句柄 ---- */
typedef struct {
    volatile uint8_t *mmio;   /* 映射 0x1000_0000 .. 0x1000_5FFF */
    uint16_t         *fb;     /* 映射 640x480 RGB565 帧缓冲 */
#ifndef NX4_BAREMETAL
    int               mem_fd;
    int               fb_fd;
    int               fb_from_mem;
#endif
} nx4_ctx_t;

static inline uint32_t nx4_reg_rd(const nx4_ctx_t *ctx, uint32_t periph_off, uint32_t reg_off) {
    return *(const volatile uint32_t *)(ctx->mmio + periph_off + reg_off);
}

static inline void nx4_reg_wr(const nx4_ctx_t *ctx, uint32_t periph_off, uint32_t reg_off, uint32_t val) {
    *(volatile uint32_t *)(ctx->mmio + periph_off + reg_off) = val;
}

#ifdef NX4_BAREMETAL
static inline int nx4_init(nx4_ctx_t *ctx, int open_fb) {
    ctx->mmio = (volatile uint8_t *)(uintptr_t)NX4_UART_BASE;
    ctx->fb   = open_fb ? (uint16_t *)(uintptr_t)NX4_FB_BUF1_PHYS : (uint16_t *)0;
    return 0;
}

static inline void nx4_close(nx4_ctx_t *ctx) {
    (void)ctx;
}

static inline uint64_t nx4_mtime_us(void) {
    volatile uint32_t *lo_p = (volatile uint32_t *)(uintptr_t)(NX4_CLINT_BASE + 0xBFF8u);
    volatile uint32_t *hi_p = (volatile uint32_t *)(uintptr_t)(NX4_CLINT_BASE + 0xBFFCu);
    uint32_t hi1, lo, hi2;
    do {
        hi1 = *hi_p;
        lo  = *lo_p;
        hi2 = *hi_p;
    } while (hi1 != hi2);
    return ((uint64_t)hi1 << 32) | lo;
}
#else
static inline int nx4_init(nx4_ctx_t *ctx, int open_fb) {
    memset(ctx, 0, sizeof(*ctx));
    ctx->mem_fd = -1;
    ctx->fb_fd  = -1;

    ctx->mem_fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (ctx->mem_fd < 0) return -1;

    void *m = mmap(NULL, NX4_MMIO_SPAN, PROT_READ | PROT_WRITE, MAP_SHARED,
                   ctx->mem_fd, (off_t)NX4_UART_BASE);
    if (m == MAP_FAILED) {
        close(ctx->mem_fd);
        ctx->mem_fd = -1;
        return -2;
    }
    ctx->mmio = (volatile uint8_t *)m;

    if (open_fb) {
        ctx->fb_fd = open("/dev/fb0", O_RDWR);
        if (ctx->fb_fd >= 0) {
            void *f = mmap(NULL, NX4_FB_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED,
                           ctx->fb_fd, 0);
            if (f != MAP_FAILED) {
                ctx->fb = (uint16_t *)f;
                ctx->fb_from_mem = 0;
                return 0;
            }
            close(ctx->fb_fd);
            ctx->fb_fd = -1;
        }
        /* 回退直接映射非缓存物理显存 0x87F0_0000 */
        void *f2 = mmap(NULL, NX4_FB_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED,
                        ctx->mem_fd, (off_t)NX4_FB_BUF1_PHYS);
        if (f2 == MAP_FAILED) {
            munmap((void *)ctx->mmio, NX4_MMIO_SPAN);
            close(ctx->mem_fd);
            ctx->mmio = NULL;
            ctx->mem_fd = -1;
            return -3;
        }
        ctx->fb = (uint16_t *)f2;
        ctx->fb_from_mem = 1;
    }
    return 0;
}

static inline void nx4_close(nx4_ctx_t *ctx) {
    if (ctx->fb) {
        munmap(ctx->fb, NX4_FB_BYTES);
        ctx->fb = NULL;
    }
    if (ctx->fb_fd >= 0) {
        close(ctx->fb_fd);
        ctx->fb_fd = -1;
    }
    if (ctx->mmio) {
        munmap((void *)ctx->mmio, NX4_MMIO_SPAN);
        ctx->mmio = NULL;
    }
    if (ctx->mem_fd >= 0) {
        close(ctx->mem_fd);
        ctx->mem_fd = -1;
    }
}
#endif

/* ---- 29-bit GPIO 封装 (LED[15:0] / SW[7:0] / BTN[4:0]) ---- */
#define NX4_OFF_GPIO  (NX4_GPIO_BASE - NX4_UART_BASE)
#define NX4_OFF_PS2   (NX4_PS2_BASE  - NX4_UART_BASE)
#define NX4_OFF_VGA   (NX4_VGA_BASE  - NX4_UART_BASE)

static inline void nx4_led_enable(const nx4_ctx_t *ctx, uint16_t mask) {
    nx4_reg_wr(ctx, NX4_OFF_GPIO, NX4_GPIO_DIROUT, (uint32_t)mask);
}

static inline void nx4_led_write(const nx4_ctx_t *ctx, uint16_t val) {
    nx4_reg_wr(ctx, NX4_OFF_GPIO, NX4_GPIO_DAT, (uint32_t)val);
}

static inline void nx4_led_release(const nx4_ctx_t *ctx) {
    nx4_reg_wr(ctx, NX4_OFF_GPIO, NX4_GPIO_DIROUT, 0u);
}

static inline uint8_t nx4_sw_read(const nx4_ctx_t *ctx) {
    return (uint8_t)((nx4_reg_rd(ctx, NX4_OFF_GPIO, NX4_GPIO_RAW) >> 16) & 0xFFu);
}

static inline uint8_t nx4_btn_read(const nx4_ctx_t *ctx) {
    return (uint8_t)((nx4_reg_rd(ctx, NX4_OFF_GPIO, NX4_GPIO_RAW) >> 24) & 0x1Fu);
}

/* ---- 8 位七段数码管封装 ---- */
static inline void nx4_seg_set_hex(const nx4_ctx_t *ctx, uint32_t hex_val,
                                   uint8_t dp_mask, uint8_t blank_mask) {
    uint32_t ctrl = 1u | ((uint32_t)dp_mask << 8) | ((uint32_t)blank_mask << 16);
    nx4_reg_wr(ctx, NX4_OFF_GPIO, NX4_SEG_VAL,  hex_val);
    nx4_reg_wr(ctx, NX4_OFF_GPIO, NX4_SEG_CTRL, ctrl);
}

static inline void nx4_seg_set_dec(const nx4_ctx_t *ctx, uint32_t dec_val, uint8_t dp_mask) {
    uint32_t bcd = 0u;
    uint8_t  blank = 0u;
    uint32_t v = dec_val;
    int started = 0;
    for (int i = 0; i < 8; ++i) {
        uint32_t d = v % 10u;
        v /= 10u;
        bcd |= (d << (i * 4));
    }
    for (int i = 7; i >= 1; --i) {
        if (((bcd >> (i * 4)) & 0xFu) != 0u) started = 1;
        if (!started) blank |= (uint8_t)(1u << i);
    }
    nx4_seg_set_hex(ctx, bcd, dp_mask, blank);
}

static inline void nx4_seg_auto_pc(const nx4_ctx_t *ctx) {
    nx4_reg_wr(ctx, NX4_OFF_GPIO, NX4_SEG_CTRL, 0u);
}

/* ---- PS/2 键盘控制器原始 MMIO 封装 (主要供裸机或硬件自检使用) ---- */
static inline int nx4_ps2_poll(const nx4_ctx_t *ctx, uint8_t *out_byte) {
    uint32_t v = nx4_reg_rd(ctx, NX4_OFF_PS2, NX4_PS2_DATA);
    if ((v & 0xFFFF0000u) == 0u) return 0;
    if (out_byte) *out_byte = (uint8_t)(v & 0xFFu);
    return 1;
}

static inline void nx4_ps2_send(const nx4_ctx_t *ctx, uint8_t byte) {
    nx4_reg_wr(ctx, NX4_OFF_PS2, NX4_PS2_DATA, (uint32_t)byte);
}

/* ---- VGA 640x480 RGB565 2D 绘图与精简 5x7 字体 ---- */
static inline uint16_t nx4_rgb565(uint8_t r, uint8_t g, uint8_t b) {
    return (uint16_t)(((uint16_t)(r & 0xF8u) << 8) |
                      ((uint16_t)(g & 0xFCu) << 3) |
                      ((uint16_t)(b >> 3)));
}

static inline void nx4_fb_pixel(const nx4_ctx_t *ctx, int x, int y, uint16_t c) {
    if ((unsigned)x < NX4_FB_W && (unsigned)y < NX4_FB_H) {
        ctx->fb[(unsigned)y * NX4_FB_W + (unsigned)x] = c;
    }
}

static inline void nx4_fb_clear(const nx4_ctx_t *ctx, uint16_t c) {
    uint32_t pair = ((uint32_t)c << 16) | c;
    uint32_t *p = (uint32_t *)ctx->fb;
    uint32_t n = (NX4_FB_W * NX4_FB_H) / 2u;
    for (uint32_t i = 0; i < n; ++i) p[i] = pair;
}

static inline void nx4_fb_rect(const nx4_ctx_t *ctx, int x, int y, int w, int h, uint16_t c) {
    if (w <= 0 || h <= 0) return;
    int x0 = (x < 0) ? 0 : x;
    int y0 = (y < 0) ? 0 : y;
    int x1 = ((x + w) > (int)NX4_FB_W) ? (int)NX4_FB_W : (x + w);
    int y1 = ((y + h) > (int)NX4_FB_H) ? (int)NX4_FB_H : (y + h);
    for (int yy = y0; yy < y1; ++yy) {
        uint16_t *row = ctx->fb + (unsigned)yy * NX4_FB_W;
        for (int xx = x0; xx < x1; ++xx) row[xx] = c;
    }
}

static inline void nx4_fb_frame(const nx4_ctx_t *ctx, int x, int y, int w, int h, int t, uint16_t c) {
    nx4_fb_rect(ctx, x, y, w, t, c);
    nx4_fb_rect(ctx, x, y + h - t, w, t, c);
    nx4_fb_rect(ctx, x, y, t, h, c);
    nx4_fb_rect(ctx, x + w - t, y, t, h, c);
}

static inline void nx4_fb_line(const nx4_ctx_t *ctx, int x0, int y0, int x1, int y1, uint16_t c) {
    int dx = (x1 > x0) ? (x1 - x0) : (x0 - x1);
    int sx = (x0 < x1) ? 1 : -1;
    int dy = -((y1 > y0) ? (y1 - y0) : (y0 - y1));
    int sy = (y0 < y1) ? 1 : -1;
    int err = dx + dy;
    for (;;) {
        nx4_fb_pixel(ctx, x0, y0, c);
        if (x0 == x1 && y0 == y1) break;
        int e2 = 2 * err;
        if (e2 >= dy) { err += dy; x0 += sx; }
        if (e2 <= dx) { err += dx; y0 += sy; }
    }
}

/* 紧凑 5x7 大写/数字/符号字模 (每字符 5 列, bit0=顶行 .. bit6=底行) */
static inline void nx4_glyph_5x7(char ch, uint8_t out[5]) {
    if (ch >= 'a' && ch <= 'z') ch = (char)(ch - 'a' + 'A');
    static const uint8_t digits[10][5] = {
        {0x3E,0x51,0x49,0x45,0x3E}, {0x00,0x42,0x7F,0x40,0x00},
        {0x42,0x61,0x51,0x49,0x46}, {0x21,0x41,0x45,0x4B,0x31},
        {0x18,0x14,0x12,0x7F,0x10}, {0x27,0x45,0x45,0x45,0x39},
        {0x3C,0x4A,0x49,0x49,0x30}, {0x01,0x71,0x09,0x05,0x03},
        {0x36,0x49,0x49,0x49,0x36}, {0x06,0x49,0x49,0x29,0x1E}
    };
    static const uint8_t letters[26][5] = {
        {0x7E,0x11,0x11,0x11,0x7E}, {0x7F,0x49,0x49,0x49,0x36},
        {0x3E,0x41,0x41,0x41,0x22}, {0x7F,0x41,0x41,0x22,0x1C},
        {0x7F,0x49,0x49,0x49,0x41}, {0x7F,0x09,0x09,0x09,0x01},
        {0x3E,0x41,0x49,0x49,0x7A}, {0x7F,0x08,0x08,0x08,0x7F},
        {0x00,0x41,0x7F,0x41,0x00}, {0x20,0x40,0x41,0x3F,0x01},
        {0x7F,0x08,0x14,0x22,0x41}, {0x7F,0x40,0x40,0x40,0x40},
        {0x7F,0x02,0x0C,0x02,0x7F}, {0x7F,0x04,0x08,0x10,0x7F},
        {0x3E,0x41,0x41,0x41,0x3E}, {0x7F,0x09,0x09,0x09,0x06},
        {0x3E,0x41,0x51,0x21,0x5E}, {0x7F,0x09,0x19,0x29,0x46},
        {0x46,0x49,0x49,0x49,0x31}, {0x01,0x01,0x7F,0x01,0x01},
        {0x3F,0x40,0x40,0x40,0x3F}, {0x1F,0x20,0x40,0x20,0x1F},
        {0x3F,0x40,0x38,0x40,0x3F}, {0x63,0x14,0x08,0x14,0x63},
        {0x07,0x08,0x70,0x08,0x07}, {0x61,0x51,0x49,0x45,0x43}
    };
    const uint8_t *src = NULL;
    static const uint8_t sym_sp[5]  = {0x00,0x00,0x00,0x00,0x00};
    static const uint8_t sym_col[5] = {0x00,0x36,0x36,0x00,0x00};
    static const uint8_t sym_dot[5] = {0x00,0x60,0x60,0x00,0x00};
    static const uint8_t sym_min[5] = {0x08,0x08,0x08,0x08,0x08};
    static const uint8_t sym_sl[5]  = {0x20,0x10,0x08,0x04,0x02};
    static const uint8_t sym_lb[5]  = {0x00,0x7F,0x41,0x41,0x00};
    static const uint8_t sym_rb[5]  = {0x00,0x41,0x41,0x7F,0x00};
    static const uint8_t sym_eq[5]  = {0x14,0x14,0x14,0x14,0x14};
    if (ch >= '0' && ch <= '9')      src = digits[ch - '0'];
    else if (ch >= 'A' && ch <= 'Z') src = letters[ch - 'A'];
    else if (ch == ':')              src = sym_col;
    else if (ch == '.')              src = sym_dot;
    else if (ch == '-')              src = sym_min;
    else if (ch == '/')              src = sym_sl;
    else if (ch == '[')              src = sym_lb;
    else if (ch == ']')              src = sym_rb;
    else if (ch == '=')              src = sym_eq;
    else                             src = sym_sp;
    for (int i = 0; i < 5; ++i) out[i] = src[i];
}

static inline void nx4_fb_char(const nx4_ctx_t *ctx, int x, int y, char ch,
                               int scale, uint16_t fg, uint16_t bg) {
    uint8_t col[5];
    nx4_glyph_5x7(ch, col);
    for (int cx = 0; cx < 6; ++cx) {
        uint8_t bits = (cx < 5) ? col[cx] : 0u;
        for (int cy = 0; cy < 7; ++cy) {
            uint16_t c = (bits & (1u << cy)) ? fg : bg;
            nx4_fb_rect(ctx, x + cx * scale, y + cy * scale, scale, scale, c);
        }
    }
}

static inline void nx4_fb_text(const nx4_ctx_t *ctx, int x, int y, const char *s,
                               int scale, uint16_t fg, uint16_t bg) {
    int cur_x = x;
    while (*s) {
        nx4_fb_char(ctx, cur_x, y, *s++, scale, fg, bg);
        cur_x += 6 * scale;
    }
}

#endif /* NX4_SOC_H */
