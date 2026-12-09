`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : clint (Core-Local Interruptor, 核心本地中断控制器)
// 编码规范 : 纯 Verilog-2001/2005 (零厂商原语，兼容 Vivado 综合与 Icarus 仿真)
// ----------------------------------------------------------------------------
// 【模块定位】
//   标准 SiFive 兼容 CLINT，挂接在 soc_bus 的 0x0200_0000 .. 0x0200_FFFF
//   (64 KB) 地址窗口，为单核 rv32_cpu 提供：
//     1) Hart 0 机器级软件中断 (irq_sw    -> rv32_cpu mip.MSIP, Cause=3)
//     2) Hart 0 机器级定时中断 (irq_timer -> rv32_cpu mip.MTIP, Cause=7)
//     3) 64 位全局实时时钟源   (mtime_o   -> rv32_cpu Zicntr CSR time/timeh)
//   直接兼容 OpenSBI (fw_dynamic / fw_jump) 与 Linux 主线 timer-clint 驱动。
//
// 【寄存器映射 (基址 0x0200_0000，按 addr[15:0] 译码，小端 32-bit 访存)】
//   +0x0000 : msip        (R/W, bit[0]=Hart 0 软件中断请求，受 wstrb[0] 门控)
//   +0x4000 : mtimecmp_lo (R/W, 64 位比较值低 32 位，复位为 0xFFFF_FFFF)
//   +0x4004 : mtimecmp_hi (R/W, 64 位比较值高 32 位，复位为 0xFFFF_FFFF)
//   +0xBFF8 : mtime_lo    (R/W, 64 位实时计数器低 32 位，复位为 0x0000_0000)
//   +0xBFFC : mtime_hi    (R/W, 64 位实时计数器高 32 位，复位为 0x0000_0000)
//
// 【核心机制与设计指标】
//   - TICK_DIV 预分频器：将系统主时钟分频为标准时间基准。在 Nexys 4 DDR 实板
//     100 MHz 主频下，顶层配置 TICK_DIV=100，产生精确的 1 MHz timebase
//     (与设备树 timebase-frequency = <1000000> 严格一致，供 OpenSBI/Linux 调度)；
//     仿真回归时可设 TICK_DIV=1 让 mtime 每拍自增，大幅缩短定时中断仿真时间。
//   - 64 位无符号比较 + 输出寄存：严格按 RISC-V 特权规范计算 (mtime >= mtimecmp)，
//     并将比较结果打一拍寄存至 irq_timer，避免 64-bit 进位链与 CPU 异常向量路径
//     串联形成 100 MHz 时序瓶颈。
//   - FPGA 资源推断：纯逻辑实现，仅使用约 150 个触发器与 64-bit CARRY4 进位链，
//     不占用 BRAM 或 DSP48E1。
//
// 【时序与握手契约】
//   - 总线协议：soc_bus 标准单拍 req/ack 握手。当 req=1 且 ack=0 (do_req=1) 时
//     在当前上升沿采样写数据或生成读数据，下一拍拉高单拍 ack=1 并输出有效 rdata。
//   - 复位约定：高有效异步复位 (posedge rst)；mtimecmp 复位为全 1，确保系统上电后
//     在 OpenSBI/软件显式编程前不会误触发定时中断。
//
// 【内部数据通路框图】
//                    +-------------------------+
//   clk (100 MHz) -->| TICK_DIV 预分频 (div_cnt)|-- 每 TICK_DIV 拍脉冲
//                    +-------------------------+          |
//                                                         v
//   soc_bus (req/we/addr/wdata/wstrb)             +---------------+
//     |                                           | mtime [63:0]  |---> mtime_o (CSR time)
//     +---> 地址译码 & apply_strb 字节写使能 ---->|  (可软件改写) |
//     |        |                                  +-------+-------+
//     |        +---> msip [0] ----------------------------|----------> irq_sw (MSIP)
//     |        +---> mtimecmp [63:0]              +-------v-------+
//     |                 |                         | 64-bit 无符号 |    +-----+
//     |                 +------------------------>| 比较器 (>=)   |--->| DFF |--> irq_timer
//     +<--- 单拍寄存 ack / rdata                  +---------------+    +-----+   (MTIP)
// ============================================================================

module clint #(
  // mtime 时钟预分频因子：
  //   - <=1 : 每 1 个 clk 周期 mtime 自增 1 (用于快速 RTL 仿真)
  //   - 100 : Nexys 4 DDR 100 MHz 实板配置 -> 100 MHz / 100 = 1 MHz 标准 timebase
  //   - 取值上限 65536 (受限于 16-bit div_cnt)
  parameter TICK_DIV = 1
)(
  // ---- 全局时钟与复位 (sys_clk 域，典型 100 MHz) ----
  input  wire        clk,       // 系统主时钟
  input  wire        rst,       // 高有效异步复位

  // ---- soc_bus 32-bit 从设备握手接口 (单拍应答) ----
  input  wire        req,       // 事务请求有效 (高有效，由 soc_bus 译码 0x0200_xxxx 产生)
  input  wire        we,        // 写使能 (1=写，0=读)
  input  wire [31:0] addr,      // 字节地址 (模块内部使用低 16 位 addr[15:0])
  input  wire [31:0] wdata,     // 32 位写数据
  input  wire [3:0]  wstrb,     // 4 位字节写使能 (支持 SB/SH/SW 部分字节更新)
  output reg         ack,       // 事务完成应答 (单拍高脉冲，与 rdata 对齐)
  output reg  [31:0] rdata,     // 32 位读出数据 (写事务或未映射偏移返回 0)

  // ---- 送往 rv32_cpu 的实时时间与本地中断输出 ----
  output wire [63:0] mtime_o,   // 64 位当前计数值，直连 CPU 的 Zicntr time/timeh CSR
  output wire        irq_sw,    // Hart 0 软件中断电平输出 (高有效 -> mip.MSIP)
  output reg         irq_timer  // Hart 0 定时中断寄存电平输出 (高有效 -> mip.MTIP)
);

  // --------------------------------------------------------------------------
  // 内部架构寄存器与分频计数器
  // --------------------------------------------------------------------------
  reg        msip;      // Hart 0 机器级软件中断挂起位 (偏移 +0x0000, bit[0])
  reg [63:0] mtime;     // 64 位单调递增实时计数器 (偏移 +0xBFF8/+0xBFFC)
  reg [63:0] mtimecmp;  // 64 位定时器比较阈值寄存器 (偏移 +0x4000/+0x4004)
  reg [15:0] div_cnt;   // 预分频模计数器，范围 0 .. (TICK_DIV - 1)

  // 地址低 16 位即 CLINT 内部偏移；do_req 屏蔽 ack=1 那一拍，防止总线撤回 req 前重复执行
  wire [15:0] off = addr[15:0];
  wire        do_req = req && !ack;

  assign mtime_o = mtime;
  assign irq_sw  = msip;

  // --------------------------------------------------------------------------
  // 字节写使能合并辅助函数 (支持 SB/SH/SW 任意对齐粒度写 mtime / mtimecmp)
  // --------------------------------------------------------------------------
  // 硬件意图：虽然 Linux/OpenSBI 通常以 32-bit SW 写 mtimecmp，但 RISC-V 规范
  // 不禁止窄写；按 wstrb[3:0] 逐字节保留旧值可确保所有合法访存指令语义完备。
  function [31:0] apply_strb;
    input [31:0] cur;
    input [31:0] nw;
    input [3:0]  st;
    begin
      apply_strb[ 7: 0] = st[0] ? nw[ 7: 0] : cur[ 7: 0];
      apply_strb[15: 8] = st[1] ? nw[15: 8] : cur[15: 8];
      apply_strb[23:16] = st[2] ? nw[23:16] : cur[23:16];
      apply_strb[31:24] = st[3] ? nw[31:24] : cur[31:24];
    end
  endfunction

  // --------------------------------------------------------------------------
  // 主时序块：预分频计数、64-bit 比较器打拍与 MMIO 寄存器读写
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ack       <= 1'b0;
      rdata     <= 32'd0;
      irq_timer <= 1'b0;
      msip      <= 1'b0;
      mtime     <= 64'd0;
      // 关键细节：mtimecmp 必须复位为 64 位无符号最大值，避免复位释放后 mtime(0) >= mtimecmp(0)
      // 立刻拉高 irq_timer，从而在软件尚未安装陷阱向量前触发虚假定时中断。
      mtimecmp  <= 64'hFFFF_FFFF_FFFF_FFFF;
      div_cnt   <= 16'd0;
    end
    else begin
      // 1) 单拍总线应答生成：do_req 有效时下一拍拉高 ack，随后自动归零
      ack       <= do_req;

      // 2) 64 位无符号比较结果寄存 (时序收敛关键优化)
      //    在 Artix-7 (-1 速度等级) 上，64-bit 比较器需串联 16 个 CARRY4；若直接以组合
      //    输出喂入 rv32_cpu 的异常优先级仲裁，会将跨模块布线与 CPU 内部逻辑叠加破坏 100 MHz
      //    建立时间。此处打一拍仅引入 10 ns 固定偏移，对异步定时中断语义完全无害。
      irq_timer <= (mtime >= mtimecmp);

      // 3) 64 位实时计数器预分频推进
      //    TICK_DIV <= 1 为综合常量折叠分支 (仿真加速)；实板 TICK_DIV=100 时每 100 拍进 1。
      if (TICK_DIV <= 1) begin
        mtime <= mtime + 64'd1;
      end
      else if (div_cnt == (TICK_DIV - 1)) begin
        div_cnt <= 16'd0;
        mtime   <= mtime + 64'd1;
      end
      else begin
        div_cnt <= div_cnt + 16'd1;
      end

      // 4) MMIO 寄存器读写处理
      //    注意赋值顺序：本分支位于自增逻辑之后，利用 Verilog 非阻塞赋值“后者覆盖前者”
      //    语义，保证软件写 mtime (+0xBFF8/+0xBFFC) 与分频自增发生在同一拍时，软件写入值
      //    优先胜出而不被旧值 +1 覆盖。
      if (do_req) begin
        if (we) begin
          case (off)
            16'h0000: if (wstrb[0]) msip <= wdata[0];                              // 写 msip[0]
            16'h4000: mtimecmp[31:0]  <= apply_strb(mtimecmp[31:0],  wdata, wstrb); // 写比较值低 32 位
            16'h4004: mtimecmp[63:32] <= apply_strb(mtimecmp[63:32], wdata, wstrb); // 写比较值高 32 位
            16'hBFF8: mtime[31:0]     <= apply_strb(mtime[31:0],     wdata, wstrb); // 写计数器低 32 位
            16'hBFFC: mtime[63:32]    <= apply_strb(mtime[63:32],    wdata, wstrb); // 写计数器高 32 位
            default: ;                                                              // 未映射地址静默忽略
          endcase
          rdata <= 32'd0;
        end
        else begin
          case (off)
            16'h0000: rdata <= {31'd0, msip};      // 读 msip，高 31 位恒读为 0
            16'h4000: rdata <= mtimecmp[31:0];     // 读 mtimecmp 低 32 位
            16'h4004: rdata <= mtimecmp[63:32];    // 读 mtimecmp 高 32 位
            16'hBFF8: rdata <= mtime[31:0];        // 读 mtime 低 32 位
            16'hBFFC: rdata <= mtime[63:32];       // 读 mtime 高 32 位
            default:  rdata <= 32'd0;              // 未映射偏移按规范读回 0
          endcase
        end
      end
    end
  end

endmodule
