`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// control_unit.v — RV32IMA + Zicsr + Zifencei + WFI 主译码器（纯 Verilog-2001）
// ----------------------------------------------------------------------------
// 默认开启 RV32A (定义 A_DIS 可关闭)。全部字段经 rv32_defs.vh 命名位片访问。
// Stage 1A 升级: 区分 FENCE (f3=000) / FENCE.I (f3=001)，新增 WFI (12'h105)，
// 对 ECALL/EBREAK/MRET/WFI 严格校验 rs1=0 且 rd=0。
// ============================================================================

module control_unit #(
  parameter XLEN = 32
)(
  input  wire [XLEN-1:0]    instr,
  output reg  [`CTRL_W-1:0] ctrl
);

  wire [6:0] opcode = instr[6:0];
  wire [2:0] funct3 = instr[14:12];
  wire [6:0] funct7 = instr[31:25];
  wire [4:0] rs1    = instr[19:15];
  wire [4:0] rs2    = instr[24:20];
  wire [4:0] rd     = instr[11:7];
  wire [4:0] amo_f5 = instr[31:27];

  // Round 6 时序剪枝: 各操作码合法性就地并行预译码 (1~2 级 LUT)，彻底消除末尾全局 if (illegal)
  // 4 级串行汇总与扇出，保持全 2^32 指令空间 57-bit 控制束逐位等价!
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

  always @(*) begin
    ctrl = `CTRL_NOP;

    case (opcode)
      // ------------------------------------------------------------------
      // R 型: RV32I + RV32M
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
      // I 型算术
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
      // LOAD: LB/LH/LW/LBU/LHU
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
      // STORE: SB/SH/SW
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
      // 条件分支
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
      // LUI / AUIPC / JAL / JALR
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
      // RV32A: LR.W / SC.W / AMO*.W (默认开启, 定义 A_DIS 关闭)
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
      // FENCE (f3=000: 顺序核合法 NOP) / FENCE.I (f3=001: 冲刷 I-Cache + BTB + 流水线)
      // ------------------------------------------------------------------
      `OPC_FENCE: begin
        case (funct3)
          3'b000: ;                                     // FENCE (含 FENCE.TSO)
          3'b001: ctrl[`CTRL_SYS_OP] = `SYS_FENCEI;     // Zifencei: FENCE.I
          default: ctrl[`CTRL_ILLEGAL] = 1'b1;
        endcase
      end

      // ------------------------------------------------------------------
      // SYSTEM: ECALL / EBREAK / SRET / MRET / WFI / SFENCE.VMA / Zicsr
      // ------------------------------------------------------------------
      `OPC_SYSTEM: begin
        case (funct3)
          3'b000: begin
            if ((funct7 == 7'b0001001) && (rd == 5'd0)) begin
              // SFENCE.VMA (rs1=vaddr, rs2=asid 均可非零, rd 必须为 0)
              ctrl[`CTRL_SYS_OP] = `SYS_SFENCE;
            end
            else if ((rs1 != 5'd0) || (rd != 5'd0)) begin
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

      default: ctrl[`CTRL_ILLEGAL] = 1'b1;
    endcase
  end

endmodule
