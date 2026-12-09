`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// top_nexys4_ddr.v — Digilent Nexys 4 DDR (xc7a100tcsg324-1) 实板顶层 (纯 Verilog-2001)
// ============================================================================
// 【模块定位】
//   整机 RISC-V Linux-Ready SoC 的 FPGA 物理顶层封装，负责将板载晶振、128 MB DDR2、
//   VGA、OV5640 双 Pmod 摄像头、microSD、UART、PS/2 键盘、七段数码管与按键/开关/LED
//   整合为统一的多时钟域硬件平台，运行目标为 Artix-7 xc7a100tcsg324-1 @ 100 MHz 主频。
//
// 【全芯片 4 主工作时钟域 + 参考/外设时钟架构图】
//
//   板载 100 MHz 晶振 (E3)
//          |
//          v
//   +-----------------------------------------------------------------------+
//   |            clk_wiz_0 (MMCM, VCO = 1200 MHz 精确整数分频)                |
//   +------+-------------------+-------------------+------------------------+
//          | ÷6                | ÷12               | ÷48                    | ÷50
//          v                   v                   v                        v
//   [clk_200m: 200 MHz]  [clk_100m: 100 MHz]  [clk_25m: 25 MHz]      [clk_24m: 24 MHz]
//          |                   |                   |                        |
//          v                   |                   |                        v
//   +---------------+          |                   |                [ODDR 专用转发原语]
//   | mig_7series_0 |          |                   |                  -> CAM_XCLK 引脚
//   | 128MB DDR2    |          |                   |                  (50%占空比低抖动)
//   | 300MHz 4:1PHY |          |                   |                        |
//   +-------+-------+          |                   |                  (OV5640 传感器)
//           | ui_clk           |                   |                        |
//           v (75 MHz)         |                   |                        v
//   ====== 域②: 75MHz ======  === 域①: 100MHz ===  === 域③: 25MHz ===  === 域④: ~24MHz ===
//   [mig_ddr2_bridge] <=(AFIFO)=> [rv32_soc]       [vga_ctrl 前端]     [CAM_PCLK 输入]
//     |  (128-bit)    |        CPU / I&D$ / MMU     640×480@60Hz           |
//     |               |        CLINT / PLIC / UART     ^                   |
//     |               |        SPI / PS2 / GPIO / 7SEG | (px_rgb565)       |
//     |               |                                |                   |
//     +<-- dma_rd_* --+--- [vga_dma (128×128b AFIFO)] -+                   |
//     |               |     75MHz -> 25MHz 无撕裂读DMA                     |
//     |               |                                                    |
//     +<-- dma_wr_* --+--- [cam_dma (128×130b AFIFO)] <--------------------+
//                           ~24MHz -> 75MHz 双缓冲写DMA (旁路 100MHz CPU!)
//
//   说明: 4 大功能数据时钟域为:
//     - 域① clk_100m (100 MHz): rv32_soc 主核、Cache 与全部 MMIO 外设控制面
//     - 域② ui_clk   ( 75 MHz): MIG DDR2 原生接口、mig_ddr2_bridge MIG 侧、vga_dma/cam_dma 后端
//     - 域③ clk_25m  ( 25 MHz): vga_ctrl 扫描发生器、vga_dma 像素解包前端
//     - 域④ CAM_PCLK (~24 MHz): OV5640 外部源同步像素时钟，驱动 cam_dma/ov5640_capture 采集前端
//     (另有 clk_200m 专供 MIG PHY 参考时钟，clk_24m 经 ODDR 输出至 OV5640 XCLK)
//
// 【板载硬件诊断 LED[15:0] 与 GPIO 接管映射】
//   - 当软件未置位 GPIO DIROUT[i] (gpio_oe[i]==0，上电默认) 时，LED[i] 显示实时硬件诊断:
//       * LED[0]    : DDR2 物理层校准完成 (init_calib_complete)
//       * LED[1]    : MMCM clk_wiz_0 时钟锁定 (mmcm_locked)
//       * LED[2]    : clk_100m 硬件心跳闪烁 (100e6 / 2^26 ≈ 1.49 Hz)
//       * LED[14:3] : SW[0]=0 显示当前指令地址 dbg_pc[15:4]；SW[0]=1 显示 dbg_pc[27:16]
//       * LED[15]   : dbg_illegal 未捕获非法指令锁存告警
//   - 当软件将 GPIO DIROUT[i] 置 1 时，对应 LED[i] 立即按位切换为软件输出 gpio_out[i]！
// ============================================================================

module top_nexys4_ddr (
  // ---- 板载主时钟与复位按键 ----
  input  wire        CLK100MHZ,         // Nexys 4 DDR 100 MHz 单端晶振输入 (引脚 E3)
  input  wire        CPU_RESETN,        // 板载红色复位键 (低有效，按下为 0)

  // ---- 人机交互外设: 8 拨码开关 / 5 方向按键 / 16 指示 LED ----
  input  wire [7:0]  SW,                // 拨码开关 (SW[0] 兼作 LED PC 高低段切换)
  input  wire        BTNC,              // 中央按键 (高有效)
  input  wire        BTNU,              // 上方向按键 (高有效)
  input  wire        BTNL,              // 左方向按键 (高有效)
  input  wire        BTNR,              // 右方向按键 (高有效)
  input  wire        BTND,              // 下方向按键 (高有效)
  output wire [15:0] LED,               // 16 路绿色 LED (默认硬件诊断，支持 GPIO 按位接管)

  // ---- 8 位共阳极七段数码管 (段选与位选均为低电平有效) ----
  output wire        CA,                // 段 A (低有效点亮)
  output wire        CB,                // 段 B
  output wire        CC,                // 段 C
  output wire        CD,                // 段 D
  output wire        CE,                // 段 E
  output wire        CF,                // 段 F
  output wire        CG,                // 段 G
  output wire        DP,                // 小数点 DP (低有效点亮)
  output wire [7:0]  AN,                // 8 位数码管阳极扫描选通 (低有效)

  // ---- USB-HID -> PS/2 键盘接口 (经板载 PIC24F 桥接芯片，开漏双向) ----
  inout  wire        PS2_CLK,           // PS/2 时钟线 (开漏 + 上拉)
  inout  wire        PS2_DATA,          // PS/2 数据线 (开漏 + 上拉)

  // ---- USB-UART 串口 0 (板载 FT2232HQ，兼容 Linux 8250/NS16550A 驱动) ----
  // 注意 Digilent 原理图命名以 FTDI 芯片视角定义:
  //   UART_TXD_IN  = FTDI 发送 -> FPGA 接收 (连 u_soc.uart_rxd)
  //   UART_RXD_OUT = FPGA 发送 -> FTDI 接收 (连 u_soc.uart_txd)
  input  wire        UART_TXD_IN,
  output wire        UART_RXD_OUT,

  // ---- Pmod JD ESP-01 / ESP8266 无线协处理器串口 1 (0x1000_6000, 256B FIFO) ----
  // 实板线序 (用户实连确认):
  //   ESP TXD   -> JD1 (H4) -> FPGA 输入 ESP_UART_RXD
  //   ESP CH_PD -> JD2 (H1) -> FPGA 输出 ESP_CH_PD  (默认高电平使能, ~MCR[1])
  //   ESP RST   -> JD3 (G1) -> FPGA 输出 ESP_RST_N  (默认高电平运行, ~MCR[0])
  //   ESP RXD   -> JD9 (G2) -> FPGA 输出 ESP_UART_TXD
  //   JD4/JD7/JD8/JD10 -> ESP_JD_PU (高阻 + 片内 PULLUP，防止 Vivado 未用脚默认下拉拉低 GPIO0/GPIO2!)
  input  wire        ESP_UART_RXD,
  output wire        ESP_UART_TXD,
  output wire        ESP_CH_PD,
  output wire        ESP_RST_N,
  input  wire [3:0]  ESP_JD_PU,

  // ---- 板载 microSD 卡槽 (SPI Mode 0 接法) ----
  output wire        SD_RESET,          // 卡槽电源复位控制 (高有效断电，低有效上电)
  input  wire        SD_CD,             // 卡插入检测 (Card Detect，低有效表示已插卡)
  output wire        SD_SCK,            // SPI 串行时钟 (Mode 0: CPOL=0, CPHA=0)
  output wire        SD_CMD,            // SPI MOSI (主机发往 SD 卡)
  inout  wire [3:0]  SD_DAT,            // [0]=MISO(输入高阻), [1:2]=闲置拉高, [3]=CS_N

  // ---- 12-bit RGB444 模拟 VGA 接口 (640×480@60Hz) ----
  output wire [3:0]  VGA_R,             // 4-bit 红色电阻网络 DAC 输出
  output wire [3:0]  VGA_G,             // 4-bit 绿色电阻网络 DAC 输出
  output wire [3:0]  VGA_B,             // 4-bit 蓝色电阻网络 DAC 输出
  output wire        VGA_HS,            // 行同步脉冲 (负极性)
  output wire        VGA_VS,            // 场同步脉冲 (负极性)

  // ---- 双 Pmod (JA+JB) OV5640 摄像头接口 ----
  input  wire [7:0]  CAM_D,             // 8-bit DVP 并行像素数据
  input  wire        CAM_VSYNC,         // 场同步输入
  input  wire        CAM_HREF,          // 行有效输入
  input  wire        CAM_PCLK,          // 传感器源同步像素时钟输入 (~24 MHz)
  output wire        CAM_XCLK,          // 送往 OV5640 的 24 MHz 主时钟 (ODDR 输出)
  output wire        CAM_SIOC,          // SCCB 时钟线 (开漏，由 XDC PULLUP 拉高)
  inout  wire        CAM_SIOD,          // SCCB 数据线 (开漏双向，由 XDC PULLUP 拉高)
  output wire        CAM_RST_N,         // 传感器硬复位 (低有效)
  output wire        CAM_PWDN,          // 传感器休眠断电 (高有效)

  // ---- 板载 128 MB DDR2 SDRAM (MT47H64M16HR-25E, 接 MIG 7 Series 物理引脚) ----
  inout  wire [15:0] ddr2_dq,           // 16-bit DDR2 双向数据总线
  inout  wire [1:0]  ddr2_dqs_n,        // 差分数据选通负极性 (每 8-bit 一组)
  inout  wire [1:0]  ddr2_dqs_p,        // 差分数据选通正极性
  output wire [12:0] ddr2_addr,         // 行/列复用地址线 (A0..A12)
  output wire [2:0]  ddr2_ba,           // Bank 地址 (8 Banks)
  output wire        ddr2_ras_n,        // 行地址选通 (低有效)
  output wire        ddr2_cas_n,        // 列地址选通 (低有效)
  output wire        ddr2_we_n,         // 写使能 (低有效)
  output wire [0:0]  ddr2_ck_p,         // 差分内存时钟正极 (300 MHz)
  output wire [0:0]  ddr2_ck_n,         // 差分内存时钟负极
  output wire [0:0]  ddr2_cke,          // 时钟使能
  output wire [0:0]  ddr2_cs_n,         // 片选 (低有效)
  output wire [1:0]  ddr2_dm,           // 数据掩码 (每字节 1 位)
  output wire [0:0]  ddr2_odt           // 片内端接使能 (On-Die Termination)
);

  // ==========================================================================
  // 1. 时钟管理 (Vivado Clocking Wizard MMCM) 与 ODDR 洁净时钟转发
  // ==========================================================================
  // clk_wiz_0 将 100 MHz 晶振倍频至 VCO = 1200 MHz，再精确整数分频出 4 路低抖动全局时钟:
  //   - clk_200m (÷6  = 200 MHz): MIG DDR2 参考/系统时钟 (含 IDELAYCTRL 200 MHz 基准)
  //   - clk_100m (÷12 = 100 MHz): rv32_soc CPU/Cache/MMIO 主频
  //   - clk_25m  (÷48 =  25 MHz): VGA 640×480@60Hz 像素时钟
  //   - clk_24m  (÷50 =  24 MHz): OV5640 传感器外部输入时钟 XCLK
  wire clk_200m;
  wire clk_100m;
  wire clk_40m;
  wire clk_24m;
  wire mmcm_locked;

  clk_wiz_0 u_clk_wiz (
    .clk_in1  (CLK100MHZ),
    .resetn   (CPU_RESETN),
    .clk_200m (clk_200m),
    .clk_40m  (clk_40m),
    .clk_24m  (clk_24m),
    .clk_100m (clk_100m),
    .locked   (mmcm_locked)
  );

`ifdef SYNTHESIS
  // Xilinx 7-Series 标准时钟转发 (Clock Forwarding) 做法:
  //   为什么不能直接写 assign CAM_XCLK = clk_24m？
  //   全局时钟树 (BUFG) 无法直接连向普通输出管脚；直接连接会迫使时钟信号离开专用时钟网、
  //   走普通布线资源到达 IOB，带来严重占空比畸变、随机抖动与 Vivado DRC 告警。
  //   在 IOB 内例化 ODDR (D1=1 上升沿输出 1，D2=0 下降沿输出 0) 可让 clk_24m 全程停留在
  //   专用低偏斜时钟树上，向 OV5640 内部 PLL 输出干净的 50% 占空比 24 MHz 参考时钟！
  ODDR #(
    .DDR_CLK_EDGE ("OPPOSITE_EDGE"),
    .INIT         (1'b0),
    .SRTYPE       ("SYNC")
  ) u_cam_xclk_oddr (
    .Q  (CAM_XCLK),
    .C  (clk_24m),
    .CE (1'b1),
    .D1 (1'b1),
    .D2 (1'b0),
    .R  (1'b0),
    .S  (1'b0)
  );
`else
  // 行为仿真分支无需引入 Xilinx UNISIM 原语库，直接透传 24 MHz 时钟
  assign CAM_XCLK = clk_24m;
`endif

  // ==========================================================================
  // 2. MIG 7 Series 128 MB DDR2 控制器 (Native App 128-bit 接口 @ 75 MHz)
  // ==========================================================================
  // MIG 复位同步 (低有效 sys_rst 同步至 clk_200m):
  //   按下 CPU_RESETN 时立即异步拉低复位；释放按键后须等 MMCM 锁定 (mmcm_locked==1)
  //   再经 2-FF ASYNC_REG 同步释放，确保 MIG 接收到稳定 200 MHz 时钟才开始 DDR2 初始化。
  (* ASYNC_REG = "TRUE" *) reg [1:0] mig_rstn_sync;
  always @(posedge clk_200m or negedge CPU_RESETN) begin
    if (!CPU_RESETN) mig_rstn_sync <= 2'b00;
    else             mig_rstn_sync <= {mig_rstn_sync[0], mmcm_locked};
  end
  wire mig_sys_rstn = mig_rstn_sync[1];

  // MIG Native App 接口信号 (ui_clk = 75 MHz = 300 MHz DDR2 / 4:1 PHY 比例):
  //   - app_addr[26:0]    : 16-bit 字地址 (128 MB = 64M × 16-bit，BL8 对齐每次突发增量 8)
  //   - app_cmd[2:0]      : 3'b000 = Write, 3'b001 = Read
  //   - app_en / app_rdy  : 命令通道握手 (同拍为高则命令被接纳)
  //   - app_wdf_*         : 128-bit 写数据通道 (16-bit 低有效掩码 + wren/end/rdy 握手)
  //   - app_rd_data*      : 128-bit 读数据返回通道 (app_rd_data_valid 有效脉冲)
  wire         ui_clk;
  wire         ui_clk_sync_rst;
  wire         init_calib_complete;

  wire [26:0]  app_addr;
  wire [2:0]   app_cmd;
  wire         app_en;
  wire         app_rdy;
  wire [127:0] app_wdf_data;
  wire [15:0]  app_wdf_mask;
  wire         app_wdf_wren;
  wire         app_wdf_end;
  wire         app_wdf_rdy;
  wire [127:0] app_rd_data;
  wire         app_rd_data_end;
  wire         app_rd_data_valid;

  mig_7series_0 u_mig_ddr2 (
    .ddr2_dq             (ddr2_dq),
    .ddr2_dqs_n          (ddr2_dqs_n),
    .ddr2_dqs_p          (ddr2_dqs_p),
    .ddr2_addr           (ddr2_addr),
    .ddr2_ba             (ddr2_ba),
    .ddr2_ras_n          (ddr2_ras_n),
    .ddr2_cas_n          (ddr2_cas_n),
    .ddr2_we_n           (ddr2_we_n),
    .ddr2_ck_p           (ddr2_ck_p),
    .ddr2_ck_n           (ddr2_ck_n),
    .ddr2_cke            (ddr2_cke),
    .ddr2_cs_n           (ddr2_cs_n),
    .ddr2_dm             (ddr2_dm),
    .ddr2_odt            (ddr2_odt),
    .sys_clk_i           (clk_200m),
    .sys_rst             (mig_sys_rstn),
    .app_addr            (app_addr),
    .app_cmd             (app_cmd),
    .app_en              (app_en),
    .app_wdf_data        (app_wdf_data),
    .app_wdf_end         (app_wdf_end),
    .app_wdf_mask        (app_wdf_mask),
    .app_wdf_wren        (app_wdf_wren),
    .app_rd_data         (app_rd_data),
    .app_rd_data_end     (app_rd_data_end),
    .app_rd_data_valid   (app_rd_data_valid),
    .app_rdy             (app_rdy),
    .app_wdf_rdy         (app_wdf_rdy),
    // 自动刷新与 ZQ 校准均由 MIG 内部定时器托管，用户手动维护请求常拉低
    .app_sr_req          (1'b0),
    .app_sr_active       (),
    .app_ref_req         (1'b0),
    .app_ref_ack         (),
    .app_zq_req          (1'b0),
    .app_zq_ack          (),
    .ui_clk              (ui_clk),
    .ui_clk_sync_rst     (ui_clk_sync_rst),
    .device_temp_i       (12'd0),
    .init_calib_complete (init_calib_complete)
  );

  // ==========================================================================
  // 3. 多时钟域复位同步器 (异步置位、同步释放 + 高扇出复位树缓冲)
  // ==========================================================================
  // (A) SoC 主时钟域 (clk_100m = 100 MHz):
  //     必须等待 MMCM 锁定、MIG 脱离复位且 DDR2 校准完成 (init_calib_complete==1) 才释放 CPU，
  //     确保 BootROM 第一条指令执行时 DDR2 已 100% 就绪。
  //
  //     【100 MHz 时序收敛关键设计: 为什么要在 2-FF ASYNC_REG 后再串 1 级 soc_rst_buf？】
  //     标记 (* ASYNC_REG = "TRUE" *) 的触发器会被 Vivado 强制锁死在单个 Slice 内、绝对禁止复制！
  //     如果直接用 soc_rst_sync[1] 驱动全芯片 ~4,881 个触发器的异步复位引脚，单 FF 扇出高达近 5,000，
  //     布线延迟轻松超过 10 ns 导致 100 MHz Reset Recovery/Removal 严重违例！
  //     后接 1 级普通寄存器 soc_rst_buf 并标 (* max_fanout = 256 *) 后，Vivado 会自动将其复制为
  //     约 20 份分布式复位驱动树就近摆放，轻松满足 100 MHz 全芯片复位时序收敛！
  wire soc_rst_raw = !CPU_RESETN || !mmcm_locked || ui_clk_sync_rst || !init_calib_complete;
  (* ASYNC_REG = "TRUE" *) reg [1:0] soc_rst_sync;
  (* max_fanout = 256 *)   reg       soc_rst_buf;
  always @(posedge clk_100m or posedge soc_rst_raw) begin
    if (soc_rst_raw) begin
      soc_rst_sync <= 2'b11;
      soc_rst_buf  <= 1'b1;
    end
    else begin
      soc_rst_sync <= {soc_rst_sync[0], 1'b0};
      soc_rst_buf  <= soc_rst_sync[1];
    end
  end
  wire soc_rst = soc_rst_buf;

  // (B) VGA 像素时钟域 (clk_25m = 25 MHz):
  //     刻意不依赖 init_calib_complete，使板卡上电只要 MMCM 锁定就能立刻点亮 8 色彩条，
  //     即便 DDR2 正在校准或调试阶段也能第一时间在显示器上确认 VGA 时钟与物理接线正常！
  wire vga_rst_raw = !CPU_RESETN || !mmcm_locked;
  (* ASYNC_REG = "TRUE" *) reg [1:0] vga_rst_sync;
  always @(posedge clk_40m or posedge vga_rst_raw) begin
    if (vga_rst_raw) vga_rst_sync <= 2'b11;
    else             vga_rst_sync <= {vga_rst_sync[0], 1'b0};
  end
  wire vga_rst = vga_rst_sync[1];

  // ==========================================================================
  // 4. 三路 DDR2 访存汇聚: 100 MHz CPU 桥 + 75 MHz VGA 读 DMA + 75 MHz 摄像头写 DMA
  // ==========================================================================
  // 互联线网声明:
  //   - ram_*       : rv32_soc <-> mig_ddr2_bridge (100 MHz 域，32-bit 访存通道)
  //   - vga_*       : rv32_soc.vga_ctrl <-> vga_dma (控制面 + 25 MHz 像素流)
  //   - dma_rd_*    : vga_dma <-> mig_ddr2_bridge (75 MHz 域，128-bit 读 DMA 仲裁口)
  //   - cam_dma_*   : rv32_soc.ov5640_capture <-> cam_dma (控制面 + 多域状态反馈)
  //   - dma_wr_*    : cam_dma <-> mig_ddr2_bridge (75 MHz 域，128-bit 写 DMA 仲裁口)
  wire        ram_req, ram_we, ram_ack, ram_err;
  wire [31:0] ram_addr, ram_wdata, ram_rdata;
  wire [3:0]  ram_wstrb;

  wire         vga_dma_en;
  wire [31:0]  vga_fb_base;
  wire         vga_dma_underrun;
  wire         vga_px_active;
  wire [10:0]  vga_px_x;
  wire [10:0]  vga_px_y;
  wire [15:0]  vga_px_rgb565;

  wire         dma_rd_req;
  wire [26:0]  dma_rd_addr;
  wire         dma_rd_gnt;
  wire         dma_rd_valid;
  wire [127:0] dma_rd_data;

  wire         cam_dma_en;
  wire         cam_dma_dbl;
  wire         cam_dma_vsync_inv;
  wire         cam_dma_byte_swap;
  wire [31:0]  cam_dma_base0;
  wire [31:0]  cam_dma_base1;
  wire         cam_dma_done_tgl;
  wire         cam_dma_last_buf;
  wire         cam_dma_ovf_tgl;
  wire         cam_dma_busy;

  wire         dma_wr_req;
  wire [26:0]  dma_wr_addr;
  wire [127:0] dma_wr_data;
  wire [15:0]  dma_wr_mask;
  wire         dma_wr_gnt;

  // (4.1) 100 MHz SoC <-> 75 MHz MIG 128-bit 异步 FIFO 解耦桥 + 双路实时 DMA 仲裁器
  mig_ddr2_bridge u_mig_bridge (
    .sys_clk             (clk_100m),
    .sys_rst             (soc_rst),
    .ram_req             (ram_req),
    .ram_we              (ram_we),
    .ram_addr            (ram_addr),
    .ram_wdata           (ram_wdata),
    .ram_wstrb           (ram_wstrb),
    .ram_ack             (ram_ack),
    .ram_rdata           (ram_rdata),
    .ram_err             (ram_err),
    .mig_clk             (ui_clk),
    .mig_rst             (ui_clk_sync_rst),
    .dma_rd_req          (dma_rd_req),
    .dma_rd_addr         (dma_rd_addr),
    .dma_rd_gnt          (dma_rd_gnt),
    .dma_rd_valid        (dma_rd_valid),
    .dma_rd_data         (dma_rd_data),
    .dma_wr_req          (dma_wr_req),
    .dma_wr_addr         (dma_wr_addr),
    .dma_wr_data         (dma_wr_data),
    .dma_wr_mask         (dma_wr_mask),
    .dma_wr_gnt          (dma_wr_gnt),
    .init_calib_complete (init_calib_complete),
    .app_addr            (app_addr),
    .app_cmd             (app_cmd),
    .app_en              (app_en),
    .app_rdy             (app_rdy),
    .app_wdf_data        (app_wdf_data),
    .app_wdf_mask        (app_wdf_mask),
    .app_wdf_wren        (app_wdf_wren),
    .app_wdf_end         (app_wdf_end),
    .app_wdf_rdy         (app_wdf_rdy),
    .app_rd_data         (app_rd_data),
    .app_rd_data_valid   (app_rd_data_valid)
  );

  // (4.2) 75 MHz MIG -> 40 MHz SVGA (800×600@60Hz) RGB565 帧缓冲 Read DMA (256×128-bit 行异步 FIFO)
  vga_dma u_vga_dma (
    .dma_en_sys          (vga_dma_en),
    .fb_base_sys         (vga_fb_base),
    .mig_clk             (ui_clk),
    .mig_rst             (ui_clk_sync_rst),
    .init_calib_complete (init_calib_complete),
    .dma_rd_req          (dma_rd_req),
    .dma_rd_addr         (dma_rd_addr),
    .dma_rd_gnt          (dma_rd_gnt),
    .dma_rd_valid        (dma_rd_valid),
    .dma_rd_data         (dma_rd_data),
    .vga_clk             (clk_40m),
    .vga_rst             (vga_rst),
    .px_active           (vga_px_active),
    .px_x                (vga_px_x),
    .px_y                (vga_px_y),
    .px_rgb565           (vga_px_rgb565),
    .underrun_tgl        (vga_dma_underrun)
  );

  // (4.3) OV5640 cam_pclk -> 75 MHz MIG 128-bit 双缓冲 Write DMA (128×130-bit 异步 FIFO)
  cam_dma u_cam_dma (
    .dma_en_sys          (cam_dma_en),
    .dma_dbl_sys         (cam_dma_dbl),
    .vsync_inv_sys       (cam_dma_vsync_inv),
    .byte_swap_sys       (cam_dma_byte_swap),
    .base0_sys           (cam_dma_base0),
    .base1_sys           (cam_dma_base1),
    .done_tgl_o          (cam_dma_done_tgl),
    .last_buf_o          (cam_dma_last_buf),
    .ovf_tgl_o           (cam_dma_ovf_tgl),
    .busy_o              (cam_dma_busy),
    .cam_pclk            (CAM_PCLK),
    .cam_vsync           (CAM_VSYNC),
    .cam_href            (CAM_HREF),
    .cam_d               (CAM_D),
    .mig_clk             (ui_clk),
    .mig_rst             (ui_clk_sync_rst),
    .init_calib_complete (init_calib_complete),
    .dma_wr_req          (dma_wr_req),
    .dma_wr_addr         (dma_wr_addr),
    .dma_wr_data         (dma_wr_data),
    .dma_wr_mask         (dma_wr_mask),
    .dma_wr_gnt          (dma_wr_gnt)
  );

  // ==========================================================================
  // 5. 顶层物理引脚开漏 / 三态缓冲映射 (microSD SPI, OV5640 SCCB, PS/2)
  // ==========================================================================
  // (5.1) microSD 卡槽 SPI 模式引脚复用:
  //       SD_DAT[0] 在 SPI 模式下为 MISO 输入，FPGA 侧必须置高阻 (1'bz) 防总线争抢；
  //       SD_DAT[1:2] 为 SPI 模式未用引脚，按 SD 规范保持高电平；SD_DAT[3] 复用为片选 CS_N。
  wire spi_cs_n;
  wire spi_miso = SD_DAT[0];
  assign SD_DAT[0] = 1'bz;
  assign SD_DAT[1] = 1'b1;      // SPI 模式闲置拉高
  assign SD_DAT[2] = 1'b1;      // SPI 模式闲置拉高
  assign SD_DAT[3] = spi_cs_n;  // SPI CS_N

  // (5.2) OV5640 SCCB 双开漏三态 (兼容 AF-OV5640-U1.0 模组，依赖板载/XDC 内部 PULLUP):
  //       注意两个原始控制信号极性相反:
  //         - cam_sio_c_raw: 1=释放高电平 (1'bz), 0=拉低 (1'b0)
  //         - cam_sio_d_oe : 1=强拉低 (1'b0),     0=释放高阻 (1'bz) 供从机应答/读数据
  wire cam_sio_c_raw;
  wire cam_sio_d_oe;
  wire cam_sio_d_in = CAM_SIOD;
  assign CAM_SIOC   = cam_sio_c_raw ? 1'bz : 1'b0;
  assign CAM_SIOD   = cam_sio_d_oe  ? 1'b0 : 1'bz;

  // (5.3) USB-HID -> PS/2 开漏三态 (对接板载 PIC24F 协议转换芯片，XDC PULLUP + 板载上拉):
  //       PS/2 为双向开漏总线，正常接收键盘码时 oe 均为 0 (释放高阻)，仅发主机命令时拉低。
  wire        ps2_clk_oe;
  wire        ps2_dat_oe;
  assign PS2_CLK  = ps2_clk_oe ? 1'b0 : 1'bz;
  assign PS2_DATA = ps2_dat_oe ? 1'b0 : 1'bz;

  // ==========================================================================
  // 6. RV32IMA Linux-Ready SoC 核心例化 (100 MHz 主频)
  // ==========================================================================
  wire [31:0] dbg_pc;
  wire        dbg_illegal;
  wire [28:0] gpio_out;
  wire [28:0] gpio_oe;
  wire [15:0] diag_led;
  wire [6:0]  seg_cathode;
  wire        seg_dp;
  wire [7:0]  seg_an;

  // 七段数码管段选总线拆包: seg_cathode[0]=CA .. seg_cathode[6]=CG (均低电平点亮)
  assign {CG, CF, CE, CD, CC, CB, CA} = seg_cathode;
  assign DP = seg_dp;
  assign AN = seg_an;

  // 关键参数说明:
  //   - RESET_PC = `SOC_ROM_BASE: 复位后从片内 BootROM 启动 (负责加载 OpenSBI + Linux)
  //   - CLK_HZ = 100_000_000    : 告知 UART / CLINT / SPI / SCCB / 7SEG 准确基准频率
  //   - CLINT_TICK_DIV = 100    : 100 MHz / 100 = 1 MHz 标准 mtime 节拍 (对齐设备树 timebase-frequency)
  //   - SPI_DEFAULT_DIV = 250   : 100 MHz / (2 × 250) = 200 kHz SD 卡上电握手安全速率 (<=400 kHz)
  rv32_soc #(
    .RESET_PC        (`SOC_ROM_BASE),
    .CLK_HZ          (100_000_000),
    .BAUD_HZ         (115_200),
    .CLINT_TICK_DIV  (100),         // 1 MHz 标准 timebase (供 Linux/OpenSBI 使用)
    .SPI_DEFAULT_DIV (16'd250),     // 200 kHz SD 卡初始化时钟 (100M / (2*250))
    .SCCB_HZ         (100_000)
  ) u_soc (
    .clk               (clk_100m),
    .rst               (soc_rst),
    .ram_req           (ram_req),
    .ram_we            (ram_we),
    .ram_addr          (ram_addr),
    .ram_wdata         (ram_wdata),
    .ram_wstrb         (ram_wstrb),
    .ram_ack           (ram_ack),
    .ram_rdata         (ram_rdata),
    .ram_err           (ram_err),
    .uart_txd          (UART_RXD_OUT),
    .uart_rxd          (UART_TXD_IN),
    .uart1_txd         (ESP_UART_TXD),
    .uart1_rxd         (ESP_UART_RXD),
    .uart1_dtr_n       (ESP_RST_N),
    .uart1_rts_n       (ESP_CH_PD),
    .uart1_aux_in      (ESP_JD_PU),
    .spi_sck           (SD_SCK),
    .spi_mosi          (SD_CMD),
    .spi_miso          (spi_miso),
    .spi_cs_n          (spi_cs_n),
    .sd_reset          (SD_RESET),
    .sd_cd_n           (SD_CD),
    .vga_clk           (clk_40m),
    .vga_rst           (vga_rst),
    .vga_dma_en        (vga_dma_en),
    .vga_fb_base       (vga_fb_base),
    .vga_dma_underrun  (vga_dma_underrun),
    .vga_px_active     (vga_px_active),
    .vga_px_x          (vga_px_x),
    .vga_px_y          (vga_px_y),
    .vga_px_rgb565     (vga_px_rgb565),
    .vga_r             (VGA_R),
    .vga_g             (VGA_G),
    .vga_b             (VGA_B),
    .vga_hs            (VGA_HS),
    .vga_vs            (VGA_VS),
    .cam_pclk          (CAM_PCLK),
    .cam_vsync         (CAM_VSYNC),
    .cam_href          (CAM_HREF),
    .cam_d             (CAM_D),
    .cam_pwdn          (CAM_PWDN),
    .cam_rst_n         (CAM_RST_N),
    .cam_sio_c         (cam_sio_c_raw),
    .cam_sio_d_oe      (cam_sio_d_oe),
    .cam_sio_d_in      (cam_sio_d_in),
    // 顶层采用高速 75 MHz cam_dma 写 DDR2，故关闭通路1硬件像素流端口 (仍保留 MMIO +0x10 调试读)
    .cam_stream_rd_en  (1'b0),
    .cam_stream_rgb565 (),
    .cam_stream_empty  (),
    .cam_dma_en        (cam_dma_en),
    .cam_dma_dbl       (cam_dma_dbl),
    .cam_dma_vsync_inv (cam_dma_vsync_inv),
    .cam_dma_byte_swap (cam_dma_byte_swap),
    .cam_dma_base0     (cam_dma_base0),
    .cam_dma_base1     (cam_dma_base1),
    .cam_dma_done_tgl  (cam_dma_done_tgl),
    .cam_dma_last_buf  (cam_dma_last_buf),
    .cam_dma_ovf_tgl   (cam_dma_ovf_tgl),
    .cam_dma_busy      (cam_dma_busy),
    // 29-bit GPIO 输入布局: [28:24]={BTND,BTNR,BTNL,BTNU,BTNC}, [23:16]=SW[7:0], [15:0]=diag_led
    .gpio_in           ({BTND, BTNR, BTNL, BTNU, BTNC, SW, diag_led}),
    .gpio_out          (gpio_out),
    .gpio_oe           (gpio_oe),
    .ps2_clk_i         (PS2_CLK),
    .ps2_clk_oe        (ps2_clk_oe),
    .ps2_dat_i         (PS2_DATA),
    .ps2_dat_oe        (ps2_dat_oe),
    .seg_cathode       (seg_cathode),
    .seg_dp            (seg_dp),
    .seg_an            (seg_an),
    .ext_irq_in        (2'd0),
    .dbg_pc            (dbg_pc),
    .dbg_id_pc         (),
    .dbg_instr         (),
    .dbg_illegal       (dbg_illegal),
    .uart_tx_pulse     (),
    .uart_tx_byte      ()
  );

  // ==========================================================================
  // 7. 硬件诊断心跳与 LED 按位软件接管多路器 (Hardware Diag vs GPIO Mux)
  // ==========================================================================
  // 26-bit 心跳计数器 @ 100 MHz: 最高位 hb_cnt[25] 翻转频率 = 100e6 / 2^26 ≈ 1.49 Hz，
  // 肉眼可见稳定闪烁，直观确认 clk_100m 运行且 soc_rst 已正常释放。
  reg [25:0] hb_cnt;
  always @(posedge clk_100m or posedge soc_rst) begin
    if (soc_rst) hb_cnt <= 26'd0;
    else         hb_cnt <= hb_cnt + 26'd1;
  end

  // 硬件诊断向量组装 (实板上电带板调试利器，无需 JTAG/ILA 即可一眼判断系统健康度)
  assign diag_led[0]    = init_calib_complete;
  assign diag_led[1]    = mmcm_locked;
  assign diag_led[2]    = hb_cnt[25];
  assign diag_led[14:3] = SW[0] ? dbg_pc[27:16] : dbg_pc[15:4];
  assign diag_led[15]   = dbg_illegal;  // 未捕获致命非法指令哨兵 (正常陷入的非法指令由陷阱向量接管)

  // 按位无冲突接管多路器:
  //   - gpio_oe[i] == 0 (上电默认): 显示硬件实时诊断 diag_led[i]
  //   - gpio_oe[i] == 1 (软件置 DIROUT[i]=1): 由软件 gpio_out[i] 接管对应 LED[i] 跑马灯/状态指示
  assign LED = (gpio_oe[15:0] & gpio_out[15:0]) | (~gpio_oe[15:0] & diag_led);

endmodule
