`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : muldiv.v — RV32M 硬件乘除法单元 (共享 33×33 DSP48E1 + 基-2/基-4 除法器)
// 所属层级 : rv32_cpu.v -> EX 执行段 -> u_muldiv (纯 Verilog-2001/2005)
// ----------------------------------------------------------------------------
// 【模块定位与上下游握手契约】
//   - 上游 (rv32_cpu EX 段): 先用 1 拍寄存操作数与操作码 (md_a_r / md_b_r / md_op_r)，
//     将非空乘除法操作码送入 op；当本模块仍在计算时组合输出 busy=1 停顿整条流水线；
//   - 完成握手: 计算完毕的下一拍置位单拍脉冲 done_r=1，使 busy 组合拉低为 0，同拍
//     result 有效供 ex_result 采入 EX/MEM (若同拍遇 lsu_stall，rv32_cpu.v 会将结果
//     暂存至 md_res_hold 并撤回 op 为 ALU_ADD 防止重复启动)。
//
// 【核心微架构与 FPGA 资源/时序优化 (Artix-7 XC7A100T-1 @ 100 MHz)】
//   1) 共享单组 33×33 有符号统一乘法器 (4 块 DSP48E1 替代 8 块!):
//      - 朴素实现往往分别例化 32×32 有符号与 32×32 无符号乘法器 (消耗 8 块 DSP48E1)，
//        且对混合符号指令 MULHSU 还需在乘法器尾部额外串联 32-bit 修正加法器；
//      - 本设计将两操作数各扩展 1 位为 33-bit 有符号补码:
//          * MUL / MULHU : {1'b0,  a} * {1'b0,  b}  (双零扩展 -> 精确 64-bit 无符号积)
//          * MULHSU      : {a[31], a} * {1'b0,  b}  (A 符号扩展 × B 零扩展 -> 零修正加法!)
//          * MULH        : {a[31], a} * {b[31], b}  (双符号扩展 -> 精确 64-bit 有符号积)
//      - 仅需 1 组 33×33 寄存乘法 (Artix-7 精确映射 4×DSP48E1，DSP 用量减半)，固定 1 拍
//        内部计算延迟 (连同上游操作数寄存共 2 拍吞吐)，零尾修正关键路径！
//   2) 双模式可配置迭代除法器 (编译宏 DIV_RADIX4 切换):
//      - 默认模式 (未定义 DIV_RADIX4): 32 步基-2 恢复余数法 (Restoring Radix-2)，
//        每拍左移 1 位做一次 33-bit 试减，逻辑极简、资源占用最低，常规除法 32 拍完成；
//      - 高性能模式 (`define DIV_RADIX4): 4 状态流水化基-4 除法器 (DIV_IDLE -> DIV_PREP
//        -> DIV_RUN(16拍) -> DIV_SIGN)，每拍同时消耗 2 位被除数，迭代拍数减半至 16 拍
//        (总计 1+16+1 = 18 拍)：
//          * DIV_PREP (1 拍): 独立预计算 3 倍除数 dvsr3 = 2*dvsr + dvsr，避免将 b_abs
//            取补码与 3x 加法串在同一拍；
//          * DIV_RUN (16 拍): 并行计算 rem_shift 减 1x/2x/3x 除数的 35-bit 试减结果
//            (35-bit 防除数 >= 2^31 时 34-bit 减法符号位回绕!)，按无借位最高倍选出
//            2-bit 商数字 digit ∈ {3,2,1,0}；
//          * DIV_SIGN (1 拍): 独立完成有符号商/余数补码取反，斩断 rem_s3 -> negate
//            双 32-bit 进位链串联，使除法器时序裕量达 140+ MHz！
//   3) RISC-V Unprivileged Spec §7.2 除法边界条件 (单拍快路，永不触发硬件异常):
//      +----------------------------+-------------------+-------------------+
//      | 特殊边界条件               | DIV / DIVU 商     | REM / REMU 余数   |
//      +----------------------------+-------------------+-------------------+
//      | 除零 (b == 0)              | 32'hFFFF_FFFF(-1) | 被除数 a          |
//      | 有符号溢出 (INT_MIN / -1)  | 32'h8000_0000     | 32'd0             |
//      +----------------------------+-------------------+-------------------+
//      (注: 常规有符号除法采用向零截断，商符号 = a[31]^b[31]，余数符号与被除数 a 同号)
//
// 【ASCII 状态机与周期时序图】
//
//   A) DIV_RADIX4 流水化基-4 状态机 (常规除法 1+16+1=18 拍; 乘法/除零/溢出 1 拍):
//      +----------+   常规除法 (!div_zero && !div_ovf)   +----------+
//      | DIV_IDLE | ───────────────────────────────────► | DIV_PREP | (算 dvsr3=3*dvsr, cnt<=16)
//      +----------+                                      +----------+
//        ▲    │                                               │ 1 拍
//        │    │ 乘法 / div_zero / div_ovf                     ▼
//        │    └─► (1 拍直接置 done_r<=1)                 +----------+
//        │                                               | DIV_RUN  |◄──┐ (cnt=16..2 循环,
//        │ 1 拍 (done_r<=1)                              +----------+───┘  每拍出 2-bit 商)
//      +----------+             cnt == 1                      │
//      | DIV_SIGN | ◄─────────────────────────────────────────┘ (算商/余数补码修正)
//      +----------+
//
//   B) 默认基-2 恢复余数法 (busy_r=0 空闲 / busy_r=1 迭代 32 拍, cnt=32..1, 末拍组合修正)
// ============================================================================

module muldiv #(
  parameter XLEN = 32                        // 架构位宽 (固定 32-bit)
)(
  // ---- 全局时钟、异步复位与异常取消 ----
  input  wire            clk,                // CPU 主时钟 (100 MHz 上升沿)
  input  wire            rst,                // 高有效异步复位
  input  wire            cancel,             // 总线异常取消 (any_bus_fault: 立即中止在途除法 FSM 防止陈旧商污染)

  // ---- EX 段操作码与已寄存操作数 ----
  input  wire [4:0]      op,                 // ALU 操作码 (识别 4 条乘法与 4 条除法/求余)
  input  wire [XLEN-1:0] a,                  // 被乘数 / 被除数 rs1 (已由上游 md_a_r 寄存)
  input  wire [XLEN-1:0] b,                  // 乘数 / 除数 rs2 (已由上游 md_b_r 寄存)

  // ---- 计算结果与多周期停顿反馈 ----
  output reg  [XLEN-1:0] result,             // 最终 32-bit 运算结果 (在 busy=0 拍有效)
  output wire            busy                // 高有效忙标志 (请求首拍即组合拉高，完成拍清零)
);

  // --------------------------------------------------------------------------
  // 1) 统一 33×33 有符号乘法器 (覆盖 MUL / MULH / MULHSU / MULHU, 仅 4×DSP48E1)
  //    - MUL / MULHU : mul_a_signed=0, mul_b_signed=0 (双无符号扩展至 33-bit 正数)
  //    - MULHSU      : mul_a_signed=1, mul_b_signed=0 (A 有符号 × B 无符号)
  //    - MULH        : mul_a_signed=1, mul_b_signed=1 (双有符号扩展)
  //    - 【为什么无异步复位】保持 prod 位于 DSP48E1 内部 P 寄存器，避免破坏 DSP 流水线映射!
  // --------------------------------------------------------------------------
  wire mul_a_signed = (op == `ALU_MULH) || (op == `ALU_MULHSU);
  wire mul_b_signed = (op == `ALU_MULH);
  wire signed [32:0] mul_a_ext = {mul_a_signed ? a[31] : 1'b0, a};
  wire signed [32:0] mul_b_ext = {mul_b_signed ? b[31] : 1'b0, b};

  reg signed [65:0] prod;                    // 33×33 有符号乘积寄存器 (低 32 位给 MUL，[63:32] 给 MULH*)

  always @(posedge clk) begin
    prod <= mul_a_ext * mul_b_ext;
  end

  // --------------------------------------------------------------------------
  // 2) 操作类型译码与除法器内部状态寄存器
  // --------------------------------------------------------------------------
  wire is_mul_op    = (op == `ALU_MUL) || (op == `ALU_MULH) ||
                      (op == `ALU_MULHSU) || (op == `ALU_MULHU);
  wire is_div_op    = (op == `ALU_DIV) || (op == `ALU_DIVU) ||
                      (op == `ALU_REM) || (op == `ALU_REMU);
  wire is_signed_op = (op == `ALU_DIV) || (op == `ALU_REM);   // 1 = 有符号除法/求余
  wire want_rem     = (op == `ALU_REM) || (op == `ALU_REMU);  // 1 = 输出余数, 0 = 输出商

  reg [5:0]  cnt;                            // 剩余迭代步数 (基-4: 16..1; 基-2: 32..1)
  reg [31:0] dvnd, dvsr;                     // 被除数移位寄存器 |a| 与 除数绝对值 |b|
  reg [32:0] rem;                            // 部分余数寄存器 (33-bit 防移入时溢出)
  reg [31:0] quo;                            // 商移位累积寄存器
  reg        q_sign, r_sign;                 // 商符号 (= a_neg^b_neg) 与 余数符号 (= a_neg)
  reg        done_r;                         // 单拍完成标志: 置 1 时本拍拉低 busy 允许 EX 放行
  reg [31:0] div_result;                     // 锁存的最终除法/求余结果
`ifdef DIV_RADIX4
  // Round 6 流水化基-4 状态机: 将 dvsr3 预计算 (DIV_PREP) 与末拍符号修正 (DIV_SIGN) 各自拆为 1 拍，
  // 彻底剪断两条双 32-bit 进位链串联 (b_abs+3x 与 rem_s3+negate)，稳定运行 140+ MHz!
  localparam [1:0] DIV_IDLE = 2'd0,          // 空闲等待新请求 (兼单拍快路处理乘法/除零/溢出)
                   DIV_PREP = 2'd1,          // 预计算 3 倍除数 dvsr3 = 2*dvsr + dvsr
                   DIV_RUN  = 2'd2,          // 16 拍基-4 核心迭代 (每拍出 2-bit 商)
                   DIV_SIGN = 2'd3;          // 独立 1 拍完成商/余数补码符号修正并置 done_r
  reg [1:0]  div_st;
  reg [33:0] dvsr3;                          // 预计算的 3 × |b| (最大 3*(2^32-1) 需 34-bit)
`ifndef SYNTHESIS
  initial $display("[muldiv] DIV_RADIX4 ACTIVE: pipelined radix-4 divider (1+16+1 cycles)");
`endif
`else
  reg        busy_r;                         // 默认基-2 模式运行中标志 (1 = 正在执行 32 拍恢复余数迭代)
`endif

  // --------------------------------------------------------------------------
  // 3) 有符号取绝对值与 RISC-V 除法边界条件预检测
  //    - 注意: 若 a == 32'h8000_0000 (-2^31)，(~a + 1) 仍为 32'h8000_0000，在无符号除法中
  //      恰好代表绝对值 2^31，只要除数不是 -1 (已被 div_ovf 截走)，后续无符号迭代完全精确！
  // --------------------------------------------------------------------------
  wire [31:0] a_abs = (is_signed_op && a[31]) ? (~a + 32'd1) : a;
  wire [31:0] b_abs = (is_signed_op && b[31]) ? (~b + 32'd1) : b;
  wire        a_neg = is_signed_op && a[31];
  wire        b_neg = is_signed_op && b[31];

  wire div_zero = (b == 32'd0);                                                   // 除零特例
  wire div_ovf  = is_signed_op && (a == 32'h8000_0000) && (b == 32'hFFFF_FFFF);   // INT_MIN / -1 溢出特例

  // --------------------------------------------------------------------------
  // 4) 组合迭代核心与符号恢复路径 (按编译宏二选一: DIV_RADIX4 vs 默认基-2)
  // --------------------------------------------------------------------------
`ifdef DIV_RADIX4
  // 基-4 (Radix-4) 单拍核心:
  //   - 每拍从 dvnd 最高 2 位移入部分余数形成 34-bit rem_shift = {rem[31:0], dvnd[31:30]}；
  //   - 并行执行 3 路 35-bit 无符号试减 (1x / 2x / 3x 除数)，使用第 35 位 bit[34] 作为精确借位标志
  //     (若仅用 34-bit，当 dvsr >= 2^31 且 dvsr3 接近 3*2^32 时减法符号位会发生回绕错误!)；
  //   - 优先级编码 ~rem_s3[34] > ~rem_s2[34] > ~rem_s1[34] 唯一确定 2-bit 商数字 digit ∈ {3,2,1,0}；
  //   - rem_final / quo_final 仅在 DIV_SIGN 拍使用，与本拍试减完全被寄存器隔离!
  wire [33:0] rem_shift = {rem[31:0], dvnd[31:30]};
  wire [33:0] dvsr_x2   = {1'b0, dvsr, 1'b0};
  wire [34:0] rem_s1    = {1'b0, rem_shift} - {3'b0, dvsr};
  wire [34:0] rem_s2    = {1'b0, rem_shift} - {1'b0, dvsr_x2};
  wire [34:0] rem_s3    = {1'b0, rem_shift} - {1'b0, dvsr3};
  wire [1:0]  digit     = ~rem_s3[34] ? 2'd3 :
                          ~rem_s2[34] ? 2'd2 :
                          ~rem_s1[34] ? 2'd1 : 2'd0;
  wire [33:0] rem_n     = (digit == 2'd3) ? rem_s3[33:0] :
                          (digit == 2'd2) ? rem_s2[33:0] :
                          (digit == 2'd1) ? rem_s1[33:0] : rem_shift;
  wire [31:0] quo_n     = {quo[29:0], digit};
  wire [31:0] rem_final = r_sign ? (~rem[31:0] + 32'd1) : rem[31:0];
  wire [31:0] quo_final = q_sign ? (~quo       + 32'd1) : quo;
  wire        div_busy  = (div_st != DIV_IDLE);
`else
  // 默认基-2 (Restoring Radix-2) 单拍核心:
  //   - 每拍左移入 dvnd[31] 形成 33-bit rem_shift，试减 {1'b0, dvsr}；
  //   - 若 rem_shift >= dvsr (rem_ge=1) 则接受差值 rem_sub 且商位入 1，否则恢复原 rem_shift 且商位入 0；
  //   - 末拍 (cnt==1) 直接对 rem_n / quo_n 做补码符号恢复写入 div_result。
  wire [32:0] rem_shift = {rem[31:0], dvnd[31]};
  wire [32:0] rem_sub   = rem_shift - {1'b0, dvsr};
  wire        rem_ge    = (rem_shift >= {1'b0, dvsr});
  wire [32:0] rem_n     = rem_ge ? rem_sub : rem_shift;
  wire [31:0] quo_n     = {quo[30:0], rem_ge};
  wire [31:0] rem_final = r_sign ? (~rem_n[31:0] + 32'd1) : rem_n[31:0];
  wire [31:0] quo_final = q_sign ? (~quo_n + 32'd1) : quo_n;
  wire        div_busy  = busy_r;
`endif

  // --------------------------------------------------------------------------
  // 5) 组合忙信号握手逻辑
  //    - 请求到达首拍: div_busy 尚为 0 且 done_r==0，但 is_mul_op/is_div_op 为 1 -> busy 立即拉高；
  //    - 迭代进行期间: div_busy==1 -> 持续保持 busy=1；
  //    - 完成输出拍  : div_busy==0 且 done_r==1 -> busy 准确拉低为 0，上游采走 result！
  // --------------------------------------------------------------------------
  assign busy  = div_busy
              || (is_mul_op && !done_r)
              || (is_div_op && !done_r);

  // --------------------------------------------------------------------------
  // 6) 乘除法控制状态机时序逻辑 (带异步复位)
  //    注意: done_r 每拍默认清零，仅在运算完成的那个上升沿置 1 保持单拍。
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      done_r     <= 1'b0;
      cnt        <= 6'd0;
      dvnd       <= 32'd0;
      dvsr       <= 32'd0;
      rem        <= 33'd0;
      quo        <= 32'd0;
      q_sign     <= 1'b0;
      r_sign     <= 1'b0;
      div_result <= 32'd0;
`ifdef DIV_RADIX4
      div_st     <= DIV_IDLE;
      dvsr3      <= 34'd0;
`else
      busy_r     <= 1'b0;
`endif
    end
    else if (cancel) begin
      // 更老访存在 WB/MEM 爆出总线异常 (any_bus_fault) 时，必须同步复位在途除法 FSM，
      // 防止陷阱处理程序入口紧接着执行新 div/rem 时读回被取消除法的陈旧结果！
      done_r     <= 1'b0;
`ifdef DIV_RADIX4
      div_st     <= DIV_IDLE;
`else
      busy_r     <= 1'b0;
`endif
    end
    else begin
      done_r <= 1'b0;
`ifdef DIV_RADIX4
      // ---- DIV_RADIX4 四状态流水化状态机 ----
      if (div_st == DIV_PREP) begin
        // [状态 DIV_PREP] 预计算 3 倍除数 (2*dvsr + dvsr)，装载 16 拍计数器并进入迭代
        dvsr3  <= {1'b0, dvsr, 1'b0} + {2'b0, dvsr};
        cnt    <= 6'd16;
        div_st <= DIV_RUN;
      end
      else if (div_st == DIV_RUN) begin
        // [状态 DIV_RUN] 每拍消耗 dvnd 高 2 位、更新部分余数与商，计满 16 拍转入符号修正拍
        dvnd <= {dvnd[29:0], 2'b00};
        rem  <= rem_n[32:0];
        quo  <= quo_n;
        cnt  <= cnt - 6'd1;
        if (cnt == 6'd1) begin
          div_st <= DIV_SIGN;
        end
      end
      else if (div_st == DIV_SIGN) begin
        // [状态 DIV_SIGN] 锁存符号修正后的最终商或余数，回到空闲并置位完成脉冲 done_r
        div_result <= want_rem ? rem_final : quo_final;
        div_st     <= DIV_IDLE;
        done_r     <= 1'b1;
      end
      else if (is_mul_op) begin
        // [状态 DIV_IDLE -> 乘法] DSP48E1 本拍已锁存乘积 prod，次拍 done_r=1 即可输出
        if (!done_r) done_r <= 1'b1;
      end
      else if (is_div_op) begin
        // [状态 DIV_IDLE -> 除法] 先拦截 RISC-V 规定的两大边界特例，再启动常规迭代
        if (div_zero) begin
          // 除零快路: DIV/DIVU -> -1 (0xFFFF_FFFF), REM/REMU -> 被除数 a
          div_result <= want_rem ? a : 32'hFFFF_FFFF;
          done_r     <= 1'b1;
        end
        else if (div_ovf) begin
          // 有符号溢出快路 (INT_MIN / -1): DIV -> INT_MIN (0x8000_0000), REM -> 0
          div_result <= want_rem ? 32'd0 : 32'h8000_0000;
          done_r     <= 1'b1;
        end
        else if (!done_r) begin
          // 常规除法: 锁存无符号绝对值与目标符号，转入 DIV_PREP 预计算 3x 除数
          div_st <= DIV_PREP;
          dvnd   <= a_abs;
          dvsr   <= b_abs;
          rem    <= 33'd0;
          quo    <= 32'd0;
          q_sign <= a_neg ^ b_neg;
          r_sign <= a_neg;
        end
      end
`else
      // ---- 默认基-2 (32 拍恢复余数法) 状态机 ----
      if (busy_r) begin
        // [迭代中] 每拍左移 1 位更新部分余数与商；第 32 拍 (cnt==1) 同拍完成符号修正并置 done_r
        dvnd <= {dvnd[30:0], 1'b0};
        rem  <= rem_n;
        quo  <= quo_n;
        cnt  <= cnt - 6'd1;
        if (cnt == 6'd1) begin
          div_result <= want_rem ? rem_final : quo_final;
          busy_r     <= 1'b0;
          done_r     <= 1'b1;
        end
      end
      else if (is_mul_op) begin
        // [空闲 -> 乘法] DSP 同步乘法 1 拍就绪，下拍置位 done_r 放行
        if (!done_r) done_r <= 1'b1;
      end
      else if (is_div_op) begin
        // [空闲 -> 除法] 边界特例单拍快路，常规除法装载 32 步计数器启动迭代
        if (div_zero) begin
          div_result <= want_rem ? a : 32'hFFFF_FFFF;
          done_r     <= 1'b1;
        end
        else if (div_ovf) begin
          div_result <= want_rem ? 32'd0 : 32'h8000_0000;
          done_r     <= 1'b1;
        end
        else if (!done_r) begin
          busy_r <= 1'b1;
          cnt    <= 6'd32;
          dvnd   <= a_abs;
          dvsr   <= b_abs;
          rem    <= 33'd0;
          quo    <= 32'd0;
          q_sign <= a_neg ^ b_neg;
          r_sign <= a_neg;
        end
      end
`endif
    end
  end

  // --------------------------------------------------------------------------
  // 7) 最终结果多路选择 (组合逻辑)
  //    - 乘法指令从 66-bit 乘积寄存器 prod 截取低 32 位 (MUL) 或高 32 位 [63:32] (MULH*)；
  //    - 除法/求余指令直接输出已锁存并完成符号修正的 div_result。
  // --------------------------------------------------------------------------
  always @(*) begin
    if (!is_div_op) begin
      case (op)
        `ALU_MUL:    result = prod[31:0];
        `ALU_MULH,
        `ALU_MULHSU,
        `ALU_MULHU:  result = prod[63:32];
        default:     result = 32'd0;
      endcase
    end
    else begin
      result = div_result;
    end
  end

endmodule
