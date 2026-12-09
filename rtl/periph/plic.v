`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : plic (Platform-Level Interrupt Controller, 平台级中断控制器)
// 编码规范 : 纯 Verilog-2001/2005 (零厂商原语，兼容 Vivado 综合与 Icarus 仿真)
// ----------------------------------------------------------------------------
// 【模块定位】
//   标准双上下文 RISC-V PLIC，挂接在 soc_bus 的 0x0C00_0000 .. 0x0C3F_FFFF
//   (4 MB) 地址窗口，汇聚片上 7 路外部中断源并向 rv32_cpu 分别输出：
//     - Context 0 (Hart 0 M-mode) -> irq_ext  (接 CPU mip.MEIP, Cause=11)
//     - Context 1 (Hart 0 S-mode) -> irq_sext (接 CPU mip.SEIP, Cause=9)
//   完全兼容 OpenSBI 与 Linux 主线 drivers/irqchip/irq-sifive-plic.c
//   (设备树 riscv,ndev = <7>，Context 0 供 M-mode 初始化，Context 1 供 Linux S-mode 响应)。
//
// 【7 路外部中断源映射 (Source ID 1..7，ID 0 按 PLIC 规范保留为“无中断”)】
//   irq_src[0] -> Source 1 : NS16550A 串口 (uart_16550)
//   irq_src[1] -> Source 2 : SPI / microSD 控制器 (spi_master, TXWM/RXWM 水位中断)
//   irq_src[2] -> Source 3 : VGA 场同步中断 (vga_ctrl VSYNC)
//   irq_src[3] -> Source 4 : OV5640 摄像头帧完成中断 (ov5640_capture)
//   irq_src[4] -> Source 5 : USB-HID -> PS/2 键盘控制器 (ps2_kbd, altr,ps2-1.0)
//   irq_src[5] -> Source 6 : 预留外部中断输入 (ext_irq_in[0])
//   irq_src[6] -> Source 7 : 预留外部中断输入 (ext_irq_in[1])
//
// 【寄存器映射 (基址 0x0C00_0000，按 addr[21:0] 译码，32-bit 访存)】
//   +0x000004 .. +0x00001C : Source 1..7 优先级寄存器 (R/W, 3-bit 有效: 0=屏蔽, 1..7 递增)
//   +0x001000              : Interrupt Pending 位图 (RO, bit[7:1]=pending[7:1], bit[0]=0)
//   +0x002000              : Context 0 (M-mode) Interrupt Enable 位图 (R/W, bit[7:1])
//   +0x002080              : Context 1 (S-mode) Interrupt Enable 位图 (R/W, bit[7:1])
//   +0x200000              : Context 0 优先级阈值 threshold0 (R/W, 3-bit, 仅 prio > thr 胜出)
//   +0x200004              : Context 0 Claim (读返回最高优先 ID 并置 claimed) / Complete (写清 claimed)
//   +0x201000              : Context 1 优先级阈值 threshold1 (R/W, 3-bit)
//   +0x201004              : Context 1 Claim (读) / Complete (写)
//
// 【核心机制与设计指标】
//   1. 电平触发网关 (Gateway) Pending / Claimed 握手：
//      外设中断均为高电平有效，网关采用 pending = irq_src & ~claimed 屏蔽正在处理中的源：
//        外设拉高 irq_src[i] -> pending[i]=1 -> 仲裁胜出并拉高 irq_ext/irq_sext
//        -> CPU 读 Claim 寄存器 -> 硬件返回 id 并置位 claimed[id]=1 (立刻撤下 pending[i])
//        -> ISR 清除外设中断源 -> CPU 写 Complete 寄存器(写入 id) -> 清零 claimed[id]=0
//        -> 若此时外设仍有新事件保持高电平，pending[i] 立刻重新有效，绝不漏丢电平中断。
//   2. 3 级平衡二叉锦标赛树 (100 MHz 时序收敛关键设计)：
//      传统 7 路线性串行优先级链具有 7 级比较深度，容易在 Artix-7 上成为关键路径；
//      本模块对 Context 0 / Context 1 分别构建深度仅 ceil(log2(7))=3 级的平衡二叉树，
//      且每个比较节点均采用 ">=" 保证“相同优先级时低编号 Source ID 优先胜出”
//      (严格满足 RISC-V PLIC 规范的 tie-breaking 规则)。
//   3. 输出打拍寄存：irq_ext / irq_sext 均经时钟沿寄存，切断“外设 -> PLIC 仲裁树 -> CPU 陷阱”
//      跨模块组合长路径。FPGA 资源仅消耗少量 LUT 与触发器，零 BRAM / 零 DSP。
//
// 【3 级平衡二叉锦标赛树结构示意 (Context 0 / Context 1 同构)】
//   Level 0 (资格过滤): cXpK = (pending[K] & enableX[K] & (prio[K] > thresholdX)) ? prio[K] : 0
//
//       cXp1   cXp2       cXp3   cXp4       cXp5   cXp6         cXp7
//         \     /           \     /           \     /             |
//   L1:  [1 >= 2]          [3 >= 4]          [5 >= 6]         (轮空传递)
//         q12,id12          q34,id34          q56,id56         cXp7,id7
//             \                /                  \               /
//   L2:       [  q12 >= q34   ]                   [  q56 >= cXp7 ]
//                 q14,id14                            q57,id57
//                      \                                 /
//   L3:                 [         q14 >= q57            ]
//                                      |
//                                 best_idX[2:0] --> (best_idX != 0) --> DFF --> irq_ext/sext
//
// 【时序与握手契约】
//   - 标准 soc_bus 单拍 req/ack 事务握手 (do_req = req && !ack)，所有寄存器读写均为 1 拍应答。
//   - 高有效异步复位 (posedge rst)：全部优先级/使能/阈值/claimed 复位归零，中断默认关闭。
// ============================================================================

module plic (
  // ---- 全局时钟与复位 (sys_clk 域，典型 100 MHz) ----
  input  wire        clk,       // 系统主时钟
  input  wire        rst,       // 高有效异步复位

  // ---- soc_bus 32-bit 从设备握手接口 (单拍应答) ----
  input  wire        req,       // 事务请求有效 (由 soc_bus 译码 0x0C00_0000..0x0C3F_FFFF)
  input  wire        we,        // 写使能 (1=写寄存器 / Complete，0=读寄存器 / Claim)
  input  wire [31:0] addr,      // 字节地址 (内部使用 22-bit 偏移 addr[21:0])
  input  wire [31:0] wdata,     // 32 位写数据
  input  wire [3:0]  wstrb,     // 4 位字节写使能 (PLIC 寄存器按标准 32-bit 字访问)
  output reg         ack,       // 事务完成应答 (单拍高脉冲)
  output reg  [31:0] rdata,     // 32 位读出数据 (Claim 时返回获胜 Source ID，无中断返回 0)

  // ---- 外部中断源输入与双上下文中断输出 ----
  // 7 路高电平有效外部中断源 (bit 0 对应 Source 1 .. bit 6 对应 Source 7)
  input  wire [6:0]  irq_src,   // {ext_irq_in[1:0], ps2, cam, vga, spi, uart}
  output reg         irq_ext,   // Context 0 (M-mode) 外部中断寄存输出 -> rv32_cpu MEIP
  output reg         irq_sext   // Context 1 (S-mode) 外部中断寄存输出 -> rv32_cpu SEIP
);

  // --------------------------------------------------------------------------
  // 内部 PLIC 架构状态寄存器 (全部采用 1..7 1-based 下标，与 Source ID 一一对应)
  // --------------------------------------------------------------------------
  reg [2:0] prio [1:7];   // Source 1..7 优先级 (0=永不触发, 1..7 数值越大优先级越高)
  reg [7:1] enable0;      // Context 0 (M-mode) 各中断源使能位图
  reg [7:1] enable1;      // Context 1 (S-mode) 各中断源使能位图
  reg [7:1] claimed;      // 网关共享 Claimed 状态位图 (1=已被某上下文认领，待 Complete 释放)
  reg [2:0] threshold0;   // Context 0 优先级门限 (仅 prio > threshold0 的源可触发)
  reg [2:0] threshold1;   // Context 1 优先级门限 (仅 prio > threshold1 的源可触发)

  // 电平网关核心逻辑：将 0-based irq_src[6:0] 对齐映射到 1-based pending[7:1]；
  // 已被 Claim 但尚未 Complete 的源被 ~claimed 临时屏蔽，避免同一中断被重复认领。
  wire [7:1] pending = irq_src & ~claimed;

  // --------------------------------------------------------------------------
  // Context 0 (M-mode) 3 级平衡二叉锦标赛树仲裁组合逻辑
  // --------------------------------------------------------------------------
  // Level 0 (资格过滤): 仅当源挂起、在 Context 0 使能且优先级严格大于 threshold0 时保留 prio，
  // 否则清零淘汰 (因 threshold0 >= 0，合法胜出优先级必在 1..7 之间，故 0 唯一表示“无资格”)。
  wire [2:0] c0p1 = (pending[1] && enable0[1] && (prio[1] > threshold0)) ? prio[1] : 3'd0;
  wire [2:0] c0p2 = (pending[2] && enable0[2] && (prio[2] > threshold0)) ? prio[2] : 3'd0;
  wire [2:0] c0p3 = (pending[3] && enable0[3] && (prio[3] > threshold0)) ? prio[3] : 3'd0;
  wire [2:0] c0p4 = (pending[4] && enable0[4] && (prio[4] > threshold0)) ? prio[4] : 3'd0;
  wire [2:0] c0p5 = (pending[5] && enable0[5] && (prio[5] > threshold0)) ? prio[5] : 3'd0;
  wire [2:0] c0p6 = (pending[6] && enable0[6] && (prio[6] > threshold0)) ? prio[6] : 3'd0;
  wire [2:0] c0p7 = (pending[7] && enable0[7] && (prio[7] > threshold0)) ? prio[7] : 3'd0;

  // Level 1 (两两初赛): 均采用左 >= 右，确保同优先级时低 ID 获胜；
  // 若左路胜出但左路为 0，说明左右两路均无有效中断，此时输出 ID 3'd0。
  wire       c0w12  = (c0p1 >= c0p2);
  wire [2:0] c0q12  = c0w12 ? c0p1 : c0p2;
  wire [2:0] c0id12 = c0w12 ? ((c0p1 != 3'd0) ? 3'd1 : 3'd0) : 3'd2;

  wire       c0w34  = (c0p3 >= c0p4);
  wire [2:0] c0q34  = c0w34 ? c0p3 : c0p4;
  wire [2:0] c0id34 = c0w34 ? ((c0p3 != 3'd0) ? 3'd3 : 3'd0) : 3'd4;

  wire       c0w56  = (c0p5 >= c0p6);
  wire [2:0] c0q56  = c0w56 ? c0p5 : c0p6;
  wire [2:0] c0id56 = c0w56 ? ((c0p5 != 3'd0) ? 3'd5 : 3'd0) : 3'd6;

  // Source 7 在第 1 级轮空，直接转换为 ID 7 或 0
  wire [2:0] c0id7  = (c0p7 != 3'd0) ? 3'd7 : 3'd0;

  // Level 2 (半决赛): 汇总 {1,2} vs {3,4} 与 {5,6} vs {7}
  wire       c0w14  = (c0q12 >= c0q34);
  wire [2:0] c0q14  = c0w14 ? c0q12 : c0q34;
  wire [2:0] c0id14 = c0w14 ? c0id12 : c0id34;

  wire       c0w57  = (c0q56 >= c0p7);
  wire [2:0] c0q57  = c0w57 ? c0q56 : c0p7;
  wire [2:0] c0id57 = c0w57 ? c0id56 : c0id7;

  // Level 3 (决赛): 得出 Context 0 最终胜出中断号 (0 表示无符合条件的待处理中断)
  wire [2:0] best_id0 = (c0q14 >= c0q57) ? c0id14 : c0id57;

  // --------------------------------------------------------------------------
  // Context 1 (S-mode) 3 级平衡二叉锦标赛树仲裁组合逻辑 (与 Context 0 完全同构)
  // --------------------------------------------------------------------------
  // Level 0 (资格过滤): 使用独立的 enable1 与 threshold1，与 M-mode 互不干扰
  wire [2:0] c1p1 = (pending[1] && enable1[1] && (prio[1] > threshold1)) ? prio[1] : 3'd0;
  wire [2:0] c1p2 = (pending[2] && enable1[2] && (prio[2] > threshold1)) ? prio[2] : 3'd0;
  wire [2:0] c1p3 = (pending[3] && enable1[3] && (prio[3] > threshold1)) ? prio[3] : 3'd0;
  wire [2:0] c1p4 = (pending[4] && enable1[4] && (prio[4] > threshold1)) ? prio[4] : 3'd0;
  wire [2:0] c1p5 = (pending[5] && enable1[5] && (prio[5] > threshold1)) ? prio[5] : 3'd0;
  wire [2:0] c1p6 = (pending[6] && enable1[6] && (prio[6] > threshold1)) ? prio[6] : 3'd0;
  wire [2:0] c1p7 = (pending[7] && enable1[7] && (prio[7] > threshold1)) ? prio[7] : 3'd0;

  // Level 1 (两两初赛): 同优先级按小 ID 胜出
  wire       c1w12  = (c1p1 >= c1p2);
  wire [2:0] c1q12  = c1w12 ? c1p1 : c1p2;
  wire [2:0] c1id12 = c1w12 ? ((c1p1 != 3'd0) ? 3'd1 : 3'd0) : 3'd2;

  wire       c1w34  = (c1p3 >= c1p4);
  wire [2:0] c1q34  = c1w34 ? c1p3 : c1p4;
  wire [2:0] c1id34 = c1w34 ? ((c1p3 != 3'd0) ? 3'd3 : 3'd0) : 3'd4;

  wire       c1w56  = (c1p5 >= c1p6);
  wire [2:0] c1q56  = c1w56 ? c1p5 : c1p6;
  wire [2:0] c1id56 = c1w56 ? ((c1p5 != 3'd0) ? 3'd5 : 3'd0) : 3'd6;

  wire [2:0] c1id7  = (c1p7 != 3'd0) ? 3'd7 : 3'd0;

  // Level 2 (半决赛)
  wire       c1w14  = (c1q12 >= c1q34);
  wire [2:0] c1q14  = c1w14 ? c1q12 : c1q34;
  wire [2:0] c1id14 = c1w14 ? c1id12 : c1id34;

  wire       c1w57  = (c1q56 >= c1p7);
  wire [2:0] c1q57  = c1w57 ? c1q56 : c1p7;
  wire [2:0] c1id57 = c1w57 ? c1id56 : c1id7;

  // Level 3 (决赛): 得出 Context 1 (Linux S-mode) 最终胜出中断号
  wire [2:0] best_id1 = (c1q14 >= c1q57) ? c1id14 : c1id57;

  // 4 MB 地址窗口内偏移 (addr[21:0]) 与单拍有效事务门控
  wire [21:0] off    = addr[21:0];
  wire        do_req = req && !ack;

  // --------------------------------------------------------------------------
  // 主时序块：中断输出打拍、MMIO 配置读写与 Claim/Complete 原子握手
  // --------------------------------------------------------------------------
  integer i;
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ack        <= 1'b0;
      rdata      <= 32'd0;
      irq_ext    <= 1'b0;
      irq_sext   <= 1'b0;
      enable0    <= 7'd0;
      enable1    <= 7'd0;
      claimed    <= 7'd0;
      threshold0 <= 3'd0;
      threshold1 <= 3'd0;
      for (i = 1; i <= 7; i = i + 1) prio[i] <= 3'd0;
    end
    else begin
      // 1) 单拍总线应答
      ack      <= do_req;

      // 2) 寄存两路中断输出，切断“外设 -> PLIC 优先级树 -> CPU 陷阱向量”的组合关键路径
      irq_ext  <= (best_id0 != 3'd0);
      irq_sext <= (best_id1 != 3'd0);

      // 3) MMIO 寄存器读写与网关 Claim/Complete 状态更新
      if (do_req) begin
        if (we) begin
          rdata <= 32'd0;
          // Source 1..7 优先级寄存器: +0x000004 (ID 1) .. +0x00001C (ID 7), 索引即 off[4:2]
          if ((off >= 22'h000004) && (off <= 22'h00001C) && (off[1:0] == 2'b00)) begin
            prio[off[4:2]] <= wdata[2:0];
          end
          // Context 0 (M-mode) Enable 位图: bit 0 对应保留的 Source 0，故仅锁存 wdata[7:1]
          else if (off == 22'h002000) begin
            enable0 <= wdata[7:1];
          end
          // Context 1 (S-mode) Enable 位图
          else if (off == 22'h002080) begin
            enable1 <= wdata[7:1];
          end
          // Context 0 / Context 1 优先级阈值 (3-bit)
          else if (off == 22'h200000) begin
            threshold0 <= wdata[2:0];
          end
          else if (off == 22'h201000) begin
            threshold1 <= wdata[2:0];
          end
          else if (off == 22'h200004) begin
            // Context 0 Complete: 仅当写入合法 Source ID (1..7 且高 29 位为 0) 时释放 claimed
            if ((wdata[2:0] >= 3'd1) && (wdata[2:0] <= 3'd7) && (wdata[31:3] == 29'd0)) begin
              claimed[wdata[2:0]] <= 1'b0;
            end
          end
          else if (off == 22'h201004) begin
            // Context 1 Complete: 释放网关屏蔽，允许该电平源在仍有事件时重新触发中断
            if ((wdata[2:0] >= 3'd1) && (wdata[2:0] <= 3'd7) && (wdata[31:3] == 29'd0)) begin
              claimed[wdata[2:0]] <= 1'b0;
            end
          end
        end
        else begin
          // ---- 读操作译码 ----
          if ((off >= 22'h000004) && (off <= 22'h00001C) && (off[1:0] == 2'b00)) begin
            rdata <= {29'd0, prio[off[4:2]]};
          end
          else if (off == 22'h001000) begin
            // Pending 位图：bit 0 恒补 0 (Source 0 保留)，bit[7:1] 映射 Source 1..7
            rdata <= {24'd0, pending, 1'b0};
          end
          else if (off == 22'h002000) begin
            rdata <= {24'd0, enable0, 1'b0};
          end
          else if (off == 22'h002080) begin
            rdata <= {24'd0, enable1, 1'b0};
          end
          else if (off == 22'h200000) begin
            rdata <= {29'd0, threshold0};
          end
          else if (off == 22'h201000) begin
            rdata <= {29'd0, threshold1};
          end
          else if (off == 22'h200004) begin
            // Context 0 Claim (读副作用): 返回当前锦标赛树胜出 ID 并原子置位 claimed[best_id0]
            rdata <= {29'd0, best_id0};
            if (best_id0 != 3'd0) begin
              claimed[best_id0] <= 1'b1;
            end
          end
          else if (off == 22'h201004) begin
            // Context 1 Claim (读副作用): Linux irq-sifive-plic 在 S-mode ISR 入口读取此地址
            rdata <= {29'd0, best_id1};
            if (best_id1 != 3'd0) begin
              claimed[best_id1] <= 1'b1;
            end
          end
          else begin
            rdata <= 32'd0;
          end
        end
      end
    end
  end

endmodule
