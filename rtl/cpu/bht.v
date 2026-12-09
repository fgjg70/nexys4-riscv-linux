`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : bht.v — 8,192 项单块 RAMB18E1 同步 Bimodal 方向预测表 (PHT)
// 所属层级 : rv32_cpu.v -> u_btb -> u_bht (纯 Verilog-2001/2005)
// ----------------------------------------------------------------------------
// 【模块定位与上下游连接】
//   - 被 btb.v 例化为 u_bht，专门负责条件分支 (BEQ/BNE/BLT/BGE/BLTU/BGEU) 的
//     跳转方向预测 (Taken / Not-Taken)；
//   - 上游 (rv32_cpu IF 级) : 提前 1 拍提供 pred_pc_next 与 pred_en (= rst || !pc_hold_sel)；
//   - 下游 (btb & id_ex_reg): 输出 2-bit 饱和计数器 pred_ctr，其最高位 pred_ctr[1]
//     直接决定条件分支预测方向；完整 2-bit pred_ctr 同时随指令经 id_ex_reg 透传
//     至 EX 级作为 upd_old_ctr 回传更新。
//
// 【核心微架构与设计动机 (Artix-7 XC7A100T-1 @ 100 MHz)】
//   1) 单块 RAMB18E1 精准映射 (8,192 × 2-bit = 16,384 bit):
//      - 恰好填满 Artix-7 的半块 BRAM Tile (1 块 RAMB18E1 简单双口 SDP: 1 同步读 + 1 同步写)，
//        容量较传统 512 项分布式表扩大 16 倍，大幅减少 Linux 内核/用户态热循环之间的
//        PHT 别名干扰，同时彻底释放紧缺的分布式 LUTRAM 与 Slice 布线资源。
//   2) 为什么必须用 pc_next 提前 1 拍同步预读 (pred_en = rst || !pc_hold_sel)?
//      - BRAM 是同步读存储器 (给地址后下一拍上升沿才出数据)，无法像 LUTRAM 那样用
//        当前拍 pc 组合读出。本设计巧妙地把 BRAM 1 拍读延迟与 PC 寄存器更新完全重合：
//        * 正常推进 (pc_hold_sel=0 -> pred_en=1): 第 N 拍上升沿同步完成
//          pc <= pc_next 与 pred_ctr <= mem[pc_next[14:2]]，第 N+1 拍 pred_ctr
//          与新 pc 天然同拍严格对齐；
//        * 流水停顿 (pc_hold_sel=1 且 !rst -> pred_en=0): 关断 BRAM 读使能，锁存
//          上一拍的 pred_ctr 不变，与被冻结的 pc 保持一致；
//        * 复位阶段 (rst=1 -> pred_en=1, pred_pc_next=RESET_PC): 预加载首条指令的
//          计数器，使复位释放首拍零气泡；
//        * Round 6C 时序红利：当 !rst && pred_en==1 时 pc_hold_sel 恒为 0，故
//          上游 rv32_cpu.v 直接将 pc_adv 喂给 pred_pc_next，彻底斩断
//          icache -> hazard -> pc_hold_sel -> RAMB18E1/ADDR 的 11 级组合环路；
//          同时 ~2.45 ns 的 BRAM 输出完全藏在分布式 BTB 31-bit Tag 比较 (~3.5 ns) 之下！
//   3) 为什么必须把 pred_ctr 随指令沿流水线透传到 EX 段 (upd_old_ctr)?
//      - 传统读-改-写更新需要再开一个读口 (破坏简单双口 RAMB18E1 形态) 或在 EX 拍临时
//        回读 PHT；一旦分支指令在停顿期间被同索引的其他指令修改或遇到写读同拍冲突，
//        就会读到被污染的旧计数。
//      - 将取指时刻的 pred_ctr 随指令打拍带到 EX 段作为 upd_old_ctr，写口只需对
//        upd_old_ctr 做纯组合饱和加减后单口写入 mem[wr_idx]，既保住单块 RAMB18E1
//        简单双口结构，又从根源上杜绝流水线停顿造成的 2-bit 计数器状态污染。
//
// 【ASCII 拍级对齐与 2-bit 饱和计数器状态机】
//
//   时钟拍对齐示意 (正常前进 vs 停顿):
//     Cycle N   : pred_pc_next = PC_A, pred_en = 1  ──► 上升沿锁存 pc<=PC_A, pred_ctr<=mem[PC_A]
//     Cycle N+1 : pc = PC_A, pred_ctr = mem[PC_A]   (恰与 BTB 组合读 pred_pc=PC_A 对齐!)
//                 若遇停顿 pc_hold_sel=1 -> pred_en=0 ──► 上升沿 pc 与 pred_ctr 双双保持 PC_A
//
//   2-bit 饱和计数器状态转移 (上电初始化为 2'b01 弱不跳，pred_ctr[1] 即预测方向):
//            Taken              Taken              Taken
//     +----+  ───►  +----+       ───►  +----+       ───►  +----+
//     | 00 |        | 01 |             | 10 |             | 11 |
//     |强不|  ◄───  |弱不|       ◄───  |弱跳|       ◄───  |强跳|
//     +----+  NT    +----+       NT    +----+       NT    +----+
//     ▲   │                                               │   ▲
//     └─NT┘ (00 饱和不回绕)                  (11 饱和不回绕) └─Taken┘
//     [预测: 不跳 (bit1=0)]                 [预测: 跳转 (bit1=1)]
// ============================================================================

module bht #(
  parameter IDX_BITS = 13                    // PHT 索引位宽: 2^13 = 8,192 项 × 2-bit = 16 Kb (单块 RAMB18E1)
)(
  // ---- 全局时钟与复位 ----
  input  wire        clk,                    // CPU 主时钟 (100 MHz 上升沿)
  input  wire        rst,                    // 高有效复位 (用于门控写口，防止复位期间误写 BRAM)

  // ---- 同步预读口 (pc_next 提前一拍寻址，pred_en = rst || !pc_hold_sel 保持与 pc 严格对齐) ----
  input  wire        pred_en,                // BRAM 读使能 (停顿期拉低以锁定 pred_ctr 输出)
  input  wire [31:0] pred_pc_next,           // 下一拍进入 IF 级的 PC (复位时为 RESET_PC，常态为 pc_adv)
  output reg  [1:0]  pred_ctr,               // 与当前 IF 级 pc 对齐的 2-bit 饱和计数器输出

  // ---- EX 段同步更新口 (仅条件分支写回，使用随指令流转的 upd_old_ctr 杜绝停顿污染) ----
  input  wire        upd_en,                 // EX 级控制流更新使能
  input  wire [31:0] upd_pc,                 // EX 级条件分支指令自身 PC
  input  wire        upd_taken,              // EX 级实际跳转方向 (1=饱和加1, 0=饱和减1)
  input  wire        upd_is_cond,            // 1=条件分支 (JAL/JALR 无条件跳转不污染方向表)
  input  wire [1:0]  upd_old_ctr             // 取指时由本模块读出并经 id_ex_reg 透传至今的旧计数值
);

  // --------------------------------------------------------------------------
  // 存储阵列与地址切片
  //   - (* ram_style = "block" *) 强制 Vivado 推断为 Block RAM (RAMB18E1)；
  //   - 跳过恒零的指令对齐低 2 位 PC[1:0]，直接用 PC[14:2] 索引 8,192 项。
  // --------------------------------------------------------------------------
  localparam N = (1 << IDX_BITS);

  (* ram_style = "block" *) reg [1:0] mem [0:N-1];

  wire [IDX_BITS-1:0] rd_idx = pred_pc_next[IDX_BITS+1:2]; // 提前 1 拍的预读索引
  wire [IDX_BITS-1:0] wr_idx = upd_pc[IDX_BITS+1:2];       // EX 级更新写索引

  // --------------------------------------------------------------------------
  // 2-bit 饱和计数器次态计算 (组合逻辑，基于透传的 upd_old_ctr，无需回读 BRAM)
  //   - upd_taken=1: 00->01, 01->10, 10->11, 11->11 (上限饱和)
  //   - upd_taken=0: 11->10, 10->01, 01->00, 00->00 (下限饱和)
  // --------------------------------------------------------------------------
  wire [1:0] ctr_new = upd_taken
                       ? ((upd_old_ctr == 2'b11) ? 2'b11 : (upd_old_ctr + 2'b01))
                       : ((upd_old_ctr == 2'b00) ? 2'b00 : (upd_old_ctr - 2'b01));

  // --------------------------------------------------------------------------
  // 上电/比特流初始化: 全表置为 2'b01 (弱不跳 Weakly Not-Taken)
  //   【为什么选 2'b01 而非 2'b00】仅需 1 次实际跳转即可翻转为 2'b10 (弱跳转)，
  //   让循环体在首次迭代后立刻开始命中，冷启动预热速度比 2'b00 快一倍。
  // --------------------------------------------------------------------------
  integer i;
  initial begin
    pred_ctr = 2'b01;
    for (i = 0; i < N; i = i + 1) begin
      mem[i] = 2'b01;
    end
  end

  // --------------------------------------------------------------------------
  // 简单双口 Block RAM (RAMB18E1) 同步读写块
  //   【为什么必须无异步复位】
  //   1) Xilinx 7 系列 RAMB18E1 硬核不支持异步清零整个存储阵列；
  //   2) 也不应对 pred_ctr 增加异步复位分支，否则综合器会将 pred_ctr 拆出 BRAM
  //      原语内部输出寄存器或降级为 LUTRAM；
  //   3) 复位期间通过 !rst 屏蔽写口、通过外部 pred_en=1 预读 RESET_PC 即可安全复位。
  //   注意：此处不强行在 BRAM 写读同址时做前递，极罕见的“EX 写与下拍 IF 预读撞同址”
  //   仅相当于慢 1 拍看到新计数，零功能风险且完全不拖累 100 MHz 时序。
  // --------------------------------------------------------------------------
  always @(posedge clk) begin
    if (!rst && upd_en && upd_is_cond) begin
      mem[wr_idx] <= ctr_new;
    end
    if (pred_en) begin
      pred_ctr <= mem[rd_idx];
    end
  end

endmodule
