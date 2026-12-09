`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// hazard_unit.v — 流水线冒险检测、停顿仲裁与 ID 段前递预选单元（纯 Verilog-2001）
// ============================================================================
// 【模块定位】
//   位于 rv32_cpu 的 ID/EX 控制中枢（纯组合逻辑），集中解决三大流水线冒险问题：
//     1) Load-Use 数据冒险（双路径自适应：BRAM L1D 默认 2 拍气泡 vs L0D 快读 1 拍气泡）；
//     2) SYSTEM / 取指异常相对在途访存的精确串行化（id_sys_stall）；
//     3) C-10 ID 段前递预选（fwd_a_pre / fwd_b_pre），提前一拍完成寄存器编号比对，
//        使 EX 段直接由纯触发器 id_ex_fwd_a/b 驱动前递多路器。
//
// ============================================================================
// 【核心机制 1：2 拍 BRAM Load-Use vs 1 拍 L0D 快读气泡时间线对比】
//   传统教材 5 级流水线假设异步 0 拍数据存储器，因此 Load-Use 只需 1 拍气泡；
//   但本处理器面向 Artix-7 100 MHz，L1 D-Cache 使用 1 拍同步读 BRAM：
//     - MEM 拍发出读地址 -> WB 拍 BRAM 才返回数据并由 LSU 做字节提取 -> 若再从 WB
//       组合前递回 EX 会把 BRAM + LSU + ALU 串在单周期内，无法跑 100 MHz！
//     - 因此默认路径让依赖指令在 ID 停等 2 拍，待 Load 进入 WB 拍时借由 regfile
//       内部的 WB->ID 写优先旁路直接取数；
//     - Round 3 引入 L0D 0 拍异步快读口：命中时 (mem_fast_load=1)，Load 在 MEM 拍
//       即完成字节提取并锁存进 mem_wb_load_data FF，WB 拍可从纯触发器直接前递给 EX！
//
//   (A) 默认 BRAM L1D 路径 (mem_fast_load = 0) —— 距离 1 需 2 拍气泡，距离 2 需 1 拍气泡：
//       周期:             T0     T1      T2      T3      T4
//       LW  x1, 0(x2)  :  ID     EX     MEM      WB
//       ADD x3, x1, x4 :         ID*    ID*      ID      EX
//                                ^      ^        ^
//                                |      |        +-- T3: LW 在 WB 写 regfile，触发 WB->ID 旁路
//                                |      +-- T2: load_use_mem_hit && !mem_fast_load -> 第 2 拍气泡
//                                +-- T1: load_use_ex -> 第 1 拍气泡 (注入 id_ex_bubble)
//
//   (B) L0D 0 拍快读命中路径 (mem_fast_load = 1) —— 距离 1 仅 1 拍气泡，距离 2 零气泡！
//       周期:             T0     T1      T2      T3      T4
//       LW  x1, 0(x2)  :  ID     EX     MEM      WB  (T2->T3 锁存 mem_wb_load_data FF)
//       ADD x3, x1, x4 :         ID*     ID      EX  (T3 直接从 mem_wb_load_data 前递!)
//                                ^       ^
//                                |       +-- T2: mem_fast_load=1 -> load_use=0 且 fwd_a_pre=FWD_MEM_WB!
//                                +-- T1: load_use_ex -> 仅 1 拍气泡
//
// ============================================================================
// 【核心机制 2：C-10 ID 段前递预选（把前递比较从 EX 前移到 ID）】
//   若在 EX 段比对 id_ex_rs1/2 与 ex_mem_rd/mem_wb_rd，会增加 EX 关键路径上的比较器延迟。
//   利用“下一拍的管道整体右移一级”这一规律：
//     - 今天的 ID 指令  ---> 明天的 EX 指令
//     - 今天的 EX 指令  ---> 明天的 MEM 指令 (对应 `FWD_EX_MEM`，距离 1)
//     - 今天的 MEM 指令 ---> 明天的 WB 指令  (对应 `FWD_MEM_WB`，距离 2 / L0D 快读)
//   本模块在 ID 段提前比较 if_id_rs1/2 与 id_ex_rd / ex_mem_rd，输出 2-bit fwd_a/b_pre，
//   由顶层寄存为 id_ex_fwd_a/b，EX 段只需极短的 3:1 数据多路器！
//
// ============================================================================
// 【核心机制 3：id_sys_stall 精确串行化（保访存异常精确性）】
//   当 EX 或 MEM 仍有在途访存/AMO 指令未退休时，若 ID 收到 SYSTEM/FENCE 指令
//   (CSR/ECALL/EBREAK/MRET/SRET/WFI/FENCE.I/SFENCE.VMA) 或取指故障，顶层拉高
//   id_sys_stall，经本模块复用气泡注入路径将其暂停在 ID，直到更老的访存全部离开
//   MEM 段。从而确保：若老访存发生总线错误或 Sv32 缺页异常，一定先于年轻的 CSR
//   写/系统调用陷入，100% 满足 RISC-V 精确异常语义。
//
// ============================================================================
// 【核心机制 4：stall_pc_fast 的布尔恒等时序化简（~2.5 ns 净收益）】
//   rv32_cpu 顶层构造取指冻结信号：
//     id_en       = boot_done && ibus_valid;
//     pc_hold_sel = (!id_en || stall_pc_fast) && !pc_flush;
//   若把带 id_en 门控的 pipe_stall (= id_en && X || ...) 直接喂给 pc_hold_sel，
//   会形成 ibus_valid -> id_en -> id_valid -> load_use -> pc_hold_sel 的 4 级串行 LUT！
//   利用基础布尔恒等式：
//     !id_en || (id_en && X)  ===  !id_en || X
//   当 !id_en=1 时左边已恒为 1，根本不需要再用 id_en 去门控 X！
//   （注：当 id_en=1 且取指故障 if_fault/if_pf=1 时，若有在途访存则 id_sys_stall_raw
//   本身为 1，若无在途访存则 load_use_*_raw 必为 0，因此逻辑 100% 等价！）
//   由此 stall_pc_fast 直接用未门控的 raw 比较结果，彻底脱离 ibus_valid 关键路径！
// ============================================================================

module hazard_unit (
  // EX 段在途指令信息（用于距离 1 Load-Use 判定与前递预选）
  input  wire       id_ex_mem_read,    // EX 段指令为 Load 或 AMO（已剔除 redir_kill）
  input  wire       id_ex_reg_write,   // EX 段指令写通用寄存器（已剔除 redir_kill）
  input  wire [4:0] id_ex_rd,          // EX 段目的寄存器编号 rd

  // MEM 段在途指令信息（用于距离 2 BRAM Load-Use 判定与前递预选）
  input  wire       ex_mem_reg_write,  // MEM 段指令写通用寄存器
  input  wire       ex_mem_mem_read,   // MEM 段指令为 Load 或 AMO
  input  wire       mem_fast_load,     // 1=MEM 段 Load 命中 L0D 0 拍快读，免第 2 拍气泡
  input  wire [4:0] ex_mem_rd,         // MEM 段目的寄存器编号 rd

  // ID 段当前译码指令源寄存器与有效标志
  input  wire [4:0] if_id_rs1,         // ID 段原始 rs1 编号 (if_instr[19:15])
  input  wire [4:0] if_id_rs2,         // ID 段原始 rs2 编号 (if_instr[24:20])
  input  wire       id_valid,          // ID 段指令有效且无取指异常 (id_en && !if_fault && !if_pf)

  // 后端停顿、系统串行化与重定向输入
  input  wire       lsu_stall,         // LSU / D-Cache 缺失 / 非对齐拆分 / AMO 停顿
  input  wire       ex_busy,           // EX 多拍执行忙 (MulDiv / WFI / FENCE.I / SFENCE.VMA)
  input  wire       id_sys_stall,      // 经 id_en 门控的 SYSTEM/取指异常串行化停顿
  input  wire       id_sys_stall_raw,  // 未经 id_en 门控的原始串行化停顿（专供 stall_pc_fast）
  input  wire       redirect_raw,      // EX 段未门控的分支预测失误重定向请求

  // 前递预选输出（随 ID/EX 寄存一拍后驱动 EX 段前递 MUX）
  output reg  [1:0] fwd_a_pre,         // EX 段操作数 A 前递选择 (FWD_REG / FWD_EX_MEM / FWD_MEM_WB)
  output reg  [1:0] fwd_b_pre,         // EX 段操作数 B 前递选择 (FWD_REG / FWD_EX_MEM / FWD_MEM_WB)

  // 流水线停顿、气泡、后端冻结与重定向仲裁输出
  output wire       pipe_stall,        // 全流水线前端停顿标志（供调试观测与异常哨兵）
  output wire       stall_pc_fast,     // 去除了 id_en 串联的快速 PC/IBUS 停顿信号
  output wire       id_ex_bubble,      // 向 ID/EX 注入空泡请求（已交 id_ex_reg 内部 !stall 门控）
  output wire       hold_mem,          // 后端统一冻结信号 (lsu_stall || ex_busy)，驱动三级流水寄存器 stall
  output wire       redirect           // 经停顿安全门控后的分支误预测重定向脉冲
);

  // --------------------------------------------------------------------------
  // 一、Load-Use 冒险检测（拆出未门控 raw 比较项，既服务 stall_pc_fast 又缩短关键路径）
  //   - 默认 BRAM L1D 路径 (mem_fast_load=0): 2 拍气泡 (load_use_ex + load_use_mem);
  //   - Round 3 L0D 0 拍快路径命中 (mem_fast_load=1): MEM 拍即完成字节提取并锁存进
  //     mem_wb_load_data FF，WB 拍直通前递给 EX -> 距离 1 仅 1 拍气泡，距离 2 零气泡!
  // --------------------------------------------------------------------------
  wire ex_ld_vld        = id_ex_mem_read && (id_ex_rd != 5'd0);
  wire load_use_ex_raw  = (ex_ld_vld && (id_ex_rd == if_id_rs1)) ||
                          (ex_ld_vld && (id_ex_rd == if_id_rs2));
  wire mem_ld_vld       = ex_mem_mem_read && ex_mem_reg_write && (ex_mem_rd != 5'd0);
  wire load_use_mem_cmp = (mem_ld_vld && (ex_mem_rd == if_id_rs1)) ||
                          (mem_ld_vld && (ex_mem_rd == if_id_rs2));
  // 末级由 id_valid 门控，避免 ibus_valid 先串入寄存器编号比较器
  wire load_use_ex      = id_valid && load_use_ex_raw;
  wire load_use_mem_hit = id_valid && load_use_mem_cmp;
  // L0D 快读命中 (mem_fast_load=1) 时屏蔽第 2 拍 load_use_mem_hit 停顿
  wire load_use         = load_use_ex || (load_use_mem_hit && !mem_fast_load);

  // --------------------------------------------------------------------------
  // 二、前端停顿、气泡注入、后端冻结与重定向仲裁
  // --------------------------------------------------------------------------
  // id_sys_stall: 在 ID 段暂停 SYSTEM/异常指令直到在途访存离开 EX/MEM，
  // 复用气泡注入路径，既保证 WB 访存异常精确性又避免任何前递陈旧问题。
  wire id_stall = load_use || id_sys_stall;

  // 时序恒等化简: pc_hold_sel 外部已含 !id_en (!boot_done || !ibus_valid)，
  // 由布尔恒等式 !id_en || (id_en && X) == !id_en || X，stall_pc_fast 彻底绕过
  // ibus_valid -> id_en -> id_valid -> load_use_ex 4 级串行 LUT (~2.5 ns 净收益!)
  assign stall_pc_fast = load_use_ex_raw || (load_use_mem_cmp && !mem_fast_load) ||
                         id_sys_stall_raw || lsu_stall || ex_busy;
  assign pipe_stall    = load_use || id_sys_stall || lsu_stall || ex_busy;
  // Round 6: id_ex_reg 已在 !hold_mem 分支内评估 bubble，此处直接输出 id_stall 省 1 级 LUT
  assign id_ex_bubble  = id_stall;
  // 后端（ID/EX、EX/MEM、MEM/WB）仅因 LSU 或 EX 多拍单元忙而整体冻结
  assign hold_mem     = lsu_stall || ex_busy;
  // 后端停顿或 EX 存在 Load 气泡竞争期间抑制分支重定向，待停顿解除后再稳定提交
  assign redirect     = redirect_raw && !(lsu_stall || ex_busy || load_use_ex);

  // --------------------------------------------------------------------------
  // 三、ID 段前递预选 (C-10)：随 ID/EX 打一拍进入 EX 驱动 3:1 前递多路器
  //     - pre_ex_*: 对应下一拍从 EX/MEM 前递（仅允许非 Load/AMO 指令，Load 已停顿）
  //     - pre_wb_*: 对应下一拍从 MEM/WB 前递（允许普通指令 + L0D 快读命中 Load）
  //     - 优先级：pre_ex > pre_wb > FWD_REG（当 EX 与 MEM 写同一寄存器时，较新的 EX 胜出）
  // --------------------------------------------------------------------------
  reg pre_ex_a, pre_wb_a, pre_ex_b, pre_wb_b;
  always @(*) begin
    pre_ex_a = id_ex_reg_write && !id_ex_mem_read &&
               (id_ex_rd != 5'd0) && (id_ex_rd == if_id_rs1);
    pre_wb_a = ex_mem_reg_write && (!ex_mem_mem_read || mem_fast_load) &&
               (ex_mem_rd != 5'd0) && (ex_mem_rd == if_id_rs1);
    pre_ex_b = id_ex_reg_write && !id_ex_mem_read &&
               (id_ex_rd != 5'd0) && (id_ex_rd == if_id_rs2);
    pre_wb_b = ex_mem_reg_write && (!ex_mem_mem_read || mem_fast_load) &&
               (ex_mem_rd != 5'd0) && (ex_mem_rd == if_id_rs2);

    fwd_a_pre = pre_ex_a ? `FWD_EX_MEM : (pre_wb_a ? `FWD_MEM_WB : `FWD_REG);
    fwd_b_pre = pre_ex_b ? `FWD_EX_MEM : (pre_wb_b ? `FWD_MEM_WB : `FWD_REG);
  end

endmodule
