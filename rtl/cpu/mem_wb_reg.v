`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// mem_wb_reg.v — MEM/WB 级间流水寄存器（纯 Verilog-2001）
// ============================================================================
// 【模块定位】
//   位于 rv32_cpu 的访存段 (MEM) 与写回退休段 (WB) 之间。负责锁存即将退休的
//   指令控制束、指令 PC、ALU/CSR/PC4 结果、L0D 0 拍快读数据以及预译码的访存
//   异常属性标志，驱动 WB 段寄存器堆写回、精确访存异常仲裁、minstret 计数以及
//   EX 段距离 2 前递 (FWD_MEM_WB)。
//
// 【控制优先级（由高到低）】
//   1. rst   (异步高有效) : 清零全部寄存器，ctrl <= CTRL_NOP；
//   2. flush (同步冲刷)   : 接顶层 any_bus_fault (= wb_fault || mem_fault)，
//                           优先级高于 stall！一旦 WB 或 MEM 发生总线访问错误或
//                           Sv32 缺页异常，必须立即把 MEM/WB 冲刷为气泡，防止
//                           异常指令在下一拍残留或误写回/误计入 minstret；
//   3. stall (同步冻结)   : 接顶层 hold_mem (= lsu_stall || ex_busy)。冻结期间由
//                           顶层 wb_committed 标志确保已在首拍完成退休的 WB 指令
//                           不会重复写回或重复递增 minstret；
//   4. 正常推进           : !flush && !stall 时锁存 MEM 段输入。
//
// 【两大核心 100 MHz 架构优化说明】
//   1) 为什么要预寄存 `is_mem` 与 `is_load`？（Round 6B：把 wb_fault 压至单级 LUT!）
//      - 在 WB 段，数据总线返回故障信号 dbus_fault / dbus_page_fault 时，必须以最
//        快速度生成 `wb_fault = any_dbus_err && !lsu_mem_resp && wb_is_mem && !wb_committed`
//        并选择 `wb_fault_cause` 与异常委托 `deleg_wb` -> `trap_req` -> `pc_flush` ->
//        `pc_next` -> I-Cache / BHT，这是全核最紧张的关键路径之一！
//      - 若在 WB 段临时根据 mem_wb_ctrl 组合译码 (valid && (MEM_READ||MEM_WRITE||AMO_EN))
//        和 (MEM_READ || (AMO_EN && AMO_OP==AMO_LR))，会在 wb_fault 前多出 2~3 级 LUT；
//      - 将这两个 1-bit 布尔值在 MEM 段提前算好并锁存为本模块的纯触发器 `is_mem` 与
//        `is_load`，即可让 wb_fault 与 deleg_wb 缩短至极限单级 4 输入 LUT！
//   2) 为什么携带 `load_data` 与 `fast_load`？（Round 3：L0D 0 拍快读直通前递）
//      - 普通 1 拍同步 BRAM L1 D-Cache 加载的数据直到 WB 拍才从 u_lsu.load_data
//        返回，此时 `fast_load = 0`，WB 段选 mem_load_data 写回 regfile；
//      - 当 L0D 0 拍异步快读命中时 (`mem_fast_load = 1`)，LSU 在 MEM 拍即完成字节
//        提取与符号扩展，并把最终 32-bit 结果直接锁存进本模块 `load_data` FF（同时
//        置 `fast_load <= 1`）；下一拍（WB 拍）即可从纯触发器直接前递给 EX 段，将
//        Load-Use 气泡从 2 拍减为 1 拍（距离 2 更是 0 拍气泡）！
// ============================================================================

module mem_wb_reg (
  // 时钟、复位与流水线控制（优先级：rst > flush > stall）
  input  wire               clk,           // 系统主时钟 (100 MHz)
  input  wire               rst,           // 异步高有效复位
  input  wire               stall,         // 高有效冻结（接 hold_mem）
  input  wire               flush,         // 高有效同步冲刷（接 any_bus_fault）

  // MEM 段输入
  input  wire               valid_in,      // 指令有效标志（来自 ex_mem_valid，用于 minstret）
  input  wire [31:0]        pc_in,         // 指令 PC（WB 段触发 wb_fault 时写入 mepc/sepc）
  input  wire [`CTRL_W-1:0] ctrl_in,       // 57-bit 打包控制束
  input  wire [31:0]        alu_out_in,    // 运算结果 / 访存地址（wb_fault 时作为 mtval/stval）
  input  wire [31:0]        load_data_in,  // L0D 0 拍快读命中数据（未命中时输入 0）
  input  wire               fast_load_in,  // 1=本指令在 MEM 段已命中 L0D 快读
  input  wire [31:0]        pc_plus4_in,   // 指令 PC + 4
  input  wire [4:0]         rd_addr_in,    // 目的寄存器编号 rd
  input  wire               is_mem_in,     // 预译码：当前有效指令是否为访存/AMO (ex_mem_is_mem)
  input  wire               is_load_in,    // 预译码：访存异常是否归类为 Load 故障 (mem_fault_is_load)

  // WB 段输出
  output reg                valid,         // WB 段有效指令标志（控制 instret_inc）
  output reg  [31:0]        pc,            // WB 段指令 PC
  output reg  [`CTRL_W-1:0] ctrl,          // WB 段控制束
  output reg  [31:0]        alu_out,       // 写回值 / 距离 2 前递源 / WB 访存异常地址
  output reg  [31:0]        load_data,     // 预锁存的 L0D 快读数据（纯 FF 直通 EX 前递）
  output reg                fast_load,     // 1=WB 写回与前递均使用 load_data FF
  output reg  [31:0]        pc_plus4,      // 指令 PC + 4
  output reg  [4:0]         rd_addr,       // 写回寄存器编号 rd
  output reg                is_mem,        // 预寄存纯 FF：驱动单级 LUT wb_fault 判定
  output reg                is_load        // 预寄存纯 FF：驱动单级 LUT wb_fault_cause/deleg_wb 判定
);

  // --------------------------------------------------------------------------
  // MEM/WB 同步更新逻辑：rst > flush > !stall
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      valid     <= 1'b0;
      pc        <= 32'd0;
      ctrl      <= `CTRL_NOP;
      alu_out   <= 32'd0;
      load_data <= 32'd0;
      fast_load <= 1'b0;
      pc_plus4  <= 32'd0;
      rd_addr   <= 5'd0;
      is_mem    <= 1'b0;
      is_load   <= 1'b0;
    end
    else if (flush) begin
      // 总线/缺页异常冲刷（高于 stall）：阻止异常指令残留或错误写回
      valid     <= 1'b0;
      pc        <= 32'd0;
      ctrl      <= `CTRL_NOP;
      alu_out   <= 32'd0;
      load_data <= 32'd0;
      fast_load <= 1'b0;
      pc_plus4  <= 32'd0;
      rd_addr   <= 5'd0;
      is_mem    <= 1'b0;
      is_load   <= 1'b0;
    end
    else if (!stall) begin
      valid     <= valid_in;
      pc        <= pc_in;
      ctrl      <= ctrl_in;
      alu_out   <= alu_out_in;
      load_data <= load_data_in;
      fast_load <= fast_load_in;
      pc_plus4  <= pc_plus4_in;
      rd_addr   <= rd_addr_in;
      is_mem    <= is_mem_in;
      is_load   <= is_load_in;
    end
  end

endmodule
