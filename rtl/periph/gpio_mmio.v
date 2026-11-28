`timescale 1ns/1ps

// ============================================================================
// gpio_mmio.v — 标准 MMIO GPIO 控制器 (兼容主线 Linux brcm,bcm6345-gpio / gpio-mmio)
// 纯 Verilog-2001，基址 0x1000_4000 (24 路 GPIO):
//   - Pin  0..15 : Nexys 4 DDR 板载 LED[15:0] (DIROUT[i]=0 保持硬件诊断显示, 1 交由软件驱动)
//   - Pin 16..23 : Nexys 4 DDR 板载 SW[7:0] 拨码开关输入 (2 级 ASYNC_REG 防亚稳态)
// ----------------------------------------------------------------------------
// 寄存器映射 (native-endian, 32-bit 访存):
//   +0x00 DIROUT    (RW, 复位 0): bit i = 1 输出使能, 0 输入 (软件未配置时 LED 维持硬件诊断)
//   +0x04 DAT       (RW)        : 写更新 gpio_out; 读返回 (dirout & gpio_out) | (~dirout & in_sync)
//   +0x08 INPUT_RAW (RO)        : 同步后的全部 24 路物理输入电平
// ============================================================================

module gpio_mmio #(
  parameter WIDTH = 24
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
  output reg  [WIDTH-1:0] gpio_oe
);

  (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] in_s1;
  (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] in_s2;

  wire [3:0]       off     = addr[3:0];
  wire             do_req  = req && !ack;
  wire [WIDTH-1:0] dat_rd  = (gpio_oe & gpio_out) | (~gpio_oe & in_s2);

  wire [31:0] oe_pad   = {{(32-WIDTH){1'b0}}, gpio_oe};
  wire [31:0] out_pad  = {{(32-WIDTH){1'b0}}, gpio_out};
  wire [31:0] dat_pad  = {{(32-WIDTH){1'b0}}, dat_rd};
  wire [31:0] raw_pad  = {{(32-WIDTH){1'b0}}, in_s2};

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

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ack      <= 1'b0;
      rdata    <= 32'd0;
      gpio_oe  <= {WIDTH{1'b0}};
      gpio_out <= {WIDTH{1'b0}};
      in_s1    <= {WIDTH{1'b0}};
      in_s2    <= {WIDTH{1'b0}};
    end
    else begin
      ack   <= do_req;
      in_s1 <= gpio_in;
      in_s2 <= in_s1;

      if (do_req) begin
        if (we) begin
          rdata <= 32'd0;
          case (off)
            4'h0: gpio_oe  <= oe_next[WIDTH-1:0];
            4'h4: gpio_out <= out_next[WIDTH-1:0];
            default: ;
          endcase
        end
        else begin
          case (off)
            4'h0:    rdata <= oe_pad;
            4'h4:    rdata <= dat_pad;
            4'h8:    rdata <= raw_pad;
            default: rdata <= 32'd0;
          endcase
        end
      end
    end
  end

endmodule
