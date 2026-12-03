# `nx4-agent` — Claude Code 风格 Nexys 4 DDR · DeepSeek-V4.1-Flash AI Agent CLI

专为 Nexys 4 DDR（`RV32IMA-Sv32 @ 100 MHz` + `800×600` 中文彩色终端 `nx4_term`）打造的极简零外部依赖纯 C99 AI Agent CLI。

## 界面与核心特性

- **Claude Code 风格 TrueColor 终端 UI**：暖珊瑚品牌色（`#D97757`）、无缝圆角卡片（`╭─╮│╰╯`）、柔和思考链竖线导轨（`◆ Thinking` + `│`）、工具调用树卡片（`● HardwareLED(...)` + `⎿ ✓`）、高亮危险命令二次确认弹窗（`⚠ 需要确认执行`）、实时流式 Markdown 与代码框。
- **原生接入 `DeepSeek-V4.1-Flash`（`model: deepseek-flash`）**：支持流式输出、可开关思考链（`/think`）、多轮上下文与原生 Tool Calling（预留视觉多模态 `image_url` 扩展接口）。
- **5 个板载硬件与系统工具 + 安全护栏**：
  - `hw_led(mask)`：直接控板载 16 颗 LED（支持 `auto` 恢复硬件心跳）
  - `hw_seg(value)`：直接控 8 位七段数码管（支持 `pc` 恢复实时 PC）
  - `hw_read()`：读 LED / 开关 `SW[7:0]` / 五向按键 `BTN[4:0]` / 数码管
  - `shell_exec(cmd)`：只读命令自动放行，修改/高危命令弹窗要求 `[y/N]` 确认
  - `file_write(path, content)`：弹窗确认后写文件（可配合板载 `cc` 编译运行）
- **可自由定制的硬件感知系统提示词**：[SYSTEM_PROMPT.md](SYSTEM_PROMPT.md) 完整注入了本板 RV32IMA 100 MHz 硬件规格、MMIO 地址映射、`LED[15:0]` 位掩码换算、数码管规则、只读安全命令策略及 100×33 屏幕紧凑排版规范，`tools/deepseek_bridge.py` 启动时自动加载（支持 `--system-prompt` 指定自定义文件）。
- **统一轻量行帧传输协议**：今天可通过 `tools/deepseek_bridge.py` 走本地 TCP/串口直连真实 `DeepSeek-V4.1-Flash`，后续接入 ESP32 串口协处理器时协议零改动无缝切无线！

## 快速体验（PC / Linux）

```powershell
# 1. 启动 DeepSeek-V4.1-Flash 桥接（无 API Key 时可加 --mock 本地全流程演示）
$env:DEEPSEEK_API_KEY = "sk-xxxx"
python tools/deepseek_bridge.py --port 8765

# 2. 启动 Claude Code 风格 Agent CLI
./nx4-agent --bridge tcp://127.0.0.1:8765
```

## 自动化测试与 `800×600` 真图视觉预览

```powershell
python sw/linux/nx4_agent/test_nx4_agent.py --screenshot agent_800x600_preview.png
```
