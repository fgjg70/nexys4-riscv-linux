`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// dmem.v — 片上独立数据存储器（1 拍同步读 + 字节写使能 BRAM，纯 Verilog-2001）
// ============================================================================
// 【模块定位】
//   专供裸机向后兼容包装层 core.v 使用的片上单口数据 RAM（默认映射于
//   0x9000_0000，容量 16 KB = 4096 × 32-bit 字），与 imem.v 构成哈佛式双片上
//   存储器环境，用于独立 CPU 核回归仿真及轻量级裸机程序测试。
//   - 在完整的 Nexys 4 DDR Linux SoC (rv32_soc.v) 中，本模块不被例化：数据访存
//     统一经由「Sv32 DTLB -> L0D 快读 + 8 KB 2-Way L1 D-Cache -> AXI/DDR2 与外设总线」。
//
// 【为什么这样写？（Xilinx Block RAM 字节写使能标准推断模板）】
//   1) 单一 `always @(posedge clk)` 且无异步复位：Vivado 仅对无复位的同步读写
//      阵列推断 Block RAM（16 KB -> 4 块 RAMB36E1）；
//   2) 4 路独立字节写切片 `if (wstrb[k]) mem[...][8k+7:8k] <= wdata[8k+7:8k]`：
//      精准对应 Artix-7 RAMB36E1 硬核内置的 4-bit 字节写使能端口 WEA[3:0]，
//      无需外部“读-改-写”即可单拍支持 SB (1B) / SH (2B) / SW (4B)；
//   3) 读操作使用非阻塞赋值 `rdata <= mem[...]` 与写操作同处一个时钟块：
//      在仿真与综合中呈现标准 BRAM READ_FIRST 语义（同拍读写同址时 rdata 锁存
//      写入前旧值），且 rv32_cpu 的 dbus_re 与 dbus_we 本身互斥，完美匹配。
//
// 【时序契约】
//   - 读操作：周期 N 送入 addr，周期 N+1 上升沿后 rdata 有效（匹配 rv32_cpu 1 拍 dbus 契约）；
//   - 写操作：周期 N 拉高 we 并给出 addr/wdata/wstrb，周期 N+1 上升沿写入对应字节通道；
//   - 地址解码：core.v 在外部通过 sel_dmem 门控 we（仅 0x9000_0000..0x9000_3FFF 生效），
//     模块内部截取字索引 addr[AW+1:2]（忽略字节内偏移 addr[1:0]）。
// ============================================================================

module dmem #(
  parameter [31:0] BASE  = `DMEM_BASE,   // 逻辑基址文档参数（默认 0x9000_0000）
  parameter        BYTES = `DMEM_BYTES   // 存储容量字节数（默认 16384 = 16 KB，须为 2 的幂）
)(
  input  wire        clk,    // 系统主时钟（同步 BRAM 读写时钟）
  input  wire [31:0] addr,   // 32-bit 字节地址（内部按字索引 addr[AW+1:2] 访问）
  input  wire [31:0] wdata,  // 已由 LSU 按字节通道对齐好的 32-bit 写数据
  input  wire [3:0]  wstrb,  // 4-bit 字节写掩码（wstrb[0]=bit[7:0] .. wstrb[3]=bit[31:24]）
  input  wire        we,     // 总写使能（高有效，已由 core.v 与 sel_dmem 相与）
  output reg  [31:0] rdata   // 1 拍寄存读出的 32-bit 数据字
);

  // 字数与字地址位宽：16 KB -> WORDS = 4096，AW = 12，索引切片 addr[13:2]
  localparam WORDS = BYTES / 4;
  localparam AW    = $clog2(WORDS);

  // 数据存储阵列（无异步复位，综合为带字节写使能的 Xilinx RAMB36E1）
  reg [31:0] mem [0:WORDS-1];
  integer i;
`ifndef SYNTHESIS
  // 仿真专用数据镜像路径缓冲
  reg [8*256-1:0] dinit_file;
`endif

  // --------------------------------------------------------------------------
  // 一、上电/仿真初始化：默认清零，支持综合宏 DMEM_INIT_FILE 或仿真 +dmem 加载
  // --------------------------------------------------------------------------
  initial begin
    for (i = 0; i < WORDS; i = i + 1) begin
      mem[i] = 32'h0;
    end

`ifdef SYNTHESIS
`ifdef DMEM_INIT_FILE
    $readmemh(`DMEM_INIT_FILE, mem);
`endif
`else
    if ($value$plusargs("dmem=%s", dinit_file)) begin
      $readmemh(dinit_file, mem);
      $display("[dmem] loaded image: %0s", dinit_file);
    end
`endif
  end

  // --------------------------------------------------------------------------
  // 二、同步字节使能写 + 同步 1 拍读（标准 Vivado BRAM Byte-Write 推断 idioms）
  // --------------------------------------------------------------------------
  always @(posedge clk) begin
    if (we) begin
      if (wstrb[0]) mem[addr[AW+1:2]][7:0]   <= wdata[7:0];
      if (wstrb[1]) mem[addr[AW+1:2]][15:8]  <= wdata[15:8];
      if (wstrb[2]) mem[addr[AW+1:2]][23:16] <= wdata[23:16];
      if (wstrb[3]) mem[addr[AW+1:2]][31:24] <= wdata[31:24];
    end
    rdata <= mem[addr[AW+1:2]];
  end

endmodule
