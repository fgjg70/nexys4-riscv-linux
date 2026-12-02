/* ============================================================================
 * sw/linux/nx4_term/nx4_term.c — Nexys 4 DDR 800x600 SVGA UTF-8 Chinese + Pinyin
 *                                ANSI Color Standalone Linux Terminal
 * ----------------------------------------------------------------------------
 * Targets:
 *   - Hardware: 800x600@60Hz RGB565 framebuffer @ 0x87F0_0000 (937.5 KiB),
 *               VGA MMIO @ 0x1000_2000, PS/2 Keyboard MMIO @ 0x1000_5000.
 *   - Layout  : Top bar (24 px) + Terminal 100 cols x 33 rows (8x16 ASCII,
 *               16x16 GB2312 CJK) + Bottom Pinyin IME bar (44 px).
 *   - Build   : Supports both RV32IMA freestanding (-nostdlib + start.S) and
 *               host unit/visual test harness (-DNX4_TERM_HOST_TEST).
 * ============================================================================ */

#include "ascii_font8x16.h"
#include "ui_glyphs8x16.h"
#include "zh_font16.h"
#include "nx4_kbd.h"
#include "nx4_ime.h"

#define FB_WIDTH       800
#define FB_HEIGHT      600
#define FB_PAGE_OFF    0x87F00u

#define TOP_BAR_H      24
#define TERM_Y0        26
#define CELL_W         8
#define CELL_H         16
#define COLS           100
#define ROWS           33      /* 33 * 16 = 528 px -> y = 26..553 */
#define IME_BAR_Y      556
#define IME_BAR_H      44      /* y = 556..599 */

#define CELL_HALF      0
#define CELL_WIDE_L    1
#define CELL_WIDE_R    2

#define RGB565(r, g, b) ((u16)((((u32)(r) & 0xF8u) << 8) | (((u32)(g) & 0xFCu) << 3) | ((u32)(b) >> 3)))

/* Modern dark ANSI 16-color palette + UI chrome colors (indices 16..23) */
#define CLR_DEFAULT_FG 7
#define CLR_DEFAULT_BG 16
#define CLR_UI_TOP_BG  17
#define CLR_UI_IME_BG  18
#define CLR_UI_BORDER  19
#define CLR_UI_EN_BG   20
#define CLR_UI_ZH_BG   21
#define CLR_UI_HILITE  22
#define CLR_UI_MUTED   23

static const u16 palette[24] = {
    /* 0..7 standard ANSI */
    RGB565( 24,  28,  38), /* 0  black */
    RGB565(240,  96, 108), /* 1  red */
    RGB565(120, 218, 132), /* 2  green */
    RGB565(238, 196, 102), /* 3  yellow */
    RGB565(106, 168, 250), /* 4  blue */
    RGB565(204, 146, 248), /* 5  magenta */
    RGB565( 96, 214, 224), /* 6  cyan */
    RGB565(228, 235, 244), /* 7  white (default fg) */
    /* 8..15 bright ANSI */
    RGB565(106, 118, 140), /* 8  bright black / gray */
    RGB565(255, 128, 138), /* 9  bright red */
    RGB565(156, 242, 160), /* 10 bright green */
    RGB565(255, 224, 130), /* 11 bright yellow */
    RGB565(142, 196, 255), /* 12 bright blue */
    RGB565(228, 178, 255), /* 13 bright magenta */
    RGB565(138, 240, 248), /* 14 bright cyan */
    RGB565(255, 255, 255), /* 15 bright white */
    /* 16..23 UI theme */
    RGB565( 15,  20,  30), /* 16 terminal bg (#0F141E) */
    RGB565( 22,  34,  54), /* 17 top bar bg (#162236) */
    RGB565( 19,  27,  43), /* 18 IME bar bg (#131B2B) */
    RGB565( 48,  68, 100), /* 19 divider border */
    RGB565( 42,  92, 168), /* 20 [EN] badge bg */
    RGB565( 26, 138,  86), /* 21 [ZH] badge bg */
    RGB565( 40,  72, 118), /* 22 active candidate highlight bg */
    RGB565(142, 160, 186), /* 23 muted hint text */
};

typedef struct {
    u16 ch;
    u16 fg;     /* RGB565 foreground */
    u16 bg;     /* RGB565 background */
    u8  kind;
    u8  pad;
} term_cell_t;

static volatile u16 *fb;
static term_cell_t screen[ROWS][COLS];
static int row, col;
static u16 cur_fg_rgb, cur_bg_rgb;
static int cur_fg_ansi;  /* 0..7 if standard ANSI fg, -1 if custom/truecolor */
static int cur_bold, cur_dim, cur_rev;

static int esc_state, esc_val, esc_argc;
static int esc_args[16];

/* Streaming UTF-8 decoder state */
static u32 utf8_cp;
static int utf8_need;

static ime_state_t ime;

static u16 ansi256_to_rgb565(int idx) {
    if (idx < 0) idx = 0;
    if (idx < 16) return palette[idx];
    if (idx < 232) {
        int c = idx - 16;
        int r = (c / 36) % 6;
        int g = (c / 6) % 6;
        int b = c % 6;
        int rv = r ? (55 + r * 40) : 0;
        int gv = g ? (55 + g * 40) : 0;
        int bv = b ? (55 + b * 40) : 0;
        return RGB565(rv, gv, bv);
    }
    int v = 8 + (idx - 232) * 10;
    if (v > 255) v = 255;
    return RGB565(v, v, v);
}

static u16 dim_rgb565(u16 fg, u16 bg) {
    u32 fr = (fg >> 11) & 0x1Fu, fg6 = (fg >> 5) & 0x3Fu, fb5 = fg & 0x1Fu;
    u32 br = (bg >> 11) & 0x1Fu, bg6 = (bg >> 5) & 0x3Fu, bb5 = bg & 0x1Fu;
    u32 r  = (fr * 5 + br * 3) / 8;
    u32 g  = (fg6 * 5 + bg6 * 3) / 8;
    u32 b  = (fb5 * 5 + bb5 * 3) / 8;
    return (u16)((r << 11) | (g << 5) | b);
}

/* ---- Low-level framebuffer drawing ---- */
static void fb_fill_rect(int x, int y, int w, int h, u16 color) {
    if (x < 0) { w += x; x = 0; }
    if (y < 0) { h += y; y = 0; }
    if (x + w > FB_WIDTH)  w = FB_WIDTH  - x;
    if (y + h > FB_HEIGHT) h = FB_HEIGHT - y;
    if (w <= 0 || h <= 0) return;
    for (int j = 0; j < h; j++) {
        volatile u16 *dst = fb + (y + j) * FB_WIDTH + x;
        for (int i = 0; i < w; i++) dst[i] = color;
    }
}

/* Binary search 16x16 CJK glyph table; returns index or -1 */
static int find_zh_glyph(u16 cp) {
    int lo = 0, hi = ZH_FONT_COUNT - 1;
    while (lo <= hi) {
        int mid = (lo + hi) >> 1;
        u16 v = zh_font_cp[mid];
        if (v == cp) return mid;
        if (v < cp) lo = mid + 1;
        else        hi = mid - 1;
    }
    return -1;
}

static void draw_bitmap_8x16(int x, int y, const unsigned char *bmp, u16 fg, u16 bg) {
    for (int j = 0; j < 16; j++) {
        u8 bits = bmp[j];
        volatile u16 *dst = fb + (y + j) * FB_WIDTH + x;
        for (int i = 0; i < 8; i++) {
            dst[i] = (bits & (0x80u >> i)) ? fg : bg;
        }
    }
}

static void draw_ascii_8x16(int x, int y, u8 c, u16 fg, u16 bg) {
    const unsigned char *bmp = (c >= 0x20 && c <= 0x7E) ? ascii_font8x16[c - 0x20] : ascii_font8x16[0];
    draw_bitmap_8x16(x, y, bmp, fg, bg);
}

static void draw_zh_16x16(int x, int y, u16 cp, u16 fg, u16 bg) {
    int idx = find_zh_glyph(cp);
    if (idx < 0) {
        /* Fallback hollow box for unsupported Unicode codepoint */
        fb_fill_rect(x, y, 16, 16, bg);
        fb_fill_rect(x + 2, y + 2, 12, 1, fg);
        fb_fill_rect(x + 2, y + 13, 12, 1, fg);
        fb_fill_rect(x + 2, y + 2, 1, 12, fg);
        fb_fill_rect(x + 13, y + 2, 1, 12, fg);
        return;
    }
    const unsigned char *bmp = zh_font_bmp[idx];
    for (int j = 0; j < 16; j++) {
        u16 bits = (u16)(((u16)bmp[j * 2] << 8) | bmp[j * 2 + 1]);
        volatile u16 *dst = fb + (y + j) * FB_WIDTH + x;
        for (int i = 0; i < 16; i++) {
            dst[i] = (bits & (0x8000u >> i)) ? fg : bg;
        }
    }
}

/* Draw UTF-8 string at arbitrary pixel position (for top bar & IME bar); returns ending x */
static int draw_utf8_px(int x, int y, const char *s, u16 fg, u16 bg, int max_x) {
    const u8 *p = (const u8 *)s;
    while (*p && x < max_x) {
        u32 cp = 0;
        if (*p < 0x80) {
            cp = *p++;
            if (x + 8 > max_x) break;
            draw_ascii_8x16(x, y, (u8)cp, fg, bg);
            x += 8;
        } else if ((*p & 0xE0) == 0xC0 && p[1]) {
            cp = ((u32)(p[0] & 0x1F) << 6) | (p[1] & 0x3F);
            p += 2;
            int ui = find_ui_glyph8x16((u16)cp);
            if (ui >= 0) {
                if (x + 8 > max_x) break;
                draw_bitmap_8x16(x, y, ui_glyphs_8x16[ui].rows, fg, bg);
                x += 8;
            } else {
                if (x + 16 > max_x) break;
                draw_zh_16x16(x, y, (u16)cp, fg, bg);
                x += 16;
            }
        } else if ((*p & 0xF0) == 0xE0 && p[1] && p[2]) {
            cp = ((u32)(p[0] & 0x0F) << 12) | ((u32)(p[1] & 0x3F) << 6) | (p[2] & 0x3F);
            p += 3;
            int ui = find_ui_glyph8x16((u16)cp);
            if (ui >= 0) {
                if (x + 8 > max_x) break;
                draw_bitmap_8x16(x, y, ui_glyphs_8x16[ui].rows, fg, bg);
                x += 8;
            } else {
                if (x + 16 > max_x) break;
                draw_zh_16x16(x, y, (u16)cp, fg, bg);
                x += 16;
            }
        } else {
            p++;
        }
    }
    return x;
}

static int draw_u16_str_px(int x, int y, const u16 *cps, int len, u16 fg, u16 bg, int max_x) {
    for (int i = 0; i < len && x < max_x; i++) {
        if (cps[i] < 0x80) {
            if (x + 8 > max_x) break;
            draw_ascii_8x16(x, y, (u8)cps[i], fg, bg);
            x += 8;
        } else {
            if (x + 16 > max_x) break;
            draw_zh_16x16(x, y, cps[i], fg, bg);
            x += 16;
        }
    }
    return x;
}

static int is_wide_cp(u32 cp) {
    if (cp >= 0x1100 && cp <= 0xFFFF) {
        if (cp >= 0x2000 && cp <= 0x206F) return 1; /* CJK quotes/dashes */
        if (cp >= 0x2190 && cp <= 0x27BF) return 1; /* arrows/math/symbols */
        if (cp >= 0x2E80 && cp <= 0x9FFF) return 1; /* CJK radicals/punct/Hanzi */
        if (cp >= 0xF900 && cp <= 0xFAFF) return 1;
        if (cp >= 0xFE30 && cp <= 0xFE6F) return 1;
        if (cp >= 0xFF00 && cp <= 0xFFEF) return 1; /* full-width ASCII/punct */
    }
    return 0;
}

/* ---- Terminal cell rendering & wide-char safety ---- */
static void draw_cell(int r, int c) {
    if (r < 0 || r >= ROWS || c < 0 || c >= COLS) return;
    term_cell_t *cell = &screen[r][c];
    if (cell->kind == CELL_WIDE_R) {
        if (c > 0 && screen[r][c - 1].kind == CELL_WIDE_L) {
            draw_cell(r, c - 1);
            return;
        }
        draw_ascii_8x16(c * CELL_W, TERM_Y0 + r * CELL_H, ' ', palette[CLR_DEFAULT_FG], palette[CLR_DEFAULT_BG]);
        return;
    }
    u16 fg = cell->fg;
    u16 bg = cell->bg;
    int px = c * CELL_W;
    int py = TERM_Y0 + r * CELL_H;
    if (cell->kind == CELL_WIDE_L) {
        draw_zh_16x16(px, py, cell->ch, fg, bg);
    } else if (cell->ch >= 0x80) {
        int ui = find_ui_glyph8x16(cell->ch);
        if (ui >= 0) draw_bitmap_8x16(px, py, ui_glyphs_8x16[ui].rows, fg, bg);
        else         draw_ascii_8x16(px, py, '?', fg, bg);
    } else {
        u8 ch = (cell->ch >= 0x20 && cell->ch <= 0x7E) ? (u8)cell->ch : ' ';
        draw_ascii_8x16(px, py, ch, fg, bg);
    }
}

static void clear_cell_raw(int r, int c) {
    screen[r][c].ch   = 0;
    screen[r][c].fg   = palette[CLR_DEFAULT_FG];
    screen[r][c].bg   = palette[CLR_DEFAULT_BG];
    screen[r][c].kind = CELL_HALF;
}

/* Safely break any wide character occupying (r, c) before overwriting */
static void break_wide_at(int r, int c) {
    if (r < 0 || r >= ROWS || c < 0 || c >= COLS) return;
    if (screen[r][c].kind == CELL_WIDE_L && c + 1 < COLS && screen[r][c + 1].kind == CELL_WIDE_R) {
        clear_cell_raw(r, c);
        clear_cell_raw(r, c + 1);
        draw_cell(r, c);
        draw_cell(r, c + 1);
    } else if (screen[r][c].kind == CELL_WIDE_R && c > 0 && screen[r][c - 1].kind == CELL_WIDE_L) {
        clear_cell_raw(r, c - 1);
        clear_cell_raw(r, c);
        draw_cell(r, c - 1);
        draw_cell(r, c);
    }
}

static void draw_cursor(void) {
    if (row < 0 || row >= ROWS || col < 0 || col >= COLS) return;
    int w = (screen[row][col].kind == CELL_WIDE_L) ? 16 : 8;
    fb_fill_rect(col * CELL_W, TERM_Y0 + row * CELL_H + 14, w, 2, palette[14]);
}

static void erase_cursor(void) {
    if (row < 0 || row >= ROWS || col < 0 || col >= COLS) return;
    draw_cell(row, col);
}

/* ---- Top status bar & bottom Pinyin IME bar ---- */
static void draw_top_bar(void) {
    u16 bar_bg = palette[CLR_UI_TOP_BG];
    fb_fill_rect(0, 0, FB_WIDTH, TOP_BAR_H, bar_bg);
    fb_fill_rect(0, TOP_BAR_H, FB_WIDTH, 1, palette[CLR_UI_BORDER]);
    fb_fill_rect(0, TOP_BAR_H + 1, FB_WIDTH, 1, palette[CLR_DEFAULT_BG]);

    draw_utf8_px(10, 4, "Nexys 4 DDR \xC2\xB7 RV32IMA 100MHz \xC2\xB7 800x600 \xE4\xB8\xAD\xE6\x96\x87\xE7\xBB\x88\xE7\xAB\xAF",
                 palette[15], bar_bg, 640);

    if (ime.enabled) {
        fb_fill_rect(688, 2, 102, 20, palette[CLR_UI_ZH_BG]);
        draw_utf8_px(698, 4, "[\xE6\x8B\xBC \xE4\xB8\xAD\xE6\x96\x87]", palette[15], palette[CLR_UI_ZH_BG], 788);
    } else {
        fb_fill_rect(688, 2, 102, 20, palette[CLR_UI_EN_BG]);
        draw_utf8_px(698, 4, "[EN \xE8\x8B\xB1\xE6\x96\x87]", palette[15], palette[CLR_UI_EN_BG], 788);
    }
}

static int append_uint(char *buf, int pos, int val) {
    char tmp[12];
    int n = 0;
    if (val <= 0) { buf[pos++] = '0'; return pos; }
    while (val > 0 && n < 11) { tmp[n++] = (char)('0' + (val % 10)); val /= 10; }
    while (n > 0) buf[pos++] = tmp[--n];
    return pos;
}

static void draw_ime_bar(void) {
    u16 bg = palette[CLR_UI_IME_BG];
    fb_fill_rect(0, IME_BAR_Y - 2, FB_WIDTH, 1, palette[CLR_DEFAULT_BG]);
    fb_fill_rect(0, IME_BAR_Y - 1, FB_WIDTH, 1, palette[CLR_UI_BORDER]);
    fb_fill_rect(0, IME_BAR_Y, FB_WIDTH, IME_BAR_H, bg);

    int y1 = IME_BAR_Y + 4;
    int y2 = IME_BAR_Y + 24;

    if (!ime.enabled) {
        draw_utf8_px(10, y1,
            "[EN] \xE6\x8C\x89 Ctrl+Space / F9 / \xE5\x8F\xB3Shift \xE5\x88\x87\xE6\x8D\xA2\xE4\xB8\xAD\xE6\x96\x87\xE6\x8B\xBC\xE9\x9F\xB3\xE8\xBE\x93\xE5\x85\xA5\xE6\xB3\x95",
            palette[CLR_UI_MUTED], bg, FB_WIDTH - 10);
        draw_utf8_px(10, y2,
            "100x33 UTF-8 \xE5\xBD\xA9\xE8\x89\xB2\xE7\xBB\x88\xE7\xAB\xAF | GB2312 16x16 \xE5\xAD\x97\xE5\xBA\x93\xE5\xB0\xB1\xE7\xBB\xAA | 800x600@60Hz SVGA",
            palette[8], bg, FB_WIDTH - 10);
        return;
    }

    /* Chinese Pinyin active — Row 1: compose buffer + page info */
    int x = draw_utf8_px(10, y1, "[\xE6\x8B\xBC] ", palette[10], bg, 80);
    if (ime.py_len == 0) {
        draw_utf8_px(x, y1,
            "\xE8\xAF\xB7\xE8\xBE\x93\xE5\x85\xA5\xE6\x8B\xBC\xE9\x9F\xB3 (a-z) | Space/1-9 \xE9\x80\x89\xE5\xAD\x97 | -/= \xE7\xBF\xBB\xE9\xA1\xB5 | Enter \xE7\x9B\xB4\xE8\xBE\x93\xE8\x8B\xB1\xE6\x96\x87",
            palette[CLR_UI_MUTED], bg, FB_WIDTH - 10);
        draw_utf8_px(10, y2,
            "\xE6\x94\xAF\xE6\x8C\x81\xE8\xAF\x8D\xE7\xBB\x84\xE4\xB8\x8E\xE8\xBF\x9E\xE6\x8B\xBC (\xE4\xBE\x8B: zhongwen / kaifaban / nihaoshijie) | Ctrl+Space \xE5\x88\x87\xE8\x8B\xB1\xE6\x96\x87",
            palette[8], bg, FB_WIDTH - 10);
        return;
    }

    x = draw_utf8_px(x, y1, ime.py, palette[11], bg, 340);
    fb_fill_rect(x + 3, y1 + 2, 2, 12, palette[14]);
    x += 14;

    int total_pages = (ime.cand_count + IME_PAGE_SIZE - 1) / IME_PAGE_SIZE;
    if (total_pages < 1) total_pages = 1;
    char info[64];
    int pos = 0;
    info[pos++] = '(';
    pos = append_uint(info, pos, ime.page + 1);
    info[pos++] = '/';
    pos = append_uint(info, pos, total_pages);
    info[pos++] = ')';
    info[pos++] = ' ';
    info[pos] = 0;
    x = draw_utf8_px(x, y1, info, palette[6], bg, 480);
    draw_utf8_px(x, y1, "Space/1-9:\xE9\x80\x89  -/=:\xE7\xBF\xBB\xE9\xA1\xB5  Esc:\xE5\x8F\x96\xE6\xB6\x88  Enter:\xE8\x8B\xB1\xE6\x96\x87",
                 palette[CLR_UI_MUTED], bg, FB_WIDTH - 10);

    /* Row 2: up to 9 numbered candidates */
    int base = ime.page * IME_PAGE_SIZE;
    int cx = 10;
    if (ime.cand_count == 0) {
        draw_utf8_px(10, y2, "(\xE6\x97\xA0\xE5\x8C\xB9\xE9\x85\x8D\xE5\x80\x99\xE9\x80\x89\xEF\xBC\x8C\xE6\x8C\x89 Enter \xE7\x9B\xB4\xE6\x8E\xA5\xE8\xBE\x93\xE5\x85\xA5\xE5\xAD\x97\xE6\xAF\x8D)",
                     palette[CLR_UI_MUTED], bg, FB_WIDTH - 10);
        return;
    }
    for (int i = 0; i < IME_PAGE_SIZE && (base + i) < ime.cand_count; i++) {
        const ime_cand_t *c = &ime.cands[base + i];
        int item_w = 16 + c->len * 16 + 8;
        if (cx + item_w > FB_WIDTH - 8) break;
        u16 item_bg = (i == 0) ? palette[CLR_UI_HILITE] : bg;
        u16 num_fg  = (i == 0) ? palette[11] : palette[6];
        u16 txt_fg  = (i == 0) ? palette[15] : palette[7];
        if (i == 0) fb_fill_rect(cx - 2, y2 - 1, item_w - 2, 18, item_bg);
        char num[3] = { (char)('1' + i), '.', 0 };
        cx = draw_utf8_px(cx, y2, num, num_fg, item_bg, FB_WIDTH - 8);
        cx = draw_u16_str_px(cx, y2, c->cp, c->len, txt_fg, item_bg, FB_WIDTH - 8);
        cx += 10;
    }
}

/* ---- Terminal scroll, erase, ANSI CSI/SGR & UTF-8 engine ---- */
static void scroll_up(void) {
    for (int r = 1; r < ROWS; r++) {
        for (int c = 0; c < COLS; c++) screen[r - 1][c] = screen[r][c];
    }
    for (int c = 0; c < COLS; c++) clear_cell_raw(ROWS - 1, c);

    /* Fast 32-bit aligned framebuffer scroll (2 pixels per u32 copy) */
    int move_rows = (ROWS - 1) * CELL_H;
    int words_per_row = FB_WIDTH / 2;
    for (int py = 0; py < move_rows; py++) {
        volatile u32 *dst = (volatile u32 *)(fb + (TERM_Y0 + py) * FB_WIDTH);
        volatile u32 *src = (volatile u32 *)(fb + (TERM_Y0 + py + CELL_H) * FB_WIDTH);
        for (int x = 0; x < words_per_row; x++) dst[x] = src[x];
    }
    fb_fill_rect(0, TERM_Y0 + (ROWS - 1) * CELL_H, FB_WIDTH, CELL_H, palette[CLR_DEFAULT_BG]);
}

static void line_feed(void) {
    if (row >= ROWS - 1) scroll_up();
    else row++;
}

static void erase_range_line(int r, int c0, int c1) {
    if (c0 < 0) c0 = 0;
    if (c1 >= COLS) c1 = COLS - 1;
    if (c0 > c1) return;
    break_wide_at(r, c0);
    break_wide_at(r, c1);
    for (int c = c0; c <= c1; c++) {
        clear_cell_raw(r, c);
        draw_cell(r, c);
    }
}

static void handle_sgr(void) {
    int count = esc_argc + 1;
    for (int i = 0; i < count; i++) {
        int v = esc_args[i];
        if (v == 0) {
            cur_fg_rgb  = palette[CLR_DEFAULT_FG];
            cur_bg_rgb  = palette[CLR_DEFAULT_BG];
            cur_fg_ansi = CLR_DEFAULT_FG;
            cur_bold = cur_dim = cur_rev = 0;
        } else if (v == 1) {
            cur_bold = 1;
        } else if (v == 2) {
            cur_dim = 1;
        } else if (v == 22) {
            cur_bold = 0;
            cur_dim = 0;
        } else if (v == 7) {
            cur_rev = 1;
        } else if (v == 27) {
            cur_rev = 0;
        } else if (v >= 30 && v <= 37) {
            cur_fg_ansi = v - 30;
            cur_fg_rgb  = palette[cur_fg_ansi];
        } else if (v == 38 && i + 1 < count) {
            if (esc_args[i + 1] == 5 && i + 2 < count) {
                cur_fg_ansi = -1;
                cur_fg_rgb  = ansi256_to_rgb565(esc_args[i + 2]);
                i += 2;
            } else if (esc_args[i + 1] == 2 && i + 4 < count) {
                cur_fg_ansi = -1;
                cur_fg_rgb  = RGB565(esc_args[i + 2], esc_args[i + 3], esc_args[i + 4]);
                i += 4;
            }
        } else if (v == 39) {
            cur_fg_ansi = CLR_DEFAULT_FG;
            cur_fg_rgb  = palette[CLR_DEFAULT_FG];
        } else if (v >= 40 && v <= 47) {
            cur_bg_rgb = palette[v - 40];
        } else if (v == 48 && i + 1 < count) {
            if (esc_args[i + 1] == 5 && i + 2 < count) {
                cur_bg_rgb = ansi256_to_rgb565(esc_args[i + 2]);
                i += 2;
            } else if (esc_args[i + 1] == 2 && i + 4 < count) {
                cur_bg_rgb = RGB565(esc_args[i + 2], esc_args[i + 3], esc_args[i + 4]);
                i += 4;
            }
        } else if (v == 49) {
            cur_bg_rgb = palette[CLR_DEFAULT_BG];
        } else if (v >= 90 && v <= 97) {
            cur_fg_ansi = -1;
            cur_fg_rgb  = palette[8 + (v - 90)];
        } else if (v >= 100 && v <= 107) {
            cur_bg_rgb = palette[8 + (v - 100)];
        }
    }
}

static void handle_csi(char cmd) {
    int n = esc_args[0] ? esc_args[0] : 1;
    if (cmd == 'A') { row -= n; if (row < 0) row = 0; }
    else if (cmd == 'B') { row += n; if (row >= ROWS) row = ROWS - 1; }
    else if (cmd == 'C') { col += n; if (col >= COLS) col = COLS - 1; }
    else if (cmd == 'D') { col -= n; if (col < 0) col = 0; }
    else if (cmd == 'G') { col = n - 1; if (col < 0) col = 0; if (col >= COLS) col = COLS - 1; }
    else if (cmd == 'H' || cmd == 'f') {
        row = (esc_args[0] ? esc_args[0] : 1) - 1;
        col = (esc_args[1] ? esc_args[1] : 1) - 1;
        if (row < 0) row = 0;
        if (row >= ROWS) row = ROWS - 1;
        if (col < 0) col = 0;
        if (col >= COLS) col = COLS - 1;
    } else if (cmd == 'K') {
        if (esc_args[0] == 1)      erase_range_line(row, 0, col);
        else if (esc_args[0] == 2) erase_range_line(row, 0, COLS - 1);
        else                       erase_range_line(row, col, COLS - 1);
    } else if (cmd == 'J') {
        int mode = esc_args[0];
        if (mode == 2) {
            for (int r = 0; r < ROWS; r++)
                for (int c = 0; c < COLS; c++) clear_cell_raw(r, c);
            fb_fill_rect(0, TERM_Y0, FB_WIDTH, ROWS * CELL_H, palette[CLR_DEFAULT_BG]);
        } else if (mode == 0) {
            erase_range_line(row, col, COLS - 1);
            for (int r = row + 1; r < ROWS; r++) erase_range_line(r, 0, COLS - 1);
        } else if (mode == 1) {
            for (int r = 0; r < row; r++) erase_range_line(r, 0, COLS - 1);
            erase_range_line(row, 0, col);
        }
    } else if (cmd == 'm') {
        handle_sgr();
    }
}

static void put_codepoint(u32 cp) {
    u16 fg = (cur_bold && cur_fg_ansi >= 0 && cur_fg_ansi < 8) ? palette[cur_fg_ansi + 8] : cur_fg_rgb;
    u16 bg = cur_bg_rgb;
    if (cur_dim) fg = dim_rgb565(fg, bg);
    if (cur_rev) { u16 t = fg; fg = bg; bg = t; }

    if ((cp >= 0x20 && cp < 0x7F) || (cp <= 0xFFFF && find_ui_glyph8x16((u16)cp) >= 0)) {
        break_wide_at(row, col);
        screen[row][col].ch   = (u16)cp;
        screen[row][col].fg   = fg;
        screen[row][col].bg   = bg;
        screen[row][col].kind = CELL_HALF;
        draw_cell(row, col);
        if (++col >= COLS) { col = 0; line_feed(); }
        return;
    }

    if (cp >= 0x80 && cp <= 0xFFFF) {
        if (is_wide_cp(cp)) {
            if (col >= COLS - 1) {
                break_wide_at(row, col);
                clear_cell_raw(row, col);
                draw_cell(row, col);
                col = 0;
                line_feed();
            }
            break_wide_at(row, col);
            break_wide_at(row, col + 1);
            screen[row][col].ch       = (u16)cp;
            screen[row][col].fg       = fg;
            screen[row][col].bg       = bg;
            screen[row][col].kind     = CELL_WIDE_L;
            screen[row][col + 1].ch   = 0;
            screen[row][col + 1].fg   = fg;
            screen[row][col + 1].bg   = bg;
            screen[row][col + 1].kind = CELL_WIDE_R;
            draw_cell(row, col);
            col += 2;
            if (col >= COLS) { col = 0; line_feed(); }
        } else {
            break_wide_at(row, col);
            screen[row][col].ch   = '?';
            screen[row][col].fg   = fg;
            screen[row][col].bg   = bg;
            screen[row][col].kind = CELL_HALF;
            draw_cell(row, col);
            if (++col >= COLS) { col = 0; line_feed(); }
        }
    }
}

static void put_terminal_byte(u8 b) {
    /* Active UTF-8 multi-byte continuation */
    if (utf8_need > 0) {
        if ((b & 0xC0) == 0x80) {
            utf8_cp = (utf8_cp << 6) | (b & 0x3F);
            if (--utf8_need == 0) put_codepoint(utf8_cp);
            return;
        }
        /* Malformed sequence: reset and re-process current byte */
        utf8_need = 0;
    }

    if (esc_state == 1) {
        if (b == '[') {
            esc_state = 2;
            esc_argc = 0;
            esc_val = 0;
            for (int i = 0; i < 16; i++) esc_args[i] = 0;
        } else {
            esc_state = 0;
        }
        return;
    }
    if (esc_state == 2) {
        if (b >= '0' && b <= '9') { esc_val = esc_val * 10 + (b - '0'); return; }
        if (b == ';') {
            if (esc_argc < 15) esc_args[esc_argc++] = esc_val;
            esc_val = 0;
            return;
        }
        if (b == '?' || b == '>') return;
        esc_args[esc_argc] = esc_val;
        handle_csi((char)b);
        esc_state = 0;
        return;
    }

    if (b == 27)   { esc_state = 1; return; }
    if (b == '\r') { col = 0; return; }
    if (b == '\n') { line_feed(); return; }
    if (b == '\b') { if (col > 0) col--; return; }
    if (b == '\t') { col = (col + 8) & ~7; if (col >= COLS) col = COLS - 1; return; }

    if (b >= 0x20 && b < 0x7F) {
        put_codepoint(b);
    } else if ((b & 0xE0) == 0xC0) {
        utf8_cp = b & 0x1F; utf8_need = 1;
    } else if ((b & 0xF0) == 0xE0) {
        utf8_cp = b & 0x0F; utf8_need = 2;
    } else if ((b & 0xF8) == 0xF0) {
        utf8_cp = b & 0x07; utf8_need = 3;
    }
}

static void puts_terminal(const char *s) {
    while (*s) put_terminal_byte((u8)*s++);
}

static void term_reset_state(void) {
    for (int r = 0; r < ROWS; r++)
        for (int c = 0; c < COLS; c++) clear_cell_raw(r, c);
    row = col = 0;
    cur_fg_rgb  = palette[CLR_DEFAULT_FG];
    cur_bg_rgb  = palette[CLR_DEFAULT_BG];
    cur_fg_ansi = CLR_DEFAULT_FG;
    cur_bold = cur_dim = cur_rev = 0;
    esc_state = esc_val = esc_argc = 0;
    utf8_cp = 0; utf8_need = 0;
    ime_init(&ime);
    nx4_kbd_reset();
}

static void term_init_screen(void) {
    fb_fill_rect(0, 0, FB_WIDTH, FB_HEIGHT, palette[CLR_DEFAULT_BG]);
    draw_top_bar();
    draw_ime_bar();
}

#ifndef NX4_TERM_HOST_TEST

/* ---- RV32 Linux raw syscall runtime (matches verified Linux 6.19.5 ABI) ---- */
#define AT_FDCWD (-100)
#define POLLIN   1
#define POLLERR  8
#define POLLHUP  16

struct pollfd  { int fd; short events, revents; };
struct winsize { u16 rows, cols, xpixel, ypixel; };

void *memcpy(void *dst, const void *src, unsigned int n) {
    u8 *d = (u8 *)dst;
    const u8 *s = (const u8 *)src;
    while (n--) *d++ = *s++;
    return dst;
}

void *memset(void *dst, int c, unsigned int n) {
    u8 *d = (u8 *)dst;
    while (n--) *d++ = (u8)c;
    return dst;
}

static long call6(long n, long x0, long x1, long x2, long x3, long x4, long x5) {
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

static long sc(long n, long a, long b, long c) { return call6(n, a, b, c, 0, 0, 0); }

static int open_pty(void) {
    int master = (int)sc(56, AT_FDCWD, (long)"/dev/ptmx", 2);
    if (master < 0) return master;
    int unlock = 0;
    if (sc(29, master, 0x40045431L, (long)&unlock) < 0) return -1;
    return master;
}

static void start_shell(int master) {
    int number = 0;
    char path[] = "/dev/pts/0000000000";
    char digits[12];
    int count = 0, offset = 9;
    sc(29, master, (long)0x80045430UL, (long)&number);
    do { digits[count++] = (char)('0' + (number % 10)); number /= 10; } while (number);
    while (count) path[offset++] = digits[--count];
    path[offset] = 0;

    sc(157, 0, 0, 0); /* setsid */
    int slave = (int)sc(56, AT_FDCWD, (long)path, 2);
    sc(29, slave, 0x540e, 0); /* TIOCSCTTY */
    struct winsize ws = { ROWS, COLS, FB_WIDTH, ROWS * CELL_H };
    sc(29, slave, 0x5414, (long)&ws); /* TIOCSWINSZ */
    sc(24, slave, 0, 0);
    sc(24, slave, 1, 0);
    sc(24, slave, 2, 0);
    sc(57, master, 0, 0);
    sc(57, slave, 0, 0);
    sc(49, (long)"/root", 0, 0);

    char *args[] = { (char *)"sh", (char *)"-i", 0 };
    char *env[]  = {
        (char *)"PATH=/bin:/sbin:/usr/bin:/usr/sbin",
        (char *)"HOME=/root",
        (char *)"TERM=xterm-256color",
        (char *)"LANG=C.UTF-8",
        (char *)"USER=root",
        0
    };
    sc(221, (long)"/bin/sh", (long)args, (long)env);
    sc(93, 127, 0, 0);
}

int main(void) {
    long fd = sc(56, AT_FDCWD, (long)"/dev/mem", 2);
    if (fd < 0) return 1;

    long fb_map = call6(222, 0, FB_WIDTH * FB_HEIGHT * 2, 3, 1, fd, FB_PAGE_OFF);
    if ((u32)fb_map >= 0xFFFFF001u) return (int)-fb_map;
    fb = (volatile u16 *)fb_map;

    long mmio = call6(222, 0, 0x4000, 3, 1, fd, 0x10002);
    if ((u32)mmio >= 0xFFFFF001u) return (int)-mmio;
    volatile u32 *vga = (volatile u32 *)mmio;
    volatile u32 *ps2 = (volatile u32 *)(mmio + 0x3000);
    sc(57, fd, 0, 0);

    ps2[1] = 0;    /* polling mode */
    ps2[0] = 0xF4; /* enable PS/2 keyboard scanning */

    term_reset_state();
    term_init_screen();
    vga[2] = 0x87F00000u; /* FB_BASE */
    vga[0] = 3u;          /* EN=1, MODE=1 (DDR2 RGB565 DMA) */

    puts_terminal("\033[1;36mNexys 4 DDR RV32IMA 100MHz \xE4\xB8\xAD\xE6\x96\x87\xE7\xBB\x88\xE7\xAB\xAF (800x600 SVGA)\033[0m\r\n");
    puts_terminal("\033[32m\xE6\x8F\x90\xE7\xA4\xBA: \xE6\x8C\x89 Ctrl+Space / F9 / \xE5\x8F\xB3Shift \xE5\x88\x87\xE6\x8D\xA2\xE4\xB8\xAD\xE6\x96\x87\xE6\x8B\xBC\xE9\x9F\xB3\xE8\xBE\x93\xE5\x85\xA5\xE6\xB3\x95\033[0m\r\n\r\n");

    int master = open_pty();
    if (master < 0) { puts_terminal("Cannot open PTY\r\n"); return 1; }
    long child = call6(220, 17, 0, 0, 0, 0, 0);
    if (child == 0) start_shell(master);
    if (child < 0)  { puts_terminal("Cannot fork shell\r\n"); return 1; }

    struct pollfd fds[1] = { { master, POLLIN, 0 } };
    char rbuf[256];
    char out_utf8[64];
    draw_cursor();

    for (;;) {
        for (int burst = 0; burst < 16; burst++) {
            u32 data = ps2[0];
            if (!(data & 0x8000u)) break;
            const char *key = nx4_kbd_byte((u8)data);
            if (!key) continue;
            int dirty = 0;
            int n = ime_process_key(&ime, key, out_utf8, &dirty);
            if (dirty) {
                draw_top_bar();
                draw_ime_bar();
            }
            if (n > 0) sc(64, master, (long)out_utf8, n);
        }

        long long timeout[2] = { 0, 15000000 }; /* 15 ms poll tick */
        long ready = call6(414, (long)fds, 1, (long)timeout, 0, 0, 0);
        if (ready == -4 || ready == 0) continue;
        if (ready < 0) break;

        if (fds[0].revents & POLLIN) {
            long n = sc(63, master, (long)rbuf, sizeof(rbuf));
            if (n <= 0) break;
            erase_cursor();
            for (long i = 0; i < n; i++) put_terminal_byte((u8)rbuf[i]);
            draw_cursor();
        }
        if (fds[0].revents & (POLLHUP | POLLERR)) break;
    }

    sc(57, master, 0, 0);
    char child_info[128];
    call6(95, 1, child, (long)child_info, 4, 0, 0);
    return 0;
}

#endif /* !NX4_TERM_HOST_TEST */
