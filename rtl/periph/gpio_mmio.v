`timescale 1ns/1ps

// ============================================================================
// gpio_mmio.v — 标准 MMIO GPIO 控制器 + 8 位数码管显示控制 (纯 Verilog-2001)
// 兼容主线 Linux brcm,bcm6345-gpio / gpio-mmio (基址 0x1000_4000, 29 路 GPIO):
//   - Pin  0..15 : Nexys 4 DDR 板载 LED[15:0] (DIROUT[i]=0 保持硬件诊断显示, 1 交由软件驱动)
//   - Pin 16..23 : Nexys 4 DDR 板载 SW[7:0] 拨码开关输入 (2 级 ASYNC_REG 防亚稳态)
//   - Pin 24..28 : Nexys 4 DDR 板载 5 向按键 {BTND, BTNR, BTNL, BTNU, BTNC} (高有效)
// ----------------------------------------------------------------------------
// 寄存器映射 (native-endian, 32-bit 访存):
//   +0x00 DIROUT    (RW, 复位 0): bit i = 1 输出使能, 0 输入 (Linux brcm,bcm6345-gpio 映射)
//   +0x04 DAT       (RW)        : 写更新 gpio_out; 读返回 (dirout & gpio_out) | (~dirout & in_sync)
//   +0x08 INPUT_RAW (RO)        : 同步后的全部 29 路物理输入电平
//   +0x0C SEG_VAL   (RW, 复位 0): 软件模式下的 8 位 16 进制数码管显示值
//   +0x10 SEG_CTRL  (RW, 复位 0):
//         [0]     SEG_SW_EN  (0=硬件自动显示实时 PC, 1=软件显示 SEG_VAL)
//         [15:8]  DP_MASK    (1=点亮对应位小数点)
//         [23:16] BLANK_MASK (1=熄灭对应位)
// ============================================================================

module gpio_mmio #(
  parameter WIDTH = 29
)(
  input  wire             clk,
  input  wire             rst,

  input  wire             req,
  input  wire             we,
  input  wire [31:0]      addr,
  input  wire [31:0]      wdata,
  input  wire [3:0]       wstrb,
  output reg              ack,
  output reg  [31:0]      rdata,

  input  wire [WIDTH-1:0] gpio_in,
  output reg  [WIDTH-1:0] gpio_out,
  output reg  [WIDTH-1:0] gpio_oe,

  // 8 位数码管显示控制输出
  output reg  [31:0]      seg_val,
  output reg              seg_sw_en,
  output reg  [7:0]       seg_dp_mask,
  output reg  [7:0]       seg_blank_mask
);

  (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] in_s1;
  (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] in_s2;

  wire [4:0]       off     = addr[4:0];
  wire             do_req  = req && !ack;
  wire [WIDTH-1:0] dat_rd  = (gpio_oe & gpio_out) | (~gpio_oe & in_s2);

  wire [31:0] oe_pad   = {{(32-WIDTH){1'b0}}, gpio_oe};
  wire [31:0] out_pad  = {{(32-WIDTH){1'b0}}, gpio_out};
  wire [31:0] dat_pad  = {{(32-WIDTH){1'b0}}, dat_rd};
  wire [31:0] raw_pad  = {{(32-WIDTH){1'b0}}, in_s2};
  wire [31:0] ctrl_pad = {8'd0, seg_blank_mask, seg_dp_mask, 7'd0, seg_sw_en};

  wire [31:0] oe_next  = {
    wstrb[3] ? wdata[31:24] : oe_pad[31:24],
    wstrb[2] ? wdata[23:16] : oe_pad[23:16],
    wstrb[1] ? wdata[15: 8] : oe_pad[15: 8],
    wstrb[0] ? wdata[ 7: 0] : oe_pad[ 7: 0]
  };
  wire [31:0] out_next = {
    wstrb[3] ? wdata[31:24] : out_pad[31:24],
    wstrb[2] ? wdata[23:16] : out_pad[23:16],
    wstrb[1] ? wdata[15: 8] : out_pad[15: 8],
    wstrb[0] ? wdata[ 7: 0] : out_pad[ 7: 0]
  };
  wire [31:0] seg_next = {
    wstrb[3] ? wdata[31:24] : seg_val[31:24],
    wstrb[2] ? wdata[23:16] : seg_val[23:16],
    wstrb[1] ? wdata[15: 8] : seg_val[15: 8],
    wstrb[0] ? wdata[ 7: 0] : seg_val[ 7: 0]
  };

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ack            <= 1'b0;
      rdata          <= 32'd0;
      gpio_oe        <= {WIDTH{1'b0}};
      gpio_out       <= {WIDTH{1'b0}};
      in_s1          <= {WIDTH{1'b0}};
      in_s2          <= {WIDTH{1'b0}};
      seg_val        <= 32'd0;
      seg_sw_en      <= 1'b0;
      seg_dp_mask    <= 8'd0;
      seg_blank_mask <= 8'd0;
    end
    else begin
      ack   <= do_req;
      in_s1 <= gpio_in;
      in_s2 <= in_s1;

      if (do_req) begin
        if (we) begin
          rdata <= 32'd0;
          case (off)
            5'h00: gpio_oe  <= oe_next[WIDTH-1:0];
            5'h04: gpio_out <= out_next[WIDTH-1:0];
            5'h0C: seg_val  <= seg_next;
            5'h10: begin
              if (wstrb[0]) seg_sw_en      <= wdata[0];
              if (wstrb[1]) seg_dp_mask    <= wdata[15:8];
              if (wstrb[2]) seg_blank_mask <= wdata[23:16];
            end
            default: ;
          endcase
        end
        else begin
          case (off)
            5'h00:   rdata <= oe_pad;
            5'h04:   rdata <= dat_pad;
            5'h08:   rdata <= raw_pad;
            5'h0C:   rdata <= seg_val;
            5'h10:   rdata <= ctrl_pad;
            default: rdata <= 32'd0;
          endcase
        end
      end
    end
  end

endmodule
