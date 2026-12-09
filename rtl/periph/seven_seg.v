`timescale 1ns/1ps

// ============================================================================
// 模块名称 : seven_seg (Nexys 4 DDR 8 位共阳极七段数码管动态扫描驱动)
// 编码规范 : 纯 Verilog-2001/2005 (零厂商原语，兼容 Vivado 综合与 Icarus 仿真)
// ----------------------------------------------------------------------------
// 【模块定位】
//   位于 rv32_soc.v 内，驱动 Digilent Nexys 4 DDR 板载 8 位共阳极七段数码管：
//     - 硬件默认模式 (gpio_mmio SEG_CTRL[0]=0)：实时监视 rv32_cpu 的 dbg_pc，
//       并在 AN[4] 点亮小数点 (dp_mask=8'b0001_0000) 将 32 位 PC 分隔为高/低 16 位；
//     - 软件接管模式 (gpio_mmio SEG_CTRL[0]=1)：显示软件写入 SEG_VAL 的任意十六进制值，
//       并独立控制 8 路小数点 (dp_mask) 与消隐掩码 (blank_mask)。
//
// 【核心机制与设计指标】
//   1. 时分复用 8 位动态扫描频率计算 (默认 SCAN_BITS = 17 @ 100 MHz)：
//      - 自由递增计数器 scan_cnt[16:0] 取最高 3 位 scan_cnt[16:14] 作为当前位索引 dig_idx (0..7)；
//      - 每位驻留时间 = 2^(17-3) = 16,384 个时钟周期 = 163.84 us @ 100 MHz (切位率 ~6.10 kHz)；
//      - 8 位完整轮扫周期 = 2^17 = 131,072 个时钟周期 = 1.31072 ms @ 100 MHz，
//        即每位/整帧刷新率 ≈ 763 Hz (远高于人眼 60 Hz 临界闪烁频率，亮度均匀占空比 1/8；
//        若加大至 SCAN_BITS=20 则降为 ~95 Hz，仿真时可缩小至 SCAN_BITS=4..6 加速观察)。
//   2. 共阳极低有效编码：
//      Nexys 4 DDR 通过 PNP 三极管驱动 8 路公共阳极 AN[7:0]，段阴极 CA..CG/DP 共用总线，
//      因此位选 seg_an 与段选 seg_cathode / seg_dp 均为【低电平有效 (0=导通点亮，1=关闭熄灭)】。
//   3. 全同拍寄存输出消除“跨位鬼影 (Ghosting)”：
//      若位选与段选经不同长度组合逻辑到达管脚，切位瞬间前一位段码会短暂串扰到新位造成暗影；
//      本模块在同一个 posedge clk 同步更新 seg_an、seg_cathode 与 seg_dp，既让位选与段选
//      严丝合缝对齐，又允许 Vivado 将输出寄存器直接打包进 FPGA IOB (零组合输出路径)。
//
// 【七段数码管位段布局图 (seg_cathode[6:0] = {CG, CF, CE, CD, CC, CB, CA}，低有效)】
//         CA (bit 0)
//         ----------
//        |          |
//  CF(5) |          | CB(1)
//        |  CG (6)  |
//         ----------
//        |          |
//  CE(4) |          | CC(2)
//        |          |
//         ----------  . DP (seg_dp)
//         CD (bit 3)
//
//   显示位序映射: disp_val[31:28] -> AN[7] (最左) ... disp_val[3:0] -> AN[0] (最右)
//
// 【时序与复位契约】
//   - 无总线握手，每拍持续扫描当前输入 disp_val / dp_mask / blank_mask。
//   - 高有效异步复位 (posedge rst)：扫描计数器清零，seg_an/seg_cathode/seg_dp 全置 1 (全灭)。
// ============================================================================

module seven_seg #(
  // 扫描计数器总位宽 (须 >= 3)：
  //   - 17 : 实板 100 MHz 默认值 (单帧 ~763 Hz，每位驻留 163.8 us)
  //   - 4~6: RTL 仿真推荐值，可在数百拍内快速遍历全部 8 位
  parameter SCAN_BITS = 17
)(
  // ---- 全局时钟与复位 (sys_clk 域，典型 100 MHz) ----
  input  wire        clk,         // 系统主时钟
  input  wire        rst,         // 高有效异步复位

  // ---- 显示数据与掩码控制输入 (来自 rv32_soc 多路选择: dbg_pc 或 gpio_mmio) ----
  input  wire [31:0] disp_val,    // 8 个 4-bit 十六进制待显示数字 (高半字节在左)
  input  wire [7:0]  dp_mask,     // 小数点点亮掩码 (bit i = 1 点亮 AN[i] 的小数点)
  input  wire [7:0]  blank_mask,  // 消隐掩码 (bit i = 1 彻底熄灭 AN[i] 的 7 段与小数点)

  // ---- 共阳极物理引脚寄存输出 (全部低有效: 0=亮, 1=灭) ----
  output reg  [6:0]  seg_cathode, // [0]=CA, [1]=CB, [2]=CC, [3]=CD, [4]=CE, [5]=CF, [6]=CG (低有效)
  output reg         seg_dp,      // 小数点阴极输出 (低有效)
  output reg  [7:0]  seg_an       // 8 位独冷阳极位选 AN[7:0] (低有效，任意时刻仅 1 位为 0)
);

  // --------------------------------------------------------------------------
  // 动态扫描分频计数器与当前激活位索引
  // --------------------------------------------------------------------------
  reg [SCAN_BITS-1:0] scan_cnt;                                 // 自由递增扫描计数器
  wire [2:0]          dig_idx = scan_cnt[SCAN_BITS-1 : SCAN_BITS-3]; // 高 3 位循环遍历 0..7

  // 当前激活位的组合译码中间信号
  reg [3:0] cur_nib;    // 当前位对应的 4-bit 十六进制数字
  reg       cur_dp;     // 当前位的小数点使能 (高有效，输出寄存时取反)
  reg       cur_blank;  // 当前位的消隐使能 (高有效)
  reg [6:0] hex_pat;    // 十六进制查表译码后的低有效七段码

  // --------------------------------------------------------------------------
  // 组合逻辑：按 dig_idx 截取当前半字节/掩码并查表生成七段字形码
  // --------------------------------------------------------------------------
  always @(*) begin
    // 1) 从 32-bit 显示值中选出第 dig_idx 位的 4-bit 十六进制数字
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

    // 2) 十六进制 -> 七段阴极查找表: {CG, CF, CE, CD, CC, CB, CA}，低有效 (0=亮, 1=灭)
    //    其中 B/D 采用小写字形 'b'/'d'，避免与数字 '8'/'0' 混淆
    case (cur_nib)
      4'h0: hex_pat = 7'b100_0000;  // '0': 灭 G
      4'h1: hex_pat = 7'b111_1001;  // '1': 亮 B,C
      4'h2: hex_pat = 7'b010_0100;  // '2': 灭 C,F
      4'h3: hex_pat = 7'b011_0000;  // '3': 灭 E,F
      4'h4: hex_pat = 7'b001_1001;  // '4': 亮 B,C,F,G
      4'h5: hex_pat = 7'b001_0010;  // '5': 灭 B,E
      4'h6: hex_pat = 7'b000_0010;  // '6': 灭 B
      4'h7: hex_pat = 7'b111_1000;  // '7': 亮 A,B,C
      4'h8: hex_pat = 7'b000_0000;  // '8': 全亮
      4'h9: hex_pat = 7'b001_0000;  // '9': 灭 E
      4'hA: hex_pat = 7'b000_1000;  // 'A': 灭 D
      4'hB: hex_pat = 7'b000_0011;  // 'b': 灭 A,B
      4'hC: hex_pat = 7'b100_0110;  // 'C': 亮 A,D,E,F
      4'hD: hex_pat = 7'b010_0001;  // 'd': 灭 A,F
      4'hE: hex_pat = 7'b000_0110;  // 'E': 灭 B,C
      4'hF: hex_pat = 7'b000_1110;  // 'F': 灭 B,C,D
      default: hex_pat = 7'b111_1111;
    endcase
  end

  // --------------------------------------------------------------------------
  // 主时序块：推进扫描计数器并同拍寄存位选/段选/小数点输出 (消除鬼影 + IOB 友好)
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      scan_cnt    <= {SCAN_BITS{1'b0}};
      seg_cathode <= 7'b111_1111;  // 复位全灭
      seg_dp      <= 1'b1;         // 复位熄灭小数点
      seg_an      <= 8'hFF;        // 复位关闭全部 8 路阳极
    end
    else begin
      // 扫描计数递增；注意 dig_idx 与 hex_pat 均基于递增前的 scan_cnt 组合求得，
      // 因此本拍同沿锁存的 seg_an、seg_cathode 与 seg_dp 严格属于同一数码管位，无错位鬼影！
      scan_cnt    <= scan_cnt + {{(SCAN_BITS-1){1'b0}}, 1'b1};
      seg_an      <= ~(8'h01 << dig_idx);                 // 生成低有效独冷位选码
      seg_cathode <= cur_blank ? 7'b111_1111 : hex_pat;   // 消隐位置 1 时强制全灭
      seg_dp      <= cur_blank ? 1'b1        : ~cur_dp;   // 消隐位同时熄灭小数点，正常位取反为低有效
    end
  end

endmodule
