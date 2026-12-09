# Nexys 4 DDR RV32IMA-Sv32 Linux SoC 全库源码导读总纲

> 本文档面向希望系统读懂全部 **43 个主线纯 Verilog-2001/2005 RTL 模块**（`rtl/` + `fpga/nexys4_ddr/top_nexys4_ddr.v`）的开发者与答辩准备者。建议先通读本文档的 **4 条端到端执行主线**，再按模块索引点进对应 `.v` 文件结合逐段注释精读。

---

## 一、推荐阅读顺序（由顶向下，4 步吃透全库）

1. **第 1 步 · 建立整机拓扑与地址/时钟全景**（15 分钟）
   - [top_nexys4_ddr.v](../fpga/nexys4_ddr/top_nexys4_ddr.v) → [rv32_soc.v](../rtl/soc/rv32_soc.v) → [soc_bus.v](../rtl/soc/soc_bus.v) → [rv32_defs.vh](../rtl/cpu/rv32_defs.vh)
2. **第 2 步 · 吃透单发射 100 MHz 五级流水线核**（45 分钟）
   - 先读总控 [rv32_cpu.v](../rtl/cpu/rv32_cpu.v) 顶部框图，再按流水顺序展开：
     - IF：`pc.v` → `btb.v` / `bht.v` / `ras.v`
     - ID：`control_unit.v` → `imm_gen.v` → `regfile.v` → `hazard_unit.v` → `id_ex_reg.v`
     - EX：`alu.v` → `branch_unit.v` → `muldiv.v` → `csr_file.v` → `ex_mem_reg.v`
     - MEM/WB：`load_store_unit.v` → `mem_wb_reg.v`
3. **第 3 步 · 吃透 Sv32 虚拟内存、VIPT 缓存与异频 DDR2 桥**（45 分钟）
   - [sv32_mmu.v](../rtl/soc/sv32_mmu.v) → [icache.v](../rtl/soc/icache.v) → [dcache.v](../rtl/soc/dcache.v) → [mig_ddr2_bridge.v](../rtl/soc/mig_ddr2_bridge.v) → [async_fifo.v](../rtl/common/async_fifo.v)
4. **第 4 步 · 吃透独立桌面与视觉外设**（30 分钟）
   - 中断与控制台：`clint.v` → `plic.v` → `uart_16550.v`
   - 存储与交互：`spi_master.v` → `ps2_kbd.v` → `gpio_mmio.v` → `seven_seg.v`
   - 视频与摄像头：`vga_ctrl.v` → `vga_dma.v` → `ov5640_sccb.v` → `ov5640_capture.v` → `cam_dma.v`

---

## 二、整机四时钟域架构总览

```mermaid
flowchart LR
  subgraph CLK100["clk_100m (100 MHz 主系统域)"]
    CPU["rv32_cpu<br/>5级流水线 RV32IMA<br/>M/S/U + BTB/BHT/RAS"]
    MMU["sv32_mmu<br/>uTLB + 8项主TLB<br/>2级硬件PTW"]
    IC["icache<br/>8KB 2路 VIPT"]
    DC["dcache<br/>8KB 2路 VIPT + 256B L0D"]
    BUS["soc_bus<br/>统一总线译码仲裁"]
    ROM["bootrom (16KB)"]
    PER["CLINT / PLIC / NS16550A<br/>sifive,spi0 / GPIO29 / PS2 / 7-Seg"]
    CPU <--> IC
    CPU <--> DC
    IC <--> MMU
    DC <--> MMU
    IC --> BUS
    DC --> BUS
    BUS --> ROM
    BUS --> PER
  end

  subgraph CLK75["ui_clk (75 MHz MIG DDR2 域)"]
    MIGBR["mig_ddr2_bridge<br/>128b 双异步FIFO + Posted Write<br/>128b 读行缓冲 + 3路公平仲裁"]
    MIG["mig_7series_0<br/>128 MB DDR2 (MT47H64M16HR)"]
    MIGBR <--> MIG
  end

  subgraph CLK40["clk_40m (40 MHz SVGA 域)"]
    VGADMA["vga_dma<br/>256x128b 异步FIFO (8深度流水)"]
    VGACTRL["vga_ctrl<br/>800x600@60Hz RGB444"]
    VGADMA --> VGACTRL
  end

  subgraph CLKC["cam_pclk (OV5640 像素时钟域)"]
    CAMDMA["cam_dma<br/>128x130b SOF/EOF 异步FIFO"]
    CAMCAP["ov5640_capture + ov5640_sccb"]
  end

  BUS <-->|"100M↔75M 异步FIFO"| MIGBR
  MIGBR -->|"DMA Read 128b"| VGADMA
  CAMDMA -->|"DMA Write 128b"| MIGBR
  BUS <--> CAMCAP
  BUS <--> VGACTRL
```

### 全库 43 个主线 RTL 模块全景索引

| 子系统 | 模块文件 | 核心职责 | 时钟域 | 关键硬件资源 / 机制 |
|---|---|---|---|---|
| **FPGA 顶层** | `fpga/nexys4_ddr/top_nexys4_ddr.v` | 全芯片顶层、MMCM、MIG IP、ODDR、三态 IO 与 LED 诊断 | 四时钟域 | `clk_wiz_0` + `mig_7series_0` + `ODDR` 24 MHz XCLK |
| **通用 CDC** | `rtl/common/async_fifo.v` | 参数化格雷码双时钟异步 FIFO（零厂商原语） | `wr_clk`/`rd_clk` | 无复位块推断 `RAMB36E1`/`RAMB18E1` + 2-FF `ASYNC_REG` + 保守写水位 `wr_level` |
| **CPU 常量** | `rtl/cpu/rv32_defs.vh` | 57-bit 控制束位段、物理地址图、异常码、CSR/AMO 宏 | — | Verilog-2001 统一命名常量 |
| **CPU 顶层** | `rtl/cpu/rv32_cpu.v` | 单发射五级流水线总控、前递、精准陷阱与 M/S/U 委托 | `clk_100m` | C-11/C-15 寄存重定向、1 拍寄存陷阱、`wb_committed` |
| **CPU 包装** | `rtl/cpu/core.v` | 兼容早期独立核仿真的轻量包装层（挂片上 `imem`/`dmem`） | `clk` | 仅用于 `tb_core`/`tb_soc`/`tb_sw` |
| **CPU 取指** | `rtl/cpu/pc.v` | 程序计数器与下一拍预取地址 `pc_next` 仲裁 | `clk_100m` | `pc_flush > pc_hold > pc_src > pc+4` |
| **分支预测** | `rtl/cpu/btb.v` | 128 项全 32-bit Tag Taken-Only 目标缓冲 | `clk_100m` | 分布式 LUTRAM + **8-bit Epoch O(1) 清零** |
| **分支预测** | `rtl/cpu/bht.v` | 8,192 项 2-bit 饱和计数器 Bimodal 方向预测器 | `clk_100m` | 单块 `RAMB18E1` 由 `pc_next` 提前 1 拍预读 |
| **分支预测** | `rtl/cpu/ras.v` | 16 项循环返回地址栈（处理 `JAL`/`JALR` 函数返回） | `clk_100m` | 遵循 RISC-V 规范 `x1`/`x5` 压弹规则 |
| **CPU 译码** | `rtl/cpu/control_unit.v` | RV32IMA + Zicsr + Zifencei + M/S/U 主译码器 | 组合 | 局部并行合法性预译码（砍掉全局 illegal 扇出） |
| **CPU 译码** | `rtl/cpu/imm_gen.v` | I / S / B / U / J 五种 RISC-V 立即数符号扩展拼接 | 组合 | 纯连线零逻辑层级 |
| **CPU 寄存器** | `rtl/cpu/regfile.v` | 32×32-bit 通用寄存器堆（`x0` 恒 0） | `clk_100m` | 同步写 + 异步读 + 同拍 WB→ID 内部旁路 |
| **CPU 冒险** | `rtl/cpu/hazard_unit.v` | Load-Use 停顿、ID 预选前递、`id_sys_stall` 串行化 | 组合 | 2 拍 BRAM / 1 拍 L0D Load-Use；`stall_pc_fast` 化简 |
| **流水寄存器** | `rtl/cpu/id_ex_reg.v` | ID/EX 级间寄存器（控制与数据 CE 拆扇出） | `clk_100m` | `flush > !stall`（`bubble` 插入控制零气泡） |
| **流水寄存器** | `rtl/cpu/ex_mem_reg.v` | EX/MEM 级间寄存器（预寄存 `needs_split`） | `clk_100m` | 消除 MEM 段地址低 2 位组合关键路径 |
| **流水寄存器** | `rtl/cpu/mem_wb_reg.v` | MEM/WB 级间寄存器（预寄存 `is_mem`/`is_load`/`fast_load`） | `clk_100m` | 令 `wb_fault` 缩至单级 LUT6 |
| **CPU 执行** | `rtl/cpu/alu.v` | 32-bit 算术/逻辑/移位/比较及 RV32A AMO 运算器 | 组合 | 有/无符号比较统一减法器复用 |
| **CPU 执行** | `rtl/cpu/branch_unit.v` | 6 种条件分支判定（`BEQ`/`BNE`/`BLT(U)`/`BGE(U)`） | 组合 | 共享比较器精简面积 |
| **CPU 乘除** | `rtl/cpu/muldiv.v` | 33×33 统一乘法器 + 基-2 / 流水化基-4 (`DIV_RADIX4`) 除法 | `clk_100m` | 4×`DSP48E1`；`DIV_RADIX4` 16 步提速 1.55× |
| **CPU 特权** | `rtl/cpu/csr_file.v` | M/S/U 特权级状态机、全部 M/S-CSR、中断优先级与委托 | `clk_100m` | 4 路分库 CSR 读 mux；Spec §3.1.9 优先级 |
| **CPU 访存** | `rtl/cpu/load_store_unit.v` | 字节通道对齐、非对齐双字拆分、RV32A 原子与 L0D 快读 | `clk_100m` | 4 状态机；`SC.W` 免读相；单字 `LR/SC` 预约 |
| **兼容片存** | `rtl/cpu/imem.v` / `dmem.v` | 独立核仿真用同步片上指令/数据 RAM | `clk` | 仅由 `core.v` 例化 |
| **SoC 顶层** | `rtl/soc/rv32_soc.v` | 100 MHz Linux-Ready SoC 顶层集成 | `clk_100m` | 集成 CPU + Sv32 MMU + I$/D$ + 全部外设 |
| **Sv32 MMU** | `rtl/soc/sv32_mmu.v` | 双侧 1 项 uTLB + 8 项主 TLB + 2 级一致性硬件 PTW | `clk_100m` | 4 KB/4 MB 巨页、SUM/MXR/MPRV、非叶保留位校验 |
| **指令缓存** | `rtl/soc/icache.v` | 8 KB 2 路物理标签 VIPT 指令缓存（64 组 × 64 B） | `clk_100m` | 2×`RAMB36E1` + `RAM64M` 标签 + `ibus_hold` 冻结 |
| **数据缓存** | `rtl/soc/dcache.v` | 8 KB 2 路回写 VIPT L1D + 256 B 0 拍 L0D + PTW 一致性口 | `clk_100m` | 11 状态 FSM；顶端 2 MiB 非缓存 DMA 窗口 |
| **系统总线** | `rtl/soc/soc_bus.v` | D 优先于 I 的统一地址译码与从设备仲裁 | `clk_100m` | 未映射/写只读 BootROM 精确拉高 `err` |
| **引导 ROM** | `rtl/soc/bootrom.v` | 16 KB 片上同步 BRAM 启动 ROM（`0x0000_1000`） | `clk_100m` | 支持装载 `board_bist.hex` 或 `bootrom_linux.hex` |
| **DDR2 桥** | `rtl/soc/mig_ddr2_bridge.v` | 100↔75 MHz 128-bit 双异步 FIFO 桥 + 3 路公平仲裁 | 100M / 75M | 16 项 Posted Write + 128-bit 读行缓冲 + `M_VGA_READ` 8 深度流水读 |
| **定时器** | `rtl/periph/clint.v` | 标准 SiFive CLINT（`msip`、`mtime`/`mtimecmp`） | `clk_100m` | `TICK_DIV=100` 输出 1 MHz 时基 |
| **中断控制** | `rtl/periph/plic.v` | 双上下文 RISC-V PLIC（Ctx 0 M-mode + Ctx 1 S-mode） | `clk_100m` | 7 路外部中断 + 3 级平衡锦标赛树 |
| **串口** | `rtl/periph/uart_16550.v` | 标准 NS16550A（16B TX/RX FIFO + DLAB + MCR 环回） | `clk_100m` | `thre_ip` 防 Linux 8250 中断风暴 |
| **microSD** | `rtl/periph/spi_master.v` | 双视图 SPI 主控（旧裸机视图 + 标准 Linux `sifive,spi0`） | `clk_100m` | 8B TX/RX LUTRAM FIFO + Mode 0..3 + 水位中断 |
| **板级 GPIO** | `rtl/periph/gpio_mmio.v` | 29-bit GPIO（`brcm,bcm6345-gpio`）+ 数码管接管寄存器 | `clk_100m` | 16 LED + 8 SW + 5 BTN；2-FF 输入同步 |
| **PS/2 键盘** | `rtl/periph/ps2_kbd.v` | 双向 PS/2 控制器（100% 兼容 Linux `altr,ps2-1.0`） | `clk_100m` | 16B RX / 4B TX LUTRAM FIFO + 20 ms TX 看门狗 |
| **数码管** | `rtl/periph/seven_seg.v` | 8 位共阳七段数码管动态扫描器 | `clk_100m` | 默认实时显示 32-bit PC，支持软件接管 |
| **旧 MMIO** | `rtl/periph/mmio_subsys.v` | 兼容早期 `tb_soc` 独立核仿真的轻量 MMIO 外壳 | `clk` | 仅用于 `tb_soc`/`tb_sw` |
| **VGA 时序** | `rtl/video/vga_ctrl.v` | VESA SVGA 800×600@60 Hz RGB444 发生器 + 彩条 + VSYNC IRQ | 100M / 40M | 正极性 HS/VS + 翻转 CDC 报 PLIC Source 3 |
| **VGA DMA** | `rtl/video/vga_dma.v` | 75 MHz MIG → 40 MHz SVGA 128-bit 8 深度流水帧缓冲读 DMA | 75M / 40M | 256×128b 异步 FIFO + `wr_level` 信用防溢出 + VBLANK 无撕裂翻页 |
| **摄像头配置** | `rtl/camera/ov5640_sccb.v` | 16-bit 寄存器地址双线开漏 SCCB 主控 | `clk_100m` | 四分之一周期时序，支持 3 相写与 2+2 相读 |
| **摄像头控制** | `rtl/camera/ov5640_capture.v` | OV5640 MMIO 控制面 + 旧像素 FIFO + DMA 边带控制 | 100M / `pclk` | `ONESHOT` 自动清零 + 多域翻转 CDC |
| **摄像头 DMA** | `rtl/camera/cam_dma.v` | `cam_pclk` → 75 MHz MIG 128-bit 双缓冲乒乓写 DMA | `pclk` / 75M | 128×130b `{SOF,EOF,8px}` 异步 FIFO + 上界护栏 |

---

## 三、主线 1：一条指令在五级流水线中的生命周期

以 `rv32_cpu.v` 为骨架，五级流水线 **IF → ID → EX → MEM → WB** 的关键路径如下：

```text
  +---------+     +---------+     +-----------+     +-----------+     +-----------+
  |   IF    | --> |   ID    | --> |    EX     | --> |    MEM    | --> |    WB     |
  | pc.v    |     | ctrl    |     | alu.v     |     | lsu.v     |     | regfile   |
  | btb/bht |     | imm_gen |     | muldiv.v  |     | dcache.v  |     | wb_commit |
  | icache  |     | hazard  |     | branch/csr|     | (L0D 0拍) |     | instret   |
  +---------+     +---------+     +-----------+     +-----------+     +-----------+
       ^               |                |                 |                 |
       |   pc_flush    |<--- id_ex -----|<--- ex_mem -----|<--- mem_wb -----|
       +---------------+  (fwd_a/b_pre)    (ex_mem_fwd)      (fwd_wb_data)
```

### 你在读 `rv32_cpu.v` 时必须抓住的 5 个核心设计机制

1. **为什么 BHT 用 `pc_next` 提前一拍读？**
   - `bht.v` 的 8,192 项饱和计数器推断在单块同步 BRAM (`RAMB18E1`) 内，同步读有 1 拍延迟。让它跟 `icache.v` 一起用 `pc_next`（组合下一拍 PC）索引，下一拍指令回到 ID 时预测结果恰好同步到达，实现 **0 额外取指周期**；遇到停顿时由 `pred_en = rst || !pc_hold_sel` 锁住输出。
2. **为什么 Load-Use 既可能是 2 拍气泡也可能是 1 拍气泡？**
   - 普通 L1D BRAM 命中时，数据在 **WB 拍**才从 `data_ram0_q` 稳定出来，因此紧邻依赖需要 2 拍气泡（`load_use_ex` + `load_use_mem`）。
   - `dcache.v` 内嵌 256 B（64 字单级 `RAM64M` 分布式 RAM）**物理标签 L0D**，单字对齐 Load 在 **MEM 拍 0 拍异步命中**，经 `load_store_unit.v` 提取后直接锁进 `mem_wb_load_data` FF；WB 拍即可直通前递给 EX，把 Load-Use 砍成 **1 拍气泡**，距离 2 零气泡！
3. **什么是 C-11 / C-15 寄存重定向（`br_redir_r`）与停顿保护？**
   - 若 EX 段条件分支判断失误直接组合拉回 `pc_next -> icache/bht`，会形成跨全核的 12+ 级组合关键路径。
   - 本核把分支纠偏目标打一拍寄存入 `br_redir_r / br_tgt_r`，下一拍重定向 IF，并用 `redir_kill = br_redir_r || ex_pend_trap_r` 屏蔽紧随其后误入 EX 的错路径指令 `X0`（确保 `X0` 绝不写 CSR、不更新 BTB、不进 MEM）。
   - **关键实板加固（`4cff6a5` + `71d5803`）**：`redirect_raw` 必须受 `id_ex_valid` 门控（防止 I-Cache 缺失气泡误触发分支重定向）；`u_ex_mem.flush` 仅接 `trap_enter` 而不接 `br_redir_r`（防止更老访存触发 `dbus_stall`/`hold_mem=1` 时，已进入 EX/MEM 的失误预测 `jal/jalr` 被误冲刷导致 `ra` 丢失）。
4. **什么是 1 拍寄存精确陷阱（`ex_pend_trap_r`）与 `dbus_stall` 保序？**
   - 非法指令、跳转目标非对齐、AMO 地址非对齐依赖 `ex_rs1` 前递链；若直接进 `trap_req -> pc_next` 会打爆 100 MHz 时序。因此先锁存到 `ex_pend_trap_r`，同时清零其 `ex_mem_ctrl` 阻止进入 MEM，下一拍以纯 FF 触发 `trap_enter`，既保 100% 精确异常，又剪断 ~5 ns 关键路径。
   - **关键实板加固（`71d5803`）**：通过 `ex_pend_trap_fire = ex_pend_trap_r && !dbus_stall` 等待更老访存完成（或在途访存优先报 `wb_fault`），杜绝提前切换特权级篡改 PTW `walk_priv` 或双陷覆盖 `sepc/scause`；同时 `load_store_unit` 增加 `.ex_hold(md_busy)` 防止乘除法停顿期间重复触发 MMIO，`muldiv` 增加 `.cancel(any_bus_fault)` 在总线故障拍立刻复位除法状态机，`csr_file` 对 `CSR_MIP.SEIP` 仅更新软件位 `mip_seip_sw` 防止外部中断电平 `irq_sext` 被误锁存。
5. **为什么 WB 段需要 1-bit `wb_committed`？**
   - 当更老指令 `I0` 停在 WB 段、较新多周期指令 `I1`（`AMO` 或非对齐拆分访存）在 MEM 段拉高 `lsu_fsm_stall` 并触发 `mem_fault` 时，`I0` 必须在自身 `!dbus_stall` 的首拍即完成唯一一次 `regfile` 写回与 `minstret` 计数并置 `wb_committed=1`；既保证 `mem_fault` 冲刷流水线时绝不丢失 `I0` 的结果，又保持 `mem_wb_reg` 不清空以供 EX 前递。

---

## 四、主线 2：Sv32 虚实翻译 + VIPT 缓存 + 100↔75 MHz DDR2 桥

当 CPU 在 S/U 模式（或 M 模式 `MPRV=1`）执行一次 `lw` / `sw` 时：

1. **为什么 8 KB 2 路 VIPT I$/D$ 在 Sv32 下天然零虚拟别名？**
   - Sv32 最小页为 **4 KB（页内偏移 `VA[11:0]` 与 `PA[11:0]` 完全相同）**。
   - I-Cache（64 组 × 64 B = **4 KB/路**）用 `VA[11:6]` 索引，D-Cache（128 组 × 32 B = **4 KB/路**）用 `VA[11:5]` 索引，L0D（64 字 = 256 B）用 `VA[7:2]` 索引——**全部索引位严格落在 `bit[11:0]` 页内**！
   - 索引同时查 BRAM 数据与 `sv32_mmu.v` 的 1 项纯 FF 微 TLB，再用微 TLB 输出的 **物理页号 `PA[31:12]`** 比对 Cache 物理 Tag。因此不同虚拟地址映射到同一物理页时，必命中同一组且 Tag 相同，**彻底根除虚拟别名**。
2. **微 TLB 缺失时硬件 PTW 如何保证脏页表可见？**
   - `dcache.v` 暂停 CPU 请求（`cpu_dtlb_pend=1`），让出 L1D 通道给 `sv32_mmu.v` 的两级 PTW（`M_CHECK` 先查 8 项主 TLB → 未命中则依次发 `M_PTW_L1` 和 `M_PTW_L0` 物理读）。
   - PTW 的物理读经 `S_PTW_LK` 直查回写 L1D：若 Linux 刚修改了 PTE（仍脏在 L1D 尚未回写 DDR2），PTW **直接命中 L1D 脏行**！因此 Linux 修改页表后只需 `SFENCE.VMA`，无需写穿刷新，100% 符合 RISC-V 规范。
3. **顶端 2 MiB 非缓存窗口与 100↔75 MHz 异步 DDR2 桥**：
   - `dcache.v` 将 `0x87E0_0000 .. 0x87FF_FFFF`（`lk_pa[26:21] == 6'b111111`）硬件强制判为不可缓存，确保 Linux `/dev/fb0`（`0x87F0_0000`）与 OV5640 双缓冲（`0x87E0_0000`）零脏行滞留，写入即落盘 DDR2。
   - `mig_ddr2_bridge.v` 用 16 项 × 172-bit 请求异步 FIFO 实现 **Posted Write**（写指令在 100 MHz 侧 1 拍应答），同时把读/写排进同一条请求 FIFO 保证**严格写后读保序**；读返回 128-bit（4 个 32-bit 字）缓存在 100 MHz 侧 `rd_buf`，令 8 字 Cache 行填充压缩为 **2 次 MIG 读突发**（4× 带宽提升）。

---

## 五、主线 3：精确异常、特权级委托与 CLINT / PLIC 中断

### 精确异常与中断仲裁优先级（从老到新，严格单条生效）

```text
  wb_fault (最老，WB段访存错/缺页)
     > mem_fault (MEM段拆分访存或AMO读相错/缺页)
        > ex_pend_trap_r (EX段1拍寄存非法指令/跳转或AMO非对齐)
           > exc_req (EX段取指错/缺页/ECALL/EBREAK)
              > irq_take (异步中断，不在CSR/WFI/xRET/FENCE.I/SFENCE上抢占)
```

- **特权级委托**：`csr_file.v` 实现完整 `medeleg` / `mideleg`；仅当当前特权级 `<= S` 且对应位为 1 时，异常/中断才委托给 S-mode（写入 `scause`/`sepc`/`stval` 并跳转 `stvec`），否则一律陷入 M-mode（写入 `mcause`/`mepc`/`mtval` 并跳转 `mtvec`）。
- **中断优先级（Spec §3.1.9）**：`MEI(11) > MSI(3) > MTI(7) > SEI(9) > SSI(1) > STI(5)`。
- **外部中断路由（`plic.v`）**：
  - Source 1：`uart_16550`（NS16550A）
  - Source 2：`spi_master`（`sifive,spi0` microSD）
  - Source 3：`vga_ctrl`（60 Hz VSYNC）
  - Source 4：`ov5640_capture`（摄像头帧中断 / DMA 完成）
  - Source 5：`ps2_kbd`（`altr,ps2-1.0` USB-HID 键盘）
  - Context 0 驱动 M-mode `irq_ext`，Context 1 驱动 S-mode `irq_sext`（Linux `irq-sifive-plic` 零补丁对接）。

---

## 六、主线 4：OV5640 → DDR2 → VGA 零 CPU 实时视频流

```text
  OV5640 D[7:0] (cam_pclk)
     --> cam_dma.v: VSYNC上升沿武装 -> 每8像素打包128b + {is_sof, is_eof} = 130b
     --> async_fifo (128 x 130b, 2xRAMB36E1, cam_pclk -> 75MHz ui_clk)
     --> cam_dma.v (mig_clk): SOF重装BASE0/BASE1 + wr_cnt上界护栏 -> dma_wr_*
     --> mig_ddr2_bridge.v (75MHz 3路公平仲裁: CPU / VGA Read / CAM Write)
     --> DDR2 顶端2MiB非缓存区 (0x87E0_0000 / 0x87F0_0000)
     --> vga_dma.v (75MHz -> 128x128b async_fifo -> 25MHz 8像素解包, VBLANK无撕裂翻页)
     --> vga_ctrl.v (RGB565 -> RGB444 截位 + VESA 640x480@60Hz HS/VS)
     --> VGA 显示器
```

全程 **0 CPU 周期干预**，CPU 只需在 Linux 用户态（`ov5640_demo`）通过 `/dev/mem` 配置寄存器或响应 `DMA_DONE` 切换显示基址即可实现双缓冲无撕裂实时预览或单帧抓拍存 microSD。

---

## 七、答辩高频问题与“为什么这样写”速查表

| 答辩/审码高频问题 | 对应模块 | 核心设计答案 |
|---|---|---|
| 为什么多个 `data_ram` / `mem` 要单独拆成**不带异步复位**的 `always @(posedge clk)`？ | `icache.v`, `dcache.v`, `bht.v`, `async_fifo.v`, `bootrom.v` | Xilinx Vivado 综合器只有在同步读写且无异步清零复位时，才能把大数组推断为 `RAMB36E1`/`RAMB18E1` 或分布式 LUTRAM；一旦混入异步复位就会展开成数万个触发器导致面积与时序爆炸。 |
| 为什么 BTB 用 **8-bit Epoch** 而不是清零 128 个 valid 位？ | `btb.v` | `FENCE.I` / `SFENCE.VMA` 需要全清 BTB；若在 1 拍清空 128 项 valid 寄存器会导致高扇出时序恶化，若 128 拍扫描清空又拖慢指令流。Epoch 自增仅 1 拍 `O(1)` 失效全部旧表项（每 255 次回绕才后台清表一次）。 |
| 为什么 `SC.W` 要跳过读相？ | `load_store_unit.v` | RISC-V 规范规定失败的 `SC.W` 不得改写内存也不必触发访存异常；跳过读相后，失败 `SC.W` 产生 **0 次总线事务**（不会误读 MMIO/未映射地址触发副作用或异常），且成功/失败均缩短 2 拍。 |
| 为什么非叶 L1 PTE 的 `D/A/U` 必须检查为 0？ | `sv32_mmu.v` | RISC-V 特权规范 v1.12 §4.3.1 明确将非叶 PTE 的 `D`/`A`/`U` 保留为 0，置位则必须触发 Page Fault。 |
| 为什么 `uart_16550.v` 需要专门的 `thre_ip` 锁存器？ | `uart_16550.v` | Linux 标准 `8250` 驱动依赖 NS16550A 契约：读 `IIR` 必须清除当前 THRE 中断挂起，直到写 `THR` 或重开关 `IER[1]` 才再次触发；若直接用电平 `tx_empty` 驱动会导致持续中断风暴锁死内核。 |
| 为什么 `cam_dma.v` 要同时加 `is_sof` 标记、`wr_cnt` 上界与 `en_m2` 排空复位？ | `cam_dma.v` | 若仅靠 `is_eof` 切帧，用户在预览中途 `Ctrl-C` 关停 `DMA_EN` 或遇到传感器异常短帧时，写地址会停在帧中部；下次启动叠加写入将越过 `0x87FF_FFF0` 并 23-bit 回绕覆写 `0x8000_0000` OpenSBI/Linux 内核区。三道护栏彻底杜绝越界。 |
| 为什么 `async_fifo.v` 满标志要比较格雷码高 2 位取反？ | `async_fifo.v` | 格雷码相邻仅变 1 bit，跨时钟域 2-FF 同步无多 bit 偏斜；在 `ADDR_W+1` 位格雷码中，读写指针相差整整一圈（满）等价于**最高 2 位互反、其余低位全相等**。 |
| 为什么 `rv32_cpu.v` 要单独保留 `dbg_illegal` 而不在正常陷入非法指令时置位？ | `rv32_cpu.v`, `top_nexys4_ddr.v` | Linux 与自检程序会合法执行触发陷入的指令（如特权/CSR 探测），由 `mtvec`/`stvec` 精准接管；`dbg_illegal` 专门监测“未被陷阱/冲刷拦截的致命非法指令”并点亮 `LED[15]` 告警。 |
| 为什么 VGA 读 DMA 要升级为 **8 深度流水线 + `wr_level` 信用流控**？ | `async_fifo.v`, `vga_dma.v`, `mig_ddr2_bridge.v` | 实板 DDR2 延迟 + CPU 并发访存下，单笔串行读会导致 640×480@60 Hz 行 FIFO 持续欠载（画面出现横线/错位）；改为 `M_VGA_READ` 单轮最多 8 笔流水突发摊薄 8× 延迟，并以 `(fifo_wr_level + in_flight) < DEPTH` 严格防溢出，同时单轮满 8 笔即轮转仲裁防饿死 CPU/摄像头。 |
