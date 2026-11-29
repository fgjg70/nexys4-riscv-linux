/* ============================================================================
 * sw/sdk/nx4_board_demo.c — Nexys 4 DDR 硬件仪表盘交互演示 (Linux C SDK Demo)
 * ----------------------------------------------------------------------------
 * 在 640x480 VGA (/dev/fb0) 实时可视化并互动控制全部板载人机外设:
 *   - SW[7:0]           : 8 路拨码开关实时状态方块
 *   - BTNC/U/L/R/D      : 5 向按键实时十字方向盘高亮 + 交互控制 LED 动画
 *       * BTNL / BTNR   : 左右手动移动 LED 光标
 *       * BTNU          : 切换跑马灯自动扫描模式
 *       * BTNC          : 将 SW[7:0] 镜像映射至 LED[15:0]
 *       * BTND (或 Ctrl+C): 退出并恢复硬件默认 PC 数码管与诊断 LED
 *   - LED[15:0]         : 同步驱动物理 LED 与屏幕指示灯
 *   - 8 位七段数码管    : 实时显示十进制帧计数
 * ============================================================================ */

#define _DEFAULT_SOURCE
#include "nx4_soc.h"
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int sig) { (void)sig; g_stop = 1; }

int main(void) {
    nx4_ctx_t ctx;
    if (nx4_init(&ctx, 1) != 0) {
        fprintf(stderr, "[nx4_board_demo] Failed to map /dev/mem or /dev/fb0 (run as root)\n");
        return 1;
    }

    signal(SIGINT,  on_sig);
    signal(SIGTERM, on_sig);

    const uint16_t c_bg     = nx4_rgb565(12,  18,  32);
    const uint16_t c_panel  = nx4_rgb565(24,  36,  58);
    const uint16_t c_border = nx4_rgb565(64, 150, 220);
    const uint16_t c_white  = nx4_rgb565(240, 244, 248);
    const uint16_t c_amber  = nx4_rgb565(255, 196,  48);
    const uint16_t c_green  = nx4_rgb565(48,  224, 112);
    const uint16_t c_cyan   = nx4_rgb565(56,  216, 240);
    const uint16_t c_off    = nx4_rgb565(42,   52,  68);

    nx4_fb_clear(&ctx, c_bg);
    nx4_fb_rect(&ctx, 0, 0, 640, 44, c_panel);
    nx4_fb_text(&ctx, 16, 12, "NEXYS 4 DDR RV32IMA-SV32 100MHZ", 3, c_amber, c_panel);

    /* 外框与标题 */
    nx4_fb_frame(&ctx, 16,  60, 608, 108, 2, c_border);
    nx4_fb_text(&ctx,  28,  70, "LED[15:0]  BTNL/R=MOVE  BTNU=AUTO  BTNC=SW  BTND=EXIT", 2, c_white, c_bg);

    nx4_fb_frame(&ctx, 16, 184, 340, 140, 2, c_border);
    nx4_fb_text(&ctx,  28, 194, "SWITCHES SW[7:0]", 2, c_white, c_bg);

    nx4_fb_frame(&ctx, 372, 184, 252, 260, 2, c_border);
    nx4_fb_text(&ctx,  388, 194, "5-WAY BUTTONS", 2, c_white, c_bg);

    nx4_fb_frame(&ctx, 16, 340, 340, 104, 2, c_border);
    nx4_fb_text(&ctx,  28, 352, "7-SEG MONITOR", 2, c_white, c_bg);

    nx4_led_enable(&ctx, 0xFFFFu);

    int      led_pos   = 0;
    int      led_dir   = 1;
    int      auto_mode = 1;
    uint8_t  prev_btn  = 0;
    uint32_t frame     = 0;
    char     buf[40];

    while (!g_stop) {
        uint8_t sw  = nx4_sw_read(&ctx);
        uint8_t btn = nx4_btn_read(&ctx);
        uint8_t rising = (uint8_t)(btn & ~prev_btn);
        prev_btn = btn;

        if (rising & NX4_BTN_D) break;
        if (rising & NX4_BTN_U) auto_mode = !auto_mode;
        if (rising & NX4_BTN_L) { auto_mode = 0; led_pos = (led_pos + 1) & 15; }
        if (rising & NX4_BTN_R) { auto_mode = 0; led_pos = (led_pos + 15) & 15; }

        if (auto_mode && (frame % 3u == 0u)) {
            led_pos += led_dir;
            if (led_pos >= 15) { led_pos = 15; led_dir = -1; }
            if (led_pos <= 0)  { led_pos = 0;  led_dir =  1; }
        }

        uint16_t led_val = (btn & NX4_BTN_C)
            ? (uint16_t)(((uint16_t)sw << 8) | sw)
            : (uint16_t)(1u << led_pos);
        nx4_led_write(&ctx, led_val);
        nx4_seg_set_dec(&ctx, frame, 0x00u);

        /* 绘制 LED[15:0] */
        for (int i = 0; i < 16; ++i) {
            int bit = 15 - i;
            int bx  = 28 + i * 36;
            uint16_t c = (led_val & (1u << bit)) ? c_green : c_off;
            nx4_fb_rect(&ctx, bx, 104, 28, 42, c);
        }

        /* 绘制 SW[7:0] */
        for (int i = 0; i < 8; ++i) {
            int bit = 7 - i;
            int bx  = 28 + i * 39;
            int on  = (sw >> bit) & 1;
            nx4_fb_rect(&ctx, bx, 232, 30, 72, c_off);
            nx4_fb_rect(&ctx, bx + 4, on ? 236 : 270, 22, 30, on ? c_amber : c_border);
        }

        /* 绘制 5 向按键十字盘 */
        nx4_fb_rect(&ctx, 474, 236, 48, 48, (btn & NX4_BTN_U) ? c_cyan : c_off);
        nx4_fb_rect(&ctx, 474, 300, 48, 48, (btn & NX4_BTN_C) ? c_amber : c_off);
        nx4_fb_rect(&ctx, 474, 364, 48, 48, (btn & NX4_BTN_D) ? c_cyan : c_off);
        nx4_fb_rect(&ctx, 410, 300, 48, 48, (btn & NX4_BTN_L) ? c_cyan : c_off);
        nx4_fb_rect(&ctx, 538, 300, 48, 48, (btn & NX4_BTN_R) ? c_cyan : c_off);
        nx4_fb_text(&ctx, 492, 252, "U", 2, c_bg, (btn & NX4_BTN_U) ? c_cyan : c_off);
        nx4_fb_text(&ctx, 492, 316, "C", 2, c_bg, (btn & NX4_BTN_C) ? c_amber : c_off);
        nx4_fb_text(&ctx, 492, 380, "D", 2, c_bg, (btn & NX4_BTN_D) ? c_cyan : c_off);
        nx4_fb_text(&ctx, 428, 316, "L", 2, c_bg, (btn & NX4_BTN_L) ? c_cyan : c_off);
        nx4_fb_text(&ctx, 556, 316, "R", 2, c_bg, (btn & NX4_BTN_R) ? c_cyan : c_off);

        /* 状态文字 */
        snprintf(buf, sizeof(buf), "FRAME: %07u", frame);
        nx4_fb_text(&ctx, 28, 386, buf, 2, c_cyan, c_bg);
        snprintf(buf, sizeof(buf), "SW=%02X  BTN=%02X", (unsigned)sw, (unsigned)btn);
        nx4_fb_text(&ctx, 28, 414, buf, 2, c_amber, c_bg);

        ++frame;
        usleep(33000); /* ~30 FPS 刷新 */
    }

    /* 优雅退出：恢复硬件默认实时 PC 数码管与诊断 LED */
    nx4_led_release(&ctx);
    nx4_seg_auto_pc(&ctx);
    nx4_close(&ctx);
    printf("[nx4_board_demo] Exited cleanly after %u frames.\n", frame);
    return 0;
}
