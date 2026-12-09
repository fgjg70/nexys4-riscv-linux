`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// core.v — 裸机独立测试包装层（rv32_cpu + 片上 BRAM imem/dmem + 外部 MMIO）
// ============================================================================
// 【模块定位（独立裸核测试包装 vs 完整 rv32_soc Linux 系统对比）】
//   本模块是向后兼容的裸机 CPU 顶层包装，端口与历史单元测试平台 (tb_core /
//   tb_soc / tb_sw) 及简易外设子系统 (mmio_subsys.v) 保持 100% 兼容：
//     - 本模块 (core.v)：
//         * 禁用 S/U 特权态与 Sv32 MMU (ENABLE_SU = 0，仅运行 M-mode)；
//         * 直连片上 16 KB BRAM imem (0x8000_0000) 与 16 KB BRAM dmem (0x9000_0000)，
//           无 Cache 缺失 (ibus_valid 恒 1、dbus_stall 恒 0、L0D 禁能)；
//         * 内置本地 64 位计数寄存器 local_mtime 充当 CSR time/timeh 时间源；
//         * 非 DMEM 数据访问全部转发到简易外部 MMIO 总线 ext_* (0xA000_0000 段)。
//     - 完整 Linux SoC (rtl/soc/rv32_soc.v)：
//         * 直接例化 rv32_cpu (ENABLE_SU = 1)，外挂 Sv32 MMU (ITLB/DTLB/PTW)、
//           L1 I-Cache、L1 D-Cache + L0D 快读、AXI DDR2 128 MB 统一主存、BootROM、
//           标准 SiFive CLINT、PLIC、NS16550A、SPI SD、VGA、OV5640、GPIO 与 PS/2。
//
// 【内部互连架构图】
//                    +-------------------------------------------------+
//                    |                 rv32_cpu (u_cpu)                |
//                    |   ENABLE_SU=0, RESET_PC=0x8000_0000, M-mode     |
//                    +---+--------------------+--------------------+---+
//                        | ibus (addr/hold)   | dbus (re/we/addr)  ^ mtime_i
//                        v                    |                    |
//                 +-------------+             |             +------+------+
//                 | ibus_hold ? |             |             | local_mtime |
//                 | dbg_pc:addr |             |             |  (64b 自增) |
//                 +------+------+             |             +-------------+
//                        |                    |
//                        v                    +---> 地址译码 sel_dmem
//                 +-------------+             |     [0x9000_0000..0x9000_3FFF]
//                 | imem (16KB) |             |            |
//                 | 同步 1 拍   |       +-----+----+       +------+
//                 | BRAM 读出   |       v          v              v
//                 +------+------+  +--------+  +--------+   +-----------+
//                        |         |  dmem  |  | ext_*  |   | sel_dmem_r|
//                        |         | (16KB) |  | 外部   |   | (打 1 拍) |
//                        +-> rdata | 1拍BRAM|  | MMIO   |   +-----+-----+
//                                  +---+----+  +---+----+         |
//                                      |           v (打 1 拍对齐) |
//                                      |      ext_rdata_r         |
//                                      +--------->[ 2:1 MUX ]<----+
//                                                     |
//                                                     v dmem_rdata_g -> u_cpu.dbus_rdata
//
// 【关键时序适配细节】
//   1) `imem_addr = ibus_hold ? dbg_pc : ibus_addr`：
//      由于普通 BRAM imem 不具备 I-Cache 的内部输出冻结引脚，当流水线停顿且
//      u_cpu 拉高 ibus_hold 时，必须把当前 dbg_pc 回送给 imem 使其下一拍重读
//      同一条指令，防止 ibus_addr (提前预取的 pc_adv) 覆盖正在停顿的 ID 指令！
//   2) `sel_dmem_r` 与 `ext_rdata_r`（1 拍响应相位对齐）：
//      片上 dmem 是 1 拍同步读 BRAM（周期 N 给地址 -> 周期 N+1 才出 dmem_rdata），
//      而旧版外部 mmio_subsys.v 为 0 拍组合读（周期 N 出 ext_rdata）。因此本模块将
//      sel_dmem 与 ext_rdata 同步打 1 拍后再做二选一，使两条读路径统一在周期 N+1
//      返回给 rv32_cpu，完美契合 u_cpu 的 1 拍 dbus 接口规范。
// ============================================================================

module core (
  // 时钟与异步高有效复位
  input  wire        clk,            // 系统主时钟
  input  wire        rst,            // 异步高有效复位

  // 调试观测接口（透传自 u_cpu，供 tb_core / tb_soc 实时检查执行轨迹）
  output wire [31:0] dbg_pc,         // 当前 IF 段 PC
  output wire [31:0] dbg_id_pc,      // 当前 ID 段 PC
  output wire [31:0] dbg_instr,      // 当前 ID 段 32-bit 指令字
  output wire        dbg_illegal,    // 未捕获非法指令哨兵标志
  input  wire [4:0]  dbg_raddr,      // 寄存器堆调试读地址
  output wire [31:0] dbg_rdata,      // 寄存器堆调试读数据

  output wire        dbg_mem_we,     // 有效数据写脉冲 (dbus_we && wstrb!=0)
  output wire [31:0] dbg_mem_addr,   // 数据访存地址
  output wire [31:0] dbg_mem_wdata,  // 数据写内容

  output wire        dbg_stall,      // 流水线停顿状态观测
  output wire        dbg_redirect,   // 分支误预测重定向观测

  // 外部简易 MMIO 总线（所有落于 DMEM 范围之外的数据访存均路由至此）
  output wire        ext_we,         // 外部 MMIO 写使能
  output wire        ext_re,         // 外部 MMIO 读使能
  output wire [31:0] ext_addr,       // 外部 MMIO 地址 (0xA000_xxxx)
  output wire [31:0] ext_wdata,      // 外部 MMIO 写数据
  output wire [3:0]  ext_wstrb,      // 外部 MMIO 字节写掩码
  input  wire [31:0] ext_rdata,      // 外部 MMIO 组合读返回数据（内部打 1 拍对齐）

  // 外部定时器中断输入（高电平有效，接入 u_cpu 的 mip.MTIP）
  input  wire        irq_timer
);

  // --------------------------------------------------------------------------
  // 一、内部总线互连信号
  // --------------------------------------------------------------------------
  wire        ibus_req, ibus_kill, ibus_hold;
  wire [31:0] ibus_addr, imem_rdata;
  // 停顿期间 (ibus_hold=1) 回送当前 dbg_pc 让同步 BRAM 保持原指令字稳定输出
  wire [31:0] imem_addr = ibus_hold ? dbg_pc : ibus_addr;
  wire        dbus_re, dbus_we;
  wire [31:0] dbus_addr, dbus_wdata;
  wire [3:0]  dbus_wstrb;
  wire [31:0] dmem_rdata, dmem_rdata_g;
  wire        fencei_req;

  // --------------------------------------------------------------------------
  // 二、本地 64 位自由运行计数器（为 CSR time/timeh 提供时间源，兼容无 CLINT 裸机仿真）
  // --------------------------------------------------------------------------
  reg [63:0] local_mtime;
  always @(posedge clk or posedge rst) begin
    if (rst) local_mtime <= 64'd0;
    else     local_mtime <= local_mtime + 64'd1;
  end

  // --------------------------------------------------------------------------
  // 三、DMEM / 外部 MMIO 地址译码与 1 拍读数据相位对齐
  //     - 地址落入 [DMEM_BASE, DMEM_BASE + DMEM_BYTES) 访问片上 dmem BRAM；
  //     - 其余地址转发至外部 MMIO 总线 ext_*；
  //     - 将组合 ext_rdata 与选择位 sel_dmem 同步寄存 1 拍，与 dmem BRAM 1 拍读延迟严格对齐。
  // --------------------------------------------------------------------------
  wire sel_dmem  = (dbus_addr >= `DMEM_BASE) && (dbus_addr < (`DMEM_BASE + `DMEM_BYTES));
  wire dmem_we_g = dbus_we && sel_dmem;

  reg        sel_dmem_r;
  reg [31:0] ext_rdata_r;
  always @(posedge clk) begin
    ext_rdata_r <= ext_rdata;
    sel_dmem_r  <= sel_dmem;
  end
  assign dmem_rdata_g = sel_dmem_r ? dmem_rdata : ext_rdata_r;

  // 外部 MMIO 写使能额外要求字节掩码非零，过滤空写脉冲
  assign ext_we    = dbus_we && !sel_dmem && (dbus_wstrb != 4'b0000);
  assign ext_re    = dbus_re && !sel_dmem;
  assign ext_addr  = dbus_addr;
  assign ext_wdata = dbus_wdata;
  assign ext_wstrb = dbus_wstrb;

  // --------------------------------------------------------------------------
  // 四、例化主处理器核 rv32_cpu（配置为纯 M-mode、零等待片上存储器模式）
  // --------------------------------------------------------------------------
  rv32_cpu #(
    .ENABLE_SU    (0),              // 关闭 S/U 特权级与 Sv32 MMU，精简裸机验证
    .RESET_PC     (`PC_RESET),      // 复位从 0x8000_0000 (imem 起始处) 取指
    .MTVEC_RESET  (32'h8000_0100),  // 裸机默认异常入口向量
    .BTB_IDX_BITS (7),              // 128 项分支目标缓冲
    .BTB_PC_TOP   (32)              // 完整 32 位地址标签比对
  ) u_cpu (
    .clk             (clk),
    .rst             (rst),
    // 指令总线：片上 BRAM 永不缺失、永不出错，ibus_valid 恒拉高
    .ibus_req        (ibus_req),
    .ibus_addr       (ibus_addr),
    .ibus_kill       (ibus_kill),
    .ibus_hold       (ibus_hold),
    .ibus_rdata      (imem_rdata),
    .ibus_valid      (1'b1),
    .ibus_fault      (1'b0),
    .ibus_page_fault (1'b0),
    // 数据总线：片上 dmem + 外部 MMIO 均为单拍固定响应，无停顿无故障，关闭 L0D 快读
    .dbus_re         (dbus_re),
    .dbus_we         (dbus_we),
    .dbus_is_amo     (),
    .dbus_addr       (dbus_addr),
    .dbus_wdata      (dbus_wdata),
    .dbus_wstrb      (dbus_wstrb),
    .dbus_rdata      (dmem_rdata_g),
    .dbus_stall      (1'b0),
    .dbus_fault      (1'b0),
    .dbus_page_fault (1'b0),
    .dbus_l0_en      (),
    .dbus_l0_addr    (),
    .dbus_fast_hit   (1'b0),
    .dbus_fast_rdata (32'd0),
    // 无 Cache / 无 MMU：FENCE.I 与 SFENCE.VMA 完成握手恒置 1 立即放行
    .fencei_req      (fencei_req),
    .fencei_done     (1'b1),
    .sfence_req      (),
    .sfence_vaddr    (),
    .satp_flush      (),
    .sfence_done     (1'b1),
    .mmu_priv        (),
    .mmu_satp        (),
    .mmu_i_xlate_en  (),
    .mmu_sum         (),
    .mmu_mxr         (),
    .mmu_mprv        (),
    .mmu_mpp         (),
    // 时间基准与中断：本地计数喂给 time/timeh，外部仅引出定时器中断 irq_timer
    .mtime_i         (local_mtime),
    .irq_sw          (1'b0),
    .irq_timer       (irq_timer),
    .irq_ext         (1'b0),
    .irq_sext        (1'b0),
    // 调试观测端口直连顶层输出
    .dbg_pc          (dbg_pc),
    .dbg_id_pc       (dbg_id_pc),
    .dbg_instr       (dbg_instr),
    .dbg_illegal     (dbg_illegal),
    .dbg_raddr       (dbg_raddr),
    .dbg_rdata       (dbg_rdata),
    .dbg_mem_we      (dbg_mem_we),
    .dbg_mem_addr    (dbg_mem_addr),
    .dbg_mem_wdata   (dbg_mem_wdata),
    .dbg_stall       (dbg_stall),
    .dbg_redirect    (dbg_redirect)
  );

  // --------------------------------------------------------------------------
  // 五、例化片上 16 KB 指令 BRAM 与 16 KB 数据 BRAM
  // --------------------------------------------------------------------------
  imem #(.BASE(`IMEM_BASE), .BYTES(`IMEM_BYTES)) u_imem (
    .clk   (clk),
    .addr  (imem_addr),
    .rdata (imem_rdata)
  );

  dmem #(.BASE(`DMEM_BASE), .BYTES(`DMEM_BYTES)) u_dmem (
    .clk   (clk),
    .addr  (dbus_addr),
    .wdata (dbus_wdata),
    .wstrb (dbus_wstrb),
    .we    (dmem_we_g),
    .rdata (dmem_rdata)
  );

endmodule
