`timescale 1ns/1ps
module tb_real_opensbi;
  reg clk=0, rst=1; always #5 clk=~clk;
  wire ram_req,ram_we,uart_pulse; wire [31:0] ram_addr,ram_wdata,dbg_pc,dbg_instr; wire [3:0] ram_wstrb; wire [7:0] uart_byte;
  reg ram_ack=0,ram_err=0; reg [31:0] ram_rdata=0;
  reg [31:0] ram_mem [0:131071]; reg [31:0] dtb_mem [0:1023];
  integer i,cycles=0; integer file; integer trace=0; integer calls=0; integer outer=0;
  rv32_soc #(.RESET_PC(32'h80000000), .CLK_HZ(75000000), .BAUD_HZ(5000000), .CLINT_TICK_DIV(75)) soc (
    .clk(clk),.rst(rst),.ram_req(ram_req),.ram_we(ram_we),.ram_addr(ram_addr),.ram_wdata(ram_wdata),.ram_wstrb(ram_wstrb),.ram_ack(ram_ack),.ram_rdata(ram_rdata),.ram_err(ram_err),
    .uart_rxd(1'b1),.keyboard_valid(1'b0),.keyboard_data(8'd0),.spi_miso(1'b1),.sd_cd_n(1'b1),
    .vga_clk(1'b0),.vga_rst(rst),.vga_px_rgb565(16'd0),.cam_pclk(1'b0),.cam_vsync(1'b0),.cam_href(1'b0),.cam_d(8'd0),.cam_sio_d_in(1'b1),.cam_stream_rd_en(1'b0),.ext_irq_in(3'd0),
    .dbg_pc(dbg_pc),.dbg_instr(dbg_instr),.uart_tx_pulse(uart_pulse),.uart_tx_byte(uart_byte));
  initial begin
    for(i=0;i<131072;i=i+1)ram_mem[i]=0;
    for(i=0;i<1024;i=i+1)dtb_mem[i]=0;
    $readmemh("firmware.hex",ram_mem); $readmemh("device_tree.hex",dtb_mem);
    repeat(5)@(negedge clk); soc.u_cpu.u_regfile.mem[11]=32'h82200000; rst=0;
  end
  always @(posedge clk) begin
    if(rst) begin ram_ack<=0;ram_err<=0;end
    else begin
      ram_ack<=0;ram_err<=0;
      if(ram_req && !ram_ack) begin
        ram_ack<=1;
        if(ram_addr>=32'h80000000 && ram_addr<32'h80080000) begin
          if(ram_we) begin
            if(ram_wstrb[0])ram_mem[ram_addr[18:2]][7:0]<=ram_wdata[7:0];
            if(ram_wstrb[1])ram_mem[ram_addr[18:2]][15:8]<=ram_wdata[15:8];
            if(ram_wstrb[2])ram_mem[ram_addr[18:2]][23:16]<=ram_wdata[23:16];
            if(ram_wstrb[3])ram_mem[ram_addr[18:2]][31:24]<=ram_wdata[31:24];
          end else ram_rdata<=ram_mem[ram_addr[18:2]];
        end else if(ram_addr>=32'h82200000 && ram_addr<32'h82201000) begin
          if(ram_we) begin
            if(ram_wstrb[0])dtb_mem[ram_addr[11:2]][7:0]<=ram_wdata[7:0];
            if(ram_wstrb[1])dtb_mem[ram_addr[11:2]][15:8]<=ram_wdata[15:8];
            if(ram_wstrb[2])dtb_mem[ram_addr[11:2]][23:16]<=ram_wdata[23:16];
            if(ram_wstrb[3])dtb_mem[ram_addr[11:2]][31:24]<=ram_wdata[31:24];
          end else ram_rdata<=dtb_mem[ram_addr[11:2]];
        end else begin ram_err<=1; ram_rdata<=0; $display("UNMAPPED %h pc=%h",ram_addr,dbg_pc);end
      end
      cycles<=cycles+1;
      if(dbg_pc==32'h80015ee0) begin
        outer<=outer+1;
        if(outer<100 || outer%100==0) $display("OUTER %0d ret=%h fdt=%h offset=%h match=%h",outer,soc.u_cpu.u_regfile.mem[1],soc.u_cpu.u_regfile.mem[10],soc.u_cpu.u_regfile.mem[11],soc.u_cpu.u_regfile.mem[12]);
      end
      if(dbg_pc==32'h800163f8) begin
        calls<=calls+1;
        if(calls%10000==0) $display("FDT calls=%0d ra=%h a0=%h a1=%h a2=%h s0=%h sp=%h",calls,soc.u_cpu.u_regfile.mem[1],soc.u_cpu.u_regfile.mem[10],soc.u_cpu.u_regfile.mem[11],soc.u_cpu.u_regfile.mem[12],soc.u_cpu.u_regfile.mem[8],soc.u_cpu.u_regfile.mem[2]);
      end
      if(uart_pulse) $write("%c",uart_byte);
      if(cycles%100000==0) $display("\nSTATE cycles=%0d pc=%h instr=%h t0=%h t1=%h t2=%h t5=%h",cycles,dbg_pc,dbg_instr,soc.u_cpu.u_regfile.mem[5],soc.u_cpu.u_regfile.mem[6],soc.u_cpu.u_regfile.mem[7],soc.u_cpu.u_regfile.mem[30]);
      if(cycles==1000000) begin $display("\nTIMEOUT pc=%h",dbg_pc);$finish;end
    end
  end
endmodule
