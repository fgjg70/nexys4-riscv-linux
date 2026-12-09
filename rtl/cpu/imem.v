`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// imem.v — 片上独立指令存储器（默认 1 拍寄存读 BRAM，纯 Verilog-2001）
// ============================================================================
// 【模块定位】
//   专供裸机向后兼容包装层 core.v 使用的片上单口指令 ROM/SRAM（默认映射于
//   0x8000_0000，容量 16 KB = 4096 × 32-bit 字），服务于 tb_core / tb_soc /
//   tb_sw 等轻量级 CPU 回归测试。
//   - 在完整的 Nexys 4 DDR Linux SoC (rv32_soc.v) 中，本模块不被例化：取指路径
//     已升级为「Sv32 ITLB -> 8 KB 2-Way L1 I-Cache -> AXI/DDR2 + 片上 BootROM」。
//
// 【FPGA 资源推断与读模式切换】
//   1) 默认模式（未定义 `IMEM_COMB_READ`）：
//      - 同步 1 拍寄存读 `always @(posedge clk) rdata_r <= mem[addr[AW+1:2]]`，
//        且不加异步复位，完全符合 Xilinx Vivado 单口 Block RAM 推断模板；
//      - 16 KB (4096 × 32b) 自动映射为 4 块 RAMB36E1，轻松满足 100 MHz 时序；
//      - 对应 rv32_cpu 的 1 拍同步 ibus 契约：周期 N 送出 addr (= pc_adv)，
//        周期 N+1 返回指令字 rdata（复位后首拍由 rv32_cpu.boot_done 等待对齐）。
//   2) 兼容模式（定义 `IMEM_COMB_READ`）：
//      - 退化为 0 拍组合异步读，仅用于旧仿真测试或快速功能验证；若用于 FPGA
//        综合会展开为海量分布式 LUTRAM，严禁在 100 MHz 比特流构建中开启！
//
// 【初始化机制】
//   - 首先全阵列填满标准 NOP (`32'h0000_0013` = addi x0, x0, 0)，防止取指越过
//     程序末尾时读出全 0 触发非法指令异常；
//   - 综合态（`SYNTHESIS`）：若定义宏 `IMEM_INIT_FILE` 则通过 $readmemh 固化进 BRAM；
//   - 仿真态（非 `SYNTHESIS`）：通过命令行参数 `+imem=<hex文件>` 动态加载测试镜像。
// ============================================================================

module imem #(
  parameter [31:0] BASE  = `IMEM_BASE,   // 逻辑基址文档参数（默认 0x8000_0000，本模块内部按低位回绕）
  parameter        BYTES = `IMEM_BYTES   // 存储容量字节数（默认 16384 = 16 KB，须为 2 的幂）
)(
  input  wire        clk,    // 系统主时钟（同步 BRAM 读时钟）
  input  wire [31:0] addr,   // 32-bit 字节地址（仅使用字偏移位段 addr[AW+1:2]）
  output wire [31:0] rdata   // 读出的 32-bit RISC-V 指令字
);

  // 字数与字地址位宽：16 KB -> WORDS = 4096，AW = 12，索引切片 addr[13:2]
  localparam WORDS = BYTES / 4;
  localparam AW    = $clog2(WORDS);

  // 指令存储阵列（默认综合为 Xilinx RAMB36E1 Block RAM）
  reg [31:0] mem [0:WORDS-1];
  integer i;
`ifndef SYNTHESIS
  // 仿真专用文件名缓冲（最多支持 256 字符路径；综合时剔除以防告警）
  reg [8*256-1:0] init_file;
`endif

  // --------------------------------------------------------------------------
  // 一、上电/仿真初始化：先填充安全 NOP，再按环境选择静态宏或 +imem 动态加载
  // --------------------------------------------------------------------------
  initial begin
    for (i = 0; i < WORDS; i = i + 1) begin
      mem[i] = `INSTR_NOP;
    end

`ifdef SYNTHESIS
`ifdef IMEM_INIT_FILE
    $readmemh(`IMEM_INIT_FILE, mem);
`endif
`else
    if ($value$plusargs("imem=%s", init_file)) begin
      $readmemh(init_file, mem);
      $display("[imem] loaded program: %0s", init_file);
    end
    else begin
      $display("[imem] no +imem=<file> given, instruction memory stays all-NOP");
    end
`endif
  end

  // --------------------------------------------------------------------------
  // 二、读端口：丢弃字节内偏移 addr[1:0]，按 4 字节对齐字索引访问
  // --------------------------------------------------------------------------
`ifdef IMEM_COMB_READ
  // 0 拍组合异步读（仅限旧仿真模式）
  assign rdata = mem[addr[AW+1:2]];
`else
  // 默认 1 拍同步寄存读（无复位以保证 Vivado 100% 推断为 Block RAM）
  reg [31:0] rdata_r;
  always @(posedge clk) begin
    rdata_r <= mem[addr[AW+1:2]];
  end
  assign rdata = rdata_r;
`endif

endmodule
