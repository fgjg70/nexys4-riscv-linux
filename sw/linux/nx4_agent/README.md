# `nx4-agent` — Claude Code 风格 Nexys 4 DDR · DeepSeek-V4.1-Flash AI Agent CLI

专为 Nexys 4 DDR（`RV32IMA-Sv32 @ 100 MHz` + `800×600` 中文彩色终端 `nx4_term`）打造的极简零外部依赖纯 C99 AI Agent CLI。同时支持 **主机 GCC 编译** 与 **RV32IMA Linux 静态裸系统调用交叉编译（仅 ~32 KB）**。

## 界面与核心特性

- **Claude Code 风格 TrueColor 终端 UI**：暖珊瑚品牌色（`#D97757`）、小芯章像素吉祥物（Nexo）、无缝圆角卡片（`╭─╮│╰╯`）、柔和思考链竖线导轨（`◆ Thinking` + `│`）、工具调用树卡片（`● HardwareLED(...)` + `⎿ ✓`）、高亮危险命令二次确认弹窗（`⚠ 需要确认执行`）、实时流式 Markdown 与代码框。
- **原生接入 `DeepSeek-V4.1-Flash`（`model: deepseek-flash`）**：支持流式输出、交错思考链（`/think` 开关，工具调用多轮保留 `reasoning_content`）、多轮上下文与原生 Tool Calling。
- **5 个板载硬件与系统工具 + 安全护栏**：
  - `hw_led(mask)`：直接控板载 16 颗 LED（支持 `0x00FF`、`00ff`、`0b...`、16 位二进制串或 `auto` 恢复硬件心跳）
  - `hw_seg(value)`：直接控 8 位七段数码管（支持 8 位十六进制或 `pc` 恢复实时 PC）
  - `hw_read()`：读 LED / 开关 `SW[7:0]` / 五向按键 `BTN[4:0]` / 数码管
  - `shell_exec(cmd)`：只读命令自动放行，修改/高危命令弹窗要求 `[y/N]` 确认
  - `file_write(path, content)`：弹窗确认后写文件（可配合板载 `cc` 编译运行）
- **可自由定制的硬件感知系统提示词**：[SYSTEM_PROMPT.md](SYSTEM_PROMPT.md) 完整注入了本板 RV32IMA 100 MHz 硬件规格与工具规范，`tools/deepseek_bridge.py` 启动时自动加载。
- **统一轻量行帧传输协议（TCP / UART TTY / NS16550A MMIO 三传输合一）**：
  - `tcp://127.0.0.1:8765`：PC 本地联调与自动化测试
  - `/dev/console` 或 `/dev/ttyS*`：今天直接复用板载 FTDI USB-UART（`COM9`）连接 PC `deepseek_bridge.py --serial COM9`
  - `mmio://0x10006000[@115200]`：直连独立 NS16550A MMIO（无需重编 Linux 内核），后续外接 ESP32 仅需更换引脚！

---

## 一、PC 串口 UART 桥接模式（当前即可在实板运行）

### 1. 构建 RV32IMA Linux 静态可执行程序（无需 glibc 交叉链）

```powershell
# 使用已安装的 riscv-none-elf-gcc 直接编译静态 RV32IMA Linux ELF (~32 KB)
powershell -ExecutionPolicy Bypass -File sw/linux/nx4_agent/build_rv32.ps1
```

### 2. 在 PC 端启动 DeepSeek-V4.1-Flash UART 桥接

```powershell
# API Key 读取优先级: --api-key > $env:DEEPSEEK_API_KEY > build/.deepseek.env (已 gitignore)
powershell -ExecutionPolicy Bypass -File tools/start_uart_bridge.ps1 -Port COM9 -Baud 115200

# 或直接运行 Python 桥接脚本:
python -u tools/deepseek_bridge.py --serial COM9 --baud 115200 --uart-chunk 4 --uart-pace-ms 22
```

### 3. 一条指令进入专属 Claude Code 全屏界面（板端 & PC 端）

- **在 Nexys 4 DDR 800×600 中文终端（`nx4_term`）中**：直接输入以下任一命令，即自动切换至 VT100 备用屏专属界面（顶栏同步变为珊瑚色 `✦ Nexys4 Code · deepseek-flash`，输入 `/exit` 一键无损恢复原 Shell 屏幕）：
  ```sh
  nexo      # 或 claude / ai（自动接管 /dev/console 串口并暂停后台串口 Shell，退出自动恢复）
  ```
- **在 PC Windows Terminal / PowerShell 中**：一条命令直接进入专属全屏界面（自动拉起/回收本地 DeepSeek 桥接）：
  ```powershell
  .\tools\nexo.ps1              # 或直接运行 tools\nexo.cmd
  .\tools\nexo.ps1 -Uart        # 启动 PC COM9 串口桥接供实板 nexo 命令直连
  ```

---

## 二、后续切换 ESP32 无线协处理器（只需换引脚，协议与 Agent 零改动）

当前 `JA` 与 `JB` 双 Pmod 由 OV5640 摄像头占用，Nexys 4 DDR 的 **`JC` 与 `JD` Pmod（16 路 3.3V LVCMOS33）完全空闲**。后续接入 ESP32 时：

1. **硬件引脚（推荐 Pmod `JD`）**：
   - `JD1` (`PACKAGE_PIN H4`)：`UART1_RXD` ← ESP32 `TX`（3.3V TTL）
   - `JD2` (`PACKAGE_PIN H1`)：`UART1_TXD` → ESP32 `RX`（3.3V TTL）
   - `JD5`：`GND` 共地
2. **FPGA 侧**：在 `soc_bus.v` / `rv32_soc.v` 例化第二路 `ns16550a` 于 `0x1000_6000`（PLIC IRQ 6），将 `uart1_rx/tx` 约束至上述 `H4/H1`（或直接把原有 UART 引脚改绑至 `JD1/JD2`）。
3. **板端软件切换（仅改一个参数，零重编内核）**：
   ```sh
   export NX4_BRIDGE="mmio://0x10006000@115200"
   ai
   ```
4. **ESP32 固件协议**：与 `tools/deepseek_bridge.py --serial` 逐字节完全一致（`115200 8N1` UTF-8 行帧；独立 MMIO 轮询模式无需限速，`pace=0 ms` 满速传输）：
   - `FPGA -> ESP32`：`PING` | `CONFIG model=... thinking=0|1` | `CLEAR` | `USER <escaped>` | `TRES <id>\t<name>\t<escaped>`
   - `ESP32 -> FPGA`：`PONG ...` | `RSN <delta>` | `TOK <delta>` | `CALL <id>\t<name>\t<args>` | `DONE <in> <out> <ms>` | `ERR <msg>`

---

## 三、自动化测试与 `800×600` 真图视觉预览

```powershell
# 主机端 TCP + Mock 回归测试 (-Wall -Wextra -Werror)
python sw/linux/nx4_agent/test_nx4_agent.py --screenshot agent_800x600_preview.png
```
