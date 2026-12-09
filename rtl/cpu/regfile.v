`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// regfile.v — RV32 整数通用寄存器堆（2 读 1 写 + 调试读口 + WB->ID 旁路，纯 Verilog-2001）
// ============================================================================
// 【模块定位】
//   位于 rv32_cpu 的 ID 段（读口）与 WB 段（写口）交汇处，存放 RISC-V 体系结构
//   32 个 32-bit 整数通用寄存器 x0..x31：
//     - 写口 (we/waddr/wdata) 由 WB 段退休逻辑驱动；
//     - 读口 1/2 (raddr1/2 -> rdata1/2) 由 ID 段源寄存器索引直接驱动，输出经
//       id_ex_reg 锁存后送入 EX 段前递网络；
//     - 调试读口 (dbg_raddr -> dbg_rdata) 供仿真测试平台与硬件调试器观测寄存器快照。
//
// 【核心机制与 FPGA 资源推断】
//   1) 分布式 LUTRAM (RAM32M) 推断：
//      - 写口采用无异步复位的同步写 `always @(posedge clk)`，读口采用组合异步读；
//      - 在 Xilinx Artix-7 上，Vivado 会将其自动综合为 3 组并行分布式 RAM（RAM32M，
//        对应 rdata1 / rdata2 / dbg_rdata 三个独立异步读口，仅消耗几十个 SLICEM LUT，
//        无需占用宝贵的 BRAM，且支持 ID 段 0 拍读出）；
//      - 若错误加入异步复位清零 `mem[0..31]`，将无法映射 RAM32M，而被迫展开成
//        1024 个独立触发器 + 巨型 32:1 多路器，面积与时序都会严重恶化！
//   2) x0 硬件恒零保障（写保护 + 读强制双重保险）：
//      - 写保护：`waddr != 0` 禁止任何写操作修改 mem[0]（确保 dbg_rdata 读 x0 也恒为 0）；
//      - 读强制：`raddr == 0 ? 0 : ...` 优先级高于同拍写旁路，杜绝旁路泄漏非零值。
//   3) 同拍 WB -> ID 写优先旁路（覆盖距离 3 RAW 数据冒险）：
//      若没有内部旁路，当指令 I0 处于 WB 段写 x5 的同一拍，指令 I3 处于 ID 段读 x5：
//
//        周期:       T0    T1    T2    T3    T4
//        I0 (写x5):  IF    ID    EX    MEM  [WB 写 x5]  <-- 时钟上升沿后才写入 mem[5]
//        I1       :        IF    ID    EX    MEM
//        I2       :              IF    ID    EX
//        I3 (读x5):                    IF   [ID 读 x5]  <-- 同一拍锁存进 id_ex_reg!
//                                             ^
//                                             +-- 此时 mem[5] 仍是旧值!
//                                                 内部旁路直接把 wdata 转发给 rdata1/2!
//
//      借助此处组合写优先旁路，距离 3 的 RAW 冒险在 ID 段透明消除，EX 段前递网络
//      只需处理距离 1 (EX/MEM) 与距离 2 (MEM/WB) 两种前递来源，大幅精简前递树。
//
// 【时序契约】
//   - 读操作：组合逻辑 0 拍返回；当 `we && (waddr == raddr) && (raddr != 0)` 时直接返回 wdata；
//   - 写操作：在 clk 上升沿写入 mem[waddr]，下一拍起稳定可读；
//   - 初始态：initial 块清零全部寄存器，仿真与 FPGA 比特流上电配置均保证初值为 0。
// ============================================================================

module regfile #(
  parameter XLEN     = 32,  // 寄存器数据位宽 (RV32 = 32)
  parameter NUM_REGS = 32   // 寄存器个数 (RV32I = 32，x0..x31)
)(
  input  wire                        clk,        // 系统主时钟 (100 MHz)

  // WB 段同步写端口
  input  wire                        we,         // 写使能（高有效，来自 wb_reg_write）
  input  wire [$clog2(NUM_REGS)-1:0] waddr,      // 目的寄存器编号 rd (5-bit)
  input  wire [XLEN-1:0]             wdata,      // 待写回 32-bit 数据

  // ID 段双组合读端口
  input  wire [$clog2(NUM_REGS)-1:0] raddr1,     // 源寄存器 1 编号 rs1 (5-bit)
  input  wire [$clog2(NUM_REGS)-1:0] raddr2,     // 源寄存器 2 编号 rs2 (5-bit)
  output wire [XLEN-1:0]             rdata1,     // rs1 读出值（含 x0 恒零与 WB 旁路）
  output wire [XLEN-1:0]             rdata2,     // rs2 读出值（含 x0 恒零与 WB 旁路）

  // 调试观测读端口（直接读底层存储阵列，不经旁路）
  input  wire [$clog2(NUM_REGS)-1:0] dbg_raddr,  // 调试读取寄存器索引
  output wire [XLEN-1:0]             dbg_rdata   // 调试读出值
);

  // 寄存器地址宽度：32 个寄存器对应 5-bit 地址
  localparam AW = $clog2(NUM_REGS);

  // 32 × 32-bit 寄存器存储阵列（无异步复位，便于 Vivado 综合为 RAM32M 分布式 RAM）
  reg [XLEN-1:0] mem [0:NUM_REGS-1];
  integer i;

  // 仿真 0 时刻与 FPGA 上电配置初始化：全部寄存器清零，避免 x0 或未初始化寄存器出现未知态 x
  initial begin
    for (i = 0; i < NUM_REGS; i = i + 1) begin
      mem[i] = {XLEN{1'b0}};
    end
  end

  // --------------------------------------------------------------------------
  // 一、同步写口（无异步复位以保 LUTRAM 推断；硬件屏蔽对 x0 的写操作）
  // --------------------------------------------------------------------------
  always @(posedge clk) begin
    if (we && (waddr != {AW{1'b0}})) begin
      mem[waddr] <= wdata;
    end
  end

  // --------------------------------------------------------------------------
  // 二、组合异步读口 + 同拍 WB->ID 写优先旁路（覆盖距离 3 RAW）
  //     优先级：raddr==0（恒返回 0） > 同拍写命中（直通 wdata） > 读存储阵列 mem[raddr]
  // --------------------------------------------------------------------------
  assign rdata1    = (raddr1 == {AW{1'b0}}) ? {XLEN{1'b0}} :
                     ((we && (waddr == raddr1)) ? wdata : mem[raddr1]);
  assign rdata2    = (raddr2 == {AW{1'b0}}) ? {XLEN{1'b0}} :
                     ((we && (waddr == raddr2)) ? wdata : mem[raddr2]);
  // 调试读口直接读取存储体（因 mem[0] 永不写入且初始为 0，读 x0 亦恒为 0）
  assign dbg_rdata = mem[dbg_raddr];

endmodule
