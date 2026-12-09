`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// rv32_soc.v — Nexys 4 DDR 统一主存 Linux-Ready SoC 逻辑顶层（纯 Verilog-2001）
// ============================================================================
// 【模块定位】
//   - 本模块是与板级 PHY/MIG 解耦的完整片上系统 (SoC) 逻辑顶层：
//       * 实板综合 (`top_nexys4_ddr.v`): 外部 `ram_*` 口接入 `mig_ddr2_bridge` (100 MHz <-> 75 MHz
//         MIG DDR2 异步桥)，`vga_*` / `cam_*` DMA 边带接入 75 MHz 视频 DMA 引擎；
//       * 行为仿真 (Verilator / Icarus): 外部 `ram_*` 口直连多拍行为 RAM，快速回归裸机与 Linux 启动。
//
// 【顶层 SoC 互联架构图】
//
//                          +---------------------------------------------------+
//                          |           u_cpu (rv32_cpu: RV32IMA+Zicsr+S/U)      |
//                          |  [IF 取指]    [MEM 访存 + 0拍 L0D]    [CSR/IRQ]    |
//                          +----+------------------+--------------------+------+
//                               | ibus_*           | dbus_* / l0_*      ^ irq_sw/timer (CLINT)
//                               v                  v                    | irq_ext/sext (PLIC)
//                       +---------------+  +------------------+         |
//                       | u_icache (8KB)|  | u_dcache (8KB L1 |         |
//                       | 2路 VIPT      |  | + 256B L0D)      |         |
//                       +---+-------+---+  +----+---+---------+         |
//                           |       ^           ^   |                   |
//                 ic_va/    |       |           |   | dtlb_*/ptw_*      |
//                 itlb_*    |       +---+   +---+   | (PTW 命中脏行!)   |
//                           |           |   |       |                   |
//                           |     +-----+---+-------+---+               |
//                           |     | u_mmu (sv32_mmu)    |               |
//                           |     | 8项 ITLB + 8项 DTLB  |               |
//                           |     | 微型 TLB + 硬件 PTW  |               |
//                           |     +---------------------+               |
//                    ic_*   |                       | dc_* (高优先级)    |
//                  (Master1)|                       |(Master0)          |
//                           v                       v                   |
//                 +-------------------------------------------+         |
//                 |       u_bus (soc_bus: 2 主 × 10 从)       |         |
//                 +--+--+--+--+--+--+--+--+--+----------------+         |
//                    |  |  |  |  |  |  |  |  |  |                       |
//     +--------------+  |  |  |  |  |  |  |  |  +-> Slave 9: 外部 ram_* (128MB DDR2 / 行为RAM)
//     |                 |  |  |  |  |  |  |  +----> Slave 8: u_ps2      (0x1000_5000, PLIC 5)
//     |                 |  |  |  |  |  |  +-------> Slave 7: u_gpio     (0x1000_4000) -> u_seven_seg
//     |                 |  |  |  |  |  +----------> Slave 6: u_cam      (0x1000_3000, PLIC 4, cam_pclk)
//     |                 |  |  |  |  +-------------> Slave 5: u_vga      (0x1000_2000, PLIC 3, vga_clk)
//     |                 |  |  |  +----------------> Slave 4: u_spi      (0x1000_1000, PLIC 2)
//     |                 |  |  +-------------------> Slave 3: u_uart     (0x1000_0000, PLIC 1)
//     |                 |  +----------------------> Slave 2: u_plic     (0x0C00_0000) ----+
//     |                 +-------------------------> Slave 1: u_clint    (0x0200_0000) ----+
//     +-------------------------------------------> Slave 0: u_bootrom  (0x0000_1000, 16KB RO)
//
// 【PLIC 外部中断源分配表 (u_plic.irq_src[6:0], 严格对齐 Linux 设备树 DTS)】
//   +-----------+--------------+------------+-------------------------------------------+
//   | PLIC 源号 | irq_src 位   | 信号名     | 对应外设与基地址                          |
//   +-----------+--------------+------------+-------------------------------------------+
//   | Source 0  | (保留恒 0)   | --         | RISC-V PLIC 规范规定 0 表示“无待处理中断” |
//   | Source 1  | irq_src[0]   | uart_irq   | NS16550A 串口 (0x1000_0000, 8250 驱动)    |
//   | Source 2  | irq_src[1]   | spi_irq    | SPI microSD 控制器 (0x1000_1000)          |
//   | Source 3  | irq_src[2]   | vga_irq    | SVGA 800×600 控制器 (0x1000_2000)         |
//   | Source 4  | irq_src[3]   | cam_irq    | OV5640 摄像头/DMA 帧中断 (0x1000_3000)    |
//   | Source 5  | irq_src[4]   | ps2_irq    | PS/2 键盘控制器 (0x1000_5000, altr,ps2)   |
//   | Source 6  | irq_src[5]   | ext_irq[0] | 预留板级外部中断输入 0                    |
//   | Source 7  | irq_src[6]   | ext_irq[1] | 预留板级外部中断输入 1                    |
//   +-----------+--------------+------------+-------------------------------------------+
//   注: 核内中断 (irq_sw=MSIP, irq_timer=MTIP) 由 u_clint 直送 u_cpu；u_plic 双上下文分别
//       输出 irq_ext (Context 0 -> M 态 MEIP) 与 irq_sext (Context 1 -> S 态 SEIP)。
//
// 【时钟域与复位域划分】
//   1. 主系统时钟域 (clk / rst):
//      - 实板为 100 MHz (top_nexys4_ddr 将 CLK_HZ 覆写为 100_000_000；rst 经 2-FF ASYNC_REG
//        + 高扇出复制缓冲同步释放，且需等待 MMCM 锁定与 DDR2 校准完成)；仿真默认 75 MHz。
//      - 驱动 CPU、MMU、I$/D$、soc_bus、BootROM、CLINT、PLIC、外设 MMIO 控制面及数码管扫描。
//   2. SVGA 像素时钟域 (vga_clk / vga_rst, 40 MHz):
//      - 仅驱动 u_vga 的 800×600@60Hz 同步扫描与像素输出，内部与 clk 域做跨时钟域隔离。
//   3. 摄像头随路像素时钟域 (cam_pclk):
//      - 由 OV5640 传感器外部输出，仅驱动 u_cam 的 DVP 并行采样前端，内部经异步 FIFO 解耦。
//
// 【板级调试与状态监视钩子】
//   - 七段数码管双模切换 (u_seven_seg):
//       * 默认硬件监视态 (seg_sw_en==0): 实时显示 CPU 当前 PC (dbg_pc)，并在第 4 位点亮小数点
//         (dp_mask=8'b0001_0000) 分隔高/低 16 位，无需串口即可目视定位启动阶段 (如 0000.1xxx
//         BootROM / 8000.xxxx OpenSBI / C0xx.xxxx Linux 内核)；
//       * 软件接管态 (seg_sw_en==1): 由 gpio_mmio 寄存器接管显示值、小数点与消隐掩码。
//   - 仿真/ILA 调试口: dbg_pc / dbg_id_pc / dbg_instr / dbg_illegal / uart_tx_pulse / uart_tx_byte。
// ============================================================================

module rv32_soc #(
  // ---- 系统级可配置参数 (实板由 top_nexys4_ddr.v 覆写为 100 MHz 对应值) ----
  parameter [31:0] RESET_PC        = `SOC_ROM_BASE, // CPU 复位首条指令 PC，默认 0x0000_1000 (BootROM)
  parameter        CLK_HZ          = 75_000_000,    // 主时钟频率 (Hz): 仿真默认 75 MHz，实板覆写为 100_000_000
  parameter        BAUD_HZ         = 115_200,       // UART 默认波特率 (bps)，用于计算初始分频系数
  parameter        CLINT_TICK_DIV  = 1,             // CLINT mtime 分频比 (1=每周期递增; 实板可配如 10 -> 10 MHz timebase)
  parameter [15:0] SPI_DEFAULT_DIV = 16'd188,       // SPI 默认分频 (~200 kHz @ 75 MHz，满足 SD 卡 <400 kHz 上电初始化规范)
  parameter        SCCB_HZ         = 100_000        // OV5640 SCCB/I2C 配置总线频率 (标准 100 kHz)
)(
  // ---- 主系统时钟与复位 (clk 域, 实板 100 MHz) ----
  input  wire        clk,
  input  wire        rst,

  // ---- 外部统一主存接口 (0x8000_0000 .. 0x87FF_FFFF, 128 MB DDR2 窗口, clk 域) ----
  output wire        ram_req,
  output wire        ram_we,
  output wire [31:0] ram_addr,
  output wire [31:0] ram_wdata,
  output wire [3:0]  ram_wstrb,
  input  wire        ram_ack,
  input  wire [31:0] ram_rdata,
  input  wire        ram_err,

  // ---- NS16550A 串口 0 物理引脚 (0x1000_0000, PLIC Source 1, USB-UART) ----
  output wire        uart_txd,
  input  wire        uart_rxd,

  // ---- NS16550A 串口 1 物理引脚 (0x1000_6000, PLIC Source 6, Pmod JD ESP8266) ----
  output wire        uart1_txd,
  input  wire        uart1_rxd,
  output wire        uart1_dtr_n,        // ~MCR[0]: 复位高 -> ESP RST# (JD3)
  output wire        uart1_rts_n,        // ~MCR[1]: 复位高 -> ESP CH_PD (JD2)
  input  wire [3:0]  uart1_aux_in,       // {JD10, JD8, JD7, JD4} 高阻上拉输入监测 (保持 GPIO0/GPIO2 高电平!)

  // ---- SPI Mode 0 microSD 卡物理引脚 (PLIC Source 2) ----
  output wire        spi_sck,
  output wire        spi_mosi,
  input  wire        spi_miso,
  output wire        spi_cs_n,
  output wire        sd_reset,
  input  wire        sd_cd_n,

  // ---- 12-bit RGB444 SVGA 物理引脚、40 MHz 像素时钟域与 DDR2 Read DMA 边带 (PLIC Source 3) ----
  input  wire        vga_clk,            // 40 MHz 像素扫描时钟 (SVGA 800×600@60Hz)
  input  wire        vga_rst,            // 40 MHz 像素时钟域复位
  output wire        vga_dma_en,         // 透传至顶层 VGA DMA: 帧缓冲读 DMA 使能
  output wire [31:0] vga_fb_base,        // 透传至顶层 VGA DMA: 帧缓冲物理基址 (位于顶端 2 MiB 非缓存窗)
  input  wire        vga_dma_underrun,   // 来自顶层 VGA DMA: 像素 FIFO 欠载状态标志
  output wire        vga_px_active,      // 40 MHz 域: 有效可视区标志 (800×600)
  output wire [10:0] vga_px_x,           // 40 MHz 域: 当前像素 X 坐标 (0..1055)
  output wire [10:0] vga_px_y,           // 40 MHz 域: 当前像素 Y 坐标 (0..627)
  input  wire [15:0] vga_px_rgb565,      // 来自顶层 VGA DMA: 当前像素 RGB565 数据
  output wire [3:0]  vga_r,              // VGA 4-bit 红色分量输出
  output wire [3:0]  vga_g,              // VGA 4-bit 绿色分量输出
  output wire [3:0]  vga_b,              // VGA 4-bit 蓝色分量输出
  output wire        vga_hs,             // VGA 行同步脉冲
  output wire        vga_vs,             // VGA 场同步脉冲

  // ---- JA+JB Pmod OV5640 摄像头物理引脚 (cam_pclk 域) 与 DDR2 Write DMA 边带 (PLIC Source 4) ----
  input  wire        cam_pclk,           // 摄像头随路像素时钟 (异步时钟域)
  input  wire        cam_vsync,          // 摄像头场同步输入
  input  wire        cam_href,           // 摄像头行有效输入
  input  wire [7:0]  cam_d,              // 摄像头 8-bit DVP 并行数据
  output wire        cam_pwdn,           // 摄像头掉电控制引脚
  output wire        cam_rst_n,          // 摄像头硬件复位引脚 (低有效)
  output wire        cam_sio_c,          // SCCB 时钟线
  output wire        cam_sio_d_oe,       // SCCB 数据线三态输出使能 (开漏模拟)
  input  wire        cam_sio_d_in,       // SCCB 数据线输入采样
  input  wire        cam_stream_rd_en,   // 像素流读使能 (供顶层预览/DMA 消费)
  output wire [15:0] cam_stream_rgb565,  // 拼装后的 RGB565 像素流数据
  output wire        cam_stream_empty,   // 像素流 FIFO 空标志
  output wire        cam_dma_en,         // 透传至顶层 CAM DMA: 写 DMA 使能
  output wire        cam_dma_dbl,        // 透传至顶层 CAM DMA: 双缓冲乒乓模式使能
  output wire        cam_dma_vsync_inv,  // 透传至顶层 CAM DMA: VSYNC 极性反转配置
  output wire        cam_dma_byte_swap,  // 透传至顶层 CAM DMA: RGB565 高低字节交换配置
  output wire [31:0] cam_dma_base0,      // 透传至顶层 CAM DMA: 帧缓冲 0 物理基址
  output wire [31:0] cam_dma_base1,      // 透传至顶层 CAM DMA: 帧缓冲 1 物理基址
  input  wire        cam_dma_done_tgl,   // 来自顶层 CAM DMA: 整帧写入完成翻转标志 (触发 PLIC 4)
  input  wire        cam_dma_last_buf,   // 来自顶层 CAM DMA: 最近完成帧所在缓冲槽 (0/1)
  input  wire        cam_dma_ovf_tgl,    // 来自顶层 CAM DMA: 像素 FIFO 溢出告警翻转标志
  input  wire        cam_dma_busy,       // 来自顶层 CAM DMA: 写 DMA 忙状态

  // ---- 板载 29-bit MMIO GPIO (0x1000_4000: LED[15:0]+SW[7:0]+BTN[4:0], 兼容 brcm,bcm6345-gpio) ----
  input  wire [28:0] gpio_in,
  output wire [28:0] gpio_out,
  output wire [28:0] gpio_oe,

  // ---- USB-HID -> PS/2 键盘开漏物理引脚 (0x1000_5000, PLIC Source 5) ----
  input  wire        ps2_clk_i,          // PS/2 时钟输入采样
  output wire        ps2_clk_oe,         // PS/2 时钟下拉使能 (1=拉低, 0=高阻释放)
  input  wire        ps2_dat_i,          // PS/2 数据输入采样
  output wire        ps2_dat_oe,         // PS/2 数据下拉使能 (1=拉低, 0=高阻释放)

  // ---- 8 位七段数码管物理输出 (共阳极低有效) ----
  output wire [6:0]  seg_cathode,        // 7 段阴极 {CG..CA} (低有效点亮)
  output wire        seg_dp,             // 小数点阴极 (低有效点亮)
  output wire [7:0]  seg_an,             // 8 位阳极片选 (低有效选中对应位)

  // ---- 预留外部中断输入 (PLIC Source 6..7) ----
  input  wire [1:0]  ext_irq_in,

  // ---- 调试与仿真观测输出 (接板载 LED/数码管或仿真器日志监视) ----
  output wire [31:0] dbg_pc,             // 当前 IF/退休观测 PC (同时作为七段数码管默认显示源)
  output wire [31:0] dbg_id_pc,          // 当前 ID 级指令 PC
  output wire [31:0] dbg_instr,          // 当前译码指令字
  output wire        dbg_illegal,        // 非法指令触发脉冲 (实板锁存至 LED[15] 告警)
  output wire        uart_tx_pulse,      // UART 发送 FIFO 写入脉冲 (仿真快速抓取串口字符)
  output wire [7:0]  uart_tx_byte        // UART 发送字节载荷 (与 uart_tx_pulse 同拍有效)
);

  // ==========================================================================
  // 1. 内部互联线网声明 (按子系统通道清晰分组)
  // ==========================================================================
  // 1.1 CPU <-> I-Cache 指令通道 (虚拟地址 VA, 带停顿冻结 hold 与取消 kill)
  wire        ibus_req, ibus_kill, ibus_hold, ibus_valid, ibus_fault, ibus_page_fault;
  wire [31:0] ibus_addr, ibus_rdata;

  // 1.2 CPU <-> D-Cache 数据通道 (主 MEM 口 + 0 拍异步 L0D 快读口)
  wire        dbus_re, dbus_we, dbus_is_amo, dbus_stall, dbus_fault, dbus_page_fault;
  wire [31:0] dbus_addr, dbus_wdata, dbus_rdata;
  wire [3:0]  dbus_wstrb;
  wire        dbus_l0_en;
  wire [31:0] dbus_l0_addr;
  wire        dbus_fast_hit;
  wire [31:0] dbus_fast_rdata;

  // 1.3 FENCE.I / SFENCE.VMA 一致性握手与 Sv32 MMU 特权控制寄存器束 (来自 CPU CSR)
  wire        fencei_req, fencei_done, icache_flush;
  wire        sfence_req, satp_flush, sfence_done;
  wire [31:0] sfence_vaddr;
  wire [1:0]  mmu_priv, mmu_mpp;
  wire [31:0] mmu_satp;
  wire        mmu_i_xlate_en, mmu_sum, mmu_mxr, mmu_mprv;

  // 1.4 Sv32 MMU <-> I-Cache / D-Cache (微型 TLB 快查 + 主 TLB/PTW 缺失握手 + PTW 读口)
  wire [31:0] ic_va, itlb_miss_va;
  wire        i_xlate_en, i_utlb_hit, i_utlb_perm_ok, i_utlb_super;
  wire [19:0] i_utlb_ppn_raw, i_utlb_ppn;
  wire        itlb_miss_req, itlb_miss_kill, itlb_serving;
  wire        itlb_resp_valid, itlb_resp_pf, itlb_resp_af;

  wire        d_xlate_en, d_utlb_hit, d_utlb_perm_ok, l0_utlb_ok;
  wire [19:0] d_utlb_ppn, l0_utlb_ppn;
  wire        dtlb_miss_req, dtlb_miss_we, dtlb_miss_amo;
  wire [31:0] dtlb_miss_va, dtlb_resp_pa;
  wire        dtlb_resp_valid, dtlb_resp_pf, dtlb_resp_af;

  // 硬件 PTW 页表遍历只读口: 接入 u_dcache (而非直连 soc_bus!), 确保 PTW 命中 L1D 脏行
  wire        ptw_req, ptw_ack, ptw_err;
  wire [31:0] ptw_addr, ptw_rdata;

  // 1.5 L1 Cache <-> soc_bus 主设备通道 (全部为翻译后的物理地址 PA)
  wire        dc_req, dc_we, dc_ack, dc_err;
  wire [31:0] dc_addr, dc_wdata, dc_rdata;
  wire [3:0]  dc_wstrb;

  wire        ic_req, ic_we, ic_ack, ic_err;
  wire [31:0] ic_addr, ic_wdata, ic_rdata;
  wire [3:0]  ic_wstrb;

  // 1.6 soc_bus <-> 全部片上从设备 (Slave 0..8; Slave 9 ram_* 直通顶层端口)
  wire        rom_req, rom_ack;
  wire [31:0] rom_addr, rom_rdata;

  wire        clint_req, clint_we, clint_ack;
  wire [31:0] clint_addr, clint_wdata, clint_rdata;
  wire [3:0]  clint_wstrb;

  wire        plic_req, plic_we, plic_ack;
  wire [31:0] plic_addr, plic_wdata, plic_rdata;
  wire [3:0]  plic_wstrb;

  wire        uart_req, uart_we, uart_ack;
  wire [31:0] uart_addr, uart_wdata, uart_rdata;
  wire [3:0]  uart_wstrb;

  wire        spi_req, spi_we, spi_ack;
  wire [31:0] spi_addr, spi_wdata, spi_rdata;
  wire [3:0]  spi_wstrb;

  wire        vga_req, vga_we, vga_ack;
  wire [31:0] vga_addr, vga_wdata, vga_rdata;
  wire [3:0]  vga_wstrb;

  wire        cam_req, cam_we, cam_ack;
  wire [31:0] cam_addr, cam_wdata, cam_rdata;
  wire [3:0]  cam_wstrb;

  wire        gpio_req, gpio_we, gpio_ack;
  wire [31:0] gpio_addr, gpio_wdata, gpio_rdata;
  wire [3:0]  gpio_wstrb;

  wire        ps2_req, ps2_we, ps2_ack;
  wire [31:0] ps2_addr, ps2_wdata, ps2_rdata;
  wire [3:0]  ps2_wstrb;

  wire        uart1_req, uart1_we, uart1_ack;
  wire [31:0] uart1_addr, uart1_wdata, uart1_rdata;
  wire [3:0]  uart1_wstrb;

  // 1.7 GPIO 软件覆写七段数码管控制边带
  wire [31:0] seg_val;
  wire        seg_sw_en;
  wire [7:0]  seg_dp_mask;
  wire [7:0]  seg_blank_mask;

  // 1.8 全局实时时间 mtime 与各路核内/外设中断汇总线
  wire [63:0] mtime_val;
  wire        irq_sw, irq_timer, irq_ext, irq_sext;
  wire        uart_irq, uart1_irq, spi_irq, vga_irq, cam_irq, ps2_irq;

  // ==========================================================================
  // 2. 处理器核与虚拟内存 / 缓存子系统例化 (CPU + Sv32 MMU + I$ + D$)
  // ==========================================================================

  // 2.1 RV32IMA + Zicsr + Zicntr + Zifencei + S/U 特权级 5 级流水 CPU 核
  //   - ENABLE_SU=1   : 开启完整 M/S/U 三特权级与 Sv32 页表 CSR (satp/sstatus/stvec/...)
  //   - MTVEC_RESET   : 复位默认异常入口设为 0x8000_0100 (裸机快速自检友好)
  //   - BTB_IDX_BITS=7: 128 项分支目标缓冲，全 32-bit PC 空间标签 (BTB_PC_TOP=32) 兼容 Linux 虚拟地址
  rv32_cpu #(
    .ENABLE_SU    (1),
    .RESET_PC     (RESET_PC),
    .MTVEC_RESET  (32'h8000_0100),
    .BTB_IDX_BITS (7),
    .BTB_PC_TOP   (32)
  ) u_cpu (
    .clk             (clk),
    .rst             (rst),
    .ibus_req        (ibus_req),
    .ibus_addr       (ibus_addr),
    .ibus_kill       (ibus_kill),
    .ibus_hold       (ibus_hold),
    .ibus_rdata      (ibus_rdata),
    .ibus_valid      (ibus_valid),
    .ibus_fault      (ibus_fault),
    .ibus_page_fault (ibus_page_fault),
    .dbus_re         (dbus_re),
    .dbus_we         (dbus_we),
    .dbus_is_amo     (dbus_is_amo),
    .dbus_addr       (dbus_addr),
    .dbus_wdata      (dbus_wdata),
    .dbus_wstrb      (dbus_wstrb),
    .dbus_rdata      (dbus_rdata),
    .dbus_stall      (dbus_stall),
    .dbus_fault      (dbus_fault),
    .dbus_page_fault (dbus_page_fault),
    .dbus_l0_en      (dbus_l0_en),
    .dbus_l0_addr    (dbus_l0_addr),
    .dbus_fast_hit   (dbus_fast_hit),
    .dbus_fast_rdata (dbus_fast_rdata),
    .fencei_req      (fencei_req),
    .fencei_done     (fencei_done),
    .sfence_req      (sfence_req),
    .sfence_vaddr    (sfence_vaddr),
    .satp_flush      (satp_flush),
    .sfence_done     (sfence_done),
    .mmu_priv        (mmu_priv),
    .mmu_satp        (mmu_satp),
    .mmu_i_xlate_en  (mmu_i_xlate_en),
    .mmu_sum         (mmu_sum),
    .mmu_mxr         (mmu_mxr),
    .mmu_mprv        (mmu_mprv),
    .mmu_mpp         (mmu_mpp),
    .mtime_i         (mtime_val),
    .irq_sw          (irq_sw),
    .irq_timer       (irq_timer),
    .irq_ext         (irq_ext),
    .irq_sext        (irq_sext),
    .dbg_pc          (dbg_pc),
    .dbg_id_pc       (dbg_id_pc),
    .dbg_instr       (dbg_instr),
    .dbg_illegal     (dbg_illegal),
    .dbg_raddr       (5'd0),
    .dbg_rdata       (),
    .dbg_mem_we      (),
    .dbg_mem_addr    (),
    .dbg_mem_wdata   (),
    .dbg_stall       (),
    .dbg_redirect    ()
  );

  // 2.2 标准 RISC-V Sv32 MMU (8 项主 ITLB + 8 项主 DTLB + 0 拍微型 TLB + 2 级硬件 PTW)
  //   - 为 L0D 快读口提供独立的 l0_va -> l0_utlb_ok/ppn 并发翻译通路；
  //   - 硬件 PTW 只读端口 (ptw_*) 直接连入 u_dcache，使得 Linux 更新页表后仅需 SFENCE.VMA
  //     即可被 PTW 看到最新回写脏行中的 PTE，无需刷洗整个 D-Cache!
  sv32_mmu #(
    .ITLB_ENTRIES (8),
    .DTLB_ENTRIES (8),
    .ITLB_IDX_W   (3),
    .DTLB_IDX_W   (3)
  ) u_mmu (
    .clk             (clk),
    .rst             (rst),
    .mmu_priv        (mmu_priv),
    .mmu_satp        (mmu_satp),
    .mmu_i_xlate_en  (mmu_i_xlate_en),
    .mmu_sum         (mmu_sum),
    .mmu_mxr         (mmu_mxr),
    .mmu_mprv        (mmu_mprv),
    .mmu_mpp         (mmu_mpp),
    .sfence_req      (sfence_req),
    .sfence_vaddr    (sfence_vaddr),
    .satp_flush      (satp_flush),
    .sfence_done     (sfence_done),
    .ic_va           (ic_va),
    .i_xlate_en      (i_xlate_en),
    .i_utlb_hit      (i_utlb_hit),
    .i_utlb_perm_ok  (i_utlb_perm_ok),
    .i_utlb_super    (i_utlb_super),
    .i_utlb_ppn_raw  (i_utlb_ppn_raw),
    .i_utlb_ppn      (i_utlb_ppn),
    .itlb_miss_req   (itlb_miss_req),
    .itlb_miss_va    (itlb_miss_va),
    .itlb_miss_kill  (itlb_miss_kill),
    .itlb_serving    (itlb_serving),
    .itlb_resp_valid (itlb_resp_valid),
    .itlb_resp_pf    (itlb_resp_pf),
    .itlb_resp_af    (itlb_resp_af),
    .dc_va           (dbus_addr),
    .dc_we           (dbus_we),
    .dc_is_amo       (dbus_is_amo),
    .d_xlate_en      (d_xlate_en),
    .d_utlb_hit      (d_utlb_hit),
    .d_utlb_perm_ok  (d_utlb_perm_ok),
    .d_utlb_ppn      (d_utlb_ppn),
    .l0_va           (dbus_l0_addr),
    .l0_utlb_ok      (l0_utlb_ok),
    .l0_utlb_ppn     (l0_utlb_ppn),
    .dtlb_miss_req   (dtlb_miss_req),
    .dtlb_miss_va    (dtlb_miss_va),
    .dtlb_miss_we    (dtlb_miss_we),
    .dtlb_miss_amo   (dtlb_miss_amo),
    .dtlb_resp_valid (dtlb_resp_valid),
    .dtlb_resp_pa    (dtlb_resp_pa),
    .dtlb_resp_pf    (dtlb_resp_pf),
    .dtlb_resp_af    (dtlb_resp_af),
    .ptw_req         (ptw_req),
    .ptw_addr        (ptw_addr),
    .ptw_ack         (ptw_ack),
    .ptw_rdata       (ptw_rdata),
    .ptw_err         (ptw_err)
  );

  // 2.3 8 KB 2 路 VIPT 指令缓存 (接 soc_bus Master 1; FENCE.I 时由 u_dcache 先清脏行再触发 icache_flush)
  icache u_icache (
    .clk             (clk),
    .rst             (rst),
    .flush_all       (icache_flush),
    .ibus_req        (ibus_req),
    .ibus_addr       (ibus_addr),
    .ibus_kill       (ibus_kill),
    .ibus_hold       (ibus_hold),
    .ibus_rdata      (ibus_rdata),
    .ibus_valid      (ibus_valid),
    .ibus_fault      (ibus_fault),
    .ibus_page_fault (ibus_page_fault),
    .ic_va           (ic_va),
    .i_xlate_en      (i_xlate_en),
    .i_utlb_hit      (i_utlb_hit),
    .i_utlb_perm_ok  (i_utlb_perm_ok),
    .i_utlb_super    (i_utlb_super),
    .i_utlb_ppn_raw  (i_utlb_ppn_raw),
    .i_utlb_ppn      (i_utlb_ppn),
    .itlb_miss_req   (itlb_miss_req),
    .itlb_miss_va    (itlb_miss_va),
    .itlb_miss_kill  (itlb_miss_kill),
    .itlb_serving    (itlb_serving),
    .itlb_resp_valid (itlb_resp_valid),
    .itlb_resp_pf    (itlb_resp_pf),
    .itlb_resp_af    (itlb_resp_af),
    .mem_req         (ic_req),
    .mem_we          (ic_we),
    .mem_addr        (ic_addr),
    .mem_wdata       (ic_wdata),
    .mem_wstrb       (ic_wstrb),
    .mem_ack         (ic_ack),
    .mem_rdata       (ic_rdata),
    .mem_err         (ic_err)
  );

  // 2.4 8 KB 2 路 VIPT 回写数据缓存 + 256 B 0 拍 L0D + 一致性 PTW 读口 (接 soc_bus Master 0 高优先级)
  dcache u_dcache (
    .clk             (clk),
    .rst             (rst),
    .dbus_re         (dbus_re),
    .dbus_we         (dbus_we),
    .dbus_is_amo     (dbus_is_amo),
    .dbus_addr       (dbus_addr),
    .dbus_wdata      (dbus_wdata),
    .dbus_wstrb      (dbus_wstrb),
    .dbus_rdata      (dbus_rdata),
    .dbus_stall      (dbus_stall),
    .dbus_fault      (dbus_fault),
    .dbus_page_fault (dbus_page_fault),
    .dbus_l0_en      (dbus_l0_en),
    .dbus_l0_addr    (dbus_l0_addr),
    .dbus_fast_hit   (dbus_fast_hit),
    .dbus_fast_rdata (dbus_fast_rdata),
    .fencei_req      (fencei_req),
    .sfence_req      (sfence_req),
    .fencei_done     (fencei_done),
    .icache_flush    (icache_flush),
    .d_xlate_en      (d_xlate_en),
    .d_utlb_hit      (d_utlb_hit),
    .d_utlb_perm_ok  (d_utlb_perm_ok),
    .d_utlb_ppn      (d_utlb_ppn),
    .l0_utlb_ok      (l0_utlb_ok),
    .l0_utlb_ppn     (l0_utlb_ppn),
    .dtlb_miss_req   (dtlb_miss_req),
    .dtlb_miss_va    (dtlb_miss_va),
    .dtlb_miss_we    (dtlb_miss_we),
    .dtlb_miss_amo   (dtlb_miss_amo),
    .dtlb_resp_valid (dtlb_resp_valid),
    .dtlb_resp_pa    (dtlb_resp_pa),
    .dtlb_resp_pf    (dtlb_resp_pf),
    .dtlb_resp_af    (dtlb_resp_af),
    .ptw_req         (ptw_req),
    .ptw_addr        (ptw_addr),
    .ptw_ack         (ptw_ack),
    .ptw_rdata       (ptw_rdata),
    .ptw_err         (ptw_err),
    .mem_req         (dc_req),
    .mem_we          (dc_we),
    .mem_addr        (dc_addr),
    .mem_wdata       (dc_wdata),
    .mem_wstrb       (dc_wstrb),
    .mem_ack         (dc_ack),
    .mem_rdata       (dc_rdata),
    .mem_err         (dc_err)
  );

  // ==========================================================================
  // 3. 统一物理总线互联 (m0=D-Cache 高优先级, m1=I-Cache; Slave 0..9 全地址译码)
  // ==========================================================================
  soc_bus u_bus (
    .clk         (clk),
    .rst         (rst),
    .m0_req      (dc_req),
    .m0_we       (dc_we),
    .m0_addr     (dc_addr),
    .m0_wdata    (dc_wdata),
    .m0_wstrb    (dc_wstrb),
    .m0_ack      (dc_ack),
    .m0_rdata    (dc_rdata),
    .m0_err      (dc_err),
    .m1_req      (ic_req),
    .m1_we       (ic_we),
    .m1_addr     (ic_addr),
    .m1_wdata    (ic_wdata),
    .m1_wstrb    (ic_wstrb),
    .m1_ack      (ic_ack),
    .m1_rdata    (ic_rdata),
    .m1_err      (ic_err),
    .rom_req     (rom_req),
    .rom_addr    (rom_addr),
    .rom_ack     (rom_ack),
    .rom_rdata   (rom_rdata),
    .clint_req   (clint_req),
    .clint_we    (clint_we),
    .clint_addr  (clint_addr),
    .clint_wdata (clint_wdata),
    .clint_wstrb (clint_wstrb),
    .clint_ack   (clint_ack),
    .clint_rdata (clint_rdata),
    .plic_req    (plic_req),
    .plic_we     (plic_we),
    .plic_addr   (plic_addr),
    .plic_wdata  (plic_wdata),
    .plic_wstrb  (plic_wstrb),
    .plic_ack    (plic_ack),
    .plic_rdata  (plic_rdata),
    .uart_req    (uart_req),
    .uart_we     (uart_we),
    .uart_addr   (uart_addr),
    .uart_wdata  (uart_wdata),
    .uart_wstrb  (uart_wstrb),
    .uart_ack    (uart_ack),
    .uart_rdata  (uart_rdata),
    .spi_req     (spi_req),
    .spi_we      (spi_we),
    .spi_addr    (spi_addr),
    .spi_wdata   (spi_wdata),
    .spi_wstrb   (spi_wstrb),
    .spi_ack     (spi_ack),
    .spi_rdata   (spi_rdata),
    .vga_req     (vga_req),
    .vga_we      (vga_we),
    .vga_addr    (vga_addr),
    .vga_wdata   (vga_wdata),
    .vga_wstrb   (vga_wstrb),
    .vga_ack     (vga_ack),
    .vga_rdata   (vga_rdata),
    .cam_req     (cam_req),
    .cam_we      (cam_we),
    .cam_addr    (cam_addr),
    .cam_wdata   (cam_wdata),
    .cam_wstrb   (cam_wstrb),
    .cam_ack     (cam_ack),
    .cam_rdata   (cam_rdata),
    .gpio_req    (gpio_req),
    .gpio_we     (gpio_we),
    .gpio_addr   (gpio_addr),
    .gpio_wdata  (gpio_wdata),
    .gpio_wstrb  (gpio_wstrb),
    .gpio_ack    (gpio_ack),
    .gpio_rdata  (gpio_rdata),
    .ps2_req     (ps2_req),
    .ps2_we      (ps2_we),
    .ps2_addr    (ps2_addr),
    .ps2_wdata   (ps2_wdata),
    .ps2_wstrb   (ps2_wstrb),
    .ps2_ack     (ps2_ack),
    .ps2_rdata   (ps2_rdata),
    .uart1_req   (uart1_req),
    .uart1_we    (uart1_we),
    .uart1_addr  (uart1_addr),
    .uart1_wdata (uart1_wdata),
    .uart1_wstrb (uart1_wstrb),
    .uart1_ack   (uart1_ack),
    .uart1_rdata (uart1_rdata),
    .ram_req     (ram_req),
    .ram_we      (ram_we),
    .ram_addr    (ram_addr),
    .ram_wdata   (ram_wdata),
    .ram_wstrb   (ram_wstrb),
    .ram_ack     (ram_ack),
    .ram_rdata   (ram_rdata),
    .ram_err     (ram_err)
  );

  // ==========================================================================
  // 4. 系统核心从设备 (BootROM + CLINT + PLIC)
  // ==========================================================================

  // 4.1 Slave 0: 16 KB 片上只读 BootROM (0x0000_1000 .. 0x0000_4FFF)
  bootrom #(.BASE(`SOC_ROM_BASE), .BYTES(16384)) u_bootrom (
    .clk   (clk),
    .rst   (rst),
    .req   (rom_req),
    .addr  (rom_addr),
    .ack   (rom_ack),
    .rdata (rom_rdata)
  );

  // 4.2 Slave 1: 标准 SiFive CLINT (0x0200_0000, 输出 64-bit mtime 与核内 MSIP/MTIP 中断)
  clint #(.TICK_DIV(CLINT_TICK_DIV)) u_clint (
    .clk       (clk),
    .rst       (rst),
    .req       (clint_req),
    .we        (clint_we),
    .addr      (clint_addr),
    .wdata     (clint_wdata),
    .wstrb     (clint_wstrb),
    .ack       (clint_ack),
    .rdata     (clint_rdata),
    .mtime_o   (mtime_val),
    .irq_sw    (irq_sw),
    .irq_timer (irq_timer)
  );

  // 4.3 Slave 2: 标准最小 RISC-V PLIC (0x0C00_0000, 7 路外部中断源汇入 -> M/S 双上下文输出)
  //   irq_src 位序严格对应 PLIC Source 7..1:
  //     [6:5]=ext_irq_in[1:0] (Src 7..6), [4]=ps2_irq (Src 5), [3]=cam_irq (Src 4),
  //     [2]=vga_irq (Src 3), [1]=spi_irq (Src 2), [0]=uart_irq (Src 1)
  plic u_plic (
    .clk      (clk),
    .rst      (rst),
    .req      (plic_req),
    .we       (plic_we),
    .addr     (plic_addr),
    .wdata    (plic_wdata),
    .wstrb    (plic_wstrb),
    .ack      (plic_ack),
    .rdata    (plic_rdata),
    .irq_src  ({ext_irq_in[1], (ext_irq_in[0] | uart1_irq), ps2_irq, cam_irq, vga_irq, spi_irq, uart_irq}),
    .irq_ext  (irq_ext),
    .irq_sext (irq_sext)
  );

  // ==========================================================================
  // 5. 片上外设子系统 (UART0 / UART1 / SPI / VGA / GPIO / PS2 / 7-Seg / OV5640)
  // ==========================================================================

  // 5.1 Slave 3: NS16550A 标准串口 0 (0x1000_0000, PLIC Source 1, 256B TX + 4KB BRAM RX FIFO)
  uart_16550 #(.CLK_HZ(CLK_HZ), .BAUD_HZ(BAUD_HZ), .FIFO_AW(8), .RX_FIFO_AW(12)) u_uart (
    .clk           (clk),
    .rst           (rst),
    .req           (uart_req),
    .we            (uart_we),
    .addr          (uart_addr),
    .wdata         (uart_wdata),
    .wstrb         (uart_wstrb),
    .ack           (uart_ack),
    .rdata         (uart_rdata),
    .uart_txd      (uart_txd),
    .uart_rxd      (uart_rxd),
    .dtr_n         (),
    .rts_n         (),
    .aux_in        (4'hF),
    .irq_o         (uart_irq),
    .tx_push_pulse (uart_tx_pulse),
    .tx_push_byte  (uart_tx_byte)
  );

  // 5.1b Slave 10: NS16550A 串口 1 (0x1000_6000, PLIC Source 6, 256B TX + 4KB BRAM RX -> Pmod JD ESP8266)
  uart_16550 #(.CLK_HZ(CLK_HZ), .BAUD_HZ(BAUD_HZ), .FIFO_AW(8), .RX_FIFO_AW(12)) u_uart1 (
    .clk           (clk),
    .rst           (rst),
    .req           (uart1_req),
    .we            (uart1_we),
    .addr          (uart1_addr),
    .wdata         (uart1_wdata),
    .wstrb         (uart1_wstrb),
    .ack           (uart1_ack),
    .rdata         (uart1_rdata),
    .uart_txd      (uart1_txd),
    .uart_rxd      (uart1_rxd),
    .dtr_n         (uart1_dtr_n),
    .rts_n         (uart1_rts_n),
    .aux_in        (uart1_aux_in),
    .irq_o         (uart1_irq),
    .tx_push_pulse (),
    .tx_push_byte  ()
  );

  // 5.2 Slave 4: SPI Mode 0 microSD 控制器 (0x1000_1000, PLIC Source 2)
  spi_master #(.DEFAULT_DIV(SPI_DEFAULT_DIV)) u_spi (
    .clk      (clk),
    .rst      (rst),
    .req      (spi_req),
    .we       (spi_we),
    .addr     (spi_addr),
    .wdata    (spi_wdata),
    .wstrb    (spi_wstrb),
    .ack      (spi_ack),
    .rdata    (spi_rdata),
    .spi_sck  (spi_sck),
    .spi_mosi (spi_mosi),
    .spi_miso (spi_miso),
    .spi_cs_n (spi_cs_n),
    .sd_reset (sd_reset),
    .sd_cd_n  (sd_cd_n),
    .irq_o    (spi_irq)
  );

  // 5.3 Slave 5: 640×480@60Hz VGA 控制器 (0x1000_2000, PLIC Source 3; 跨 clk <-> vga_clk 双时钟域)
  vga_ctrl u_vga (
    .sys_clk        (clk),
    .sys_rst        (rst),
    .req            (vga_req),
    .we             (vga_we),
    .addr           (vga_addr),
    .wdata          (vga_wdata),
    .wstrb          (vga_wstrb),
    .ack            (vga_ack),
    .rdata          (vga_rdata),
    .irq_o          (vga_irq),
    .dma_en_o       (vga_dma_en),
    .fb_base_o      (vga_fb_base),
    .dma_underrun_i (vga_dma_underrun),
    .vga_clk        (vga_clk),
    .vga_rst        (vga_rst),
    .px_active      (vga_px_active),
    .px_x           (vga_px_x),
    .px_y           (vga_px_y),
    .px_rgb565      (vga_px_rgb565),
    .vga_r          (vga_r),
    .vga_g          (vga_g),
    .vga_b          (vga_b),
    .vga_hs         (vga_hs),
    .vga_vs         (vga_vs)
  );

  // 5.4 Slave 7: 29-bit 板载 GPIO (LED[15:0]+SW[7:0]+BTN[4:0]) + 7 段数码管软件覆写寄存器 (0x1000_4000)
  gpio_mmio #(.WIDTH(29)) u_gpio (
    .clk            (clk),
    .rst            (rst),
    .req            (gpio_req),
    .we             (gpio_we),
    .addr           (gpio_addr),
    .wdata          (gpio_wdata),
    .wstrb          (gpio_wstrb),
    .ack            (gpio_ack),
    .rdata          (gpio_rdata),
    .gpio_in        (gpio_in),
    .gpio_out       (gpio_out),
    .gpio_oe        (gpio_oe),
    .seg_val        (seg_val),
    .seg_sw_en      (seg_sw_en),
    .seg_dp_mask    (seg_dp_mask),
    .seg_blank_mask (seg_blank_mask)
  );

  // 5.5 Slave 8: USB-HID -> PS/2 键盘控制器 (0x1000_5000, PLIC Source 5, 兼容 Linux altr,ps2-1.0)
  //   协议定时参数按 CLK_HZ 自动缩放，确保 75 MHz 仿真与 100 MHz 实板下均满足 PS/2 电气规范:
  //     - INHIBIT_CYCLES    : >= 100 us (+500 周期裕量) 主机拉低 CLK 抑制时长
  //     - TIMEOUT_CYCLES    : 20 ms 发送握手总超时
  //     - RX_TIMEOUT_CYCLES : 500 us 接收帧间残帧自恢复超时
  ps2_kbd #(
    .INHIBIT_CYCLES    ((CLK_HZ / 10000) + 500),
    .TIMEOUT_CYCLES    (CLK_HZ / 50),
    .RX_TIMEOUT_CYCLES (CLK_HZ / 2000)
  ) u_ps2 (
    .clk        (clk),
    .rst        (rst),
    .req        (ps2_req),
    .we         (ps2_we),
    .addr       (ps2_addr),
    .wdata      (ps2_wdata),
    .wstrb      (ps2_wstrb),
    .ack        (ps2_ack),
    .rdata      (ps2_rdata),
    .irq_o      (ps2_irq),
    .ps2_clk_i  (ps2_clk_i),
    .ps2_clk_oe (ps2_clk_oe),
    .ps2_dat_i  (ps2_dat_i),
    .ps2_dat_oe (ps2_dat_oe)
  );

  // 5.6 8 位七段数码管硬件状态监视器 (SCAN_BITS=17 -> 100 MHz 下 ~763 Hz 动态刷新，无肉眼闪烁)
  //   硬件实时 PC 监视 vs 软件覆写双模切换:
  //     - seg_sw_en == 0 (复位默认): 硬件直接显示 dbg_pc，并在第 4 位点亮小数点 (8'b0001_0000)
  //       形成 "XXXX.XXXX" 高低半字分隔，极大方便实板上电调试与卡死定位；
  //     - seg_sw_en == 1 (软件接管): 切换至 gpio_mmio 输出的 seg_val / seg_dp_mask / seg_blank_mask。
  seven_seg #(
    .SCAN_BITS (17)
  ) u_seven_seg (
    .clk         (clk),
    .rst         (rst),
    .disp_val    (seg_sw_en ? seg_val        : dbg_pc),
    .dp_mask     (seg_sw_en ? seg_dp_mask    : 8'b0001_0000),
    .blank_mask  (seg_sw_en ? seg_blank_mask : 8'h00),
    .seg_cathode (seg_cathode),
    .seg_dp      (seg_dp),
    .seg_an      (seg_an)
  );

  // 5.7 Slave 6: JA+JB Pmod OV5640 摄像头控制器 (0x1000_3000, PLIC Source 4; 跨 clk <-> cam_pclk)
  ov5640_capture #(
    .CLK_HZ  (CLK_HZ),
    .SCCB_HZ (SCCB_HZ)
  ) u_cam (
    .sys_clk         (clk),
    .sys_rst         (rst),
    .req             (cam_req),
    .we              (cam_we),
    .addr            (cam_addr),
    .wdata           (cam_wdata),
    .wstrb           (cam_wstrb),
    .ack             (cam_ack),
    .rdata           (cam_rdata),
    .irq_o           (cam_irq),
    .cam_pclk        (cam_pclk),
    .cam_vsync       (cam_vsync),
    .cam_href        (cam_href),
    .cam_d           (cam_d),
    .cam_pwdn        (cam_pwdn),
    .cam_rst_n       (cam_rst_n),
    .sio_c           (cam_sio_c),
    .sio_d_oe        (cam_sio_d_oe),
    .sio_d_in        (cam_sio_d_in),
    .stream_rd_en    (cam_stream_rd_en),
    .stream_rgb565   (cam_stream_rgb565),
    .stream_empty    (cam_stream_empty),
    .dma_en_o        (cam_dma_en),
    .dma_dbl_o       (cam_dma_dbl),
    .dma_vsync_inv_o (cam_dma_vsync_inv),
    .dma_byte_swap_o (cam_dma_byte_swap),
    .dma_base0_o     (cam_dma_base0),
    .dma_base1_o     (cam_dma_base1),
    .dma_done_tgl_i  (cam_dma_done_tgl),
    .dma_last_buf_i  (cam_dma_last_buf),
    .dma_ovf_tgl_i   (cam_dma_ovf_tgl),
    .dma_busy_i      (cam_dma_busy)
  );

endmodule
