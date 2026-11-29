# Nexys 4 DDR RV32IMA C 语言开发套件 (`sw/sdk/`)

本目录同时提供 **板载自托管 C 编程环境** 与 **统一板级 C 外设 SDK**，让 Nexys 4 DDR 既支持 PC 交叉编译大型 POSIX C 程序，也支持脱离 PC、直接在板子上接 VGA 显示器与 USB 键盘写 C 代码并秒级本地编译运行。

---

## 1. 板载自托管 C 编译（`shecc` → `/usr/bin/cc`，无需 PC！）

`sw/linux/build_linux.sh` 已默认自动集成开源自托管 C 编译器 [**`sysprog21/shecc`**](https://github.com/sysprog21/shecc)（将 `ELF_FLAGS` 修正为纯软浮点 `0x0`），生成纯 **`RV32IM` 32 位定长指令**的静态 Linux ELF（零压缩指令 `C`、零硬件浮点、零外部 `as`/`ld`/`libc` 依赖），预装至板载 Linux 的 **`/usr/bin/cc`**（软链接到 `/usr/bin/shecc`），并附带 BusyBox `vi` 与 `/root/examples/` 范例源码。

插上 **VGA 显示器 + USB 键盘**，直接在板载 Linux Shell 执行：

```sh
# 1) 编译并运行入门例程 (Fibonacci + 2000 内素数统计)
cc -o hello /root/examples/hello.c && ./hello

# 2) 板子本地编译并渲染 640x480 RGB565 曼德布洛特分形到 VGA 屏幕!
cc -o mandel /root/examples/vga_mandelbrot.c && ./mandel

# 3) 板子本地编译并读取拨码开关 SW[0..3] 与 5 向按键 BTNC/U/L/R/D + 点亮 LED0
cc -o gpio_probe /root/examples/gpio_probe.c && ./gpio_probe

# 4) 用板载 vi 现场写一段自己的 C 代码并立即运行
vi my_app.c
cc -o my_app my_app.c && ./my_app
```

> **提示（`shecc` 子集说明）**：`shecc` 内置 `printf`/`sprintf`/`fopen`/`fread`/`fwrite`/`malloc`/`free`/`strlen`/`strcmp`/`memcpy`/`memset` 等常用库函数（无需 `#include <stdio.h>`，用 `#ifndef __SHECC__` 包裹即可兼顾 `gcc`），支持 `int`/`short`/`char`/`struct`/`union`/`enum`/指针/数组/多维数组/宏；不支持 `unsigned`/`long`/`float`。如需完整 C11/浮点/大工程优化，请用下方交叉编译工具链。

---

## 2. 统一单头文件硬件外设 SDK（`nx4_soc.h`）

`sw/sdk/nx4_soc.h` 同时支持 **Linux 用户态**（默认，走 `/dev/mem` + `/dev/fb0`）与 **裸机模式**（`#define NX4_BAREMETAL`）：

| 模块 | 核心 API | 说明 |
|---|---|---|
| 初始化 | `nx4_init(&ctx, open_fb)` / `nx4_close(&ctx)` | 一键映射 `0x1000_0000..0x1000_5FFF` 与 `640×480 RGB565` 显存 |
| 29-bit GPIO | `nx4_led_enable()` / `nx4_led_write()` / `nx4_led_release()` / `nx4_sw_read()` / `nx4_btn_read()` | 控制 `LED[15:0]`、读取 `SW[7:0]` 与 5 向按键 `NX4_BTN_C/U/L/R/D` |
| 8 位数码管 | `nx4_seg_set_hex()` / `nx4_seg_set_dec()` / `nx4_seg_auto_pc()` | 十六进制/十进制显示（自动前导零消隐），退出一键恢复实时 `PC` |
| PS/2 键盘 | `nx4_ps2_poll()` / `nx4_ps2_send()` | 裸机或底盘自检直接轮询 `altr,ps2-1.0` 扫描码与发指令 |
| VGA 2D 绘图 | `nx4_rgb565()` / `nx4_fb_clear()` / `nx4_fb_rect()` / `nx4_fb_frame()` / `nx4_fb_line()` / `nx4_fb_text()` | 内置 5×7 点阵字库与任意整数倍缩放文字渲染 |
| 硬件计时 | `nx4_rdcycle64()` / `nx4_rdinstret64()` / `nx4_mtime_us()` | 精准读取硬件周期、退休指令与 1 MHz `CLINT` 微秒时间 |

### 预装交互演示程序：`/usr/bin/nx4_board_demo`

已随 `sw/linux/build_linux.sh` 自动编译安装到板载系统，在 Linux Shell 直接运行：

```sh
nx4_board_demo
```

屏幕将实时绘制 Nexys 4 DDR 硬件仪表盘：`SW[7:0]` 拨码开关、`BTNC/U/L/R/D` 十字方向盘高亮、`LED[15:0]` 交互跑马灯（`BTNL`/`BTNR` 移位、`BTNU` 自动扫描、`BTNC` 镜像拨码开关、`BTND` 退出）与 8 位数码管实时帧计数。

### PC 交叉编译自定义 C 程序

```bash
export CROSS_COMPILE=riscv32-buildroot-linux-gnu-
make -C sw/sdk
# 单独编译任意 C 源码:
${CROSS_COMPILE}gcc -O2 -static -march=rv32ima_zicsr_zifencei -mabi=ilp32 \
  -I sw/sdk -o my_tool my_tool.c
```
