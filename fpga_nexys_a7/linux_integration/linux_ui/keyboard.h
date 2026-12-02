static const char keyboard_plain[128] = {
    [0x0d]='\t', [0x0e]='`', [0x15]='q', [0x16]='1', [0x1a]='z',
    [0x1b]='s', [0x1c]='a', [0x1d]='w', [0x1e]='2', [0x21]='c',
    [0x22]='x', [0x23]='d', [0x24]='e', [0x25]='4', [0x26]='3',
    [0x29]=' ', [0x2a]='v', [0x2b]='f', [0x2c]='t', [0x2d]='r',
    [0x2e]='5', [0x31]='n', [0x32]='b', [0x33]='h', [0x34]='g',
    [0x35]='y', [0x36]='6', [0x3a]='m', [0x3b]='j', [0x3c]='u',
    [0x3d]='7', [0x3e]='8', [0x41]=',', [0x42]='k', [0x43]='i',
    [0x44]='o', [0x45]='0', [0x46]='9', [0x49]='.', [0x4a]='/',
    [0x4b]='l', [0x4c]=';', [0x4d]='p', [0x4e]='-', [0x52]='\'',
    [0x54]='[', [0x55]='=', [0x5a]='\r', [0x5b]=']', [0x5d]='\\',
    [0x66]=127, [0x76]=27
};
static const char keyboard_shifted[128] = {
    [0x0e]='~', [0x16]='!', [0x1e]='@', [0x25]='$', [0x26]='#',
    [0x2e]='%', [0x36]='^', [0x3d]='&', [0x3e]='*', [0x41]='<',
    [0x45]=')', [0x46]='(', [0x49]='>', [0x4a]='?', [0x4c]=':',
    [0x4e]='_', [0x52]='"', [0x54]='{', [0x55]='+', [0x5b]='}',
    [0x5d]='|'
};
static int keyboard_release, keyboard_extended, keyboard_shifts, keyboard_control, keyboard_caps;
static char keyboard_character[2];

static const char *keyboard_byte(u8 code) {
    if (code == 0xe0) { keyboard_extended = 1; return 0; }
    if (code == 0xf0) { keyboard_release = 1; return 0; }
    int released = keyboard_release;
    int extended = keyboard_extended;
    keyboard_release = keyboard_extended = 0;
    if (!extended && (code == 0x12 || code == 0x59)) {
        int mask = code == 0x12 ? 1 : 2;
        if (released) keyboard_shifts &= ~mask;
        else keyboard_shifts |= mask;
        return 0;
    }
    if (code == 0x14) {
        int mask = extended ? 2 : 1;
        if (released) keyboard_control &= ~mask;
        else keyboard_control |= mask;
        return 0;
    }
    if (released) return 0;
    if (code == 0x58 && !extended) { keyboard_caps ^= 1; return 0; }
    if (extended) {
        switch (code) {
            case 0x75: return "\033[A";
            case 0x72: return "\033[B";
            case 0x74: return "\033[C";
            case 0x6b: return "\033[D";
            case 0x6c: return "\033[H";
            case 0x69: return "\033[F";
            case 0x71: return "\033[3~";
            case 0x5a: return "\r";
            case 0x4a: return "/";
            default: return 0;
        }
    }
    if (code >= 128) return 0;
    char character = keyboard_plain[code];
    if (!character) return 0;
    if (character >= 'a' && character <= 'z') {
        if (keyboard_control) character &= 31;
        else if (!!keyboard_shifts != keyboard_caps) character -= 'a'-'A';
    } else if (keyboard_shifts && keyboard_shifted[code]) {
        character = keyboard_shifted[code];
    }
    keyboard_character[0] = character;
    return keyboard_character;
}
