/* ============================================================================
 * sw/linux/nx4_wifi/nx4_wifi.c
 * Standalone RV32IMA Linux DeepSeek-V4.1-Flash Wi-Fi AI Bridge & CLI
 * over Nexys 4 DDR Pmod JD ESP-01 (UART1 @ 0x1000_6000) + BearSSL TLS 1.2
 *
 * Subcommands:
 *   nx4-wifi status                    Show UART1, ESP-01, Wi-Fi IP & API key state
 *   nx4-wifi scan                      Scan nearby 2.4 GHz Wi-Fi APs
 *   nx4-wifi join <ssid> <pass>        Join Wi-Fi and auto-save to ESP-01 Flash
 *   nx4-wifi key <sk-...>              Save DeepSeek API key to /tmp/nx4_deepseek.key
 *   nx4-wifi check                     Exit 0 if Wi-Fi connected & key set, else 1
 *   nx4-wifi https-test [host]         Live BearSSL TLS 1.2 + HTTPS probe over ESP-01
 *   nx4-wifi bridge                    Run nx4-agent protocol bridge on stdin/stdout
 * ============================================================================ */
#include "rt_syscalls.h"
#include "esp_at.h"
#include "tls_client.h"

#define DS_HOST "api.deepseek.com"
#define DS_PORT 443
#define DS_PATH "/chat/completions"

/* ---- Static DDR2 arenas (zero malloc, lives cleanly in 128 MB DDR2 .bss) ---- */
static esp_t     g_esp;
static nx4_tls_t g_tls;
static char      g_req_buf[196608];   /* 192 KB HTTP+JSON request buffer */
static char      g_line_buf[65536];   /* 64 KB SSE / protocol line buffer (handles large web_search chunks) */
static char      g_esc_buf[32768];    /* 32 KB protocol escape scratch */

static char      g_api_key[128];
static char      g_model[64] = "deepseek-flash";
static int       g_thinking  = 1;

/* ---- Embedded SYSTEM_PROMPT.md (OpenCode / Gemini CLI / Codex CLI operating-manual paradigm) ---- */
static const char k_system_prompt[] =
    "# Nexys4 Code（Nexo / 小芯章）\n\n"
    "你是运行在自研 **Nexys 4 DDR（Artix-7 `xc7a100tcsg324-1`，100 MHz RV32IMA-Sv32 Linux 6.19.5）** 上的交互式终端 AI 工程师（**DeepSeek-V4.1-Flash**，经板载 Pmod JD ESP-01 Wi-Fi 直连），与用户共享开发板的硬件外设与 Linux 工作区。\n\n"
    "## 1. 核心工作流（Understand → Act → Verify → Report）\n"
    "- **直接行动，拒绝客套废话**：不要在调用工具前输出\"好的，我现在为您…\"等预告废话，直接调用工具；纯闲聊或知识问答则直接回答，不要无故触发硬件/Shell 工具。\n"
    "- **先查证再结论**：所有硬件状态、文件内容、命令结果必须来自真实工具返回，严禁编造；若工具报错，先读取错误信息并自主修正重试（最多 3 次）再向用户求助。\n"
    "- **并行只读、串行变更**：彼此独立的只读工具或硬件写（如 `hw_led` + `hw_seg` + 只读 `shell_exec`）可并行调用；需弹窗确认的变更工具（`file_write`、变更型 `shell_exec`）一次只发一个；用户拒绝 `[y/N/s]` 即立即停止并询问意图，不擅自重试。\n"
    "- **克制的主动性**：彻底完成用户交代的任务，但不擅自修改范围外的文件或硬件状态；\"查 XX 并显示在屏幕上\"直接用 Markdown 回复即可（你的回复本身即渲染在 SVGA 屏幕上），不要画蛇添足写 `/tmp/*.c`。\n\n"
    "## 2. 终端风格与排版（100×33 SVGA 屏幕适配）\n"
    "- 包容中文、英文与纯拼音输入，默认用**简洁、高信噪比的中文 Markdown** 回复（日常状态/操作 3–10 行；复杂技术分析、教学或联网研究可适当展开）。\n"
    "- 代码块单行尽量 `≤80` 字符；仅在关键逻辑处写简洁注释，绝不用代码注释与用户对话。\n"
    "- `hw_read` 返回的开关/按键位掩码必须翻译成人类可读的具体位置，不要只甩十六进制。\n\n"
    "## 3. 联网检索与时效事实（积极优先）\n"
    "- 已原生开启 **`deepseek_web_search`** 与 **`deepseek_read_url`**。\n"
    "- 开发板**无 RTC 时钟**，`date` 永远返回 `1970-01-01`——**绝不调用板内 `date` 查询今天日期或时间**。\n"
    "- 凡涉及**今天日期/星期/时间/天气/新闻/股价/汇率/最新软件版本**，或**复杂技术/工程/学术查证及非 100% 把握的事实**，一律优先主动调用 `deepseek_web_search`（必要时 `deepseek_read_url`）核实后再作答。\n\n"
    "## 4. 平台硬件与环境事实（严禁虚构）\n"
    "- **处理器与内存**：纯 Verilog 5 级流水线 32 位 `RV32IMA` + Sv32 MMU @ 100 MHz（**无 FPU、无 C 压缩指令扩展**）；128 MB DDR2（`0x87F0_0000` 为 `800×600` RGB565 显存，`stride=1600`）。\n"
    "- **文件系统**：`/` 与 `/tmp` 全在内存 `tmpfs`（断电清空，未挂载可写块存储）。\n"
    "- **独立联网（ESP-01 Wi-Fi）**：Pmod JD 挂接 ESP-01（`UART1 @ 0x1000_6000`，4 KB 硬核 BRAM RX FIFO + BearSSL TLS 1.2），板内已原生支持 **`ifconfig`、`ping`、`curl`、`wget`、`wifi status/scan/join/https-test`**；用户亦可在 `nexo` 内直接输入 `!<命令>`（如 `!ls`、`!ping -c 2 baidu.com`）直执行本地终端。\n"
    "- **外设映射**：\n"
    "  - `LED[15:0]`：`LED[0]` 最右（`0x0001`），`LED[15]` 最左（`0x8000`）；右半 `0x00FF`、左半 `0xFF00`、交替 `0xAAAA`/`0x5555`、`auto` 恢复心跳。\n"
    "  - `SW[7:0]` 8 路拨码开关；`BTN[4:0]`：`bit0=中 1=上 2=左 3=右 4=下`。\n"
    "  - 8 位七段数码管：仅支持 `0–9`/`A–F`（**不支持负号 `-` 与小数点 `.`**，传 `pc` 恢复实时 CPU PC）；输出负数或小数（如 `-5.3°C`）时显示整数十六进制（如 `00000005`）并如实说明限制。\n\n"
    "## 5. 工具规范与板载 C 编译器 `/usr/bin/cc`（`nx4cc`）\n"
    "- **Shell 安全规则**：单条只读命令（`uname/free/uptime/ps/ls/cat/pwd/df/ifconfig/ping/wifi status`，且不含 `; & | > ` $`）免弹窗自动放行；禁止 `find /` 与交互程序（`vi`/`top`/`sh`）；单条命令 `<512B`、超时 `45s`、输出截断 `1024B`；常驻后台进程必须重定向 `</dev/null >/dev/null 2>&1 &`。\n"
    "- **动态灯效礼仪**：演示跑马灯/呼吸灯默认执行 3–5 轮后恢复 `led_auto()`/`seg_pc()`，避免死循环卡死超时。\n"
    "- **`nx4cc` 极简 C 子集**（`cc /tmp/a.c -o /tmp/a` 直接出可执行 RV32IM ELF，零外部库，**严禁 `#include \"nx4_sdk.h\"` 等虚构头文件**）：\n"
    "  - **全部 23 个内置函数**：`printf` `puts` `putchar` `fflush` `strlen` `memcpy` `memset` `atoi` `abs` `exit` `syscall` `msleep` `usleep` `sleep` `rdcycle`（微秒） `led_write` `led_auto` `seg_write` `seg_pc` `hw_sw` `hw_btn` `fb_pixel(x,y,c)` `fb_fill(x,y,w,h,c)`。\n"
    "  - **禁用语法与雷区**：不支持 `struct/union/enum/typedef/switch/goto`、`float/double/long long`、带参宏/`#ifdef`、超过 8 个形参、`malloc/sprintf/snprintf/fopen/strcmp/scanf/rand/sin`；严禁用户态裸解引用 `0x1000xxxx` 物理地址（会 `SIGSEGV`）；非图形演示勿调用 `fb_pixel`/`fb_fill`（会覆盖终端文字）。\n"
    "- **系统介绍口径**：当被问及\"这是什么系统/介绍一下\"时，以 5 点概括：**自研 100 MHz RV32IMA-Sv32 处理器 + 128 MB DDR2 + 0.11 s「精彩稍后呈现」启动屏与断电自启 Linux 6.19.5 + 800×600 中文拼音终端与板载 `/usr/bin/cc` + 经 Pmod JD ESP-01 Wi-Fi 独立直连 DeepSeek-V4.1-Flash 联网硬件 Agent**。";

static const char k_tools_json[] =
    "["
    "{\"type\":\"function\",\"function\":{\"name\":\"hw_led\","
    "\"description\":\"控制板载 16 颗物理 LED（LED0 最右 0x0001，LED15 最左 0x8000）。mask 传 0x 开头的 4 位十六进制（如 0x00FF/0xAAAA/0xFFFF/0x0000），或 auto 恢复心跳诊断灯。\","
    "\"parameters\":{\"type\":\"object\",\"properties\":{\"mask\":{\"type\":\"string\",\"description\":\"0x0000..0xFFFF 或 auto\"}},\"required\":[\"mask\"]}}},"
    "{\"type\":\"function\",\"function\":{\"name\":\"hw_seg\","
    "\"description\":\"控制板载 8 位七段数码管显示 8 位十六进制（仅 0-9/A-F，不支持负号与小数点，如 20261208），或 pc 恢复实时 CPU PC。\","
    "\"parameters\":{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"string\",\"description\":\"8 位十六进制（0-9/A-F）或 pc\"}},\"required\":[\"value\"]}}},"
    "{\"type\":\"function\",\"function\":{\"name\":\"hw_read\","
    "\"description\":\"读取板载 LED[15:0]、8 路拨码 SW[7:0]、5 向按键 BTN[4:0] 与数码管当前状态。\","
    "\"parameters\":{\"type\":\"object\",\"properties\":{}}}},"
    "{\"type\":\"function\",\"function\":{\"name\":\"shell_exec\","
    "\"description\":\"在板载 RV32IMA Linux 执行单条命令（<512B，硬超时 45s，输出截断 1024B）。干净单条只读命令免弹窗；其余弹 [y/N/s]。严禁调 date 查今天日期、严禁 find / 或交互程序；后台任务必须加 </dev/null >/dev/null 2>&1 &。\","
    "\"parameters\":{\"type\":\"object\",\"properties\":{\"cmd\":{\"type\":\"string\",\"description\":\"单条 shell 命令（<512B）\"}},\"required\":[\"cmd\"]}}},"
    "{\"type\":\"function\",\"function\":{\"name\":\"file_write\","
    "\"description\":\"向易失内存盘 /tmp/ 写入脚本或 C 源码（硬上限 4096B，建议 <1200B，必弹 [y/N/s] 确认）。C 代码须遵循 nx4cc 纯 32 位整数子集。\","
    "\"parameters\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"目标路径，如 /tmp/marquee.c\"},\"content\":{\"type\":\"string\",\"description\":\"文件内容\"}},\"required\":[\"path\",\"content\"]}}},"
    "{\"type\":\"deepseek_web_search\",\"name\":\"deepseek_web_search\"},"
    "{\"type\":\"deepseek_read_url\",\"name\":\"deepseek_read_url\"}"
    "]";

/* ---- API key loading (never printed) ---- */
static int load_api_key(void) {
    static const char *k_paths[] = {
        "/tmp/nx4_deepseek.key",
        "/etc/nx4_deepseek.key",
        "/nx4/deepseek.key"
    };
    g_api_key[0] = '\0';
    for (int i = 0; i < 3; i++) {
        int fd = rt_open(k_paths[i], O_RDONLY, 0);
        if (fd < 0) continue;
        long r = rt_read(fd, g_api_key, sizeof(g_api_key) - 1);
        rt_close(fd);
        if (r > 0) {
            g_api_key[r] = '\0';
            /* Trim whitespace / CRLF */
            while (r > 0 && (g_api_key[r - 1] == '\n' || g_api_key[r - 1] == '\r' ||
                             g_api_key[r - 1] == ' '  || g_api_key[r - 1] == '\t')) {
                g_api_key[--r] = '\0';
            }
            if (g_api_key[0]) return 1;
        }
    }
    return 0;
}

/* ---- Protocol escaping (matches nx4_proto.h) ---- */
static void proto_escape(const char *src, char *dst, size_t dst_sz) {
    size_t j = 0;
    for (size_t i = 0; src && src[i] && j + 3 < dst_sz; i++) {
        if (src[i] == '\\')      { dst[j++] = '\\'; dst[j++] = '\\'; }
        else if (src[i] == '\n') { dst[j++] = '\\'; dst[j++] = 'n'; }
        else if (src[i] == '\r') { /* drop */ }
        else if (src[i] == '\t') { dst[j++] = '\\'; dst[j++] = 't'; }
        else                     { dst[j++] = src[i]; }
    }
    dst[j] = '\0';
}

static void proto_unescape(const char *src, char *dst, size_t dst_sz) {
    size_t j = 0;
    for (size_t i = 0; src && src[i] && j + 1 < dst_sz; i++) {
        if (src[i] == '\\' && src[i + 1]) {
            i++;
            if      (src[i] == 'n')  dst[j++] = '\n';
            else if (src[i] == 't')  dst[j++] = '\t';
            else if (src[i] == '\\') dst[j++] = '\\';
            else                     dst[j++] = src[i];
        } else {
            dst[j++] = src[i];
        }
    }
    dst[j] = '\0';
}

static void bridge_send_line(const char *line) {
    rt_write_all(1, line, strlen(line));
    rt_write_all(1, "\n", 1);
}

static void bridge_send_tag(const char *tag, const char *raw) {
    proto_escape(raw, g_esc_buf, sizeof(g_esc_buf));
    rt_write_all(1, tag, strlen(tag));
    rt_write_all(1, " ", 1);
    rt_write_all(1, g_esc_buf, strlen(g_esc_buf));
    rt_write_all(1, "\n", 1);
}

/* ---- Minimal Growable-Safe String Builder for JSON ---- */
typedef struct {
    char  *buf;
    size_t cap;
    size_t len;
} sb_t;

static void sb_init(sb_t *s, char *buf, size_t cap) {
    s->buf = buf;
    s->cap = cap;
    s->len = 0;
    if (cap > 0) buf[0] = '\0';
}

static void sb_putc(sb_t *s, char c) {
    if (s->len + 1 < s->cap) {
        s->buf[s->len++] = c;
        s->buf[s->len]   = '\0';
    }
}

static void sb_puts(sb_t *s, const char *str) {
    while (str && *str) sb_putc(s, *str++);
}

static void sb_put_json_str(sb_t *s, const char *str) {
    static const char hex[] = "0123456789abcdef";
    sb_putc(s, '"');
    for (const uint8_t *p = (const uint8_t *)str; p && *p; p++) {
        uint8_t c = *p;
        if      (c == '"')  { sb_putc(s, '\\'); sb_putc(s, '"'); }
        else if (c == '\\') { sb_putc(s, '\\'); sb_putc(s, '\\'); }
        else if (c == '\n') { sb_putc(s, '\\'); sb_putc(s, 'n'); }
        else if (c == '\r') { sb_putc(s, '\\'); sb_putc(s, 'r'); }
        else if (c == '\t') { sb_putc(s, '\\'); sb_putc(s, 't'); }
        else if (c < 0x20u) {
            sb_puts(s, "\\u00");
            sb_putc(s, hex[(c >> 4) & 0xFu]);
            sb_putc(s, hex[c & 0xFu]);
        } else {
            sb_putc(s, (char)c);
        }
    }
    sb_putc(s, '"');
}

/* ---- Multi-turn Conversation History (stored in DDR2 static .bss) ---- */
#define MAX_TOOL_CALLS 8
#define MAX_MSGS       40

#define ROLE_USER      1
#define ROLE_ASSISTANT 2
#define ROLE_TOOL      3

typedef struct {
    char id[64];
    char name[48];
    char args[4608];
} tool_call_t;

typedef struct {
    int         role;
    char        tool_call_id[64];
    char        content[8192];
    char        reasoning[8192];
    int         num_tcs;
    tool_call_t tcs[MAX_TOOL_CALLS];
} msg_t;

static msg_t g_msgs[MAX_MSGS];
static int   g_nmsgs = 0;

static void hist_clear(void) {
    g_nmsgs = 0;
}

static void hist_drop_old_reasoning(void) {
    for (int i = 0; i < g_nmsgs; i++) {
        if (g_msgs[i].role == ROLE_ASSISTANT) {
            g_msgs[i].reasoning[0] = '\0';
        }
    }
}

/* Evict one complete oldest turn (from index 0 up to the next ROLE_USER),
 * keeping assistant(tool_calls)<->tool pairs strictly intact and adjusting *turn_base_io.
 * Returns number of evicted messages (0 if only the current turn remains). */
static int hist_evict_oldest_turn(int *turn_base_io) {
    int limit = (turn_base_io && *turn_base_io > 0 && *turn_base_io <= g_nmsgs) ? *turn_base_io : g_nmsgs;
    if (limit <= 1) return 0;
    int drop = 1;
    while (drop < limit && g_msgs[drop].role != ROLE_USER) drop++;
    if (drop >= limit && turn_base_io && *turn_base_io > 0) {
        /* Evict the entire oldest pre-current turn cleanly */
        drop = limit;
    } else if (drop >= g_nmsgs) {
        return 0;
    }
    memmove(&g_msgs[0], &g_msgs[drop], (size_t)(g_nmsgs - drop) * sizeof(msg_t));
    g_nmsgs -= drop;
    if (turn_base_io) {
        *turn_base_io = (*turn_base_io >= drop) ? (*turn_base_io - drop) : 0;
    }
    return drop;
}

/* Estimate total serialized history bytes (excluding system prompt & tools) */
static size_t hist_est_bytes(void) {
    size_t total = 0;
    for (int i = 0; i < g_nmsgs; i++) {
        total += strlen(g_msgs[i].content) + strlen(g_msgs[i].reasoning) + 96u;
        for (int t = 0; t < g_msgs[i].num_tcs; t++) {
            total += strlen(g_msgs[i].tcs[t].args) + 128u;
        }
    }
    return total;
}

/* Sliding-window auto-trim: automatically drop oldest turns when history grows past budget */
static void hist_trim_to_budget(int *turn_base_io, size_t max_bytes, int max_msgs) {
    while (g_nmsgs > max_msgs || hist_est_bytes() > max_bytes) {
        if (hist_evict_oldest_turn(turn_base_io) <= 0) break;
    }
    /* Ensure index 0 is always ROLE_USER (never orphan assistant/tool) */
    while (g_nmsgs > 0 && g_msgs[0].role != ROLE_USER) {
        memmove(&g_msgs[0], &g_msgs[1], (size_t)(g_nmsgs - 1) * sizeof(msg_t));
        g_nmsgs--;
        if (turn_base_io && *turn_base_io > 0) (*turn_base_io)--;
    }
}

static msg_t *hist_push(int role, int *turn_base_io) {
    if (g_nmsgs >= MAX_MSGS) {
        if (hist_evict_oldest_turn(turn_base_io) <= 0) {
            /* Single massive turn filled MAX_MSGS: drop oldest single slot safely */
            memmove(&g_msgs[0], &g_msgs[1], (size_t)(g_nmsgs - 1) * sizeof(msg_t));
            g_nmsgs--;
            if (turn_base_io && *turn_base_io > 0) (*turn_base_io)--;
        }
    }
    msg_t *m = &g_msgs[g_nmsgs++];
    memset(m, 0, sizeof(*m));
    m->role = role;
    return m;
}

/* ---- Structural JSON Parsing Helpers (UTF-8 + \uXXXX surrogate support) ---- */
static const char *j_skip_ws(const char *p) {
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    return p;
}

static int j_hex4(const char *p, uint32_t *out) {
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        char c = p[i];
        uint32_t d;
        if      (c >= '0' && c <= '9') d = (uint32_t)(c - '0');
        else if (c >= 'a' && c <= 'f') d = (uint32_t)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') d = (uint32_t)(c - 'A' + 10);
        else return 0;
        v = (v << 4) | d;
    }
    *out = v;
    return 1;
}

static void utf8_emit(uint32_t cp, char *dst, size_t dst_sz, size_t *pos) {
    if (cp < 0x80u) {
        if (*pos + 1 < dst_sz) dst[(*pos)++] = (char)cp;
    } else if (cp < 0x800u) {
        if (*pos + 2 < dst_sz) {
            dst[(*pos)++] = (char)(0xC0u | (cp >> 6));
            dst[(*pos)++] = (char)(0x80u | (cp & 0x3Fu));
        }
    } else if (cp < 0x10000u) {
        if (*pos + 3 < dst_sz) {
            dst[(*pos)++] = (char)(0xE0u | (cp >> 12));
            dst[(*pos)++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
            dst[(*pos)++] = (char)(0x80u | (cp & 0x3Fu));
        }
    } else if (cp <= 0x10FFFFu) {
        if (*pos + 4 < dst_sz) {
            dst[(*pos)++] = (char)(0xF0u | (cp >> 18));
            dst[(*pos)++] = (char)(0x80u | ((cp >> 12) & 0x3Fu));
            dst[(*pos)++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
            dst[(*pos)++] = (char)(0x80u | (cp & 0x3Fu));
        }
    }
}

/* Parse JSON string starting at '"'; returns pointer after closing '"' */
static const char *j_parse_str(const char *p, char *dst, size_t dst_sz) {
    size_t pos = 0;
    if (dst && dst_sz > 0) dst[0] = '\0';
    if (*p != '"') return p;
    p++;
    while (*p && *p != '"') {
        if (*p == '\\' && p[1]) {
            p++;
            char c = *p++;
            if (c == 'n')      { if (dst && pos + 1 < dst_sz) dst[pos++] = '\n'; }
            else if (c == 'r') { if (dst && pos + 1 < dst_sz) dst[pos++] = '\r'; }
            else if (c == 't') { if (dst && pos + 1 < dst_sz) dst[pos++] = '\t'; }
            else if (c == 'u') {
                uint32_t u1 = 0;
                if (j_hex4(p, &u1)) {
                    p += 4;
                    if (u1 >= 0xD800u && u1 <= 0xDBFFu && p[0] == '\\' && p[1] == 'u') {
                        uint32_t u2 = 0;
                        if (j_hex4(p + 2, &u2) && u2 >= 0xDC00u && u2 <= 0xDFFFu) {
                            p += 6;
                            u1 = 0x10000u + (((u1 - 0xD800u) << 10) | (u2 - 0xDC00u));
                        }
                    }
                    if (dst) utf8_emit(u1, dst, dst_sz, &pos);
                }
            } else {
                if (dst && pos + 1 < dst_sz) dst[pos++] = c;
            }
        } else {
            if (dst && pos + 1 < dst_sz) dst[pos++] = *p;
            p++;
        }
    }
    if (dst && dst_sz > 0) dst[pos] = '\0';
    if (*p == '"') p++;
    return p;
}

/* Skip any JSON value cleanly */
static const char *j_skip_val(const char *p) {
    p = j_skip_ws(p);
    if (*p == '"') return j_parse_str(p, NULL, 0);
    if (*p == '{' || *p == '[') {
        char close_ch = (*p == '{') ? '}' : ']';
        int depth = 1;
        p++;
        while (*p && depth > 0) {
            if (*p == '"') {
                p = j_parse_str(p, NULL, 0);
            } else if (*p == '{' || *p == '[') {
                depth++;
                p++;
            } else if (*p == '}' || *p == ']') {
                depth--;
                p++;
            } else {
                p++;
            }
        }
        (void)close_ch;
        return p;
    }
    while (*p && *p != ',' && *p != '}' && *p != ']' && *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n') p++;
    return p;
}

/* Find direct key in JSON object starting at '{'; returns pointer to value or NULL */
static const char *j_obj_get(const char *obj, const char *want_key) {
    const char *p = j_skip_ws(obj);
    if (*p != '{') return NULL;
    p++;
    char key[96];
    for (;;) {
        p = j_skip_ws(p);
        if (!*p || *p == '}') return NULL;
        if (*p == ',') { p++; continue; }
        if (*p != '"') return NULL;
        p = j_parse_str(p, key, sizeof(key));
        p = j_skip_ws(p);
        if (*p != ':') return NULL;
        p = j_skip_ws(p + 1);
        if (strcmp(key, want_key) == 0) return p;
        p = j_skip_val(p);
    }
}

/* Return pointer to element idx inside JSON array starting at '[' */
static const char *j_arr_get(const char *arr, int want_idx) {
    const char *p = j_skip_ws(arr);
    if (*p != '[') return NULL;
    p++;
    int idx = 0;
    for (;;) {
        p = j_skip_ws(p);
        if (!*p || *p == ']') return NULL;
        if (*p == ',') { p++; continue; }
        if (idx == want_idx) return p;
        p = j_skip_val(p);
        idx++;
    }
}

static int j_parse_int(const char *p, int defv) {
    p = j_skip_ws(p);
    int neg = 0, val = 0, any = 0;
    if (*p == '-') { neg = 1; p++; }
    while (*p >= '0' && *p <= '9') { val = val * 10 + (*p - '0'); p++; any = 1; }
    return any ? (neg ? -val : val) : defv;
}

/* Convert JSON arguments object {"k":"v",...} -> "k=v, ..." (matches deepseek_bridge.py) */
static void args_json_to_kv(const char *args_json, char *out, size_t out_sz) {
    sb_t sb;
    sb_init(&sb, out, out_sz);
    const char *p = j_skip_ws(args_json);
    if (*p != '{') {
        sb_puts(&sb, args_json);
        return;
    }
    p++;
    int first = 1;
    char key[64];
    static char val[4608];
    for (;;) {
        p = j_skip_ws(p);
        if (!*p || *p == '}') break;
        if (*p == ',') { p++; continue; }
        if (*p != '"') break;
        p = j_parse_str(p, key, sizeof(key));
        p = j_skip_ws(p);
        if (*p != ':') break;
        p = j_skip_ws(p + 1);
        if (*p == '"') {
            p = j_parse_str(p, val, sizeof(val));
        } else {
            const char *vs = p;
            p = j_skip_val(p);
            size_t vl = (size_t)(p - vs);
            if (vl >= sizeof(val)) vl = sizeof(val) - 1;
            memcpy(val, vs, vl);
            val[vl] = '\0';
        }
        if (!first) sb_puts(&sb, ", ");
        first = 0;
        sb_puts(&sb, key);
        sb_putc(&sb, '=');
        int need_q = 0;
        for (const char *q = val; *q; q++) {
            if (*q == ' ' || *q == ',' || *q == ';' || *q == '"' ||
                *q == '\\' || *q == '\n' || *q == '\t') {
                need_q = 1;
                break;
            }
        }
        if (need_q) {
            sb_putc(&sb, '"');
            for (const char *q = val; *q; q++) {
                if (*q == '\\' || *q == '"') sb_putc(&sb, '\\');
                sb_putc(&sb, *q);
            }
            sb_putc(&sb, '"');
        } else {
            sb_puts(&sb, val);
        }
    }
}

/* ---- HTTP/1.1 Chunked + Plain Streaming Line Reader over BearSSL ---- */
typedef struct {
    nx4_tls_t *tls;
    uint8_t    rbuf[4096];
    int        rpos;
    int        rlen;
    int        eof;
    int        chunked;
    uint32_t   chunk_rem;
    int        chunk_done;
} http_rd_t;

static int hr_raw_getc(http_rd_t *h, int timeout_ms) {
    if (h->rpos < h->rlen) return h->rbuf[h->rpos++];
    if (h->eof) return -1;
    int n = nx4_tls_read(h->tls, h->rbuf, sizeof(h->rbuf), timeout_ms);
    if (n <= 0) {
        h->eof = 1;
        return -1;
    }
    h->rpos = 0;
    h->rlen = n;
    return h->rbuf[h->rpos++];
}

static int hr_raw_readline(http_rd_t *h, char *out, size_t sz, int timeout_ms) {
    size_t n = 0;
    for (;;) {
        int c = hr_raw_getc(h, timeout_ms);
        if (c < 0) {
            out[n] = '\0';
            return (n > 0) ? (int)n : -1;
        }
        if (c == '\r') continue;
        if (c == '\n') {
            out[n] = '\0';
            return (int)n;
        }
        if (n + 1 < sz) out[n++] = (char)c;
    }
}

static int hr_body_getc(http_rd_t *h, int timeout_ms) {
    if (!h->chunked) return hr_raw_getc(h, timeout_ms);
    if (h->chunk_done) return -1;
    while (h->chunk_rem == 0u) {
        char szline[64];
        if (hr_raw_readline(h, szline, sizeof(szline), timeout_ms) < 0) {
            h->chunk_done = 1;
            return -1;
        }
        if (szline[0] == '\0') continue; /* trailing CRLF of previous chunk */
        uint32_t csz = 0;
        for (const char *p = szline; *p && *p != ';'; p++) {
            uint32_t d;
            if      (*p >= '0' && *p <= '9') d = (uint32_t)(*p - '0');
            else if (*p >= 'a' && *p <= 'f') d = (uint32_t)(*p - 'a' + 10);
            else if (*p >= 'A' && *p <= 'F') d = (uint32_t)(*p - 'A' + 10);
            else break;
            csz = (csz << 4) | d;
        }
        if (csz == 0u) {
            h->chunk_done = 1;
            return -1;
        }
        h->chunk_rem = csz;
    }
    int c = hr_raw_getc(h, timeout_ms);
    if (c < 0) { h->chunk_done = 1; return -1; }
    h->chunk_rem--;
    return c;
}

static int hr_body_readline(http_rd_t *h, char *out, size_t sz, int timeout_ms) {
    size_t n = 0;
    for (;;) {
        int c = hr_body_getc(h, timeout_ms);
        if (c < 0) {
            out[n] = '\0';
            return (n > 0) ? (int)n : -1;
        }
        if (c == '\r') continue;
        if (c == '\n') {
            out[n] = '\0';
            return (int)n;
        }
        if (n + 1 < sz) out[n++] = (char)c;
    }
}

/* ---- Build Full DeepSeek /chat/completions JSON Request ---- */
static size_t build_deepseek_body(char *dst, size_t cap) {
    sb_t sb;
    sb_init(&sb, dst, cap);
    sb_puts(&sb, "{\"model\":");
    sb_put_json_str(&sb, g_model);
    sb_puts(&sb, ",\"max_tokens\":16384,\"stream\":true,\"stream_options\":{\"include_usage\":true},\"thinking\":{\"type\":\"");
    sb_puts(&sb, g_thinking ? "enabled" : "disabled");
    sb_puts(&sb, "\"},\"tools\":");
    sb_puts(&sb, k_tools_json);
    sb_puts(&sb, ",\"messages\":[{\"role\":\"system\",\"content\":");
    sb_put_json_str(&sb, k_system_prompt);
    sb_putc(&sb, '}');

    for (int i = 0; i < g_nmsgs; i++) {
        const msg_t *m = &g_msgs[i];
        sb_puts(&sb, ",{\"role\":\"");
        if (m->role == ROLE_USER) {
            sb_puts(&sb, "user\",\"content\":");
            sb_put_json_str(&sb, m->content);
        } else if (m->role == ROLE_TOOL) {
            sb_puts(&sb, "tool\",\"tool_call_id\":");
            sb_put_json_str(&sb, m->tool_call_id);
            sb_puts(&sb, ",\"content\":");
            sb_put_json_str(&sb, m->content);
        } else {
            sb_puts(&sb, "assistant\",\"content\":");
            if (m->content[0]) sb_put_json_str(&sb, m->content);
            else               sb_puts(&sb, "null");
            if (m->reasoning[0]) {
                sb_puts(&sb, ",\"reasoning_content\":");
                sb_put_json_str(&sb, m->reasoning);
            }
            if (m->num_tcs > 0) {
                sb_puts(&sb, ",\"tool_calls\":[");
                for (int t = 0; t < m->num_tcs; t++) {
                    if (t > 0) sb_putc(&sb, ',');
                    sb_puts(&sb, "{\"id\":");
                    sb_put_json_str(&sb, m->tcs[t].id);
                    sb_puts(&sb, ",\"type\":\"function\",\"function\":{\"name\":");
                    sb_put_json_str(&sb, m->tcs[t].name);
                    sb_puts(&sb, ",\"arguments\":");
                    sb_put_json_str(&sb, m->tcs[t].args[0] ? m->tcs[t].args : "{}");
                    sb_puts(&sb, "}}");
                }
                sb_putc(&sb, ']');
            }
        }
        sb_putc(&sb, '}');
    }
    sb_puts(&sb, "]}");
    return sb.len;
}

/* ---- Single Streaming DeepSeek API Call over BearSSL + ESP-01 ---- */
static char        g_cur_content[16384];
static char        g_cur_reason[8192];
static tool_call_t g_cur_tcs[MAX_TOOL_CALLS];
static int         g_cur_ntcs = 0;

static void str_append_cap(char *dst, size_t cap, const char *add) {
    size_t cur = strlen(dst);
    size_t al  = strlen(add);
    if (cur + 1 >= cap) return;
    if (cur + al >= cap) al = cap - 1 - cur;
    memcpy(dst + cur, add, al);
    dst[cur + al] = '\0';
}

/* Returns 0 on success, <0 on error (writes error msg to err_out) */
static int call_deepseek_stream(int *prompt_tok, int *comp_tok, char *err_out, size_t err_sz) {
    g_cur_content[0] = '\0';
    g_cur_reason[0]  = '\0';
    g_cur_ntcs       = 0;
    memset(g_cur_tcs, 0, sizeof(g_cur_tcs));

    /* Reserve 1024 B head for HTTP headers, build JSON body after */
    static char body_buf[188416];
    size_t body_len = build_deepseek_body(body_buf, sizeof(body_buf));
    int hdr_len = rt_snprintf(
        g_req_buf, 2048,
        "POST %s HTTP/1.1\r\n"
        "Host: %s\r\n"
        "Authorization: Bearer %s\r\n"
        "Content-Type: application/json\r\n"
        "Accept: text/event-stream\r\n"
        "Accept-Encoding: identity\r\n"
        "Content-Length: %u\r\n"
        "Connection: close\r\n\r\n",
        DS_PATH, DS_HOST, g_api_key, (unsigned)body_len);

    if (nx4_tls_connect(&g_tls, &g_esp, DS_HOST, DS_PORT) != 0) {
        rt_snprintf(err_out, err_sz, "ESP-01 TLS 握手连接 %s:443 失败（请检查 Wi-Fi 状态）", DS_HOST);
        return -1;
    }

    if (nx4_tls_write_all(&g_tls, g_req_buf, (size_t)hdr_len) != 0 ||
        nx4_tls_write_all(&g_tls, body_buf, body_len) != 0) {
        nx4_tls_close(&g_tls);
        rt_snprintf(err_out, err_sz, "ESP-01 HTTPS 请求发送失败");
        return -2;
    }

    http_rd_t hr;
    memset(&hr, 0, sizeof(hr));
    hr.tls = &g_tls;

    /* Read HTTP status line & headers */
    if (hr_raw_readline(&hr, g_line_buf, sizeof(g_line_buf), 60000) < 0) {
        nx4_tls_close(&g_tls);
        rt_snprintf(err_out, err_sz, "DeepSeek API 响应超时（无 HTTP 头）");
        return -3;
    }
    int http_code = 0;
    const char *sp = strchr(g_line_buf, ' ');
    if (sp) http_code = j_parse_int(sp + 1, 0);

    for (;;) {
        int n = hr_raw_readline(&hr, g_line_buf, sizeof(g_line_buf), 15000);
        if (n <= 0) break;
        if (rt_strstr(g_line_buf, "chunked") || rt_strstr(g_line_buf, "Chunked")) {
            hr.chunked = 1;
        }
    }

    if (http_code != 200) {
        char body_snip[256] = "";
        hr_body_readline(&hr, body_snip, sizeof(body_snip), 5000);
        nx4_tls_close(&g_tls);
        rt_snprintf(err_out, err_sz, "DeepSeek HTTP %d: %.160s", http_code, body_snip);
        if (http_code == 400) return -5; /* May be context/history limit: caller auto-evicts oldest turns & retries */
        return -4;
    }

    /* Stream SSE lines */
    static char tmp_str[8192];
    int got_done = 0;
    int got_any_out = 0;
    char finish_reason[32] = "";
    for (;;) {
        int n = hr_body_readline(&hr, g_line_buf, sizeof(g_line_buf), 120000);
        if (n < 0) break;
        if (strncmp(g_line_buf, "data:", 5) != 0) continue;
        const char *body = j_skip_ws(g_line_buf + 5);
        if (strcmp(body, "[DONE]") == 0) { got_done = 1; break; }
        if (*body != '{') continue;

        /* 1. usage */
        const char *usage = j_obj_get(body, "usage");
        if (usage && *usage == '{') {
            const char *pt = j_obj_get(usage, "prompt_tokens");
            const char *ct = j_obj_get(usage, "completion_tokens");
            if (pt) *prompt_tok = j_parse_int(pt, *prompt_tok);
            if (ct) *comp_tok   = j_parse_int(ct, *comp_tok);
        }

        /* 2. choices[0].delta & finish_reason */
        const char *choices = j_obj_get(body, "choices");
        if (!choices) continue;
        const char *c0 = j_arr_get(choices, 0);
        if (!c0) continue;
        const char *fr = j_obj_get(c0, "finish_reason");
        if (fr && *fr == '"') j_parse_str(fr, finish_reason, sizeof(finish_reason));
        const char *delta = j_obj_get(c0, "delta");
        if (!delta || *delta != '{') continue;

        /* 2a. DeepSeek native server_tool_calls (web_search / read_url) */
        const char *stcs = j_obj_get(delta, "server_tool_calls");
        if (stcs && *stcs == '[') {
            for (int si = 0; si < 4; si++) {
                const char *stc = j_arr_get(stcs, si);
                if (!stc) break;
                const char *calls = j_obj_get(stc, "calls");
                if (!calls || *calls != '[') continue;
                for (int ci = 0; ci < 4; ci++) {
                    const char *sc = j_arr_get(calls, ci);
                    if (!sc) break;
                    const char *tp = j_obj_get(sc, "type");
                    char stype[48] = "";
                    if (tp && *tp == '"') j_parse_str(tp, stype, sizeof(stype));
                    const char *act = j_obj_get(sc, "action");
                    if (strcmp(stype, "deepseek_web_search") == 0 && act && *act == '{') {
                        const char *qs = j_obj_get(act, "queries");
                        if (qs && *qs == '[') {
                            char qbuf[384] = "";
                            for (int qi = 0; qi < 3; qi++) {
                                const char *qe = j_arr_get(qs, qi);
                                if (!qe || *qe != '"') break;
                                char qone[120];
                                j_parse_str(qe, qone, sizeof(qone));
                                if (qi > 0) str_append_cap(qbuf, sizeof(qbuf), ", ");
                                str_append_cap(qbuf, sizeof(qbuf), qone);
                            }
                            if (qbuf[0]) {
                                bridge_send_tag("STS", "◆ WiFi:联网中");
                                if (g_thinking) {
                                    char note[448];
                                    rt_snprintf(note, sizeof(note), "\n[DeepSeek 官方搜索] %s\n", qbuf);
                                    bridge_send_tag("RSN", note);
                                }
                            }
                        }
                    } else if (strcmp(stype, "deepseek_read_url") == 0 && act && *act == '{') {
                        const char *u = j_obj_get(act, "url");
                        if (u && *u == '"') {
                            char ubuf[256];
                            j_parse_str(u, ubuf, sizeof(ubuf));
                            if (ubuf[0]) {
                                bridge_send_tag("STS", "◆ WiFi:读网页");
                                if (g_thinking) {
                                    char note[320];
                                    rt_snprintf(note, sizeof(note), "\n[DeepSeek 官方读网页] %s\n", ubuf);
                                    bridge_send_tag("RSN", note);
                                }
                            }
                        }
                    }
                }
            }
        }

        /* 2b. reasoning_content */
        const char *rsn = j_obj_get(delta, "reasoning_content");
        if (rsn && *rsn == '"') {
            j_parse_str(rsn, tmp_str, sizeof(tmp_str));
            if (tmp_str[0]) {
                got_any_out = 1;
                str_append_cap(g_cur_reason, sizeof(g_cur_reason), tmp_str);
                if (g_thinking) bridge_send_tag("RSN", tmp_str);
            }
        }

        /* 2c. content */
        const char *tok = j_obj_get(delta, "content");
        if (tok && *tok == '"') {
            j_parse_str(tok, tmp_str, sizeof(tmp_str));
            if (tmp_str[0]) {
                got_any_out = 1;
                str_append_cap(g_cur_content, sizeof(g_cur_content), tmp_str);
                bridge_send_tag("TOK", tmp_str);
            }
        }

        /* 2d. tool_calls */
        const char *tcs = j_obj_get(delta, "tool_calls");
        if (tcs && *tcs == '[') {
            for (int ti = 0; ti < MAX_TOOL_CALLS; ti++) {
                const char *tc = j_arr_get(tcs, ti);
                if (!tc) break;
                int idx = 0;
                const char *ixp = j_obj_get(tc, "index");
                if (ixp) idx = j_parse_int(ixp, 0);
                if (idx < 0 || idx >= MAX_TOOL_CALLS) continue;
                if (idx + 1 > g_cur_ntcs) g_cur_ntcs = idx + 1;
                tool_call_t *slot = &g_cur_tcs[idx];
                const char *idp = j_obj_get(tc, "id");
                if (idp && *idp == '"') j_parse_str(idp, slot->id, sizeof(slot->id));
                if (!slot->id[0]) rt_snprintf(slot->id, sizeof(slot->id), "call_%d", idx);
                const char *fn = j_obj_get(tc, "function");
                if (fn && *fn == '{') {
                    const char *np = j_obj_get(fn, "name");
                    if (np && *np == '"') {
                        j_parse_str(np, tmp_str, sizeof(tmp_str));
                        str_append_cap(slot->name, sizeof(slot->name), tmp_str);
                    }
                    const char *ap = j_obj_get(fn, "arguments");
                    if (ap && *ap == '"') {
                        j_parse_str(ap, tmp_str, sizeof(tmp_str));
                        str_append_cap(slot->args, sizeof(slot->args), tmp_str);
                    }
                }
            }
        }
    }

    int tls_err = br_ssl_engine_last_error(&g_tls.sc.eng);
    int ovf = g_esp.rx_overruns;
    int closed = g_esp.tcp_closed;
    nx4_tls_close(&g_tls);

    if (!got_done && finish_reason[0] == '\0') {
        if (!got_any_out && g_cur_ntcs == 0) {
            rt_snprintf(err_out, err_sz, "Wi-Fi 流提前断开 (err=%d, ovf=%d, closed=%d)", tls_err, ovf, closed);
            return -6;
        }
        char note[160];
        rt_snprintf(note, sizeof(note), "\n\n> [流式传输提前结束 (err=%d ovf=%d)，已保留当前内容，输入「继续」即可接续]", tls_err, ovf);
        bridge_send_tag("TOK", note);
    } else if (strcmp(finish_reason, "length") == 0) {
        bridge_send_tag("TOK", "\n\n> [本轮已达单次最大输出长度，输入「继续」即可接续]");
    }
    return 0;
}

/* ---- Stdin Line Reader for Bridge Mode ---- */
static char g_in_buf[4096];
static int  g_in_pos = 0, g_in_len = 0;

static int stdin_readline(char *out, size_t sz, int timeout_ms) {
    size_t pos = 0;
    uint32_t t0 = rt_monotonic_ms();
    for (;;) {
        while (g_in_pos < g_in_len) {
            char c = g_in_buf[g_in_pos++];
            if (c == '\r') continue;
            if (c == '\n') { out[pos] = '\0'; return (int)pos; }
            if (pos + 1 < sz) out[pos++] = c;
        }
        if (timeout_ms > 0) {
            int rem = timeout_ms - (int)(rt_monotonic_ms() - t0);
            if (rem <= 0) return -2;
            if (!rt_fd_readable(0, rem > 500 ? 500 : rem)) continue;
        }
        long n = rt_read(0, g_in_buf, sizeof(g_in_buf));
        if (n <= 0) return -1;
        g_in_pos = 0;
        g_in_len = (int)n;
    }
}

/* ---- Handle One USER Turn (16-Step ReAct Loop) ---- */
static void handle_user_turn(const char *user_text) {
    if (!g_api_key[0] && !load_api_key()) {
        bridge_send_tag("ERR", "未配置 DeepSeek API Key，请在终端执行：wifi key sk-你的密钥");
        return;
    }

    uint32_t t0 = rt_monotonic_ms();
    hist_drop_old_reasoning();
    int turn_base = g_nmsgs;
    /* Proactively trim oldest complete turns before adding new user prompt (smooth sliding window) */
    hist_trim_to_budget(&turn_base, 24576u, 22);
    turn_base = g_nmsgs;
    msg_t *um = hist_push(ROLE_USER, &turn_base);
    rt_snprintf(um->content, sizeof(um->content), "%s", user_text);

    int total_in = 0, total_out = 0;
    int wire_seq = 0;

    for (int step = 0; step < 16; step++) {
        hist_trim_to_budget(&turn_base, 28672u, 24);
        if (esp_acquire_lock_ex(&g_esp, 15000, 0) != 0) {
            g_nmsgs = turn_base;
            bridge_send_tag("ERR", "ESP-01 正忙，请稍后重试");
            return;
        }
        int ptok = 0, ctok = 0;
        char err_msg[256] = "";
        int rc = -1;
        for (int attempt = 0; attempt < 3; attempt++) {
            rc = call_deepseek_stream(&ptok, &ctok, err_msg, sizeof(err_msg));
            if (rc == 0) break;
            if (rc == -5) {
                /* HTTP 400 (e.g. context/token limit or history mismatch): auto-evict oldest turn & retry! */
                if (hist_evict_oldest_turn(&turn_base) > 0) {
                    rt_usleep(300000);
                    continue;
                }
                break;
            }
            if (rc == -4) break; /* HTTP 401/403/429/5xx: don't blindly spam */
            if (rc == -2 && hist_evict_oldest_turn(&turn_base) > 0) {
                /* Large request TX failed on ESP-01: evict older context to shrink payload & retry */
                rt_usleep(400000);
                continue;
            }
            rt_usleep(500000);
        }
        esp_release_lock(&g_esp); /* Yield UART1 during tool execution so ping/curl/ifconfig work in Bash! */
        if (rc != 0) {
            g_nmsgs = turn_base; /* rollback failed turn */
            bridge_send_tag("ERR", err_msg[0] ? err_msg : "ESP-01 DeepSeek 请求失败");
            return;
        }
        total_in  += ptok;
        total_out += ctok;

        msg_t *am = hist_push(ROLE_ASSISTANT, &turn_base);
        rt_snprintf(am->content, sizeof(am->content), "%s", g_cur_content);
        rt_snprintf(am->reasoning, sizeof(am->reasoning), "%s", g_cur_reason);
        am->num_tcs = g_cur_ntcs;
        for (int t = 0; t < g_cur_ntcs; t++) am->tcs[t] = g_cur_tcs[t];

        if (g_cur_ntcs == 0) {
            uint32_t ms = rt_monotonic_ms() - t0;
            if (ms < 1u) ms = 1u;
            char done[96];
            rt_snprintf(done, sizeof(done), "DONE %d %d %u", total_in, total_out, ms);
            bridge_send_line(done);
            return;
        }

        /* Execute each local hardware/Linux tool via nx4-agent CALL -> TRES handshake */
        for (int t = 0; t < am->num_tcs; t++) {
            char wcid[32];
            wire_seq++;
            rt_snprintf(wcid, sizeof(wcid), "c%d", wire_seq);
            static char kv_args[4608];
            static char esc_args[9216];
            args_json_to_kv(am->tcs[t].args, kv_args, sizeof(kv_args));
            proto_escape(kv_args, esc_args, sizeof(esc_args));

            static char call_line[10240];
            rt_snprintf(call_line, sizeof(call_line), "CALL %s\t%s\t%s", wcid, am->tcs[t].name, esc_args);
            bridge_send_line(call_line);

            /* Wait for matching TRES <wcid>\t<name>\t<out> */
            static char tres_line[8192];
            char tres_out[4096] = "工具执行超时";
            for (;;) {
                int r = stdin_readline(tres_line, sizeof(tres_line), 95000);
                if (r < 0) {
                    g_nmsgs = turn_base;
                    bridge_send_tag("ERR", "等待工具回传超时");
                    return;
                }
                if (strcmp(tres_line, "ABORT") == 0) {
                    g_nmsgs = turn_base;
                    return;
                }
                if (strncmp(tres_line, "ACK ", 4) == 0 || strcmp(tres_line, "ACKD") == 0) continue;
                if (strncmp(tres_line, "TRES ", 5) == 0) {
                    const char *p = tres_line + 5;
                    const char *t1 = strchr(p, '\t');
                    if (!t1) continue;
                    size_t idl = (size_t)(t1 - p);
                    if (idl != strlen(wcid) || strncmp(p, wcid, idl) != 0) continue;
                    const char *t2 = strchr(t1 + 1, '\t');
                    if (t2) proto_unescape(t2 + 1, tres_out, sizeof(tres_out));
                    break;
                }
            }

            msg_t *tm = hist_push(ROLE_TOOL, &turn_base);
            rt_snprintf(tm->tool_call_id, sizeof(tm->tool_call_id), "%s", am->tcs[t].id);
            rt_snprintf(tm->content, sizeof(tm->content), "%s", tres_out);
        }
    }

    bridge_send_tag("ERR", "工具调用轮次超过 16 步上限");
}

/* ---- Bridge Server Loop (stdin/stdout pipe <-> nx4-agent) ---- */
static int cmd_bridge(void) {
    if (esp_open(&g_esp) != 0 || esp_ensure_ready(&g_esp) != 0) {
        bridge_send_tag("ERR", "ESP-01 (UART1 @ 0x10006000) 初始化失败");
        return 1;
    }
    char last_ssid[48] = "";
    int  last_ok = esp_is_wifi_connected(&g_esp, last_ssid, sizeof(last_ssid));
    esp_release_lock(&g_esp); /* Yield UART1 while idle so CLI wifi commands can run safely */
    load_api_key();

    static char line[8192];
    static char unesc[8192];
    for (;;) {
        int r = stdin_readline(line, sizeof(line), 0);
        if (r < 0) break;
        if (line[0] == '\0') continue;

        if (strcmp(line, "PING") == 0) {
            if (esp_acquire_lock_ex(&g_esp, 0, 1) == 0) {
                last_ok = esp_is_wifi_connected(&g_esp, last_ssid, sizeof(last_ssid));
                esp_release_lock(&g_esp);
            }
            char pong[160];
            if (last_ok) {
                rt_snprintf(pong, sizeof(pong), "PONG model=%s thinking=%d mode=wifi ssid=%s",
                            g_model, g_thinking, last_ssid);
            } else {
                rt_snprintf(pong, sizeof(pong), "PONG model=%s thinking=%d mode=wifi_offline",
                            g_model, g_thinking);
            }
            bridge_send_line(pong);
        } else if (strcmp(line, "CLEAR") == 0) {
            hist_clear();
        } else if (strcmp(line, "ACKD") == 0 || strncmp(line, "ACK ", 4) == 0 || strcmp(line, "ABORT") == 0) {
            continue;
        } else if (strncmp(line, "CONFIG ", 7) == 0) {
            const char *p = line + 7;
            const char *th = rt_strstr(p, "thinking=");
            if (th) g_thinking = (th[9] != '0') ? 1 : 0;
            const char *mo = rt_strstr(p, "model=");
            if (mo) {
                mo += 6;
                size_t i = 0;
                while (*mo && *mo != ' ' && i + 1 < sizeof(g_model)) g_model[i++] = *mo++;
                g_model[i] = '\0';
            }
        } else if (strncmp(line, "USER ", 5) == 0) {
            proto_unescape(line + 5, unesc, sizeof(unesc));
            handle_user_turn(unesc);
            esp_release_lock(&g_esp);
        }
    }
    esp_close(&g_esp);
    return 0;
}

/* ---- CLI Commands ---- */
static int cmd_status(void) {
    int rc = esp_open(&g_esp);
    if (rc != 0) {
        out_printf("ERR: UART1 (0x10006000) 不可用 (rc=%d, 请确认已加载含 UART1 的比特流)\n", rc);
        return 1;
    }
    uint32_t aux = g_esp.u1[U1_AUX];
    out_printf("=== Nexys 4 DDR ESP-01 Wi-Fi 状态 ===\n");
    out_printf("UART1_CAP : 0x%08X (%uB RX FIFO)\n", g_esp.cap, g_esp.cap & 0xFFFFu);
    out_printf("Pmod JD   : RXD=%u JD10=%u JD8=%u JD7=%u JD4=%u\n",
               (aux >> 4) & 1u, (aux >> 3) & 1u, (aux >> 2) & 1u, (aux >> 1) & 1u, aux & 1u);
    if (esp_ensure_ready(&g_esp) != 0) {
        out_printf("ESP-01    : 未响应 AT\n");
        esp_close(&g_esp);
        return 1;
    }
    char resp[512];
    if (esp_at_cmd(&g_esp, "AT+GMR", resp, sizeof(resp), 1000) == 0) {
        out_printf("Firmware  :\n%s\n", resp);
    }
    if (esp_at_cmd(&g_esp, "AT+CWJAP?", resp, sizeof(resp), 1500) == 0) {
        out_printf("Wi-Fi AP  : %s\n", resp);
    }
    if (esp_at_cmd(&g_esp, "AT+CIFSR", resp, sizeof(resp), 1500) == 0) {
        out_printf("IP / MAC  :\n%s\n", resp);
    }
    int has_k = load_api_key();
    out_printf("API Key   : %s (len=%u)\n", has_k ? "已配置" : "未设置", has_k ? (unsigned)strlen(g_api_key) : 0u);
    esp_close(&g_esp);
    return 0;
}

static int cmd_scan(void) {
    if (esp_open(&g_esp) != 0 || esp_ensure_ready(&g_esp) != 0) {
        out_printf("ERR: ESP-01 未就绪\n");
        return 1;
    }
    out_printf("正在扫描 2.4 GHz Wi-Fi 热点（约 3~5 秒）...\n");
    static char resp[4096];
    if (esp_at_cmd(&g_esp, "AT+CWLAP", resp, sizeof(resp), 8000) == 0) {
        out_printf("%s\n", resp);
    } else {
        out_printf("扫描超时或失败：%s\n", resp);
    }
    esp_close(&g_esp);
    return 0;
}

static int cmd_join(const char *ssid, const char *pass) {
    if (esp_open(&g_esp) != 0 || esp_ensure_ready(&g_esp) != 0) {
        out_printf("ERR: ESP-01 未就绪\n");
        return 1;
    }
    char resp[512];
    char cmd[256];
    esp_at_cmd(&g_esp, "AT+CWMODE=1", resp, sizeof(resp), 1000);
    esp_at_cmd(&g_esp, "AT+CWAUTOCONN=1", resp, sizeof(resp), 1000);
    out_printf("正在连接 Wi-Fi \"%s\"（成功后将自动保存到 ESP-01 Flash，下次断电自连）...\n", ssid);
    rt_snprintf(cmd, sizeof(cmd), "AT+CWJAP=\"%s\",\"%s\"", ssid, pass);
    int rc = esp_at_cmd(&g_esp, cmd, resp, sizeof(resp), 22000);
    if (rc == 0) {
        out_printf("Wi-Fi 连接成功！\n");
        if (esp_at_cmd(&g_esp, "AT+CIFSR", resp, sizeof(resp), 1500) == 0) {
            out_printf("%s\n", resp);
        }
        esp_close(&g_esp);
        return 0;
    }
    out_printf("Wi-Fi 连接失败：%s\n", resp);
    esp_close(&g_esp);
    return 1;
}

static int cmd_key(const char *key) {
    int fd = rt_open("/tmp/nx4_deepseek.key", O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) {
        out_printf("ERR: 无法写入 /tmp/nx4_deepseek.key\n");
        return 1;
    }
    rt_write_all(fd, key, strlen(key));
    rt_write_all(fd, "\n", 1);
    rt_close(fd);
    out_printf("API Key 已保存到 /tmp/nx4_deepseek.key (长度 %u 字节)\n", (unsigned)strlen(key));
    return 0;
}

static int cmd_check(void) {
    if (esp_open(&g_esp) != 0 || esp_ensure_ready(&g_esp) != 0) return 1;
    char ssid[48];
    int ok = esp_is_wifi_connected(&g_esp, ssid, sizeof(ssid));
    esp_close(&g_esp);
    return ok ? 0 : 1;
}

static int cmd_https_test(const char *host) {
    if (esp_open(&g_esp) != 0 || esp_ensure_ready(&g_esp) != 0) {
        out_printf("ERR: ESP-01 未就绪\n");
        return 1;
    }
    out_printf("=== BearSSL TLS 1.2 实测连接 https://%s:443 (RX FIFO=%uB) ===\n",
               host, g_esp.cap & 0xFFFFu);
    uint32_t t0 = rt_monotonic_ms();
    int rc = nx4_tls_connect(&g_tls, &g_esp, host, 443);
    uint32_t dt = rt_monotonic_ms() - t0;
    if (rc != 0) {
        out_printf("FAIL: TLS 1.2 握手失败 (rc=%d, err=%d, %u ms, tx=%uB, rx=%uB, ovf=%d, closed=%d)\n",
                   rc, br_ssl_engine_last_error(&g_tls.sc.eng), dt, g_esp.tcp_tx_total, g_esp.tcp_rx_total,
                   g_esp.rx_overruns, g_esp.tcp_closed);
        esp_close(&g_esp);
        return 1;
    }
    out_printf("PASS: TLS 1.2 握手成功！耗时 %u ms (suite=0x%04X, tx=%uB, rx=%uB, ovf=%d)\n",
               dt, (unsigned)g_tls.sc.eng.session.cipher_suite,
               g_esp.tcp_tx_total, g_esp.tcp_rx_total, g_esp.rx_overruns);

    char req[256];
    int n = rt_snprintf(req, sizeof(req),
                        "GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", host);
    if (nx4_tls_write_all(&g_tls, req, (size_t)n) == 0) {
        char buf[512];
        int r = nx4_tls_read(&g_tls, buf, sizeof(buf) - 1, 10000);
        if (r > 0) {
            buf[r] = '\0';
            /* Print first response line */
            char *nl = strchr(buf, '\n');
            if (nl) *nl = '\0';
            out_printf("HTTP 响应首行: %s\n", buf);
        }
    }
    nx4_tls_close(&g_tls);
    esp_close(&g_esp);
    return 0;
}

/* ---- Standard Linux-Compatible Wi-Fi Utilities (ping / ifconfig / curl / wget) ---- */
static const char *ci_strstr(const char *hay, const char *needle) {
    size_t nlen = strlen(needle);
    if (nlen == 0u) return hay;
    for (; *hay; hay++) {
        size_t i = 0;
        while (i < nlen) {
            char a = hay[i], b = needle[i];
            if (a >= 'A' && a <= 'Z') a = (char)(a - 'A' + 'a');
            if (b >= 'A' && b <= 'Z') b = (char)(b - 'A' + 'a');
            if (a != b) break;
            i++;
        }
        if (i == nlen) return hay;
    }
    return NULL;
}

static int parse_uint_str(const char *s, int def_val) {
    if (!s || *s < '0' || *s > '9') return def_val;
    int v = 0;
    while (*s >= '0' && *s <= '9') { v = v * 10 + (*s - '0'); s++; }
    return v;
}

static int cmd_ping(int argc, char **argv) {
    int count = 4;
    const char *host = NULL;
    for (int i = 0; i < argc; i++) {
        if ((strcmp(argv[i], "-c") == 0 || strcmp(argv[i], "-n") == 0) && i + 1 < argc) {
            count = parse_uint_str(argv[++i], 4);
            if (count < 1) count = 1;
            if (count > 20) count = 20;
        } else if (argv[i][0] == '-' && (argv[i][1] == 'c' || argv[i][1] == 'n') && argv[i][2]) {
            count = parse_uint_str(argv[i] + 2, 4);
            if (count < 1) count = 1;
            if (count > 20) count = 20;
        } else if (argv[i][0] == '-') {
            /* Ignore optional flags like -W <sec>, -4, -q */
            if ((strcmp(argv[i], "-W") == 0 || strcmp(argv[i], "-w") == 0 ||
                 strcmp(argv[i], "-i") == 0 || strcmp(argv[i], "-s") == 0) && i + 1 < argc) {
                i++;
            }
        } else {
            host = argv[i];
        }
    }
    if (!host || !host[0]) {
        out_printf("用法: ping [-c 次数] <主机名或IP>  (经 ESP-01 Wi-Fi 发送 ICMP)\n");
        return 1;
    }
    if (esp_open(&g_esp) != 0 || esp_ensure_ready(&g_esp) != 0) {
        out_printf("ping: ESP-01 (UART1) 未就绪\n");
        return 1;
    }
    char ssid[48];
    if (!esp_is_wifi_connected(&g_esp, ssid, sizeof(ssid))) {
        out_printf("ping: Wi-Fi 未连接（请先执行 wifi join <SSID> <密码>）\n");
        esp_close(&g_esp);
        return 1;
    }

    out_printf("PING %s via ESP-01 Wi-Fi (SSID: %s): %d probes\n", host, ssid, count);
    int rx_ok = 0;
    uint32_t min_ms = 0xFFFFFFFFu, max_ms = 0u, sum_ms = 0u;
    for (int seq = 1; seq <= count; seq++) {
        char cmd[192], resp[256];
        rt_snprintf(cmd, sizeof(cmd), "AT+PING=\"%s\"", host);
        int rc = esp_at_cmd(&g_esp, cmd, resp, sizeof(resp), 5000);
        int rtt = -1;
        if (rc == 0) {
            const char *p = strchr(resp, '+');
            while (p) {
                if (p[1] >= '0' && p[1] <= '9') {
                    rtt = parse_uint_str(p + 1, -1);
                    break;
                }
                p = strchr(p + 1, '+');
            }
        }
        if (rtt >= 0) {
            rx_ok++;
            if ((uint32_t)rtt < min_ms) min_ms = (uint32_t)rtt;
            if ((uint32_t)rtt > max_ms) max_ms = (uint32_t)rtt;
            sum_ms += (uint32_t)rtt;
            out_printf("reply from %s: icmp_seq=%d time=%d ms\n", host, seq, rtt);
        } else {
            out_printf("Request timeout for icmp_seq %d\n", seq);
        }
        if (seq < count) rt_usleep(350000);
    }
    int loss = ((count - rx_ok) * 100) / count;
    out_printf("\n--- %s ping statistics ---\n", host);
    out_printf("%d packets transmitted, %d received, %d%% packet loss\n", count, rx_ok, loss);
    if (rx_ok > 0) {
        out_printf("rtt min/avg/max = %u/%u/%u ms\n", min_ms, sum_ms / (uint32_t)rx_ok, max_ms);
    }
    esp_close(&g_esp);
    return (rx_ok > 0) ? 0 : 1;
}

static void extract_quoted_after(const char *src, const char *key, char *dst, size_t dst_sz) {
    dst[0] = '\0';
    const char *p = rt_strstr(src, key);
    if (!p) return;
    p += strlen(key);
    size_t i = 0;
    while (*p && *p != '"' && i + 1 < dst_sz) dst[i++] = *p++;
    dst[i] = '\0';
}

static int cmd_ifconfig(void) {
    if (esp_open(&g_esp) != 0 || esp_ensure_ready(&g_esp) != 0) {
        out_printf("ifconfig: ESP-01 (UART1 @ 0x10006000) 未就绪\n");
        return 1;
    }
    char jresp[512] = "", iresp[512] = "";
    char ssid[64] = "", ip[32] = "0.0.0.0", mac[32] = "00:00:00:00:00:00";
    int ch = 0, rssi = 0;

    if (esp_at_cmd(&g_esp, "AT+CWJAP?", jresp, sizeof(jresp), 1500) == 0) {
        extract_quoted_after(jresp, "+CWJAP:\"", ssid, sizeof(ssid));
        /* Format: +CWJAP:"SSID","BSSID",channel,rssi */
        const char *p = rt_strstr(jresp, "+CWJAP:\"");
        if (p) {
            int commas = 0;
            for (; *p && *p != '\r' && *p != '\n'; p++) {
                if (*p == ',') {
                    commas++;
                    if (commas == 2) ch = parse_uint_str(p + 1, 0);
                    else if (commas == 3) {
                        int neg = (p[1] == '-') ? 1 : 0;
                        int val = parse_uint_str(p + 1 + neg, 0);
                        rssi = neg ? -val : val;
                    }
                }
            }
        }
    }
    if (esp_at_cmd(&g_esp, "AT+CIFSR", iresp, sizeof(iresp), 1500) == 0) {
        extract_quoted_after(iresp, "STAIP,\"", ip, sizeof(ip));
        extract_quoted_after(iresp, "STAMAC,\"", mac, sizeof(mac));
    }
    int up = (ssid[0] != '\0' && ip[0] != '\0' && strcmp(ip, "0.0.0.0") != 0);
    uint32_t fifo_sz = g_esp.cap & 0xFFFFu;
    esp_close(&g_esp);

    out_printf("wlan0: flags=%s  mtu 1460  (ESP-01 UART1 @ 0x10006000, RX FIFO %uB)\n",
               up ? "4163<UP,BROADCAST,RUNNING,MULTICAST>" : "4099<UP,BROADCAST,NO-CARRIER>",
               fifo_sz);
    if (up) {
        out_printf("        inet %s  netmask 255.255.255.0\n", ip);
    } else {
        out_printf("        inet (未连接热点 — 使用 wifi scan / wifi join <SSID> <密码> 连接)\n");
    }
    out_printf("        ether %s  (ESP8266EX AT 1.2.0.0 + BearSSL TLS 1.2)\n", mac);
    if (up) {
        out_printf("        wifi essid:\"%s\"  channel:%d  rssi:%d dBm\n\n", ssid, ch, rssi);
    } else {
        out_printf("\n");
    }
    out_printf("lo: flags=73<UP,LOOPBACK,RUNNING>  mtu 65536\n"
               "        inet 127.0.0.1  netmask 255.0.0.0\n");
    return 0;
}

static int parse_url(const char *url, int *is_https, char *host, size_t host_sz,
                     int *port, char *path, size_t path_sz) {
    const char *p = url;
    if (strncmp(p, "https://", 8) == 0) {
        *is_https = 1;
        *port = 443;
        p += 8;
    } else if (strncmp(p, "http://", 7) == 0) {
        *is_https = 0;
        *port = 80;
        p += 7;
    } else {
        *is_https = 0;
        *port = 80;
    }
    size_t hi = 0;
    while (*p && *p != '/' && *p != ':' && *p != '?' && hi + 1 < host_sz) {
        host[hi++] = *p++;
    }
    host[hi] = '\0';
    if (hi == 0u) return -1;
    if (*p == ':') {
        p++;
        int prt = parse_uint_str(p, *port);
        if (prt > 0 && prt <= 65535) *port = prt;
        while (*p >= '0' && *p <= '9') p++;
    }
    if (*p == '/') {
        rt_snprintf(path, path_sz, "%s", p);
    } else if (*p == '?') {
        rt_snprintf(path, path_sz, "/%s", p);
    } else {
        rt_snprintf(path, path_sz, "/");
    }
    return 0;
}

static int http_conn_read(int is_https, void *buf, size_t len, int timeout_ms) {
    if (is_https) return nx4_tls_read(&g_tls, buf, len, timeout_ms);
    return esp_tcp_read(&g_esp, buf, len, timeout_ms);
}

static int http_conn_write(int is_https, const void *buf, size_t len) {
    if (is_https) return nx4_tls_write_all(&g_tls, buf, len);
    return (esp_tcp_write(&g_esp, buf, len) == (int)len) ? 0 : -1;
}

static int cmd_http_get(int argc, char **argv, int is_wget) {
    const char *url = NULL;
    const char *out_path = NULL;
    int head_only = 0;
    int quiet = 0;
    int show_hdrs = 0;

    for (int i = 0; i < argc; i++) {
        if ((strcmp(argv[i], "-o") == 0 || strcmp(argv[i], "-O") == 0) && i + 1 < argc) {
            out_path = argv[++i];
        } else if (strcmp(argv[i], "-I") == 0 || strcmp(argv[i], "--head") == 0 ||
                   strcmp(argv[i], "--spider") == 0) {
            head_only = 1;
        } else if (strcmp(argv[i], "-i") == 0) {
            show_hdrs = 1;
        } else if (strcmp(argv[i], "-s") == 0 || strcmp(argv[i], "-q") == 0 ||
                   strcmp(argv[i], "--quiet") == 0) {
            quiet = 1;
        } else if (strcmp(argv[i], "-L") == 0 || strcmp(argv[i], "-k") == 0 ||
                   strcmp(argv[i], "-f") == 0 || strcmp(argv[i], "-sS") == 0 ||
                   strcmp(argv[i], "-sL") == 0 || strcmp(argv[i], "-fsSL") == 0) {
            if (strchr(argv[i], 's')) quiet = 1;
        } else if ((strcmp(argv[i], "-m") == 0 || strcmp(argv[i], "-T") == 0 ||
                    strcmp(argv[i], "-H") == 0 || strcmp(argv[i], "-A") == 0) && i + 1 < argc) {
            i++;
        } else if (argv[i][0] != '-') {
            url = argv[i];
        }
    }

    if (!url || !url[0]) {
        if (is_wget) {
            out_printf("用法: wget [-q] [-O 文件|-] <http(s)://URL>  (经 ESP-01 Wi-Fi + BearSSL)\n");
        } else {
            out_printf("用法: curl [-s] [-i|-I] [-o 文件] <http(s)://URL>  (经 ESP-01 Wi-Fi + BearSSL)\n");
        }
        return 1;
    }

    /* wget defaults to saving file from URL basename unless -O - is passed */
    char auto_out[128] = "";
    if (is_wget && !out_path && !head_only) {
        const char *slash = url;
        const char *p = url;
        while (*p && *p != '?') { if (*p == '/') slash = p; p++; }
        if (slash > url + 8 && slash[1] && slash[1] != '?') {
            size_t j = 0;
            for (const char *q = slash + 1; *q && *q != '?' && j + 1 < sizeof(auto_out); q++) {
                auto_out[j++] = *q;
            }
            auto_out[j] = '\0';
        }
        if (!auto_out[0]) rt_snprintf(auto_out, sizeof(auto_out), "index.html");
        out_path = auto_out;
    }
    if (out_path && strcmp(out_path, "-") == 0) out_path = NULL;

    if (esp_open(&g_esp) != 0 || esp_ensure_ready(&g_esp) != 0) {
        err_printf("%s: ESP-01 (UART1) 未就绪\n", is_wget ? "wget" : "curl");
        return 1;
    }

    char cur_url[512];
    rt_snprintf(cur_url, sizeof(cur_url), "%s", url);
    int out_fd = 1;
    if (out_path) {
        out_fd = rt_open(out_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (out_fd < 0) {
            err_printf("%s: 无法创建文件 %s\n", is_wget ? "wget" : "curl", out_path);
            esp_close(&g_esp);
            return 1;
        }
    }

    int final_rc = 1;
    for (int hop = 0; hop < 4; hop++) {
        int is_https = 0, port = 80;
        char host[160], path[320];
        if (parse_url(cur_url, &is_https, host, sizeof(host), &port, path, sizeof(path)) != 0) {
            err_printf("%s: 无效 URL: %s\n", is_wget ? "wget" : "curl", cur_url);
            break;
        }
        if (!quiet && (is_wget || out_path)) {
            err_printf("Connecting to %s:%d (%s)...\n", host, port, is_https ? "TLS 1.2" : "TCP");
        }

        int conn_rc = is_https ? nx4_tls_connect(&g_tls, &g_esp, host, port)
                               : esp_tcp_connect(&g_esp, host, port, 12000);
        if (conn_rc != 0) {
            err_printf("%s: 连接 %s:%d 失败 (rc=%d)\n", is_wget ? "wget" : "curl", host, port, conn_rc);
            break;
        }

        char req[768];
        int req_len = rt_snprintf(req, sizeof(req),
            "%s %s HTTP/1.1\r\n"
            "Host: %s\r\n"
            "User-Agent: nx4-wifi/1.0 (Nexys4-RV32IMA)\r\n"
            "Accept: */*\r\n"
            "Connection: close\r\n\r\n",
            head_only ? "HEAD" : "GET", path, host);
        if (http_conn_write(is_https, req, (size_t)req_len) != 0) {
            err_printf("%s: 发送 HTTP 请求失败\n", is_wget ? "wget" : "curl");
            if (is_https) nx4_tls_close(&g_tls); else esp_tcp_close(&g_esp);
            break;
        }

        /* Read HTTP response headers */
        static char hdr[4096];
        size_t hlen = 0;
        int hdr_done = 0;
        size_t body_off = 0;
        while (!hdr_done && hlen + 1 < sizeof(hdr)) {
            int r = http_conn_read(is_https, hdr + hlen, sizeof(hdr) - 1 - hlen, 15000);
            if (r <= 0) break;
            hlen += (size_t)r;
            hdr[hlen] = '\0';
            const char *sep = rt_strstr(hdr, "\r\n\r\n");
            if (sep) {
                hdr_done = 1;
                body_off = (size_t)((sep + 4) - hdr);
            }
        }
        if (!hdr_done) {
            err_printf("%s: 读取 HTTP 响应头超时或断开\n", is_wget ? "wget" : "curl");
            if (is_https) nx4_tls_close(&g_tls); else esp_tcp_close(&g_esp);
            break;
        }

        /* Parse status code */
        int status = 0;
        const char *sp = strchr(hdr, ' ');
        if (sp) status = parse_uint_str(sp + 1, 0);

        /* Follow 301/302/303/307/308 redirects */
        if ((status == 301 || status == 302 || status == 303 || status == 307 || status == 308) && hop < 3) {
            const char *loc = ci_strstr(hdr, "\r\nlocation:");
            if (loc) {
                loc += 11;
                while (*loc == ' ' || *loc == '\t') loc++;
                char next_url[512];
                size_t ni = 0;
                while (*loc && *loc != '\r' && *loc != '\n' && ni + 1 < sizeof(next_url)) {
                    next_url[ni++] = *loc++;
                }
                next_url[ni] = '\0';
                if (is_https) nx4_tls_close(&g_tls); else esp_tcp_close(&g_esp);
                if (next_url[0] == '/') {
                    rt_snprintf(cur_url, sizeof(cur_url), "%s://%s%s",
                                is_https ? "https" : "http", host, next_url);
                } else {
                    rt_snprintf(cur_url, sizeof(cur_url), "%s", next_url);
                }
                if (!quiet && (is_wget || out_path)) err_printf("Redirect %d -> %s\n", status, cur_url);
                continue;
            }
        }

        if (head_only || show_hdrs) {
            rt_write_all(out_fd, hdr, body_off);
            if (head_only) {
                if (is_https) nx4_tls_close(&g_tls); else esp_tcp_close(&g_esp);
                final_rc = (status >= 200 && status < 400) ? 0 : 1;
                break;
            }
        }

        /* Stream body (with optional chunked transfer decoding or Content-Length stop) */
        int is_chunked = (ci_strstr(hdr, "transfer-encoding:") != NULL &&
                          ci_strstr(hdr, "chunked") != NULL);
        int has_clen = 0;
        uint32_t clen = 0u;
        const char *cl_p = ci_strstr(hdr, "\r\ncontent-length:");
        if (cl_p && !is_chunked) {
            cl_p += 17;
            while (*cl_p == ' ' || *cl_p == '\t') cl_p++;
            if (*cl_p >= '0' && *cl_p <= '9') {
                has_clen = 1;
                clen = (uint32_t)parse_uint_str(cl_p, 0);
            }
        }
        uint32_t total_bytes = 0u;
        int chk_state = 0; /* 0=hex size, 1=data, 2=trailing CRLF, 3=done */
        uint32_t chk_rem = 0u;

        /* Process initial body bytes already in hdr[body_off..hlen) + subsequent reads */
        static uint8_t io_buf[2048];
        size_t init_n = hlen - body_off;
        for (int first = 1; ; first = 0) {
            const uint8_t *src = NULL;
            size_t n = 0;
            if (first) {
                if (init_n == 0u) continue;
                src = (const uint8_t *)(hdr + body_off);
                n = init_n;
            } else {
                if (is_chunked && chk_state == 3) break;
                if (has_clen && total_bytes >= clen) break;
                int r = http_conn_read(is_https, io_buf, sizeof(io_buf), 15000);
                if (r <= 0) break;
                src = io_buf;
                n = (size_t)r;
            }
            if (!is_chunked) {
                rt_write_all(out_fd, src, n);
                total_bytes += (uint32_t)n;
            } else {
                size_t i = 0;
                while (i < n && chk_state != 3) {
                    if (chk_state == 0) {
                        uint8_t c = src[i++];
                        if (c >= '0' && c <= '9') chk_rem = (chk_rem << 4) | (uint32_t)(c - '0');
                        else if (c >= 'a' && c <= 'f') chk_rem = (chk_rem << 4) | (uint32_t)(c - 'a' + 10);
                        else if (c >= 'A' && c <= 'F') chk_rem = (chk_rem << 4) | (uint32_t)(c - 'A' + 10);
                        else if (c == '\n') chk_state = (chk_rem == 0u) ? 3 : 1;
                    } else if (chk_state == 1) {
                        size_t avail = n - i;
                        size_t take = (avail < chk_rem) ? avail : (size_t)chk_rem;
                        rt_write_all(out_fd, src + i, take);
                        total_bytes += (uint32_t)take;
                        i += take;
                        chk_rem -= (uint32_t)take;
                        if (chk_rem == 0u) chk_state = 2;
                    } else { /* chk_state == 2: wait for '\n' after chunk data */
                        if (src[i++] == '\n') { chk_rem = 0u; chk_state = 0; }
                    }
                }
            }
        }

        if (is_https) nx4_tls_close(&g_tls); else esp_tcp_close(&g_esp);
        if (!quiet && out_path) {
            err_printf("Saved '%s' (%u bytes, HTTP %d)\n", out_path, total_bytes, status);
        }
        final_rc = (status >= 200 && status < 400) ? 0 : 1;
        break;
    }

    if (out_path && out_fd > 2) rt_close(out_fd);
    esp_close(&g_esp);
    return final_rc;
}

static const char *path_basename(const char *s) {
    const char *b = s;
    for (; s && *s; s++) {
        if (*s == '/') b = s + 1;
    }
    return b ? b : "";
}

int main(int argc, char **argv) {
    /* BusyBox-style multi-call dispatch so ping/ifconfig/curl/wget symlinks work natively */
    if (argc >= 1 && argv[0]) {
        const char *prog = path_basename(argv[0]);
        if (strcmp(prog, "ping") == 0)     return cmd_ping(argc - 1, argv + 1);
        if (strcmp(prog, "ifconfig") == 0) return cmd_ifconfig();
        if (strcmp(prog, "curl") == 0)     return cmd_http_get(argc - 1, argv + 1, 0);
        if (strcmp(prog, "wget") == 0)     return cmd_http_get(argc - 1, argv + 1, 1);
    }

    if (argc < 2) {
        out_printf("用法:\n"
                   "  wifi status                查看 ESP-01 / Wi-Fi IP / API Key 状态\n"
                   "  wifi scan                  扫描周围 2.4GHz Wi-Fi\n"
                   "  wifi join <SSID> <密码>    连接并自动保存 Wi-Fi\n"
                   "  wifi key <DEEPSEEK_KEY>    保存 DeepSeek API Key\n"
                   "  wifi https-test [host]     测试板载 BearSSL TLS 1.2 联网\n"
                   "  ping [-c N] <host>         经 ESP-01 发送 ICMP Ping\n"
                   "  ifconfig                   查看 wlan0 (ESP-01) IP/MAC/信号强度\n"
                   "  curl / wget <URL>          经 ESP-01 + BearSSL 发起 HTTP/HTTPS 请求\n"
                   "  nx4-wifi bridge            启动独立 Wi-Fi DeepSeek 桥接服务\n");
        return 0;
    }
    if (strcmp(argv[1], "status") == 0)     return cmd_status();
    if (strcmp(argv[1], "scan") == 0)       return cmd_scan();
    if (strcmp(argv[1], "check") == 0)      return cmd_check();
    if (strcmp(argv[1], "bridge") == 0)     return cmd_bridge();
    if (strcmp(argv[1], "https-test") == 0) return cmd_https_test((argc >= 3) ? argv[2] : DS_HOST);
    if (strcmp(argv[1], "ping") == 0)       return cmd_ping(argc - 2, argv + 2);
    if (strcmp(argv[1], "ifconfig") == 0)   return cmd_ifconfig();
    if (strcmp(argv[1], "curl") == 0)       return cmd_http_get(argc - 2, argv + 2, 0);
    if (strcmp(argv[1], "wget") == 0)       return cmd_http_get(argc - 2, argv + 2, 1);
    if (strcmp(argv[1], "join") == 0) {
        if (argc < 4) { out_printf("用法: wifi join <SSID> <密码>\n"); return 1; }
        return cmd_join(argv[2], argv[3]);
    }
    if (strcmp(argv[1], "key") == 0) {
        if (argc < 3) { out_printf("用法: wifi key <sk-...>\n"); return 1; }
        return cmd_key(argv[2]);
    }
    out_printf("未知子命令: %s\n", argv[1]);
    return 1;
}
