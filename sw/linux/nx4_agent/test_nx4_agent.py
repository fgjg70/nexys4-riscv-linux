#!/usr/bin/env python3
"""
sw/linux/nx4_agent/test_nx4_agent.py — End-to-end automated regression AND real
800x600 VGA visual preview (piping nx4-agent ANSI output directly through
sw/linux/nx4_term/nx4_term.c!) for the Claude Code-style DeepSeek-V4.1-Flash CLI.
"""
from __future__ import annotations

import argparse
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

AGENT_DIR = Path(__file__).resolve().parent
REPO_ROOT = AGENT_DIR.parents[2]
TERM_DIR  = REPO_ROOT / "sw" / "linux" / "nx4_term"

RENDER_HARNESS = r'''
#include <stdio.h>
#include <stdlib.h>

#define NX4_TERM_HOST_TEST
#include "nx4_term.c"

static u16 host_fb[FB_WIDTH * FB_HEIGHT];

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    fb = host_fb;
    term_reset_state();
    ime.enabled = 1;
    term_init_screen();

    FILE *in = fopen(argv[1], "rb");
    if (!in) return 3;
    int ch;
    while ((ch = fgetc(in)) != EOF) {
        if (ch == '\n') put_terminal_byte('\r');
        put_terminal_byte((u8)ch);
    }
    fclose(in);

    /* Show active Chinese Pinyin compose bar at bottom for full desktop realism */
    char acc[64];
    int dirty = 0;
    const char *demo_py = "kaifaban";
    char k[2] = {0, 0};
    for (int i = 0; demo_py[i]; i++) {
        k[0] = demo_py[i];
        ime_process_key(&ime, k, acc, &dirty);
    }
    draw_top_bar();
    draw_ime_bar();
    draw_cursor();

    FILE *f = fopen(argv[2], "wb");
    if (!f) return 4;
    fprintf(f, "P6\n%d %d\n255\n", FB_WIDTH, FB_HEIGHT);
    for (int i = 0; i < FB_WIDTH * FB_HEIGHT; i++) {
        u16 px = host_fb[i];
        u8 rgb[3] = {
            (u8)(((px >> 11) & 0x1Fu) * 255 / 31),
            (u8)(((px >>  5) & 0x3Fu) * 255 / 63),
            (u8)(( px        & 0x1Fu) * 255 / 31),
        };
        fwrite(rgb, 1, 3, f);
    }
    fclose(f);
    return 0;
}
'''


def find_host_cc() -> list[str]:
    for name in ("gcc", "clang", "cc"):
        p = shutil.which(name)
        if p:
            return [p]
    for cand in (
        Path(r"C:\Xilinx\Vivado\2023.2\tps\mingw\9.3.0\win64.o\nt\bin\gcc.exe"),
        Path(r"C:\Xilinx\Vivado\2023.2\tps\mingw\8.3.0\win64.o\nt\bin\gcc.exe"),
    ):
        if cand.is_file():
            return [str(cand)]
    raise FileNotFoundError("No host C compiler found")


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--screenshot", type=Path, default=None, help="Output 800x600 VGA PNG path")
    args = parser.parse_args()

    cc = find_host_cc()
    port = find_free_port()

    with tempfile.TemporaryDirectory(prefix="nx4_agent_test_") as td:
        work = Path(td)
        agent_exe = work / ("nx4_agent.exe" if os.name == "nt" else "nx4_agent")
        libs = ["-lws2_32"] if os.name == "nt" else []
        cmd_cc = [*cc, "-Wall", "-Wextra", "-Werror", "-O2",
                  "-I", str(AGENT_DIR), str(AGENT_DIR / "nx4_agent.c"),
                  "-o", str(agent_exe), *libs]
        print("+", " ".join(cmd_cc))
        subprocess.run(cmd_cc, check=True)

        # Launch DeepSeek-V4.1-Flash mock bridge
        bridge_proc = subprocess.Popen(
            [sys.executable, str(REPO_ROOT / "tools" / "deepseek_bridge.py"),
             "--port", str(port), "--mock"],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        try:
            # Wait until TCP bridge accepts connections
            for _ in range(30):
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                        break
                except OSError:
                    time.sleep(0.1)

            # Test 1: Full interactive session via TCP bridge (status + multi-tool turn + guardrail reject + /hw + exit)
            session_in = (
                "/status\n"
                "点亮开发板低8颗LED，数码管显示20261203并检查内存\n"
                "删除 /tmp/demo.tmp\n"
                "n\n"
                "/hw\n"
                "/exit\n"
            )
            res = subprocess.run(
                [str(agent_exe), "--bridge", f"tcp://127.0.0.1:{port}"],
                input=session_in.encode("utf-8"),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                timeout=15, check=True,
            )
            out_txt = res.stdout.decode("utf-8", errors="replace")
            for must in (
                "Nexys4 Code",
                "deepseek-flash",
                "Bridge 在线",
                "Thinking",
                "HardwareLED",
                "0x00FF",
                "SevenSeg",
                "20261203",
                "Bash",
                "需要确认执行",
                "用户拒绝执行该命令",
                "Nexys 4 DDR 硬件面板",
                "已退出 Nexys4 Code",
            ):
                assert must in out_txt, f"Missing expected output fragment: {must!r}"
            print("PASS nx4_agent: TCP bridge, DeepSeek-V4.1-Flash streaming, 3x HW/Bash tools, confirm guardrail, /hw card")

            # Test 2: Render crisp 800x600 Claude Code visual showcases through real nx4_term engine!
            if args.screenshot:
                ren_c   = work / "render_vga.c"
                ren_exe = work / ("render_vga.exe" if os.name == "nt" else "render_vga")
                ren_c.write_text(RENDER_HARNESS, encoding="utf-8")
                subprocess.run(
                    [*cc, "-O2", "-I", str(TERM_DIR), str(ren_c), "-o", str(ren_exe)],
                    check=True,
                )
                from PIL import Image

                def capture_scene(inp: str, out_png: Path, extra_args: list[str] | None = None,
                                  strip_tail: str = "已退出 Nexys4 Code") -> None:
                    r = subprocess.run(
                        [str(agent_exe), "--bridge", f"tcp://127.0.0.1:{port}", *(extra_args or [])],
                        input=inp.encode("utf-8"),
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                        timeout=15, check=True,
                    )
                    raw = r.stdout.decode("utf-8", errors="replace")
                    cut = raw.rfind(strip_tail)
                    if cut > 0:
                        cut2 = raw.rfind("❯", 0, cut)
                        if cut2 > 0:
                            cut3 = raw.rfind("\n", 0, cut2)
                            cut4 = raw.rfind("\n", 0, max(0, cut3 - 1))
                            raw = raw[: max(0, cut4 + 1)]
                        else:
                            raw = raw[:cut]
                    ansi_f = work / (out_png.stem + ".txt")
                    ppm_f  = work / (out_png.stem + ".ppm")
                    ansi_f.write_text(raw, encoding="utf-8")
                    subprocess.run([str(ren_exe), str(ansi_f), str(ppm_f)], check=True)
                    out_png.parent.mkdir(parents=True, exist_ok=True)
                    Image.open(ppm_f).save(out_png)
                    print(f"Saved 800x600 Claude Code VGA showcase -> {out_png}")

                # Scene A: Full DeepSeek-V4.1-Flash turn (Prompt + Thinking + 3 Tools + Markdown Code Card)
                capture_scene("点亮开发板低8颗LED，数码管显示20261203并检查内存\n/exit\n", args.screenshot)

                # Scene B: Clean Full Welcome Banner (Pixel Octopus "Nexo") + /hw + /help
                welcome_png = args.screenshot.with_name(args.screenshot.stem + "_welcome.png")
                capture_scene("/hw\n/help\n/exit\n", welcome_png)

                # Scene C: Guardrail Confirm Modal
                banner_png = args.screenshot.with_name(args.screenshot.stem + "_banner_hw.png")
                capture_scene("/hw\n删除 /tmp/demo.tmp\nn\n/exit\n", banner_png, ["--no-think"])
        finally:
            bridge_proc.terminate()
            bridge_proc.wait(timeout=5)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
