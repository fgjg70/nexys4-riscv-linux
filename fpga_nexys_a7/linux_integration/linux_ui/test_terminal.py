import os
from pathlib import Path
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parent
source = (ROOT / 'ui.c').read_text(encoding='utf-8')
renderer = source[:source.index('void *memcpy(')]
renderer += source[source.index('static pixel color_pixel('):source.index('static int open_pty(')]
harness = r'''
#include <assert.h>
#include <stdio.h>
#include <string.h>
static pixel pixels[WIDTH*HEIGHT];
static void reset_terminal(void) {
    memset(screen, 0, sizeof(screen));
    memset(pixels, 0, sizeof(pixels));
    fb = pixels;
    row = col = escape_state = 0;
}
int main(void) {
    reset_terminal();
    puts_screen("abc\b\033[J");
    assert(col == 2 && row == 0);
    assert(screen[0][0] == 'a' && screen[0][1] == 'b' && screen[0][2] == 0);
    for (int vertical = 0; vertical < 8*SCALE; vertical++)
        for (int horizontal = 0; horizontal < 6*SCALE; horizontal++)
            assert(pixels[(18*SCALE+vertical)*WIDTH+14*SCALE+horizontal] == color_pixel(0x04));
    puts_screen("\b\033[0J\b\033[J\b\033[J");
    assert(col == 0 && screen[0][0] == 0 && screen[0][1] == 0);
    reset_terminal();
    puts_screen("abcd\033[2D\bcd\033[J");
    assert(memcmp(screen[0], "acd", 3) == 0 && screen[0][3] == 0 && col == 3);
    reset_terminal();
    puts_screen("abc\b");
    assert(col == 2 && screen[0][2] == 'c');
    puts_screen("\033[D");
    assert(col == 1 && screen[0][1] == 'b');
    memset(screen, 'x', sizeof(screen));
    row = 1; col = 3;
    puts_screen("\033[J");
    assert(row == 1 && col == 3 && screen[0][0] == 'x' && screen[1][2] == 'x');
    assert(screen[1][3] == 0 && screen[ROWS-1][COLS-1] == 0);
    memset(screen, 'x', sizeof(screen));
    puts_screen("\033[1J");
    assert(screen[0][0] == 0 && screen[1][3] == 0 && screen[1][4] == 'x');
    puts_screen("\033[2J");
    for (int vertical = 0; vertical < ROWS; vertical++)
        for (int horizontal = 0; horizontal < COLS; horizontal++)
            assert(screen[vertical][horizontal] == 0);
#ifdef NEXYS_UPSTREAM
    assert(color_pixel(0xff) == 0xffff && color_pixel(0xe0) == 0xf800);
    assert(keyboard_byte(0x66)[0] == 127);
    assert(keyboard_byte(0xf0) == 0 && keyboard_byte(0x66) == 0);
    assert(keyboard_byte(0x1c)[0] == 'a');
    assert(keyboard_byte(0x12) == 0 && keyboard_byte(0x1c)[0] == 'A');
    assert(keyboard_byte(0x16)[0] == '!');
    keyboard_byte(0x59);
    keyboard_byte(0xf0); keyboard_byte(0x12);
    assert(keyboard_byte(0x1c)[0] == 'A');
    keyboard_byte(0xf0); keyboard_byte(0x59);
    keyboard_byte(0x14);
    assert(keyboard_byte(0x21)[0] == 3);
    keyboard_byte(0xf0); keyboard_byte(0x14);
    keyboard_byte(0x58);
    assert(keyboard_byte(0x1c)[0] == 'A');
    keyboard_byte(0x12);
    assert(keyboard_byte(0x1c)[0] == 'a');
    keyboard_byte(0xe0);
    assert(strcmp(keyboard_byte(0x6b), "\033[D") == 0);
    keyboard_byte(0xe0); keyboard_byte(0xf0);
    assert(keyboard_byte(0x6b) == 0);
    assert(keyboard_byte(0xfa) == 0);
    puts("PASS upstream RGB565 pixels, PS/2 Backspace, modifiers, arrows and releases");
#endif
    puts("PASS terminal Backspace redraw, repeated/mid-line erase, cursor movement and CSI J modes");
    return 0;
}
'''
compiler = shutil.which('cc') or shutil.which('clang') or shutil.which('gcc')
command = [compiler] if compiler else [str(ROOT.parent / 'host_zig/ziglang/zig.exe'), 'cc']
with tempfile.TemporaryDirectory(prefix='nx4_terminal_') as directory:
    work = Path(directory)
    test_source = work / 'terminal_test.c'
    test_source.write_text(renderer + harness, encoding='utf-8')
    executable = work / ('terminal_test.exe' if os.name == 'nt' else 'terminal_test')
    for profile in [[], ['-DNEXYS_UPSTREAM']]:
        subprocess.run([*command, *profile, '-O1', '-fno-builtin', '-I', str(ROOT), str(test_source), '-o', str(executable)], check=True)
        subprocess.run([str(executable)], check=True)
