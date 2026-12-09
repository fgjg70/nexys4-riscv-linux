`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// pc.v — 程序计数器与顺序自增单元（纯 Verilog-2001）
// ============================================================================
// 【模块定位】
//   位于 rv32_cpu 取指 (IF) 段最前端，保存当前正在译码/即将推进的指令地址 pc，
//   并同步输出顺序下一指令地址 pc_plus4 (= pc + 4)。
//
// 【更新优先级（由高到低，严格与 rv32_cpu 顶层 pc_next/pc_adv 保持 100% 同构）】
//   1. rst    (最高，异步高有效) : pc <= RESET_PC
//      - 裸机 core.v 传入 32'h8000_0000；
//      - Linux SoC rv32_soc.v 传入 32'h0000_1000（片上 BootROM 入口）。
//   2. flush  (同步冲刷重定向)   : pc <= flush_pc
//      - 由顶层 pc_flush (= trap_redir || br_redir_r) 驱动，涵盖异常陷入、MRET/SRET、
//        FENCE.I / SFENCE.VMA / 写 satp 串行化以及 EX 段寄存后的分支误预测纠正；
//      - 注意 flush 优先级高于 stall，确保停顿期间一旦发生精确陷阱或重定向能立即抢占跳转！
//   3. stall  (同步冻结保持)     : 当 stall == 1 且 flush == 0 时，pc 保持原值不变
//      - 由顶层 pc_hold_sel = (!boot_done || !ibus_valid || stall_pc_fast) && !pc_flush 驱动。
//   4. pc_src (分支预测跳转)     : 当 !flush && !stall 时：
//      - pc_src == 1 -> pc <= pc_target（来自 BTB/RAS 的分支预测目标）；
//      - pc_src == 0 -> pc <= pc_plus4 （默认顺序取指 pc + 4）。
//
// 【如何提前 1 拍喂给同步 I-Cache 与 BHT (RAMB18E1)？】
//   Artix-7 片上 BRAM (imem / I-Cache / BHT) 均为 1 拍同步读，无法等本拍上升沿更新
//   pc 后再去查表。因此 rv32_cpu 在外部镜像构造与本模块完全等价的组合下一拍地址：
//     pc_seq_pred = pc_src   ? pc_target   : pc_plus4;
//     pc_adv      = pc_flush ? pc_flush_pc : pc_seq_pred;
//     pc_next     = stall    ? pc          : pc_adv;
//
//        周期 N (组合预取)                   周期 N+1 (上升沿同步对齐)
//     +-------------------------+         +-------------------------------+
//     | pc_adv -> ibus_addr     | ==clk=> | ibus_rdata (对应新 pc 的指令) |
//     | pc_adv -> BHT pred_addr | ==clk=> | pred_taken / pred_ctr         |
//     | u_pc 锁存下一地址       | ==clk=> | pc (与指令、预测结果逐拍对齐) |
//     +-------------------------+         +-------------------------------+
//
//   当停顿时 (ibus_hold=1 / bht_pred_en=0)，I-Cache 与 BHT 冻结上一拍输出，
//   u_pc 也因 stall=1 冻结，三者始终严格锁步！
//
// 【100 MHz 时序优化说明】
//   output reg pc 标记 `(* max_fanout = 24 *)`：pc 同时驱动 pc_plus4 加法器、BTB
//   标签比对、id_ex_reg、ibus_addr 选择与调试口；限制最大扇出促使 Vivado 复制
//   触发器，缩短高扇出布线延迟。
// ============================================================================

module pc #(
  parameter              XLEN     = 32,            // 地址位宽 (RV32 = 32)
  parameter [XLEN-1:0]   RESET_PC = 32'h0000_0000  // 复位初始 PC（由例化方覆写为入口地址）
)(
  input  wire            clk,        // 系统主时钟 (100 MHz)
  input  wire            rst,        // 异步高有效复位

  // 流水线停顿与重定向控制（优先级：rst > flush > stall > pc_src）
  input  wire            stall,      // 高有效停顿：冻结 pc（顶层接 pc_hold_sel）
  input  wire            flush,      // 高有效重定向：强制装入 flush_pc（顶层接 pc_flush）
  input  wire [XLEN-1:0] flush_pc,   // 重定向目标地址（陷阱向量 / xRET / 分支纠正目标）

  // 正常推进时的分支预测选择
  input  wire            pc_src,     // 1=采纳分支预测目标 pc_target，0=顺序取 pc_plus4
  input  wire [XLEN-1:0] pc_target,  // BTB / RAS 预测的跳转目标地址

  // 当前指令地址与顺序下一地址输出
  (* max_fanout = 24 *) output reg  [XLEN-1:0] pc,  // 当前 PC 寄存器（限扇出辅助 100 MHz 收敛）
  output wire [XLEN-1:0] pc_plus4                   // 组合输出 pc + 4（固定 4 字节指令步长）
);

  // 使用参数化零扩展常量 4，避免不同 XLEN 下产生位宽不匹配告警
  assign pc_plus4 = pc + {{(XLEN-3){1'b0}}, 3'd4};

  // --------------------------------------------------------------------------
  // PC 主寄存器更新逻辑：严格按 rst > flush > !stall (pc_src ? target : pc+4) 仲裁
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      pc <= RESET_PC;
    end
    else if (flush) begin
      // 陷阱、返回或误预测重定向：无条件覆盖，压制任何并发 stall 或预测
      pc <= flush_pc;
    end
    else if (!stall) begin
      // 流水线推进：优先采纳分支预测目标，否则顺序前进 4 字节
      pc <= pc_src ? pc_target : pc_plus4;
    end
  end

endmodule
