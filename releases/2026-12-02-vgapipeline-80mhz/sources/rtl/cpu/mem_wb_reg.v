`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// mem_wb_reg.v — MEM/WB 流水寄存器（纯 Verilog-2001）
// Stage 1A: 携带 valid / pc / flush，支持 WB 段精确访存异常与精确 minstret。
// ============================================================================

module mem_wb_reg (
  input  wire               clk,
  input  wire               rst,
  input  wire               stall,
  input  wire               flush,

  input  wire               valid_in,
  input  wire [31:0]        pc_in,
  input  wire [`CTRL_W-1:0] ctrl_in,
  input  wire [31:0]        alu_out_in,
  input  wire [31:0]        load_data_in,
  input  wire               fast_load_in,
  input  wire [31:0]        pc_plus4_in,
  input  wire [4:0]         rd_addr_in,
  input  wire               is_mem_in,
  input  wire               is_load_in,

  output reg                valid,
  output reg  [31:0]        pc,
  output reg  [`CTRL_W-1:0] ctrl,
  output reg  [31:0]        alu_out,
  output reg  [31:0]        load_data,
  output reg                fast_load,
  output reg  [31:0]        pc_plus4,
  output reg  [4:0]         rd_addr,
  output reg                is_mem,
  output reg                is_load
);

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      valid     <= 1'b0;
      pc        <= 32'd0;
      ctrl      <= `CTRL_NOP;
      alu_out   <= 32'd0;
      load_data <= 32'd0;
      fast_load <= 1'b0;
      pc_plus4  <= 32'd0;
      rd_addr   <= 5'd0;
      is_mem    <= 1'b0;
      is_load   <= 1'b0;
    end
    else if (flush) begin
      valid     <= 1'b0;
      pc        <= 32'd0;
      ctrl      <= `CTRL_NOP;
      alu_out   <= 32'd0;
      load_data <= 32'd0;
      fast_load <= 1'b0;
      pc_plus4  <= 32'd0;
      rd_addr   <= 5'd0;
      is_mem    <= 1'b0;
      is_load   <= 1'b0;
    end
    else if (!stall) begin
      valid     <= valid_in;
      pc        <= pc_in;
      ctrl      <= ctrl_in;
      alu_out   <= alu_out_in;
      load_data <= load_data_in;
      fast_load <= fast_load_in;
      pc_plus4  <= pc_plus4_in;
      rd_addr   <= rd_addr_in;
      is_mem    <= is_mem_in;
      is_load   <= is_load_in;
    end
  end

endmodule
