`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// id_ex_reg.v — ID/EX 级间流水寄存器（控制段/数据段 CE 拆分，纯 Verilog-2001）
// ============================================================================
// 【模块定位】
//   位于 rv32_cpu 的译码段 (ID) 与执行段 (EX) 之间，锁存指令控制束、有效性、
//   取指异常标志、原始指令字、PC/PC+4、寄存器源操作数、立即数、寄存器编号以及
//   分支预测元数据。
//   注：EX 段前递预选信号 id_ex_fwd_a/b 与 C-14 JALR 预减值 id_ex_jr_p 在
//   rv32_cpu 顶层与本模块同拍受 !hold_mem 锁存。
//
// 【控制优先级与工作语义（严格按代码执行顺序）】
//   1. rst    (异步高有效) : 清零全部控制段与数据段（pred_ctr 复位为 2'b01 弱不跳）；
//   2. flush  (同步冲刷)   : 接顶层 id_ex_flush (= trap_redir || br_redir_r)，
//                            优先级高于 stall！即使此时 hold_mem=1，一旦发生精确陷阱
//                            或分支误预测重定向，也必须立即将控制段清为安全 NOP；
//   3. stall  (同步冻结)   : 接顶层 hold_mem (= lsu_stall || ex_busy)，优先级高于
//                            bubble！当 EX/MEM 因访存缺失、乘除、WFI 或屏障停顿时，
//                            必须完整保留 EX 段当前指令，绝不能被 ID 段的气泡覆盖；
//   4. bubble (注入气泡)   : 仅在 !flush && !stall 时生效，接顶层 id_ex_bubble
//                            (= load_use || id_sys_stall)。此时 IF/ID 暂停，本模块向
//                            EX 段注入一条空泡（ctrl=CTRL_NOP, valid=0, rd_addr=0）；
//   5. 正常推进            : !flush && !stall && !bubble 时，锁存 ID 段全部输入。
//
// 【为什么将“控制段 CE”与“数据通路段 CE”拆成两个 always 块？（100 MHz 关键路径优化）】
//   若把全部 302 位触发器塞进同一个带 flush/bubble 的 always 块，综合后会产生两大灾难：
//     - 灾难 1（关键路径爆炸）：bubble 来自 hazard_unit（依赖 icache -> if_instr ->
//       load_use 10 级组合链），若 bubble 扇出到全部 302 个触发器的 CE/SR/D 端，
//       布线延迟将彻底毁掉 100 MHz 时序；
//     - 灾难 2（LUT 浪费）：数据段 236 位触发器白白多出约 ~220 个清零/气泡选择 LUT。
//
//   因此 Round 6 采用“控制段 (66 FF) / 数据段 (236 FF) 分离门控”架构：
//
//        flush (id_ex_flush) --------+
//        stall (hold_mem) -----------+---> [控制段 66 FF]  CE 仅 = flush || !stall
//        bubble (id_ex_bubble) ------+     (ctrl/valid/if_fault/if_pf/rd_addr/pred_taken)
//                                          清零后 ctrl=CTRL_NOP、valid=0、rd_addr=0
//
//        stall (hold_mem) --(!stall)--> dp_en (max_fanout=64) ---> [数据段 236 FF]
//                                          (instr/pc/pc_plus4/rs1/rs2/imm/rs1_addr/
//                                           rs2_addr/pred_target/pred_ctr)
//                                          无 flush、无 bubble！气泡/冲刷期数据不被消费
//
//   【安全性证明】
//     无论 flush 还是 bubble 生效，控制段都同步把 ctrl 置为 CTRL_NOP（写使能/访存/
//     分支/系统操作/原子使能全 0）、valid 置 0、if_fault/if_pf 置 0、rd_addr 置 0、
//     pred_taken 置 0。EX 段对该空泡不产生任何寄存器写、访存、前递、分支或陷阱副作用，
//     因此数据段保持任意旧值或锁存新值完全不影响体系结构正确性！
//     此外，对 dp_en 施加 `(* max_fanout = 64 *)` 促使 Vivado 将 236 FF 的 CE 拆成
//     ~4 份复制网络，进一步压低 Artix-7 布线延迟。
// ============================================================================

module id_ex_reg (
  // 时钟、复位与流水线控制
  input  wire                clk,             // 系统主时钟 (100 MHz)
  input  wire                rst,             // 异步高有效复位
  input  wire                flush,           // 高有效同步冲刷（接 id_ex_flush，优先级高于 stall）
  input  wire                stall,           // 高有效后端冻结（接 hold_mem，优先级高于 bubble）
  input  wire                bubble,          // 高有效气泡注入（接 id_ex_bubble，仅 !stall 时生效）

  // ID 段输入：有效性、取指异常与原始指令字
  input  wire                valid_in,        // 指令有效标志（接 id_en = boot_done && ibus_valid）
  input  wire                if_fault_in,     // 取指总线访问异常标志（传递至 EX 统一仲裁）
  input  wire                if_pf_in,        // Sv32 取指缺页异常标志（传递至 EX 统一仲裁）
  input  wire [31:0]         instr_in,        // 原始 32-bit 指令字（非法指令陷入时写入 mtval/stval）

  // ID 段输入：控制束与数据通路操作数
  input  wire [`CTRL_W-1:0]  ctrl_in,         // 57-bit 打包控制束
  input  wire [31:0]         pc_in,           // 当前指令 PC
  input  wire [31:0]         pc_plus4_in,     // 当前指令 PC + 4（JAL/JALR 链接地址与顺序恢复）
  input  wire [31:0]         rs1_data_in,     // 寄存器堆读出的 rs1 值（已含 WB->ID 旁路）
  input  wire [31:0]         rs2_data_in,     // 寄存器堆读出的 rs2 值（已含 WB->ID 旁路）
  input  wire [31:0]         imm_in,          // imm_gen 生成的 32-bit 立即数
  input  wire [4:0]          rs1_addr_in,     // rs1 编号（用于 CSR 写意图判断与 RAS 识别）
  input  wire [4:0]          rs2_addr_in,     // rs2 编号
  input  wire [4:0]          rd_addr_in,      // 目的寄存器 rd 编号

  // ID 段输入：分支预测快照（供 EX 段核对预测命中并更新 BTB/BHT）
  input  wire                pred_taken_in,   // IF 段预测是否跳转
  input  wire [31:0]         pred_target_in,  // IF 段预测跳转目标（BTB 或 RAS 栈顶）
  input  wire [1:0]          pred_ctr_in,     // IF 段读出的 2-bit 饱和计数器旧值（用于无读修改写更新）

  // EX 段输出：锁存后的控制束、有效/异常标志与数据通路信号
  output reg  [`CTRL_W-1:0]  ctrl,
  output reg                 valid,
  output reg                 if_fault,
  output reg                 if_pf,
  output reg  [31:0]         instr,
  output reg  [31:0]         pc,
  output reg  [31:0]         pc_plus4,
  output reg  [31:0]         rs1_data,
  output reg  [31:0]         rs2_data,
  output reg  [31:0]         imm,
  output reg  [4:0]          rs1_addr,
  output reg  [4:0]          rs2_addr,
  output reg  [4:0]          rd_addr,
  output reg                 pred_taken,
  output reg  [31:0]         pred_target,
  output reg  [1:0]          pred_ctr
);

  // --------------------------------------------------------------------------
  // 一、控制段寄存器（66 bit：ctrl[56:0] + valid + if_fault + if_pf + rd_addr[4:0] + pred_taken）
  //     Round 6 关键路径优化：
  //       - 显式拆出 flush 与 !stall，使触发器 CE 仅取决于 flush || !hold_mem；
  //       - bubble 位于 !stall 分支内部，彻底斩断 icache -> if_instr -> hazard_unit
  //         -> load_use -> pipe_stall -> CE 10 级关键路径；
  //       - rd_addr 归入控制段，确保空泡的 rd_addr=0 不会误触发后续指令的冒险/前递匹配；
  //       - pred_taken 归入控制段，确保空泡在 EX 段永远视为 pred_taken=0 且 PC_NEXT，
  //         不会误触发分支预测纠正 (redirect_raw)。
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ctrl       <= `CTRL_NOP;
      valid      <= 1'b0;
      if_fault   <= 1'b0;
      if_pf      <= 1'b0;
      rd_addr    <= 5'd0;
      pred_taken <= 1'b0;
    end
    else if (flush) begin
      // 同步冲刷（最高同步优先级，压制 stall）：立即转为无副作用气泡
      ctrl       <= `CTRL_NOP;
      valid      <= 1'b0;
      if_fault   <= 1'b0;
      if_pf      <= 1'b0;
      rd_addr    <= 5'd0;
      pred_taken <= 1'b0;
    end
    else if (!stall) begin
      // 后端未冻结：若 ID 段请求注入气泡则清零控制段，否则正常锁存新指令
      if (bubble) begin
        ctrl       <= `CTRL_NOP;
        valid      <= 1'b0;
        if_fault   <= 1'b0;
        if_pf      <= 1'b0;
        rd_addr    <= 5'd0;
        pred_taken <= 1'b0;
      end
      else begin
        ctrl       <= ctrl_in;
        valid      <= valid_in;
        if_fault   <= if_fault_in;
        if_pf      <= if_pf_in;
        rd_addr    <= rd_addr_in;
        pred_taken <= pred_taken_in;
      end
    end
  end

  // --------------------------------------------------------------------------
  // 二、数据通路段寄存器（236 bit：仅受 !hold_mem 门控，彻底脱离 flush/bubble）
  //     - 气泡或冲刷期间控制段已置 ctrl=CTRL_NOP / valid=0，EX 不会消费此处数据；
  //     - 省去 ~220 个多路/清零 LUT，彻底摆脱 load_use/pipe_stall 关键路径；
  //     - `(* max_fanout = 64 *)` 令 Vivado 自动复制 dp_en 网络，压缩 CE 布线偏斜。
  // --------------------------------------------------------------------------
  (* max_fanout = 64 *) wire dp_en = !stall;
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      instr       <= 32'd0;
      pc          <= 32'd0;
      pc_plus4    <= 32'd0;
      rs1_data    <= 32'd0;
      rs2_data    <= 32'd0;
      imm         <= 32'd0;
      rs1_addr    <= 5'd0;
      rs2_addr    <= 5'd0;
      pred_target <= 32'd0;
      pred_ctr    <= 2'b01;  // 复位为 2-bit 饱和计数器弱不跳态 (01)
    end
    else if (dp_en) begin
      instr       <= instr_in;
      pc          <= pc_in;
      pc_plus4    <= pc_plus4_in;
      rs1_data    <= rs1_data_in;
      rs2_data    <= rs2_data_in;
      imm         <= imm_in;
      rs1_addr    <= rs1_addr_in;
      rs2_addr    <= rs2_addr_in;
      pred_target <= pred_target_in;
      pred_ctr    <= pred_ctr_in;
    end
  end

endmodule
