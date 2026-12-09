#!/usr/bin/env python3
"""
sw/linux/nx4_term/test_nx4_term.py — Automated host regression & visual preview
for the 800x600 SVGA UTF-8 Chinese + Pinyin IME ANSI color terminal.
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent

HARNESS = r'''
#include <assert.h>
#include <stdio.h>
#include <string.h>

#define NX4_TERM_HOST_TEST
#include "nx4_term.c"

static u16 host_fb[FB_WIDTH * FB_HEIGHT];

static void feed_ps2_seq(const u8 *codes, int n, char *acc, int *acc_len) {
    char out[64];
    for (int i = 0; i < n; i++) {
        const char *k = nx4_kbd_byte(codes[i]);
        if (!k) continue;
        int dirty = 0;
        int m = ime_process_key(&ime, k, out, &dirty);
        if (dirty) { draw_top_bar(); draw_ime_bar(); }
        if (m > 0) {
            memcpy(acc + *acc_len, out, (size_t)m);
            *acc_len += m;
            acc[*acc_len] = 0;
        }
    }
}

static void feed_ascii_to_ime(const char *keys, char *acc, int *acc_len) {
    char out[64];
    char k[2] = {0, 0};
    for (int i = 0; keys[i]; i++) {
        k[0] = keys[i];
        int dirty = 0;
        int m = ime_process_key(&ime, k, out, &dirty);
        if (dirty) { draw_top_bar(); draw_ime_bar(); }
        if (m > 0) {
            memcpy(acc + *acc_len, out, (size_t)m);
            *acc_len += m;
            acc[*acc_len] = 0;
        }
    }
}

static void dump_ppm(const char *path) {
    FILE *f = fopen(path, "wb");
    assert(f != NULL);
    fprintf(f, "P6\n%d %d\n255\n", FB_WIDTH, FB_HEIGHT);
    for (int i = 0; i < FB_WIDTH * FB_HEIGHT; i++) {
        u16 px = host_fb[i];
        u8 r = (u8)(((px >> 11) & 0x1Fu) * 255 / 31);
        u8 g = (u8)(((px >>  5) & 0x3Fu) * 255 / 63);
        u8 b = (u8)(( px        & 0x1Fu) * 255 / 31);
        u8 rgb[3] = { r, g, b };
        fwrite(rgb, 1, 3, f);
    }
    fclose(f);
}

int main(int argc, char **argv) {
    fb = host_fb;

    /* ---- Test 1: Font lookup & UTF-8 wide-char placement + wrap + overwrite ---- */
    term_reset_state();
    term_init_screen();
    assert(find_zh_glyph(0x4E2D) >= 0); /* 中 */
    assert(find_zh_glyph(0x6587) >= 0); /* 文 */
    assert(find_zh_glyph(0x7BA1) >= 0); /* 管 */
    assert(find_zh_glyph(0xFF0C) >= 0); /* ， */
    assert(find_zh_glyph(0x3002) >= 0); /* 。 */

    puts_terminal("A\xE4\xB8\xAD\xE6\x96\x87" "B"); /* A中文B */
    assert(row == 0 && col == 6);
    assert(screen[0][0].ch == 'A'    && screen[0][0].kind == CELL_HALF);
    assert(screen[0][1].ch == 0x4E2D && screen[0][1].kind == CELL_WIDE_L);
    assert(screen[0][2].ch == 0      && screen[0][2].kind == CELL_WIDE_R);
    assert(screen[0][3].ch == 0x6587 && screen[0][3].kind == CELL_WIDE_L);
    assert(screen[0][4].ch == 0      && screen[0][4].kind == CELL_WIDE_R);
    assert(screen[0][5].ch == 'B'    && screen[0][5].kind == CELL_HALF);

    /* Overwriting right half of 中 must cleanly break both halves */
    puts_terminal("\033[1;3H!"); /* col index 2 (1-based col 3) */
    assert(screen[0][1].ch == 0   && screen[0][1].kind == CELL_HALF);
    assert(screen[0][2].ch == '!' && screen[0][2].kind == CELL_HALF);

    /* Wide char at last column (col 99) must wrap cleanly to next line */
    puts_terminal("\033[2;100H\xE4\xB8\xAD");
    assert(row == 2 && col == 2);
    assert(screen[1][99].ch == 0);
    assert(screen[2][0].ch == 0x4E2D && screen[2][0].kind == CELL_WIDE_L);
    assert(screen[2][1].kind == CELL_WIDE_R);

    /* ---- Test 2: ANSI 16-color, TrueColor RGB, 8x16 UI glyphs, CSI erase + fast scroll ---- */
    term_reset_state();
    term_init_screen();
    puts_terminal("\033[1;32mOK\033[0m");
    assert(screen[0][0].fg == palette[10] && screen[0][0].bg == palette[CLR_DEFAULT_BG]);
    assert(cur_fg_rgb == palette[CLR_DEFAULT_FG] && cur_bold == 0);

    /* TrueColor warm terracotta (#D97757) + 1-col rounded box glyph ╭─╮ + block art ▀▄█ + × (U+00D7) */
    puts_terminal("\033[38;2;217;119;87m\xE2\x95\xAD\xE2\x94\x80\xE2\x95\xAE\xE2\x96\x80\xE2\x96\x84\xE2\x96\x88\xC3\x97\033[0m");
    assert(screen[0][2].ch == 0x256D && screen[0][2].kind == CELL_HALF);
    assert(screen[0][2].fg == RGB565(217, 119, 87));
    assert(screen[0][3].ch == 0x2500 && screen[0][4].ch == 0x256E);
    assert(screen[0][5].ch == 0x2580 && screen[0][6].ch == 0x2584 && screen[0][7].ch == 0x2588);
    assert(screen[0][8].ch == 0x00D7 && screen[0][8].kind == CELL_HALF);
    assert(col == 9);

    /* OSC window-title sequences (BEL and ST terminated) must update title without leaking text */
    puts_terminal("\033]0;Nexys4 Title\007" "X" "\033]2;ST Title\033\\" "Y");
    assert(screen[0][9].ch == 'X' && screen[0][10].ch == 'Y' && col == 11);
    assert(strcmp(win_title, "ST Title") == 0);

    /* VT100 Alternate Screen Buffer (?1049h / ?1049l) must preserve & restore shell screen */
    static u16 pre_alt_fb[FB_WIDTH * FB_HEIGHT];
    win_title[0] = 0;
    draw_top_bar();
    memcpy(pre_alt_fb, host_fb, sizeof(pre_alt_fb));
    int saved_r = row, saved_c = col;
    puts_terminal("\033[?1049h\033]0;\xE2\x9C\xA6 Nexys4 Code\007" "ALT_APP");
    assert(in_alt_screen == 1 && screen[0][0].ch == 'A' && screen[0][6].ch == 'P');
    assert(strcmp(win_title, "\xE2\x9C\xA6 Nexys4 Code") == 0);
    puts_terminal("\033[?1049l");
    assert(in_alt_screen == 0 && row == saved_r && col == saved_c);
    assert(screen[0][9].ch == 'X' && screen[0][10].ch == 'Y');
    assert(memcmp(pre_alt_fb, host_fb, sizeof(pre_alt_fb)) == 0);

    /* Deferred burst-scroll must produce pixel-identical framebuffer to immediate rendering */
    static u16 ref_fb[FB_WIDTH * FB_HEIGHT];
    term_reset_state();
    term_init_screen();
    for (int i = 0; i < ROWS + 5; i++) {
        char line[64];
        snprintf(line, sizeof(line), "\033[38;2;96;214;224mBurst-%02d \xE4\xB8\xAD\xE6\x96\x87\033[0m\r\n", i);
        puts_terminal(line);
    }
    memcpy(ref_fb, host_fb, sizeof(ref_fb));

    term_reset_state();
    term_init_screen();
    fb_defer = 1;
    for (int i = 0; i < ROWS + 5; i++) {
        char line[64];
        snprintf(line, sizeof(line), "\033[38;2;96;214;224mBurst-%02d \xE4\xB8\xAD\xE6\x96\x87\033[0m\r\n", i);
        puts_terminal(line);
    }
    flush_dirty_rows();
    assert(memcmp(ref_fb, host_fb, sizeof(ref_fb)) == 0);

    term_reset_state();
    term_init_screen();
    puts_terminal("\033[2J\033[1;1H");
    for (int i = 0; i < ROWS + 3; i++) {
        char line[32];
        snprintf(line, sizeof(line), "Line-%02d\r\n", i);
        puts_terminal(line);
    }
    /* After 36 newlines on 33 rows, row 0 should hold "Line-04" and sb_count == 4 */
    assert(screen[0][5].ch == '0' && screen[0][6].ch == '4');
    assert(sb_count == 4 && view_off == 0);

    /* ---- Test 2b: Scrollback history & PgUp/PgDn/F7/F8/Shift+Up/Down navigation ---- */
    for (int i = 36; i < 80; i++) {
        char line[32];
        snprintf(line, sizeof(line), "Line-%02d\r\n", i);
        puts_terminal(line);
    }
    assert(sb_count == 48 && view_off == 0);
    /* PageUp (E0 7D) scrolls up 20 lines */
    const char *k_pgup = nx4_kbd_byte(0xE0); assert(k_pgup == NULL);
    k_pgup = nx4_kbd_byte(0x7D);
    assert(k_pgup != NULL && term_handle_nav_key(k_pgup) == 1 && view_off == 20);
    /* F7 (0x83) scrolls up another 20 lines */
    const char *k_f7 = nx4_kbd_byte(0x83);
    assert(k_f7 != NULL && term_handle_nav_key(k_f7) == 1 && view_off == 40);
    /* Shift+Up scrolls up 3 lines */
    nx4_kbd_byte(0x12); /* LShift down */
    nx4_kbd_byte(0xE0);
    const char *k_sup = nx4_kbd_byte(0x75);
    assert(k_sup != NULL && term_handle_nav_key(k_sup) == 1 && view_off == 43);
    nx4_kbd_byte(0xF0); nx4_kbd_byte(0x12); /* LShift up */
    /* Top row in history view at offset 43 should hold Line-05 (48 - 43 = 5) */
    assert(get_view_row(0)[5].ch == '0' && get_view_row(0)[6].ch == '5');
    /* PageDown (E0 7A) + F8 (0x0A) + Esc snap cleanly back to bottom */
    nx4_kbd_byte(0xE0);
    assert(term_handle_nav_key(nx4_kbd_byte(0x7A)) == 1 && view_off == 23);
    assert(term_handle_nav_key(nx4_kbd_byte(0x0A)) == 1 && view_off == 3);
    assert(term_handle_nav_key("\x1b") == 1 && view_off == 0);

    /* ---- Test 3: PS/2 keyboard scancode IME shortcuts ---- */
    term_reset_state();
    term_init_screen();
    char acc[512]; int acc_len = 0; acc[0] = 0;

    /* Ctrl+Space toggles ZH mode on */
    const u8 ctrl_space[] = { 0x14, 0x29, 0xF0, 0x29, 0xF0, 0x14 };
    feed_ps2_seq(ctrl_space, 6, acc, &acc_len);
    assert(ime.enabled == 1);

    /* Right Shift + 'a' must type 'A' (not toggle IME!) */
    const u8 rshift_a[] = { 0x59, 0x1C, 0xF0, 0x1C, 0xF0, 0x59 };
    feed_ps2_seq(rshift_a, 6, acc, &acc_len);
    assert(ime.enabled == 1);
    assert(strcmp(acc, "A") == 0);

    /* Right Shift quick tap toggles ZH mode off */
    const u8 rshift_tap[] = { 0x59, 0xF0, 0x59 };
    feed_ps2_seq(rshift_tap, 3, acc, &acc_len);
    assert(ime.enabled == 0);

    /* F9 toggles ZH mode back on */
    const u8 f9_key[] = { 0x01, 0xF0, 0x01 };
    feed_ps2_seq(f9_key, 3, acc, &acc_len);
    assert(ime.enabled == 1);

    /* ---- Test 4: Pinyin IME phrase, continuous sentence, polyphone, pagination, punct ---- */
    acc_len = 0; acc[0] = 0;
    feed_ascii_to_ime("nihao ", acc, &acc_len);
    assert(strcmp(acc, "\xE4\xBD\xA0\xE5\xA5\xBD") == 0); /* 你好 */

    acc_len = 0; acc[0] = 0;
    feed_ascii_to_ime("zhongwen1", acc, &acc_len);
    assert(strcmp(acc, "\xE4\xB8\xAD\xE6\x96\x87") == 0); /* 中文 */

    /* Continuous multi-word sentence: "nihaoshijie" -> Space -> "你好", Space -> "世界" */
    acc_len = 0; acc[0] = 0;
    feed_ascii_to_ime("nihaoshijie", acc, &acc_len);
    assert(ime.py_len == 11 && ime.cand_count > 0);
    feed_ascii_to_ime(" ", acc, &acc_len);
    assert(strcmp(acc, "\xE4\xBD\xA0\xE5\xA5\xBD") == 0);
    assert(strcmp(ime.py, "shijie") == 0);
    feed_ascii_to_ime(" ", acc, &acc_len);
    assert(strcmp(acc, "\xE4\xBD\xA0\xE5\xA5\xBD\xE4\xB8\x96\xE7\x95\x8C") == 0); /* 你好世界 */
    assert(ime.py_len == 0);

    /* Domain phrases + 'v' for ü */
    acc_len = 0; acc[0] = 0;
    feed_ascii_to_ime("dianliang ", acc, &acc_len);
    feed_ascii_to_ime("kaifaban ", acc, &acc_len);
    feed_ascii_to_ime("lvse ", acc, &acc_len);
    feed_ascii_to_ime("shumaguan ", acc, &acc_len);
    assert(strcmp(acc,
        "\xE7\x82\xB9\xE4\xBA\xAE"     /* 点亮 */
        "\xE5\xBC\x80\xE5\x8F\x91\xE6\x9D\xBF" /* 开发板 */
        "\xE7\xBB\xBF\xE8\x89\xB2"     /* 绿色 */
        "\xE6\x95\xB0\xE7\xA0\x81\xE7\xAE\xA1" /* 数码管 */
    ) == 0);

    /* Pagination ('=' next page, '-' prev page, plus PgDn/PgUp) + Backspace + Esc + Enter */
    acc_len = 0; acc[0] = 0;
    feed_ascii_to_ime("shi", acc, &acc_len);
    assert(ime.cand_count > 18 && ime.page == 0);
    feed_ascii_to_ime("=", acc, &acc_len);
    assert(ime.page == 1);
    const u8 pgdn_seq[] = { 0xE0, 0x7A, 0xE0, 0xF0, 0x7A };
    feed_ps2_seq(pgdn_seq, 5, acc, &acc_len);
    assert(ime.page == 2);
    const u8 pgup_seq[] = { 0xE0, 0x7D, 0xE0, 0xF0, 0x7D };
    feed_ps2_seq(pgup_seq, 5, acc, &acc_len);
    assert(ime.page == 1);
    feed_ascii_to_ime("-", acc, &acc_len);
    assert(ime.page == 0);
    feed_ascii_to_ime("\x7f", acc, &acc_len); /* Backspace -> "sh" */
    assert(strcmp(ime.py, "sh") == 0);
    feed_ascii_to_ime("\x1b", acc, &acc_len); /* Esc -> cancel */
    assert(ime.py_len == 0);
    feed_ascii_to_ime("ls\r", acc, &acc_len); /* Enter commits raw ASCII "ls" */
    assert(strcmp(acc, "ls") == 0);

    /* Chinese punctuation in ZH mode when idle */
    acc_len = 0; acc[0] = 0;
    feed_ascii_to_ime(",.?!", acc, &acc_len);
    assert(strcmp(acc, "\xEF\xBC\x8C\xE3\x80\x82\xEF\xBC\x9F\xEF\xBC\x81") == 0); /* ，。？！ */

    /* ---- Test 5: Render a rich 800x600 visual showcase screenshot ---- */
    term_reset_state();
    ime.enabled = 1;
    term_init_screen();
    puts_terminal("\033[1;36m================================================================================\033[0m\r\n");
    puts_terminal("\033[1;33m  Nexys 4 DDR RV32IMA-Sv32 100MHz \xE7\x8B\xAC\xE7\xAB\x8B\xE4\xB8\xAD\xE6\x96\x87 Linux \xE7\xBB\x88\xE7\xAB\xAF (800x600@60Hz SVGA)\033[0m\r\n");
    puts_terminal("\033[1;36m================================================================================\033[0m\r\n\r\n");
    puts_terminal("\033[32mroot@nexys4\033[0m:\033[34m~\033[0m# uname -a\r\n");
    puts_terminal("Linux nexys4-rv32 6.19.5 #1 riscv32 GNU/Linux (RV32IMA @ 100 MHz, 128 MB DDR2)\r\n\r\n");
    puts_terminal("\033[32mroot@nexys4\033[0m:\033[34m~\033[0m# echo \"\xE4\xBD\xA0\xE5\xA5\xBD\xEF\xBC\x8C\xE4\xB8\x96\xE7\x95\x8C\xEF\xBC\x81\xE4\xB8\xAD\xE6\x96\x87\xE6\x8B\xBC\xE9\x9F\xB3\xE8\xBE\x93\xE5\x85\xA5\xE6\xB3\x95\xE4\xB8\x8E 16x16 \xE7\x82\xB9\xE9\x98\xB5\xE5\xAD\x97\xE5\xBA\x93\xE6\xB5\x8B\xE8\xAF\x95\xE6\x88\x90\xE5\x8A\x9F\xE3\x80\x82\"\r\n");
    puts_terminal("\xE4\xBD\xA0\xE5\xA5\xBD\xEF\xBC\x8C\xE4\xB8\x96\xE7\x95\x8C\xEF\xBC\x81\xE4\xB8\xAD\xE6\x96\x87\xE6\x8B\xBC\xE9\x9F\xB3\xE8\xBE\x93\xE5\x85\xA5\xE6\xB3\x95\xE4\xB8\x8E 16x16 \xE7\x82\xB9\xE9\x98\xB5\xE5\xAD\x97\xE5\xBA\x93\xE6\xB5\x8B\xE8\xAF\x95\xE6\x88\x90\xE5\x8A\x9F\xE3\x80\x82\r\n\r\n");
    puts_terminal("\033[1;35m[DeepSeek-V4.1-Flash]\033[0m \xE5\xB7\xB2\xE5\xB0\xB1\xE7\xBB\xAA\xEF\xBC\x9A\xE6\x94\xAF\xE6\x8C\x81\xE6\x8E\xA7\xE5\x88\xB6\xE5\xBC\x80\xE5\x8F\x91\xE6\x9D\xBF LED\xE3\x80\x81\xE5\x85\xAB\xE4\xBD\x8D\xE6\x95\xB0\xE7\xA0\x81\xE7\xAE\xA1\xE4\xB8\x8E Linux \xE5\x91\xBD\xE4\xBB\xA4\xE8\xA1\x8C\xE3\x80\x82\r\n");
    puts_terminal("\033[36m  > \xE5\x88\x86\xE8\xBE\xA8\xE7\x8E\x87: 800x600@60Hz (40 MHz) | \xE7\xBB\x88\xE7\xAB\xAF\xE7\xBD\x91\xE6\xA0\xBC: 100 \xE5\x88\x97 x 33 \xE8\xA1\x8C\033[0m\r\n");
    puts_terminal("\033[33m  > \xE5\xAD\x97\xE5\xBA\x93\xE8\xA6\x86\xE7\x9B\x96: 6,904 \xE5\xAD\x97 (GB2312 \xE4\xB8\x80/\xE4\xBA\x8C\xE7\xBA\xA7\xE6\xB1\x89\xE5\xAD\x97 + \xE4\xB8\xAD\xE6\x96\x87\xE6\xA0\x87\xE7\x82\xB9 + 16\xE8\x89\xB2 ANSI)\033[0m\r\n\r\n");
    puts_terminal("\033[32mroot@nexys4\033[0m:\033[34m~\033[0m# \xE7\x82\xB9\xE4\xBA\xAE\xE5\xBC\x80\xE5\x8F\x91\xE6\x9D\xBF");
    draw_cursor();
    erase_cursor();
    draw_cursor();

    /* Leave active pinyin composition "shumaguan" visible in the bottom IME bar! */
    acc_len = 0; acc[0] = 0;
    feed_ascii_to_ime("zhongwen", acc, &acc_len);
    draw_top_bar();
    draw_ime_bar();

    if (argc > 1) dump_ppm(argv[1]);
    puts("PASS nx4_term: UTF-8 wide-char, ANSI 16-color, fast scroll, PS/2 IME shortcuts, Pinyin phrases/sentences/pagination");
    return 0;
}
'''


def find_host_cc() -> list[str]:
    for name in ("gcc", "clang", "cc"):
        p = shutil.which(name)
        if p:
            return [p]
    for cand in (
        Path(r"C:\Xilinx\Vivado\2023.2\tps\mingw\9.3.0\win64.o\nt\bin\gcc.exe"),
        Path(r"C:\Xilinx\Vivado\2023.2\tps\mingw\8.3.0\win64.o\nt\bin\gcc.exe"),
    ):
        if cand.is_file():
            return [str(cand)]
    raise FileNotFoundError("No host C compiler found (gcc/clang/Vivado MinGW)")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--screenshot", type=Path, default=None, help="Optional PNG screenshot output path")
    args = parser.parse_args()

    cc = find_host_cc()
    with tempfile.TemporaryDirectory(prefix="nx4_term_test_") as td:
        work = Path(td)
        src = work / "host_test.c"
        exe = work / ("host_test.exe" if os.name == "nt" else "host_test")
        ppm = work / "preview.ppm"
        src.write_text(HARNESS, encoding="utf-8")

        cmd = [*cc, "-Wall", "-Wextra", "-Werror", "-O2", "-I", str(ROOT), str(src), "-o", str(exe)]
        print("+", " ".join(cmd))
        subprocess.run(cmd, check=True)

        run_cmd = [str(exe), str(ppm)] if args.screenshot else [str(exe)]
        subprocess.run(run_cmd, check=True)

        if args.screenshot:
            from PIL import Image
            args.screenshot.parent.mkdir(parents=True, exist_ok=True)
            img = Image.open(ppm)
            img.save(args.screenshot)
            print(f"Saved 800x600 visual preview -> {args.screenshot}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
