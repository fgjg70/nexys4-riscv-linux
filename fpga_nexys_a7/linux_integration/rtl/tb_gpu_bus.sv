`timescale 1ns/1ps
module tb_gpu_bus;
reg clk=0, pclk=0, rst=1, wvalid=0, arvalid=0;
reg [33:0] wa=0, ra=0; reg [31:0] wd=0;
reg [3:0] ws=0;
wire wready,bvalid,arready,rvalid; wire [2:0] bresp,rresp; wire [31:0] rd;
wire gwe; wire [16:0] ga; wire [31:0] gwd,grd; wire [3:0] gws;
always #5 clk=~clk; always #20 pclk=~pclk;
axi_interconnect_gpu bus(.clk_i(clk),.rst_i(rst),.cpu_wvalid_i(wvalid),.cpu_wready_o(wready),
 .cpu_awaddr_i(wa),.cpu_wdata_i(wd),.cpu_wstrb_i(ws),.cpu_bvalid_o(bvalid),.cpu_bready_i(1'b1),.cpu_bresp_o(bresp),
 .cpu_arvalid_i(arvalid),.cpu_arready_o(arready),.cpu_araddr_i(ra),.cpu_rvalid_o(rvalid),.cpu_rready_i(1'b1),.cpu_rdata_o(rd),.cpu_rresp_o(rresp),
 .gpu_write(gwe),.gpu_address(ga),.gpu_wdata(gwd),.gpu_wstrb(gws),.gpu_rdata(grd));
rvcomp_gpu gpu(.bus_clk(clk),.pixel_clk(pclk),.reset(rst),.write_enable(gwe),.address(ga),.write_data(gwd),.write_strobe(gws),.read_data(grd));
task write_word(input [31:0] address,input [31:0] value,input [3:0] strobe);
 begin @(negedge clk); wa=address; wd=value; ws=strobe; wvalid=1; do begin @(posedge clk); $display("WRITE sample addr=%h bus=%h nibble=%h ready=%b valid=%b bresp_d=%h",wa,bus.cpu_awaddr_i,bus.cpu_awaddr_i[33:28],wready,wvalid,bus.cpu_bresp_d); end while(!wready); @(negedge clk); wvalid=0; wait(bvalid); if(bresp !== 0) begin $display("WRITE bresp=%h state=%h addr=%h",bresp,bus.wr_state_q,wa); $fatal; end @(negedge clk); end
endtask
task read_word(input [31:0] address,input [31:0] expected);
 begin @(negedge clk); ra=address; arvalid=1; do @(posedge clk); while(!arready); @(negedge clk); arvalid=0; wait(rvalid); #1; $display("READ busstate=%h gpuaddr=%h gpu=%h cpu=%h",bus.rd_state_q,ga,grd,rd); if(rresp != 0 || rd !== expected) begin $display("FAIL got %h expected %h",rd,expected); $fatal; end @(negedge clk); end
endtask
initial begin
 #40; @(negedge clk); rst=0;
 write_word(32'h20000000,32'h12345678,4'hf);
 $display("mem=%h gpuaddr=%h",gpu.pixels[0],ga); read_word(32'h20000000,32'h12345678);
 write_word(32'h20000000,32'h0000ab00,4'h2);
 read_word(32'h20000000,32'h1234ab78);
 write_word(32'h200095fc,32'hdeadbeef,4'hf);
 read_word(32'h200095fc,32'hdeadbeef);
 $display("PASS memory mapped GPU writes, reads and byte strobes"); $finish;
end
endmodule




