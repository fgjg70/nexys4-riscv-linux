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
import traceback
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
            "description": "控制板载 16 颗物理 LED（LED0 最右 0x0001，LED15 最左 0x8000）。mask 传 0x 开头的 4 位十六进制（如 0x00FF/0xAAAA/0xFFFF/0x0000），或 'auto' 恢复心跳诊断灯。",
            "parameters": {
                "type": "object",
                "properties": {"mask": {"type": "string", "description": "0x0000..0xFFFF 或 auto"}},
                "required": ["mask"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "hw_seg",
            "description": "控制板载 8 位七段数码管显示 8 位十六进制（仅 0-9/A-F，不支持负号与小数点，如 20261208），或 'pc' 恢复实时 CPU PC。",
            "parameters": {
                "type": "object",
                "properties": {"value": {"type": "string", "description": "8 位十六进制（0-9/A-F）或 pc"}},
                "required": ["value"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "hw_read",
            "description": "读取板载 LED[15:0]、8 路拨码 SW[7:0]、5 向按键 BTN[4:0] 与数码管当前状态。",
            "parameters": {"type": "object", "properties": {}},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "shell_exec",
            "description": "在板载 RV32IMA Linux 执行单条命令（<512B，硬超时 45s，输出截断 1024B）。干净单条只读命令（uname/free/uptime/ps/ls/cat/pwd/df/id/echo/head/tail/wc/dmesg/whoami，不含 ; & | > ` $）免弹窗；其余弹 [y/N/s]。严禁调 date 查今天日期（无 RTC）、严禁 find / 或交互程序；后台任务必须加 </dev/null >/dev/null 2>&1 &。",
            "parameters": {
                "type": "object",
                "properties": {"cmd": {"type": "string", "description": "单条 shell 命令（<512B）"}},
                "required": ["cmd"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "file_write",
            "description": "向易失内存盘 /tmp/ 写入脚本或 C 源码（硬上限 4096B，建议 <1200B，必弹 [y/N/s] 确认）。仅在需要写程序/编译运行时调用，不要为了显示文字到屏幕而写文件；C 代码须遵循 nx4cc 纯 32 位整数子集。",
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string", "description": "目标路径，如 /tmp/marquee.c"},
                    "content": {"type": "string", "description": "文件内容（建议 <1200B，上限 4096B）"},
                },
                "required": ["path", "content"],
            },
        },
    },
    # DeepSeek-V4.1-Flash 官方原生服务端内置工具（由 DeepSeek 服务端自动执行联网搜索与网页读取）
    {"type": "deepseek_web_search", "name": "deepseek_web_search"},
    {"type": "deepseek_read_url", "name": "deepseek_read_url"},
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
        if any(c in sv for c in (" ", ",", ";", '"', "\\", "\n", "\t")):
            sv_esc = sv.replace("\\", "\\\\").replace('"', '\\"')
            sv = f'"{sv_esc}"'
        parts.append(f"{k}={sv}")
    return ", ".join(parts)


class BridgeSession:
    def __init__(self, send_fn, recv_fn, api_key: str, base_url: str,
                 default_model: str, mock: bool, system_prompt: str,
                 is_serial: bool = False, check_abort_fn=None):
        self.send = send_fn
        self.recv = recv_fn
        self.api_key = api_key
        self.base_url = base_url.rstrip("/")
        self.model = default_model
        self.thinking = True
        self.mock = mock
        self.system_prompt = system_prompt
        self.is_serial = is_serial
        self.check_abort = check_abort_fn or (lambda: False)
        self._pending: list[str] = []
        self.messages: list[dict] = [{"role": "system", "content": self.system_prompt}]

    def _recv_next(self, timeout: float | None = None) -> str | None:
        if self._pending:
            return self._pending.pop(0)
        try:
            return self.recv(timeout)
        except TypeError:
            return self.recv()

    def _send_terminal(self, frame: str) -> None:
        """Send DONE/ERR reliably over lossy polled UART: resend until ACKD (or client moves on)."""
        if not self.is_serial:
            self.send(frame)
            return
        time.sleep(0.20)
        for attempt in range(5):
            self.send(frame)
            deadline = time.monotonic() + 1.5
            while True:
                rem = max(0.0, deadline - time.monotonic())
                if rem <= 0.0:
                    break
                cand = self._recv_next(timeout=rem)
                if cand is None:
                    break
                if cand == "ACKD":
                    return
                if cand == "ABORT":
                    return
                if cand == "PING" or cand == "CLEAR" or cand.startswith(("CONFIG ", "USER ")):
                    self._pending.insert(0, cand)
                    return
            if attempt < 4:
                print(f"[{time.strftime('%H:%M:%S')}] [deepseek_bridge] no ACKD for {frame[:24]}, resending ({attempt + 2}/5)...",
                      file=sys.stderr, flush=True)

    def _run_mock_turn(self, user_text: str) -> None:
        t0 = time.monotonic()

        def recv_mock_tres() -> str | None:
            for _ in range(4):
                m = self.recv()
                if m is None:
                    return None
                if m.startswith("ACK ") or m == "ACKD":
                    continue
                return m
            return None

        if "删除" in user_text or "rm " in user_text:
            if self.thinking:
                self.send("RSN " + proto_escape("用户请求执行危险删除操作，需调用 shell_exec 并由端侧安全护栏弹窗确认。"))
            self.send("CALL call_rm\tshell_exec\t" + proto_escape('cmd="rm -f /tmp/demo.tmp"'))
            tres = recv_mock_tres()
            ok_txt = "已按用户确认结果处理"
            if tres and tres.startswith("TRES "):
                parts = tres[5:].split("\t", 2)
                if len(parts) == 3:
                    ok_txt = proto_unescape(parts[2])
            self.send("TOK " + proto_escape(f"安全护栏已生效，执行反馈：`{ok_txt}`。\n"))
            ms = max(120, int((time.monotonic() - t0) * 1000))
            self._send_terminal(f"DONE 48 26 {ms}")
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
            tres = recv_mock_tres()
            if not tres or not tres.startswith("TRES "):
                self._send_terminal("ERR " + proto_escape("未收到工具回传"))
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
            "int main() {\n"
            "    for (int i = 0; i < 16; i++) { led_write(1 << i); msleep(80); }\n"
            "    led_auto(); return 0;\n"
            "}\n"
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

        # Coalesce tiny 1-3 byte SSE deltas into ~120B frames in serial mode
        # (cuts "RSN <tok>\n" 5B/token overhead from ~70% down to ~4%!)
        buf_tag = ""
        buf_parts: list[str] = []
        buf_len = 0
        buf_t0 = time.monotonic()
        coalesce_max = 120 if self.is_serial else 0
        coalesce_sec = 0.08
        last_tx = [time.monotonic()]
        ka_stop = threading.Event()

        def flush_buf() -> None:
            nonlocal buf_tag, buf_len, buf_t0
            if not buf_parts:
                return
            esc = proto_escape("".join(buf_parts))
            tag_out = buf_tag
            buf_parts.clear()
            buf_len = 0
            buf_tag = ""
            buf_t0 = time.monotonic()
            self.send(f"{tag_out} {esc}")
            last_tx[0] = time.monotonic()

        def emit_delta(tag: str, text: str) -> None:
            nonlocal buf_tag, buf_len, buf_t0
            if not text:
                return
            if coalesce_max <= 0:
                self.send(f"{tag} " + proto_escape(text))
                last_tx[0] = time.monotonic()
                return
            if buf_tag and buf_tag != tag:
                flush_buf()
            if not buf_tag:
                buf_tag = tag
                buf_t0 = time.monotonic()
            buf_parts.append(text)
            buf_len += len(text.encode("utf-8", errors="ignore"))
            if buf_len >= coalesce_max or (time.monotonic() - buf_t0) >= coalesce_sec or "\n" in text:
                flush_buf()

        ka_thread: threading.Thread | None = None
        if self.is_serial:
            def _keepalive() -> None:
                while not ka_stop.wait(5.0):
                    if time.monotonic() - last_tx[0] >= 25.0:
                        self.send("")
                        last_tx[0] = time.monotonic()
            ka_thread = threading.Thread(target=_keepalive, daemon=True)
            ka_thread.start()

        try:
            with urllib.request.urlopen(req, context=ctx, timeout=180) as resp:
                for raw_line in resp:
                    if self.check_abort():
                        buf_parts.clear()
                        return "", "", [], prompt_tok, comp_tok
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

                    # Surface DeepSeek native server-side search/read_url calls cleanly
                    for stc in delta.get("server_tool_calls") or []:
                        for sc in stc.get("calls") or []:
                            stype = sc.get("type", "")
                            act = sc.get("action") or {}
                            queries = act.get("queries") or []
                            target_url = act.get("url") or ""
                            ts = time.strftime("%H:%M:%S")
                            if stype == "deepseek_web_search" and queries:
                                q_str = ", ".join(str(q) for q in queries[:3])
                                print(f"[{ts}] [DS SERVER SEARCH] {q_str}", flush=True)
                                flush_buf()
                                self.send("STS " + proto_escape("◆ Bridge:联网中"))
                                if self.thinking:
                                    self.send("RSN " + proto_escape(f"\n[DeepSeek 官方搜索] {q_str}\n"))
                                last_tx[0] = time.monotonic()
                            elif stype == "deepseek_read_url" and target_url:
                                print(f"[{ts}] [DS SERVER FETCH ] {target_url}", flush=True)
                                flush_buf()
                                self.send("STS " + proto_escape("◆ Bridge:读网页"))
                                if self.thinking:
                                    self.send("RSN " + proto_escape(f"\n[DeepSeek 官方读网页] {target_url}\n"))
                                last_tx[0] = time.monotonic()

                    rsn = delta.get("reasoning_content")
                    if rsn:
                        full_reason.append(rsn)
                        if self.thinking:
                            emit_delta("RSN", rsn)

                    tok = delta.get("content")
                    if tok:
                        full_content.append(tok)
                        emit_delta("TOK", tok)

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
                flush_buf()
        finally:
            ka_stop.set()
            if ka_thread is not None:
                ka_thread.join(timeout=0.2)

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
        # Per DeepSeek interleaved-thinking spec, clear reasoning_content from older completed turns
        for m in self.messages:
            if m.get("role") == "assistant" and "reasoning_content" in m:
                m.pop("reasoning_content", None)
        turn_base = len(self.messages)
        self.messages.append({"role": "user", "content": user_text})
        total_in = 0
        total_out = 0

        try:
            wire_seq = 0
            for _step in range(16):
                if self.check_abort():
                    self.messages = self.messages[:turn_base]
                    return
                last_err: Exception | None = None
                for _attempt in range(3):
                    try:
                        content, reason, tool_calls, in_t, out_t = self._call_deepseek_stream()
                        last_err = None
                        break
                    except urllib.error.HTTPError:
                        raise
                    except Exception as ex:
                        last_err = ex
                        if _attempt < 2:
                            wait_s = 0.8 if _attempt == 0 else 2.0
                            print(f"[{time.strftime('%H:%M:%S')}] [deepseek_bridge] transient error ({ex}), retry {_attempt + 1}/2 in {wait_s}s...",
                                  file=sys.stderr, flush=True)
                            time.sleep(wait_s)
                if last_err is not None:
                    raise last_err
                if self.check_abort():
                    self.messages = self.messages[:turn_base]
                    return
                total_in += in_t
                total_out += out_t

                assistant_msg: dict = {"role": "assistant", "content": content}
                if reason:
                    assistant_msg["reasoning_content"] = reason
                if tool_calls:
                    assistant_msg["tool_calls"] = tool_calls
                self.messages.append(assistant_msg)

                if not tool_calls:
                    ms = int((time.monotonic() - t0) * 1000)
                    self._send_terminal(f"DONE {total_in} {total_out} {ms}")
                    return

                batch_rejected = False
                for tc in tool_calls:
                    cid = tc["id"]
                    wcid = f"c{wire_seq}"
                    wire_seq += 1
                    tname = tc["function"]["name"]

                    if batch_rejected:
                        self.messages.append({
                            "role": "tool",
                            "tool_call_id": cid,
                            "content": "前序操作已被用户拒绝，本步骤已自动跳过",
                        })
                        continue

                    targs_kv = args_json_to_kv(tname, tc["function"]["arguments"])
                    frame = f"CALL {wcid}\t{tname}\t{proto_escape(targs_kv)}"
                    is_idempotent = tname in ("hw_led", "hw_seg", "hw_read")
                    max_tries = 5 if self.is_serial else 1
                    ack_to = 3.0 if self.is_serial else None
                    exec_to = (12.0 if is_idempotent else 180.0) if self.is_serial else None

                    expected_ack = f"ACK {wcid}"
                    expected_prefix = f"TRES {wcid}\t"
                    tres: str | None = None
                    ack_seen = False
                    for tx_try in range(max_tries):
                        if self.is_serial:
                            time.sleep(0.18)
                        self.send(frame)
                        wait_deadline = None if ack_to is None else (time.monotonic() + ack_to)
                        matched = False
                        while True:
                            rem = None if wait_deadline is None else max(0.0, wait_deadline - time.monotonic())
                            if rem is not None and rem <= 0.0:
                                tres = None
                                break
                            cand = self._recv_next(timeout=rem)
                            if cand is None:
                                tres = None
                                break
                            if cand == "ABORT":
                                self.messages = self.messages[:turn_base]
                                return
                            if cand == "PING" or cand == "CLEAR" or cand.startswith(("CONFIG ", "USER ")):
                                self._pending.insert(0, cand)
                                self.messages = self.messages[:turn_base]
                                return
                            if cand == expected_ack:
                                if not ack_seen:
                                    ack_seen = True
                                    if exec_to is not None:
                                        wait_deadline = time.monotonic() + exec_to
                                continue
                            if cand.startswith("ACK ") or cand == "ACKD":
                                continue
                            if cand.startswith(expected_prefix):
                                tres = cand
                                matched = True
                                break
                            if cand.startswith("TRES "):
                                print(f"[{time.strftime('%H:%M:%S')}] [deepseek_bridge] ignoring stale {cand[:64]} (expect {wcid})",
                                      file=sys.stderr, flush=True)
                                continue
                        if matched or ack_seen:
                            break
                        if self.is_serial and tx_try + 1 < max_tries:
                            print(f"[{time.strftime('%H:%M:%S')}] [deepseek_bridge] no ACK for {wcid} ({tname}), resending ({tx_try + 2}/{max_tries})...",
                                  file=sys.stderr, flush=True)
                            continue
                        break

                    if not tres or not tres.startswith(expected_prefix):
                        self.messages = self.messages[:turn_base]
                        self._send_terminal("ERR " + proto_escape("工具执行等待超时或连接中断，已自动恢复"))
                        return

                    parts = tres[5:].split("\t", 2)
                    result_txt = proto_unescape(parts[2]) if len(parts) == 3 else ""
                    self.messages.append({"role": "tool", "tool_call_id": cid, "content": result_txt})

                    if "用户已中止" in result_txt:
                        self.messages = self.messages[:turn_base]
                        ms = int((time.monotonic() - t0) * 1000)
                        self._send_terminal(f"DONE {total_in} {total_out} {ms}")
                        return
                    if "用户拒绝" in result_txt:
                        batch_rejected = True

            ms = int((time.monotonic() - t0) * 1000)
            self._send_terminal(f"DONE {total_in} {total_out} {ms}")
        except urllib.error.HTTPError as e:
            self.messages = self.messages[:turn_base]
            err_body = e.read().decode("utf-8", errors="replace")[:200]
            self._send_terminal("ERR " + proto_escape(f"DeepSeek HTTP {e.code}: {err_body}"))
        except Exception as e:
            self.messages = self.messages[:turn_base]
            traceback.print_exc(file=sys.stderr)
            self._send_terminal("ERR " + proto_escape(f"Bridge 异常: {e}"))

    def serve(self) -> None:
        while True:
            line = self._recv_next(timeout=None)
            if line is None:
                break
            line = line.strip("\r\n")
            if not line:
                continue
            if line in ("ABORT", "ACKD") or line.startswith("ACK "):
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


def resolve_api_key(cli_key: str) -> str:
    if cli_key:
        return cli_key.strip()
    env_key = os.environ.get("DEEPSEEK_API_KEY", "").strip()
    if env_key:
        return env_key
    root = Path(__file__).resolve().parents[1]
    for cand in (root / "build" / ".deepseek.env", root / "tools" / ".env.local"):
        if cand.is_file():
            for raw in cand.read_text(encoding="utf-8", errors="ignore").splitlines():
                line = raw.strip()
                if line.startswith("DEEPSEEK_API_KEY="):
                    val = line.split("=", 1)[1].strip().strip('"').strip("'")
                    if val:
                        return val
    return ""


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
            api_key=resolve_api_key(args.api_key),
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


PROTO_CLIENT_PREFIXES = ("PING", "CLEAR", "ABORT", "ACKD", "ACK ", "CONFIG ", "USER ", "TRES ")


def serve_serial_bridge(args: argparse.Namespace, system_prompt: str, prompt_src: str) -> int:
    try:
        import serial  # type: ignore
    except ImportError:
        print("[deepseek_bridge] ERROR: pyserial is required for --serial mode (pip install pyserial)", file=sys.stderr)
        return 2

    api_key = resolve_api_key(args.api_key)
    mode = "MOCK" if args.mock else f"LIVE ({args.base_url})"
    chunk_sz = max(1, int(args.uart_chunk))
    pace_s = max(0.0, float(args.uart_pace_ms) / 1000.0)
    verbose = not args.quiet

    print(
        f"[deepseek_bridge] UART bridge on {args.serial} @ {args.baud} 8N1 "
        f"(chunk={chunk_sz}B, pace={args.uart_pace_ms:.1f}ms) | model={args.model} | "
        f"mode={mode} | prompt={prompt_src} ({len(system_prompt)} chars)",
        flush=True,
    )

    with serial.Serial(args.serial, args.baud, timeout=0.1, write_timeout=15) as ser:
        ser.reset_input_buffer()
        rx_buf = bytearray()
        rx_queue: list[str] = []
        abort_state = {"flag": False}
        tx_lock = threading.Lock()

        def _parse_rx_buf() -> None:
            while True:
                nl = rx_buf.find(b"\n")
                if nl < 0:
                    return
                raw = bytes(rx_buf[:nl])
                del rx_buf[:nl + 1]
                line = raw.decode("utf-8", errors="replace").strip("\r")
                if line.startswith("@NX4>"):
                    line = line[5:]
                if not line:
                    continue
                if not (line in ("PING", "CLEAR", "ABORT", "ACKD") or any(line.startswith(p) for p in PROTO_CLIENT_PREFIXES)):
                    if verbose and line.strip():
                        print(f"[{time.strftime('%H:%M:%S')}] [UART noise] {line[:120]}", flush=True)
                    continue
                if verbose:
                    print(f"[{time.strftime('%H:%M:%S')}] [BOARD -> UART] {line[:160]}", flush=True)
                if line == "ABORT":
                    abort_state["flag"] = True
                rx_queue.append(line)

        def _poll_nonblock() -> None:
            avail = ser.in_waiting
            if avail > 0:
                chunk = ser.read(avail)
                if chunk:
                    rx_buf.extend(chunk)
                    _parse_rx_buf()

        def check_abort_fn() -> bool:
            _poll_nonblock()
            return abort_state["flag"]

        def send_fn(s: str) -> None:
            if not s:
                with tx_lock:
                    ser.write(b"\n")
                    ser.flush()
                return
            tag = s.split(" ", 1)[0]
            if tag in ("RSN", "TOK") and check_abort_fn():
                return
            if verbose and tag in ("PONG", "CALL", "DONE", "ERR"):
                print(f"[{time.strftime('%H:%M:%S')}] [UART -> BOARD] {s[:160]}", flush=True)
            # Prefix control frames with leading \n to flush any partial noise on polled hvc0
            prefix = "\n" if tag in ("CALL", "DONE", "ERR") else ""
            payload = (prefix + s + "\n").encode("utf-8")
            with tx_lock:
                if pace_s <= 0.0:
                    ser.write(payload)
                    ser.flush()
                    return
                for off in range(0, len(payload), chunk_sz):
                    if tag in ("RSN", "TOK") and check_abort_fn():
                        return
                    ser.write(payload[off:off + chunk_sz])
                    ser.flush()
                    dl = time.perf_counter() + pace_s
                    while time.perf_counter() < dl:
                        pass

        def recv_fn(timeout: float | None = None) -> str | None:
            deadline = None if timeout is None else (time.monotonic() + timeout)
            while True:
                if rx_queue:
                    line = rx_queue.pop(0)
                    if line == "ABORT":
                        abort_state["flag"] = False
                    elif line.startswith("USER "):
                        abort_state["flag"] = False
                    return line
                if deadline is not None and time.monotonic() >= deadline:
                    return None
                chunk = ser.read(256)
                if chunk:
                    rx_buf.extend(chunk)
                    _parse_rx_buf()

        sess = BridgeSession(
            send_fn, recv_fn,
            api_key=api_key,
            base_url=args.base_url,
            default_model=args.model,
            mock=args.mock,
            system_prompt=system_prompt,
            is_serial=True,
            check_abort_fn=check_abort_fn,
        )
        try:
            sess.serve()
        except KeyboardInterrupt:
            pass
    return 0


def main() -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--serial", default="", help="Serial/UART port for FPGA board bridge (e.g. COM9 or /dev/ttyUSB0)")
    parser.add_argument("--baud", type=int, default=115200, help="UART baud rate (default: 115200)")
    parser.add_argument("--uart-chunk", type=int, default=4,
                        help="Max bytes per UART TX burst (default: 4, MD5-verified lossless for 16B polled hvc0 FIFO)")
    parser.add_argument("--uart-pace-ms", type=float, default=22.0,
                        help="Inter-chunk pacing delay in ms (default: 22ms = ~179B/s raw, ~480B/s w/ coalescing; 0 for ESP32 UART1)")
    parser.add_argument("--model", default="deepseek-flash", help="Default: deepseek-flash (DeepSeek-V4.1-Flash)")
    parser.add_argument("--base-url", default=os.environ.get("DEEPSEEK_BASE_URL", "https://api.deepseek.com"))
    parser.add_argument("--api-key", default="")
    parser.add_argument("--system-prompt", type=Path, default=None,
                        help="Custom system prompt Markdown file (default: sw/linux/nx4_agent/SYSTEM_PROMPT.md)")
    parser.add_argument("--mock", action="store_true", help="Run deterministic offline DeepSeek-V4.1-Flash simulator")
    parser.add_argument("--quiet", action="store_true", help="Suppress per-line UART bridge logs")
    args = parser.parse_args()

    system_prompt, prompt_src = load_system_prompt(args.system_prompt)
    if args.serial:
        return serve_serial_bridge(args, system_prompt, prompt_src)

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
