# 系统架构与演进路线（Nexys 4 DDR）

> 语言约束：**主线工程（`rtl/`、`fpga/`、`sim/`）100% 纯 Verilog-2001/2005（`.v` + `.vh`）**，杜绝 SystemVerilog 语法，确保 Vivado / ModelSim / Icarus / Verilator 跨工具无障碍编译与综合（`fpga_nexys_a7/` 为协作者独立参考移植目录）。

---

## 1. 目标硬件平台

| 资源 | 规格（Digilent Nexys 4 DDR） |
|---|---|
| FPGA | Artix-7 `xc7a100tcsg324-1`（63,400 LUT / 126,800 FF / 135 BRAM36 / 240 DSP48E1） |
| 主时钟 | 100 MHz（`E3`）→ `clk_wiz_0`（VCO=1200 MHz 整数分频）生成 **100 MHz（SoC 主时钟）**、200 MHz（MIG）、25 MHz（VGA）、24 MHz（OV5640 XCLK） |
| 外置主存 | **128 MB DDR2**（`MT47H64M16HR-25E`，Vivado MIG 7 Series 4:1 PHY，`ui_clk = 75 MHz`，经 `mig_ddr2_bridge` 128-bit 双异步 FIFO 与 100 MHz SoC 解耦，支持 CPU + VGA Read DMA + OV5640 Write DMA 3 路仲裁） |
| 显示与人机交互 | 板载 **12-bit VGA**（640×480@60 Hz RGB444，`vga_dma` 直读 DDR2 `/dev/fb0`）+ **USB-HID → PS/2 键盘**（`F4`/`B2`，`altr,ps2-1.0`）+ **8 位七段数码管** + **29-bit GPIO**（16 LED + 8 SW + 5 向按键，`brcm,bcm6345-gpio`） |
| 摄像头接口 | **Pmod AF-OV5640-U1.0** 接 **`JA + JB`**（24 MHz `XCLK`，16-bit SCCB `0x3C`，`cam_pclk` 130-bit SOF/EOF 格雷码 `async_fifo` 双缓冲 Write DMA） |
| 串口与存储 | USB-UART（FT2232HQ，`C4`/`D4`）、microSD 卡槽（双视图 `sifive,spi0` 8B FIFO：`E2`/`A1`/`B1`/`C1`/`C2`/`D2`） |

---

## 2. 双 Pmod (`JA + JB`) AF-OV5640-U1.0 实板对齐引脚分配

> 引脚严格对齐协作者实板采通线序与 `fpga/nexys4_ddr/nexys4_ddr.xdc`（面对镜头左 `JB` 右 `JA`，双排 Pmod 实测验证）。

| Pmod 脚位 | FPGA 引脚 | 信号 | 说明 |
|---|---|---|---|
| `JA[1]` | `C17` (`PULLUP`) | `CAM_SIOD` | SCCB 开漏双向数据线（SDA） |
| `JA[2]` | `D18` | `CAM_RST_N` | 摄像头硬件复位输出（低有效） |
| `JA[3]` | `E18` | `CAM_HREF` | DVP 行有效输入（高有效） |
| `JA[4]` | `G17` | `CAM_XCLK` | 24 MHz 主时钟输出（`ODDR` 驱动） |
| `JA[7]` | `D17` (`PULLUP`) | `CAM_SIOC` | SCCB 开漏时钟线（SCL） |
| `JA[8]` | `E17` | `CAM_VSYNC` | DVP 帧同步输入（高有效） |
| `JA[9]` | `F18` | `CAM_PWDN` | 摄像头低功耗控制输出 |
| `JA[10]` | `G18` | `CAM_D[7]` | DVP 8-bit 像素数据 bit 7 |
| `JB[1]` | `D14` | `CAM_D[5]` | DVP 8-bit 像素数据 bit 5 |
| `JB[2]` | `F16` | `CAM_D[4]` | DVP 8-bit 像素数据 bit 4 |
| `JB[3]` | `G16` | `CAM_D[3]` | DVP 8-bit 像素数据 bit 3 |
| `JB[4]` | `H14` | `CAM_D[2]` | DVP 8-bit 像素数据 bit 2 |
| `JB[7]` | `E16` | `CAM_D[6]` | DVP 8-bit 像素数据 bit 6 |
| `JB[8]` | `F13` (`CLOCK_DEDICATED_ROUTE FALSE`) | `CAM_PCLK` | DVP 像素时钟输入（非 MRCC 脚，配合 OV5640 手动分频 PCLK） |
| `JB[9]` | `G13` | `CAM_D[0]` | DVP 8-bit 像素数据 bit 0 |
| `JB[10]` | `H16` | `CAM_D[1]` | DVP 8-bit 像素数据 bit 1 |

---

## 3. 为什么坚持「单发射高主频 + 先 A 后 B」

1. **单发射优于顺序双发射**：在 FPGA 布线受限且面向 Linux 访存/分支密集型负载的条件下，单发射核主频更高、面积更小、MMU/Cache 精确异常验证复杂度远低于顺序双发射。
2. **路线 A → 路线 B 防返工约束（已全部在硬件中落地）**：
   - **I/D-Cache 按 4 KB/路（8 KB 2 路 VIPT）+ 256 B 0 拍直写 L0D 设计**：I-Cache 采用 64 组 × 64 B × 2 路（`addr[11:6]` 页内索引 + 21-bit 单级 `RAM64M` `{valid, tag}`），D-Cache 采用 128 组 × 32 B × 2 路（`addr[11:5]` 页内索引，全部严格落在 4 KB 页内偏移内，接入 Sv32 TLB 天然 VIPT 零虚拟别名）；每路 `data_ram` 采用独立无复位块推断为 `RAMB36E1`（I/D 共 4×`RAMB36E1`），L0D 为 64 字单级原生 `RAM64M` 异步读/WB 提交直写，将 Load-Use 从 2 拍砍为 1 拍（`dist=2` 零气泡）；
   - **IF / LSU 统一走多周期握手与精确故障信号**，已在核与 Cache 间无痛接入 Sv32 ITLB/DTLB + 脏行一致性硬件 PTW；
   - **混合 RAM 分支预测套件**：128 项分布式 RAM 全 32-bit Tag Taken-Only BTB（8-bit Epoch 清零）+ **8,192 项单块 `RAMB18E1` 同步 Bimodal BHT**（由 `pc_next` 提前一拍预读、停顿由 `pred_en = rst || !pc_hold_sel` 锁定，零额外延迟且随流水线透传 `pred_ctr` 根除 stall 污染）+ 默认启用 16 项循环 RAS + `flush_all`（接入 `FENCE.I` / `SFENCE.VMA` / `satp` 写）；
   - **RV32A `LR.W`/`SC.W` 规范加固**：`SC.W` 免读相直入写相（失败时不产生冗余总线读且缩短 2 拍），`res_valid` 在 Trap / `MRET` / `SRET` / `SFENCE.VMA` / `satp` 写及同址普通 Store / `AMO*.W` 时清零；
   - **外设严格采用 Linux 主线标准寄存器布局**：CLINT + PLIC（Context 0/1）+ NS16550A + 双视图 `sifive,spi0` microSD + `simple-framebuffer` VGA DMA + `brcm,bcm6345-gpio` 29-bit GPIO + `altr,ps2-1.0` 双向键盘。
3. **默认启用的流水化 `DIV_RADIX4` 基-4 除法器**：16 步高速除法器（`DIV_REM_128` 实测 `1.55×` 提速）已在 `build_project.tcl`、`synth_ooc.tcl`、`sim/verilator/Makefile` 默认启用，并与默认基-2 模式共同通过 **30/30 双模式纯 Verilog 回归**。

---

## 4. Vivado `xc7a100tcsg324-1` 实测与时序演进

| 迭代轮次 | 优化措施 | LUT | FF | BRAM36 Tile | DSP48 | Post-Route `sys_clk` |
|---|---|---|---|---|---|---|
| 首轮基线 | 修复 `icache`/`dcache`/`async_fifo` 独立无复位 BRAM 推断 | 6,304 (9.94%) | 3,908 | 9 (6.67%) | 8 | 54.4 MHz |
| 二轮优化 | `dcache`/`icache` Tag 改分布式 RAM + MEM 拍预计算 `q_hit_r` | 6,340 (10.00%) | 3,949 | 8 (5.93%) | 8 | 56.5 MHz |
| 三轮优化 | `plic.irq_ext` 与 `clint.irq_timer` 增加 1 拍输出寄存器 | 6,342 (10.00%) | 3,951 | 8 (5.93%) | 8 | 67.6 MHz |
| 四轮基线 (`a957b1a`) | 精简 `fwd_wb_data` + 低 2 位 `insn_misalign` + 预计算 `irq_vector` | 6,358 (10.03%) | 3,951 (3.12%) | 8 (5.93%) | 8 (3.33%) | 79.05 MHz |
| 第一轮单模块审计 | 统一 33×33 乘法器（DSP 减半）、ALU/分支共享比较器、16 项循环 RAS、NS16550A `thre_ip`、全 CDC `ASYNC_REG`、`ODDR` `CAM_XCLK` | 6,132 (9.67%) | 3,917 (3.09%) | 8 (5.93%) | **4 (1.67%)** | 77.72 MHz |
| 第二轮全路径优化 (`e806489`, Vivado 2018.3) | BTB 元数据打包 `RAMB18E1` + 后台清零、EX 归并 `WB_PC4`、I-Cache 直出 `data_q` + `q_cacheable_r`、分支非对齐/非法 1 拍寄存陷阱、7-bit `id_sys_stall`、`hazard_unit` 末级门控、`mig_ddr2_bridge` 128-bit 读行缓冲 | 5,742 (9.06%) | 3,427 (2.70%) | 8 (5.93%) | 4 (1.67%) | 93.36 MHz |
| 第三轮微架构升级 (Vivado 2023.2) | 128 项分布式 RAM Taken-Only BTB + 512 项 Bimodal + 默认 16 项 RAS、8 KB 2 路 VIPT I/D-Cache、256 B 单级 `RAM64M` 0 拍直写 L0D（Load-Use 2→1 拍）、LSU 拆分尾址寄存化、`id_ex_reg` 控制/数据 CE 解耦、PLIC 3 级平衡锦标赛树 | 8,322 (13.13%) | 4,265 (3.36%) | 8.5 (6.30%) | 4 (1.67%) | 90.60 MHz（`soc_test` 84,878 周期） |
| **第四轮 100 MHz 突破 + 8K BRAM BHT + 异频 DDR2 解耦 (Vivado 2023.2)** | **I-Cache 64 组×64 B (`RAM64M` 21b `{vld,tag}` + `S_FLUSH` + 单级 LUT5 `ibus_rdata`)、`dcache` 纯 FF `dbus_stall_r`/`dbus_fault_r` + 移除 `wb_fault`/`mem_fault` 冗余 `!dbus_stall`、8,192 项单 `RAMB18E1` 同步 Bimodal BHT (`pc_next` 预读)、`u_ras` 剥离条件分支比较器、`id_ex_reg` 272-bit CE 拆扇出、`mig_ddr2_bridge` 100↔75 MHz 128-bit 双异步 FIFO + Posted Write** | 7,315 (11.54%) | 3,943 (3.11%) | 9.0 (6.67%) | 4 (1.67%) | 100.52 MHz（`WNS = +0.052 ns`, `TNS = 0`） |
| 第五轮 路线 B（M/S/U + Sv32 MMU + 8-bit Epoch BTB + Linux 引导栈, Vivado 2023.2） | 完整 M/S/U 三态 + `medeleg`/`mideleg` + S-CSR + `SRET`/`SFENCE.VMA` + PLIC Context 1 + `sv32_mmu`（双侧 1 uTLB + 8 全相联主 TLB，4 KB/4 MB 巨页 + D-Cache 脏行一致性硬件 PTW）+ 物理标签 VIPT I$/D$/L0D + 8-bit Epoch 分布式 RAM BTB + `pc_hold_sel` 化简 + `ex_mem.needs_split` 预寄存 | 8,887 (14.02%) | 5,144 (4.06%, 0 Latch) | 9.0 (6.67%)（+桥 4.5 = 13.5） | 4 (1.67%) | 100.40 MHz（OOC `WNS = +0.040 ns`；全芯片 `WNS = +0.170 ns`） |
| **第六轮 独立桌面全外设 + 默认 `DIV_RADIX4` + 3 路 DMA 仲裁 (Vivado 2023.2)** | **双视图 `sifive,spi0` (8B FIFO) + `vga_dma` (75→25 MHz) + `cam_dma` (130-bit SOF/EOF 双缓冲 Write DMA) + 29-bit `gpio_mmio` + USB-HID PS/2 (`altr,ps2-1.0`) + 8 位数码管 + 流水化 `DIV_RADIX4` 默认启用 + 4 路并行异常委托预译码** | **10,007 (15.78%)** | **5,882 (4.64%, 0 Latch)** | **9.0 (6.67%)**（全芯片含 DMA/MIG 共 17.5） | **4 (1.67%)** | **100.00 MHz**（全芯片真 IP Linux 比特流 **`WNS = +0.000 ns`, `WHS = +0.020 ns`, `0/34,217` 违例, `0 DRC Errors`**） |

完整六轮设计空间评估、缺陷修复与关键路径剖析详见 [docs/AUDIT_OPTIMIZATION.md](AUDIT_OPTIMIZATION.md)。

---

## 5. 分阶段里程碑（进展跟踪）

- **Stage 0（已完成）**：独立新工程、单发射 RV32IMA 基底迁移、全量手工重构为纯 Verilog-2001/2005。
- **Stage 1A（已完成）**：总线解耦单发射核 `rv32_cpu.v`（32 位全地址 BTB + `flush_all`、`Zicntr`、`WFI`、真 `FENCE.I`、向量化 `mtvec`、精确总线异常）+ VIPT `icache`/`dcache` + `soc_bus`/`bootrom`/`clint`/`plic`/`uart_16550`。
- **Stage 2 硬件环（已完成）**：`async_fifo`、`spi_master`（双视图 `sifive,spi0`）、`vga_ctrl` + `vga_dma`、`ov5640_sccb` + `ov5640_capture` + `cam_dma`、`gpio_mmio`（29-bit + 7-Seg 控制）、`ps2_kbd`（`altr,ps2-1.0`）、`seven_seg`、`mig_ddr2_bridge`（100↔75 MHz 128-bit 3 路仲裁桥）、Nexys 4 DDR 工程脚本及 `board_bist.hex` 上电自检比特流。
- **Stage 3 路线 B：M/S/U + Sv32 MMU + Linux 独立桌面引导栈（代码、仿真与比特流签核已完成）**：
  - **Phase D1/D2（M/S/U + Sv32 MMU + 100 MHz 时序闭环）**：完整 M/S/U 特权级、S-CSR、`medeleg`/`mideleg`、`SRET`/`SFENCE.VMA`、PLIC Context 1、`sv32_mmu`（含非叶 PTE 保留 D/A/U 位校验）与物理标签 VIPT I$/D$/L0D；**30/30** 双模式纯 Verilog 回归全通过。
  - **Phase C（Linux BootROM v2.2 + DTS + 构建打包与板载 SDK）**：16 KB `bootrom_linux.hex` v2.2（`sifive,spi0` 8B FIFO 突发 + MBR/LBA1 回退 + VGA FB 使能 + UART `NX4U`）、标准 Sv32/nommu DTS（`simple-framebuffer` 含 `reg` + `memory-region`、`/dev/mmcblk0`、`/dev/gpiochip*`、`altr,ps2-1.0`）、板载自托管 C 编译器 `shecc`、板载工具（`ov5640_demo` / `nx4_bench` / `nx4_board_demo`）及全芯片 100 MHz 真 IP 比特流签核（`0 DRC Errors`）。
- **Stage 4 实板联合调试（在 Nexys 4 DDR 上板推进）**：
  - 烧录 `bist` 与 `linux` 比特流验证 DDR2 / VGA / PS/2 键盘 / 7 位数码管 / 29-bit GPIO / UART / microSD / OV5640 实板通路；
  - 在 Linux/WSL2 运行 `sw/linux/build_linux.sh` 构建 OpenSBI + Sv32 Linux v6.6 + BusyBox + `shecc` 根文件系统，写入 microSD 或经 `send_uart.py` 串口下载点亮完整独立桌面 Linux Shell。
