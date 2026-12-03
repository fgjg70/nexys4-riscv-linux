#!/usr/bin/env python3
"""
tools/deepseek_bridge.py — Zero-dependency DeepSeek-V4.1-Flash (deepseek-flash)
streaming bridge for sw/linux/nx4_agent (TCP & optional Serial/UART).

Implements the exact same line-framed protocol that ESP32 will speak over UART1:
  Client -> Bridge : PING | CONFIG model=... thinking=0|1 | CLEAR | USER <txt> | TRES <id>\t<name>\t<out>
  Bridge -> Client : PONG ... | RSN <delta> | TOK <delta> | CALL <id>\t<name>\t<args> | DONE <in> <out> <ms> | ERR <msg>

Usage:
  # Real DeepSeek-V4.1-Flash API:
  export DEEPSEEK_API_KEY="sk-..."
  python tools/deepseek_bridge.py --port 8765

  # Offline deterministic mock mode (tests full Thinking + Tool Calling + Confirm Guardrail):
  python tools/deepseek_bridge.py --port 8765 --mock
"""
from __future__ import annotations

import argparse
import json
import os
import socket
import ssl
import sys
import threading
import time
import urllib.error
import urllib.request

from pathlib import Path

DEFAULT_PROMPT_FILE = Path(__file__).resolve().parents[1] / "sw" / "linux" / "nx4_agent" / "SYSTEM_PROMPT.md"

FALLBACK_SYSTEM_PROMPT = (
    "你是运行在 Nexys 4 DDR FPGA 自研 100 MHz RV32IMA-Sv32 Linux 主机上的 AI 助手 (Nexys4 Code)。"
    "请使用简洁、结构化的中文回复（支持 Markdown 粗体、行内代码、代码块和短列表），"
    "在需要查看或控制开发板硬件与系统时主动调用可用工具，不要编造硬件状态。"
)


def load_system_prompt(path: Path | None) -> tuple[str, str]:
    target = path if path else DEFAULT_PROMPT_FILE
    if target.is_file():
        text = target.read_text(encoding="utf-8").strip()
        if text:
            return text, str(target)
    return FALLBACK_SYSTEM_PROMPT, "<built-in fallback>"

TOOLS_SCHEMA = [
    {
        "type": "function",
        "function": {
            "name": "hw_led",
            "description": "控制 Nexys 4 DDR 板载 16 颗物理 LED，mask 为十六进制如 0x00FF，或 'auto' 恢复硬件心跳。",
            "parameters": {
                "type": "object",
                "properties": {"mask": {"type": "string", "description": "例如 0x00FF, 0xAAAA, 或 auto"}},
                "required": ["mask"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "hw_seg",
            "description": "控制板载 8 位七段数码管显示 8 位十六进制/数字（如 20261203），或 'pc' 恢复实时 CPU PC 监控。",
            "parameters": {
                "type": "object",
                "properties": {"value": {"type": "string", "description": "8位十六进制数或 'pc'"}},
                "required": ["value"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "hw_read",
            "description": "读取板载 LED[15:0]、拨码开关 SW[7:0]、5 向按键 BTN[4:0] 与数码管当前状态。",
            "parameters": {"type": "object", "properties": {}},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "shell_exec",
            "description": "在 Nexys 4 DDR RV32IMA Linux 中执行一条 shell 命令（如 uname -a, free -m, ps, ls）。",
            "parameters": {
                "type": "object",
                "properties": {"cmd": {"type": "string", "description": "要执行的单条 shell 命令"}},
                "required": ["cmd"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "file_write",
            "description": "向 /tmp/ 目录写入脚本或 C 源代码文件。",
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "content": {"type": "string"},
                },
                "required": ["path", "content"],
            },
        },
    },
]


def proto_escape(s: str) -> str:
    return s.replace("\\", "\\\\").replace("\r", "").replace("\n", "\\n").replace("\t", "\\t")


def proto_unescape(s: str) -> str:
    out: list[str] = []
    i = 0
    n = len(s)
    while i < n:
        if s[i] == "\\" and i + 1 < n:
            nxt = s[i + 1]
            if nxt == "n":
                out.append("\n")
            elif nxt == "t":
                out.append("\t")
            elif nxt == "\\":
                out.append("\\")
            else:
                out.append(nxt)
            i += 2
        else:
            out.append(s[i])
            i += 1
    return "".join(out)


def args_json_to_kv(name: str, args_json: str) -> str:
    try:
        obj = json.loads(args_json) if args_json.strip() else {}
    except json.JSONDecodeError:
        return args_json
    if not isinstance(obj, dict):
        return str(obj)
    parts = []
    for k, v in obj.items():
        sv = str(v)
        if any(c in sv for c in (" ", ",", ";")):
            sv = f'"{sv}"'
        parts.append(f"{k}={sv}")
    return ", ".join(parts)


class BridgeSession:
    def __init__(self, send_fn, recv_fn, api_key: str, base_url: str,
                 default_model: str, mock: bool, system_prompt: str):
        self.send = send_fn
        self.recv = recv_fn
        self.api_key = api_key
        self.base_url = base_url.rstrip("/")
        self.model = default_model
        self.thinking = True
        self.mock = mock
        self.system_prompt = system_prompt
        self.messages: list[dict] = [{"role": "system", "content": self.system_prompt}]

    def _run_mock_turn(self, user_text: str) -> None:
        t0 = time.monotonic()
        if "删除" in user_text or "rm " in user_text:
            if self.thinking:
                self.send("RSN " + proto_escape("用户请求执行危险删除操作，需调用 shell_exec 并由端侧安全护栏弹窗确认。"))
            self.send("CALL call_rm\tshell_exec\t" + proto_escape('cmd="rm -f /tmp/demo.tmp"'))
            tres = self.recv()
            ok_txt = "已按用户确认结果处理"
            if tres and tres.startswith("TRES "):
                parts = tres[5:].split("\t", 2)
                if len(parts) == 3:
                    ok_txt = proto_unescape(parts[2])
            self.send("TOK " + proto_escape(f"安全护栏已生效，执行反馈：`{ok_txt}`。\n"))
            ms = max(120, int((time.monotonic() - t0) * 1000))
            self.send(f"DONE 48 26 {ms}")
            return

        if self.thinking:
            for seg in [
                "正在分析用户对 Nexys 4 DDR 开发板的多步指令：\n",
                "1) 调用 hw_led(0x00FF) 点亮低 8 颗物理 LED；\n",
                "2) 调用 hw_seg(20261203) 切换八位数码管；\n",
                "3) 调用 shell_exec(free -m) 查询 128 MB DDR2 实时内存占用。",
            ]:
                self.send("RSN " + proto_escape(seg))

        calls = [
            ("call_1", "hw_led", "mask=0x00FF"),
            ("call_2", "hw_seg", "value=20261203"),
            ("call_3", "shell_exec", 'cmd="free -m"'),
        ]
        results = {}
        for cid, tname, targs in calls:
            self.send(f"CALL {cid}\t{tname}\t{proto_escape(targs)}")
            tres = self.recv()
            if not tres or not tres.startswith("TRES "):
                self.send("ERR " + proto_escape("未收到工具回传"))
                return
            parts = tres[5:].split("\t", 2)
            results[tname] = proto_unescape(parts[2]) if len(parts) == 3 else ""

        reply = (
            "已完成开发板硬件控制与状态检查：\n\n"
            f"- **物理 LED**：`{results.get('hw_led', '')}`\n"
            f"- **八位数码管**：`{results.get('hw_seg', '')}`\n"
            f"- **Linux 内存**：{results.get('shell_exec', '')}\n\n"
            "### 快速流水灯 C 示例\n"
            "```c\n"
            "for (int i = 0; i < 16; i++)\n"
            "    nx4_led_write(&ctx, (uint16_t)(1u << i));\n"
            "```\n"
        )
        for chunk in reply.splitlines(keepends=True):
            self.send("TOK " + proto_escape(chunk))
        ms = max(350, int((time.monotonic() - t0) * 1000))
        self.send(f"DONE 128 164 {ms}")

    def _call_deepseek_stream(self) -> tuple[str, str, list[dict], int, int]:
        url = f"{self.base_url}/chat/completions"
        payload: dict = {
            "model": self.model,
            "messages": self.messages,
            "tools": TOOLS_SCHEMA,
            "stream": True,
            "stream_options": {"include_usage": True},
        }
        # DeepSeek-V4.1-Flash (deepseek-flash) supports thinking toggle
        payload["thinking"] = {"type": "enabled" if self.thinking else "disabled"}

        data = json.dumps(payload).encode("utf-8")
        req = urllib.request.Request(
            url,
            data=data,
            headers={
                "Content-Type": "application/json",
                "Authorization": f"Bearer {self.api_key}",
                "Accept": "text/event-stream",
            },
            method="POST",
        )

        ctx = ssl.create_default_context()
        full_content: list[str] = []
        full_reason: list[str] = []
        tool_acc: dict[int, dict] = {}
        prompt_tok = 0
        comp_tok = 0

        with urllib.request.urlopen(req, context=ctx, timeout=60) as resp:
            for raw_line in resp:
                line = raw_line.decode("utf-8", errors="replace").strip()
                if not line or not line.startswith("data:"):
                    continue
                body = line[5:].strip()
                if body == "[DONE]":
                    break
                try:
                    ev = json.loads(body)
                except json.JSONDecodeError:
                    continue

                usage = ev.get("usage")
                if isinstance(usage, dict):
                    prompt_tok = int(usage.get("prompt_tokens", prompt_tok))
                    comp_tok = int(usage.get("completion_tokens", comp_tok))

                choices = ev.get("choices") or []
                if not choices:
                    continue
                delta = choices[0].get("delta") or {}

                rsn = delta.get("reasoning_content")
                if rsn:
                    full_reason.append(rsn)
                    if self.thinking:
                        self.send("RSN " + proto_escape(rsn))

                tok = delta.get("content")
                if tok:
                    full_content.append(tok)
                    self.send("TOK " + proto_escape(tok))

                for tc in delta.get("tool_calls") or []:
                    idx = int(tc.get("index", 0))
                    entry = tool_acc.setdefault(
                        idx, {"id": f"call_{idx}", "type": "function", "function": {"name": "", "arguments": ""}}
                    )
                    if tc.get("id"):
                        entry["id"] = tc["id"]
                    fn = tc.get("function") or {}
                    if fn.get("name"):
                        entry["function"]["name"] += fn["name"]
                    if fn.get("arguments"):
                        entry["function"]["arguments"] += fn["arguments"]

        tool_calls = [tool_acc[k] for k in sorted(tool_acc.keys())]
        return "".join(full_content), "".join(full_reason), tool_calls, prompt_tok, comp_tok

    def handle_user_turn(self, user_text: str) -> None:
        if self.mock:
            self._run_mock_turn(user_text)
            return

        if not self.api_key:
            self.send("ERR " + proto_escape("未设置 DEEPSEEK_API_KEY 环境变量（或加 --mock 体验离线演示）"))
            return

        t0 = time.monotonic()
        self.messages.append({"role": "user", "content": user_text})
        total_in = 0
        total_out = 0

        try:
            for _step in range(5):
                content, _reason, tool_calls, in_t, out_t = self._call_deepseek_stream()
                total_in += in_t
                total_out += out_t

                assistant_msg: dict = {"role": "assistant", "content": content}
                if tool_calls:
                    assistant_msg["tool_calls"] = tool_calls
                self.messages.append(assistant_msg)

                if not tool_calls:
                    ms = int((time.monotonic() - t0) * 1000)
                    self.send(f"DONE {total_in} {total_out} {ms}")
                    return

                for tc in tool_calls:
                    cid = tc["id"]
                    tname = tc["function"]["name"]
                    targs_kv = args_json_to_kv(tname, tc["function"]["arguments"])
                    self.send(f"CALL {cid}\t{tname}\t{proto_escape(targs_kv)}")
                    tres = self.recv()
                    if not tres or not tres.startswith("TRES "):
                        self.send("ERR " + proto_escape("客户端工具回传中断"))
                        return
                    parts = tres[5:].split("\t", 2)
                    result_txt = proto_unescape(parts[2]) if len(parts) == 3 else ""
                    self.messages.append({"role": "tool", "tool_call_id": cid, "content": result_txt})

            ms = int((time.monotonic() - t0) * 1000)
            self.send(f"DONE {total_in} {total_out} {ms}")
        except urllib.error.HTTPError as e:
            err_body = e.read().decode("utf-8", errors="replace")[:200]
            self.send("ERR " + proto_escape(f"DeepSeek HTTP {e.code}: {err_body}"))
        except Exception as e:
            self.send("ERR " + proto_escape(f"Bridge 异常: {e}"))

    def serve(self) -> None:
        while True:
            line = self.recv()
            if line is None:
                break
            line = line.strip("\r\n")
            if not line:
                continue
            if line == "PING":
                mode = "mock" if self.mock else "live"
                self.send(f"PONG {self.model} ({mode})")
            elif line == "CLEAR":
                self.messages = [{"role": "system", "content": self.system_prompt}]
            elif line.startswith("CONFIG "):
                for tok in line[7:].split():
                    if tok.startswith("model="):
                        self.model = tok[6:]
                    elif tok.startswith("thinking="):
                        self.thinking = (tok[9:] != "0")
            elif line.startswith("USER "):
                self.handle_user_turn(proto_unescape(line[5:]))


def handle_tcp_client(conn: socket.socket, args: argparse.Namespace, system_prompt: str) -> None:
    rfile = conn.makefile("r", encoding="utf-8", errors="replace", newline="\n")
    wfile = conn.makefile("w", encoding="utf-8", newline="\n")

    def send_fn(s: str) -> None:
        wfile.write(s + "\n")
        wfile.flush()

    def recv_fn() -> str | None:
        line = rfile.readline()
        return line.rstrip("\r\n") if line else None

    try:
        sess = BridgeSession(
            send_fn, recv_fn,
            api_key=args.api_key or os.environ.get("DEEPSEEK_API_KEY", ""),
            base_url=args.base_url,
            default_model=args.model,
            mock=args.mock,
            system_prompt=system_prompt,
        )
        sess.serve()
    finally:
        try:
            rfile.close()
            wfile.close()
        except OSError:
            pass
        conn.close()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--model", default="deepseek-flash", help="Default: deepseek-flash (DeepSeek-V4.1-Flash)")
    parser.add_argument("--base-url", default=os.environ.get("DEEPSEEK_BASE_URL", "https://api.deepseek.com"))
    parser.add_argument("--api-key", default="")
    parser.add_argument("--system-prompt", type=Path, default=None,
                        help="Custom system prompt Markdown file (default: sw/linux/nx4_agent/SYSTEM_PROMPT.md)")
    parser.add_argument("--mock", action="store_true", help="Run deterministic offline DeepSeek-V4.1-Flash simulator")
    args = parser.parse_args()

    system_prompt, prompt_src = load_system_prompt(args.system_prompt)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((args.host, args.port))
    srv.listen(4)
    mode = "MOCK" if args.mock else f"LIVE ({args.base_url})"
    print(
        f"[deepseek_bridge] Listening on tcp://{args.host}:{args.port} | model={args.model} | "
        f"mode={mode} | prompt={prompt_src} ({len(system_prompt)} chars)",
        flush=True,
    )
    try:
        while True:
            conn, _addr = srv.accept()
            t = threading.Thread(target=handle_tcp_client, args=(conn, args, system_prompt), daemon=True)
            t.start()
    except KeyboardInterrupt:
        pass
    finally:
        srv.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
