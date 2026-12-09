/* ============================================================================
 * sw/linux/nx4_cc/nx4cc.c — Self-Contained On-Board RV32IM C-to-ELF Compiler
 * ----------------------------------------------------------------------------
 * Compiles 32-bit integer C subset directly to native RV32IMA Linux ELF32
 * executables ON THE NEXYS 4 DDR FPGA (zero external assembler/linker/libc!).
 *
 * Supported C features:
 *   - Types    : int, unsigned, char, short, long, void, uint32_t/int32_t/
 *                uint16_t/uint8_t/size_t, pointers (*, &, []), arrays, casts,
 *                sizeof(), const/volatile/static
 *   - Control  : if/else, while, for, do-while, break, continue, return
 *   - Ops      : = += -= *= /= %= &= |= ^= <<= >>=, ?:, ||, &&, |, ^, &,
 *                == != < <= > >=, << >>, + -, * / %, - ~ ! * & ++ --
 *   - Preproc  : // and block comments, #include (ignored), #define NAME VAL
 *   - Builtins : putchar, puts, printf, msleep, usleep, sleep, led_write,
 *                led_auto, seg_write, seg_pc, hw_sw, hw_btn, fb_pixel,
 *                fb_fill, rdcycle, syscall, strlen, memcpy, memset, exit
 *
 * Usage:
 *   cc [-O2 -Wall ...] input.c [-o output]
 * ============================================================================ */

#ifdef NX4CC_RV32_FREESTANDING
#include "../nx4_agent/rv32_linux_freestanding.h"
#else
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#ifndef _WIN32
#include <sys/stat.h>
#endif
#endif

#include "nx4cc_rt_blob.h"

#define MAX_CODE    65536
#define MAX_DATA    32768
#define MAX_SRC     65536
#define MAX_FUNCS   128
#define MAX_VARS    128
#define MAX_MACROS  128
#define MAX_RELOCS  512
#define MAX_BREAKS  64
#define MAX_LOOPS   16

#define CODE_BASE_VA (NX4CC_RT_VA + NX4CC_RT_SIZE)
#define DATA_BASE_VA 0x00030000u

/* RV32 Registers */
enum {
    R_ZERO = 0, R_RA = 1, R_SP = 2,
    R_T0 = 5, R_T1 = 6, R_T2 = 7,
    R_S0 = 8, R_S1 = 9,
    R_A0 = 10, R_A1 = 11, R_A2 = 12, R_A3 = 13,
    R_A4 = 14, R_A5 = 15, R_A6 = 16, R_A7 = 17
};

/* Type representation */
typedef struct {
    int base;      /* 0=void, 1=char, 2=short, 3=int */
    int is_uns;    /* 1=unsigned */
    int ptr;       /* pointer indirection depth */
    int arr_len;   /* >0 if array */
} ctype_t;

static int type_elem_size(ctype_t t) {
    if (t.ptr > 0) return 4;
    if (t.base == 1) return 1;
    if (t.base == 2) return 2;
    return 4;
}

static int type_size(ctype_t t) {
    int es = type_elem_size(t);
    return (t.arr_len > 0) ? (es * t.arr_len) : es;
}

static int type_deref_step(ctype_t t) {
    if (t.arr_len > 0) return type_elem_size(t);
    if (t.ptr > 1) return 4;
    if (t.ptr == 1) {
        if (t.base == 1) return 1;
        if (t.base == 2) return 2;
        return 4;
    }
    return 1;
}

/* ---- Code & Data buffers ---- */
static uint8_t  g_code[MAX_CODE];
static uint32_t g_code_len;
static uint8_t  g_data[MAX_DATA];
static uint32_t g_data_len;
static uint32_t g_bss_len;
static char     g_src[MAX_SRC];
static int      g_err;

static void copy_ident(char *dst, size_t cap, const char *src) {
    size_t i = 0;
    while (i + 1 < cap && src[i]) { dst[i] = src[i]; i++; }
    dst[i] = 0;
}

static void die(const char *msg, int line) {
    if (!g_err) {
        printf("nx4cc error (line %d): %s\n", line, msg);
        g_err = 1;
    }
}

static void emit32(uint32_t insn) {
    if (g_code_len + 4 > MAX_CODE) { die("code buffer overflow", 0); return; }
    g_code[g_code_len++] = (uint8_t)(insn & 0xFFu);
    g_code[g_code_len++] = (uint8_t)((insn >> 8) & 0xFFu);
    g_code[g_code_len++] = (uint8_t)((insn >> 16) & 0xFFu);
    g_code[g_code_len++] = (uint8_t)((insn >> 24) & 0xFFu);
}

static void patch32(uint32_t off, uint32_t insn) {
    g_code[off + 0] = (uint8_t)(insn & 0xFFu);
    g_code[off + 1] = (uint8_t)((insn >> 8) & 0xFFu);
    g_code[off + 2] = (uint8_t)((insn >> 16) & 0xFFu);
    g_code[off + 3] = (uint8_t)((insn >> 24) & 0xFFu);
}

static uint32_t enc_lui(int rd, uint32_t imm) { return (imm & 0xFFFFF000u) | ((uint32_t)rd << 7) | 0x37u; }
static uint32_t enc_i(uint32_t op, int rd, int f3, int rs1, int imm) {
    return (((uint32_t)imm & 0xFFFu) << 20) | ((uint32_t)rs1 << 15) | ((uint32_t)f3 << 12) | ((uint32_t)rd << 7) | op;
}
static uint32_t enc_r(int f7, int rs2, int rs1, int f3, int rd) {
    return ((uint32_t)f7 << 25) | ((uint32_t)rs2 << 20) | ((uint32_t)rs1 << 15) | ((uint32_t)f3 << 12) | ((uint32_t)rd << 7) | 0x33u;
}
static uint32_t enc_s(int f3, int rs1, int rs2, int imm) {
    uint32_t u = (uint32_t)imm;
    return (((u >> 5) & 0x7Fu) << 25) | ((uint32_t)rs2 << 20) | ((uint32_t)rs1 << 15) | ((uint32_t)f3 << 12) | ((u & 0x1Fu) << 7) | 0x23u;
}
static uint32_t enc_b(int f3, int rs1, int rs2, int imm) {
    uint32_t u = (uint32_t)imm;
    return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | ((uint32_t)rs2 << 20) | ((uint32_t)rs1 << 15) |
           ((uint32_t)f3 << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
}
static uint32_t enc_jal(int rd, int imm) {
    uint32_t u = (uint32_t)imm;
    return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) |
           (((u >> 12) & 0xFFu) << 12) | ((uint32_t)rd << 7) | 0x6Fu;
}

static void emit_addi(int rd, int rs1, int imm) { emit32(enc_i(0x13u, rd, 0, rs1, imm)); }
static void emit_lw(int rd, int rs1, int imm)   { emit32(enc_i(0x03u, rd, 2, rs1, imm)); }
static void emit_sw(int rs2, int rs1, int imm)  { emit32(enc_s(2, rs1, rs2, imm)); }
static void emit_mv(int rd, int rs1)            { emit_addi(rd, rs1, 0); }

static void emit_li(int rd, uint32_t val) {
    int32_t sv = (int32_t)val;
    if (sv >= -2048 && sv <= 2047) {
        emit_addi(rd, R_ZERO, sv);
    } else {
        uint32_t hi = (val + 0x800u) & 0xFFFFF000u;
        int32_t lo = (int32_t)(val - hi);
        emit32(enc_lui(rd, hi));
        if (lo != 0) emit_addi(rd, rd, lo);
    }
}

static void emit_push(int r) { emit_addi(R_SP, R_SP, -4); emit_sw(r, R_SP, 0); }
static void emit_pop(int r)  { emit_lw(r, R_SP, 0); emit_addi(R_SP, R_SP, 4); }

static void emit_load_typed(int rd, int addr_r, ctype_t t) {
    if (t.ptr > 0 || t.arr_len > 0 || t.base == 3) {
        emit_lw(rd, addr_r, 0);
    } else if (t.base == 1) {
        emit32(enc_i(0x03u, rd, t.is_uns ? 4 : 0, addr_r, 0)); /* LBU / LB */
    } else {
        emit32(enc_i(0x03u, rd, t.is_uns ? 5 : 1, addr_r, 0)); /* LHU / LH */
    }
}

static void emit_store_typed(int val_r, int addr_r, ctype_t t) {
    if (t.ptr > 0 || t.arr_len > 0 || t.base == 3) emit_sw(val_r, addr_r, 0);
    else if (t.base == 1) emit32(enc_s(0, addr_r, val_r, 0)); /* SB */
    else                  emit32(enc_s(1, addr_r, val_r, 0)); /* SH */
}

static uint32_t emit_jmp_placeholder(void) {
    uint32_t off = g_code_len;
    emit32(enc_jal(R_ZERO, 0));
    return off;
}

static void patch_jmp(uint32_t off, uint32_t target_off) {
    patch32(off, enc_jal(R_ZERO, (int32_t)(target_off - off)));
}

/* Long-range conditional branch: skips JAL if condition fails */
static uint32_t emit_jz_placeholder(int rs) {
    emit32(enc_b(1, rs, R_ZERO, 8)); /* BNE rs, zero, +8 */
    return emit_jmp_placeholder();
}

static uint32_t emit_jnz_placeholder(int rs) {
    emit32(enc_b(0, rs, R_ZERO, 8)); /* BEQ rs, zero, +8 */
    return emit_jmp_placeholder();
}

static uint32_t add_string_literal(const char *s, int len) {
    if (g_data_len + (uint32_t)len + 4u > MAX_DATA) { die("data buffer overflow", 0); return DATA_BASE_VA; }
    uint32_t va = DATA_BASE_VA + g_data_len;
    memcpy(g_data + g_data_len, s, (size_t)len);
    g_data_len += (uint32_t)len;
    g_data[g_data_len++] = 0;
    while (g_data_len & 3u) g_data[g_data_len++] = 0;
    return va;
}

/* ---- Symbol tables ---- */
typedef struct {
    char     name[48];
    uint32_t va;         /* 0 if forward-declared only */
    int      defined;
    int      is_builtin;
    ctype_t  ret_type;
} func_t;

typedef struct {
    char     name[48];
    ctype_t  type;
    int      is_global;
    uint32_t addr;       /* global VA or local frame offset from s0 */
} var_t;

typedef struct {
    char     name[48];
    int      is_str;
    int32_t  ival;
    uint32_t sva;
} macro_t;

typedef struct {
    uint32_t code_off;
    int      func_idx;
} reloc_t;

static func_t  g_funcs[MAX_FUNCS];
static int     g_nfuncs;
static var_t   g_globals[MAX_VARS];
static int     g_nglobals;
static var_t   g_locals[MAX_VARS];
static int     g_nlocals;
static int     g_frame_bytes;
static macro_t g_macros[MAX_MACROS];
static int     g_nmacros;
static reloc_t g_relocs[MAX_RELOCS];
static int     g_nrelocs;

/* Loop break/continue patch stacks */
typedef struct {
    uint32_t brk_offs[MAX_BREAKS];
    int      nbrk;
    uint32_t cont_offs[MAX_BREAKS];
    int      ncont;
} loop_ctx_t;

static loop_ctx_t g_loops[MAX_LOOPS];
static int        g_loop_sp;

static int find_func(const char *name) {
    for (int i = 0; i < g_nfuncs; i++) {
        if (strcmp(g_funcs[i].name, name) == 0) return i;
    }
    return -1;
}

static int add_func(const char *name, ctype_t rt, int is_builtin, uint32_t va) {
    int idx = find_func(name);
    if (idx >= 0) return idx;
    if (g_nfuncs >= MAX_FUNCS) { die("too many functions", 0); return 0; }
    idx = g_nfuncs++;
    snprintf(g_funcs[idx].name, sizeof(g_funcs[idx].name), "%s", name);
    g_funcs[idx].ret_type   = rt;
    g_funcs[idx].is_builtin = is_builtin;
    g_funcs[idx].defined    = is_builtin ? 1 : 0;
    g_funcs[idx].va         = va;
    return idx;
}

static void register_builtins(void) {
    static const char *const names[23] = {
        "putchar", "puts", "printf", "msleep", "usleep",
        "sleep", "led_write", "led_auto", "seg_write", "seg_pc",
        "hw_sw", "hw_btn", "fb_pixel", "fb_fill", "rdcycle",
        "syscall", "strlen", "memcpy", "memset", "exit",
        "fflush", "atoi", "abs"
    };
    ctype_t tint = { 3, 0, 0, 0 };
    for (int i = 0; i < 23; i++) {
        add_func(names[i], tint, 1, NX4CC_VEC_VA + (uint32_t)(i * 4));
    }
}

static var_t *find_var(const char *name) {
    for (int i = g_nlocals - 1; i >= 0; i--) {
        if (strcmp(g_locals[i].name, name) == 0) return &g_locals[i];
    }
    for (int i = g_nglobals - 1; i >= 0; i--) {
        if (strcmp(g_globals[i].name, name) == 0) return &g_globals[i];
    }
    return NULL;
}

static macro_t *find_macro(const char *name) {
    for (int i = g_nmacros - 1; i >= 0; i--) {
        if (strcmp(g_macros[i].name, name) == 0) return &g_macros[i];
    }
    return NULL;
}

/* ---- Lexer ---- */
enum {
    TK_EOF = 0,
    TK_NUM = 256, TK_STR, TK_IDENT,
    TK_INT, TK_CHAR, TK_SHORT, TK_LONG, TK_UNSIGNED, TK_SIGNED, TK_VOID,
    TK_CONST, TK_VOLATILE, TK_STATIC,
    TK_IF, TK_ELSE, TK_WHILE, TK_FOR, TK_DO, TK_BREAK, TK_CONTINUE, TK_RETURN, TK_SIZEOF,
    TK_EQ, TK_NE, TK_LE, TK_GE, TK_SHL, TK_SHR, TK_LAND, TK_LOR, TK_INC, TK_DEC,
    TK_ADDEQ, TK_SUBEQ, TK_MULEQ, TK_DIVEQ, TK_MODEQ, TK_ANDEQ, TK_OREQ, TK_XOREQ, TK_SHLEQ, TK_SHREQ
};

static const char *g_p;
static int         g_line = 1;
static int         g_tok;
static int32_t     g_tok_num;
static char        g_tok_str[256];
static int         g_tok_slen;

static int is_id_start(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'; }
static int is_id_char(char c)  { return is_id_start(c) || (c >= '0' && c <= '9'); }

static int parse_escape(void) {
    char c = *g_p++;
    if (c == 'n') return '\n';
    if (c == 'r') return '\r';
    if (c == 't') return '\t';
    if (c == '0') return '\0';
    if (c == '\\') return '\\';
    if (c == '\'') return '\'';
    if (c == '"') return '"';
    if (c == 'x') {
        int v = 0;
        for (int k = 0; k < 2; k++) {
            char h = *g_p;
            int d = -1;
            if (h >= '0' && h <= '9') d = h - '0';
            else if (h >= 'a' && h <= 'f') d = 10 + (h - 'a');
            else if (h >= 'A' && h <= 'F') d = 10 + (h - 'A');
            if (d < 0) break;
            v = (v << 4) | d;
            g_p++;
        }
        return v;
    }
    return (unsigned char)c;
}

static void skip_ws_and_pp(void) {
    for (;;) {
        while (*g_p == ' ' || *g_p == '\t' || *g_p == '\r' || *g_p == '\n') {
            if (*g_p == '\n') g_line++;
            g_p++;
        }
        if (g_p[0] == '/' && g_p[1] == '/') {
            while (*g_p && *g_p != '\n') g_p++;
            continue;
        }
        if (g_p[0] == '/' && g_p[1] == '*') {
            g_p += 2;
            while (*g_p && !(g_p[0] == '*' && g_p[1] == '/')) {
                if (*g_p == '\n') g_line++;
                g_p++;
            }
            if (*g_p) g_p += 2;
            continue;
        }
        if (*g_p == '#') {
            g_p++;
            while (*g_p == ' ' || *g_p == '\t') g_p++;
            if (strncmp(g_p, "define", 6) == 0 && !is_id_char(g_p[6])) {
                g_p += 6;
                while (*g_p == ' ' || *g_p == '\t') g_p++;
                char mname[48];
                int ml = 0;
                while (is_id_char(*g_p) && ml < 47) mname[ml++] = *g_p++;
                mname[ml] = 0;
                while (*g_p == ' ' || *g_p == '\t') g_p++;
                /* Only capture simple numeric or string #define macros */
                if (ml > 0 && *g_p != '(' && g_nmacros < MAX_MACROS) {
                    if (*g_p == '"') {
                        g_p++;
                        char sb[256]; int sl = 0;
                        while (*g_p && *g_p != '"' && *g_p != '\n') {
                            int ch = (*g_p == '\\') ? (g_p++, parse_escape()) : (unsigned char)*g_p++;
                            if (sl < 255) sb[sl++] = (char)ch;
                        }
                        if (*g_p == '"') g_p++;
                        snprintf(g_macros[g_nmacros].name, 48, "%s", mname);
                        g_macros[g_nmacros].is_str = 1;
                        g_macros[g_nmacros].sva = add_string_literal(sb, sl);
                        g_nmacros++;
                    } else if ((*g_p >= '0' && *g_p <= '9') || (*g_p == '-' && g_p[1] >= '0' && g_p[1] <= '9') ||
                               (*g_p == '(' && (g_p[1] >= '0' && g_p[1] <= '9'))) {
                        if (*g_p == '(') g_p++;
                        int neg = 0;
                        if (*g_p == '-') { neg = 1; g_p++; }
                        uint32_t v = 0;
                        if (g_p[0] == '0' && (g_p[1] == 'b' || g_p[1] == 'B')) {
                            g_p += 2;
                            while (*g_p == '0' || *g_p == '1') { v = (v << 1) | (uint32_t)(*g_p - '0'); g_p++; }
                        } else {
                            char *ep = NULL;
                            v = (uint32_t)strtoul(g_p, &ep, 0);
                            g_p = ep;
                        }
                        copy_ident(g_macros[g_nmacros].name, 48, mname);
                        g_macros[g_nmacros].is_str = 0;
                        g_macros[g_nmacros].ival = neg ? -(int32_t)v : (int32_t)v;
                        g_nmacros++;
                    }
                }
            }
            while (*g_p && *g_p != '\n') g_p++;
            continue;
        }
        break;
    }
}

static void next_tok(void) {
    skip_ws_and_pp();
    if (!*g_p) { g_tok = TK_EOF; return; }

    /* Numbers */
    if (*g_p >= '0' && *g_p <= '9') {
        uint32_t v = 0;
        if (g_p[0] == '0' && (g_p[1] == 'x' || g_p[1] == 'X')) {
            g_p += 2;
            while ((*g_p >= '0' && *g_p <= '9') || (*g_p >= 'a' && *g_p <= 'f') || (*g_p >= 'A' && *g_p <= 'F')) {
                int d = (*g_p <= '9') ? (*g_p - '0') : ((*g_p >= 'a') ? (10 + *g_p - 'a') : (10 + *g_p - 'A'));
                v = (v << 4) | (uint32_t)d;
                g_p++;
            }
        } else if (g_p[0] == '0' && (g_p[1] == 'b' || g_p[1] == 'B')) {
            g_p += 2;
            while (*g_p == '0' || *g_p == '1') { v = (v << 1) | (uint32_t)(*g_p - '0'); g_p++; }
        } else {
            while (*g_p >= '0' && *g_p <= '9') { v = v * 10u + (uint32_t)(*g_p - '0'); g_p++; }
        }
        while (*g_p == 'u' || *g_p == 'U' || *g_p == 'l' || *g_p == 'L') g_p++;
        g_tok_num = (int32_t)v;
        g_tok = TK_NUM;
        return;
    }

    /* Char literal */
    if (*g_p == '\'') {
        g_p++;
        g_tok_num = (*g_p == '\\') ? (g_p++, parse_escape()) : (unsigned char)*g_p++;
        if (*g_p == '\'') g_p++;
        g_tok = TK_NUM;
        return;
    }

    /* String literal (supports adjacent literal concatenation) */
    if (*g_p == '"') {
        g_tok_slen = 0;
        while (*g_p == '"') {
            g_p++;
            while (*g_p && *g_p != '"') {
                int ch = (*g_p == '\\') ? (g_p++, parse_escape()) : (unsigned char)*g_p++;
                if (g_tok_slen < 255) g_tok_str[g_tok_slen++] = (char)ch;
            }
            if (*g_p == '"') g_p++;
            skip_ws_and_pp();
        }
        g_tok_str[g_tok_slen] = 0;
        g_tok = TK_STR;
        return;
    }

    /* Identifier / keyword / macro */
    if (is_id_start(*g_p)) {
        int n = 0;
        while (is_id_char(*g_p) && n < 47) g_tok_str[n++] = *g_p++;
        g_tok_str[n] = 0;
        if (strcmp(g_tok_str, "int") == 0 || strcmp(g_tok_str, "int32_t") == 0) { g_tok = TK_INT; return; }
        if (strcmp(g_tok_str, "uint32_t") == 0 || strcmp(g_tok_str, "size_t") == 0 ||
            strcmp(g_tok_str, "u32") == 0) { g_tok = TK_UNSIGNED; return; }
        if (strcmp(g_tok_str, "uint8_t") == 0 || strcmp(g_tok_str, "u8") == 0 ||
            strcmp(g_tok_str, "int8_t") == 0 || strcmp(g_tok_str, "char") == 0) { g_tok = TK_CHAR; return; }
        if (strcmp(g_tok_str, "uint16_t") == 0 || strcmp(g_tok_str, "u16") == 0 ||
            strcmp(g_tok_str, "int16_t") == 0 || strcmp(g_tok_str, "short") == 0) { g_tok = TK_SHORT; return; }
        if (strcmp(g_tok_str, "long") == 0)     { g_tok = TK_LONG; return; }
        if (strcmp(g_tok_str, "unsigned") == 0) { g_tok = TK_UNSIGNED; return; }
        if (strcmp(g_tok_str, "signed") == 0)   { g_tok = TK_SIGNED; return; }
        if (strcmp(g_tok_str, "void") == 0)     { g_tok = TK_VOID; return; }
        if (strcmp(g_tok_str, "const") == 0)    { g_tok = TK_CONST; return; }
        if (strcmp(g_tok_str, "volatile") == 0) { g_tok = TK_VOLATILE; return; }
        if (strcmp(g_tok_str, "static") == 0)   { g_tok = TK_STATIC; return; }
        if (strcmp(g_tok_str, "if") == 0)       { g_tok = TK_IF; return; }
        if (strcmp(g_tok_str, "else") == 0)     { g_tok = TK_ELSE; return; }
        if (strcmp(g_tok_str, "while") == 0)    { g_tok = TK_WHILE; return; }
        if (strcmp(g_tok_str, "for") == 0)      { g_tok = TK_FOR; return; }
        if (strcmp(g_tok_str, "do") == 0)       { g_tok = TK_DO; return; }
        if (strcmp(g_tok_str, "break") == 0)    { g_tok = TK_BREAK; return; }
        if (strcmp(g_tok_str, "continue") == 0) { g_tok = TK_CONTINUE; return; }
        if (strcmp(g_tok_str, "return") == 0)   { g_tok = TK_RETURN; return; }
        if (strcmp(g_tok_str, "sizeof") == 0)   { g_tok = TK_SIZEOF; return; }
        if (strcmp(g_tok_str, "NULL") == 0)     { g_tok_num = 0; g_tok = TK_NUM; return; }
        if (strcmp(g_tok_str, "stdin") == 0)    { g_tok_num = 0; g_tok = TK_NUM; return; }
        if (strcmp(g_tok_str, "stdout") == 0)   { g_tok_num = 1; g_tok = TK_NUM; return; }
        if (strcmp(g_tok_str, "stderr") == 0)   { g_tok_num = 2; g_tok = TK_NUM; return; }
        macro_t *m = find_macro(g_tok_str);
        if (m && !m->is_str) { g_tok_num = m->ival; g_tok = TK_NUM; return; }
        g_tok = TK_IDENT;
        return;
    }

    /* Multi-char operators */
    char c = *g_p++, c2 = *g_p, c3 = c2 ? g_p[1] : 0;
    if (c == '<' && c2 == '<' && c3 == '=') { g_p += 2; g_tok = TK_SHLEQ; return; }
    if (c == '>' && c2 == '>' && c3 == '=') { g_p += 2; g_tok = TK_SHREQ; return; }
    if (c == '=' && c2 == '=') { g_p++; g_tok = TK_EQ; return; }
    if (c == '!' && c2 == '=') { g_p++; g_tok = TK_NE; return; }
    if (c == '<' && c2 == '=') { g_p++; g_tok = TK_LE; return; }
    if (c == '>' && c2 == '=') { g_p++; g_tok = TK_GE; return; }
    if (c == '<' && c2 == '<') { g_p++; g_tok = TK_SHL; return; }
    if (c == '>' && c2 == '>') { g_p++; g_tok = TK_SHR; return; }
    if (c == '&' && c2 == '&') { g_p++; g_tok = TK_LAND; return; }
    if (c == '|' && c2 == '|') { g_p++; g_tok = TK_LOR; return; }
    if (c == '+' && c2 == '+') { g_p++; g_tok = TK_INC; return; }
    if (c == '-' && c2 == '-') { g_p++; g_tok = TK_DEC; return; }
    if (c == '+' && c2 == '=') { g_p++; g_tok = TK_ADDEQ; return; }
    if (c == '-' && c2 == '=') { g_p++; g_tok = TK_SUBEQ; return; }
    if (c == '*' && c2 == '=') { g_p++; g_tok = TK_MULEQ; return; }
    if (c == '/' && c2 == '=') { g_p++; g_tok = TK_DIVEQ; return; }
    if (c == '%' && c2 == '=') { g_p++; g_tok = TK_MODEQ; return; }
    if (c == '&' && c2 == '=') { g_p++; g_tok = TK_ANDEQ; return; }
    if (c == '|' && c2 == '=') { g_p++; g_tok = TK_OREQ; return; }
    if (c == '^' && c2 == '=') { g_p++; g_tok = TK_XOREQ; return; }
    g_tok = (unsigned char)c;
}

static void expect(int tk, const char *what) {
    if (g_tok != tk) die(what, g_line);
    else next_tok();
}

static int is_type_tok(int tk) {
    return tk == TK_INT || tk == TK_CHAR || tk == TK_SHORT || tk == TK_LONG ||
           tk == TK_UNSIGNED || tk == TK_SIGNED || tk == TK_VOID ||
           tk == TK_CONST || tk == TK_VOLATILE || tk == TK_STATIC;
}

static ctype_t parse_type(void) {
    ctype_t t = { 3, 0, 0, 0 };
    int seen_base = 0;
    while (is_type_tok(g_tok)) {
        if (g_tok == TK_UNSIGNED) { t.is_uns = 1; }
        else if (g_tok == TK_CHAR)  { t.base = 1; seen_base = 1; if (g_tok_str[0] == 'u') t.is_uns = 1; }
        else if (g_tok == TK_SHORT) { t.base = 2; seen_base = 1; if (g_tok_str[0] == 'u') t.is_uns = 1; }
        else if (g_tok == TK_VOID)  { t.base = 0; seen_base = 1; }
        else if (g_tok == TK_INT || g_tok == TK_LONG) { if (!seen_base) t.base = 3; }
        next_tok();
    }
    while (g_tok == '*') { t.ptr++; next_tok(); }
    return t;
}

/* ---- Expression parser & RV32IM codegen ---- */
static ctype_t parse_expr(void);
static ctype_t parse_assign(void);
static ctype_t parse_unary(int *is_lval);
static void rval_if_needed(int *is_lval, ctype_t t);

static void emit_var_addr(var_t *v) {
    if (v->is_global) {
        emit_li(R_A0, v->addr);
    } else {
        int off = -(int)v->addr;
        if (off >= -2048 && off <= 2047) {
            emit_addi(R_A0, R_S0, off);
        } else {
            emit_li(R_T0, (uint32_t)off);
            emit32(enc_r(0, R_T0, R_S0, 0, R_A0));
        }
    }
}

static ctype_t parse_primary(int *is_lval) {
    *is_lval = 0;
    ctype_t tint = { 3, 0, 0, 0 };

    if (g_tok == TK_NUM) {
        emit_li(R_A0, (uint32_t)g_tok_num);
        next_tok();
        return tint;
    }
    if (g_tok == TK_STR) {
        uint32_t va = add_string_literal(g_tok_str, g_tok_slen);
        emit_li(R_A0, va);
        next_tok();
        ctype_t tc = { 1, 0, 1, 0 };
        return tc;
    }
    if (g_tok == '(') {
        next_tok();
        if (is_type_tok(g_tok)) {
            ctype_t ct = parse_type();
            expect(')', "expected ')' in cast");
            int sub_lv = 0;
            ctype_t st = parse_unary(&sub_lv);
            rval_if_needed(&sub_lv, st);
            if (ct.ptr == 0 && ct.base == 1) {
                if (ct.is_uns) {
                    emit32(enc_i(0x13u, R_A0, 7, R_A0, 0xFF)); /* ANDI 0xFF */
                } else {
                    emit32(enc_i(0x13u, R_A0, 1, R_A0, 24));
                    emit32(enc_i(0x13u, R_A0, 5, R_A0, 0x400 | 24)); /* SRAI 24 */
                }
            } else if (ct.ptr == 0 && ct.base == 2) {
                emit32(enc_i(0x13u, R_A0, 1, R_A0, 16));
                emit32(enc_i(0x13u, R_A0, 5, R_A0, ct.is_uns ? 16 : (0x400 | 16)));
            }
            return ct;
        }
        ctype_t t = parse_expr();
        expect(')', "expected ')'");
        return t;
    }
    if (g_tok == TK_IDENT) {
        char name[48];
        copy_ident(name, sizeof(name), g_tok_str);
        next_tok();

        /* String macro */
        macro_t *m = find_macro(name);
        if (m && m->is_str) {
            emit_li(R_A0, m->sva);
            ctype_t tc = { 1, 0, 1, 0 };
            return tc;
        }

        /* Function call */
        if (g_tok == '(') {
            next_tok();
            int argc = 0;
            if (g_tok != ')') {
                for (;;) {
                    parse_assign();
                    emit_push(R_A0);
                    argc++;
                    if (g_tok == ',') next_tok();
                    else break;
                }
            }
            expect(')', "expected ')' after call args");
            if (argc > 8) { die("max 8 call arguments", g_line); argc = 8; }
            for (int i = argc - 1; i >= 0; i--) emit_pop(R_A0 + i);

            int fi = find_func(name);
            if (fi < 0) fi = add_func(name, tint, 0, 0);

            /* Save s1, 16-byte align sp, call, restore sp & s1 */
            emit_push(R_S1);
            emit_mv(R_S1, R_SP);
            emit32(enc_i(0x13u, R_SP, 7, R_SP, -16)); /* ANDI sp, sp, -16 */
            if (g_funcs[fi].defined) {
                int32_t disp = (int32_t)(g_funcs[fi].va - (CODE_BASE_VA + g_code_len));
                emit32(enc_jal(R_RA, disp));
            } else {
                if (g_nrelocs < MAX_RELOCS) {
                    g_relocs[g_nrelocs].code_off = g_code_len;
                    g_relocs[g_nrelocs].func_idx = fi;
                    g_nrelocs++;
                }
                emit32(enc_jal(R_RA, 0));
            }
            emit_mv(R_SP, R_S1);
            emit_pop(R_S1);
            return g_funcs[fi].ret_type;
        }

        /* Variable reference -> evaluate ADDRESS into a0 when lval possible */
        var_t *v = find_var(name);
        if (!v) { die("undefined identifier", g_line); return tint; }
        emit_var_addr(v);
        if (v->type.arr_len > 0) {
            *is_lval = 0;
            ctype_t pt = v->type;
            pt.arr_len = 0;
            pt.ptr++;
            return pt;
        }
        *is_lval = 1;
        return v->type;
    }

    die("unexpected token in expression", g_line);
    return tint;
}

static void rval_if_needed(int *is_lval, ctype_t t) {
    if (*is_lval) {
        emit_load_typed(R_A0, R_A0, t);
        *is_lval = 0;
    }
}

static ctype_t parse_postfix(int *is_lval) {
    ctype_t t = parse_primary(is_lval);
    for (;;) {
        if (g_tok == '[') {
            rval_if_needed(is_lval, t);
            emit_push(R_A0);
            next_tok();
            parse_expr();
            expect(']', "expected ']'");
            int step = type_deref_step(t);
            if (step == 2) emit32(enc_i(0x13u, R_A0, 1, R_A0, 1));
            else if (step == 4) emit32(enc_i(0x13u, R_A0, 1, R_A0, 2));
            emit_pop(R_T0);
            emit32(enc_r(0, R_A0, R_T0, 0, R_A0)); /* ADD */
            if (t.ptr > 0) t.ptr--;
            t.arr_len = 0;
            *is_lval = 1;
        } else if (g_tok == TK_INC || g_tok == TK_DEC) {
            int inc = (g_tok == TK_INC);
            next_tok();
            if (!*is_lval) { die("postfix ++/-- requires lvalue", g_line); return t; }
            int step = (t.ptr > 0) ? type_deref_step(t) : 1;
            emit_mv(R_T1, R_A0); /* save addr */
            emit_load_typed(R_A0, R_T1, t); /* old value -> a0 */
            emit_addi(R_T0, R_A0, inc ? step : -step);
            emit_store_typed(R_T0, R_T1, t);
            *is_lval = 0;
        } else {
            break;
        }
    }
    return t;
}

static ctype_t parse_unary(int *is_lval) {
    ctype_t tint = { 3, 0, 0, 0 };
    if (g_tok == TK_SIZEOF) {
        next_tok();
        int sz = 4;
        if (g_tok == '(') {
            next_tok();
            if (is_type_tok(g_tok)) {
                sz = type_size(parse_type());
            } else if (g_tok == TK_IDENT) {
                var_t *v = find_var(g_tok_str);
                if (v) sz = type_size(v->type);
                next_tok();
            }
            expect(')', "expected ')' in sizeof");
        }
        emit_li(R_A0, (uint32_t)sz);
        *is_lval = 0;
        return tint;
    }
    if (g_tok == '+') { next_tok(); ctype_t t = parse_unary(is_lval); rval_if_needed(is_lval, t); return t; }
    if (g_tok == '-') {
        next_tok();
        ctype_t t = parse_unary(is_lval);
        rval_if_needed(is_lval, t);
        emit32(enc_r(0x20, R_A0, R_ZERO, 0, R_A0)); /* SUB a0, x0, a0 */
        return t;
    }
    if (g_tok == '~') {
        next_tok();
        ctype_t t = parse_unary(is_lval);
        rval_if_needed(is_lval, t);
        emit32(enc_i(0x13u, R_A0, 4, R_A0, -1)); /* XORI -1 */
        return t;
    }
    if (g_tok == '!') {
        next_tok();
        ctype_t t = parse_unary(is_lval);
        rval_if_needed(is_lval, t);
        emit32(enc_i(0x13u, R_A0, 3, R_A0, 1)); /* SLTIU a0, a0, 1 */
        return tint;
    }
    if (g_tok == '*') {
        next_tok();
        ctype_t t = parse_unary(is_lval);
        rval_if_needed(is_lval, t);
        if (t.ptr > 0) t.ptr--;
        *is_lval = 1;
        return t;
    }
    if (g_tok == '&') {
        next_tok();
        int lv = 0;
        ctype_t t = parse_unary(&lv);
        if (!lv) die("'&' requires lvalue", g_line);
        t.ptr++;
        *is_lval = 0;
        return t;
    }
    if (g_tok == TK_INC || g_tok == TK_DEC) {
        int inc = (g_tok == TK_INC);
        next_tok();
        int lv = 0;
        ctype_t t = parse_unary(&lv);
        if (!lv) { die("prefix ++/-- requires lvalue", g_line); return t; }
        int step = (t.ptr > 0) ? type_deref_step(t) : 1;
        emit_mv(R_T1, R_A0);
        emit_load_typed(R_A0, R_T1, t);
        emit_addi(R_A0, R_A0, inc ? step : -step);
        emit_store_typed(R_A0, R_T1, t);
        *is_lval = 0;
        return t;
    }
    return parse_postfix(is_lval);
}

static ctype_t parse_mul(void) {
    int lv = 0;
    ctype_t t = parse_unary(&lv);
    rval_if_needed(&lv, t);
    while (g_tok == '*' || g_tok == '/' || g_tok == '%') {
        int op = g_tok; next_tok();
        emit_push(R_A0);
        int rv = 0;
        ctype_t tr = parse_unary(&rv);
        rval_if_needed(&rv, tr);
        emit_pop(R_T0);
        int uns = t.is_uns || tr.is_uns;
        if (op == '*')      emit32(enc_r(0x01, R_A0, R_T0, 0, R_A0));            /* MUL */
        else if (op == '/') emit32(enc_r(0x01, R_A0, R_T0, uns ? 5 : 4, R_A0));  /* DIVU/DIV */
        else                emit32(enc_r(0x01, R_A0, R_T0, uns ? 7 : 6, R_A0));  /* REMU/REM */
    }
    return t;
}

static ctype_t parse_add(void) {
    ctype_t t = parse_mul();
    while (g_tok == '+' || g_tok == '-') {
        int op = g_tok; next_tok();
        emit_push(R_A0);
        ctype_t tr = parse_mul();
        if (t.ptr > 0 && tr.ptr == 0) {
            int step = type_deref_step(t);
            if (step == 2) emit32(enc_i(0x13u, R_A0, 1, R_A0, 1));
            else if (step == 4) emit32(enc_i(0x13u, R_A0, 1, R_A0, 2));
        }
        emit_pop(R_T0);
        emit32(enc_r(op == '+' ? 0 : 0x20, R_A0, R_T0, 0, R_A0));
        if (op == '-' && t.ptr > 0 && tr.ptr > 0) {
            int step = type_deref_step(t);
            if (step == 2) emit32(enc_i(0x13u, R_A0, 5, R_A0, 0x401));
            else if (step == 4) emit32(enc_i(0x13u, R_A0, 5, R_A0, 0x402));
            t.ptr = 0;
        }
    }
    return t;
}

static ctype_t parse_shift(void) {
    ctype_t t = parse_add();
    while (g_tok == TK_SHL || g_tok == TK_SHR) {
        int op = g_tok; next_tok();
        emit_push(R_A0);
        parse_add();
        emit_pop(R_T0);
        if (op == TK_SHL) emit32(enc_r(0, R_A0, R_T0, 1, R_A0));
        else              emit32(enc_r(t.is_uns ? 0 : 0x20, R_A0, R_T0, 5, R_A0));
    }
    return t;
}

static ctype_t parse_rel(void) {
    ctype_t tint = { 3, 0, 0, 0 };
    ctype_t t = parse_shift();
    while (g_tok == '<' || g_tok == '>' || g_tok == TK_LE || g_tok == TK_GE) {
        int op = g_tok; next_tok();
        emit_push(R_A0);
        ctype_t tr = parse_shift();
        emit_pop(R_T0);
        int f3 = (t.is_uns || tr.is_uns || t.ptr > 0 || tr.ptr > 0) ? 3 : 2; /* SLTU / SLT */
        if (op == '<') {
            emit32(enc_r(0, R_A0, R_T0, f3, R_A0));
        } else if (op == '>') {
            emit32(enc_r(0, R_T0, R_A0, f3, R_A0));
        } else if (op == TK_LE) {
            emit32(enc_r(0, R_T0, R_A0, f3, R_A0));
            emit32(enc_i(0x13u, R_A0, 4, R_A0, 1));
        } else {
            emit32(enc_r(0, R_A0, R_T0, f3, R_A0));
            emit32(enc_i(0x13u, R_A0, 4, R_A0, 1));
        }
        t = tint;
    }
    return t;
}

static ctype_t parse_eq(void) {
    ctype_t tint = { 3, 0, 0, 0 };
    ctype_t t = parse_rel();
    while (g_tok == TK_EQ || g_tok == TK_NE) {
        int op = g_tok; next_tok();
        emit_push(R_A0);
        parse_rel();
        emit_pop(R_T0);
        emit32(enc_r(0x20, R_A0, R_T0, 0, R_A0)); /* SUB */
        if (op == TK_EQ) emit32(enc_i(0x13u, R_A0, 3, R_A0, 1)); /* SLTIU 1 */
        else             emit32(enc_r(0, R_A0, R_ZERO, 3, R_A0)); /* SLTU x0, a0 */
        t = tint;
    }
    return t;
}

static ctype_t parse_bitand(void) {
    ctype_t t = parse_eq();
    while (g_tok == '&') {
        next_tok(); emit_push(R_A0); parse_eq(); emit_pop(R_T0);
        emit32(enc_r(0, R_A0, R_T0, 7, R_A0));
    }
    return t;
}

static ctype_t parse_bitxor(void) {
    ctype_t t = parse_bitand();
    while (g_tok == '^') {
        next_tok(); emit_push(R_A0); parse_bitand(); emit_pop(R_T0);
        emit32(enc_r(0, R_A0, R_T0, 4, R_A0));
    }
    return t;
}

static ctype_t parse_bitor(void) {
    ctype_t t = parse_bitxor();
    while (g_tok == '|') {
        next_tok(); emit_push(R_A0); parse_bitxor(); emit_pop(R_T0);
        emit32(enc_r(0, R_A0, R_T0, 6, R_A0));
    }
    return t;
}

static ctype_t parse_land(void) {
    ctype_t tint = { 3, 0, 0, 0 };
    ctype_t t = parse_bitor();
    while (g_tok == TK_LAND) {
        next_tok();
        uint32_t jz = emit_jz_placeholder(R_A0);
        parse_bitor();
        emit32(enc_r(0, R_A0, R_ZERO, 3, R_A0)); /* a0 != 0 -> 1 */
        uint32_t jend = emit_jmp_placeholder();
        patch_jmp(jz, g_code_len);
        emit_li(R_A0, 0);
        patch_jmp(jend, g_code_len);
        t = tint;
    }
    return t;
}

static ctype_t parse_lor(void) {
    ctype_t tint = { 3, 0, 0, 0 };
    ctype_t t = parse_land();
    while (g_tok == TK_LOR) {
        next_tok();
        uint32_t jnz = emit_jnz_placeholder(R_A0);
        parse_land();
        emit32(enc_r(0, R_A0, R_ZERO, 3, R_A0));
        uint32_t jend = emit_jmp_placeholder();
        patch_jmp(jnz, g_code_len);
        emit_li(R_A0, 1);
        patch_jmp(jend, g_code_len);
        t = tint;
    }
    return t;
}

static ctype_t parse_cond(void) {
    ctype_t t = parse_lor();
    if (g_tok == '?') {
        next_tok();
        uint32_t jz = emit_jz_placeholder(R_A0);
        t = parse_expr();
        expect(':', "expected ':' in ternary");
        uint32_t jend = emit_jmp_placeholder();
        patch_jmp(jz, g_code_len);
        parse_cond();
        patch_jmp(jend, g_code_len);
    }
    return t;
}

static int is_assign_op(int tk) {
    return tk == '=' || (tk >= TK_ADDEQ && tk <= TK_SHREQ);
}

static ctype_t parse_assign(void) {
    /* Speculatively parse LHS as unary if followed by assignment operator */
    const char *save_p = g_p;
    int save_line = g_line, save_tok = g_tok, save_slen = g_tok_slen;
    int32_t save_num = g_tok_num;
    char save_str[256];
    memcpy(save_str, g_tok_str, sizeof(save_str));
    uint32_t save_code = g_code_len, save_data = g_data_len;
    int save_relocs = g_nrelocs;

    int lv = 0;
    ctype_t lt = parse_unary(&lv);
    if (lv && is_assign_op(g_tok)) {
        int op = g_tok;
        next_tok();
        emit_push(R_A0); /* push LHS address */
        parse_assign();  /* RHS -> a0 */
        emit_pop(R_T1);  /* T1 = LHS address */
        if (op != '=') {
            emit_load_typed(R_T0, R_T1, lt); /* T0 = old LHS value */
            if (op == TK_ADDEQ) {
                if (lt.ptr > 0) {
                    int step = type_deref_step(lt);
                    if (step == 2) emit32(enc_i(0x13u, R_A0, 1, R_A0, 1));
                    else if (step == 4) emit32(enc_i(0x13u, R_A0, 1, R_A0, 2));
                }
                emit32(enc_r(0, R_A0, R_T0, 0, R_A0));
            } else if (op == TK_SUBEQ) {
                if (lt.ptr > 0) {
                    int step = type_deref_step(lt);
                    if (step == 2) emit32(enc_i(0x13u, R_A0, 1, R_A0, 1));
                    else if (step == 4) emit32(enc_i(0x13u, R_A0, 1, R_A0, 2));
                }
                emit32(enc_r(0x20, R_A0, R_T0, 0, R_A0));
            } else if (op == TK_MULEQ) emit32(enc_r(0x01, R_A0, R_T0, 0, R_A0));
            else if (op == TK_DIVEQ)   emit32(enc_r(0x01, R_A0, R_T0, lt.is_uns ? 5 : 4, R_A0));
            else if (op == TK_MODEQ)   emit32(enc_r(0x01, R_A0, R_T0, lt.is_uns ? 7 : 6, R_A0));
            else if (op == TK_ANDEQ)   emit32(enc_r(0, R_A0, R_T0, 7, R_A0));
            else if (op == TK_OREQ)    emit32(enc_r(0, R_A0, R_T0, 6, R_A0));
            else if (op == TK_XOREQ)   emit32(enc_r(0, R_A0, R_T0, 4, R_A0));
            else if (op == TK_SHLEQ)   emit32(enc_r(0, R_A0, R_T0, 1, R_A0));
            else if (op == TK_SHREQ)   emit32(enc_r(lt.is_uns ? 0 : 0x20, R_A0, R_T0, 5, R_A0));
        }
        emit_store_typed(R_A0, R_T1, lt);
        return lt;
    }

    /* Rollback & parse full conditional expression */
    g_p = save_p; g_line = save_line; g_tok = save_tok; g_tok_slen = save_slen;
    g_tok_num = save_num;
    memcpy(g_tok_str, save_str, sizeof(save_str));
    g_code_len = save_code; g_data_len = save_data; g_nrelocs = save_relocs;
    return parse_cond();
}

static ctype_t parse_expr(void) {
    ctype_t t = parse_assign();
    while (g_tok == ',') { next_tok(); t = parse_assign(); }
    return t;
}

/* ---- Statements & Declarations ---- */
static void emit_epilogue(void) {
    emit_mv(R_T0, R_S0);
    emit_lw(R_RA, R_T0, -4);
    emit_lw(R_S0, R_T0, -8);
    emit_mv(R_SP, R_T0);
    emit32(enc_i(0x67u, R_ZERO, 0, R_RA, 0)); /* RET */
}

static void parse_local_decl(void) {
    ctype_t base = parse_type();
    int base_ptr = base.ptr;
    for (;;) {
        ctype_t t = base;
        t.ptr = base_ptr;
        while (g_tok == '*') { t.ptr++; next_tok(); }
        if (g_tok != TK_IDENT) { die("expected variable name", g_line); return; }
        char vname[48];
        copy_ident(vname, sizeof(vname), g_tok_str);
        next_tok();
        int unsized_arr = 0;
        if (g_tok == '[') {
            next_tok();
            if (g_tok == TK_NUM) { t.arr_len = g_tok_num; next_tok(); }
            else { t.arr_len = 1; unsized_arr = 1; }
            expect(']', "expected ']' in array decl");
        }
        if (g_tok == '=' && t.arr_len > 0) {
            next_tok();
            int32_t init_vals[64];
            int ninit = 0;
            if (g_tok == '{') {
                next_tok();
                while (g_tok != '}' && g_tok != TK_EOF && !g_err) {
                    int neg = 0;
                    if (g_tok == '-') { neg = 1; next_tok(); }
                    int32_t val = neg ? -g_tok_num : g_tok_num;
                    next_tok();
                    if (ninit < 64) init_vals[ninit++] = val;
                    if (g_tok == ',') next_tok();
                }
                expect('}', "expected '}' in array init");
            } else if (g_tok == TK_STR && t.base == 1) {
                for (int k = 0; k <= g_tok_slen && ninit < 64; k++) {
                    init_vals[ninit++] = (uint8_t)g_tok_str[k];
                }
                next_tok();
            }
            if (unsized_arr && ninit > 0) t.arr_len = ninit;
            int sz = (type_size(t) + 3) & ~3;
            g_frame_bytes += sz;
            if (g_nlocals >= MAX_VARS) { die("too many locals", g_line); return; }
            var_t *v = &g_locals[g_nlocals++];
            copy_ident(v->name, sizeof(v->name), vname);
            v->type = t; v->is_global = 0; v->addr = (uint32_t)g_frame_bytes;
            ctype_t et = t; et.arr_len = 0;
            int es = type_elem_size(et);
            for (int k = 0; k < t.arr_len; k++) {
                emit_var_addr(v);
                if (k * es > 0) emit_addi(R_A0, R_A0, k * es);
                emit_mv(R_T1, R_A0);
                emit_li(R_A0, (k < ninit) ? (uint32_t)init_vals[k] : 0u);
                emit_store_typed(R_A0, R_T1, et);
            }
        } else {
            int sz = type_size(t);
            sz = (sz + 3) & ~3;
            g_frame_bytes += sz;
            if (g_nlocals >= MAX_VARS) { die("too many locals", g_line); return; }
            var_t *v = &g_locals[g_nlocals++];
            copy_ident(v->name, sizeof(v->name), vname);
            v->type = t;
            v->is_global = 0;
            v->addr = (uint32_t)g_frame_bytes;

            if (g_tok == '=') {
                next_tok();
                parse_assign();
                emit_push(R_A0);
                emit_var_addr(v);
                emit_mv(R_T1, R_A0);
                emit_pop(R_A0);
                emit_store_typed(R_A0, R_T1, v->type);
            }
        }
        if (g_tok == ',') { next_tok(); continue; }
        break;
    }
    expect(';', "expected ';' after declaration");
}

static void parse_stmt(void) {
    if (g_err) return;
    if (g_tok == ';') { next_tok(); return; }
    if (g_tok == '{') {
        next_tok();
        int saved_nlocals = g_nlocals;
        while (g_tok != '}' && g_tok != TK_EOF && !g_err) {
            if (is_type_tok(g_tok)) parse_local_decl();
            else parse_stmt();
        }
        g_nlocals = saved_nlocals;
        expect('}', "expected '}'");
        return;
    }
    if (g_tok == TK_IF) {
        next_tok();
        expect('(', "expected '(' after if");
        parse_expr();
        expect(')', "expected ')' after if cond");
        uint32_t jz = emit_jz_placeholder(R_A0);
        parse_stmt();
        if (g_tok == TK_ELSE) {
            next_tok();
            uint32_t jend = emit_jmp_placeholder();
            patch_jmp(jz, g_code_len);
            parse_stmt();
            patch_jmp(jend, g_code_len);
        } else {
            patch_jmp(jz, g_code_len);
        }
        return;
    }
    if (g_tok == TK_WHILE) {
        next_tok();
        expect('(', "expected '(' after while");
        uint32_t l_top = g_code_len;
        parse_expr();
        expect(')', "expected ')' after while cond");
        uint32_t jz = emit_jz_placeholder(R_A0);
        loop_ctx_t *lc = &g_loops[g_loop_sp++];
        lc->nbrk = lc->ncont = 0;
        parse_stmt();
        for (int i = 0; i < lc->ncont; i++) patch_jmp(lc->cont_offs[i], l_top);
        patch_jmp(emit_jmp_placeholder(), l_top);
        uint32_t l_end = g_code_len;
        patch_jmp(jz, l_end);
        for (int i = 0; i < lc->nbrk; i++) patch_jmp(lc->brk_offs[i], l_end);
        g_loop_sp--;
        return;
    }
    if (g_tok == TK_DO) {
        next_tok();
        uint32_t l_top = g_code_len;
        loop_ctx_t *lc = &g_loops[g_loop_sp++];
        lc->nbrk = lc->ncont = 0;
        parse_stmt();
        uint32_t l_cond = g_code_len;
        for (int i = 0; i < lc->ncont; i++) patch_jmp(lc->cont_offs[i], l_cond);
        expect(TK_WHILE, "expected 'while' after do body");
        expect('(', "expected '(' after do-while");
        parse_expr();
        expect(')', "expected ')' after do-while cond");
        expect(';', "expected ';' after do-while");
        patch_jmp(emit_jnz_placeholder(R_A0), l_top);
        uint32_t l_end = g_code_len;
        for (int i = 0; i < lc->nbrk; i++) patch_jmp(lc->brk_offs[i], l_end);
        g_loop_sp--;
        return;
    }
    if (g_tok == TK_FOR) {
        next_tok();
        expect('(', "expected '(' after for");
        int saved_nlocals = g_nlocals;
        if (g_tok != ';') {
            if (is_type_tok(g_tok)) parse_local_decl();
            else { parse_expr(); expect(';', "expected ';' in for init"); }
        } else {
            next_tok();
        }
        uint32_t l_cond = g_code_len;
        uint32_t jz = 0;
        int has_cond = 0;
        if (g_tok != ';') {
            parse_expr();
            jz = emit_jz_placeholder(R_A0);
            has_cond = 1;
        }
        expect(';', "expected ';' after for cond");
        uint32_t j_body = emit_jmp_placeholder();
        uint32_t l_step = g_code_len;
        if (g_tok != ')') parse_expr();
        expect(')', "expected ')' after for step");
        patch_jmp(emit_jmp_placeholder(), l_cond);
        patch_jmp(j_body, g_code_len);

        loop_ctx_t *lc = &g_loops[g_loop_sp++];
        lc->nbrk = lc->ncont = 0;
        parse_stmt();
        for (int i = 0; i < lc->ncont; i++) patch_jmp(lc->cont_offs[i], l_step);
        patch_jmp(emit_jmp_placeholder(), l_step);
        uint32_t l_end = g_code_len;
        if (has_cond) patch_jmp(jz, l_end);
        for (int i = 0; i < lc->nbrk; i++) patch_jmp(lc->brk_offs[i], l_end);
        g_loop_sp--;
        g_nlocals = saved_nlocals;
        return;
    }
    if (g_tok == TK_BREAK) {
        next_tok(); expect(';', "expected ';' after break");
        if (g_loop_sp > 0 && g_loops[g_loop_sp - 1].nbrk < MAX_BREAKS) {
            g_loops[g_loop_sp - 1].brk_offs[g_loops[g_loop_sp - 1].nbrk++] = emit_jmp_placeholder();
        }
        return;
    }
    if (g_tok == TK_CONTINUE) {
        next_tok(); expect(';', "expected ';' after continue");
        if (g_loop_sp > 0 && g_loops[g_loop_sp - 1].ncont < MAX_BREAKS) {
            g_loops[g_loop_sp - 1].cont_offs[g_loops[g_loop_sp - 1].ncont++] = emit_jmp_placeholder();
        }
        return;
    }
    if (g_tok == TK_RETURN) {
        next_tok();
        if (g_tok != ';') parse_expr();
        else emit_li(R_A0, 0);
        expect(';', "expected ';' after return");
        emit_epilogue();
        return;
    }

    parse_expr();
    expect(';', "expected ';' after expression");
}

static void parse_toplevel(void) {
    while (g_tok != TK_EOF && !g_err) {
        ctype_t t = parse_type();
        if (g_tok != TK_IDENT) { die("expected top-level identifier", g_line); return; }
        char name[48];
        copy_ident(name, sizeof(name), g_tok_str);
        next_tok();

        /* Function declaration or definition */
        if (g_tok == '(') {
            next_tok();
            int fi = add_func(name, t, 0, 0);
            g_nlocals = 0;
            g_frame_bytes = 8; /* -4(s0)=ra, -8(s0)=s0 */
            int nparams = 0;
            if (g_tok != ')') {
                if (g_tok == TK_VOID) {
                    next_tok();
                } else {
                    for (;;) {
                        ctype_t pt = parse_type();
                        char pname[48] = "";
                        if (g_tok == TK_IDENT) { copy_ident(pname, sizeof(pname), g_tok_str); next_tok(); }
                        if (g_tok == '[') { next_tok(); if (g_tok == TK_NUM) next_tok(); expect(']', "expected ']'"); pt.ptr++; }
                        g_frame_bytes += 4;
                        var_t *v = &g_locals[g_nlocals++];
                        copy_ident(v->name, sizeof(v->name), pname);
                        v->type = pt; v->is_global = 0; v->addr = (uint32_t)g_frame_bytes;
                        nparams++;
                        if (g_tok == ',') next_tok();
                        else break;
                    }
                }
            }
            expect(')', "expected ')' in function header");
            if (g_tok == ';') { next_tok(); continue; } /* forward prototype */

            g_funcs[fi].va = CODE_BASE_VA + g_code_len;
            g_funcs[fi].defined = 1;

            /* Reserve 4-word prologue (patched with final aligned frame size) */
            uint32_t pro_off = g_code_len;
            emit32(0x13u); emit32(0x13u); emit32(0x13u); emit32(0x13u);

            /* Spill parameter registers a0..a(nparams-1) into stack slots */
            for (int i = 0; i < nparams && i < 8; i++) {
                emit_sw(R_A0 + i, R_S0, -(int)g_locals[i].addr);
            }

            parse_stmt();
            emit_li(R_A0, 0);
            emit_epilogue();

            int fsz = (g_frame_bytes + 15) & ~15;
            if (fsz < 16) fsz = 16;
            if (fsz > 2032) { die("local stack frame > 2032 bytes", g_line); return; }
            patch32(pro_off + 0,  enc_i(0x13u, R_SP, 0, R_SP, -fsz));
            patch32(pro_off + 4,  enc_s(2, R_SP, R_RA, fsz - 4));
            patch32(pro_off + 8,  enc_s(2, R_SP, R_S0, fsz - 8));
            patch32(pro_off + 12, enc_i(0x13u, R_S0, 0, R_SP, fsz));
            continue;
        }

        /* Global variable or array */
        int unsized_arr = 0;
        if (g_tok == '[') {
            next_tok();
            if (g_tok == TK_NUM) { t.arr_len = g_tok_num; next_tok(); }
            else { t.arr_len = 1; unsized_arr = 1; }
            expect(']', "expected ']' in global array");
        }
        uint32_t va = DATA_BASE_VA + g_data_len;
        int sz = 0;
        if (g_tok == '=') {
            next_tok();
            if (g_tok == TK_NUM || g_tok == '-') {
                int neg = 0;
                if (g_tok == '-') { neg = 1; next_tok(); }
                uint32_t v = neg ? (uint32_t)(-g_tok_num) : (uint32_t)g_tok_num;
                next_tok();
                sz = (type_size(t) + 3) & ~3;
                if (g_data_len + (uint32_t)sz > MAX_DATA) { die("global data overflow", g_line); return; }
                memset(g_data + g_data_len, 0, (size_t)sz);
                memcpy(g_data + g_data_len, &v, (size_t)type_elem_size(t));
            } else if (g_tok == TK_STR) {
                if (t.arr_len > 0 && t.base == 1) {
                    if (unsized_arr) t.arr_len = g_tok_slen + 1;
                    sz = (type_size(t) + 3) & ~3;
                    if (g_data_len + (uint32_t)sz > MAX_DATA) { die("global data overflow", g_line); return; }
                    memset(g_data + g_data_len, 0, (size_t)sz);
                    int cp = (g_tok_slen + 1 < sz) ? (g_tok_slen + 1) : sz;
                    memcpy(g_data + g_data_len, g_tok_str, (size_t)cp);
                } else {
                    uint32_t sva = add_string_literal(g_tok_str, g_tok_slen);
                    va = DATA_BASE_VA + g_data_len;
                    sz = 4;
                    if (g_data_len + 4u > MAX_DATA) { die("global data overflow", g_line); return; }
                    memcpy(g_data + g_data_len, &sva, 4);
                }
                next_tok();
            } else if (g_tok == '{') {
                next_tok();
                uint32_t vals[256];
                int nvals = 0;
                while (g_tok != '}' && g_tok != TK_EOF) {
                    int neg = 0;
                    if (g_tok == '-') { neg = 1; next_tok(); }
                    uint32_t v = neg ? (uint32_t)(-g_tok_num) : (uint32_t)g_tok_num;
                    next_tok();
                    if (nvals < 256) vals[nvals++] = v;
                    if (g_tok == ',') next_tok();
                }
                expect('}', "expected '}' in initializer");
                if (unsized_arr && nvals > 0) t.arr_len = nvals;
                sz = (type_size(t) + 3) & ~3;
                if (g_data_len + (uint32_t)sz > MAX_DATA) { die("global data overflow", g_line); return; }
                memset(g_data + g_data_len, 0, (size_t)sz);
                int es = type_elem_size(t);
                for (int idx = 0; idx < nvals && (idx + 1) * es <= sz; idx++) {
                    memcpy(g_data + g_data_len + idx * es, &vals[idx], (size_t)es);
                }
            }
        } else {
            sz = (type_size(t) + 3) & ~3;
            if (g_data_len + (uint32_t)sz > MAX_DATA) { die("global data overflow", g_line); return; }
            memset(g_data + g_data_len, 0, (size_t)sz);
        }
        g_data_len += (uint32_t)sz;
        var_t *gv = &g_globals[g_nglobals++];
        copy_ident(gv->name, sizeof(gv->name), name);
        gv->type = t; gv->is_global = 1; gv->addr = va;
        expect(';', "expected ';' after global decl");
    }
}

/* ---- ELF32 RISC-V Emitter ---- */
static void wr16(uint8_t *b, uint16_t v) { b[0] = (uint8_t)v; b[1] = (uint8_t)(v >> 8); }
static void wr32(uint8_t *b, uint32_t v) {
    b[0] = (uint8_t)v; b[1] = (uint8_t)(v >> 8); b[2] = (uint8_t)(v >> 16); b[3] = (uint8_t)(v >> 24);
}

static int write_elf(const char *out_path, uint32_t main_va) {
    uint32_t text_total = 128u + NX4CC_RT_SIZE + g_code_len;
    uint32_t data_off   = (text_total + 4095u) & ~4095u;
    uint32_t data_sz    = (g_data_len > 0) ? g_data_len : 4u;

    uint8_t hdr[128];
    memset(hdr, 0, sizeof(hdr));
    /* ELF32 Header (52 bytes) */
    hdr[0] = 0x7F; hdr[1] = 'E'; hdr[2] = 'L'; hdr[3] = 'F';
    hdr[4] = 1; hdr[5] = 1; hdr[6] = 1; /* ELFCLASS32, ELFDATA2LSB, EV_CURRENT */
    wr16(hdr + 16, 2);                  /* ET_EXEC */
    wr16(hdr + 18, 243);                /* EM_RISCV */
    wr32(hdr + 20, 1);                  /* EV_CURRENT */
    wr32(hdr + 24, NX4CC_RT_VA);        /* e_entry = 0x00010080 */
    wr32(hdr + 28, 52);                 /* e_phoff */
    wr16(hdr + 40, 52);                 /* e_ehsize */
    wr16(hdr + 42, 32);                 /* e_phentsize */
    wr16(hdr + 44, 2);                  /* e_phnum = 2 (TEXT+RT, DATA) */

    /* PT_LOAD[0]: 0x00010000 (RWX so runtime globals + code share one clean page group) */
    uint8_t *p0 = hdr + 52;
    wr32(p0 + 0,  1);                   /* PT_LOAD */
    wr32(p0 + 4,  0);                   /* p_offset */
    wr32(p0 + 8,  NX4CC_BASE_VA);       /* p_vaddr */
    wr32(p0 + 12, NX4CC_BASE_VA);       /* p_paddr */
    wr32(p0 + 16, text_total);          /* p_filesz */
    wr32(p0 + 20, text_total);          /* p_memsz */
    wr32(p0 + 24, 7);                   /* PF_R | PF_W | PF_X */
    wr32(p0 + 28, 4096);                /* p_align */

    /* PT_LOAD[1]: 0x00030000 (RW globals + string literals) */
    uint8_t *p1 = hdr + 84;
    wr32(p1 + 0,  1);
    wr32(p1 + 4,  data_off);
    wr32(p1 + 8,  DATA_BASE_VA);
    wr32(p1 + 12, DATA_BASE_VA);
    wr32(p1 + 16, data_sz);
    wr32(p1 + 20, data_sz + g_bss_len);
    wr32(p1 + 24, 6);                   /* PF_R | PF_W */
    wr32(p1 + 28, 4096);

    /* Patch user main() VA into runtime blob copy */
    uint8_t rt_copy[NX4CC_RT_SIZE];
    memcpy(rt_copy, nx4cc_rt_blob, NX4CC_RT_SIZE);
    wr32(rt_copy + NX4CC_MAIN_PTR_OFF, main_va);

#ifdef NX4CC_RV32_FREESTANDING
    int fd = open(out_path, O_WRONLY | O_CREAT | O_TRUNC, 0755);
    if (fd < 0) return -1;
    write(fd, hdr, sizeof(hdr));
    write(fd, rt_copy, NX4CC_RT_SIZE);
    write(fd, g_code, g_code_len);
    static uint8_t zpad[4096];
    uint32_t pad = data_off - text_total;
    if (pad > 0) write(fd, zpad, pad);
    write(fd, g_data, data_sz);
    _sc3(52, fd, 0755, 0); /* SYS_fchmod: ensure +x even when overwriting existing file */
    close(fd);
#else
    FILE *f = fopen(out_path, "wb");
    if (!f) return -1;
    fwrite(hdr, 1, sizeof(hdr), f);
    fwrite(rt_copy, 1, NX4CC_RT_SIZE, f);
    fwrite(g_code, 1, g_code_len, f);
    static uint8_t zpad[4096];
    uint32_t pad = data_off - text_total;
    if (pad > 0) fwrite(zpad, 1, pad, f);
    fwrite(g_data, 1, data_sz, f);
    fclose(f);
#ifndef _WIN32
    chmod(out_path, 0755);
#endif
#endif
    return 0;
}

int main(int argc, char **argv) {
    const char *in_path = NULL;
    const char *out_path = "a.out";

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-o") == 0 && i + 1 < argc) {
            out_path = argv[++i];
        } else if (strncmp(argv[i], "-o", 2) == 0 && argv[i][2]) {
            out_path = argv[i] + 2;
        } else if (argv[i][0] == '-') {
            /* Gracefully accept common flags (-O2, -Wall, -static, -lm, etc.) */
            continue;
        } else {
            in_path = argv[i];
        }
    }

    if (!in_path) {
        printf("nx4cc (Nexys 4 DDR On-Board RV32IM C Compiler)\n");
        printf("Usage: cc [options] <file.c> [-o <out>]\n");
        return 1;
    }

#ifdef NX4CC_RV32_FREESTANDING
    int fd = open(in_path, O_RDONLY);
    if (fd < 0) { printf("nx4cc: cannot open %s\n", in_path); return 1; }
    size_t n = 0;
    while (n + 1 < MAX_SRC) {
        long r = read(fd, g_src + n, MAX_SRC - 1 - n);
        if (r <= 0) break;
        n += (size_t)r;
    }
    close(fd);
    g_src[n] = 0;
#else
    FILE *f = fopen(in_path, "rb");
    if (!f) { printf("nx4cc: cannot open %s\n", in_path); return 1; }
    size_t n = fread(g_src, 1, MAX_SRC - 1, f);
    fclose(f);
    g_src[n] = 0;
#endif

    register_builtins();
    g_p = g_src;
    g_line = 1;
    next_tok();
    parse_toplevel();
    if (g_err) return 1;

    /* Resolve forward/recursive function call relocations */
    for (int i = 0; i < g_nrelocs; i++) {
        int fi = g_relocs[i].func_idx;
        if (!g_funcs[fi].defined) {
            printf("nx4cc error: undefined function '%s'\n", g_funcs[fi].name);
            return 1;
        }
        uint32_t coff = g_relocs[i].code_off;
        int32_t disp = (int32_t)(g_funcs[fi].va - (CODE_BASE_VA + coff));
        patch32(coff, enc_jal(R_RA, disp));
    }

    int mi = find_func("main");
    if (mi < 0 || !g_funcs[mi].defined) {
        printf("nx4cc error: missing main() function\n");
        return 1;
    }

    if (write_elf(out_path, g_funcs[mi].va) != 0) {
        printf("nx4cc: cannot write %s\n", out_path);
        return 1;
    }
    return 0;
}
