`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// tb_vga_svga_bw.v — 800x600@60Hz (40 MHz) 全分辨率 3 帧逐像素带宽压测 (纯 Verilog-2001)
// ----------------------------------------------------------------------------
// 模拟真实 100 MHz CPU + 75 MHz MIG DDR2 (高延迟 40/64 拍 + 定期刷新反压) + 40 MHz SVGA,
// 校验连续 3 帧 (1,440,000 像素) 零欠载、零像素错位且并发 CPU 访存正常响应。
// ============================================================================
module tb_vga_svga_bw;

  parameter READ_LATENCY = 40;

  reg sys_clk;
  reg mig_clk;
  reg vga_clk;
  reg rst;

  initial begin
    sys_clk = 1'b0;
    mig_clk = 1'b0;
    vga_clk = 1'b0;
    rst     = 1'b1;
  end

  always #5.0   sys_clk = ~sys_clk;   // 100.0 MHz CPU
  always #6.666 mig_clk = ~mig_clk;   //  75.0 MHz MIG ui_clk
  always #12.5  vga_clk = ~vga_clk;   //  40.0 MHz SVGA 800x600@60Hz

  reg  [10:0] px_x;
  reg  [10:0] px_y;
  wire        active = (px_x < 11'd800) && (px_y < 11'd600);
  wire [15:0] pixel;
  wire        underrun;

  wire        dma_req, dma_gnt, dma_valid;
  wire [26:0] dma_addr;
  wire [127:0] dma_data;

  wire [26:0]  app_addr;
  wire [2:0]   app_cmd;
  wire         app_en;
  wire [127:0] write_data;
  wire [15:0]  write_mask;
  wire         write_en, write_end;

  reg  [READ_LATENCY-1:0] read_valid;
  reg  [127:0]            read_data [0:READ_LATENCY-1];
  reg  [15:0]             cycles;
  wire                    app_ready = (cycles[6:0] >= 7'd8); // 模拟 DDR2 定期刷新反压

  reg         cpu_req;
  reg  [31:0] cpu_addr;
  wire        cpu_ack;
  wire [31:0] cpu_data;
  reg  [7:0]  cpu_delay;
  integer     cpu_completions;
  integer     accepted, responses;
  integer     slot, lane;

  function [15:0] expected_pixel;
    input integer index;
    begin
      expected_pixel = ((index * 17) ^ (index >> 8)) & 16'hFFFF;
    end
  endfunction

  mig_ddr2_bridge u_bridge (
    .sys_clk             (sys_clk),
    .sys_rst             (rst),
    .ram_req             (cpu_req),
    .ram_we              (1'b0),
    .ram_addr            (cpu_addr),
    .ram_wdata           (32'd0),
    .ram_wstrb           (4'd0),
    .ram_ack             (cpu_ack),
    .ram_rdata           (cpu_data),
    .ram_err             (),
    .mig_clk             (mig_clk),
    .mig_rst             (rst),
    .init_calib_complete (!rst),
    .dma_rd_req          (dma_req),
    .dma_rd_addr         (dma_addr),
    .dma_rd_gnt          (dma_gnt),
    .dma_rd_valid        (dma_valid),
    .dma_rd_data         (dma_data),
    .dma_wr_req          (1'b0),
    .dma_wr_addr         (27'd0),
    .dma_wr_data         (128'd0),
    .dma_wr_mask         (16'd0),
    .dma_wr_gnt          (),
    .app_addr            (app_addr),
    .app_cmd             (app_cmd),
    .app_en              (app_en),
    .app_rdy             (app_ready),
    .app_wdf_data        (write_data),
    .app_wdf_mask        (write_mask),
    .app_wdf_wren        (write_en),
    .app_wdf_end         (write_end),
    .app_wdf_rdy         (1'b1),
    .app_rd_data         (read_data[READ_LATENCY-1]),
    .app_rd_data_valid   (read_valid[READ_LATENCY-1])
  );

  vga_dma u_vga_dma (
    .dma_en_sys          (!rst),
    .fb_base_sys         (32'h8000_0000),
    .mig_clk             (mig_clk),
    .mig_rst             (rst),
    .init_calib_complete (!rst),
    .dma_rd_req          (dma_req),
    .dma_rd_addr         (dma_addr),
    .dma_rd_gnt          (dma_gnt),
    .dma_rd_valid        (dma_valid),
    .dma_rd_data         (dma_data),
    .vga_clk             (vga_clk),
    .vga_rst             (rst),
    .px_active           (active),
    .px_x                (px_x),
    .px_y                (px_y),
    .px_rgb565           (pixel),
    .underrun_tgl        (underrun)
  );

  always @(posedge mig_clk) begin
    if (rst) begin
      read_valid <= {READ_LATENCY{1'b0}};
      cycles     <= 16'd0;
      accepted   <= 0;
      responses  <= 0;
    end
    else begin
      cycles     <= cycles + 16'd1;
      read_valid <= {read_valid[READ_LATENCY-2:0], app_en && app_ready && (app_cmd == 3'd1)};
      for (slot = READ_LATENCY - 1; slot > 0; slot = slot - 1)
        read_data[slot] <= read_data[slot - 1];
      if (app_en && app_ready && (app_cmd == 3'd1)) begin
        accepted <= accepted + 1;
        for (lane = 0; lane < 8; lane = lane + 1)
          read_data[0][lane*16 +: 16] <= expected_pixel(((app_addr >> 3) * 8) + lane);
      end
      if (read_valid[READ_LATENCY-1])
        responses <= responses + 1;
    end
  end

  always @(posedge sys_clk) begin
    if (rst) begin
      cpu_req         <= 1'b0;
      cpu_addr        <= 32'h8000_1000;
      cpu_delay       <= 8'd0;
      cpu_completions <= 0;
    end
    else if (cpu_ack) begin
      if (cpu_data !== {expected_pixel((((cpu_addr - 32'h8000_0000) >> 1) + 1)),
                        expected_pixel(((cpu_addr - 32'h8000_0000) >> 1))}) begin
        $display("FAIL: CPU response routed incorrectly: addr=%h got=%h", cpu_addr, cpu_data);
        $finish;
      end
      cpu_req         <= 1'b0;
      cpu_addr        <= cpu_addr + 32'd16;
      cpu_delay       <= 8'd80;
      cpu_completions <= cpu_completions + 1;
    end
    else if (!cpu_req) begin
      if (cpu_delay == 8'd0) cpu_req <= 1'b1;
      else                   cpu_delay <= cpu_delay - 8'd1;
    end
  end

  integer frames;
  integer mismatches;
  integer pixels_seen;
  integer underruns;
  reg     prev_underrun;

  always @(posedge vga_clk) begin
    if (rst) begin
      px_x          <= 11'd0;
      px_y          <= 11'd600;
      frames        <= 0;
      mismatches    <= 0;
      pixels_seen   <= 0;
      underruns     <= 0;
      prev_underrun <= 1'b0;
    end
    else begin
      if (underrun != prev_underrun) underruns = underruns + 1;
      prev_underrun <= underrun;

      if (active) begin
        pixels_seen = pixels_seen + 1;
        if (pixel !== expected_pixel((px_y * 800) + px_x)) begin
          if (mismatches < 5)
            $display("PIXEL mismatch frame=%0d x=%0d y=%0d got=%h expected=%h",
                     frames, px_x, px_y, pixel, expected_pixel((px_y * 800) + px_x));
          mismatches = mismatches + 1;
        end
      end

      if (px_x == 11'd1055) begin
        px_x <= 11'd0;
        if (px_y == 11'd627) px_y <= 11'd0;
        else                 px_y <= px_y + 11'd1;

        if (px_y == 11'd599) begin
          frames = frames + 1;
          $display("SVGA_800x600 FRAME %0d pixels=%0d mismatches=%0d underruns=%0d CPU=%0d reads=%0d/%0d (lat=%0d)",
                   frames, pixels_seen, mismatches, underruns, cpu_completions, responses, accepted, READ_LATENCY);
          if (frames == 3) begin
            if ((mismatches != 0) || (underruns != 0) || (cpu_completions < 100)) begin
              $display("SVGA_BANDWIDTH_FAIL");
              $finish;
            end
            $display("SVGA_BANDWIDTH_PASS");
            $finish;
          end
        end
      end
      else begin
        px_x <= px_x + 11'd1;
      end
    end
  end

  initial begin
    #1000 rst = 1'b0;
    #80000000 begin
      $display("SVGA_BANDWIDTH_TIMEOUT");
      $finish;
    end
  end

endmodule
