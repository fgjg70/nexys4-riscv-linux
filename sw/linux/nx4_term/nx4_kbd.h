/* ============================================================================
 * sw/linux/nx4_term/nx4_kbd.h — PS/2 Set-2 Scancode Decoder with IME Shortcuts
 * ----------------------------------------------------------------------------
 * Supports standard ASCII, Shift/CapsLock/Ctrl, Backspace(0x7F), Arrows,
 * Home/End/Delete, and 3 natural Chinese IME toggle triggers:
 *   1) Ctrl + Space
 *   2) F9
 *   3) Right Shift quick tap (press & release with no intervening key)
 * ============================================================================ */
#ifndef NX4_KBD_H
#define NX4_KBD_H

typedef unsigned char  u8;
typedef unsigned short u16;
typedef unsigned int   u32;

/* Special sentinel strings returned by nx4_kbd_byte() */
#define NX4_KEY_TOGGLE_IME  "\x01I"
#define NX4_KEY_PAGE_UP     "\x01P"
#define NX4_KEY_PAGE_DOWN   "\x01N"
#define NX4_KEY_LINE_UP     "\x01U"
#define NX4_KEY_LINE_DOWN   "\x01D"
#define NX4_KEY_SCROLL_TOP  "\x01H"
#define NX4_KEY_SCROLL_END  "\x01E"
#define NX4_KEY_FORCE_EXIT  "\x01X"

static const char nx4_kbd_plain[128] = {
    [0x0d]='\t', [0x0e]='`',  [0x15]='q', [0x16]='1', [0x1a]='z',
    [0x1b]='s',  [0x1c]='a',  [0x1d]='w', [0x1e]='2', [0x21]='c',
    [0x22]='x',  [0x23]='d',  [0x24]='e', [0x25]='4', [0x26]='3',
    [0x29]=' ',  [0x2a]='v',  [0x2b]='f', [0x2c]='t', [0x2d]='r',
    [0x2e]='5',  [0x31]='n',  [0x32]='b', [0x33]='h', [0x34]='g',
    [0x35]='y',  [0x36]='6',  [0x3a]='m', [0x3b]='j', [0x3c]='u',
    [0x3d]='7',  [0x3e]='8',  [0x41]=',', [0x42]='k', [0x43]='i',
    [0x44]='o',  [0x45]='0',  [0x46]='9', [0x49]='.', [0x4a]='/',
    [0x4b]='l',  [0x4c]=';',  [0x4d]='p', [0x4e]='-', [0x52]='\'',
    [0x54]='[',  [0x55]='=',  [0x5a]='\r',[0x5b]=']', [0x5d]='\\',
    [0x66]=127,  [0x76]=27
};

static const char nx4_kbd_shifted[128] = {
    [0x0e]='~', [0x16]='!', [0x1e]='@', [0x25]='$', [0x26]='#',
    [0x2e]='%', [0x36]='^', [0x3d]='&', [0x3e]='*', [0x41]='<',
    [0x45]=')', [0x46]='(', [0x49]='>', [0x4a]='?', [0x4c]=':',
    [0x4e]='_', [0x52]='"', [0x54]='{', [0x55]='+', [0x5b]='}',
    [0x5d]='|'
};

static int  kbd_release;
static int  kbd_extended;
static int  kbd_shifts;
static int  kbd_control;
static int  kbd_caps;
static int  kbd_rshift_tap;
static char kbd_char_buf[2];

static void nx4_kbd_reset(void) {
    kbd_release = kbd_extended = kbd_shifts = kbd_control = kbd_caps = kbd_rshift_tap = 0;
    kbd_char_buf[0] = kbd_char_buf[1] = 0;
}

static const char *nx4_kbd_byte(u8 code) {
    if (code == 0xe0) { kbd_extended = 1; return 0; }
    if (code == 0xf0) { kbd_release  = 1; return 0; }
    if (code == 0xfa || code == 0xaa) { kbd_release = kbd_extended = 0; return 0; }

    int released = kbd_release;
    int extended = kbd_extended;
    kbd_release = kbd_extended = 0;

    if (!extended && (code == 0x12 || code == 0x59)) {
        int mask = (code == 0x12) ? 1 : 2;
        if (released) {
            kbd_shifts &= ~mask;
            if (code == 0x59 && kbd_rshift_tap) {
                kbd_rshift_tap = 0;
                return NX4_KEY_TOGGLE_IME;
            }
        } else {
            if (code == 0x59 && !kbd_shifts && !kbd_control)
                kbd_rshift_tap = 1;
            else
                kbd_rshift_tap = 0;
            kbd_shifts |= mask;
        }
        return 0;
    }

    if (code == 0x14) {
        int mask = extended ? 2 : 1;
        kbd_rshift_tap = 0;
        if (released) kbd_control &= ~mask;
        else          kbd_control |= mask;
        return 0;
    }

    if (released) return 0;
    kbd_rshift_tap = 0;

    if (!extended && code == 0x58) { kbd_caps ^= 1; return 0; }
    if (!extended && code == 0x01) { return NX4_KEY_TOGGLE_IME; } /* F9 */
    if (!extended && code == 0x09) { return NX4_KEY_FORCE_EXIT; } /* F10: emergency interrupt/exit */
    if (!extended && code == 0x83) { return NX4_KEY_PAGE_UP; }    /* F7: PageUp fallback */
    if (!extended && code == 0x0a) { return NX4_KEY_PAGE_DOWN; }  /* F8: PageDown fallback */

    if (extended) {
        switch (code) {
            case 0x7d: return NX4_KEY_PAGE_UP;
            case 0x7a: return NX4_KEY_PAGE_DOWN;
            case 0x75: return kbd_shifts ? NX4_KEY_LINE_UP    : "\033[A";
            case 0x72: return kbd_shifts ? NX4_KEY_LINE_DOWN  : "\033[B";
            case 0x74: return "\033[C";
            case 0x6b: return "\033[D";
            case 0x6c: return kbd_shifts ? NX4_KEY_SCROLL_TOP : "\033[H";
            case 0x69: return kbd_shifts ? NX4_KEY_SCROLL_END : "\033[F";
            case 0x71: return "\033[3~";
            case 0x5a: return "\r";
            case 0x4a: return "/";
            default:   return 0;
        }
    }

    if (code >= 128) return 0;
    char ch = nx4_kbd_plain[code];
    if (!ch) return 0;

    /* Ctrl + Space toggles Chinese Pinyin IME */
    if (ch == ' ' && kbd_control) {
        return NX4_KEY_TOGGLE_IME;
    }

    if (ch >= 'a' && ch <= 'z') {
        if (kbd_control) ch = (char)(ch & 31);
        else if ((!!kbd_shifts) != kbd_caps) ch = (char)(ch - ('a' - 'A'));
    } else if (kbd_control && ch == '\\') {
        ch = 0x1c; /* Ctrl+\ -> SIGQUIT */
    } else if (kbd_shifts && nx4_kbd_shifted[code]) {
        ch = nx4_kbd_shifted[code];
    }

    kbd_char_buf[0] = ch;
    kbd_char_buf[1] = 0;
    return kbd_char_buf;
}

#endif /* NX4_KBD_H */
