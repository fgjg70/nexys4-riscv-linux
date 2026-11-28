`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// id_ex_reg.v — ID/EX 流水寄存器（纯 Verilog-2001，优先级 flush > bubble > stall）
// Stage 1A: 新增 if_fault 传递取指访问/缺页异常至 EX 段统一仲裁。
// ============================================================================

module id_ex_reg (
  input  wire                clk,
  input  wire                rst,
  input  wire                flush,
  input  wire                stall,
  input  wire                bubble,
  input  wire                valid_in,
  input  wire                if_fault_in,
  input  wire                if_pf_in,
  input  wire [31:0]         instr_in,

  input  wire [`CTRL_W-1:0]  ctrl_in,
  input  wire [31:0]         pc_in,
  input  wire [31:0]         pc_plus4_in,
  input  wire [31:0]         rs1_data_in,
  input  wire [31:0]         rs2_data_in,
  input  wire [31:0]         imm_in,
  input  wire [4:0]          rs1_addr_in,
  input  wire [4:0]          rs2_addr_in,
  input  wire [4:0]          rd_addr_in,
  input  wire                pred_taken_in,
  input  wire [31:0]         pred_target_in,
  input  wire [1:0]          pred_ctr_in,

  output reg  [`CTRL_W-1:0]  ctrl,
  output reg                 valid,
  output reg                 if_fault,
  output reg                 if_pf,
  output reg  [31:0]         instr,
  output reg  [31:0]         pc,
  output reg  [31:0]         pc_plus4,
  output reg  [31:0]         rs1_data,
  output reg  [31:0]         rs2_data,
  output reg  [31:0]         imm,
  output reg  [4:0]          rs1_addr,
  output reg  [4:0]          rs2_addr,
  output reg  [4:0]          rd_addr,
  output reg                 pred_taken,
  output reg  [31:0]         pred_target,
  output reg  [1:0]          pred_ctr
);

  // 控制段 (Round 6: 拆出 flush 与 !stall，CE 仅取决于 flush || !hold_mem，
  // 彻底斩断 icache -> if_instr -> hazard_unit -> load_use -> pipe_stall -> CE 10 级关键路径!)
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ctrl       <= `CTRL_NOP;
      valid      <= 1'b0;
      if_fault   <= 1'b0;
      if_pf      <= 1'b0;
      rd_addr    <= 5'd0;
      pred_taken <= 1'b0;
    end
    else if (flush) begin
      ctrl       <= `CTRL_NOP;
      valid      <= 1'b0;
      if_fault   <= 1'b0;
      if_pf      <= 1'b0;
      rd_addr    <= 5'd0;
      pred_taken <= 1'b0;
    end
    else if (!stall) begin
      if (bubble) begin
        ctrl       <= `CTRL_NOP;
        valid      <= 1'b0;
        if_fault   <= 1'b0;
        if_pf      <= 1'b0;
        rd_addr    <= 5'd0;
        pred_taken <= 1'b0;
      end
      else begin
        ctrl       <= ctrl_in;
        valid      <= valid_in;
        if_fault   <= if_fault_in;
        if_pf      <= if_pf_in;
        rd_addr    <= rd_addr_in;
        pred_taken <= pred_taken_in;
      end
    end
  end

  // 数据通路段 (仅受 !hold_mem 门控，气泡期间 ctrl=CTRL_NOP/valid=0 不消费这些数据，
  // 节省 ~220 LUT 并彻底脱离 load_use/pipe_stall 路径，max_fanout=64 压缩 CE 布线延迟)
  (* max_fanout = 64 *) wire dp_en = !stall;
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      instr       <= 32'd0;
      pc          <= 32'd0;
      pc_plus4    <= 32'd0;
      rs1_data    <= 32'd0;
      rs2_data    <= 32'd0;
      imm         <= 32'd0;
      rs1_addr    <= 5'd0;
      rs2_addr    <= 5'd0;
      pred_target <= 32'd0;
      pred_ctr    <= 2'b01;
    end
    else if (dp_en) begin
      instr       <= instr_in;
      pc          <= pc_in;
      pc_plus4    <= pc_plus4_in;
      rs1_data    <= rs1_data_in;
      rs2_data    <= rs2_data_in;
      imm         <= imm_in;
      rs1_addr    <= rs1_addr_in;
      rs2_addr    <= rs2_addr_in;
      pred_target <= pred_target_in;
      pred_ctr    <= pred_ctr_in;
    end
  end

endmodule
