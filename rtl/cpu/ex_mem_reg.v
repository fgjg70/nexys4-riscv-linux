`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// ex_mem_reg.v — EX/MEM 级间流水寄存器（纯 Verilog-2001）
// ============================================================================
// 【模块定位】
//   位于 rv32_cpu 的执行段 (EX) 与访存段 (MEM) 之间。将 EX 段计算结果、访存地址/
//   写数据、控制束以及跨字非对齐拆分预判标志传递至 MEM 段 (load_store_unit 与
//   u_amo_alu)，同时作为 EX 段距离 1 RAW 前递 (FWD_EX_MEM) 的数据源。
//
// 【控制优先级（由高到低）】
//   1. rst   (异步高有效) : 清零全部寄存器，ctrl <= CTRL_NOP；
//   2. flush (同步冲刷)   : 接顶层 (trap_enter || br_redir_r)，优先级高于 stall！
//                           当 WB/MEM 总线故障或 EX 精确陷阱触发 trap_enter，或分支
//                           重定向生效时，强制清空 EX/MEM，阻止错误路径指令进入访存；
//   3. stall (同步冻结)   : 接顶层 hold_mem (= lsu_stall || ex_busy)。在多拍 D-Cache
//                           缺失、非对齐双拍拆分、AMO 读改写或 EX 乘除/屏障期间冻结
//                           整个 MEM 段上下文（确保背靠背 AMO 与 store_data 不被冲掉）；
//   4. 正常推进           : !flush && !stall 时锁存 EX 段输出。
//
// 【核心设计亮点】
//   1) 为什么要预寄存 `needs_split`？（100 MHz 时序关键优化）
//      - 本处理器支持硬件自动拆分跨 4 字节边界的非对齐 Load/Store（半字且
//        addr[1:0]==3，或字访存且 addr[1:0]!=0）；
//      - 在 rv32_cpu 的 EX 段，地址低 2 位直接由极短的 2-bit 加法器
//        `ex_mem_lo2 = ex_rs1[1:0] + id_ex_imm[1:0]` 算出，彻底绕过完整 32-bit
//        ALU/SLTU/CSR 选择树（节省 ~5.5 ns），随后计算 `ex_needs_split_in` 并锁存
//        为本模块的 1-bit 纯触发器 `needs_split`；
//      - MEM 段的 load_store_unit 直接读取纯 FF 输出 `needs_split`，无需在关键的
//        LSU/D-Cache 地址与停顿路径上重新译码 addr[1:0] 和访存宽度！
//   2) 为什么携带 `valid` 与 `pc`？
//      - MEM 多拍访存/AMO 触发总线或 Sv32 缺页异常 (mem_fault) 时，需要精准地把
//        `ex_mem_pc` 写入 mepc/sepc；
//      - 同时沿 MEM/WB 传递至 WB 段，保证硬件性能计数器 `minstret` 仅对真实有效
//        退休指令递增（不计入空泡或被冲刷指令）。
//   3) `alu_out` 的复用语义（Round 2 优化）：
//      - 实际输入连接 `ex_result`，已经提前汇合了普通 ALU 结果、JAL/JALR 的 PC+4、
//        RV32M 乘除结果、CSR 读旧值以及 RV32A 原子地址，从而简化 MEM/WB 前递多路器。
// ============================================================================

module ex_mem_reg (
  // 时钟、复位与流水线控制（优先级：rst > flush > stall）
  input  wire               clk,             // 系统主时钟 (100 MHz)
  input  wire               rst,             // 异步高有效复位
  input  wire               stall,           // 高有效冻结（接 hold_mem）
  input  wire               flush,           // 高有效同步冲刷（接 trap_enter || br_redir_r）

  // EX 段输入
  input  wire               valid_in,        // 指令有效标志（已被 ex_mem_squash 门控）
  input  wire [31:0]        pc_in,           // 指令 PC（用于精准访存异常 mepc/sepc）
  input  wire [`CTRL_W-1:0] ctrl_in,         // 57-bit 控制束（异常/错误路径已置 CTRL_NOP）
  input  wire [31:0]        alu_out_in,      // EX 汇合结果 ex_result（访存地址 / 写回值）
  input  wire [31:0]        store_data_in,   // 前递后的 ex_rs2（Store 写数据 / AMO 源值）
  input  wire [31:0]        pc_plus4_in,     // 指令 PC + 4
  input  wire [4:0]         rd_addr_in,      // 目的寄存器编号 rd
  input  wire               needs_split_in,  // EX 段预判的跨字非对齐拆分标志

  // MEM 段输出
  output reg                valid,           // MEM 段指令有效标志
  output reg  [31:0]        pc,              // MEM 段指令 PC
  output reg  [`CTRL_W-1:0] ctrl,            // MEM 段控制束
  output reg  [31:0]        alu_out,         // 访存有效地址 / 距离 1 前递数据源
  output reg  [31:0]        store_data,      // Store 待写数据 / AMO 第二操作数 rs2
  output reg  [31:0]        pc_plus4,        // 指令 PC + 4
  output reg  [4:0]         rd_addr,         // 目的寄存器编号 rd（参与冒险与前递比较）
  output reg                needs_split      // 预寄存的非对齐拆分标志（0 逻辑级直驱 LSU）
);

  // --------------------------------------------------------------------------
  // EX/MEM 同步更新逻辑：rst > flush > !stall
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      valid       <= 1'b0;
      pc          <= 32'd0;
      ctrl        <= `CTRL_NOP;
      alu_out     <= 32'd0;
      store_data  <= 32'd0;
      pc_plus4    <= 32'd0;
      rd_addr     <= 5'd0;
      needs_split <= 1'b0;
    end
    else if (flush) begin
      // 同步冲刷（高于 stall）：彻底清空为 NOP，避免错路径访存启动
      valid       <= 1'b0;
      pc          <= 32'd0;
      ctrl        <= `CTRL_NOP;
      alu_out     <= 32'd0;
      store_data  <= 32'd0;
      pc_plus4    <= 32'd0;
      rd_addr     <= 5'd0;
      needs_split <= 1'b0;
    end
    else if (!stall) begin
      valid       <= valid_in;
      pc          <= pc_in;
      ctrl        <= ctrl_in;
      alu_out     <= alu_out_in;
      store_data  <= store_data_in;
      pc_plus4    <= pc_plus4_in;
      rd_addr     <= rd_addr_in;
      needs_split <= needs_split_in;
    end
  end

endmodule
