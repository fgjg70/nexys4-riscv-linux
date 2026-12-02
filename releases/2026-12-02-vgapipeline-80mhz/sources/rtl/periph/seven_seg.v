`timescale 1ns/1ps

// ============================================================================
// seven_seg.v — Nexys 4 DDR 8 位共阳极七段数码管动态扫描驱动 (纯 Verilog-2001)
// ----------------------------------------------------------------------------
// - 8 位十六进制显示 (disp_val[31:28] -> AN[7] 最左侧, disp_val[3:0] -> AN[0] 最右侧)
// - 全寄存输出 seg_cathode[6:0] ({CG,CF,CE,CD,CC,CB,CA} 低有效), seg_dp (低有效),
//   seg_an[7:0] (低有效独冷位选)，消除跨位鬼影并保证 IOB 零组合路径
// - 默认 SCAN_BITS = 17 @ 100 MHz -> 每位驻留 163.8 us，整帧刷新率 ~763 Hz 无闪烁
// ============================================================================

module seven_seg #(
  parameter SCAN_BITS = 17
)(
  input  wire        clk,
  input  wire        rst,
  input  wire [31:0] disp_val,
  input  wire [7:0]  dp_mask,     // 1 = 点亮对应位小数点
  input  wire [7:0]  blank_mask,  // 1 = 熄灭对应位
  output reg  [6:0]  seg_cathode, // [0]=CA, [1]=CB, [2]=CC, [3]=CD, [4]=CE, [5]=CF, [6]=CG (低有效)
  output reg         seg_dp,      // 小数点 (低有效)
  output reg  [7:0]  seg_an       // 位选 AN[7:0] (低有效)
);

  reg [SCAN_BITS-1:0] scan_cnt;
  wire [2:0]          dig_idx = scan_cnt[SCAN_BITS-1 : SCAN_BITS-3];

  reg [3:0] cur_nib;
  reg       cur_dp;
  reg       cur_blank;
  reg [6:0] hex_pat;

  always @(*) begin
    case (dig_idx)
      3'd0: cur_nib = disp_val[ 3: 0];
      3'd1: cur_nib = disp_val[ 7: 4];
      3'd2: cur_nib = disp_val[11: 8];
      3'd3: cur_nib = disp_val[15:12];
      3'd4: cur_nib = disp_val[19:16];
      3'd5: cur_nib = disp_val[23:20];
      3'd6: cur_nib = disp_val[27:24];
      3'd7: cur_nib = disp_val[31:28];
      default: cur_nib = 4'h0;
    endcase
    cur_dp    = dp_mask[dig_idx];
    cur_blank = blank_mask[dig_idx];

    // {CG, CF, CE, CD, CC, CB, CA}, 低有效 (0=亮, 1=灭)
    case (cur_nib)
      4'h0: hex_pat = 7'b100_0000;
      4'h1: hex_pat = 7'b111_1001;
      4'h2: hex_pat = 7'b010_0100;
      4'h3: hex_pat = 7'b011_0000;
      4'h4: hex_pat = 7'b001_1001;
      4'h5: hex_pat = 7'b001_0010;
      4'h6: hex_pat = 7'b000_0010;
      4'h7: hex_pat = 7'b111_1000;
      4'h8: hex_pat = 7'b000_0000;
      4'h9: hex_pat = 7'b001_0000;
      4'hA: hex_pat = 7'b000_1000;
      4'hB: hex_pat = 7'b000_0011;
      4'hC: hex_pat = 7'b100_0110;
      4'hD: hex_pat = 7'b010_0001;
      4'hE: hex_pat = 7'b000_0110;
      4'hF: hex_pat = 7'b000_1110;
      default: hex_pat = 7'b111_1111;
    endcase
  end

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      scan_cnt    <= {SCAN_BITS{1'b0}};
      seg_cathode <= 7'b111_1111;
      seg_dp      <= 1'b1;
      seg_an      <= 8'hFF;
    end
    else begin
      scan_cnt    <= scan_cnt + {{(SCAN_BITS-1){1'b0}}, 1'b1};
      seg_an      <= ~(8'h01 << dig_idx);
      seg_cathode <= cur_blank ? 7'b111_1111 : hex_pat;
      seg_dp      <= cur_blank ? 1'b1        : ~cur_dp;
    end
  end

endmodule
