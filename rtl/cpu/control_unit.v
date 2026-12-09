`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : control_unit.v — RV32IMA + Zicsr + Zifencei + 特权系统指令主译码器
// 所属层级 : rv32_cpu.v -> ID 译码段 -> u_ctrl (纯组合逻辑, Verilog-2001/2005)
// ----------------------------------------------------------------------------
// 【模块定位与上下游连接】
//   - 上游 (IF/ID) : 直接接收来自 I-Cache / IMEM 的 32-bit 指令字 instr (if_instr)；
//   - 下游 (ID/EX) : 组合输出 57-bit 打包控制束 ctrl (`CTRL_W = 57`, 定义于 rv32_defs.vh)，
//                    经 rv32_cpu.v 以 (id_en && !if_fault && !if_pf) 门控后寄存进 id_ex_reg；
//   - 译码边界约定 : 本模块仅负责与“指令位编码本身”相关的静态译码与编码合法性校验；
//                    依赖动态运行态的检查 (如特权级不足执行 MRET/SRET/WFI/SFENCE.VMA、
//                    mstatus.TVM/TW/TSR 拦截、CSR 存在性/只读/计数器权限、AMO 4 字节对齐)
//                    统一后移至 EX 级的 rv32_cpu.v 与 csr_file.v 处理，从而使 ID 级保持
//                    纯静态无状态、低延迟单级译码！
//
// 【支持的指令集与操作码分组总览】
//   1) RV32I 整数基集 : OPC_OP (R型算术逻辑) / OPC_OPIMM (I型算术移位) /
//                       OPC_LOAD (LB/LH/LW/LBU/LHU) / OPC_STORE (SB/SH/SW) /
//                       OPC_BRANCH (6种条件分支) / OPC_LUI / OPC_AUIPC / OPC_JAL / OPC_JALR
//   2) RV32M 乘除法   : OPC_OP + funct7=7'b0000001 (MUL/MULH/MULHSU/MULHU/DIV/DIVU/REM/REMU)
//   3) RV32A 原子扩展 : OPC_AMO + funct3=3'b010 (LR.W/SC.W/AMO*.W，默认开启，定义 A_DIS 关闭)
//   4) Zifencei / 栅栏: OPC_FENCE — funct3=000 为 FENCE (顺序核合法 NOP)，
//                       funct3=001 为 FENCE.I (SYS_FENCEI: 冲刷 I-Cache + BTB/RAS + 重取指)
//   5) 特权与 Zicsr   : OPC_SYSTEM — funct3=000 包含 SFENCE.VMA / ECALL / EBREAK / SRET /
//                       WFI / MRET；funct3 ∈ {001..011, 101..111} 为 CSRRW/RS/RC 及立即数版
//
// 【Round 6 关键时序优化: 就地并行合法性预译码 (Local Legality Pre-decoding)】
//   - 问题痛点：传统的译码器写法是在 case (opcode) 内先按各字段给控制束赋值，最后在
//     always 块末尾统一补一段：
//         if (ctrl[`CTRL_ILLEGAL]) begin ctrl = `CTRL_NOP; ctrl[`CTRL_ILLEGAL] = 1'b1; end
//     这种写法在 Artix-7 上会导致所有操作码的合法性先汇总成一根全局 illegal 信号
//     (4 级串行 LUT)，再反向扇出到 57-bit 控制束的每一个 bit，严重恶化 ID 级时序！
//   - 优化方案：把每类操作码的编码合法性 (op_ok / opimm_ok / load_ok / store_ok / br_ok /
//     jalr_ok / amo_ok) 提前抽到 always 外部作为 1~2 级并行小 LUT 就地预译码；随后在
//     各 case 分支内直接用 xxx_ok 门控全部会产生架构副作用的控制位 (REG_WRITE / MEM_READ /
//     MEM_WRITE / AMO_EN / PC_SEL)，同时令 CTRL_ILLEGAL = !xxx_ok。
//   - 正确性保证：全 2^32 条指令编码空间上与“末尾全局清零”方案 100% 逐位功能等价：
//     任何非法指令进入 EX 级时均不会写寄存器、不会发访存/AMO、不会修改 PC，只触发精确的
//     CAUSE_ILLEGAL (异常码 2) 陷阱！
//
// 【ASCII 译码结构与 57-bit 控制束布局】
//
//   instr[31:0] ──┬─► 字段切片 (opcode, funct3, funct7, rs1, rs2, rd, amo_f5)
//                 ├─► 并行局部合法性预译码 (1~2 级 LUT):
//                 │      op_ok / opimm_ok / load_ok / store_ok / br_ok / jalr_ok / amo_ok
//                 └─► 单层 case (opcode) 就地门控输出 ──► ctrl[56:0] (默认全 0 = CTRL_NOP)
//                        [4:0]   ALU_OP      [12:11] PC_SEL       [24]    ILLEGAL
//                        [6:5]   ALU_A_SRC   [17:13] MEM 控制     [28:25] SYS_OP
//                        [7]     ALU_B_SRC   [20:18] REG_W/WB_SRC [48:29] CSR 打包域
//                        [10:8]  BRANCH_TYPE [23:21] IMM_FMT      [56:49] AMO 打包域
// ============================================================================

module control_unit #(
  parameter XLEN = 32                        // 架构位宽 (RV32 固定 32-bit)
)(
  input  wire [XLEN-1:0]    instr,           // ID 级当前待译码的 32-bit 指令字
  output reg  [`CTRL_W-1:0] ctrl             // 57-bit 打包控制束 (纯组合输出，全零即安全 NOP)
);

  // --------------------------------------------------------------------------
  // 1) 标准 RISC-V 32-bit 指令字段固定位片切分
  // --------------------------------------------------------------------------
  wire [6:0] opcode = instr[6:0];            // 主操作码 (决定指令族)
  wire [2:0] funct3 = instr[14:12];          // 3-bit 子功能码
  wire [6:0] funct7 = instr[31:25];          // 7-bit 辅助功能码 (用于区分 ADD/SUB/SRL/SRA/MULDIV/SFENCE)
  wire [4:0] rs1    = instr[19:15];          // 源寄存器 1 索引 (SYSTEM 指令也用于严格检查 rs1==0)
  wire [4:0] rs2    = instr[24:20];          // 源寄存器 2 索引 (LR.W 规范要求 rs2 必须为 0)
  wire [4:0] rd     = instr[11:7];           // 目的寄存器索引 (SYSTEM/SFENCE 要求 rd==0)
  wire [4:0] amo_f5 = instr[31:27];          // RV32A 原子子操作码 funct5 (instr[26]=aq, instr[25]=rl)

  // --------------------------------------------------------------------------
  // 2) Round 6 就地并行合法性预译码 (每路仅 1~2 级 LUT6，彻底消除块尾全局 illegal 扇出)
  //    各操作码组的合法性规则严格对照 RISC-V Unprivileged Spec v20191213:
  //      - op_ok    : funct7==0000000 (RV32I 基本) || funct7==0000001 (RV32M 全部 8 条) ||
  //                   funct7==0100000 且 funct3 为 000(SUB) 或 101(SRA)
  //      - opimm_ok : 非移位类 (funct3!=001 且 !=101) 任意 imm 均合法；
  //                   SLLI (001) 仅允许 funct7==0000000；SRLI/SRAI (101) 允许 0000000 或 0100000
  //      - load_ok  : 仅允许 LB(000)/LH(001)/LW(010)/LBU(100)/LHU(101)，排除 011(LD)/110(LWU)/111
  //      - store_ok : 仅允许 SB(000)/SH(001)/SW(010)，排除 011(SD) 及 1xx
  //      - br_ok    : 排除保留的 funct3=010 与 011，其余 6 种均为合法条件分支
  //      - jalr_ok  : JALR 规范严格要求 funct3 必须为 3'b000
  //      - amo_ok   : RV32A 仅支持 32-bit 字宽 (funct3==010)、funct5 属于 11 种标准原子操作，
  //                   且 LR.W 必须满足 rs2==5'd0 (aq/rl 位 instr[26:25] 任意合法)
  // --------------------------------------------------------------------------
  wire f7_zero   = (funct7 == `F7_ZERO);
  wire f7_alt    = (funct7 == `F7_ALT);
  wire f7_muldiv = (funct7 == `F7_MULDIV);
  wire op_ok     = f7_zero || f7_muldiv ||
                   (f7_alt && ((funct3 == 3'b000) || (funct3 == 3'b101)));
  wire opimm_ok  = ((funct3 != 3'b001) && (funct3 != 3'b101)) ||
                   f7_zero || (f7_alt && (funct3 == 3'b101));
  wire load_ok   = (funct3 != 3'b011) && (funct3 != 3'b110) && (funct3 != 3'b111);
  wire store_ok  = (funct3 == 3'b000) || (funct3 == 3'b001) || (funct3 == 3'b010);
  wire br_ok     = (funct3 != 3'b010) && (funct3 != 3'b011);
  wire jalr_ok   = (funct3 == 3'b000);
`ifndef A_DIS
  wire amo_f5_ok = (amo_f5 == `AMO_LR)   || (amo_f5 == `AMO_SC)   ||
                   (amo_f5 == `AMO_SWAP) || (amo_f5 == `AMO_ADD)  ||
                   (amo_f5 == `AMO_XOR)  || (amo_f5 == `AMO_AND)  ||
                   (amo_f5 == `AMO_OR)   || (amo_f5 == `AMO_MIN)  ||
                   (amo_f5 == `AMO_MAX)  || (amo_f5 == `AMO_MINU) ||
                   (amo_f5 == `AMO_MAXU);
  wire amo_ok    = (funct3 == 3'b010) && amo_f5_ok &&
                   ((amo_f5 != `AMO_LR) || (rs2 == 5'd0));
`endif

  // --------------------------------------------------------------------------
  // 3) 主译码组合逻辑块: 先清为 CTRL_NOP (全 0)，再按 opcode 填入控制字段
  //    【为什么默认赋 CTRL_NOP】保证所有未显式赋值位确定为 0 (无锁存器)，且
  //    ALU_A_SRC=0 (RS1)、ALU_B_SRC=0 (RS2)、PC_SEL=0 (PC_NEXT)、SYS_OP=0 (NONE)、
  //    所有写/访存使能=0，极大精简各分支冗余赋值并降低 LUT 复杂度。
  // --------------------------------------------------------------------------
  always @(*) begin
    ctrl = `CTRL_NOP;

    case (opcode)
      // ------------------------------------------------------------------
      // R 型寄存器-寄存器运算: RV32I 基础算术逻辑 + RV32M 乘除法
      //   - 合法性由 op_ok 就地门控 REG_WRITE，非法编码绝不写回 rd；
      //   - 注意: 非法 funct7 时 ALU_OP 落入安全默认值 (如 ADD/SRL)，但因
      //     REG_WRITE=0 且 ILLEGAL=1，EX 级将其直接转入精确非法指令陷阱。
      // ------------------------------------------------------------------
      `OPC_OP: begin
        ctrl[`CTRL_REG_WRITE] = op_ok;
        ctrl[`CTRL_ILLEGAL]   = !op_ok;
        ctrl[`CTRL_ALU_B_SRC] = `ALU_B_RS2;
        ctrl[`CTRL_WB_SRC]    = `WB_ALU;
        case (funct3)
          3'b000: begin
            case (funct7)
              `F7_ZERO:   ctrl[`CTRL_ALU_OP] = `ALU_ADD;
              `F7_ALT:    ctrl[`CTRL_ALU_OP] = `ALU_SUB;
              `F7_MULDIV: ctrl[`CTRL_ALU_OP] = `ALU_MUL;
              default:    ctrl[`CTRL_ALU_OP] = `ALU_ADD;
            endcase
          end
          3'b001: ctrl[`CTRL_ALU_OP] = f7_muldiv ? `ALU_MULH   : `ALU_SLL;
          3'b010: ctrl[`CTRL_ALU_OP] = f7_muldiv ? `ALU_MULHSU : `ALU_SLT;
          3'b011: ctrl[`CTRL_ALU_OP] = f7_muldiv ? `ALU_MULHU  : `ALU_SLTU;
          3'b100: ctrl[`CTRL_ALU_OP] = f7_muldiv ? `ALU_DIV    : `ALU_XOR;
          3'b101: begin
            case (funct7)
              `F7_ZERO:   ctrl[`CTRL_ALU_OP] = `ALU_SRL;
              `F7_ALT:    ctrl[`CTRL_ALU_OP] = `ALU_SRA;
              `F7_MULDIV: ctrl[`CTRL_ALU_OP] = `ALU_DIVU;
              default:    ctrl[`CTRL_ALU_OP] = `ALU_SRL;
            endcase
          end
          3'b110: ctrl[`CTRL_ALU_OP] = f7_muldiv ? `ALU_REM    : `ALU_OR;
          3'b111: ctrl[`CTRL_ALU_OP] = f7_muldiv ? `ALU_REMU   : `ALU_AND;
        endcase
      end

      // ------------------------------------------------------------------
      // I 型立即数算术与移位: ADDI / SLTI / SLTIU / XORI / ORI / ANDI / SLLI / SRLI / SRAI
      //   - 移位量 shamt 位于 I 型立即数低 5 位 (imm_gen 直接符号扩展 12 位，ALU 仅取 b[4:0])；
      //   - opimm_ok 严格过滤 SLLI/SRLI/SRAI 中非法的 funct7 编码。
      // ------------------------------------------------------------------
      `OPC_OPIMM: begin
        ctrl[`CTRL_REG_WRITE] = opimm_ok;
        ctrl[`CTRL_ILLEGAL]   = !opimm_ok;
        ctrl[`CTRL_ALU_B_SRC] = `ALU_B_IMM;
        ctrl[`CTRL_IMM_FMT]   = `IMM_I;
        ctrl[`CTRL_WB_SRC]    = `WB_ALU;
        case (funct3)
          3'b000: ctrl[`CTRL_ALU_OP] = `ALU_ADD;
          3'b010: ctrl[`CTRL_ALU_OP] = `ALU_SLT;
          3'b011: ctrl[`CTRL_ALU_OP] = `ALU_SLTU;
          3'b100: ctrl[`CTRL_ALU_OP] = `ALU_XOR;
          3'b110: ctrl[`CTRL_ALU_OP] = `ALU_OR;
          3'b111: ctrl[`CTRL_ALU_OP] = `ALU_AND;
          3'b001: ctrl[`CTRL_ALU_OP] = `ALU_SLL;
          3'b101: ctrl[`CTRL_ALU_OP] = f7_alt ? `ALU_SRA : `ALU_SRL;
        endcase
      end

      // ------------------------------------------------------------------
      // LOAD 访存读: LB / LH / LW / LBU / LHU
      //   - 地址计算复用 ALU (RS1 + IMM_I, ALU_OP 保持默认 ALU_ADD=0)；
      //   - load_ok 同时门控 REG_WRITE 与 MEM_READ，确保非法 funct3 不发出总线读请求!
      // ------------------------------------------------------------------
      `OPC_LOAD: begin
        ctrl[`CTRL_REG_WRITE]    = load_ok;
        ctrl[`CTRL_MEM_READ]     = load_ok;
        ctrl[`CTRL_ILLEGAL]      = !load_ok;
        ctrl[`CTRL_ALU_B_SRC]    = `ALU_B_IMM;
        ctrl[`CTRL_IMM_FMT]      = `IMM_I;
        ctrl[`CTRL_WB_SRC]       = `WB_MEM;
        ctrl[`CTRL_MEM_UNSIGNED] = 1'b0;
        case (funct3)
          3'b000: ctrl[`CTRL_MEM_SIZE] = `MEM_BYTE;
          3'b001: ctrl[`CTRL_MEM_SIZE] = `MEM_HALF;
          3'b010: ctrl[`CTRL_MEM_SIZE] = `MEM_WORD;
          3'b100: begin ctrl[`CTRL_MEM_SIZE] = `MEM_BYTE; ctrl[`CTRL_MEM_UNSIGNED] = 1'b1; end
          3'b101: begin ctrl[`CTRL_MEM_SIZE] = `MEM_HALF; ctrl[`CTRL_MEM_UNSIGNED] = 1'b1; end
          default: ;
        endcase
      end

      // ------------------------------------------------------------------
      // STORE 访存写: SB / SH / SW
      //   - 地址 = RS1 + IMM_S (ALU_ADD)，写数据来自 EX 级前递后的 ex_rs2；
      //   - store_ok 门控 MEM_WRITE，确保非法 funct3 绝不污染内存或 MMIO。
      // ------------------------------------------------------------------
      `OPC_STORE: begin
        ctrl[`CTRL_MEM_WRITE] = store_ok;
        ctrl[`CTRL_ILLEGAL]   = !store_ok;
        ctrl[`CTRL_ALU_B_SRC] = `ALU_B_IMM;
        ctrl[`CTRL_IMM_FMT]   = `IMM_S;
        ctrl[`CTRL_MEM_SIZE]  = `MEM_BYTE;
        case (funct3)
          3'b000: ctrl[`CTRL_MEM_SIZE] = `MEM_BYTE;
          3'b001: ctrl[`CTRL_MEM_SIZE] = `MEM_HALF;
          3'b010: ctrl[`CTRL_MEM_SIZE] = `MEM_WORD;
          default: ;
        endcase
      end

      // ------------------------------------------------------------------
      // 条件分支: BEQ / BNE / BLT / BGE / BLTU / BGEU
      //   - br_ok 门控 PC_SEL (非法时保持 PC_NEXT，避免被误识别为控制流更新 BTB)；
      //   - 跳转条件由 EX 级独立比较器 u_branch 依 BRANCH_TYPE 判定。
      // ------------------------------------------------------------------
      `OPC_BRANCH: begin
        ctrl[`CTRL_PC_SEL]       = br_ok ? `PC_BR : `PC_NEXT;
        ctrl[`CTRL_ILLEGAL]      = !br_ok;
        ctrl[`CTRL_ALU_A_SRC]    = `ALU_A_PC;
        ctrl[`CTRL_ALU_B_SRC]    = `ALU_B_IMM;
        ctrl[`CTRL_IMM_FMT]      = `IMM_B;
        ctrl[`CTRL_BRANCH_TYPE]  = `BR_EQ;
        case (funct3)
          3'b000: ctrl[`CTRL_BRANCH_TYPE] = `BR_EQ;
          3'b001: ctrl[`CTRL_BRANCH_TYPE] = `BR_NE;
          3'b100: ctrl[`CTRL_BRANCH_TYPE] = `BR_LT;
          3'b101: ctrl[`CTRL_BRANCH_TYPE] = `BR_GE;
          3'b110: ctrl[`CTRL_BRANCH_TYPE] = `BR_LTU;
          3'b111: ctrl[`CTRL_BRANCH_TYPE] = `BR_GEU;
          default: ;
        endcase
      end

      // ------------------------------------------------------------------
      // U 型高位立即数与无条件跳转: LUI / AUIPC / JAL / JALR
      //   - LUI   : 0 + IMM_U -> rd (借用 ALU_A_ZERO 省去专用直通路)
      //   - AUIPC : PC + IMM_U -> rd
      //   - JAL   : PC + IMM_J 跳转，WB_PC4 将 PC+4 写回 rd (EX 级已并入 ex_result)
      //   - JALR  : (RS1 + IMM_I) & ~1 跳转，需 jalr_ok (funct3==000) 门控写回与 PC_SEL
      // ------------------------------------------------------------------
      `OPC_LUI: begin
        ctrl[`CTRL_REG_WRITE] = 1'b1;
        ctrl[`CTRL_ALU_A_SRC] = `ALU_A_ZERO;
        ctrl[`CTRL_ALU_B_SRC] = `ALU_B_IMM;
        ctrl[`CTRL_IMM_FMT]   = `IMM_U;
        ctrl[`CTRL_ALU_OP]    = `ALU_ADD;
        ctrl[`CTRL_WB_SRC]    = `WB_ALU;
      end

      `OPC_AUIPC: begin
        ctrl[`CTRL_REG_WRITE] = 1'b1;
        ctrl[`CTRL_ALU_A_SRC] = `ALU_A_PC;
        ctrl[`CTRL_ALU_B_SRC] = `ALU_B_IMM;
        ctrl[`CTRL_IMM_FMT]   = `IMM_U;
        ctrl[`CTRL_ALU_OP]    = `ALU_ADD;
        ctrl[`CTRL_WB_SRC]    = `WB_ALU;
      end

      `OPC_JAL: begin
        ctrl[`CTRL_REG_WRITE] = 1'b1;
        ctrl[`CTRL_PC_SEL]    = `PC_J;
        ctrl[`CTRL_ALU_A_SRC] = `ALU_A_PC;
        ctrl[`CTRL_ALU_B_SRC] = `ALU_B_IMM;
        ctrl[`CTRL_IMM_FMT]   = `IMM_J;
        ctrl[`CTRL_ALU_OP]    = `ALU_ADD;
        ctrl[`CTRL_WB_SRC]    = `WB_PC4;
      end

      `OPC_JALR: begin
        ctrl[`CTRL_REG_WRITE] = jalr_ok;
        ctrl[`CTRL_PC_SEL]    = jalr_ok ? `PC_JR : `PC_NEXT;
        ctrl[`CTRL_ILLEGAL]   = !jalr_ok;
        ctrl[`CTRL_ALU_A_SRC] = `ALU_A_RS1;
        ctrl[`CTRL_ALU_B_SRC] = `ALU_B_IMM;
        ctrl[`CTRL_IMM_FMT]   = `IMM_I;
        ctrl[`CTRL_ALU_OP]    = `ALU_ADD;
        ctrl[`CTRL_WB_SRC]    = `WB_PC4;
      end

      // ------------------------------------------------------------------
      // RV32A 原子内存操作: LR.W / SC.W / AMO{SWAP,ADD,XOR,AND,OR,MIN,MAX,MINU,MAXU}.W
      //   - 默认开启 (Linux 内核自旋锁/原子引用计数刚需)；若编译定义 A_DIS 则一律判非法；
      //   - 所有 RV32A 指令均将旧内存值 (或 SC.W 的 0/1 状态码) 经 WB_MEM 写回 rd；
      //   - 访存有效地址固定为 rs1 (无偏移，由 EX 级 ex_amo_addr = ex_rs1 直通，同时校验 4 字节对齐)；
      //   - aq (instr[26]) / rl (instr[25]) 透传留用，顺序核天然满足释放/获取序。
      // ------------------------------------------------------------------
`ifndef A_DIS
      `OPC_AMO: begin
        ctrl[`CTRL_AMO_EN]    = amo_ok;
        ctrl[`CTRL_REG_WRITE] = amo_ok;
        ctrl[`CTRL_ILLEGAL]   = !amo_ok;
        ctrl[`CTRL_AMO_OP]    = amo_f5;
        ctrl[`CTRL_AMO_AQ]    = instr[26];
        ctrl[`CTRL_AMO_RL]    = instr[25];
        ctrl[`CTRL_WB_SRC]    = `WB_MEM;
        ctrl[`CTRL_ALU_A_SRC] = `ALU_A_RS1;
        ctrl[`CTRL_ALU_B_SRC] = `ALU_B_IMM;
        ctrl[`CTRL_IMM_FMT]   = `IMM_I;
        case (amo_f5)
          `AMO_LR, `AMO_SC: ctrl[`CTRL_ALU_OP] = `ALU_ADD;
          `AMO_SWAP:        ctrl[`CTRL_ALU_OP] = `ALU_AMO_SWAP;
          `AMO_ADD:         ctrl[`CTRL_ALU_OP] = `ALU_AMO_ADD;
          `AMO_XOR:         ctrl[`CTRL_ALU_OP] = `ALU_AMO_XOR;
          `AMO_AND:         ctrl[`CTRL_ALU_OP] = `ALU_AMO_AND;
          `AMO_OR:          ctrl[`CTRL_ALU_OP] = `ALU_AMO_OR;
          `AMO_MIN:         ctrl[`CTRL_ALU_OP] = `ALU_AMO_MIN;
          `AMO_MAX:         ctrl[`CTRL_ALU_OP] = `ALU_AMO_MAX;
          `AMO_MINU:        ctrl[`CTRL_ALU_OP] = `ALU_AMO_MINU;
          `AMO_MAXU:        ctrl[`CTRL_ALU_OP] = `ALU_AMO_MAXU;
          default:          ctrl[`CTRL_ALU_OP] = `ALU_ADD;
        endcase
      end
`else
      `OPC_AMO: ctrl[`CTRL_ILLEGAL] = 1'b1;
`endif

      // ------------------------------------------------------------------
      // MISC-MEM (OPC_FENCE): FENCE / FENCE.I (Zifencei)
      //   - funct3=000: FENCE (含 FENCE.TSO / PAUSE 提示指令)，单核按序提交且无写合并
      //                 乱序缓冲，执行为空操作 (CTRL_NOP) 即满足全部访存序语义；
      //   - funct3=001: FENCE.I (SYS_FENCEI)，通知缓存子系统回写 D-Cache、失效 I-Cache、
      //                 清零 BTB/RAS 并冲刷取指流水线重定向至 PC+4；
      //   - 其余 funct3 均为非法编码。
      // ------------------------------------------------------------------
      `OPC_FENCE: begin
        case (funct3)
          3'b000: ;                                     // FENCE (含 FENCE.TSO / PAUSE)
          3'b001: ctrl[`CTRL_SYS_OP] = `SYS_FENCEI;     // Zifencei: FENCE.I
          default: ctrl[`CTRL_ILLEGAL] = 1'b1;
        endcase
      end

      // ------------------------------------------------------------------
      // SYSTEM 特权系统指令与 Zicsr 读写指令
      //   - funct3 == 3'b000 (PRIV 陷阱/返回/同步类):
      //       1) SFENCE.VMA: funct7==7'b0001001 && rd==0 (允许 rs1=vaddr, rs2=asid 非零!)
      //          -> SYS_SFENCE (特权级与 mstatus.TVM 校验在 EX 级完成)；
      //       2) ECALL(0x000) / EBREAK(0x001) / SRET(0x102) / WFI(0x105) / MRET(0x302):
      //          规范要求 rs1==0 且 rd==0，不满足直接判非法指令；
      //   - funct3 == 3'b100: RISC-V 保留未定义编码 -> 非法指令；
      //   - 其余 funct3 (001=CSRRW, 010=CSRRS, 011=CSRRC, 101=CSRRWI, 110=CSRRSI, 111=CSRRCI):
      //       打包 CSR 地址 instr[31:20]、操作类型 funct3[1:0]、立即数标志 funct3[2] 与
      //       5-bit 无符号立即数 uimm=instr[19:15]；CSR 权限/只读/存在性/TVM/计数器拦截
      //       在 EX 级 csr_file.v 检查，非法时由 ex_mem_squash 同步屏蔽 rd 写回。
      // ------------------------------------------------------------------
      `OPC_SYSTEM: begin
        case (funct3)
          3'b000: begin
            if ((funct7 == 7'b0001001) && (rd == 5'd0)) begin
              // SFENCE.VMA (rs1=vaddr, rs2=asid 均可非零, 仅要求 rd==0)
              ctrl[`CTRL_SYS_OP] = `SYS_SFENCE;
            end
            else if ((rs1 != 5'd0) || (rd != 5'd0)) begin
              // 非 SFENCE.VMA 的 PRIV 指令严格校验 rs1==0 && rd==0
              ctrl[`CTRL_ILLEGAL] = 1'b1;
            end
            else begin
              case (instr[31:20])
                12'h000: ctrl[`CTRL_SYS_OP] = `SYS_ECALL;
                12'h001: ctrl[`CTRL_SYS_OP] = `SYS_EBREAK;
                12'h102: ctrl[`CTRL_SYS_OP] = `SYS_SRET;
                12'h105: ctrl[`CTRL_SYS_OP] = `SYS_WFI;
                12'h302: ctrl[`CTRL_SYS_OP] = `SYS_MRET;
                default: ctrl[`CTRL_ILLEGAL] = 1'b1;
              endcase
            end
          end
          3'b100: ctrl[`CTRL_ILLEGAL] = 1'b1;
          default: begin
            ctrl[`CTRL_SYS_OP]      = `SYS_CSR;
            ctrl[`CTRL_CSR_ADDR]    = instr[31:20];
            ctrl[`CTRL_CSR_CMD]     = funct3[1:0];
            ctrl[`CTRL_CSR_SRC_IMM] = funct3[2];
            ctrl[`CTRL_CSR_UIMM]    = instr[19:15];
            ctrl[`CTRL_REG_WRITE]   = 1'b1;
            ctrl[`CTRL_WB_SRC]      = `WB_CSR;
          end
        endcase
      end

      // ------------------------------------------------------------------
      // 兜底: 任何未识别的主操作码均标记非法指令 (其余控制位保持全 0 = NOP)
      // ------------------------------------------------------------------
      default: ctrl[`CTRL_ILLEGAL] = 1'b1;
    endcase
  end

endmodule
