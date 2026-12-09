`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// ov5640_capture.v — OV5640 摄像头 MMIO 控制平面 + cam_pclk 调试像素 FIFO (纯 Verilog-2001)
// ============================================================================
// 【模块定位】
//   OV5640 摄像头子系统在 100 MHz SoC 侧的统一寄存器控制中心 (基址 0x1000_3000，
//   PLIC Source 4 = 帧完成 / DMA 整帧落盘中断)，同时集成 3 大功能块:
//     1) 内嵌 ov5640_sccb.v: 16-bit 寄存器地址 SCCB 主控，完成摄像头上电初始化；
//     2) 传统调试像素通路 (Legacy Path): 在真实 cam_pclk 域拼装 RGB565 写入 1024×16-bit
//        async_fifo (1×RAMB18E1)，支持 CPU 通过 +0x10 PIXEL 逐像素调试读取；
//     3) 高速 75 MHz Write DMA 控制面 (cam_dma.v Sideband): 向独立运行的 cam_dma
//        下发准静态控制与双缓冲基址 (DMA_BASE0/BASE1)，并回收跨时钟域完成/溢出/忙状态。
//
// 【双数据通路与三时钟域架构图】
//
//   cam_pclk (~24 MHz)        |   sys_clk (100 MHz)            |   mig_clk (75 MHz)
//  ===========================|================================|===========================
//  [OV5640 DVP: D[7:0],HREF,  |                                |
//               VSYNC]        |                                |
//     |                       |                                |
//     +---> (通路 1: 调试路径) |                                |
//     |   2字节拼 RGB565      |                                |
//     |   + VSYNC 边沿翻转    |                                |
//     |         |             |                                |
//     |   [u_px_fifo 1Kx16b]--+--> +0x10 PIXEL (2拍 BRAM读)    |
//     |   (1×RAMB18E1)        |    & stream_rgb565             |
//     |   frame_tgl_pclk -----+--> 3-FF XOR -> FRAME_IRQ/CNT   |
//     |   ovf_tgl_pclk   -----+--> 3-FF XOR -> FIFO_OVF(W1C)   |
//     |                       |                                |
//     +---> (通路 2: 高速 DMA, 位于顶层并列的 cam_dma.v) -------+--> 128-bit DDR2 写突发
//                             |   控制面下发: dma_en/dbl/      |     (零占用 100MHz CPU!)
//                             |     vsync_inv/byte_swap/       |
//                             |     base0(87E0_0000)/base1     |
//                             |   状态面回传:                  |
//                             |     dma_done_tgl_i (3-FF XOR)<-+--- 整帧落盘翻转
//                             |       -> 置 DMA_DONE_IRQ,      |
//                             |          锁存 DMA_LAST_BUF,    |
//                             |          ONESHOT 自动清 DMA_EN!|
//                             |     dma_ovf_tgl_i  (3-FF XOR)<-+--- (来自 cam_dma pclk 域)
//                             |     dma_busy_i / last_buf(2-FF)|
//                             |                                |
//                             |   [u_sccb] <--> CAM_SIOC/SIOD  |
//
// 【MMIO 寄存器映射 (基址 0x1000_3000, PLIC Source 4)】
//   +0x00 CTRL      : [0]=SCCB_WR (写1触发单拍自清，SCCB忙时忽略；读回恒0)
//                     [1]=SCCB_RD (写1触发单拍自清，SCCB忙时忽略；读回恒0)
//                     [2]=CAM_PWDN (0=工作, 1=断电休眠；复位=0)
//                     [3]=CAM_RST_N (0=硬复位传感器, 1=释放运行；复位=1)
//                     [4]=CAP_EN (使能通路1调试 FIFO 采集与 FRAME_IRQ)
//                     [5]=FRAME_IRQ_EN (PLIC #4 总中断使能，覆盖 FRAME_IRQ 与 DMA_DONE_IRQ)
//                     [6]=VSYNC_INV (1=反相 VSYNC 极性，适配不同模组/寄存器配置；双通路共用)
//                     [7]=BYTE_SWAP (0={先到字节,后到字节}, 1={后到字节,先到字节}；双通路共用)
//                     [8]=FIFO_CLR (写1单拍自清，硬清通路1异步 FIFO 与 cam_pclk 域状态；读回恒0)
//                     [9]=DMA_EN (使能 cam_dma 写 DDR2；若 ONESHOT=1，一帧落盘后硬件自动清零!)
//                     [10]=DMA_DBL_BUF (1=启用 BASE0/BASE1 自动乒乓双缓冲；0=单缓冲 BASE0)
//                     [11]=DMA_ONESHOT (1=单帧抓拍模式: 收到 dma_done 瞬间自动清零 DMA_EN)
//   +0x04 STAT      : [0]=SCCB_BUSY (RO)
//                     [1]=SCCB_NACK (RO，最近一次 SCCB 事务是否出现 NACK)
//                     [2]=FRAME_IRQ (W1C，通路1 VSYNC 帧边界中断挂起)
//                     [3]=FIFO_EMPTY (RO，通路1调试 FIFO 空)
//                     [4]=FIFO_FULL (RO，通路1调试 FIFO 满，供诊断参考)
//                     [5]=FIFO_OVF (W1C，通路1调试 FIFO 溢出粘滞告警)
//                     [6]=DMA_BUSY (RO，同步自 cam_dma.busy_o)
//                     [7]=DMA_DONE_IRQ (W1C，cam_dma 整帧落盘 DDR2 完成中断挂起)
//                     [8]=DMA_OVF (W1C，cam_dma 异步 FIFO 溢出粘滞告警)
//                     [9]=DMA_LAST_BUF (RO，最近完成帧所在缓冲索引: 0=BASE0, 1=BASE1)
//   +0x08 SCCB_OP   : [15:0]=16-bit OV5640 寄存器地址, [23:16]=8-bit 写数据
//   +0x0C SCCB_RD   : [7:0]=最近一次 SCCB 读回数据 (RO)
//   +0x10 PIXEL     : 读弹出 1 个通路1 RGB565 像素: [16]=1 有效 / 0 空, [15:0]=RGB565
//                     (非空时占用 2 拍 sys_clk 完成同步 BRAM 读并返回 ack)
//   +0x14 FRAMES    : [31:0] 通路1已检测完整帧计数 (RO)
//   +0x18 DMA_BASE0 : DDR2 写缓冲 A 物理基址 (默认 0x87E0_0000，16 字节对齐，1 MB 槽位)
//   +0x1C DMA_BASE1 : DDR2 写缓冲 B 物理基址 (默认 0x87F0_0000，16 字节对齐，1 MB 槽位)
// ============================================================================

module ov5640_capture #(
  parameter CLK_HZ  = 50_000_000,       // 系统时钟频率 (Hz；顶层 rv32_soc 覆写为 100_000_000)
  parameter SCCB_HZ = 100_000           // SCCB 控制总线频率 (Hz；默认 100 kHz)
)(
  // ---- 系统时钟与复位 ----
  input  wire        sys_clk,           // 100 MHz SoC 主时钟
  input  wire        sys_rst,           // 高有效同步释放系统复位

  // ---- MMIO 总线接口 (基址 0x1000_3000) ----
  input  wire        req,               // 总线访问请求 (高有效)
  input  wire        we,                // 写使能 (1=写, 0=读)
  input  wire [31:0] addr,              // 字节地址 (译码低 5 位 addr[4:0])
  input  wire [31:0] wdata,             // 写入数据
  input  wire [3:0]  wstrb,             // 字节写选通 (本模块按整字处理)
  output reg         ack,               // 访问完成应答 (1 拍脉冲；读非空 PIXEL 为 2 拍延迟)
  output reg  [31:0] rdata,             // 读回数据
  output wire        irq_o,             // 送往 PLIC Source 4 的高电平中断请求

  // ---- OV5640 DVP 并行视频物理输入 (JA+JB Pmod，cam_pclk 时钟域) ----
  input  wire        cam_pclk,          // 传感器输出像素时钟 (~24 MHz @ 640×480 RGB565)
  input  wire        cam_vsync,         // 场同步信号 (极性可通过 CTRL[6] VSYNC_INV 适配)
  input  wire        cam_href,          // 行有效数据使能 (高电平期间 cam_d 为有效字节流)
  input  wire [7:0]  cam_d,             // 8-bit DVP 像素数据总线 (RGB565 每像素占 2 拍)
  output reg         cam_pwdn,          // 传感器电源休眠控制引脚 (高有效断电)
  output reg         cam_rst_n,         // 传感器硬件复位引脚 (低有效复位)

  // ---- OV5640 SCCB 开漏控制引脚 (顶层转三态) ----
  output wire        sio_c,             // SCCB 时钟输出 (1=释放高, 0=拉低)
  output wire        sio_d_oe,          // SCCB 数据开漏使能 (1=拉低 SIOD, 0=高阻释放)
  input  wire        sio_d_in,          // SCCB 数据线物理回读

  // ---- 可选硬件像素流输出 (通路1调试 FIFO 读出口，sys_clk 域；顶层未用时接 1'b0) ----
  input  wire        stream_rd_en,      // 外部流消费读使能
  output wire [15:0] stream_rgb565,     // 读出的 RGB565 像素
  output wire        stream_empty,      // 调试 FIFO 空标志

  // ---- 75 MHz MIG Write DMA (cam_dma.v) 边带控制与跨时钟域状态反馈 ----
  output wire        dma_en_o,          // DMA 总使能 (sys_clk 域 -> cam_dma 同步)
  output wire        dma_dbl_o,         // 双缓冲乒乓使能 (sys_clk 域 -> cam_dma 同步)
  output wire        dma_vsync_inv_o,   // VSYNC 极性反转控制 (与通路1共用)
  output wire        dma_byte_swap_o,   // RGB565 字节序交换控制 (与通路1共用)
  output wire [31:0] dma_base0_o,       // 写缓冲 A 基址 (默认 0x87E0_0000)
  output wire [31:0] dma_base1_o,       // 写缓冲 B 基址 (默认 0x87F0_0000)
  input  wire        dma_done_tgl_i,    // 来自 cam_dma (mig_clk 域) 的整帧落盘翻转信号
  input  wire        dma_last_buf_i,    // 来自 cam_dma (mig_clk 域) 的末帧缓冲索引
  input  wire        dma_ovf_tgl_i,     // 来自 cam_dma (cam_pclk 域) 的 FIFO 溢出翻转信号
  input  wire        dma_busy_i         // 来自 cam_dma (mig_clk 域) 的运行忙状态
);

  // ==========================================================================
  // 1. sys_clk 域 MMIO 控制寄存器与 SCCB 控制器例化
  // ==========================================================================
  reg        sccb_wr_pulse;    // 单拍自清写 SCCB 触发脉冲
  reg        sccb_rd_pulse;    // 单拍自清读 SCCB 触发脉冲
  reg [15:0] sccb_addr_r;      // SCCB_OP[15:0]: 目标 16-bit 寄存器地址
  reg [7:0]  sccb_wdata_r;     // SCCB_OP[23:16]: 待写入字节
  reg        cap_en;           // CTRL[4]: 通路1调试 FIFO 采集使能
  reg        irq_en;           // CTRL[5]: PLIC #4 总中断使能
  reg        vsync_inv;        // CTRL[6]: VSYNC 极性反转 (0=原极性, 1=取反)
  reg        byte_swap;        // CTRL[7]: RGB565 高低字节交换
  reg        fifo_clr_r;       // CTRL[8]: 单拍自清通路1 FIFO 软复位脉冲
  reg        dma_en;           // CTRL[9]: 通路2高速 Write DMA 使能
  reg        dma_dbl;          // CTRL[10]: 通路2双缓冲乒乓模式使能
  reg        dma_oneshot;      // CTRL[11]: 单帧抓拍模式 (帧落盘后硬件自动清零 dma_en)
  reg        frame_irq;        // STAT[2]: 通路1帧边界中断挂起 (W1C)
  reg        fifo_ovf_sticky;  // STAT[5]: 通路1 FIFO 溢出粘滞位 (W1C)
  reg        dma_done_irq;     // STAT[7]: 通路2整帧落盘中断挂起 (W1C)
  reg        dma_ovf_sticky;   // STAT[8]: 通路2 FIFO 溢出粘滞位 (W1C)
  reg        dma_last_buf_r;   // STAT[9]: 最近落盘帧对应缓冲 (0=BASE0, 1=BASE1)
  reg [31:0] frame_cnt;        // +0x14 FRAMES: 通路1完整帧计数器
  reg [31:0] dma_base0;        // +0x18 DMA_BASE0: 缓冲 A 物理基址
  reg [31:0] dma_base1;        // +0x1C DMA_BASE1: 缓冲 B 物理基址

  // 边带控制输出直连 cam_dma (由 cam_dma 内部各自 2-FF 同步入 cam_pclk / mig_clk 域)
  assign dma_en_o        = dma_en;
  assign dma_dbl_o       = dma_dbl;
  assign dma_vsync_inv_o = vsync_inv;
  assign dma_byte_swap_o = byte_swap;
  assign dma_base0_o     = dma_base0;
  assign dma_base1_o     = dma_base1;

  wire       sccb_busy;
  wire       sccb_nack;
  wire [7:0] sccb_rdata;

  ov5640_sccb #(
    .CLK_HZ  (CLK_HZ),
    .SCCB_HZ (SCCB_HZ)
  ) u_sccb (
    .clk      (sys_clk),
    .rst      (sys_rst),
    .start_wr (sccb_wr_pulse),
    .start_rd (sccb_rd_pulse),
    .reg_addr (sccb_addr_r),
    .wdata    (sccb_wdata_r),
    .busy     (sccb_busy),
    .nack_err (sccb_nack),
    .rdata    (sccb_rdata),
    .sio_c    (sio_c),
    .sio_d_oe (sio_d_oe),
    .sio_d_in (sio_d_in)
  );

  // ==========================================================================
  // 2. cam_pclk 域复位同步 + 通路1 DVP 字节拼装与像素入队
  // ==========================================================================
  // 软件写 CTRL[8]=FIFO_CLR 时，同步拉高 fifo_rst_sys 一拍:
  //   既直接复位 u_px_fifo 的 sys_clk 读侧，又通过异步置位/同步释放链 pclk_rst_s1/s2
  //   复位 cam_pclk 写侧和像素拼装逻辑，确保调试采集可随时干净重对齐帧头。
  wire fifo_rst_sys = sys_rst || fifo_clr_r;

  (* ASYNC_REG = "TRUE" *) reg pclk_rst_s1;
  (* ASYNC_REG = "TRUE" *) reg pclk_rst_s2;
  always @(posedge cam_pclk or posedge fifo_rst_sys) begin
    if (fifo_rst_sys) begin
      pclk_rst_s1 <= 1'b1;
      pclk_rst_s2 <= 1'b1;
    end
    else begin
      pclk_rst_s1 <= 1'b0;
      pclk_rst_s2 <= pclk_rst_s1;
    end
  end
  wire pclk_rst = pclk_rst_s2;

  // 控制信号从 100 MHz sys_clk 经 2-FF ASYNC_REG 同步入 cam_pclk 域
  (* ASYNC_REG = "TRUE" *) reg cap_en_p1;
  (* ASYNC_REG = "TRUE" *) reg cap_en_p2;
  (* ASYNC_REG = "TRUE" *) reg vs_inv_p1;
  (* ASYNC_REG = "TRUE" *) reg vs_inv_p2;
  (* ASYNC_REG = "TRUE" *) reg bswap_p1;
  (* ASYNC_REG = "TRUE" *) reg bswap_p2;

  reg        vs_d1;            // 上一拍有效 VSYNC，用于上升沿检测
  reg        byte_hi_vld;      // 字节奇偶相位标志: 0=期待高字节, 1=已锁存高字节，期待低字节
  reg [7:0]  byte_hi;          // 暂存本像素先到的第 1 字节
  reg        px_wr_en;         // 调试 FIFO 写使能 (每 2 个 DVP 字节产生 1 拍)
  reg [15:0] px_wr_data;       // 拼装完成的 16-bit RGB565 像素
  reg        frame_tgl_pclk;   // 帧边界翻转标志 (cam_pclk -> sys_clk)
  reg        ovf_tgl_pclk;     // 调试 FIFO 溢出翻转标志 (cam_pclk -> sys_clk)

  wire       fifo_full;
  wire       fifo_ovf_pulse;
  wire       fifo_empty;
  wire [15:0] fifo_rdata;

  // 依据 CTRL[6] VSYNC_INV 统一归一化为"高电平有效"的场消隐信号
  wire vsync_eff = vs_inv_p2 ? ~cam_vsync : cam_vsync;

  // ---- cam_pclk 域主采集逻辑 ----
  always @(posedge cam_pclk or posedge pclk_rst) begin
    if (pclk_rst) begin
      cap_en_p1      <= 1'b0;
      cap_en_p2      <= 1'b0;
      vs_inv_p1      <= 1'b0;
      vs_inv_p2      <= 1'b0;
      bswap_p1       <= 1'b0;
      bswap_p2       <= 1'b0;
      vs_d1          <= 1'b0;
      byte_hi_vld    <= 1'b0;
      byte_hi        <= 8'd0;
      px_wr_en       <= 1'b0;
      px_wr_data     <= 16'd0;
      frame_tgl_pclk <= 1'b0;
      ovf_tgl_pclk   <= 1'b0;
    end
    else begin
      cap_en_p1 <= cap_en;
      cap_en_p2 <= cap_en_p1;
      vs_inv_p1 <= vsync_inv;
      vs_inv_p2 <= vs_inv_p1;
      bswap_p1  <= byte_swap;
      bswap_p2  <= bswap_p1;
      vs_d1     <= vsync_eff;
      px_wr_en  <= 1'b0;

      // 每当调试 FIFO 满仍尝试写入时，翻转 ovf_tgl_pclk 跨时钟上报 CPU
      if (fifo_ovf_pulse) ovf_tgl_pclk <= ~ovf_tgl_pclk;

      // VSYNC 上升沿标志帧界: 清零字节奇偶相位，若使能采集则翻转 frame_tgl_pclk 通知 sys_clk
      if (vsync_eff && !vs_d1) begin
        byte_hi_vld <= 1'b0;
        if (cap_en_p2) frame_tgl_pclk <= ~frame_tgl_pclk;
      end
      // 有效行期 (HREF=1 且不在场消隐内): 每 2 拍拼成 1 个 RGB565 像素写入调试 FIFO
      else if (cap_en_p2 && cam_href && !vsync_eff) begin
        if (!byte_hi_vld) begin
          byte_hi     <= cam_d;
          byte_hi_vld <= 1'b1;
        end
        else begin
          // BYTE_SWAP=0: {先到字节, 后到字节} (标准大端 RGB565 序列)
          // BYTE_SWAP=1: {后到字节, 先到字节} (兼容字节序反转的传感器配置)
          px_wr_data  <= bswap_p2 ? {cam_d, byte_hi} : {byte_hi, cam_d};
          px_wr_en    <= 1'b1;
          byte_hi_vld <= 1'b0;
        end
      end
      // 行消隐期复位字节奇偶标志，杜绝某行丢拍导致后续整屏像素错位 1 字节
      else if (!cam_href) begin
        byte_hi_vld <= 1'b0;
      end
    end
  end

  // ==========================================================================
  // 3. 通路1调试像素异步 FIFO (1024 × 16-bit, 1×RAMB18E1, cam_pclk -> sys_clk)
  // ==========================================================================
  // 注意: async_fifo 为 1 拍同步 BRAM 读。当 CPU 读 +0x10 PIXEL 且 FIFO 非空时:
  //   - 第 1 拍: 组合拉高 cpu_px_pop -> FIFO 执行 BRAM 读，同时置位 px_rd_pend <= 1 (不发 ack)
  //   - 第 2 拍: px_rd_pend == 1 -> fifo_rdata 已稳定就绪，返回 {15'd0, 1'b1, fifo_rdata} 并拉高 ack！
  //   - do_req 中加入 !px_rd_pend 防止等待 BRAM 读出的第 2 拍被误判为新请求导致重复弹出像素。
  wire [4:0] off        = addr[4:0];
  reg        px_rd_pend;
  wire       do_req     = req && !ack && !px_rd_pend;
  wire       cpu_px_pop = do_req && !we && (off == 5'h10) && !fifo_empty;

  async_fifo #(.DATA_W(16), .ADDR_W(10)) u_px_fifo (
    .wr_clk       (cam_pclk),
    .wr_rst       (pclk_rst),
    .wr_en        (px_wr_en),
    .wr_data      (px_wr_data),
    .wr_full      (fifo_full),
    .wr_ovf_pulse (fifo_ovf_pulse),
    .rd_clk       (sys_clk),
    .rd_rst       (fifo_rst_sys),
    .rd_en        (stream_rd_en || cpu_px_pop),
    .rd_data      (fifo_rdata),
    .rd_empty     (fifo_empty)
  );

  assign stream_rgb565 = fifo_rdata;
  assign stream_empty  = fifo_empty;

  // ==========================================================================
  // 4. 多时钟域事件同步 (cam_pclk / mig_clk -> sys_clk) 与 MMIO 读写主进程
  // ==========================================================================
  // 四条 Toggle-to-Pulse 3-FF 同步链 (2 级 ASYNC_REG 消亚稳态 + 第 3 级 XOR 检双沿):
  //   - fr_s1..3    : 通路1 VSYNC 帧完成 (cam_pclk -> sys_clk)
  //   - ovf_s1..3   : 通路1调试 FIFO 溢出 (cam_pclk -> sys_clk)
  //   - ddone_s1..3 : 通路2 cam_dma 整帧落盘 DDR2 (mig_clk -> sys_clk)
  //   - dovf_s1..3  : 通路2 cam_dma FIFO 溢出 (cam_pclk -> sys_clk)
  // 两条 2-FF 电平同步链 (mig_clk -> sys_clk):
  //   - dbusy_s1..2 : cam_dma 忙状态
  //   - dlbuf_s1..2 : cam_dma 末帧缓冲号 (在 cam_dma 中与 done_tgl 同拍更新且保持一整帧，
  //                   故与 ddone_s1/2 具相同 2 拍延迟；在 ddone_pulse_sys=s2^s3 触发时 dlbuf_s2 必然已稳定!)
  (* ASYNC_REG = "TRUE" *) reg fr_s1;
  (* ASYNC_REG = "TRUE" *) reg fr_s2;
  reg                          fr_s3;
  (* ASYNC_REG = "TRUE" *) reg ovf_s1;
  (* ASYNC_REG = "TRUE" *) reg ovf_s2;
  reg                          ovf_s3;
  (* ASYNC_REG = "TRUE" *) reg ddone_s1;
  (* ASYNC_REG = "TRUE" *) reg ddone_s2;
  reg                          ddone_s3;
  (* ASYNC_REG = "TRUE" *) reg dovf_s1;
  (* ASYNC_REG = "TRUE" *) reg dovf_s2;
  reg                          dovf_s3;
  (* ASYNC_REG = "TRUE" *) reg dbusy_s1;
  (* ASYNC_REG = "TRUE" *) reg dbusy_s2;
  (* ASYNC_REG = "TRUE" *) reg dlbuf_s1;
  (* ASYNC_REG = "TRUE" *) reg dlbuf_s2;

  wire frame_pulse_sys = fr_s2    ^ fr_s3;
  wire ovf_pulse_sys   = ovf_s2   ^ ovf_s3;
  wire ddone_pulse_sys = ddone_s2 ^ ddone_s3;
  wire dovf_pulse_sys  = dovf_s2  ^ dovf_s3;
  // PLIC Source 4 共享中断出口: 通路1帧界事件或通路2 DMA 落盘完成均可触发中断
  assign irq_o = irq_en && (frame_irq || dma_done_irq);

  // ---- sys_clk 域状态更新、ONESHOT 自动停机与 MMIO 译码 ----
  always @(posedge sys_clk or posedge sys_rst) begin
    if (sys_rst) begin
      ack             <= 1'b0;
      rdata           <= 32'd0;
      px_rd_pend      <= 1'b0;
      sccb_wr_pulse   <= 1'b0;
      sccb_rd_pulse   <= 1'b0;
      sccb_addr_r     <= 16'd0;
      sccb_wdata_r    <= 8'd0;
      cam_pwdn        <= 1'b0;
      cam_rst_n       <= 1'b1;
      cap_en          <= 1'b0;
      irq_en          <= 1'b0;
      vsync_inv       <= 1'b0;
      byte_swap       <= 1'b0;
      fifo_clr_r      <= 1'b0;
      dma_en          <= 1'b0;
      dma_dbl         <= 1'b0;
      dma_oneshot     <= 1'b0;
      frame_irq       <= 1'b0;
      fifo_ovf_sticky <= 1'b0;
      dma_done_irq    <= 1'b0;
      dma_ovf_sticky  <= 1'b0;
      dma_last_buf_r  <= 1'b0;
      frame_cnt       <= 32'd0;
      dma_base0       <= 32'h87E0_0000;
      dma_base1       <= 32'h87F0_0000;
      fr_s1           <= 1'b0;
      fr_s2           <= 1'b0;
      fr_s3           <= 1'b0;
      ovf_s1          <= 1'b0;
      ovf_s2          <= 1'b0;
      ovf_s3          <= 1'b0;
      ddone_s1        <= 1'b0;
      ddone_s2        <= 1'b0;
      ddone_s3        <= 1'b0;
      dovf_s1         <= 1'b0;
      dovf_s2         <= 1'b0;
      dovf_s3         <= 1'b0;
      dbusy_s1        <= 1'b0;
      dbusy_s2        <= 1'b0;
      dlbuf_s1        <= 1'b0;
      dlbuf_s2        <= 1'b0;
    end
    else begin
      // 单拍自清脉冲默认拉低
      ack           <= 1'b0;
      sccb_wr_pulse <= 1'b0;
      sccb_rd_pulse <= 1'b0;
      fifo_clr_r    <= 1'b0;

      // 多域 CDC 同步移位链每拍推进
      fr_s1    <= frame_tgl_pclk;
      fr_s2    <= fr_s1;
      fr_s3    <= fr_s2;
      ovf_s1   <= ovf_tgl_pclk;
      ovf_s2   <= ovf_s1;
      ovf_s3   <= ovf_s2;
      ddone_s1 <= dma_done_tgl_i;
      ddone_s2 <= ddone_s1;
      ddone_s3 <= ddone_s2;
      dovf_s1  <= dma_ovf_tgl_i;
      dovf_s2  <= dovf_s1;
      dovf_s3  <= dovf_s2;
      dbusy_s1 <= dma_busy_i;
      dbusy_s2 <= dbusy_s1;
      dlbuf_s1 <= dma_last_buf_i;
      dlbuf_s2 <= dlbuf_s1;

      // 捕获跨时钟域事件脉冲并更新中断/粘滞状态
      if (frame_pulse_sys) begin
        frame_irq <= 1'b1;
        frame_cnt <= frame_cnt + 32'd1;
      end
      if (ovf_pulse_sys) begin
        fifo_ovf_sticky <= 1'b1;
      end
      if (ddone_pulse_sys) begin
        dma_done_irq   <= 1'b1;
        dma_last_buf_r <= dlbuf_s2;
        // ONESHOT 单帧拍照保护: 硬件在首帧完全落盘瞬间立即撤销 dma_en，
        // 避免软件中断响应延迟导致下一帧覆盖刚拍好的静态画面！
        if (dma_oneshot) dma_en <= 1'b0;
      end
      if (dovf_pulse_sys) begin
        dma_ovf_sticky <= 1'b1;
      end

      // 异步 BRAM FIFO 同步读第 2 拍: 返回刚弹出的 RGB565 像素 ([16]=1 表示有效)
      if (px_rd_pend) begin
        px_rd_pend <= 1'b0;
        ack        <= 1'b1;
        rdata      <= {15'd0, 1'b1, fifo_rdata};
      end
      else if (do_req) begin
        if (we) begin
          ack   <= 1'b1;
          rdata <= 32'd0;
          case (off)
            5'h00: begin
              // SCCB 读写触发带 !sccb_busy 保护，避免打断正在进行的串行事务
              if (wdata[0] && !sccb_busy) sccb_wr_pulse <= 1'b1;
              if (wdata[1] && !sccb_busy) sccb_rd_pulse <= 1'b1;
              cam_pwdn    <= wdata[2];
              cam_rst_n   <= wdata[3];
              cap_en      <= wdata[4];
              irq_en      <= wdata[5];
              vsync_inv   <= wdata[6];
              byte_swap   <= wdata[7];
              fifo_clr_r  <= wdata[8];
              dma_en      <= wdata[9];
              dma_dbl     <= wdata[10];
              dma_oneshot <= wdata[11];
            end
            5'h04: begin
              // STAT 中四个粘滞/中断标志均采用 W1C (写 1 清零，写 0 保持)
              if (wdata[2]) frame_irq       <= 1'b0;
              if (wdata[5]) fifo_ovf_sticky <= 1'b0;
              if (wdata[7]) dma_done_irq    <= 1'b0;
              if (wdata[8]) dma_ovf_sticky  <= 1'b0;
            end
            5'h08: begin
              sccb_addr_r  <= wdata[15:0];
              sccb_wdata_r <= wdata[23:16];
            end
            5'h18: dma_base0 <= wdata;
            5'h1C: dma_base1 <= wdata;
            default: ;
          endcase
        end
        else if (off == 5'h10) begin
          // 读 +0x10 PIXEL: 非空则发起 BRAM 读并等待下一拍返回；为空则当拍返回 0 ([16]=0)
          if (!fifo_empty) begin
            px_rd_pend <= 1'b1;
          end
          else begin
            ack   <= 1'b1;
            rdata <= 32'd0;    // [16]=0 表示 FIFO 为空
          end
        end
        else begin
          ack <= 1'b1;
          case (off)
            5'h00:   rdata <= {20'd0, dma_oneshot, dma_dbl, dma_en, 1'b0, byte_swap, vsync_inv, irq_en, cap_en, cam_rst_n, cam_pwdn, 2'b00};
            5'h04:   rdata <= {22'd0, dma_last_buf_r, dma_ovf_sticky, dma_done_irq, dbusy_s2, fifo_ovf_sticky, fifo_full, fifo_empty, frame_irq, sccb_nack, sccb_busy};
            5'h08:   rdata <= {8'd0, sccb_wdata_r, sccb_addr_r};
            5'h0C:   rdata <= {24'd0, sccb_rdata};
            5'h14:   rdata <= frame_cnt;
            5'h18:   rdata <= dma_base0;
            5'h1C:   rdata <= dma_base1;
            default: rdata <= 32'd0;
          endcase
        end
      end
    end
  end

endmodule
