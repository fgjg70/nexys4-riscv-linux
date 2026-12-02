`timescale 1ns/1ps
module tb_vga_bandwidth;
  parameter READ_LATENCY = 40;
  reg sys_clk = 0, mig_clk = 0, vga_clk = 0;
  always #6.25 sys_clk = ~sys_clk;
  always #6.666 mig_clk = ~mig_clk;
  always #20 vga_clk = ~vga_clk;
  reg rst = 1;
  reg [9:0] px_x = 0, px_y = 480;
  wire active = px_x < 640 && px_y < 480;
  wire [15:0] pixel;
  wire underrun;
  wire dma_req, dma_gnt, dma_valid;
  wire [26:0] dma_addr;
  wire [127:0] dma_data;
  wire [26:0] app_addr;
  wire [2:0] app_cmd;
  wire app_en;
  wire [127:0] write_data;
  wire [15:0] write_mask;
  wire write_en, write_end;
  reg [READ_LATENCY-1:0] read_valid = 0;
  reg [127:0] read_data [0:READ_LATENCY-1];
  reg [15:0] cycles = 0;
  wire app_ready = cycles[6:0] >= 8;
  reg cpu_req = 0;
  reg [31:0] cpu_addr = 32'h80001000;
  wire cpu_ack;
  wire [31:0] cpu_data;
  integer cpu_completions = 0;
  integer accepted = 0, responses = 0;
  integer slot, lane;
  function [15:0] expected_pixel;
    input integer index;
    begin expected_pixel = (index * 17) ^ (index >> 8); end
  endfunction

  mig_ddr2_bridge bridge (
    .sys_clk(sys_clk), .sys_rst(rst), .ram_req(cpu_req), .ram_we(1'b0),
    .ram_addr(cpu_addr), .ram_wdata(32'b0), .ram_wstrb(4'b0),
    .ram_ack(cpu_ack), .ram_rdata(cpu_data), .ram_err(),
    .mig_clk(mig_clk), .mig_rst(rst), .init_calib_complete(!rst),
    .dma_rd_req(dma_req), .dma_rd_addr(dma_addr), .dma_rd_gnt(dma_gnt),
    .dma_rd_valid(dma_valid), .dma_rd_data(dma_data),
    .dma_wr_req(1'b0), .dma_wr_addr(27'b0), .dma_wr_data(128'b0),
    .dma_wr_mask(16'b0), .dma_wr_gnt(),
    .app_addr(app_addr), .app_cmd(app_cmd), .app_en(app_en), .app_rdy(app_ready),
    .app_wdf_data(write_data), .app_wdf_mask(write_mask), .app_wdf_wren(write_en),
    .app_wdf_end(write_end), .app_wdf_rdy(1'b1),
    .app_rd_data(read_data[READ_LATENCY-1]), .app_rd_data_valid(read_valid[READ_LATENCY-1])
  );
  vga_dma display_dma (
    .dma_en_sys(!rst), .fb_base_sys(32'h80000000),
    .mig_clk(mig_clk), .mig_rst(rst), .init_calib_complete(!rst),
    .dma_rd_req(dma_req), .dma_rd_addr(dma_addr), .dma_rd_gnt(dma_gnt),
    .dma_rd_valid(dma_valid), .dma_rd_data(dma_data),
    .vga_clk(vga_clk), .vga_rst(rst), .px_active(active), .px_x(px_x), .px_y(px_y),
    .px_rgb565(pixel), .underrun_tgl(underrun)
  );
  always @(posedge mig_clk) begin
    if (rst) begin
      read_valid <= 0;
      cycles <= 0;
    end else begin
      cycles <= cycles + 1;
      read_valid <= {read_valid[READ_LATENCY-2:0], app_en && app_ready && app_cmd == 1};
      for (slot = READ_LATENCY-1; slot > 0; slot = slot-1)
        read_data[slot] <= read_data[slot-1];
      if (app_en && app_ready && app_cmd == 1) begin
        accepted <= accepted + 1;
        for (lane = 0; lane < 8; lane = lane+1)
          read_data[0][lane*16 +: 16] <= expected_pixel((app_addr >> 3)*8 + lane);
      end
      if (read_valid[READ_LATENCY-1]) responses <= responses + 1;
    end
  end
  reg [7:0] cpu_delay = 0;
  always @(posedge sys_clk) begin
    if (rst) begin cpu_req <= 0; cpu_delay <= 0; end
    else if (cpu_ack) begin
      if (cpu_data !== {expected_pixel(((cpu_addr-32'h80000000)>>1)+1), expected_pixel((cpu_addr-32'h80000000)>>1)})
        $fatal(1, "CPU response routed incorrectly: %h", cpu_data);
      cpu_req <= 0;
      cpu_addr <= cpu_addr + 16;
      cpu_delay <= 80;
      cpu_completions <= cpu_completions + 1;
    end else if (!cpu_req) begin
      if (cpu_delay == 0) cpu_req <= 1;
      else cpu_delay <= cpu_delay - 1;
    end
  end
  integer frames = 0, mismatches = 0, pixels = 0, underruns = 0;
  reg previous_underrun = 0;
  always @(posedge vga_clk) begin
    if (!rst) begin
      if (underrun != previous_underrun) underruns = underruns + 1;
      previous_underrun <= underrun;
      if (active) begin
        pixels = pixels + 1;
        if (pixel !== expected_pixel(px_y*640+px_x)) begin
          if (mismatches < 5) $display("PIXEL mismatch frame=%0d x=%0d y=%0d got=%h expected=%h", frames, px_x, px_y, pixel, expected_pixel(px_y*640+px_x));
          mismatches = mismatches + 1;
        end
      end
      if (px_x == 799) begin
        px_x <= 0;
        if (px_y == 524) px_y <= 0;
        else px_y <= px_y + 1;
        if (px_y == 479) begin
          frames = frames + 1;
          $display("FRAME %0d pixels=%0d mismatches=%0d underruns=%0d CPU=%0d reads=%0d/%0d", frames, pixels, mismatches, underruns, cpu_completions, responses, accepted);
          if (frames == 3) begin
            if (mismatches || underruns || cpu_completions < 100) $fatal(1, "VGA_BANDWIDTH_FAIL");
            $display("VGA_BANDWIDTH_PASS");
            $finish;
          end
        end
      end else px_x <= px_x + 1;
    end
  end
  initial begin
    #1000 rst = 0;
    #60000000 $fatal(1, "VGA timeout");
  end
endmodule
