import os
from pathlib import Path
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parent
source = (ROOT / 'ui.c').read_text(encoding='utf-8')
renderer = source[:source.index('void *memcpy(')]
renderer += source[source.index('static void rect('):source.index('static int open_pty(')]
harness = r'''
#include <assert.h>
#include <stdio.h>
#include <string.h>
static u8 pixels[160*240];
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
    for (int vertical = 0; vertical < 8; vertical++)
        for (int horizontal = 0; horizontal < 6; horizontal++)
            assert(pixels[(18+vertical)*160+14+horizontal] == 0x04);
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
    subprocess.run([*command, '-O1', '-fno-builtin', '-I', str(ROOT), str(test_source), '-o', str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
