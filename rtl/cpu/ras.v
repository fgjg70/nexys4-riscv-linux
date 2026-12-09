`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : ras.v — 16 项循环返回地址栈 (Circular Return Address Stack)
// 所属层级 : rv32_cpu.v -> u_ras (与 u_btb 协同组成 IF 前端分支预测子系统)
// ----------------------------------------------------------------------------
// 【模块定位与设计动机】
//   - 通用 BTB 只能为每条跳转指令记住 1 个静态目标地址；但函数返回指令 (RET, 即
//     jalr x0, x1, 0) 会被成百上千个不同调用点复用，BTB 在多调用点场景下几乎必然误预测。
//   - 本模块维护一个硬件后进先出 (LIFO) 返回地址栈：当 IF 级 BTB 命中且标记该 PC 为
//     返回指令 (pred_is_ret=1) 且 !empty 时，rv32_cpu.v 自动用本模块输出的栈顶 top
//     覆写 BTB 的静态目标地址，将函数返回预测准确率提升至接近 100%。
//
// 【核心规则: RISC-V Unprivileged Spec Table 2.1 链接寄存器 Push/Pop 语义】
//   RISC-V 规定 x1 (ra) 与 x5 (t0) 为标准链接寄存器 (link register)。由上游 rv32_cpu.v
//   在 EX 级按规范精确译码后驱动 push_en / pop_en：
//     +-----------------------+-----------+----------+----------------------------------+
//     | 指令形式              | push_en   | pop_en   | RAS 硬件动作 (Table 2.1)         |
//     +-----------------------+-----------+----------+----------------------------------+
//     | JAL  rd∈{x1,x5}       |    1      |    0     | 普通函数调用: 压入 PC+4          |
//     | JALR rd∉{x1,x5},      |    0      |    1     | 普通函数返回 (ret): 弹出栈顶     |
//     |      rs1∈{x1,x5}      |           |          |                                  |
//     | JALR rd∈{x1,x5},      |    1      |    0     | 间接调用 (含 rd==rs1): 仅压栈    |
//     |      (rs1∉或rs1==rd)  |           |          |                                  |
//     | JALR rd∈{x1,x5},      |    1      |    1     | 协程切换 (如 jalr x1, x5, 0):    |
//     |      rs1∈{x1,x5},     |           |          | 先弹后压 -> 原地覆写栈顶，指针与 |
//     |      rd != rs1        |           |          | 深度均不变! (空栈时退化为单压)   |
//     +-----------------------+-----------+----------+----------------------------------+
//
// 【核心机制: Overwrite-Oldest 16 项环形栈指针 + 分布式 LUTRAM】
//   1) 16 项分布式 LUTRAM (stk[0:15]): 组合异步直读栈顶 top = stk[tos - 1]，零额外延迟；
//   2) Overwrite-Oldest (覆写最旧帧) 环形指针:
//      - Linux 内核系统调用 + 驱动回调 + 中断嵌套的调用栈深度常超过 16 层。若满栈时
//        停压，深层函数的返回将全部误预测；
//      - 采用 4-bit 模 16 环形写指针 tos (指向下一个空闲写槽位，当前栈顶在 tos - 1)
//        配合饱和有效计数 cnt (0..16)：满栈继续 push 时，tos 自然回绕覆写最旧的栈底
//        帧，cnt 保持 16 不变，确保**最近 16 层活跃函数调用**的返回地址永远精准命中！
//   3) O(1) 冲刷: 遇到 rst 或 flush_all (FENCE.I / SFENCE.VMA / 写 satp) 时仅需单拍清零
//      tos 与 cnt，无需擦除 stk 数组，既省逻辑又保证 Vivado 推断分布式 RAM。
//
// 【ASCII 环形栈指针布局与 4 种 {push_en, pop_en} 行为示意】
//
//     stk[0] ... stk[top_idx]  stk[tos] ... stk[15]
//                    ▲            ▲
//                    │            └── tos (下一次 push 写入槽位，模 DEPTH 自动回绕)
//                    └── top_idx = tos - 1 (当前栈顶 top 异步直出)
//
//     有效深度 cnt ∈ [0..DEPTH]:
//       - 2'b10 (仅 Push): stk[tos]<=push_pc; tos<=tos+1; cnt<DEPTH 时 cnt<=cnt+1 (满时覆写最旧)
//       - 2'b01 (仅 Pop) : 非空时 tos<=tos-1; cnt<=cnt-1 (空时忽略，防下溢)
//       - 2'b11 (同拍P&P): 非空时 stk[top_idx]<=push_pc (原地替换栈顶!); 空时等效单 Push
//       - 2'b00 (保持)   : 无动作
// ============================================================================

module ras #(
  parameter DEPTH = 16                       // 环形栈深度 (必须为 2 的幂以使指针自然模回绕，默认 16 层)
)(
  // ---- 全局时钟、复位与批量冲刷 ----
  input  wire        clk,                    // CPU 主时钟 (100 MHz 上升沿)
  input  wire        rst,                    // 同步高有效复位 (清空指针与有效计数)
  input  wire        flush_all,              // 上下文/指令缓存冲刷 (FENCE.I / SFENCE.VMA / 写 satp)

  // ---- EX 级更新控制口 (由 rv32_cpu.v 按 RISC-V Table 2.1 译码驱动) ----
  input  wire        push_en,                // 压栈使能 (JAL/JALR 且 rd ∈ {x1, x5})
  input  wire [31:0] push_pc,                // 压入的返回地址 (即调用指令的 PC + 4)
  input  wire        pop_en,                 // 弹栈使能 (JALR 且 rs1 ∈ {x1, x5} 且 (rd∉{x1,x5} 或 rd!=rs1))

  // ---- IF 级预测读出口 (0 拍异步组合输出) ----
  output wire [31:0] top,                    // 当前栈顶返回地址 (供 IF 级在 pred_is_ret && !empty 时选用)
  output wire        empty                   // 栈空标志 (cnt==0 时为 1，防止误用无效栈顶覆写 BTB 目标)
);

  // --------------------------------------------------------------------------
  // 位宽推导与饱和上限常量 (默认 DEPTH=16 -> PTR_W=4, CNT_W=5, MAX_CNT=16)
  // --------------------------------------------------------------------------
  localparam PTR_W = $clog2(DEPTH);          // 环形槽位指针位宽 (4-bit: 0..15)
  localparam CNT_W = $clog2(DEPTH + 1);      // 有效元素计数位宽 (5-bit: 0..16，需多 1 位区分满与空)
  localparam [CNT_W-1:0] MAX_CNT = DEPTH;    // 饱和计数上限

  // --------------------------------------------------------------------------
  // 分布式 LUTRAM 栈存储体与控制寄存器
  //   - 16×32-bit 映射到 Artix-7 仅需 16 个 RAM32M/RAMD32 LUT，极省面积；
  //   - tos 指向“下一次压栈位置”，当前栈顶恒为 tos - 1 (利用二进制无符号补码自动回绕)。
  // --------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg [31:0] stk [0:DEPTH-1];
  reg [PTR_W-1:0] tos;                       // 下一次 push 槽位索引，栈顶位于 top_idx = tos - 1
  reg [CNT_W-1:0] cnt;                       // 当前有效帧数 (0..DEPTH)，用于空判定与满饱和
  integer i;

  // --------------------------------------------------------------------------
  // 1) IF 级组合栈顶读出与空栈判定
  //    - 当 tos==0 且非空 (例如满栈刚回绕) 时，无符号减 1 自动回绕到 DEPTH-1 (15)，
  //      恰好指向最后压入的槽位；
  //    - 空栈时 (cnt==0) 由 empty=1 通知上游 rv32_cpu.v 回退到 BTB 静态目标地址。
  // --------------------------------------------------------------------------
  wire [PTR_W-1:0] top_idx = tos - {{(PTR_W-1){1'b0}}, 1'b1};
  assign empty = (cnt == {CNT_W{1'b0}});
  assign top   = stk[top_idx];

  // --------------------------------------------------------------------------
  // 2) 仿真与比特流上电初始值
  // --------------------------------------------------------------------------
  initial begin
    for (i = 0; i < DEPTH; i = i + 1) begin
      stk[i] = 32'd0;
    end
    tos = {PTR_W{1'b0}};
    cnt = {CNT_W{1'b0}};
  end

  // --------------------------------------------------------------------------
  // 3) 环形栈同步更新逻辑 (仅使用同步时钟沿，保证 stk 稳定推断为分布式 LUTRAM)
  //    【为什么不在复位/冲刷时清零 stk 数组】
  //    1) 只要将 tos/cnt 归零，empty 立即置 1，旧数据对外彻底不可见，实现 O(1) 冲刷；
  //    2) 避免对 stk 施加复位赋值，否则 Vivado 无法使用分布式 RAM 原语而展开为 512 个 FF。
  // --------------------------------------------------------------------------
  always @(posedge clk) begin
    if (rst || flush_all) begin
      tos <= {PTR_W{1'b0}};
      cnt <= {CNT_W{1'b0}};
    end
    else begin
      case ({push_en, pop_en})
        2'b11: begin
          // RISC-V Spec Table 2.1 协程切换 (如 jalr x1, x5, 0): 同时 pop 与 push
          //   - 非空时: 等价于先弹再压 -> 直接原地覆写 stk[top_idx]，tos 与 cnt 均保持不变!
          //     (修复简单实现中把 pop 放在 push 前后误减指针/漏写栈顶的经典缺陷)
          //   - 空栈时: 弹栈无效，退化为单次压栈，压入 stk[tos] 并将 cnt 置 1
          if (!empty) begin
            stk[top_idx] <= push_pc;
          end
          else begin
            stk[tos] <= push_pc;
            tos      <= tos + {{(PTR_W-1){1'b0}}, 1'b1};
            cnt      <= {{(CNT_W-1){1'b0}}, 1'b1};
          end
        end
        2'b10: begin
          // 常规函数调用压栈 (Overwrite-Oldest 循环策略):
          //   无论栈是否已满都写入 stk[tos] 并递增 tos (模 DEPTH 自动回绕覆写最旧帧)，
          //   cnt 在达到 MAX_CNT 后饱和不再递增，确保最近 DEPTH 层调用返回永远精确
          stk[tos] <= push_pc;
          tos      <= tos + {{(PTR_W-1){1'b0}}, 1'b1};
          if (cnt != MAX_CNT) cnt <= cnt + {{(CNT_W-1){1'b0}}, 1'b1};
        end
        2'b01: begin
          // 常规函数返回弹栈: 非空时指针回退至 top_idx 且有效深度减 1；空栈时忽略防下溢
          if (!empty) begin
            tos <= top_idx;
            cnt <= cnt - {{(CNT_W-1){1'b0}}, 1'b1};
          end
        end
        default: ;                           // 2'b00: 非调用/非返回指令，保持原状
      endcase
    end
  end

endmodule
