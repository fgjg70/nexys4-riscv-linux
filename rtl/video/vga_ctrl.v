`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// vga_ctrl.v — Nexys 4 DDR 800×600@60Hz SVGA 12-bit RGB444 控制器 (纯 Verilog-2001)
// ============================================================================
// 【模块定位】
//   SoC 视频显示控制与时序发生前端，挂载于系统 MMIO 总线基址 0x1000_2000，
//   向上游连接 CPU/MMIO 总线与 PLIC (Source 3 = VSYNC 帧中断)，
//   横向通过边带接口控制 vga_dma.v (DDR2 RGB565 帧缓冲读 DMA)，
//   向下游直接驱动 Nexys 4 DDR 板载 12-bit 电阻网络 DAC 与 VGA 模拟接口引脚。
//
// 【MMIO 寄存器映射 (基址 0x1000_2000, PLIC Source 3 = VSYNC 中断)】
//   +0x00 CTRL    : [0]=EN 输出使能 (复位默认 1, 上电即亮彩条便于验屏)
//                   [1]=MODE 模式选择 (0=内置 8 色彩条自检, 1=DDR2 DMA RGB565 帧缓冲流)
//                   [2]=IRQ_EN VSYNC 帧中断使能 (置 1 且 STAT[0]=1 时拉高 irq_o)
//   +0x04 STAT    : [0]=VSYNC_IRQ (写 1 清零 W1C，每完成一帧置 1)
//                   [1]=DMA_UNDERRUN (写 1 清零 W1C，vga_dma 发生像素欠载时置 1)
//                   [31:16]=FRAME_CNT (只读 16 位累计帧计数，随每次 VSYNC 翻转脉冲加 1)
//   +0x08 FB_BASE : DDR2 帧缓冲物理基址 (默认 0x87F0_0000，16 字节对齐，
//                   位于 128 MB DDR2 顶端 1 MB 区间，供 Linux simple-framebuffer 驱动使用)
//   +0x0C RES_ID  : 只读分辨率标识 {16'd800, 16'd600} (0x0320_0258)，便于驱动自探测
//
// 【VESA SVGA 800×600@60Hz 时序标准表 (vga_clk = 40.0 MHz，极性: HS/VS 均为正极性)】
//   精确 40.0 MHz MMCM 整数分频 (VCO=1200 MHz / 30)，实际场频:
//     40,000,000 / (1056 × 628) = 60.317 Hz (完全符合 VESA SVGA 规范)。
//
//   +-----------+------------+------------+------------+------------+--------+------+
//   | 扫描方向  | 有效显示区 | 前肩 (FP)  | 同步脉冲   | 后肩 (BP)  | 总周期 | 极性 |
//   +-----------+------------+------------+------------+------------+--------+------+
//   | 水平 H    | 800 px     | 40 px      | 128 px     | 88 px      | 1056px | 正(1)|
//   | 垂直 V    | 600 lines  | 1 line     | 4 lines    | 23 lines   | 628 ln | 正(1)|
//   +-----------+------------+------------+------------+------------+--------+------+
//   (参数化设计：覆写参数即可兼容 640×480@60Hz 负极性模式)
//
// 【双时钟域结构与关键机制】
//   1) RGB565 -> RGB444 截断映射:
//      R[3:0] = px_rgb565[15:12],  G[3:0] = px_rgb565[10:7],  B[3:0] = px_rgb565[4:1]。
//   2) 内置 8 色彩条 vs DMA 像素流双模:
//      上电默认 MODE=0 输出 8 条等宽 (BAR_W = H_ACTIVE/8 = 100 px) 彩条；写 CTRL[1]=1 切入 DMA。
//   3) 基于翻转 (Toggle) 的跨时钟域事件上报 (40 MHz vga_clk -> 100 MHz sys_clk):
//      - 每帧末拍翻转 vs_tgl_vga -> sys_clk 经 2-FF ASYNC_REG + 异或检边产生 1 拍 vs_pulse_sys。
// ============================================================================

module vga_ctrl #(
  parameter [10:0] H_ACTIVE = 11'd800,   // 行有效显示像素数
  parameter [10:0] H_FP     = 11'd40,    // 行前肩
  parameter [10:0] H_SYNC   = 11'd128,   // 行同步脉宽
  parameter [10:0] H_TOTAL  = 11'd1056,  // 行总周期
  parameter [10:0] V_ACTIVE = 11'd600,   // 场有效显示行数
  parameter [10:0] V_FP     = 11'd1,     // 场前肩
  parameter [10:0] V_SYNC   = 11'd4,     // 场同步脉宽
  parameter [10:0] V_TOTAL  = 11'd628,   // 场总行数
  parameter        HS_POL   = 1'b1,      // 1=正极性 (VESA 800x600@60Hz), 0=负极性 (640x480)
  parameter        VS_POL   = 1'b1       // 1=正极性 (VESA 800x600@60Hz), 0=负极性 (640x480)
)(
  // ---- 系统总线时钟域 (sys_clk = 100 MHz) ----
  input  wire        sys_clk,           // 系统总线主时钟
  input  wire        sys_rst,           // 系统高有效同步释放复位
  input  wire        req,               // MMIO 访问请求 (高有效)
  input  wire        we,                // 写使能 (1=写寄存器, 0=读寄存器)
  input  wire [31:0] addr,              // 字节地址 (仅译码低 4 位 addr[3:0])
  input  wire [31:0] wdata,             // 写入数据
  input  wire [3:0]  wstrb,             // 字节写选通 (本控制寄存器按整字写入)
  output reg         ack,               // MMIO 应答脉冲 (单拍高有效)
  output reg  [31:0] rdata,             // MMIO 读回数据
  output wire        irq_o,             // 送往 PLIC Source 3 的高电平中断请求

  // ---- 帧缓冲 DMA 边带控制 (sys_clk 域输出 + vga_clk 域欠载翻转输入) ----
  output wire        dma_en_o,          // DMA 使能指示 (reg_en && reg_mode)，送往 vga_dma
  output wire [31:0] fb_base_o,         // 帧缓冲 DDR2 物理基址，由 vga_dma 在 VBLANK 锁存
  input  wire        dma_underrun_i,    // 来自 vga_dma 的欠载翻转信号 (每发生一次欠载翻转)

  // ---- VGA 像素时钟域 (vga_clk = 40.0 MHz SVGA) ----
  input  wire        vga_clk,           // 40 MHz 像素扫描时钟
  input  wire        vga_rst,           // 40 MHz 域复位 (仅依赖 MMCM 锁定，不等 DDR2 校准)

  // ---- 外部像素流接口 (对接 vga_dma，vga_clk 域同步) ----
  output wire        px_active,         // 当前处于有效显示区域标志 (800×600)
  output wire [10:0] px_x,              // 当前水平像素坐标 [0..1055]
  output wire [10:0] px_y,              // 当前垂直扫描行号 [0..627]
  input  wire [15:0] px_rgb565,         // 外部传入的当前像素 RGB565 色彩 (与 px_x/px_y 同拍)

  // ---- Nexys 4 DDR 物理 12-bit VGA 引脚 (已寄存，无毛刺) ----
  output reg  [3:0]  vga_r,             // 4-bit 红色 DAC 输出
  output reg  [3:0]  vga_g,             // 4-bit 绿色 DAC 输出
  output reg  [3:0]  vga_b,             // 4-bit 蓝色 DAC 输出
  output reg         vga_hs,            // 行同步脉冲 (由 HS_POL 控制极性)
  output reg         vga_vs             // 场同步脉冲 (由 VS_POL 控制极性)
);

  // 每条彩条宽度 = H_ACTIVE / 8 (800px 下为 100px)
  localparam [10:0] BAR_W = H_ACTIVE >> 3;

  // ==========================================================================
  // 2. sys_clk (100 MHz) MMIO 寄存器与跨时钟域事件接收链
  // ==========================================================================
  reg        reg_en;        // CTRL[0]: VGA 输出总使能 (复位=1，立即点亮硬件彩条)
  reg        reg_mode;      // CTRL[1]: 0=内置 8 色彩条, 1=DDR2 DMA 外部像素流
  reg        reg_irq_en;    // CTRL[2]: VSYNC 中断使能
  reg        vsync_irq;     // STAT[0]: VSYNC 挂起标志 (W1C)
  reg        dma_underrun;  // STAT[1]: DMA FIFO 欠载粘滞告警 (W1C)
  reg [15:0] frame_cnt;     // STAT[31:16]: 累计完整帧计数器
  reg [31:0] fb_base;       // +0x08 FB_BASE: DDR2 帧缓冲起始物理地址

  // 仅当总使能与 DMA 模式均打开时才允许 vga_dma 从 DDR2 发起读突发，彩条模式下零 DDR2 带宽占用
  assign dma_en_o  = reg_en && reg_mode;
  assign fb_base_o = fb_base;

  // VSYNC 翻转同步链 (vga_clk -> sys_clk):
  //   vs_s1/vs_s2 为 2-FF ASYNC_REG 亚稳态滤波；vs_s3 延时一拍用于边沿检测；
  //   每当 vs_tgl_vga 翻转 (0->1 或 1->0)，vs_s2 ^ vs_s3 在 sys_clk 域生成恰好 1 拍高脉冲。
  reg                          vs_tgl_vga;
  (* ASYNC_REG = "TRUE" *) reg vs_s1;
  (* ASYNC_REG = "TRUE" *) reg vs_s2;
  reg                          vs_s3;
  wire       vs_pulse_sys = vs_s2 ^ vs_s3;

  // DMA 欠载翻转同步链 (vga_clk -> sys_clk)，原理与 VSYNC 同步链相同
  (* ASYNC_REG = "TRUE" *) reg ur_s1;
  (* ASYNC_REG = "TRUE" *) reg ur_s2;
  reg                          ur_s3;
  wire       ur_pulse_sys = ur_s2 ^ ur_s3;

  // 单拍 MMIO 握手防重入: 上一拍刚发完 ack 时即使主设备尚未撤 req 也不重复执行
  wire [3:0] off    = addr[3:0];
  wire       do_req = req && !ack;

  // PLIC Source 3 电平触发中断输出: 需软件清零 vsync_irq (写 STAT[0]=1) 后撤销
  assign irq_o = reg_irq_en && vsync_irq;

  // ---- sys_clk 域主控逻辑: CDC 事件采样 + MMIO 读写响应 ----
  // 注意: 当同一 sys_clk 拍内同时发生硬件事件置位与软件 W1C 写 1 清零时，
  // 下面代码中 MMIO 写分支排在后面，故按 Verilog 非阻塞赋值规则以写清零生效 (同时 frame_cnt 仍正常递增)。
  always @(posedge sys_clk or posedge sys_rst) begin
    if (sys_rst) begin
      ack          <= 1'b0;
      rdata        <= 32'd0;
      reg_en       <= 1'b1;      // 上电默认输出彩条便于实板即刻验屏
      reg_mode     <= 1'b0;
      reg_irq_en   <= 1'b0;
      vsync_irq    <= 1'b0;
      dma_underrun <= 1'b0;
      frame_cnt    <= 16'd0;
      fb_base      <= 32'h87F0_0000;
      vs_s1        <= 1'b0;
      vs_s2        <= 1'b0;
      vs_s3        <= 1'b0;
      ur_s1        <= 1'b0;
      ur_s2        <= 1'b0;
      ur_s3        <= 1'b0;
    end
    else begin
      ack   <= do_req;
      vs_s1 <= vs_tgl_vga;
      vs_s2 <= vs_s1;
      vs_s3 <= vs_s2;
      ur_s1 <= dma_underrun_i;
      ur_s2 <= ur_s1;
      ur_s3 <= ur_s2;

      // 捕获 25 MHz 域传来的帧末 VSYNC 事件: 置中断标志并递增帧计数
      if (vs_pulse_sys) begin
        vsync_irq <= 1'b1;
        frame_cnt <= frame_cnt + 16'd1;
      end
      // 捕获 vga_dma 欠载告警事件: 锁存粘滞位供驱动诊断带宽瓶颈
      if (ur_pulse_sys) begin
        dma_underrun <= 1'b1;
      end

      // MMIO 寄存器读写译码 (1 拍完成应答)
      if (do_req) begin
        if (we) begin
          rdata <= 32'd0;
          case (off)
            4'h0: begin
              reg_en     <= wdata[0];
              reg_mode   <= wdata[1];
              reg_irq_en <= wdata[2];
            end
            4'h4: begin
              // W1C (Write-1-to-Clear): 仅清零写入位为 1 的状态，互不干扰
              if (wdata[0]) vsync_irq    <= 1'b0;
              if (wdata[1]) dma_underrun <= 1'b0;
            end
            4'h8: fb_base <= wdata;
            default: ;
          endcase
        end
        else begin
          case (off)
            4'h0:    rdata <= {29'd0, reg_irq_en, reg_mode, reg_en};
            4'h4:    rdata <= {frame_cnt, 14'd0, dma_underrun, vsync_irq};
            4'h8:    rdata <= fb_base;
            4'hC:    rdata <= {5'd0, H_ACTIVE, 5'd0, V_ACTIVE}; // 只读分辨率标识 (驱动自探测)
            default: rdata <= 32'd0;
          endcase
        end
      end
    end
  end

  // ==========================================================================
  // 3. vga_clk (40 MHz SVGA) 扫描坐标发生器、彩条/RGB565 色彩转换与消隐输出
  // ==========================================================================
  // 控制信号从 100 MHz sys_clk 同步至 40 MHz vga_clk (2-FF ASYNC_REG 防亚稳态)
  (* ASYNC_REG = "TRUE" *) reg en_s1;
  (* ASYNC_REG = "TRUE" *) reg en_s2;
  (* ASYNC_REG = "TRUE" *) reg mode_s1;
  (* ASYNC_REG = "TRUE" *) reg mode_s2;
  reg [10:0] h_cnt;         // 水平像素计数器 [0..1055]
  reg [10:0] v_cnt;         // 垂直扫描行计数器 [0..627]

  // 实时输出当前扫描位置与有效显示窗口，供 vga_dma 精确调度 VBLANK 预填充与逐像素移位
  assign px_active = (h_cnt < H_ACTIVE) && (v_cnt < V_ACTIVE);
  assign px_x      = h_cnt;
  assign px_y      = v_cnt;

  // 内置 8 色彩条自检画面 (800px 下每条宽 BAR_W=100 像素):
  //   从左至右依次为: 白(FFF) / 黄(FF0) / 青(0FF) / 绿(0F0) / 品红(F0F) / 红(F00) / 蓝(00F) / 黑(000)
  reg [11:0] bar_rgb444;
  always @(*) begin
    if      (h_cnt < (BAR_W * 11'd1)) bar_rgb444 = 12'hFFF;
    else if (h_cnt < (BAR_W * 11'd2)) bar_rgb444 = 12'hFF0;
    else if (h_cnt < (BAR_W * 11'd3)) bar_rgb444 = 12'h0FF;
    else if (h_cnt < (BAR_W * 11'd4)) bar_rgb444 = 12'h0F0;
    else if (h_cnt < (BAR_W * 11'd5)) bar_rgb444 = 12'hF0F;
    else if (h_cnt < (BAR_W * 11'd6)) bar_rgb444 = 12'hF00;
    else if (h_cnt < (BAR_W * 11'd7)) bar_rgb444 = 12'h00F;
    else                              bar_rgb444 = 12'h000;
  end

  // RGB565 (R5:G6:B5) -> RGB444 (R4:G4:B4) 高位截断映射:
  //   取 R[15:12] (丢弃 LSB R[11])、G[10:7] (丢弃低 2 位 G[6:5])、B[4:1] (丢弃 LSB B[0])
  wire [11:0] stream_rgb444 = {px_rgb565[15:12], px_rgb565[10:7], px_rgb565[4:1]};
  // 依据同步后的模式位选择输出源: 0=硬件彩条, 1=DDR2 DMA 外部像素流
  wire [11:0] out_rgb444    = mode_s2 ? stream_rgb444 : bar_rgb444;
  wire        hs_active     = (h_cnt >= (H_ACTIVE + H_FP)) && (h_cnt < (H_ACTIVE + H_FP + H_SYNC));
  wire        vs_active     = (v_cnt >= (V_ACTIVE + V_FP)) && (v_cnt < (V_ACTIVE + V_FP + V_SYNC));

  // ---- 25 MHz 扫描计数与全寄存输出级 ----
  // 为什么把 vga_hs / vga_vs / vga_r / vga_g / vga_b 全部寄存 1 拍输出？
  //   1) 消除组合比较毛刺，防止模拟 VGA 电阻 DAC 出现色边噪点或同步误触发；
  //   2) HS/VS 与 RGB 均基于同一拍的 h_cnt/v_cnt 同步寄存，天然保持 0 像素相位对齐；
  //   3) 消隐期 (!px_active) 或关闭使能 (!en_s2) 时强制 RGB=0，严格满足 VGA 黑电平消隐规范
  //      (否则显示器会在行/场消隐期错误钳位黑电平基准，导致整屏偏暗或偏色)。
  always @(posedge vga_clk or posedge vga_rst) begin
    if (vga_rst) begin
      en_s1      <= 1'b1;
      en_s2      <= 1'b1;
      mode_s1    <= 1'b0;
      mode_s2    <= 1'b0;
      h_cnt      <= 11'd0;
      v_cnt      <= 11'd0;
      vs_tgl_vga <= 1'b0;
      vga_hs     <= ~HS_POL;
      vga_vs     <= ~VS_POL;
      vga_r      <= 4'd0;
      vga_g      <= 4'd0;
      vga_b      <= 4'd0;
    end
    else begin
      en_s1   <= reg_en;
      en_s2   <= en_s1;
      mode_s1 <= reg_mode;
      mode_s2 <= mode_s1;

      // 行/场二维光栅扫描计数: 1056 像素/行 × 628 行/帧
      if (h_cnt == (H_TOTAL - 11'd1)) begin
        h_cnt <= 11'd0;
        if (v_cnt == (V_TOTAL - 11'd1)) begin
          v_cnt      <= 11'd0;
          // 每帧最后 1 拍 (1055, 627) 翻转 VSYNC 跨时钟标志，触发 sys_clk 帧计数与 PLIC 中断
          vs_tgl_vga <= ~vs_tgl_vga;
        end
        else begin
          v_cnt <= v_cnt + 11'd1;
        end
      end
      else begin
        h_cnt <= h_cnt + 11'd1;
      end

      // 可配置极性行/场同步脉冲生成 (SVGA 800×600@60Hz 为正极性 HS_POL=VS_POL=1)
      vga_hs <= HS_POL ? hs_active : ~hs_active;
      vga_vs <= VS_POL ? vs_active : ~vs_active;

      // 有效显示窗口输出 RGB444，消隐期或禁能时严格输出黑电平 (0, 0, 0)
      if (en_s2 && px_active) begin
        vga_r <= out_rgb444[11:8];
        vga_g <= out_rgb444[7:4];
        vga_b <= out_rgb444[3:0];
      end
      else begin
        vga_r <= 4'd0;
        vga_g <= 4'd0;
        vga_b <= 4'd0;
      end
    end
  end

endmodule
