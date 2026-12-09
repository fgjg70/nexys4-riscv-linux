/* ============================================================================
 * sw/linux/nx4_agent/nx4_agent.c — Claude Code-Style Pure C AI Agent CLI
 *                                  for Nexys 4 DDR RV32IMA Linux + DeepSeek-V4.1-Flash
 * ----------------------------------------------------------------------------
 * Usage:
 *   nx4-agent                                 (connects tcp://127.0.0.1:8765 or falls back to demo)
 *   nx4-agent --bridge tcp://127.0.0.1:8765   (connects tools/deepseek_bridge.py)
 *   nx4-agent --bridge /dev/ttyS1             (connects ESP32 UART1 Wi-Fi/TLS bridge)
 *   nx4-agent --bridge demo                   (offline built-in Claude Code UI + HW showcase)
 *   nx4-agent --no-think                      (start with DeepSeek-V4.1-Flash thinking OFF)
 * ============================================================================ */

#ifdef NX4_AGENT_RV32_FREESTANDING
#include "rv32_linux_freestanding.h"
#else
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#ifdef _WIN32
#include <winsock2.h>
#include <io.h>
#include <windows.h>
#define nx4_isatty _isatty
#else
#include <fcntl.h>
#include <unistd.h>
#define nx4_isatty isatty
#endif
#endif

#include "nx4_ui.h"
#include "nx4_hw.h"
#include "nx4_proto.h"

#define AGENT_MAX_REACT_STEPS 16

static int  g_thinking = 1;
static int  g_tool_seq = 0;
static int  g_tty_in   = 1;
static int  g_fullscreen = 0;
static int  g_bridge_verified = 0;
static char g_model[64] = "deepseek-flash";
static nx4_hw_t   g_hw;
static nx4_link_t g_link;

static void set_link_badge(int state, const char *icon, const char *suffix) {
    char msg[64];
    const char *nm = (g_link.kind == NX4_LINK_EXEC) ? "WiFi" : "Bridge";
    snprintf(msg, sizeof(msg), "%s %s:%s", icon, nm, suffix);
    ui_set_bridge_status(g_fullscreen, state, msg);
}

static int pong_is_online(const char *pong) {
    if (!pong || strncmp(pong, "PONG", 4) != 0) return 0;
    /* Check if standalone ESP-01 reports wifi_offline */
    for (const char *p = pong; *p; p++) {
        if (strncmp(p, "wifi_offline", 12) == 0) return 0;
    }
    return 1;
}

/* Parse 16-bit LED mask: supports 0x00FF, 0b0000000011111111, 16-bit binary, or hex ("00ff") */
static uint16_t parse_led_mask(const char *s) {
    while (*s == ' ' || *s == '\t') s++;
    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
        return (uint16_t)(strtoul(s + 2, NULL, 16) & 0xFFFFu);
    }
    if (s[0] == '0' && (s[1] == 'b' || s[1] == 'B')) {
        uint32_t v = 0;
        for (const char *p = s + 2; *p; p++) {
            if (*p == '0' || *p == '1') v = (v << 1) | (uint32_t)(*p - '0');
            else if (*p == '_') continue;
            else break;
        }
        return (uint16_t)(v & 0xFFFFu);
    }
    /* Detect pure binary bitstring (8..16 bits of 0/1, as models sometimes emit) */
    int bits = 0, is_bin = 1;
    for (const char *p = s; *p; p++) {
        if (*p == '0' || *p == '1') bits++;
        else if (*p == '_') continue;
        else { is_bin = 0; break; }
    }
    if (is_bin && bits >= 8 && bits <= 16) {
        uint32_t v = 0;
        for (const char *p = s; *p; p++) {
            if (*p == '0' || *p == '1') v = (v << 1) | (uint32_t)(*p - '0');
        }
        return (uint16_t)(v & 0xFFFFu);
    }
    return (uint16_t)(strtoul(s, NULL, 16) & 0xFFFFu);
}

/* Parse key=value from tool args string (handles \" and \\ escapes inside quoted values) */
static int parse_arg_kv(const char *args, const char *key, char *val, size_t val_sz) {
    size_t klen = strlen(key);
    const char *p = args;
    while (p && *p) {
        while (*p == ' ' || *p == ',' || *p == ';') p++;
        if (strncmp(p, key, klen) == 0 && p[klen] == '=') {
            p += klen + 1;
            size_t j = 0;
            if (*p == '"') {
                p++;
                while (*p && *p != '"') {
                    if (*p == '\\' && p[1]) {
                        p++;
                        if (j + 1 < val_sz) val[j++] = *p;
                        p++;
                    } else {
                        if (j + 1 < val_sz) val[j++] = *p;
                        p++;
                    }
                }
            } else {
                while (*p && *p != ',' && *p != ';' && j + 1 < val_sz) val[j++] = *p++;
            }
            val[j] = 0;
            return 1;
        }
        /* Skip to next key=value pair while respecting quoted strings */
        while (*p && *p != ',' && *p != ';') {
            if (*p == '"') {
                p++;
                while (*p && *p != '"') {
                    if (*p == '\\' && p[1]) p += 2;
                    else p++;
                }
                if (*p == '"') p++;
            } else {
                p++;
            }
        }
    }
    return 0;
}

/* Execute one local hardware/Linux tool and render its Claude Code tool card */
static int execute_tool(const char *name, const char *args, char *result, size_t res_sz) {
    int first = (g_tool_seq++ == 0);
    if (strcmp(name, "hw_led") == 0) {
        char mstr[32] = "";
        ui_tool_call("HardwareLED", args, first);
        if (!parse_arg_kv(args, "mask", mstr, sizeof(mstr)) || !mstr[0]) {
            snprintf(result, res_sz, "LED 参数缺失或串口帧不完整，未修改硬件");
            ui_tool_result(0, result);
            return 0;
        }
        if (strcmp(mstr, "auto") == 0) {
            nx4_hw_set_led(&g_hw, 0, 1);
            snprintf(result, res_sz, "LED[15:0] 已恢复硬件诊断与心跳模式");
        } else {
            uint16_t v = parse_led_mask(mstr);
            nx4_hw_set_led(&g_hw, v, 0);
            snprintf(result, res_sz, "LED[15:0] <- 0x%04X (已更新物理 LED 输出)", (unsigned)v);
        }
        ui_tool_result(1, result);
        return 1;
    }

    if (strcmp(name, "hw_seg") == 0) {
        char vstr[32] = "";
        ui_tool_call("SevenSeg", args, first);
        if (!parse_arg_kv(args, "value", vstr, sizeof(vstr)) || !vstr[0]) {
            snprintf(result, res_sz, "数码管参数缺失或串口帧不完整，未修改硬件");
            ui_tool_result(0, result);
            return 0;
        }
        if (strcmp(vstr, "pc") == 0) {
            nx4_hw_set_seg(&g_hw, 0, 0);
            snprintf(result, res_sz, "8 位数码管已恢复实时 CPU PC 监控模式");
        } else {
            unsigned long v = strtoul(vstr, NULL, 16);
            nx4_hw_set_seg(&g_hw, (uint32_t)v, 1);
            snprintf(result, res_sz, "7-Seg <- %08X (已切换软件显示)", (unsigned)v);
        }
        ui_tool_result(1, result);
        return 1;
    }

    if (strcmp(name, "hw_read") == 0) {
        uint16_t led; uint8_t sw, btn; uint32_t seg; int sen;
        ui_tool_call("HardwareRead", "", first);
        nx4_hw_read_state(&g_hw, &led, &sw, &btn, &seg, &sen);
        snprintf(result, res_sz, "LED=0x%04X SW=0x%02X BTN=0x%02X SEG=%08X(%s)",
                 (unsigned)led, (unsigned)sw, (unsigned)btn, (unsigned)seg, sen ? "SW" : "PC");
        ui_tool_result(1, result);
        return 1;
    }

    if (strcmp(name, "shell_exec") == 0) {
        char cmd[512] = "";
        if (!parse_arg_kv(args, "cmd", cmd, sizeof(cmd))) {
            snprintf(cmd, sizeof(cmd), "%s", args);
        }
        ui_tool_call("Bash", cmd, first);
        if (!nx4_shell_is_safe_readonly(cmd)) {
            int cf = ui_confirm_modal("Bash", cmd, g_tty_in);
            if (cf <= 0) {
                snprintf(result, res_sz, "%s", (cf < 0) ? "用户已中止本轮操作" : "用户拒绝执行该命令");
                ui_tool_result(0, result);
                return 0;
            }
        }
        int sh_abort_fd = -1;
#ifndef _WIN32
        if (g_tty_in) {
            nx4_tty_set_interrupt_mode(0);
            sh_abort_fd = 0;
        }
#endif
        int rc = nx4_run_shell_ex(cmd, result, res_sz, sh_abort_fd, 45000);
#ifndef _WIN32
        if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
        ui_tool_result(rc == 0, result);
        return rc == 0;
    }

    if (strcmp(name, "file_write") == 0) {
        char path[128] = "/tmp/agent_out.c";
        static char content[4096];
        content[0] = 0;
        parse_arg_kv(args, "path", path, sizeof(path));
        parse_arg_kv(args, "content", content, sizeof(content));
        ui_tool_call("WriteFile", path, first);
        {
            int cf = ui_confirm_modal("WriteFile", path, g_tty_in);
            if (cf <= 0) {
                snprintf(result, res_sz, "%s", (cf < 0) ? "用户已中止本轮操作" : "用户拒绝写入文件");
                ui_tool_result(0, result);
                return 0;
            }
        }
        FILE *f = fopen(path, "wb");
        if (!f) {
            snprintf(result, res_sz, "无法打开目标路径: %s", path);
            ui_tool_result(0, result);
            return 0;
        }
        fwrite(content, 1, strlen(content), f);
        fclose(f);
        snprintf(result, res_sz, "已写入 %u 字节 -> %s", (unsigned)strlen(content), path);
        ui_tool_result(1, result);
        return 1;
    }

    ui_tool_call(name, args, first);
    snprintf(result, res_sz, "未知工具: %s", name);
    ui_tool_result(0, result);
    return 0;
}

/* Built-in offline showcase turn demonstrating full Claude Code UI & live HW tools */
static void run_builtin_demo_turn(const char *prompt) {
    ui_think_t tk = {0, 0};
    ui_md_t md;
    ui_md_init(&md);
    char res[512];
    g_tool_seq = 0;

    if (g_thinking) {
        ui_think_chunk(&tk, "用户请求对 Nexys 4 DDR 开发板执行硬件交互与状态检测：\n");
        ui_think_chunk(&tk, "1) 点亮低 8 颗 LED (0x00FF) 并更新八位七段数码管为 20261203；\n");
        ui_think_chunk(&tk, "2) 调用 Bash 只读命令 `free -m` 检查 128 MB DDR2 剩余内存；\n");
        ui_think_chunk(&tk, "3) 汇总状态并给出一段可直接板载编译的 C 示例代码。");
        ui_think_end(&tk);
    }

    execute_tool("hw_led", "mask=0x00FF", res, sizeof(res));
    execute_tool("hw_seg", "value=20261203", res, sizeof(res));
    execute_tool("shell_exec", "cmd=\"free -m\"", res, sizeof(res));

    ui_md_chunk(&md, "已完成开发板硬件更新与系统检测（输入: `");
    ui_md_chunk(&md, prompt);
    ui_md_chunk(&md, "`）：\n\n");
    ui_md_chunk(&md, "- **物理 LED**：已置位 `0x00FF`，开发板低 8 颗 LED 常亮。\n");
    ui_md_chunk(&md, "- **八位数码管**：已切换软件接管并显示 `20261203`。\n");
    ui_md_chunk(&md, "- **系统内存**：128 MB DDR2 可用 **89 MB**，运行平稳。\n\n");
    ui_md_chunk(&md, "### 板载快速跑马灯示例\n");
    ui_md_chunk(&md, "```c\n");
    ui_md_chunk(&md, "int main() {\n");
    ui_md_chunk(&md, "    for (int i = 0; i < 16; i++) { led_write(1 << i); msleep(80); }\n");
    ui_md_chunk(&md, "    led_auto(); return 0;\n");
    ui_md_chunk(&md, "}\n");
    ui_md_chunk(&md, "```\n");
    ui_md_finish(&md);

    ui_draw_footer(g_model, 3, 1200, 294, g_thinking);
}

/* Live DeepSeek-V4.1-Flash streaming ReAct turn over bridge link */
static void run_bridge_turn(const char *prompt) {
    static char esc[2048];
    static char line[8192];
    static char unesc[4096];
    static char last_cid[64];
    static char last_tres[1024];
    last_cid[0] = 0;
    last_tres[0] = 0;

    /* Sweep any stale retried DONE/PONG lines before starting a fresh turn */
    nx4_link_drain_rx(&g_link);
    nx4_proto_escape(prompt, esc, sizeof(esc));
    snprintf(line, sizeof(line), "USER %s", esc);
    if (nx4_link_send_line(&g_link, line) != 0) {
        g_bridge_verified = 0;
        set_link_badge(4, U_CROSS, "断开");
        ui_draw_error("与 DeepSeek 桥接断开连接，请检查 bridge / ESP-01 Wi-Fi");
        return;
    }

    ui_think_t tk = {0, 0};
    ui_md_t md;
    ui_md_init(&md);
    int tools_used = 0;
    int react_steps = 0;
    int ui_phase = 0; /* 0=wait, 1=think, 2=tok, 3=tool, 4=sts */
    g_tool_seq = 0;
    set_link_badge(2, U_DIAMOND, "等待AI");

    int abort_fd = -1;
    int rx_timeout_ms = (g_link.kind == NX4_LINK_TTY || g_link.kind == NX4_LINK_EXEC) ? 180000 : 0;
#ifndef _WIN32
    if (g_tty_in && (g_link.kind == NX4_LINK_TTY || g_link.kind == NX4_LINK_EXEC)) {
        nx4_tty_set_interrupt_mode(0);
        abort_fd = 0;
    }
#endif

    for (;;) {
        int n = nx4_link_recv_line_ex(&g_link, line, sizeof(line), abort_fd, rx_timeout_ms);
        if (n == NX4_RECV_ABORT) {
#ifndef _WIN32
            if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
            ui_think_end(&tk);
            ui_md_finish(&md);
            nx4_link_send_line(&g_link, "ABORT");
#ifndef _WIN32
            usleep(120000);
#endif
            nx4_link_drain_rx(&g_link);
            set_link_badge(g_bridge_verified ? 1 : 3,
                           g_bridge_verified ? U_DOT : U_CIRCLE,
                           g_bridge_verified ? "在线" : "待重连");
            printf("\n  " C_AMBER U_WARN " 已由用户中止当前生成 (Ctrl+C / Esc)" C_RESET "\n\n");
            fflush(stdout);
            return;
        }
        if (n == NX4_RECV_TIMEOUT) {
#ifndef _WIN32
            if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
            ui_think_end(&tk);
            ui_md_finish(&md);
            nx4_link_send_line(&g_link, "ABORT");
            nx4_link_drain_rx(&g_link);
            g_bridge_verified = 0;
            set_link_badge(4, U_CROSS, "超时");
            ui_draw_error("等待桥接响应超时 (180s)，已自动恢复输入");
            return;
        }
        if (n < 0) {
#ifndef _WIN32
            if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
            ui_think_end(&tk);
            ui_md_finish(&md);
            g_bridge_verified = 0;
            set_link_badge(4, U_CROSS, "断开");
            ui_draw_error("桥接读取超时或断开");
            return;
        }

        g_bridge_verified = 1;
        if (strncmp(line, "STS ", 4) == 0) {
            nx4_proto_unescape(line + 4, unesc, sizeof(unesc));
            ui_phase = 4;
            ui_set_bridge_status(g_fullscreen, 2, unesc);
        } else if (strncmp(line, "RSN ", 4) == 0) {
            if (ui_phase != 1) {
                ui_phase = 1;
                set_link_badge(2, U_DIAMOND, "思考中");
            }
            if (g_thinking) {
                nx4_proto_unescape(line + 4, unesc, sizeof(unesc));
                ui_think_chunk(&tk, unesc);
            }
        } else if (strncmp(line, "TOK ", 4) == 0) {
            if (ui_phase != 2) {
                ui_phase = 2;
                set_link_badge(2, U_DIAMOND, "输出中");
            }
            ui_think_end(&tk);
            nx4_proto_unescape(line + 4, unesc, sizeof(unesc));
            ui_md_chunk(&md, unesc);
        } else if (strncmp(line, "CALL ", 5) == 0) {
            char *p1 = strchr(line + 5, '\t');
            char *p2 = p1 ? strchr(p1 + 1, '\t') : NULL;
            if (!p1 || !p2) continue;
            *p1 = 0;
            *p2 = 0;
            const char *cid   = line + 5;
            const char *tname = p1 + 1;
            nx4_proto_unescape(p2 + 1, unesc, sizeof(unesc));

            /* Immediately ACK receipt before executing/confirming so bridge retries are 100% safe */
            char ack_line[80];
            snprintf(ack_line, sizeof(ack_line), "ACK %.64s", cid);
            nx4_link_send_line(&g_link, ack_line);

            /* Deduplicate retried CALL if previous TRES was dropped in transit */
            char tres[1024];
            if (last_cid[0] && strcmp(cid, last_cid) == 0) {
                snprintf(tres, sizeof(tres), "%s", last_tres);
            } else {
                ui_think_end(&tk);
                ui_md_finish(&md);
                ui_md_init(&md);
                ui_phase = 3;
                set_link_badge(2, U_DOT, "工具中");

#ifndef _WIN32
                if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
                if (react_steps >= AGENT_MAX_REACT_STEPS) {
                    snprintf(tres, sizeof(tres), "已达到单轮最大工具调用步数上限 (%d)", AGENT_MAX_REACT_STEPS);
                    ui_tool_call(tname, unesc, g_tool_seq++ == 0);
                    ui_tool_result(0, tres);
                } else {
                    execute_tool(tname, unesc, tres, sizeof(tres));
                    tools_used++;
                    react_steps++;
                }
                snprintf(last_cid, sizeof(last_cid), "%.63s", cid);
                snprintf(last_tres, sizeof(last_tres), "%s", tres);
            }

            /* Let nx4_term finish rendering before bridge sends next CALL over polled hvc0 */
#ifndef _WIN32
            if (g_link.kind == NX4_LINK_TTY) usleep(100000);
            if (abort_fd >= 0) nx4_tty_set_interrupt_mode(0);
#endif
            ui_phase = 0;
            set_link_badge(2, U_DIAMOND, "等待AI");

            char tres_esc[2048];
            char reply[2560];
            nx4_proto_escape(tres, tres_esc, sizeof(tres_esc));
            snprintf(reply, sizeof(reply), "TRES %.64s\t%.64s\t%.2048s", cid, tname, tres_esc);
            if (nx4_link_send_line(&g_link, reply) != 0) {
#ifndef _WIN32
                if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
                g_bridge_verified = 0;
                set_link_badge(4, U_CROSS, "断开");
                ui_draw_error("回传工具结果失败");
                return;
            }
        } else if (strncmp(line, "DONE ", 5) == 0) {
            int in_tok = 0, out_tok = 0, ms = 0;
            sscanf(line + 5, "%d %d %d", &in_tok, &out_tok, &ms);
            nx4_link_send_line(&g_link, "ACKD");
#ifndef _WIN32
            if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
            ui_think_end(&tk);
            ui_md_finish(&md);
            set_link_badge(1, U_DOT, "在线");
            ui_draw_footer(g_model, tools_used, ms, in_tok + out_tok, g_thinking);
            return;
        } else if (strncmp(line, "ERR ", 4) == 0) {
            nx4_link_send_line(&g_link, "ACKD");
#ifndef _WIN32
            if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
            ui_think_end(&tk);
            ui_md_finish(&md);
            set_link_badge(4, U_CROSS, "异常");
            nx4_proto_unescape(line + 4, unesc, sizeof(unesc));
            ui_draw_error(unesc);
            return;
        }
    }
}

#ifndef _WIN32
/* Silently refresh top-bar Bridge badge while waiting idle at the prompt */
static void idle_probe_bridge_before_fgets(void) {
    if (!g_fullscreen || !g_tty_in || !g_link.connected ||
        (g_link.kind != NX4_LINK_TTY && g_link.kind != NX4_LINK_EXEC)) return;
    int interval_ms = (g_link.kind == NX4_LINK_EXEC) ? 30000 : 8000;
    for (;;) {
        if (nx4_fd_wait_readable(0, interval_ms)) return;
        nx4_link_drain_rx(&g_link);
        int ok = 0;
        if (nx4_link_send_line(&g_link, "PING") == 0) {
            for (int sl = 0; sl < 10; sl++) {
                if (nx4_fd_wait_readable(0, 0)) return;
                if (nx4_fd_wait_readable(g_link.fd, 150)) {
                    char pong[128];
                    if (nx4_link_recv_line_ex(&g_link, pong, sizeof(pong), -1, 400) > 0 &&
                        pong_is_online(pong)) {
                        ok = 1;
                    }
                    break;
                }
            }
        }
        if (ok != g_bridge_verified) {
            g_bridge_verified = ok;
            set_link_badge(ok ? 1 : 4, ok ? U_DOT : U_CROSS, ok ? "在线" : "断开");
        }
    }
}
#endif

/* Direct Claude Code-style local shell execution (!<cmd>) without invoking LLM */
static void run_direct_bang_shell(const char *raw_cmd) {
    const char *cmd = raw_cmd;
    while (*cmd == ' ' || *cmd == '\t') cmd++;
    if (!cmd[0]) {
        printf("  " C_AMBER "!" C_TEXT " 用法: " C_CYAN "!<终端命令>" C_TEXT
               "（例如 " C_CYAN "!ls" C_TEXT "、" C_CYAN "!free -m" C_TEXT "、"
               C_CYAN "!ifconfig" C_TEXT "、" C_CYAN "!ping -c 2 baidu.com" C_TEXT "）" C_RESET "\n\n");
        return;
    }
#ifndef _WIN32
    if (strcmp(cmd, "cd") == 0 || strncmp(cmd, "cd ", 3) == 0 || strncmp(cmd, "cd\t", 3) == 0) {
        const char *dir = (cmd[2] == '\0') ? "/" : (cmd + 3);
        while (*dir == ' ' || *dir == '\t') dir++;
        if (!dir[0]) dir = "/";
        ui_tool_call("!cd", dir, 1);
        if (chdir(dir) == 0) {
            char cwd[256] = "";
            if (getcwd(cwd, sizeof(cwd))) {
                ui_tool_result(1, cwd);
            } else {
                ui_tool_result(1, dir);
            }
        } else {
            char msg[192];
            snprintf(msg, sizeof(msg), "无法切换目录: %s", dir);
            ui_tool_result(0, msg);
        }
        fputs("\n", stdout);
        return;
    }
#endif
    static char out[4096];
    out[0] = 0;
    ui_tool_call("!Bash", cmd, 1);
    int sh_abort_fd = -1;
#ifndef _WIN32
    if (g_tty_in) {
        nx4_tty_set_interrupt_mode(0);
        sh_abort_fd = 0;
    }
#endif
    int rc = nx4_run_shell_ex(cmd, out, sizeof(out), sh_abort_fd, 45000);
#ifndef _WIN32
    if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
    ui_tool_result(rc == 0, out[0] ? out : (rc == 0 ? "(命令执行成功，无输出)" : "(命令返回非零退出码)"));
    fputs("\n", stdout);
}

static void sync_bridge_config(void) {
    if (!g_link.connected) return;
    char cfg[128];
    snprintf(cfg, sizeof(cfg), "CONFIG model=%s thinking=%d", g_model, g_thinking);
    nx4_link_send_line(&g_link, cfg);
}

int main(int argc, char **argv) {
    const char *endpoint = getenv("NX4_BRIDGE");
    const char *tty_path = NULL;
    const char *once_cmd = NULL;
    int wait_bridge_sec = 0;
    int force_fs = -1; /* -1 = auto (enabled on interactive TTY), 1 = force on, 0 = off */
    if (!endpoint) endpoint = "tcp://127.0.0.1:8765";

#ifdef _WIN32
    /* Enable UTF-8 + TrueColor ANSI + Alt-Screen natively in Windows Console / Terminal */
    SetConsoleOutputCP(65001u);
    SetConsoleCP(65001u);
    HANDLE hout = GetStdHandle(STD_OUTPUT_HANDLE);
    if (hout != INVALID_HANDLE_VALUE) {
        DWORD mode = 0;
        if (GetConsoleMode(hout, &mode)) SetConsoleMode(hout, mode | 0x0004u);
    }
#endif

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--bridge") == 0 && i + 1 < argc) {
            endpoint = argv[++i];
        } else if (strcmp(argv[i], "--model") == 0 && i + 1 < argc) {
            snprintf(g_model, sizeof(g_model), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--no-think") == 0) {
            g_thinking = 0;
        } else if (strcmp(argv[i], "--tty") == 0 && i + 1 < argc) {
            tty_path = argv[++i];
        } else if ((strcmp(argv[i], "-c") == 0 || strcmp(argv[i], "--once") == 0) && i + 1 < argc) {
            once_cmd = argv[++i];
        } else if (strcmp(argv[i], "--wait-bridge") == 0 && i + 1 < argc) {
            wait_bridge_sec = (int)strtoul(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--fullscreen") == 0) {
            force_fs = 1;
        } else if (strcmp(argv[i], "--no-fullscreen") == 0) {
            force_fs = 0;
        }
    }

#ifndef _WIN32
    if (tty_path && tty_path[0]) {
        int tfd = open(tty_path, O_RDWR);
        if (tfd >= 0) {
            dup2(tfd, 0);
            dup2(tfd, 1);
            dup2(tfd, 2);
            if (tfd > 2) close(tfd);
        }
    }
#else
    (void)tty_path;
#endif

    g_tty_in = nx4_isatty(fileno(stdin));
#ifndef _WIN32
    /* Guarantee visible typing, Backspace & Enter even if parent shell left PTY in raw no-echo mode */
    if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
    int fullscreen = (force_fs >= 0) ? force_fs : (g_tty_in && !once_cmd);
    g_fullscreen = fullscreen;

    nx4_hw_init(&g_hw);

    char bridge_label_buf[64] = "Offline Demo";
    const char *bridge_label = bridge_label_buf;
    g_bridge_verified = 0;
    if (strcmp(endpoint, "demo") != 0) {
        if (nx4_link_open(&g_link, endpoint) == 0 && g_link.connected) {
            if (g_link.kind == NX4_LINK_TCP) {
                snprintf(bridge_label_buf, sizeof(bridge_label_buf), "%.48s", endpoint);
                g_bridge_verified = 1;
            } else {
                char pong[128] = "";
                int wsec = (wait_bridge_sec > 0) ? wait_bridge_sec
                         : (once_cmd ? 15 : ((g_link.kind == NX4_LINK_EXEC) ? 8 : 3));
                if (nx4_link_wait_pong(&g_link, wsec, pong, sizeof(pong)) == 0 && pong_is_online(pong)) {
                    snprintf(bridge_label_buf, sizeof(bridge_label_buf), "%s (Live)",
                             (g_link.kind == NX4_LINK_EXEC) ? "ESP-01 Wi-Fi" : endpoint);
                    g_bridge_verified = 1;
                } else {
                    snprintf(bridge_label_buf, sizeof(bridge_label_buf), "%s (Offline)",
                             (g_link.kind == NX4_LINK_EXEC) ? "ESP-01 Wi-Fi" : endpoint);
                }
            }
            sync_bridge_config();
        } else {
            snprintf(bridge_label_buf, sizeof(bridge_label_buf), "Demo (Bridge Offline)");
        }
    }

    if (fullscreen) {
        ui_enter_workspace(g_model);
        if (!g_link.connected)       ui_set_bridge_status(1, 3, U_CIRCLE " 离线演示");
        else if (g_bridge_verified)  set_link_badge(1, U_DOT, "在线");
        else                         set_link_badge(4, U_CROSS, "未连");
    }
    ui_draw_banner(g_model, bridge_label, g_thinking, g_hw.live);

    if (once_cmd && once_cmd[0]) {
        ui_prompt_begin();
        printf(C_WHITE_B "%s" C_RESET "\n", once_cmd);
        ui_prompt_end();
        g_tty_in = 0;
        g_tool_seq = 0;
        if (g_link.connected) run_bridge_turn(once_cmd);
        else                  run_builtin_demo_turn(once_cmd);
        if (fullscreen) ui_leave_workspace();
        nx4_link_close(&g_link);
        nx4_hw_close(&g_hw);
        return 0;
    }

    char input[1024];
    for (;;) {
        if (fullscreen) {
            uint16_t led; uint8_t sw, btn; uint32_t seg; int sen;
            nx4_hw_read_state(&g_hw, &led, &sw, &btn, &seg, &sen);
            ui_prompt_begin_live(g_model, g_thinking, led, seg, sen,
                                 g_link.connected && g_bridge_verified);
        } else {
            ui_prompt_begin();
        }
#ifndef _WIN32
        idle_probe_bridge_before_fgets();
#endif
        if (!fgets(input, sizeof(input), stdin)) break;
        size_t len = strlen(input);
        while (len > 0 && (input[len - 1] == '\n' || input[len - 1] == '\r')) input[--len] = 0;
        if (!g_tty_in) {
            printf(C_WHITE_B "%s" C_RESET "\n", input);
        }
        ui_prompt_end();
        g_tool_seq = 0;
        if (len == 0) continue;

        /* Direct Claude Code-style local shell mode: !<cmd> or /bash <cmd> or /wifi [args] */
        if (input[0] == '!') {
            run_direct_bang_shell(input + 1);
            continue;
        } else if (strcmp(input, "/bash") == 0 || strncmp(input, "/bash ", 6) == 0) {
            run_direct_bang_shell((input[5] == ' ') ? (input + 6) : "");
            continue;
        } else if (strcmp(input, "/wifi") == 0 || strncmp(input, "/wifi ", 6) == 0) {
            char wcmd[512];
            if (input[5] == ' ' && input[6]) snprintf(wcmd, sizeof(wcmd), "wifi %.480s", input + 6);
            else                             snprintf(wcmd, sizeof(wcmd), "wifi status");
            run_direct_bang_shell(wcmd);
            continue;
        }

        /* Slash commands & clean exit aliases */
        if (strcmp(input, "/exit") == 0 || strcmp(input, "/quit") == 0 ||
            strcmp(input, "/q") == 0 || strcmp(input, "exit") == 0 ||
            strcmp(input, "quit") == 0) {
            printf("  " C_MUTED "已退出 Nexys4 Code。" C_RESET "\n");
            break;
        } else if (strcmp(input, "/help") == 0) {
            ui_draw_help_card();
            continue;
        } else if (strcmp(input, "/think") == 0) {
            g_thinking ^= 1;
            sync_bridge_config();
            printf("  " C_AMBER U_DIAMOND C_TEXT " Thinking 模式已切换为: %s" C_RESET "\n\n",
                   g_thinking ? (C_GREEN_B "ON (深度思考)") : (C_MUTED "OFF (极速直出)"));
            continue;
        } else if (strcmp(input, "/clear") == 0) {
            if (g_link.connected) nx4_link_send_line(&g_link, "CLEAR");
            fputs("\033[2J\033[1;1H", stdout);
            ui_draw_banner(g_model, bridge_label, g_thinking, g_hw.live);
            continue;
        } else if (strcmp(input, "/hw") == 0) {
            uint16_t led; uint8_t sw, btn; uint32_t seg; int sen;
            nx4_hw_read_state(&g_hw, &led, &sw, &btn, &seg, &sen);
            ui_draw_hw_card(led, sw, btn, seg, sen, g_hw.live);
            continue;
        } else if (strncmp(input, "/led ", 5) == 0) {
            char res[256];
            char arg[64];
            snprintf(arg, sizeof(arg), "mask=%.56s", input + 5);
            execute_tool("hw_led", arg, res, sizeof(res));
            fputs("\n", stdout);
            continue;
        } else if (strncmp(input, "/seg ", 5) == 0) {
            char res[256];
            char arg[64];
            snprintf(arg, sizeof(arg), "value=%.56s", input + 5);
            execute_tool("hw_seg", arg, res, sizeof(res));
            fputs("\n", stdout);
            continue;
        } else if (strcmp(input, "/status") == 0) {
            if (g_link.connected && nx4_link_send_line(&g_link, "PING") == 0) {
                char pong[256];
                int st_fd = -1;
#ifndef _WIN32
                if (g_tty_in && (g_link.kind == NX4_LINK_TTY || g_link.kind == NX4_LINK_EXEC)) {
                    nx4_tty_set_interrupt_mode(0);
                    st_fd = 0;
                }
#endif
                int rn = nx4_link_recv_line_ex(&g_link, pong, sizeof(pong), st_fd, 5000);
#ifndef _WIN32
                if (g_tty_in) nx4_tty_ensure_cooked_echo(0);
#endif
                if (rn > 0 && pong_is_online(pong)) {
                    g_bridge_verified = 1;
                    set_link_badge(1, U_DOT, "在线");
                    printf("  " C_GREEN U_CHECK " Bridge 在线: %s (%s)" C_RESET "\n\n", endpoint, pong);
                } else if (rn == NX4_RECV_ABORT) {
                    printf("  " C_AMBER U_WARN " 已取消状态探测" C_RESET "\n\n");
                } else {
                    g_bridge_verified = 0;
                    set_link_badge(4, U_CROSS, "断开");
                    ui_draw_error("Bridge/Wi-Fi 未在线（可退出后运行 wifi status 或检查 PC 串口桥接）");
                }
            } else {
                ui_set_bridge_status(g_fullscreen, 3, U_CIRCLE " 离线演示");
                printf("  " C_AMBER U_WARN " 当前为离线演示模式 (可启动 tools/deepseek_bridge.py 连接真 DeepSeek-V4.1-Flash)" C_RESET "\n\n");
            }
            continue;
        } else if (strcmp(input, "/demo") == 0) {
            run_builtin_demo_turn("点亮前8颗LED，数码管显示20261203并检查内存");
            continue;
        }

        if (g_link.connected) {
            run_bridge_turn(input);
        } else {
            run_builtin_demo_turn(input);
        }
    }

    if (fullscreen) ui_leave_workspace();
    nx4_link_close(&g_link);
    nx4_hw_close(&g_hw);
    return 0;
}
