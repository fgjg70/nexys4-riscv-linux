/* ============================================================================
 * sw/linux/nx4_agent/nx4_ui.h — Claude Code-Style TrueColor TUI & Markdown Engine
 * ----------------------------------------------------------------------------
 * Designed for 100-col x 33-row 800x600 SVGA UTF-8 terminal (nx4_term) as well
 * as standard modern TrueColor terminals (Windows Terminal / xterm / kitty).
 *
 * Visual Language:
 *   - Warm Coral Brand Accent (#D97757) + Soft Slate Chrome (#384862)
 *   - Seamless Rounded Boxes (╭─╮│╰╯) with exact UTF-8 display-width padding
 *   - Signature Tool Cards: ● ToolName(args) + ⎿ result tree
 *   - Muted Slate Thinking Blocks (◆ Thinking + continuous │ rail)
 *   - Real-time Streaming Markdown (**bold**, `code`, ### heading, fenced code)
 * ============================================================================ */
#ifndef NX4_UI_H
#define NX4_UI_H

#ifndef NX4_AGENT_RV32_FREESTANDING
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#endif

/* ---- TrueColor ANSI Theme (Claude Code warm-coral + deep-slate) ---- */
#define C_RESET    "\033[0m"
#define C_BOLD     "\033[1m"
#define C_CORAL    "\033[38;2;217;119;87m"   /* Brand accent (#D97757) */
#define C_CORAL_B  "\033[1;38;2;235;138;104m"
#define C_BORDER   "\033[38;2;64;82;112m"    /* Soft box border (#405270) */
#define C_RULE     "\033[38;2;46;60;84m"     /* Subtle horizontal rule */
#define C_MUTED    "\033[38;2;130;146;172m"  /* Muted metadata / hints */
#define C_THINK    "\033[38;2;138;154;180m"  /* Thinking text */
#define C_THINK_H  "\033[1;38;2;166;184;212m"
#define C_TEXT     "\033[38;2;230;237;245m"  /* Primary prose */
#define C_WHITE_B  "\033[1;38;2;255;255;255m"
#define C_CYAN     "\033[38;2;86;196;245m"   /* Prompt chevron / inline code */
#define C_CYAN_B   "\033[1;38;2;118;216;255m"
#define C_GREEN    "\033[38;2;74;222;128m"   /* Success ✓ / lit LED */
#define C_GREEN_B  "\033[1;38;2;110;240;156m"
#define C_AMBER    "\033[38;2;251;191;36m"   /* Warning / heading / badge */
#define C_AMBER_B  "\033[1;38;2;255;210;92m"
#define C_RED      "\033[38;2;248;113;113m"  /* Error ✗ */
#define C_VIOLET   "\033[38;2;196;148;255m"  /* Keywords / model tag */
#define C_CODE_BG  "\033[48;2;22;31;47m"     /* Elevated code surface */
#define C_CARD_BG  "\033[48;2;20;28;43m"     /* Elevated card surface */

/* UTF-8 Icons & Seamless Box Glyphs (all 1-column in nx4_term) */
#define U_TL       "\xE2\x95\xAD" /* ╭ */
#define U_TR       "\xE2\x95\xAE" /* ╮ */
#define U_BR       "\xE2\x95\xAF" /* ╯ */
#define U_BL       "\xE2\x95\xB0" /* ╰ */
#define U_H        "\xE2\x94\x80" /* ─ */
#define U_V        "\xE2\x94\x82" /* │ */
#define U_ELBOW    "\xE2\x8E\xBF" /* ⎿ */
#define U_PROMPT   "\xE2\x9D\xAF" /* ❯ */
#define U_DOT      "\xE2\x97\x8F" /* ● */
#define U_CIRCLE   "\xE2\x97\x8B" /* ○ */
#define U_DIAMOND  "\xE2\x97\x86" /* ◆ */
#define U_SPARK    "\xE2\x9C\xA6" /* ✦ */
#define U_CHECK    "\xE2\x9C\x93" /* ✓ */
#define U_CROSS    "\xE2\x9C\x97" /* ✗ */
#define U_WARN     "\xE2\x9A\xA0" /* ⚠ */
#define U_BULLET   "\xE2\x80\xA2" /* • */
#define U_MIDDOT   "\xC2\xB7"     /* · */

#define UI_COLS    96  /* Clean inner width inside 100-col 800x600 terminal */

/* Decode one UTF-8 codepoint, advance *pp, return display column width (1 or 2) */
static int ui_utf8_next(const char **pp, uint32_t *cp_out) {
    const unsigned char *p = (const unsigned char *)(*pp);
    uint32_t cp = 0;
    if (*p == 0) { *cp_out = 0; return 0; }
    if (*p < 0x80) {
        cp = *p++;
    } else if ((*p & 0xE0) == 0xC0 && p[1]) {
        cp = ((uint32_t)(p[0] & 0x1F) << 6) | (p[1] & 0x3F);
        p += 2;
    } else if ((*p & 0xF0) == 0xE0 && p[1] && p[2]) {
        cp = ((uint32_t)(p[0] & 0x0F) << 12) | ((uint32_t)(p[1] & 0x3F) << 6) | (p[2] & 0x3F);
        p += 3;
    } else if ((*p & 0xF8) == 0xF0 && p[1] && p[2] && p[3]) {
        cp = ((uint32_t)(p[0] & 0x07) << 18) | ((uint32_t)(p[1] & 0x3F) << 12) |
             ((uint32_t)(p[2] & 0x3F) << 6)  | (p[3] & 0x3F);
        p += 4;
    } else {
        cp = *p++;
    }
    *pp = (const char *)p;
    *cp_out = cp;

    /* Half-width UI/Box/Icon glyphs match nx4_term ui_glyphs8x16.h */
    if (cp < 0x80 || cp == 0x00B7 || cp == 0x2022 || cp == 0x23BF ||
        (cp >= 0x2500 && cp <= 0x25FF) || (cp >= 0x26A0 && cp <= 0x28FF)) {
        return 1;
    }
    if ((cp >= 0x2000 && cp <= 0x206F) || (cp >= 0x2E80 && cp <= 0x9FFF) ||
        (cp >= 0xF900 && cp <= 0xFAFF) || (cp >= 0xFE30 && cp <= 0xFE6F) ||
        (cp >= 0xFF00 && cp <= 0xFFEF)) {
        return 2;
    }
    return 1;
}

/* Compute visual column width of UTF-8 string, skipping ANSI CSI escape sequences */
static int ui_display_width(const char *s) {
    int w = 0;
    while (*s) {
        if (*s == '\033' && s[1] == '[') {
            s += 2;
            while (*s && !((*s >= 'A' && *s <= 'Z') || (*s >= 'a' && *s <= 'z'))) s++;
            if (*s) s++;
            continue;
        }
        uint32_t cp = 0;
        w += ui_utf8_next(&s, &cp);
    }
    return w;
}

static void ui_repeat(const char *s, int n) {
    for (int i = 0; i < n; i++) fputs(s, stdout);
}

static void ui_rule(int width) {
    fputs("  " C_RULE, stdout);
    ui_repeat(U_H, width);
    fputs(C_RESET "\n", stdout);
}

static void ui_box_top(const char *border_col, const char *title, int inner_w) {
    fputs("  ", stdout);
    fputs(border_col, stdout);
    fputs(U_TL, stdout);
    if (title && title[0]) {
        int tw = ui_display_width(title);
        fputs(U_H " ", stdout);
        fputs(title, stdout);
        fputs(border_col, stdout);
        fputs(" ", stdout);
        int rem = inner_w - tw - 3;
        if (rem < 0) rem = 0;
        ui_repeat(U_H, rem);
    } else {
        ui_repeat(U_H, inner_w);
    }
    fputs(U_TR C_RESET "\n", stdout);
}

static void ui_box_line(const char *border_col, const char *bg, const char *content, int inner_w) {
    int cw = ui_display_width(content);
    int pad = inner_w - cw;
    if (pad < 0) pad = 0;
    fputs("  ", stdout);
    fputs(border_col, stdout);
    fputs(U_V, stdout);
    if (bg && bg[0]) fputs(bg, stdout);
    fputs(content, stdout);
    if (bg && bg[0]) fputs(bg, stdout);
    ui_repeat(" ", pad);
    fputs(C_RESET, stdout);
    fputs(border_col, stdout);
    fputs(U_V C_RESET "\n", stdout);
}

static void ui_box_bottom(const char *border_col, int inner_w) {
    fputs("  ", stdout);
    fputs(border_col, stdout);
    fputs(U_BL, stdout);
    ui_repeat(U_H, inner_w);
    fputs(U_BR C_RESET "\n", stdout);
}

/* ---- Pixel-Art Coral Octopus Mascot ("Nexo" / 小芯章, 12x8 square sub-pixels) ---- */
static const char *const NEXO_SPRITE[8] = {
    "...HHHBBB..K",
    "..HHBBBBBB..",
    ".HBEBBBBEBB.",
    "BBBEBBBBEBBB",
    ".BCBBBBBBCB.",
    "..SBBBBBBS..",
    ".B..B..B..B.",
    "B...B..B...B",
};

static const char *nexo_fg_color(char ch) {
    switch (ch) {
        case 'B': return "\033[38;2;226;118;84m";  /* Warm coral body (#E27654) */
        case 'H': return "\033[38;2;248;164;122m"; /* Plush highlight (#F8A47A) */
        case 'S': return "\033[38;2;182;82;54m";   /* Soft underside shadow (#B65236) */
        case 'E': return "\033[38;2;16;22;36m";    /* Crisp dark pixel eyes */
        case 'C': return "\033[38;2;255;148;162m"; /* Kawaii rosy cheeks (#FF94A2) */
        case 'K': return "\033[38;2;251;191;36m";  /* Floating gold sparkle (#FBBF24) */
        default:  return "\033[38;2;20;28;43m";    /* Card background (#141C2B) */
    }
}

static const char *nexo_bg_color(char ch) {
    switch (ch) {
        case 'B': return "\033[48;2;226;118;84m";
        case 'H': return "\033[48;2;248;164;122m";
        case 'S': return "\033[48;2;182;82;54m";
        case 'E': return "\033[48;2;16;22;36m";
        case 'C': return "\033[48;2;255;148;162m";
        case 'K': return "\033[48;2;251;191;36m";
        default:  return C_CARD_BG;
    }
}

static void ui_format_nexo_row(int pair_row, char *out, size_t out_sz) {
    const char *top = NEXO_SPRITE[pair_row * 2];
    const char *bot = NEXO_SPRITE[pair_row * 2 + 1];
    size_t pos = 0;
    for (int i = 0; i < 12; i++) {
        char t = top[i], b = bot[i];
        int n = 0;
        if (t == '.' && b == '.') {
            n = snprintf(out + pos, out_sz - pos, C_CARD_BG " ");
        } else if (t == b) {
            n = snprintf(out + pos, out_sz - pos, "%s" C_CARD_BG "\xE2\x96\x88", nexo_fg_color(t));
        } else if (b == '.') {
            n = snprintf(out + pos, out_sz - pos, "%s" C_CARD_BG "\xE2\x96\x80", nexo_fg_color(t));
        } else if (t == '.') {
            n = snprintf(out + pos, out_sz - pos, "%s" C_CARD_BG "\xE2\x96\x84", nexo_fg_color(b));
        } else {
            n = snprintf(out + pos, out_sz - pos, "%s%s\xE2\x96\x80", nexo_fg_color(t), nexo_bg_color(b));
        }
        if (n > 0 && pos + (size_t)n < out_sz) pos += (size_t)n;
    }
    snprintf(out + pos, out_sz - pos, C_RESET C_CARD_BG);
}

/* ---- Signature Claude Code Welcome Card with Pixel Octopus Mascot ---- */
static void ui_draw_banner(const char *model, const char *bridge_label,
                           int thinking_on, int hw_live) {
    char sprite[4][768];
    char line[1024];
    const int W = 92;

    for (int r = 0; r < 4; r++) ui_format_nexo_row(r, sprite[r], sizeof(sprite[r]));

    fputs("\n", stdout);
    ui_box_top(C_CORAL, C_CORAL_B U_SPARK " Nexys4 Code " C_MUTED U_MIDDOT " v1.0" C_RESET, W);
    ui_box_line(C_CORAL, C_CARD_BG, "", W);

    snprintf(line, sizeof(line),
             "    %s    " C_WHITE_B "Nexys4 Code" C_MUTED "  " U_MIDDOT "  "
             C_TEXT "RV32IMA-Sv32 100MHz Linux AI Agent" C_RESET C_CARD_BG,
             sprite[0]);
    ui_box_line(C_CORAL, C_CARD_BG, line, W);

    snprintf(line, sizeof(line),
             "    %s    " C_MUTED "Model: " C_VIOLET "%s" C_MUTED " (DeepSeek-V4.1-Flash)  "
             U_MIDDOT "  Thinking: %s" C_RESET C_CARD_BG,
             sprite[1], model, thinking_on ? (C_AMBER_B "ON ") : (C_MUTED "OFF"));
    ui_box_line(C_CORAL, C_CARD_BG, line, W);

    snprintf(line, sizeof(line),
             "    %s    " C_MUTED "Tools: " C_GREEN "5 ready" C_MUTED " (LED " U_MIDDOT
             " 7-Seg " U_MIDDOT " Switch " U_MIDDOT " Bash " U_MIDDOT " Write)" C_RESET C_CARD_BG,
             sprite[2]);
    ui_box_line(C_CORAL, C_CARD_BG, line, W);

    snprintf(line, sizeof(line),
             "    %s    " C_MUTED "HW: %s" C_MUTED "  " U_MIDDOT "  Bridge: "
             C_CYAN "%.24s" C_RESET C_CARD_BG,
             sprite[3], hw_live ? (C_GREEN "Nexys4 MMIO") : (C_AMBER "Host Sim"), bridge_label);
    ui_box_line(C_CORAL, C_CARD_BG, line, W);

    ui_box_line(C_CORAL, C_CARD_BG, "", W);
    ui_box_bottom(C_CORAL, W);
    printf("  " C_MUTED "输入问题、" C_CYAN "!<命令>" C_MUTED " 直接执行终端或 " C_CYAN "/help" C_MUTED " " U_MIDDOT
           " " C_CYAN "Ctrl+C/Esc" C_MUTED " 中止 " U_MIDDOT
           " " C_CYAN "/q" C_MUTED " 退出 " U_MIDDOT
           " " C_CYAN "F10" C_MUTED " 强退" C_RESET "\n\n");
    fflush(stdout);
}

static void ui_draw_help_card(void) {
    const int W = 92;
    ui_box_top(C_BORDER, C_CYAN_B "命令与快捷参考" C_RESET, W);
    ui_box_line(C_BORDER, C_CARD_BG, "  " C_CYAN "!<命令>" C_TEXT "      像 Claude Code 一样直执行终端命令 (例: !ls、!ping baidu.com、!ifconfig)", W);
    ui_box_line(C_BORDER, C_CARD_BG, "  " C_CYAN "/wifi [子令]" C_TEXT " 查看或操作 ESP-01 Wi-Fi (等价 !wifi status / scan / join / https-test)", W);
    ui_box_line(C_BORDER, C_CARD_BG, "  " C_CYAN "/think" C_TEXT "       切换 DeepSeek-V4.1-Flash 思考模式 (Thinking ON/OFF)", W);
    ui_box_line(C_BORDER, C_CARD_BG, "  " C_CYAN "/hw" C_TEXT "          查看开发板实时硬件面板 (16x LED / 8位数码管 / 开关 / 按键)", W);
    ui_box_line(C_BORDER, C_CARD_BG, "  " C_CYAN "/led <hex>" C_TEXT "   本地直控 16 颗 LED (例: /led 00ff 或 /led auto 恢复硬件心跳)", W);
    ui_box_line(C_BORDER, C_CARD_BG, "  " C_CYAN "/seg <hex>" C_TEXT "   本地直控 8 位七段数码管 (例: /seg 20261203 或 /seg pc 恢复实时PC)", W);
    ui_box_line(C_BORDER, C_CARD_BG, "  " C_CYAN "/status" C_TEXT "      检测 DeepSeek 桥接 / Wi-Fi 连通性与当前配置", W);
    ui_box_line(C_BORDER, C_CARD_BG, "  " C_CYAN "/demo" C_TEXT "        运行一次内置全流程演示 (思考链 + 硬件工具调用 + 代码卡片)", W);
    ui_box_line(C_BORDER, C_CARD_BG, "  " C_CYAN "/clear" C_TEXT "       清空屏幕与多轮对话上下文   " C_CYAN "/exit /q" C_TEXT " 或 " C_CYAN "Ctrl+D" C_TEXT " 退出回 Shell", W);
    ui_box_line(C_BORDER, C_CARD_BG, "  " C_CYAN "Ctrl+C / Esc" C_TEXT " 流式生成或命令运行中立即中止   " C_CYAN "F10 (连按两次)" C_TEXT " 终端紧急强退恢复主屏", W);
    ui_box_bottom(C_BORDER, W);
    fputs("\n", stdout);
    fflush(stdout);
}

static void ui_draw_hw_card(uint16_t led, uint8_t sw, uint8_t btn,
                            uint32_t seg_val, int seg_sw_en, int hw_live) {
    const int W = 92;
    char l1[512];
    char l2[512];
    char l3[512];
    char dots[384];
    int p = 0;

    for (int i = 15; i >= 0; i--) {
        int on = (led >> i) & 1;
        const char *tok = on ? (C_GREEN U_DOT) : (C_MUTED U_CIRCLE);
        int len = (int)strlen(tok);
        memcpy(dots + p, tok, (size_t)len);
        p += len;
        if (i == 8 || i == 4 || i == 12) dots[p++] = ' ';
    }
    dots[p] = 0;

    ui_box_top(C_BORDER,
               hw_live ? (C_GREEN_B "Nexys 4 DDR 实时硬件面板 (MMIO 0x10004000)" C_RESET)
                       : (C_AMBER_B "Nexys 4 DDR 硬件面板 (主机虚拟模式)" C_RESET),
               W);
    snprintf(l1, sizeof(l1), "  " C_MUTED "LED[15:0]  " "%s" C_RESET C_CARD_BG "   " C_CYAN "0x%04X" C_RESET C_CARD_BG,
             dots, (unsigned)led);
    ui_box_line(C_BORDER, C_CARD_BG, l1, W);

    snprintf(l2, sizeof(l2),
             "  " C_MUTED "7-Seg 8位  " C_AMBER_B "[ %08X ]" C_RESET C_CARD_BG
             "  (%s)     " C_MUTED "SW[7:0] " C_CYAN "0x%02X" C_MUTED "   BTN[4:0] " C_CYAN "0x%02X" C_RESET C_CARD_BG,
             (unsigned)seg_val,
             seg_sw_en ? C_GREEN "软件接管" C_RESET C_CARD_BG : C_MUTED "实时 PC" C_RESET C_CARD_BG,
             (unsigned)sw, (unsigned)btn);
    ui_box_line(C_BORDER, C_CARD_BG, l2, W);

    snprintf(l3, sizeof(l3),
             "  " C_MUTED "按键状态   BTNC:%d  BTNU:%d  BTNL:%d  BTNR:%d  BTND:%d" C_RESET C_CARD_BG,
             (btn >> 0) & 1, (btn >> 1) & 1, (btn >> 2) & 1, (btn >> 3) & 1, (btn >> 4) & 1);
    ui_box_line(C_BORDER, C_CARD_BG, l3, W);
    ui_box_bottom(C_BORDER, W);
    fputs("\n", stdout);
    fflush(stdout);
}

/* ---- Dedicated Full-Screen Workspace Entry / Exit (Claude Code Alt-Screen) ---- */
static void ui_enter_workspace(const char *model) {
    printf("\033[?1049h\033[2J\033[1;1H\033]0;" U_SPARK " Nexys4 Code " U_MIDDOT " %.32s\007",
           model ? model : "deepseek-flash");
    fflush(stdout);
}

static void ui_set_bridge_status(int enabled, int state, const char *label) {
    if (!enabled) return;
    printf("\033]77;%d;%.40s\007", state, label ? label : "");
    fflush(stdout);
}

static void ui_leave_workspace(void) {
    fputs("\033]77;0;\007\033]0;\007\033[?1049l", stdout);
    fflush(stdout);
}

/* ---- Prompt Framing ---- */
static void ui_prompt_begin(void) {
    ui_rule(94);
    fputs("  " C_CORAL_B U_PROMPT C_RESET " ", stdout);
    fflush(stdout);
}

static void ui_prompt_begin_live(const char *model, int thinking_on,
                                 uint16_t led, uint32_t seg_val, int seg_sw_en,
                                 int bridge_live) {
    ui_rule(94);
    printf("  %s " C_WHITE_B "%.16s" C_MUTED " " U_MIDDOT " Bridge:%s"
           C_MUTED " " U_MIDDOT " Think:%s"
           C_MUTED " " U_MIDDOT " LED:" C_CYAN "0x%04X" C_MUTED " SEG:",
           bridge_live ? (C_GREEN U_DOT) : (C_RED U_CROSS),
           model ? model : "deepseek-flash",
           bridge_live ? (C_GREEN "在线") : (C_RED "未连"),
           thinking_on ? (C_AMBER_B "ON") : (C_MUTED "OFF"),
           (unsigned)led);
    if (seg_sw_en) printf(C_AMBER "%08X", (unsigned)seg_val);
    else           printf(C_MUTED "PC");
    printf(C_MUTED " " U_MIDDOT " " C_CYAN "/status /hw /think /exit" C_RESET "\n");
    ui_rule(94);
    fputs("  " C_CORAL_B U_PROMPT C_RESET " ", stdout);
    fflush(stdout);
}

static void ui_prompt_end(void) {
    ui_rule(94);
    fflush(stdout);
}

/* ---- Streaming Thinking Block (◆ Thinking + soft slate │ rail) ---- */
typedef struct {
    int active;
    int col;
} ui_think_t;

static void ui_think_begin(ui_think_t *t) {
    t->active = 1;
    t->col = 0;
    fputs("\n  " C_THINK_H U_DIAMOND " Thinking" C_MUTED " (DeepSeek-V4.1-Flash)" C_RESET "\n", stdout);
    fputs("    " C_BORDER U_V " " C_THINK, stdout);
    fflush(stdout);
}

static void ui_think_chunk(ui_think_t *t, const char *s) {
    if (!t->active) ui_think_begin(t);
    while (*s) {
        if (*s == '\r') { s++; continue; }
        if (*s == '\n') {
            fputs(C_RESET "\n    " C_BORDER U_V " " C_THINK, stdout);
            t->col = 0;
            s++;
            continue;
        }
        const char *start = s;
        uint32_t cp = 0;
        int w = ui_utf8_next(&s, &cp);
        if (t->col + w > 88) {
            fputs(C_RESET "\n    " C_BORDER U_V " " C_THINK, stdout);
            t->col = 0;
        }
        fwrite(start, 1, (size_t)(s - start), stdout);
        t->col += w;
    }
    fflush(stdout);
}

static void ui_think_end(ui_think_t *t) {
    if (!t->active) return;
    fputs(C_RESET "\n", stdout);
    t->active = 0;
    t->col = 0;
    fflush(stdout);
}

/* ---- Signature Claude Code Tool Cards: ● Tool(args) + ⎿ output ---- */
static void ui_tool_call(const char *name, const char *args, int first_in_group) {
    if (first_in_group) fputs("\n", stdout);
    printf("  " C_AMBER U_DOT C_RESET " " C_WHITE_B "%s" C_MUTED "(" C_CYAN "%s" C_MUTED ")" C_RESET "\n",
           name, args ? args : "");
    fflush(stdout);
}

static void ui_tool_result(int ok, const char *output) {
    const char *icon = ok ? (C_GREEN U_CHECK) : (C_RED U_CROSS);
    const char *p = output ? output : "";
    int line_no = 0;
    int extra_lines = 0;

    if (!p[0]) {
        printf("    " C_BORDER U_ELBOW "  %s " C_MUTED "(ok)" C_RESET "\n", icon);
        fflush(stdout);
        return;
    }

    while (*p) {
        const char *eol = p;
        while (*eol && *eol != '\n' && *eol != '\r') eol++;
        if (line_no < 5) {
            char seg[256];
            int len = (int)(eol - p);
            if (len > 220) len = 220;
            memcpy(seg, p, (size_t)len);
            seg[len] = 0;
            if (line_no == 0) {
                printf("    " C_BORDER U_ELBOW "  %s " C_TEXT "%s" C_RESET "\n", icon, seg);
            } else {
                printf("       " C_MUTED "%s" C_RESET "\n", seg);
            }
        } else {
            extra_lines++;
        }
        line_no++;
        p = eol;
        if (*p == '\r') p++;
        if (*p == '\n') p++;
    }
    if (extra_lines > 0) {
        printf("       " C_MUTED "... (+%d 行已折叠)" C_RESET "\n", extra_lines);
    }
    fflush(stdout);
}

static int ui_confirm_modal(const char *tool, const char *detail, int tty_in) {
    const int W = 92;
    char title[128];
    char body[512];
    snprintf(title, sizeof(title), C_AMBER_B U_WARN " 需要确认执行 (%s)" C_RESET, tool);
    snprintf(body, sizeof(body), "  " C_MUTED "命令: " C_WHITE_B "%.78s" C_RESET C_CARD_BG, detail);

    fputs("\n", stdout);
    ui_box_top(C_AMBER, title, W);
    ui_box_line(C_AMBER, C_CARD_BG, body, W);
    ui_box_line(C_AMBER, C_CARD_BG,
                "  " C_GREEN_B "[y]" C_TEXT " 允许执行   " C_RED "[n]" C_TEXT " 拒绝(默认)   "
                C_MUTED "[s]" C_TEXT " 停止本轮对话", W);
    ui_box_bottom(C_AMBER, W);
    fputs("  " C_AMBER U_PROMPT " 确认 [y/N/s]: " C_RESET, stdout);
    fflush(stdout);

    char ans[32];
    if (!fgets(ans, sizeof(ans), stdin)) return -1;
    if (!tty_in) {
        size_t al = strlen(ans);
        while (al > 0 && (ans[al - 1] == '\n' || ans[al - 1] == '\r')) ans[--al] = 0;
        printf(C_WHITE_B "%s" C_RESET "\n", ans);
    }
    if (ans[0] == 'y' || ans[0] == 'Y') return 1;
    if (ans[0] == 's' || ans[0] == 'S' || ans[0] == 'q' || ans[0] == 'Q') return -1;
    return 0;
}

/* ---- Streaming Markdown Renderer (for DeepSeek-V4.1-Flash replies) ---- */
typedef struct {
    int  started;
    int  in_code;
    char line_buf[512];
    int  line_len;
} ui_md_t;

static void ui_md_init(ui_md_t *m) {
    m->started  = 0;
    m->in_code  = 0;
    m->line_len = 0;
    m->line_buf[0] = 0;
}

static void ui_md_render_inline(const char *s, int start_col, int max_col) {
    int col = start_col;
    int bold = 0;
    int code = 0;
    while (*s) {
        if (!code && s[0] == '*' && s[1] == '*') {
            bold ^= 1;
            fputs(bold ? C_WHITE_B : (C_RESET C_TEXT), stdout);
            s += 2;
            continue;
        }
        if (s[0] == '`') {
            code ^= 1;
            fputs(code ? (C_CODE_BG C_CYAN) : (C_RESET C_TEXT), stdout);
            s++;
            continue;
        }
        const char *st = s;
        uint32_t cp = 0;
        int w = ui_utf8_next(&s, &cp);
        if (col + w > max_col) {
            fputs(C_RESET "\n    " C_TEXT, stdout);
            if (bold) fputs(C_WHITE_B, stdout);
            if (code) fputs(C_CODE_BG C_CYAN, stdout);
            col = 4;
        }
        fwrite(st, 1, (size_t)(s - st), stdout);
        col += w;
    }
    fputs(C_RESET "\n", stdout);
}

static void ui_md_flush_line(ui_md_t *m) {
    m->line_buf[m->line_len] = 0;
    const char *s = m->line_buf;

    /* Fenced code block toggle: ```lang */
    if (s[0] == '`' && s[1] == '`' && s[2] == '`') {
        if (!m->in_code) {
            const char *lang = s + 3;
            while (*lang == ' ') lang++;
            char hdr[96];
            if (lang[0]) snprintf(hdr, sizeof(hdr), C_CYAN "%s" C_RESET, lang);
            else         snprintf(hdr, sizeof(hdr), C_MUTED "code" C_RESET);
            ui_box_top(C_BORDER, hdr, 90);
            m->in_code = 1;
        } else {
            ui_box_bottom(C_BORDER, 90);
            m->in_code = 0;
        }
        m->line_len = 0;
        fflush(stdout);
        return;
    }

    if (m->in_code) {
        char code_line[256];
        snprintf(code_line, sizeof(code_line), "  " C_CYAN "%.86s" C_RESET C_CODE_BG, s);
        ui_box_line(C_BORDER, C_CODE_BG, code_line, 90);
        m->line_len = 0;
        fflush(stdout);
        return;
    }

    if (!m->started && s[0] != 0) {
        m->started = 1;
        fputs("\n  " C_CORAL U_DOT " " C_TEXT, stdout);
        if (s[0] == '#') {
            while (*s == '#' || *s == ' ') s++;
            fputs(C_AMBER_B, stdout);
            ui_md_render_inline(s, 4, UI_COLS);
        } else {
            ui_md_render_inline(s, 4, UI_COLS);
        }
        m->line_len = 0;
        fflush(stdout);
        return;
    }

    if (s[0] == 0) {
        if (m->started) fputs("\n", stdout);
        m->line_len = 0;
        fflush(stdout);
        return;
    }

    if (s[0] == '#') {
        while (*s == '#' || *s == ' ') s++;
        fputs("    " C_AMBER_B, stdout);
        ui_md_render_inline(s, 4, UI_COLS);
    } else if ((s[0] == '-' || s[0] == '*') && s[1] == ' ') {
        fputs("    " C_CORAL U_BULLET " " C_TEXT, stdout);
        ui_md_render_inline(s + 2, 6, UI_COLS);
    } else {
        fputs("    " C_TEXT, stdout);
        ui_md_render_inline(s, 4, UI_COLS);
    }
    m->line_len = 0;
    fflush(stdout);
}

static void ui_md_chunk(ui_md_t *m, const char *s) {
    while (*s) {
        if (*s == '\r') { s++; continue; }
        if (*s == '\n') {
            ui_md_flush_line(m);
            s++;
            continue;
        }
        if (m->line_len < (int)sizeof(m->line_buf) - 2) {
            m->line_buf[m->line_len++] = *s;
        }
        s++;
    }
}

static void ui_md_finish(ui_md_t *m) {
    if (m->line_len > 0) ui_md_flush_line(m);
    if (m->in_code) {
        ui_box_bottom(C_BORDER, 90);
        m->in_code = 0;
    }
    fflush(stdout);
}

static void ui_draw_footer(const char *model, int tools_used,
                           int elapsed_ms, int total_tok, int thinking_on) {
    printf("  " C_MUTED U_SPARK " %s  " U_MIDDOT "  %d tools  " U_MIDDOT
           "  %d.%ds  " U_MIDDOT "  %d tok  " U_MIDDOT "  Thinking %s" C_RESET "\n\n",
           model, tools_used, elapsed_ms / 1000, (elapsed_ms % 1000) / 100,
           total_tok, thinking_on ? "ON" : "OFF");
    fflush(stdout);
}

static void ui_draw_error(const char *msg) {
    printf("\n  " C_RED U_CROSS " 错误: %s" C_RESET "\n\n", msg);
    fflush(stdout);
}

#endif /* NX4_UI_H */
