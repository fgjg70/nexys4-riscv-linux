`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// alu.v — RV32IA 算术逻辑与原子更新单元（纯 Verilog-2001，纯组合逻辑）
// ============================================================================
// 【模块定位】
//   本模块在 rv32_cpu 中被复用例化两次：
//     1) EX 段主 ALU (u_alu)：执行全部 RV32I 算术/逻辑/移位/比较，并负责计算
//        Load/Store 有效地址 (rs1 + imm)、AUIPC (pc + imm)、LUI (0 + imm)；
//     2) MEM 段原子 ALU (u_amo_alu)：在 RV32A 原子读改写指令的写回相位，根据
//        内存读回旧值 (a = amo_old) 与源寄存器 (b = rs2) 计算待写回内存的新值。
//
// 【核心机制与面积/时序优化】
//   1) 统一单比较器 + 符号位异或修正：仅例化 1 组 32-bit 无符号比较器 (a < b)，
//      利用补码性质通过 1 个 XOR + 2:1 MUX 即可导出有符号小于 (slt)，省去第二套
//      32-bit CARRY4 进位链（在 Artix-7 上节省 8 个 CARRY4），同时降低高扇出
//      操作数 a/b 的输入负载；
//   2) RV32A 原子运算零额外算术单元：AMOADD/XOR/AND/OR/MIN/MAX/MINU/MAXU
//      全部复用主数据通路的加法器、位运算及 slt/sltu 比较结果；
//   3) 分支条件判定完全剥离至独立 branch_unit，不串联在 ALU 输出之后，缩短 EX
//      段分支误预测重定向关键路径；
//   4) RV32M 乘除法由独立多拍 muldiv.v 并行计算，本模块对乘除编码固定输出 0，
//      避免多路器悬空或产生多余逻辑。
//
// 【数据通路框图】
//         a [31:0] -------------------+-------------------+------------------+
//                                     |                   |                  |
//         b [31:0] -------------------|---+---------------|---+--------------|---+
//                                     v   v               v   v              v   v
//                                  +---------+       +------------+     +-------------+
//                                  | +/-/&/^ |       | 桶形移位器 |     | 单组无符号  |
//                                  |   /|    |       | SLL/SRL/SRA|     | 比较 a < b  |
//                                  +----+----+       +-----+------+     +------+------+
//                                       |                  |                   | sltu
//                                       |                  |     a[31]^b[31] --+--> slt
//                                       |                  |                   |
//                                       |                  |     +-------------+--------+
//                                       |                  |     | AMO MIN/MAX 2:1 MUX  |
//                                       v                  v     v                      |
//                                  +------------------------------------+               |
//                       op[4:0] -->|        27 路结果选择多路器         |<--------------+
//                                  +-----------------+------------------+
//                                                    |
//                                                    v
//                                                out [31:0]
//
// 【时序契约】
//   纯组合逻辑，0 拍延迟。非法 op 编码落入 default 输出 'x，综合时视为无关项
//   (don't-care) 以压缩译码 LUT，仿真时便于立即暴露译码或例化连线错误。
// ============================================================================

module alu #(
  parameter XLEN = 32  // 数据位宽，RV32 固定为 32
)(
  input  wire [XLEN-1:0] a,   // 左操作数（EX 段为 rs1/pc/0；AMO 段为内存旧值 amo_old）
  input  wire [XLEN-1:0] b,   // 右操作数（EX 段为 rs2/imm；AMO 段为 rs2）
  input  wire [4:0]      op,  // 5-bit ALU 操作码（见 rv32_defs.vh `ALU_*`）

  output reg  [XLEN-1:0] out  // 组合运算结果
);

  // 移位量位宽：RV32I 规范规定仅取右操作数低 5 位 b[4:0]（$clog2(32) = 5）
  localparam SHAMT_W = $clog2(XLEN);

  // --------------------------------------------------------------------------
  // 一、基础算术、按位逻辑与桶形移位子单元（并行计算，末级由 op 统一选择）
  // --------------------------------------------------------------------------
  wire [XLEN-1:0] sum      = a + b;
  wire [XLEN-1:0] diff     = a - b;
  wire [XLEN-1:0] and_out  = a & b;
  wire [XLEN-1:0] or_out   = a | b;
  wire [XLEN-1:0] xor_out  = a ^ b;
  wire [XLEN-1:0] sll_out  = a << b[SHAMT_W-1:0];
  wire [XLEN-1:0] srl_out  = a >> b[SHAMT_W-1:0];
  // 必须显式使用 $signed(a) 触发算术右移 >>> 符号位复制；若缺少 $signed，
  // Verilog-2001 会对无符号 wire 退化为补零逻辑右移，导致 SRA/SRAI 出错！
  wire [XLEN-1:0] sra_out  = $signed(a) >>> b[SHAMT_W-1:0];

  // --------------------------------------------------------------------------
  // 二、统一单比较器：无符号比较 + 符号位异或导出有符号比较
  // --------------------------------------------------------------------------
  // 【数学证明（二进制补码）】
  //   - 情形 1：符号位不同 (a[31] ^ b[31] == 1)
  //       若 a[31]=1（a 为负、b 为非负），必有 a < b -> 结果为 1 (= a[31])；
  //       若 a[31]=0（a 为非负、b 为负），必有 a > b -> 结果为 0 (= a[31])；
  //       因此异号时有符号比较结果恒等于 a[31]，无需看低 31 位！
  //   - 情形 2：符号位相同 (a[31] ^ b[31] == 0)
  //       无论同正还是同负，补码的数值大小顺序与无符号二进制编码顺序完全一致
  //       （例如 -2 = 32'hFFFF_FFFE < -1 = 32'hFFFF_FFFF），因此直接等于 sltu！
  // 【硬件收益】
  //   复用单组 32-bit 无符号比较器 + 符号位异或修正，省去重复 CARRY4 进位链并
  //   降低前递操作数 a/b 的扇出负载，有利于 Artix-7 100 MHz 时序收敛。
  wire            sltu     = (a < b);
  wire            slt      = (a[XLEN-1] ^ b[XLEN-1]) ? a[XLEN-1] : sltu;

  // --------------------------------------------------------------------------
  // 三、RV32A 原子内存操作新值生成（全部复用上方基础单元，零新增算术硬件）
  //     约定：a = 内存原值 (amo_old)，b = rs2；输出值将写回内存，原值写回 rd。
  // --------------------------------------------------------------------------
  wire [XLEN-1:0] amo_swap = b;              // 直接以 rs2 覆盖内存
  wire [XLEN-1:0] amo_add  = sum;            // 复用加法器
  wire [XLEN-1:0] amo_xor  = xor_out;        // 复用异或门
  wire [XLEN-1:0] amo_and  = and_out;        // 复用与门
  wire [XLEN-1:0] amo_or   = or_out;         // 复用或门
  wire [XLEN-1:0] amo_min  = slt  ? a : b;   // 有符号较小者（复用 slt）
  wire [XLEN-1:0] amo_max  = slt  ? b : a;   // 有符号较大者（复用 slt）
  wire [XLEN-1:0] amo_minu = sltu ? a : b;   // 无符号较小者（复用 sltu）
  wire [XLEN-1:0] amo_maxu = sltu ? b : a;   // 无符号较大者（复用 sltu）

  // --------------------------------------------------------------------------
  // 四、结果多路选择输出
  // --------------------------------------------------------------------------
  always @(*) begin
    case (op)
      // RV32I 基础算术/逻辑/移位/比较
      `ALU_ADD:      out = sum;
      `ALU_SUB:      out = diff;
      `ALU_AND:      out = and_out;
      `ALU_OR:       out = or_out;
      `ALU_XOR:      out = xor_out;
      `ALU_SLL:      out = sll_out;
      `ALU_SRL:      out = srl_out;
      `ALU_SRA:      out = sra_out;
      `ALU_SLT:      out = {{(XLEN-1){1'b0}}, slt};
      `ALU_SLTU:     out = {{(XLEN-1){1'b0}}, sltu};
      // RV32M 乘除法由 EX 段独立 muldiv.v 并行执行并由 ex_result 选择，此处安全置 0
      `ALU_MUL, `ALU_MULH, `ALU_MULHSU, `ALU_MULHU,
      `ALU_DIV, `ALU_DIVU, `ALU_REM,    `ALU_REMU: out = {XLEN{1'b0}};
      // RV32A 原子读改写新值（由 MEM 段 u_amo_alu 驱动）
      `ALU_AMO_SWAP: out = amo_swap;
      `ALU_AMO_ADD:  out = amo_add;
      `ALU_AMO_XOR:  out = amo_xor;
      `ALU_AMO_AND:  out = amo_and;
      `ALU_AMO_OR:   out = amo_or;
      `ALU_AMO_MIN:  out = amo_min;
      `ALU_AMO_MAX:  out = amo_max;
      `ALU_AMO_MINU: out = amo_minu;
      `ALU_AMO_MAXU: out = amo_maxu;
      // 非法编码输出未知态 x：仿真阶段快速捕获译码错误，综合阶段允许工具按无关项化简
      default:       out = {XLEN{1'bx}};
    endcase
  end

endmodule
