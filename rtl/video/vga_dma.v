`timescale 1ns/1ps

// ============================================================================
// vga_dma.v — 75 MHz MIG 128-bit -> 40 MHz SVGA RGB565 帧缓冲 Read DMA (纯 Verilog-2001)
// ----------------------------------------------------------------------------
// 架构要点 (零侵入 100 MHz CPU 路径，完美对接 Linux simple-framebuffer r5g6b5):
//   1) 256 × 128-bit (4 KB = 2,048 像素 = 2.56 条 800px 扫描行) BRAM 异步 FIFO:
//        - 复用已签核 async_fifo.v (零厂商原语，推断 RAMB36E1)
//   2) 帧同步与无撕裂预填充:
//        - 行 V_ACTIVE (600): VGA 侧清空 FIFO 中任何残余陈旧字 (<=256 拍)，杜绝开关/切换错位
//        - 行 V_ACTIVE+1, px_x==0: 翻转 frame_start_tgl -> MIG 侧锁存 fb_base[26:4] 并在剩余
//          27 行 VBLANK (~0.71 ms) 内将 FIFO 预填满至 2,048 像素
//        - 行 V_TOTAL-1, px_x==H_TOTAL-3: 提前预读首组 8 像素 (128-bit) 装入 px_buf
//        - 有效扫描期每像素右移 16-bit (小端 pixel0=bits[15:0])，在 px_idx==6 时预取下组 8 像素，
//          全帧精确匹配 (H_ACTIVE*V_ACTIVE)/8 次读突发 (800x600 = 60,000 次)，零气泡、零偏移！
// ============================================================================

module vga_dma #(
  parameter [10:0] H_ACTIVE    = 11'd800,
  parameter [10:0] V_ACTIVE    = 11'd600,
  parameter [10:0] H_TOTAL     = 11'd1056,
  parameter [10:0] V_TOTAL     = 11'd628,
  parameter        FIFO_ADDR_W = 8        // 深度 256 × 128-bit = 2,048 像素 (2.56 条 800px 扫描行)
)(
  // 来自 vga_ctrl 的控制输入 (sys_clk 域，准静态)
  input  wire         dma_en_sys,
  input  wire [31:0]  fb_base_sys,

  // 75 MHz MIG 侧读 DMA 接口 (对接 mig_ddr2_bridge dma_rd_*)
  input  wire         mig_clk,
  input  wire         mig_rst,
  input  wire         init_calib_complete,
  output wire         dma_rd_req,
  output wire [26:0]  dma_rd_addr,
  input  wire         dma_rd_gnt,
  input  wire         dma_rd_valid,
  input  wire [127:0] dma_rd_data,

  // 40 MHz SVGA 像素时钟域 (对接 vga_ctrl px_*)
  input  wire         vga_clk,
  input  wire         vga_rst,
  input  wire         px_active,
  input  wire [10:0]  px_x,
  input  wire [10:0]  px_y,
  output wire [15:0]  px_rgb565,
  output reg          underrun_tgl
);

  localparam [16:0] TOTAL_BURSTS = (H_ACTIVE * V_ACTIVE) / 8;

  // ==========================================================================
  // 1. 128-bit 双时钟行异步 FIFO (mig_clk 75 MHz -> vga_clk 25 MHz)
  // ==========================================================================
  wire         fifo_wr_en;
  wire         fifo_wr_full;
  wire [FIFO_ADDR_W:0] fifo_wr_level;
  wire         fifo_rd_en;
  wire [127:0] fifo_rd_data;
  wire         fifo_rd_empty;

  async_fifo #(
    .DATA_W (128),
    .ADDR_W (FIFO_ADDR_W)
  ) u_px_fifo (
    .wr_clk       (mig_clk),
    .wr_rst       (mig_rst),
    .wr_en        (fifo_wr_en),
    .wr_data      (dma_rd_data),
    .wr_full      (fifo_wr_full),
    .wr_level     (fifo_wr_level),
    .wr_ovf_pulse (),
    .rd_clk       (vga_clk),
    .rd_rst       (vga_rst),
    .rd_en        (fifo_rd_en),
    .rd_data      (fifo_rd_data),
    .rd_empty     (fifo_rd_empty)
  );

  // ==========================================================================
  // 2. vga_clk (25 MHz) 帧同步、VBLANK 清空/预读与 8 像素串行解包
  // ==========================================================================
  (* ASYNC_REG = "TRUE" *) reg en_v1;
  (* ASYNC_REG = "TRUE" *) reg en_v2;
  reg         frame_start_tgl;
  reg [127:0] px_buf;
  reg [2:0]   px_idx;
  reg         px_loaded;
  reg         preload_pend;
  reg         refill_pend;

  wire vblank_drain  = (px_y == V_ACTIVE);
  wire vblank_kick   = (px_y == (V_ACTIVE + 11'd1)) && (px_x == 11'd0);
  wire preload_cycle = (px_y == (V_TOTAL - 11'd1))  && (px_x == (H_TOTAL - 11'd3));
  wire last_group    = (px_y == (V_ACTIVE - 11'd1)) && (px_x >= (H_ACTIVE - 11'd8));
  wire need_refill   = en_v2 && px_active && px_loaded && (px_idx == 3'd6) && !last_group;
  wire need_preload  = en_v2 && preload_cycle;

  assign fifo_rd_en = (vblank_drain && !fifo_rd_empty) ||
                      (need_preload && !fifo_rd_empty) ||
                      (need_refill  && !fifo_rd_empty);
  assign px_rgb565  = (en_v2 && px_loaded) ? px_buf[15:0] : 16'd0;

  always @(posedge vga_clk or posedge vga_rst) begin
    if (vga_rst) begin
      en_v1           <= 1'b0;
      en_v2           <= 1'b0;
      frame_start_tgl <= 1'b0;
      px_buf          <= 128'd0;
      px_idx          <= 3'd0;
      px_loaded       <= 1'b0;
      preload_pend    <= 1'b0;
      refill_pend     <= 1'b0;
      underrun_tgl    <= 1'b0;
    end
    else begin
      en_v1 <= dma_en_sys;
      en_v2 <= en_v1;

      preload_pend <= 1'b0;

      // 帧尾 VBLANK 行 0 清空陈旧像素并复位本地解包状态
      if (px_y == V_ACTIVE && px_x == 11'd0) begin
        px_loaded   <= 1'b0;
        px_idx      <= 3'd0;
        refill_pend <= 1'b0;
      end

      // 帧尾 VBLANK 行 1 触发 MIG 侧预填充下一帧 (支持无撕裂帧基址切换)
      if (vblank_kick && en_v2) begin
        frame_start_tgl <= ~frame_start_tgl;
      end

      // VBLANK 末行倒数第 3 拍预取本帧首组 8 像素，下拍锁入 px_buf
      if (need_preload) begin
        if (!fifo_rd_empty) begin
          preload_pend <= 1'b1;
        end
        else begin
          underrun_tgl <= ~underrun_tgl;
        end
      end
      if (preload_pend) begin
        px_buf    <= fifo_rd_data;
        px_idx    <= 3'd0;
        px_loaded <= 1'b1;
      end

      // 有效显示期逐像素移出 RGB565，每 8 像素无缝装载下一组 128-bit
      if (px_active && en_v2 && px_loaded) begin
        if (px_idx == 3'd6 && !last_group) begin
          if (!fifo_rd_empty) begin
            refill_pend <= 1'b1;
          end
          else begin
            refill_pend  <= 1'b0;
            underrun_tgl <= ~underrun_tgl;
          end
        end

        if (px_idx == 3'd7) begin
          px_buf      <= refill_pend ? fifo_rd_data : 128'd0;
          px_idx      <= 3'd0;
          refill_pend <= 1'b0;
        end
        else begin
          px_buf <= {16'd0, px_buf[127:16]};
          px_idx <= px_idx + 3'd1;
        end
      end
    end
  end

  // ==========================================================================
  // 3. mig_clk (75 MHz) 帧突发读取状态机
  // ==========================================================================
  (* ASYNC_REG = "TRUE" *) reg en_m1;
  (* ASYNC_REG = "TRUE" *) reg en_m2;
  (* ASYNC_REG = "TRUE" *) reg fs_m1;
  (* ASYNC_REG = "TRUE" *) reg fs_m2;
  reg                          fs_m3;
  wire                         fs_pulse = fs_m2 ^ fs_m3;

  localparam D_IDLE = 1'b0;
  localparam D_RUN  = 1'b1;

  reg        d_state;
  reg [3:0]  in_flight;
  reg [22:0] cur_line;      // 16 字节对齐行地址 (byte_addr[26:4])
  reg [16:0] bursts_left;

  wire [10:0] fifo_level_ext = {{(11 - FIFO_ADDR_W - 1){1'b0}}, fifo_wr_level};
  wire [10:0] fifo_cap_ext   = (11'd1 << FIFO_ADDR_W);

  assign dma_rd_req  = (d_state == D_RUN) && en_m2 && (in_flight < 4'd8) &&
                       (bursts_left != 17'd0) && !fifo_wr_full &&
                       ((fifo_level_ext + {7'd0, in_flight}) < fifo_cap_ext);
  assign dma_rd_addr = {1'b0, cur_line, 3'b000};
  assign fifo_wr_en  = (d_state == D_RUN) && (in_flight != 4'd0) && dma_rd_valid;

  always @(posedge mig_clk or posedge mig_rst) begin
    if (mig_rst) begin
      en_m1       <= 1'b0;
      en_m2       <= 1'b0;
      fs_m1       <= 1'b0;
      fs_m2       <= 1'b0;
      fs_m3       <= 1'b0;
      d_state     <= D_IDLE;
      in_flight   <= 4'd0;
      cur_line    <= 23'h7F0000;
      bursts_left <= 17'd0;
    end
    else begin
      en_m1 <= dma_en_sys;
      en_m2 <= en_m1;
      fs_m1 <= frame_start_tgl;
      fs_m2 <= fs_m1;
      fs_m3 <= fs_m2;

      case (d_state)
        D_IDLE: begin
          in_flight <= 4'd0;
          if (init_calib_complete && en_m2 && fs_pulse) begin
            cur_line    <= fb_base_sys[26:4];
            bursts_left <= TOTAL_BURSTS;
            d_state     <= D_RUN;
          end
        end

        D_RUN: begin
          if (dma_rd_req && dma_rd_gnt) begin
            cur_line    <= cur_line + 23'd1;
            bursts_left <= bursts_left - 17'd1;
          end

          case ({dma_rd_req && dma_rd_gnt, fifo_wr_en})
            2'b10: in_flight <= in_flight + 4'd1;
            2'b01: in_flight <= in_flight - 4'd1;
            default: ;
          endcase
          if ((in_flight == 4'd0) && ((bursts_left == 17'd0) || !en_m2)) begin
            d_state <= D_IDLE;
          end
        end

        default: d_state <= D_IDLE;
      endcase
    end
  end

endmodule
