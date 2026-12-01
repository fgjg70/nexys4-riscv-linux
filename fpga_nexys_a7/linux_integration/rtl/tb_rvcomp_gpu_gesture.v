`timescale 1ns/1ps
module tb_rvcomp_gpu_gesture;
  reg bus_clk=0, pixel_clk=0, reset=1, write_enable=0;
  reg [16:0] address=0; reg [31:0] write_data=0; reg [3:0] write_strobe=0;
  wire [31:0] read_data; wire [14:0] camera_address; wire [3:0] red,green,blue; wire hs,vs;
  integer n, low_h, low_v;
  always #5 bus_clk=~bus_clk;
  always #20 pixel_clk=~pixel_clk;
  rvcomp_gpu_gesture dut(.gesture_digit(3'd3),.camera_pixel(16'hf800),.camera_valid(1'b1),.camera_address(camera_address),.bus_clk(bus_clk),.pixel_clk(pixel_clk),.reset(reset),.write_enable(write_enable),
    .address(address),.write_data(write_data),.write_strobe(write_strobe),.read_data(read_data),
    .vga_r(red),.vga_g(green),.vga_b(blue),.vga_hsync(hs),.vga_vsync(vs));
  initial begin
    @(negedge bus_clk); write_enable=1; write_strobe=4'hf; write_data=32'he01c03ff;
    @(negedge bus_clk); write_enable=0; #30;
    if (read_data !== 32'he01c03ff) $fatal;
    @(negedge pixel_clk); reset=0;
    repeat (3) @(negedge pixel_clk);
    if ({red,green,blue} !== 12'hfff) $fatal;
    repeat (2) @(negedge pixel_clk);
    if ({red,green,blue} !== 12'h00f) $fatal;
    repeat (2) @(negedge pixel_clk);
    if ({red,green,blue} !== 12'h0f0) $fatal;
    repeat (2) @(negedge pixel_clk);
    if ({red,green,blue} !== 12'hf00) $fatal;
    wait(dut.hcount == 470 && dut.vcount == 35); @(negedge pixel_clk);
    if ({red,green,blue} !== 12'hff0) $fatal;
    wait(dut.hcount == 320 && dut.vcount == 120); #1;
    if (camera_address !== 15'd19040) $fatal;
    wait(dut.hcount == 320 && dut.vcount == 358); #1;
    if (camera_address !== 15'd0) $fatal;
    wait(dut.hcount == 330 && dut.vcount == 130); @(negedge pixel_clk);
    if ({red,green,blue} !== 12'hf00) $fatal;
    low_h=0; low_v=0;
    for(n=0;n<800*525;n=n+1) begin
      @(negedge pixel_clk);
      if (!hs) low_h=low_h+1;
      if (!vs) low_v=low_v+1;
    end
    if (low_h != 96*525 || low_v != 2*800) $fatal;
    $display("PASS split-screen GPU, camera, gesture overlay and VGA timing"); $finish;
  end
endmodule

