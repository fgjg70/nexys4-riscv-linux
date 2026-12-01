`timescale 1ns/1ps

// ============================================================================
// cam_dma.v — OV5640 cam_pclk -> 75 MHz MIG 128-bit DDR2 双缓冲 Write DMA (纯 Verilog-2001)
// ----------------------------------------------------------------------------
// 架构要点 (零侵入 100 MHz CPU 路径，支持实时预览、双缓冲乒乓与单帧抓拍):
//   1) cam_pclk 域直采 D[7:0]/HREF/VSYNC，严格在 VSYNC 帧界启动对齐，杜绝半帧错位；
//   2) 每 8 个 RGB565 像素打包为 128-bit 小端字 (pixel0=bits[15:0] .. pixel7=bits[127:112]，
//      与 vga_dma.v 及 Linux simple-framebuffer r5g6b5 完全一致)，附带 SOF/EOF 帧界标记；
//   3) 128 × 130-bit BRAM 异步 FIFO (2×RAMB36E1，零厂商原语) 直跨 cam_pclk -> mig_clk (75 MHz)；
//   4) mig_clk 域按 FIFO 自带 SOF/EOF 精确锚定与切帧，叠加 wr_cnt 上界护栏与停用自动复位，
//      杜绝中途关停或短帧引发的地址漂移/DDR2 回绕；支持 BASE0 (0x87E0_0000) / BASE1 (0x87F0_0000)
//      自动乒乓双缓冲；每帧全部 128-bit 突发真实落盘 MIG 后翻转 done_tgl 并更新 last_buf。
// ============================================================================

module cam_dma #(
  parameter [9:0] H_ACTIVE    = 10'd640,
  parameter [9:0] V_ACTIVE    = 10'd480,
  parameter       FIFO_ADDR_W = 7        // 深度 128 × 130-bit = 1,024 像素 (2×RAMB36E1)
)(
  // 来自 ov5640_capture 的准静态控制与反馈 (sys_clk 域)
  input  wire         dma_en_sys,
  input  wire         dma_dbl_sys,
  input  wire         vsync_inv_sys,
  input  wire         byte_swap_sys,
  input  wire [31:0]  base0_sys,
  input  wire [31:0]  base1_sys,
  output reg          done_tgl_o,        // mig_clk 域翻转信号: 整帧落盘完成
  output reg          last_buf_o,        // mig_clk 域: 最近完成帧所在缓冲 (0=BASE0, 1=BASE1)
  output reg          ovf_tgl_o,         // cam_pclk 域翻转信号: FIFO 溢出告警
  output wire         busy_o,            // mig_clk 域状态

  // OV5640 DVP 物理输入 (cam_pclk 域)
  input  wire         cam_pclk,
  input  wire         cam_vsync,
  input  wire         cam_href,
  input  wire [7:0]   cam_d,

  // 75 MHz MIG 写 DMA 接口 (对接 mig_ddr2_bridge dma_wr_*)
  input  wire         mig_clk,
  input  wire         mig_rst,
  input  wire         init_calib_complete,
  output wire         dma_wr_req,
  output wire [26:0]  dma_wr_addr,
  output wire [127:0] dma_wr_data,
  output wire [15:0]  dma_wr_mask,
  input  wire         dma_wr_gnt
);

  localparam [15:0] TOTAL_BURSTS = (H_ACTIVE * V_ACTIVE) / 8;

  // ==========================================================================
  // 1. cam_pclk 域异步复位同步 + VSYNC 帧对齐 + 8 像素 (128-bit) 打包
  // ==========================================================================
  (* ASYNC_REG = "TRUE" *) reg pclk_rst_s1;
  (* ASYNC_REG = "TRUE" *) reg pclk_rst_s2;
  always @(posedge cam_pclk or posedge mig_rst) begin
    if (mig_rst) begin
      pclk_rst_s1 <= 1'b1;
      pclk_rst_s2 <= 1'b1;
    end
    else begin
      pclk_rst_s1 <= 1'b0;
      pclk_rst_s2 <= pclk_rst_s1;
    end
  end
  wire pclk_rst = pclk_rst_s2;

  (* ASYNC_REG = "TRUE" *) reg en_p1, en_p2;
  (* ASYNC_REG = "TRUE" *) reg vsi_p1, vsi_p2;
  (* ASYNC_REG = "TRUE" *) reg bsw_p1, bsw_p2;

  reg         vs_d1;
  reg         frame_armed;
  reg         byte_hi_vld;
  reg [7:0]   byte_hi;
  reg [111:0] pack_lo;      // 缓存前 7 个像素 (pix0..pix6)
  reg [2:0]   pack_idx;     // 0..7
  reg [15:0]  burst_cnt;    // 本帧已推入 FIFO 的 128-bit 突发计数
  reg         fifo_wr_en;
  reg [129:0] fifo_wr_data; // {is_sof, is_eof, pix7..pix0}

  wire        fifo_wr_full;
  wire        fifo_wr_ovf;
  wire        vsync_eff = vsi_p2 ? ~cam_vsync : cam_vsync;
  wire [15:0] cur_px    = bsw_p2 ? {cam_d, byte_hi} : {byte_hi, cam_d};

  always @(posedge cam_pclk or posedge pclk_rst) begin
    if (pclk_rst) begin
      en_p1        <= 1'b0;
      en_p2        <= 1'b0;
      vsi_p1       <= 1'b0;
      vsi_p2       <= 1'b0;
      bsw_p1       <= 1'b0;
      bsw_p2       <= 1'b0;
      vs_d1        <= 1'b0;
      frame_armed  <= 1'b0;
      byte_hi_vld  <= 1'b0;
      byte_hi      <= 8'd0;
      pack_lo      <= 112'd0;
      pack_idx     <= 3'd0;
      burst_cnt    <= 16'd0;
      fifo_wr_en   <= 1'b0;
      fifo_wr_data <= 130'd0;
      ovf_tgl_o    <= 1'b0;
    end
    else begin
      en_p1      <= dma_en_sys;
      en_p2      <= en_p1;
      vsi_p1     <= vsync_inv_sys;
      vsi_p2     <= vsi_p1;
      bsw_p1     <= byte_swap_sys;
      bsw_p2     <= bsw_p1;
      vs_d1      <= vsync_eff;
      fifo_wr_en <= 1'b0;

      if (fifo_wr_ovf) ovf_tgl_o <= ~ovf_tgl_o;

      if (!en_p2) begin
        // 停用时保持未武装；若正在帧中，等本帧结束或直接丢弃未满字
        frame_armed <= 1'b0;
        byte_hi_vld <= 1'b0;
        pack_idx    <= 3'd0;
        burst_cnt   <= 16'd0;
      end
      else if (vsync_eff && !vs_d1) begin
        // 仅在真实 VSYNC 上升沿武装新帧，确保像素 0 绝对对齐帧首
        frame_armed <= 1'b1;
        byte_hi_vld <= 1'b0;
        pack_idx    <= 3'd0;
        burst_cnt   <= 16'd0;
      end
      else if (frame_armed && cam_href && !vsync_eff) begin
        if (!byte_hi_vld) begin
          byte_hi     <= cam_d;
          byte_hi_vld <= 1'b1;
        end
        else begin
          byte_hi_vld <= 1'b0;
          if (burst_cnt < TOTAL_BURSTS) begin
            case (pack_idx)
              3'd0: begin pack_lo[ 15:  0] <= cur_px; pack_idx <= 3'd1; end
              3'd1: begin pack_lo[ 31: 16] <= cur_px; pack_idx <= 3'd2; end
              3'd2: begin pack_lo[ 47: 32] <= cur_px; pack_idx <= 3'd3; end
              3'd3: begin pack_lo[ 63: 48] <= cur_px; pack_idx <= 3'd4; end
              3'd4: begin pack_lo[ 79: 64] <= cur_px; pack_idx <= 3'd5; end
              3'd5: begin pack_lo[ 95: 80] <= cur_px; pack_idx <= 3'd6; end
              3'd6: begin pack_lo[111: 96] <= cur_px; pack_idx <= 3'd7; end
              default: begin
                // 第 8 像素齐备: 推入 130-bit {is_sof, is_eof, pix7..pix0} 至异步 FIFO
                fifo_wr_en   <= 1'b1;
                fifo_wr_data <= {(burst_cnt == 16'd0), (burst_cnt == (TOTAL_BURSTS - 16'd1)), cur_px, pack_lo};
                pack_idx     <= 3'd0;
                burst_cnt    <= burst_cnt + 16'd1;
                if (burst_cnt == (TOTAL_BURSTS - 16'd1)) begin
                  frame_armed <= 1'b0; // 本帧采满，等待下次 VSYNC 再武装下帧
                end
              end
            endcase
          end
        end
      end
      else if (!cam_href) begin
        byte_hi_vld <= 1'b0;
      end
    end
  end

  // ==========================================================================
  // 2. 128 × 130-bit BRAM 异步 FIFO (cam_pclk -> mig_clk 75 MHz)
  // ==========================================================================
  wire         fifo_rd_en;
  wire [129:0] fifo_rd_data;
  wire         fifo_rd_empty;

  async_fifo #(
    .DATA_W (130),
    .ADDR_W (FIFO_ADDR_W)
  ) u_cam_fifo (
    .wr_clk       (cam_pclk),
    .wr_rst       (pclk_rst),
    .wr_en        (fifo_wr_en),
    .wr_data      (fifo_wr_data),
    .wr_full      (fifo_wr_full),
    .wr_ovf_pulse (fifo_wr_ovf),
    .rd_clk       (mig_clk),
    .rd_rst       (mig_rst),
    .rd_en        (fifo_rd_en),
    .rd_data      (fifo_rd_data),
    .rd_empty     (fifo_rd_empty)
  );

  // ==========================================================================
  // 3. mig_clk (75 MHz) 消费状态机 + SOF 强锚定 + 上界护栏 + 双缓冲乒乓地址管理
  // ==========================================================================
  (* ASYNC_REG = "TRUE" *) reg en_m1, en_m2;
  (* ASYNC_REG = "TRUE" *) reg dbl_m1, dbl_m2;

  localparam [1:0]
    W_IDLE = 2'd0,
    W_LOAD = 2'd1,
    W_SEND = 2'd2;

  reg [1:0]  w_state;
  reg        in_frame;      // 1 = 正在写一帧中, 0 = 下一字为新帧首字需重装基址
  reg        cur_buf;       // 当前写入缓冲索引: 0=BASE0, 1=BASE1
  reg [22:0] cur_line;      // 当前 16-byte 对齐行地址 (byte_addr[26:4])
  reg [15:0] wr_cnt;        // 本帧已送往 MIG 的 128-bit 突发计数 (防越界护栏)

  assign fifo_rd_en  = (w_state == W_IDLE) && init_calib_complete && !fifo_rd_empty;
  assign dma_wr_req  = (w_state == W_SEND);
  assign dma_wr_addr = {1'b0, cur_line, 3'b000};
  assign dma_wr_data = fifo_rd_data[127:0];
  assign dma_wr_mask = 16'h0000;
  assign busy_o      = in_frame || (w_state != W_IDLE) || !fifo_rd_empty;

  always @(posedge mig_clk or posedge mig_rst) begin
    if (mig_rst) begin
      en_m1      <= 1'b0;
      en_m2      <= 1'b0;
      dbl_m1     <= 1'b0;
      dbl_m2     <= 1'b0;
      w_state    <= W_IDLE;
      in_frame   <= 1'b0;
      cur_buf    <= 1'b0;
      cur_line   <= 23'h7E0000;
      wr_cnt     <= 16'd0;
      done_tgl_o <= 1'b0;
      last_buf_o <= 1'b0;
    end
    else begin
      en_m1  <= dma_en_sys;
      en_m2  <= en_m1;
      dbl_m1 <= dma_dbl_sys;
      dbl_m2 <= dbl_m1;

      case (w_state)
        W_IDLE: begin
          if (init_calib_complete && !fifo_rd_empty) begin
            // 同步 BRAM 读: 本拍拉高 fifo_rd_en，下拍进入 W_LOAD 后 fifo_rd_data[129:0] 就绪
            w_state <= W_LOAD;
          end
          else if (!en_m2 && fifo_rd_empty) begin
            // 软件中途关闭 DMA_EN 且 FIFO 排空后自动复位帧态与乒乓索引，杜绝残留状态与 busy 卡死
            in_frame <= 1'b0;
            wr_cnt   <= 16'd0;
            cur_buf  <= 1'b0;
          end
        end

        W_LOAD: begin
          if (fifo_rd_data[129] || !in_frame) begin
            // SOF 标记或新帧首突发: 强制重装帧缓冲基址并归零突发计数，彻底根除半帧中断引发的越界/回绕
            in_frame <= 1'b1;
            cur_line <= (dbl_m2 && cur_buf) ? base1_sys[26:4] : base0_sys[26:4];
            wr_cnt   <= 16'd0;
            w_state  <= W_SEND;
          end
          else if (wr_cnt >= TOTAL_BURSTS) begin
            // 硬件上界护栏: 丢弃超长突发，绝不写穿目标帧缓冲上界
            if (fifo_rd_data[128]) begin
              in_frame   <= 1'b0;
              wr_cnt     <= 16'd0;
              last_buf_o <= (dbl_m2 && cur_buf);
              done_tgl_o <= ~done_tgl_o;
              cur_buf    <= dbl_m2 ? ~cur_buf : 1'b0;
            end
            w_state <= W_IDLE;
          end
          else begin
            w_state <= W_SEND;
          end
        end

        W_SEND: begin
          if (dma_wr_gnt) begin
            if (fifo_rd_data[128]) begin
              // EOF 突发已被 MIG 接收: 整帧落盘，通知软件并切换乒乓缓冲
              in_frame   <= 1'b0;
              wr_cnt     <= 16'd0;
              last_buf_o <= (dbl_m2 && cur_buf);
              done_tgl_o <= ~done_tgl_o;
              cur_buf    <= dbl_m2 ? ~cur_buf : 1'b0;
            end
            else begin
              cur_line <= cur_line + 23'd1;
              wr_cnt   <= wr_cnt + 16'd1;
            end
            w_state <= W_IDLE;
          end
        end

        default: w_state <= W_IDLE;
      endcase
    end
  end

endmodule
