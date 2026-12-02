#include "font.h"

typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;

#ifdef NEXYS_UPSTREAM
#define COLS 52
#define ROWS 26
#define WIDTH 640
#define HEIGHT 480
#define SCALE 2
#define FB_PAGE 0x87f00
typedef u16 pixel;
#else
#define COLS 25
#define ROWS 24
#define WIDTH 160
#define HEIGHT 240
#define SCALE 1
#define FB_PAGE 0x20000
typedef u8 pixel;
#endif
#define AT_FDCWD (-100)
#define POLLIN 1
#define POLLERR 8
#define POLLHUP 16

static volatile pixel *fb;
static char screen[ROWS][COLS];
static int row, col;
static int escape_state, escape_value, escape_count;
static int escape_args[4];

struct termios { u32 iflag, oflag, cflag, lflag; u8 line; u8 cc[19]; };
struct pollfd { int fd; short events, revents; };
struct winsize { u16 rows, cols, xpixel, ypixel; };

void *memcpy(void *dst, const void *src, unsigned int n) {
    u8 *d = dst;
    const u8 *s = src;
    while (n--) *d++ = *s++;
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
static long sc(long n, long a, long b, long c) { return call6(n,a,b,c,0,0,0); }

static pixel color_pixel(u8 color) {
#ifdef NEXYS_UPSTREAM
    u32 red = (color >> 5) * 31 / 7;
    u32 green = ((color >> 2) & 7) * 63 / 7;
    u32 blue = (color & 3) * 31 / 3;
    return (pixel)((red << 11) | (green << 5) | blue);
#else
    return color;
#endif
}
static void rect(int x, int y, int w, int h, u8 color) {
    for (int j = 0; j < h; j++)
        for (int i = 0; i < w; i++) fb[(y+j)*WIDTH+x+i] = color_pixel(color);
}
static void glyph(int x, int y, char c, u8 fg, u8 bg) {
    for (int j = 0; j < 8; j++)
        for (int i = 0; i < 6; i++)
            rect(x+i*SCALE,y+j*SCALE,SCALE,SCALE,
                 (i < 5 && (font[((u8)c & 127)*8+j] & (1 << (4-i)))) ? fg : bg);
}
static void text(int x, int y, const char *s, u8 fg, u8 bg) {
    while (*s && x < WIDTH-5*SCALE) { glyph(x,y,*s++,fg,bg); x += 6*SCALE; }
}
static void draw_cell(int y, int x) {
    glyph((2+x*6)*SCALE,(18+y*8)*SCALE,screen[y][x] ? screen[y][x] : ' ',0xdb,0x04);
}
static void redraw_screen(void) {
    for (int y = 0; y < ROWS; y++)
        for (int x = 0; x < COLS; x++) draw_cell(y,x);
}
static void draw_cursor(void) { rect((2+col*6)*SCALE,(18+row*8+7)*SCALE,5*SCALE,SCALE,0xff); }
static void initialize_screen(void) {
    rect(0,0,WIDTH,HEIGHT,0x04);
    rect(0,0,WIDTH,16*SCALE,0x49);
    text(4*SCALE,4*SCALE,"RV32 LINUX",0xff,0x49);
    rect(0,HEIGHT-25,WIDTH,25,0x25);
    text(2*SCALE,HEIGHT-18,"LINUX TERMINAL",0xff,0x25);
    redraw_screen();
}
static void scroll_up(void) {
    for (int y = 1; y < ROWS; y++)
        for (int x = 0; x < COLS; x++) screen[y-1][x] = screen[y][x];
    for (int x = 0; x < COLS; x++) screen[ROWS-1][x] = 0;
    redraw_screen();
}
static void line_feed(void) {
    if (row == ROWS-1) scroll_up();
    else row++;
}
static void erase_line(int first, int last) {
    for (int x = first; x <= last; x++) {
        if (screen[row][x]) { screen[row][x] = 0; draw_cell(row,x); }
    }
}
static void handle_csi(char c) {
    int n = escape_args[0] ? escape_args[0] : 1;
    if (c == 'A') { row -= n; if (row < 0) row = 0; }
    else if (c == 'B') { row += n; if (row >= ROWS) row = ROWS-1; }
    else if (c == 'C') { col += n; if (col >= COLS) col = COLS-1; }
    else if (c == 'D') { col -= n; if (col < 0) col = 0; }
    else if (c == 'G') { col = n-1; if (col >= COLS) col = COLS-1; }
    else if (c == 'H' || c == 'f') {
        row = n-1;
        col = (escape_args[1] ? escape_args[1] : 1)-1;
        if (row >= ROWS) row = ROWS-1;
        if (col >= COLS) col = COLS-1;
    } else if (c == 'K') {
        if (escape_args[0] == 1) erase_line(0,col);
        else if (escape_args[0] == 2) erase_line(0,COLS-1);
        else erase_line(col,COLS-1);
    } else if (c == 'J' && escape_args[0] <= 2) {
        int mode = escape_args[0];
        for (int screen_row = 0; screen_row < ROWS; screen_row++) {
            for (int screen_col = 0; screen_col < COLS; screen_col++) {
                if (screen[screen_row][screen_col] && (mode == 2 ||
                    (mode == 0 && (screen_row > row || (screen_row == row && screen_col >= col))) ||
                    (mode == 1 && (screen_row < row || (screen_row == row && screen_col <= col))))) {
                    screen[screen_row][screen_col] = 0;
                    draw_cell(screen_row,screen_col);
                }
            }
        }
    }
}
static void put_terminal(char c) {
    if (escape_state == 1) {
        escape_state = c == '[' ? 2 : 0;
        escape_count = 0; escape_value = 0;
        for (int i = 0; i < 4; i++) escape_args[i] = 0;
        return;
    }
    if (escape_state == 2) {
        if (c >= '0' && c <= '9') { escape_value = escape_value*10+c-'0'; return; }
        if (c == ';') {
            if (escape_count < 3) escape_args[escape_count++] = escape_value;
            escape_value = 0;
            return;
        }
        if (c == '?') return;
        escape_args[escape_count] = escape_value;
        handle_csi(c);
        escape_state = 0;
        return;
    }
    if (c == 27) { escape_state = 1; return; }
    if (c == '\r') { col = 0; return; }
    if (c == '\n') { line_feed(); return; }
    if (c == '\b') { if (col) col--; return; }
    if (c == '\t') { col = (col+8) & ~7; if (col >= COLS) col = COLS-1; return; }
    if (c >= 32 && c < 127) {
        screen[row][col] = c;
        draw_cell(row,col);
        if (++col == COLS) { col = 0; line_feed(); }
    }
}
static void puts_screen(const char *s) { while (*s) put_terminal(*s++); }

#ifdef NEXYS_UPSTREAM
#include "keyboard.h"
#endif

static int open_pty(void) {
    int master = sc(56,AT_FDCWD,(long)"/dev/ptmx",2);
    if (master < 0) return master;
    int unlock = 0;
    if (sc(29,master,0x40045431,(long)&unlock) < 0) return -1;
    return master;
}
static void start_shell(int master) {
    int number = 0;
    char path[] = "/dev/pts/0000000000";
    char digits[10];
    int count = 0, offset = 9;
    sc(29,master,0x80045430,(long)&number);
    do { digits[count++] = '0' + number % 10; number /= 10; } while (number);
    while (count) path[offset++] = digits[--count];
    path[offset] = 0;
    sc(157,0,0,0);
    int slave = sc(56,AT_FDCWD,(long)path,2);
    sc(29,slave,0x540e,0);
    struct winsize size = {ROWS,COLS,0,0};
    sc(29,slave,0x5414,(long)&size);
    sc(24,slave,0,0); sc(24,slave,1,0); sc(24,slave,2,0);
    sc(57,master,0,0); sc(57,slave,0,0);
    sc(49,(long)"/root",0,0);
    char *args[] = {(char *)"sh",(char *)"-i",0};
    char *env[] = {(char *)"PATH=/bin:/sbin:/usr/bin:/usr/sbin",(char *)"HOME=/root",
                   (char *)"TERM=vt100",(char *)"USER=root",0};
    sc(221,(long)"/bin/sh",(long)args,(long)env);
    sc(93,127,0,0);
}
int main(void) {
    long fd = sc(56,AT_FDCWD,(long)"/dev/mem",2);
    if (fd < 0) return 1;
    long mapping = call6(222,0,WIDTH*HEIGHT*sizeof(pixel),3,1,fd,FB_PAGE);
    if ((u32)mapping >= 0xfffff001u) return (int)-mapping;
    fb = (volatile pixel *)mapping;
#ifdef NEXYS_UPSTREAM
    long peripherals = call6(222,0,0x4000,3,1,fd,0x10002);
    if ((u32)peripherals >= 0xfffff001u) return (int)-peripherals;
    volatile u32 *video = (volatile u32 *)peripherals;
    volatile u32 *keyboard = (volatile u32 *)(peripherals+0x3000);
    keyboard[1] = 0;
    keyboard[0] = 0xf4;
#endif
    sc(57,fd,0,0);
    initialize_screen();
#ifdef NEXYS_UPSTREAM
    video[2] = 0x87f00000;
    video[0] = 3;
#endif

    int master = open_pty();
    if (master < 0) { puts_screen("Cannot open terminal\n"); return 1; }
    long child = call6(220,17,0,0,0,0,0);
    if (child == 0) start_shell(master);
    if (child < 0) { puts_screen("Cannot start shell\n"); return 1; }

    struct termios old, raw;
#ifdef NEXYS_UPSTREAM
    long tty = -1;
#else
    long tty = sc(29,0,0x5401,(long)&old);
#endif
    if (tty == 0) {
        raw = old;
        raw.iflag &= ~(0x100u | 0x400u);
        raw.lflag &= ~(1u | 2u | 8u);
        raw.cc[6] = 1; raw.cc[5] = 0;
        sc(29,0,0x5402,(long)&raw);
    }
#ifdef NEXYS_UPSTREAM
    struct pollfd fds[2] = {{-1,POLLIN,0},{master,POLLIN,0}};
#else
    struct pollfd fds[2] = {{0,POLLIN,0},{master,POLLIN,0}};
#endif
    char buf[128];
    draw_cursor();
    for (;;) {
#ifdef NEXYS_UPSTREAM
        for (int received = 0; received < 16; received++) {
            u32 data = keyboard[0];
            if (!(data & 0x8000)) break;
            const char *key = keyboard_byte((u8)data);
            if (key) {
                int length = 0;
                while (key[length]) length++;
                sc(64,master,(long)key,length);
            }
        }
        long long timeout[2] = {0,20000000};
        long ready = call6(414,(long)fds,2,(long)timeout,0,0,0);
#else
        long ready = call6(414,(long)fds,2,0,0,0,0);
#endif
        if (ready == -4) continue;
        if (ready < 0) break;
        if (ready == 0) continue;
        if (fds[0].revents & POLLIN) {
            long n = sc(63,0,(long)buf,sizeof(buf));
            if (n <= 0) break;
            sc(64,master,(long)buf,n);
        }
        if (fds[1].revents & POLLIN) {
            long n = sc(63,master,(long)buf,sizeof(buf));
            if (n <= 0) break;
            draw_cell(row,col);
            for (int i = 0; i < n; i++) put_terminal(buf[i]);
            draw_cursor();
        }
        if (fds[1].revents & (POLLHUP | POLLERR)) break;
    }
    if (tty == 0) sc(29,0,0x5402,(long)&old);
    sc(57,master,0,0);
    char child_info[128];
    call6(95,1,child,(long)child_info,4,0,0);
    return 0;
}
