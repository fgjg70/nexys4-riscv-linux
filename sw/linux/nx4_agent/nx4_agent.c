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

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#ifdef _WIN32
#include <io.h>
#define nx4_isatty _isatty
#else
#include <unistd.h>
#define nx4_isatty isatty
#endif

#include "nx4_ui.h"
#include "nx4_hw.h"
#include "nx4_proto.h"

#define AGENT_MAX_REACT_STEPS 4

static int  g_thinking = 1;
static int  g_tool_seq = 0;
static int  g_tty_in   = 1;
static char g_model[64] = "deepseek-flash";
static nx4_hw_t   g_hw;
static nx4_link_t g_link;

/* Parse key=value from tool args string */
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
                while (*p && *p != '"' && j + 1 < val_sz) val[j++] = *p++;
            } else {
                while (*p && *p != ',' && *p != ';' && j + 1 < val_sz) val[j++] = *p++;
            }
            val[j] = 0;
            return 1;
        }
        while (*p && *p != ',' && *p != ';') p++;
    }
    return 0;
}

/* Execute one local hardware/Linux tool and render its Claude Code tool card */
static int execute_tool(const char *name, const char *args, char *result, size_t res_sz) {
    int first = (g_tool_seq++ == 0);
    if (strcmp(name, "hw_led") == 0) {
        char mstr[32] = "0";
        parse_arg_kv(args, "mask", mstr, sizeof(mstr));
        ui_tool_call("HardwareLED", args, first);
        if (strcmp(mstr, "auto") == 0) {
            nx4_hw_set_led(&g_hw, 0, 1);
            snprintf(result, res_sz, "LED[15:0] 已恢复硬件诊断与心跳模式");
        } else {
            unsigned long v = strtoul(mstr, NULL, 0);
            nx4_hw_set_led(&g_hw, (uint16_t)(v & 0xFFFFu), 0);
            snprintf(result, res_sz, "LED[15:0] <- 0x%04X (已更新物理 LED 输出)", (unsigned)(v & 0xFFFFu));
        }
        ui_tool_result(1, result);
        return 1;
    }

    if (strcmp(name, "hw_seg") == 0) {
        char vstr[32] = "0";
        parse_arg_kv(args, "value", vstr, sizeof(vstr));
        ui_tool_call("SevenSeg", args, first);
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
        char cmd[256] = "";
        if (!parse_arg_kv(args, "cmd", cmd, sizeof(cmd))) {
            snprintf(cmd, sizeof(cmd), "%s", args);
        }
        ui_tool_call("Bash", cmd, first);
        if (!nx4_shell_is_safe_readonly(cmd)) {
            if (!ui_confirm_modal("Bash", cmd, g_tty_in)) {
                snprintf(result, res_sz, "用户拒绝执行该命令");
                ui_tool_result(0, result);
                return 0;
            }
        }
        int rc = nx4_run_shell(cmd, result, res_sz);
        ui_tool_result(rc == 0, result);
        return rc == 0;
    }

    if (strcmp(name, "file_write") == 0) {
        char path[128] = "/tmp/agent_out.c";
        char content[1024] = "";
        parse_arg_kv(args, "path", path, sizeof(path));
        parse_arg_kv(args, "content", content, sizeof(content));
        ui_tool_call("WriteFile", path, first);
        if (!ui_confirm_modal("WriteFile", path, g_tty_in)) {
            snprintf(result, res_sz, "用户拒绝写入文件");
            ui_tool_result(0, result);
            return 0;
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
    ui_md_chunk(&md, "#include \"nx4_soc.h\"\n");
    ui_md_chunk(&md, "for (int i = 0; i < 16; i++) nx4_led_write(&ctx, 1u << i);\n");
    ui_md_chunk(&md, "```\n");
    ui_md_finish(&md);

    ui_draw_footer(g_model, 3, 1200, 294, g_thinking);
}

/* Live DeepSeek-V4.1-Flash streaming ReAct turn over bridge link */
static void run_bridge_turn(const char *prompt) {
    char esc[2048];
    char line[4096];
    char unesc[2048];

    nx4_proto_escape(prompt, esc, sizeof(esc));
    snprintf(line, sizeof(line), "USER %s", esc);
    if (nx4_link_send_line(&g_link, line) != 0) {
        ui_draw_error("与 DeepSeek 桥接断开连接，请检查 bridge / ESP32");
        return;
    }

    ui_think_t tk = {0, 0};
    ui_md_t md;
    ui_md_init(&md);
    int tools_used = 0;
    int react_steps = 0;
    g_tool_seq = 0;

    for (;;) {
        int n = nx4_link_recv_line(&g_link, line, sizeof(line));
        if (n < 0) {
            ui_think_end(&tk);
            ui_md_finish(&md);
            ui_draw_error("桥接读取超时或断开");
            return;
        }

        if (strncmp(line, "RSN ", 4) == 0) {
            if (g_thinking) {
                nx4_proto_unescape(line + 4, unesc, sizeof(unesc));
                ui_think_chunk(&tk, unesc);
            }
        } else if (strncmp(line, "TOK ", 4) == 0) {
            ui_think_end(&tk);
            nx4_proto_unescape(line + 4, unesc, sizeof(unesc));
            ui_md_chunk(&md, unesc);
        } else if (strncmp(line, "CALL ", 5) == 0) {
            ui_think_end(&tk);
            ui_md_finish(&md);
            ui_md_init(&md);

            char *p1 = strchr(line + 5, '\t');
            char *p2 = p1 ? strchr(p1 + 1, '\t') : NULL;
            if (!p1 || !p2) continue;
            *p1 = 0;
            *p2 = 0;
            const char *cid   = line + 5;
            const char *tname = p1 + 1;
            nx4_proto_unescape(p2 + 1, unesc, sizeof(unesc));

            char tres[1024];
            if (react_steps >= AGENT_MAX_REACT_STEPS) {
                snprintf(tres, sizeof(tres), "已达到单轮最大工具调用步数上限 (%d)", AGENT_MAX_REACT_STEPS);
                ui_tool_call(tname, unesc, g_tool_seq++ == 0);
                ui_tool_result(0, tres);
            } else {
                execute_tool(tname, unesc, tres, sizeof(tres));
                tools_used++;
                react_steps++;
            }

            char tres_esc[2048];
            char reply[2560];
            nx4_proto_escape(tres, tres_esc, sizeof(tres_esc));
            snprintf(reply, sizeof(reply), "TRES %s\t%s\t%s", cid, tname, tres_esc);
            if (nx4_link_send_line(&g_link, reply) != 0) {
                ui_draw_error("回传工具结果失败");
                return;
            }
        } else if (strncmp(line, "DONE ", 5) == 0) {
            int in_tok = 0, out_tok = 0, ms = 0;
            sscanf(line + 5, "%d %d %d", &in_tok, &out_tok, &ms);
            ui_think_end(&tk);
            ui_md_finish(&md);
            ui_draw_footer(g_model, tools_used, ms, in_tok + out_tok, g_thinking);
            return;
        } else if (strncmp(line, "ERR ", 4) == 0) {
            ui_think_end(&tk);
            ui_md_finish(&md);
            nx4_proto_unescape(line + 4, unesc, sizeof(unesc));
            ui_draw_error(unesc);
            return;
        }
    }
}

static void sync_bridge_config(void) {
    if (!g_link.connected) return;
    char cfg[128];
    snprintf(cfg, sizeof(cfg), "CONFIG model=%s thinking=%d", g_model, g_thinking);
    nx4_link_send_line(&g_link, cfg);
}

int main(int argc, char **argv) {
    const char *endpoint = getenv("NX4_BRIDGE");
    if (!endpoint) endpoint = "tcp://127.0.0.1:8765";

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--bridge") == 0 && i + 1 < argc) {
            endpoint = argv[++i];
        } else if (strcmp(argv[i], "--model") == 0 && i + 1 < argc) {
            snprintf(g_model, sizeof(g_model), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--no-think") == 0) {
            g_thinking = 0;
        }
    }

    nx4_hw_init(&g_hw);

    const char *bridge_label = "Offline Demo";
    if (strcmp(endpoint, "demo") != 0) {
        if (nx4_link_open(&g_link, endpoint) == 0 && g_link.connected) {
            bridge_label = endpoint;
            sync_bridge_config();
        } else {
            bridge_label = "Demo (Bridge Offline)";
        }
    }

    ui_draw_banner(g_model, bridge_label, g_thinking, g_hw.live);

    char input[1024];
    g_tty_in = nx4_isatty(fileno(stdin));
    for (;;) {
        ui_prompt_begin();
        if (!fgets(input, sizeof(input), stdin)) break;
        size_t len = strlen(input);
        while (len > 0 && (input[len - 1] == '\n' || input[len - 1] == '\r')) input[--len] = 0;
        if (!g_tty_in) {
            printf(C_WHITE_B "%s" C_RESET "\n", input);
        }
        ui_prompt_end();
        g_tool_seq = 0;
        if (len == 0) continue;

        /* Slash commands */
        if (strcmp(input, "/exit") == 0 || strcmp(input, "/quit") == 0) {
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
            snprintf(arg, sizeof(arg), "mask=%s", input + 5);
            execute_tool("hw_led", arg, res, sizeof(res));
            fputs("\n", stdout);
            continue;
        } else if (strncmp(input, "/seg ", 5) == 0) {
            char res[256];
            char arg[64];
            snprintf(arg, sizeof(arg), "value=%s", input + 5);
            execute_tool("hw_seg", arg, res, sizeof(res));
            fputs("\n", stdout);
            continue;
        } else if (strcmp(input, "/status") == 0) {
            if (g_link.connected && nx4_link_send_line(&g_link, "PING") == 0) {
                char pong[256];
                if (nx4_link_recv_line(&g_link, pong, sizeof(pong)) > 0) {
                    printf("  " C_GREEN U_CHECK " Bridge 在线: %s (%s)" C_RESET "\n\n", endpoint, pong);
                } else {
                    ui_draw_error("Bridge 未响应 PING");
                }
            } else {
                printf("  " C_AMBER U_WARN " 当前为离线演示模式 (可启动 tools/deepseek_bridge.py 连接真 DeepSeek-V4.1-Flash)" C_RESET "\n\n");
            }
            continue;
        } else if (strcmp(input, "/demo") == 0) {
            run_builtin_demo_turn("点亮前8颗LED，数码管显示20261203并检查内存");
            continue;
        }

        if (g_link.connected) run_bridge_turn(input);
        else                  run_builtin_demo_turn(input);
    }

    nx4_link_close(&g_link);
    nx4_hw_close(&g_hw);
    return 0;
}
