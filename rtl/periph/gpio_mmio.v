`timescale 1ns/1ps

// ============================================================================
// 模块名称 : gpio_mmio (标准 Linux MMIO GPIO 控制器 + 8 位数码管显示控制)
// 编码规范 : 纯 Verilog-2001/2005 (零厂商原语，兼容 Vivado 综合与 Icarus 仿真)
// ----------------------------------------------------------------------------
// 【模块定位】
//   挂接于 soc_bus 的 0x1000_4000 .. 0x1000_4FFF 地址窗口，整合 Nexys 4 DDR
//   板载 29 路人机交互 GPIO 与 8 位七段数码管软件接管接口。
//   前两个寄存器 (+0x00 DIROUT / +0x04 DAT) 严格遵循主线 Linux 零补丁驱动
//   drivers/gpio/gpio-mmio.c (设备树: compatible = "brcm,bcm6345-gpio";)，
//   进入 Linux 后可直接通过 /dev/gpiochip0 / libgpiod 控制板载 LED 与读取开关按键。
//
// 【29 路 GPIO 引脚映射 (与 top_nexys4_ddr.v 顶层连线一一对应)】
//   - Pin  [15:0] : 板载 16 颗发光二极管 LED[15:0]
//                   (复位默认 DIROUT[15:0]=0 保留硬件诊断显示；置 1 后按位交由软件驱动)
//   - Pin [23:16] : 板载 8 路拨码开关 SW[7:0] 输入
//   - Pin [28:24] : 板载 5 向按键 {BTND, BTNR, BTNL, BTNU, BTNC} 输入 (按下为高电平 1)
//
// 【寄存器映射 (基址 0x1000_4000，按 addr[4:0] 译码，小端 32-bit 访存，支持 wstrb 字节写)】
//   +0x00 DIROUT    (R/W, 复位 0) : 输出方向使能 (1=输出使能，0=输入/硬件诊断直通)
//   +0x04 DAT       (R/W, 复位 0) : 写更新 gpio_out；读返回 (gpio_oe & gpio_out) | (~gpio_oe & in_s2)
//   +0x08 INPUT_RAW (RO)          : 经 2-FF 同步后的全部 29 路原始输入电平 in_s2
//   +0x0C SEG_VAL   (R/W, 复位 0) : 软件接管模式下的 8 位十六进制数码管显示值 (32-bit)
//   +0x10 SEG_CTRL  (R/W, 复位 0) : 数码管显示模式控制
//         [0]     SEG_SW_EN  (0=默认硬件自动实时显示 dbg_pc，1=切换为软件显示 SEG_VAL)
//         [15:8]  DP_MASK    (1=点亮对应位小数点)
//         [23:16] BLANK_MASK (1=熄灭对应位，可用于隐藏前导零)
//
// 【核心机制与设计指标】
//   1. 复位默认 DIROUT=0 保留硬件诊断 LED：
//      在 top_nexys4_ddr.v 中，LED[15:0] 采用按位复用：
//        LED = (gpio_oe[15:0] & gpio_out[15:0]) | (~gpio_oe[15:0] & diag_led)
//      因此上电启动阶段无需任何软件干预即可在 LED 上直观观测 DDR2 校准、MMCM 锁定、
//      100 MHz 心跳与 PC 轨迹；而软件随时将某位 DIROUT[i] 置 1 即可无损接管对应 LED[i]，
//      未接管的位仍继续提供硬件诊断 (且读 DAT 可直接读回 diag_led[i] 状态)。
//   2. 2-FF ASYNC_REG 输入同步器：
//      板载机械拨码开关与按键属于完全异步信号，经两级 (* ASYNC_REG = "TRUE" *) 寄存器
//      (in_s1 -> in_s2) 同步进入 100 MHz 主时钟域，彻底消除亚稳态传播。
//   3. 零 BRAM / 零 DSP：仅消耗 ~150 个触发器与极浅组合逻辑，轻松收敛 100 MHz。
//
// 【内部结构与上下游连接框图】
//   gpio_in[28:0] (BTN+SW+diag_led) ---> [in_s1] ---> [in_s2] (2-FF ASYNC_REG)
//                                                        |
//   soc_bus (req/we/addr/wdata/wstrb)                    v
//     |---> +0x00 DIROUT  ---> gpio_oe[28:0] ----+---> (oe ? out : in_s2) ---> DAT 读回
//     |---> +0x04 DAT     ---> gpio_out[28:0] ---+---> 送 top_nexys4_ddr 驱动 LED[15:0]
//     |---> +0x08 RAW_IN  <--------------------------- in_s2 直读
//     |---> +0x0C SEG_VAL ---> seg_val[31:0] --------> 送 rv32_soc 驱动 seven_seg 模块
//     +---> +0x10 SEG_CTRL --> seg_sw_en / dp_mask / blank_mask
//
// 【时序与握手契约】
//   - 标准 soc_bus 单拍 req/ack 握手 (do_req = req && !ack)，读写均固定 1 拍应答。
//   - 高有效异步复位 (posedge rst)：所有输出使能与软件接管位归零，回到硬件诊断默认态。
// ============================================================================

module gpio_mmio #(
  parameter WIDTH = 29          // GPIO 通道数 (默认 29: LED 16 + SW 8 + BTN 5；要求 1..31)
)(
  // ---- 全局时钟与复位 (sys_clk 域，典型 100 MHz) ----
  input  wire             clk,            // 系统主时钟
  input  wire             rst,            // 高有效异步复位

  // ---- soc_bus 32-bit 从设备握手接口 (单拍应答) ----
  input  wire             req,            // 事务请求有效 (soc_bus 译码 0x1000_4xxx)
  input  wire             we,             // 写使能 (1=写，0=读)
  input  wire [31:0]      addr,           // 字节地址 (内部取低 5 位 addr[4:0])
  input  wire [31:0]      wdata,          // 32 位写数据
  input  wire [3:0]       wstrb,          // 4 位字节写使能 (支持 SB/SH/SW 部分字节更新)
  output reg              ack,            // 事务完成应答 (单拍高脉冲)
  output reg  [31:0]      rdata,          // 32 位读出数据 (未使用高位恒补 0)

  // ---- 29 路板载 GPIO 物理接口 ----
  input  wire [WIDTH-1:0] gpio_in,        // 外部异步输入 ({BTND..BTNC, SW[7:0], diag_led[15:0]})
  output reg  [WIDTH-1:0] gpio_out,       // 软件输出数据锁存 (+0x04 DAT)
  output reg  [WIDTH-1:0] gpio_oe,        // 软件输出方向使能 (+0x00 DIROUT, 复位=0)

  // ---- 8 位数码管软件接管控制输出 (送往 rv32_soc -> seven_seg) ----
  output reg  [31:0]      seg_val,        // 软件模式显示值 (8 个 4-bit 十六进制数字)
  output reg              seg_sw_en,      // 0=硬件自动显示 dbg_pc，1=软件接管显示 seg_val
  output reg  [7:0]       seg_dp_mask,    // 8 路小数点点亮掩码 (1=点亮)
  output reg  [7:0]       seg_blank_mask  // 8 路数码管消隐掩码 (1=熄灭)
);

  // --------------------------------------------------------------------------
  // 2 级异步输入同步器 (防止开关/按键异步翻转引发亚稳态)
  // --------------------------------------------------------------------------
  // ASYNC_REG 属性告知 Vivado 综合/布局器保持这两级寄存器不被优化并紧邻摆放于同一 Slice
  (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] in_s1;
  (* ASYNC_REG = "TRUE" *) reg [WIDTH-1:0] in_s2;

  // --------------------------------------------------------------------------
  // 地址译码、DAT 读写合成与 32-bit 零扩展对齐
  // --------------------------------------------------------------------------
  wire [4:0]       off     = addr[4:0];
  wire             do_req  = req && !ack;
  // brcm,bcm6345-gpio 标准 DAT 读语义：配置为输出的引脚回读锁存的 gpio_out，
  // 配置为输入的引脚回读同步后的实际电平 in_s2，避免输出引脚受外部负载干扰误读。
  wire [WIDTH-1:0] dat_rd  = (gpio_oe & gpio_out) | (~gpio_oe & in_s2);

  // 将 WIDTH-bit 向量零扩展到 32-bit，统一参与 wstrb 字节合并与 32-bit 总线读回
  wire [31:0] oe_pad   = {{(32-WIDTH){1'b0}}, gpio_oe};
  wire [31:0] out_pad  = {{(32-WIDTH){1'b0}}, gpio_out};
  wire [31:0] dat_pad  = {{(32-WIDTH){1'b0}}, dat_rd};
  wire [31:0] raw_pad  = {{(32-WIDTH){1'b0}}, in_s2};
  wire [31:0] ctrl_pad = {8'd0, seg_blank_mask, seg_dp_mask, 7'd0, seg_sw_en};

  // 按 wstrb[3:0] 字节粒度生成下一状态值 (支持 8/16/32 位任意宽度写寄存器)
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

  // --------------------------------------------------------------------------
  // 主时序块：2-FF 输入同步与 MMIO 寄存器单拍读写
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ack            <= 1'b0;
      rdata          <= 32'd0;
      gpio_oe        <= {WIDTH{1'b0}};  // 默认全输入 -> LED 保留硬件诊断模式
      gpio_out       <= {WIDTH{1'b0}};
      in_s1          <= {WIDTH{1'b0}};
      in_s2          <= {WIDTH{1'b0}};
      seg_val        <= 32'd0;
      seg_sw_en      <= 1'b0;           // 默认硬件自动在 8 位数码管显示实时 dbg_pc
      seg_dp_mask    <= 8'd0;
      seg_blank_mask <= 8'd0;
    end
    else begin
      // 1) 单拍应答与输入同步链推进
      ack   <= do_req;
      in_s1 <= gpio_in;
      in_s2 <= in_s1;

      // 2) MMIO 寄存器读写译码
      if (do_req) begin
        if (we) begin
          rdata <= 32'd0;
          case (off)
            5'h00: gpio_oe  <= oe_next[WIDTH-1:0];   // +0x00 DIROUT (高 32-WIDTH 位自动丢弃)
            5'h04: gpio_out <= out_next[WIDTH-1:0];  // +0x04 DAT 输出锁存
            5'h0C: seg_val  <= seg_next;             // +0x0C 数码管软件 32-bit 显示值
            5'h10: begin                             // +0x10 数码管控制字段 (按字节使能独立可写)
              if (wstrb[0]) seg_sw_en      <= wdata[0];
              if (wstrb[1]) seg_dp_mask    <= wdata[15:8];
              if (wstrb[2]) seg_blank_mask <= wdata[23:16];
            end
            default: ;                               // +0x08 INPUT_RAW 只读，写忽略
          endcase
        end
        else begin
          case (off)
            5'h00:   rdata <= oe_pad;    // 读 DIROUT
            5'h04:   rdata <= dat_pad;   // 读 DAT (按 gpio_oe 自动混合输出锁存与同步输入)
            5'h08:   rdata <= raw_pad;   // 读 INPUT_RAW (无条件读同步后的全部物理输入)
            5'h0C:   rdata <= seg_val;   // 读 SEG_VAL
            5'h10:   rdata <= ctrl_pad;  // 读 SEG_CTRL
            default: rdata <= 32'd0;
          endcase
        end
      end
    end
  end

endmodule
