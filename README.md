# Nexys 4 DDR · RISC-V Linux + VGA + Pmod OV5640 SoC

> **2026-12-02 同步**：已合入协作者 `c3fba82` 的 CPU 修复与差分测试，以及本地 VGA DDR 读取流水化修复。已实板验证的 **80 MHz 历史版本**（位流、SPIx4 镜像、完整构建输入、签核和测试记录）见 [发布目录](releases/2026-12-02-vgapipeline-80mhz/README.md)。该归档与合并后的主线源码分别记录验证范围。

> **实板固化与自动启动**：上述 80 MHz 归档配置已写入板卡 Flash，并通过完整回读和 Flash 重载验证。随后备份并更新 SD 引导区，继续使用原 Linux 6.19.5，增加终端自启动；真实断电启动已通过，用户确认终端自动出现、画面稳定、Backspace 正常。保持 SD 插卡即可，无需电脑上传系统。见 [SD 开机自动终端说明](fpga_nexys_a7/linux_integration/SD开机自动终端说明.md) 和 [Flash 固化与恢复说明](fpga_nexys_a7/linux_integration/Flash固化与恢复说明.md)。

> **目标平台**：Digilent **Nexys 4 DDR**（Artix-7 `xc7a100tcsg324-1`，128 MB DDR2 `MT47H64M16HR-25E`，100 MHz 主时钟 `E3`）
> **外设组合**：板载 12-bit VGA（640×480@60 Hz RGB444）+ **USB-HID → PS/2 键盘（`altr,ps2-1.0`）**+ **8 位七段数码管硬件监视器** + **5 向按键 / 8 拨码 / 16 LED（29-bit `gpio-mmio`）** + 双 Pmod（`JA + JB`）OV5640 摄像头 + USB-UART（NS16550A）+ microSD（SPI Mode 0）+ 128 MB DDR2（MIG 7 Series）
> **代码规范**：**主线工程（`rtl/`、`fpga/`、`sim/`）100% 纯 Verilog-2001/2005（`.v` + `.vh`）**，零 `.sv` 文件、零 SystemVerilog 语法；回归脚本与 Vivado 综合严格不传 `-sv`/`--sv`（`fpga_nexys_a7/` 为协作者独立参考移植目录）。
> **核心策略**：**单发射高主频 RV32IMA 核**（含可选 `DIV_RADIX4` 基-4 除法宏），已完成 **路线 A（nommu Linux）→ 路线 B（M/S/U + Sv32 MMU + OpenSBI/标准 Linux 引导栈）** 全链路纯 Verilog 硬件与固件闭环。

---

## 目录结构

```text
digital/
├── rtl/
│   ├── common/       # 纯 Verilog 跨时钟域基础件（async_fifo.v 格雷码双时钟异步 FIFO）
│   ├── cpu/          # 单发射五级流水线 RV32IMA 核（M/S/U 特权级 + S-CSR/委托 + SRET/SFENCE.VMA）
│   ├── soc/          # Sv32 MMU（sv32_mmu.v）、8 KB 2路 VIPT icache/dcache (+256 B 物理标签 L0D)、soc_bus、bootrom、mig_ddr2_bridge、rv32_soc
│   ├── periph/       # 标准 SiFive clint.v、plic.v（Context 0 M-mode + Context 1 S-mode）、NS16550A uart_16550.v、双视图 sifive,spi0 spi_master.v、29-bit brcm,bcm6345-gpio gpio_mmio.v、altr,ps2-1.0 双向键盘 ps2_kbd.v、8 位数码管 seven_seg.v
│   ├── video/        # 640×480@60Hz 12-bit RGB444 VGA 控制器（vga_ctrl.v）+ 75 MHz MIG Read DMA 行异步 FIFO（vga_dma.v）
│   └── camera/       # JA+JB Pmod OV5640 16-bit SCCB（ov5640_sccb.v）+ 异步采集（ov5640_capture.v）+ 75 MHz MIG 双缓冲 Write DMA（cam_dma.v）
├── fpga/
│   └── nexys4_ddr/   # 实板顶层 top_nexys4_ddr.v、nexys4_ddr.xdc、官方 mig.prj、build_project.tcl（支持 bist/linux 双 ROM）、synth_ooc.tcl
├── sim/              # 严格纯 Verilog 回归测试台（32/32 双模式：含 tb_soc_priv_s / tb_soc_sv32 / tb_soc_pipe_hazards / tb_bootrom_linux / tb_linux_soc / tb_periph_stage2 + 逐指令黄金比对测试台 tb_difftest.v）+ verilator/ 高速交互仿真平台（含 --fb-dump 截图）
├── sw/
│   ├── bench/        # 周期精确 RV32IMA 硬件基准（build_bench.py, 零 GCC）+ 板载 Linux 综合跑分工具（nx4_bench.c -> /usr/bin/nx4_bench）
│   ├── board_bist/   # 实板硬件上电自检 BootROM（board_bist.hex）
│   ├── bootrom_linux/# 16 KB Linux 启动加载器（v2.2：sifive,spi0 8B FIFO 突发 + MBR/LBA1 回退 + VGA FB 自动使能 + USB-UART NX4U + send_uart.py）
│   ├── linux/        # 标准 Sv32 / nommu 设备树（含 sifive,spi0 + simple-framebuffer + gpio-mmio + altr,ps2-1.0）、Linux defconfig、OV5640 预览/拍照工具（ov5640_demo.c）、MBR+LBA1 SD 打包器与一键构建脚本（集成板载自托管 C 编译器 shecc）
│   ├── sdk/          # 统一板级 C 硬件外设 SDK（nx4_soc.h 支持 Linux/裸机双模）、VGA+GPIO+数码管交互仪表盘（nx4_board_demo.c）与板载自托管 C 范例（examples/）
│   └── soc_test/     # 统一主存 SoC 端到端 C 验证固件
├── tools/            # 回归脚本（verify.py）、独立 RV32IMA-Sv32 黄金参考模型与随机压力模糊比对器（difftest.py）、汇编器（asm.py，支持 S-CSR/sret/sfence.vma）、ELF/HEX 转换工具
└── docs/             # 架构规划与实测记录（ARCHITECTURE.md）、五轮优化签核（AUDIT_OPTIMIZATION.md）与迁移溯源（MIGRATION-NOTES.md）
```

---

## Vivado 2023.2 布局布线实测（`xc7a100tcsg324-1`，含完整 M/S/U + Sv32 MMU）

| 指标 | 实测占用 / 结果（Phase D+C：M/S/U + Sv32 MMU + 100 MHz + Linux BootROM） | 占比 / 裕量与对比 |
|---|---|---|
| **特权级与 MMU** | **M/S/U 三态 + `medeleg`/`mideleg` + S-CSR + PLIC Context 1**；**Sv32 MMU**（双侧 1 项微 TLB + 8 项全相联主 TLB，支持 4 KB/4 MB 巨页 + D-Cache 脏行一致性硬件 PTW + `SFENCE.VMA` + 物理标签 VIPT I$/D$/L0D） | `tb_linux_soc` (`soc_test.hex`) 保持 **`85,497` 周期（0 Bare-mode IPC 退化）**；`tb_soc_priv_s` `3,351` 周期、`tb_soc_sv32` `33,980` 周期全通过 |
| **OOC `rv32_soc` 资源** | **`10,007` LUT**（含 602 LUTRAM，**含 PS/2 + 8 位数码管 + 29-bit GPIO + 默认流水化 `DIV_RADIX4`**）/ **`5,882` FF（0 Latch）** / **`9.0` BRAM Tile** / **`4` DSP48E1**；独立 OOC：**`vga_dma`** `228 LUT / 246 FF / 2.0 BRAM`，**`cam_dma`** `135 LUT / 375 FF / 2.0 BRAM` | LUT **15.78%** / FF **4.64%** / BRAM **6.67%** / DSP **1.67%**；PS/2 FIFO 推断分布式 LUTRAM，整套桌面外设仅增 `+334 LUT` |
| **全芯片完整 Linux 比特流 (`top_nexys4_ddr`)** | 含真实 `clk_wiz_0` + `mig_7series_0` (128 MB DDR2) + Sv32 MMU + **默认 `DIV_RADIX4`** + 8-bit Epoch BTB + `sifive,spi0` + VGA Read DMA + OV5640 双缓冲 Write DMA + **29-bit `gpio_mmio` + USB-HID PS/2 (`altr,ps2-1.0`) + 8 位数码管** + `bootrom_linux.hex` v2.2 + **5 项 Linux 引导流水线/CSR/LSU 精确性加固**：**`13,426` LUT (21.18%) / `10,127` FF (7.99%, 0 Latch) / `17.5` BRAM (12.96%) / `4` DSP (1.67%) / `135/135` Fixed IOB** | **100 MHz 全路径收敛**：**`WNS = +0.005 ns` (`clk_100m` 100.05 MHz, `0 / 34,341` Setup 违例), `WHS = +0.035 ns` (`0 / 34,340` Hold 违例), `WPWS = +0.264 ns` (`0 / 11,788`), `0 DRC Errors`**, 已签核压缩 `.bit` (1.43 MiB) + QSPI `SPIx4` `.bin` |
| **RTL 周期精确硬件基准 (`sw/bench/`)** | 真实 `rv32_soc` (`tb_linux_soc`, `ram_lat=4`, 100 MHz, 4/4 黄金校验和自证)：**`SHELLSORT_64` `0.846 IPC` (84.6 MIPS)**、**`CRC32_MEMCPY` `0.797 IPC` (79.7 MIPS)**、**`MATMUL_12x12` `0.654 IPC` (65.4 MIPS)**、**`DIV_REM_128`** 流水化 `DIV_RADIX4` **`1.55×` 提速** (`20,149 -> 12,981` 周期，`-35.6%`) | 非除法综合 **`0.736 IPC` (`73.6 MIPS @ 100 MHz`)**；另附 `/usr/bin/nx4_bench` 实测板载 DDR2 / 32 GB SD / `/dev/fb0` FPS；见 [sw/bench/README.md](sw/bench/README.md) |
| **Linux 独立桌面、存储、显存与摄像头栈** | 16 KB `bootrom_linux.hex` v2.2 + Sv32/nommu DTS（`/dev/mmcblk0` + `/dev/fb0` + **`altr,ps2-1.0`/`atkbd`/`/dev/tty1` 独立 VGA+USB 键盘主机** + 29-bit `/dev/gpiochip0`）+ **`ov5640_demo`** + **`nx4_bench`** + Verilator 交互平台 | `tb_bootrom_linux` 端到端引导与 `tb_periph_stage2` **10 项外设**（含 PS/2 双向收发/奇校验/IRQ/NACK + 8 位数码管 + 29 路 GPIO + 四时钟域 OV5640→DDR2→VGA 实时预览）全通过；见 [sw/linux/README.md](sw/linux/README.md) |

---

## 统一地址映射与中断分配

| 地址区间 | 设备 | PLIC Source | 说明 |
|---|---|---|---|
| `0x0000_1000 .. 0x0000_4FFF` | `bootrom` (16 KB) | — | 只读启动 ROM（支持 `board_bist.hex` / `bootrom_linux.hex` 切换，写触发 Store Access Fault） |
| `0x0200_0000 .. 0x0200_FFFF` | `clint` | — | 标准 SiFive `msip` / `mtimecmp` / `mtime` |
| `0x0C00_0000 .. 0x0C3F_FFFF` | `plic` | — | 标准 RISC-V PLIC（7 路中断源，**Context 0 M-mode + Context 1 S-mode**） |
| `0x1000_0000 .. 0x1000_0FFF` | `uart_16550` | **Source 1** | 标准 NS16550A（兼容 Linux 8250 驱动） |
| `0x1000_1000 .. 0x1000_1FFF` | `spi_master` | **Source 2** | 双视图 microSD SPI 主控制器：`+0x000` 兼容视图/卡检测，`+0x100` 标准 **`sifive,spi0`**（8B TX/RX FIFO，Mode 0..3，Linux `/dev/mmcblk0`） |
| `0x1000_2000 .. 0x1000_2FFF` | `vga_ctrl` | **Source 3** | VESA 640×480@60Hz 12-bit VGA（彩条自检 + 75 MHz MIG Read DMA 帧缓冲 `0x87F0_0000` -> Linux `/dev/fb0`） |
| `0x1000_3000 .. 0x1000_3FFF` | `ov5640_capture` | **Source 4** | 16-bit SCCB (`0x3C`) + `cam_pclk` → 75 MHz MIG 128-bit 双缓冲 Write DMA（`0x87E0_0000`/`0x87F0_0000`，支持零 CPU 预览与 `ONESHOT` 拍照） |
| `0x1000_4000 .. 0x1000_4FFF` | `gpio_mmio` + `seven_seg` | — | 标准 **`brcm,bcm6345-gpio`** 29-bit 板载 GPIO（`LED[15:0]` + `SW[7:0]` + `BTN[4:0]` -> Linux `/dev/gpiochip0`）；`+0x0C/+0x10` 控制 8 位数码管（默认实时显示 `PC`） |
| `0x1000_5000 .. 0x1000_5FFF` | `ps2_kbd` | **Source 5** | 双向 USB-HID → PS/2 键盘控制器（100% 兼容主线 **`altr,ps2-1.0`** / `altera_ps2.c` + `atkbd` + `fbcon`，插 USB 键盘+VGA 即可独立桌面运行 Linux） |
| `0x8000_0000 .. 0x87FF_FFFF` | **128 MB DDR2** | — | 统一主存（`0x8000_0000..0x87DF_FFFF` 可缓存 + 顶端 `0x87E0_0000..0x87FF_FFFF` 2 MiB 非缓存 DMA/VGA 帧缓冲） |

---

## 快速验证与构建

1. **严格纯 Verilog 全量仿真回归 & 硬件基准跑分**（**32/32**：`default(radix-2)` 16/16 + `DIV_RADIX4` 16/16，不传 `-sv`/`--sv`）：

```powershell
python tools/verify.py
python tools/verify.py --all-modes
python tools/difftest.py --all
python sw/bench/build_bench.py --run
```

2. **生成 Linux BootROM 镜像与打包 microSD / 串口下载 Linux**：

```powershell
# 重新生成 16 KB Linux BootROM (sw/bootrom_linux/bootrom_linux.hex)
python sw/bootrom_linux/build.py

# 打包 OpenSBI fw_payload.bin (+ 可选 ext4 根文件系统与 swap) 为标准 MBR+LBA1 microSD 镜像
python sw/linux/mk_sd_image.py fw_payload.bin --rootfs rootfs.ext4 --swap-mb 256 -o sd_linux.img
# 或使用 Verilator 在 Linux/WSL2 上高速交互预演启动 (详见 sim/verilator/README.md)
# make -C sim/verilator run SD=build_linux_rv32/sd_linux.img

# 或经 USB-UART 免拔卡直接下载到板载 DDR2 启动（详见 sw/linux/README.md）
python sw/bootrom_linux/send_uart.py COM5 fw_payload.bin
```

3. **一键生成 Vivado Nexys 4 DDR 完整工程 / 比特流**（第 3 参数可选 `bist` 上电自检 BootROM 或 `linux` Linux BootROM）：

```powershell
# 生成 Linux BootROM 完整工程与 100 MHz 比特流 (.bit) + QSPI SPIx4 (.bin)
vivado -mode batch -source fpga/nexys4_ddr/build_project.tcl -tclargs build_vivado bitstream linux

# 生成硬件上电自检 (board_bist.hex) 比特流
vivado -mode batch -source fpga/nexys4_ddr/build_project.tcl -tclargs build_vivado bitstream bist
```

详细架构、JA+JB OV5640 引脚表与分阶段路线见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)，五轮优化与 Sv32 100 MHz 时序签核记录见 [docs/AUDIT_OPTIMIZATION.md](docs/AUDIT_OPTIMIZATION.md)，Linux 编译引导说明见 [sw/linux/README.md](sw/linux/README.md)，迁移溯源见 [docs/MIGRATION-NOTES.md](docs/MIGRATION-NOTES.md)。
