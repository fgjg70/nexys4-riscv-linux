`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : csr_file.v — M/S/U 特权级 CSR 寄存器堆 + 陷阱委托 + Zicntr + 向量入口
// 所属层级 : rv32_cpu.v -> EX 执行段 -> u_csr (纯 Verilog-2001/2005)
// ----------------------------------------------------------------------------
// 【模块定位与上下游连接】
//   - 上游 (rv32_cpu EX 段): 接收 Zicsr 读写请求 (csr_op_en/csr_wr_req/raddr/we/waddr/
//     wdata)、精确陷阱与返回请求 (trap_req/trap_cause/trap_is_irq/trap_exc_deleg/
//     trap_pc/trap_tval/mret_req/sret_req)、WB 退休脉冲 instret_inc、来自 CLINT 的
//     64-bit 实时时钟 mtime_i，以及来自 CLINT/PLIC 的 4 路中断电平 (irq_sw/irq_timer/
//     irq_ext/irq_sext)；
//   - 下游 (rv32_cpu & MMU): 输出读数据 rdata、非法 CSR 访问标志 csr_illegal、陷阱与
//     xRET 跳转目标 (trap_enter/trap_vector/mret_pc/sret_pc)、异步中断仲裁结果
//     (irq_pending/irq_cause) 与 WFI 唤醒信号 wfi_wake、当前有效特权级 priv_o、
//     Sv32 页表基址 satp_o、0-LUT 取指翻译快路使能 i_xlate_en_o，以及全部 MMU/陷阱
//     权限位 (SUM/MXR/MPRV/MPP/TVM/TW/TSR) 与 medeleg_o。
//   - 双模式兼容参数 ENABLE_SU:
//       * ENABLE_SU = 1 (默认, Linux Sv32 SoC): 完整 M/S/U 三级特权、全部 S-mode CSR、
//         medeleg/mideleg 委托、satp、SRET、MPRV/SUM/MXR/TVM/TW/TSR、misa.S/U=1，
//         100% 满足 OpenSBI v1.x + 主线 Linux v6.x 规范要求；
//       * ENABLE_SU = 0 (legacy core.v): 退化为纯 M-mode (priv 恒 M, MPP 恒 2'b11,
//         misa=0x4000_1101)，保障原有裸机测试集零回归。
//
// 【核心架构机制与 100 MHz 时序优化要点】
//   1) M/S/U 三级特权状态机与 0-LUT 寄存态取指翻译使能 (i_xlate_en_r):
//      - 任何改变 priv 或 satp[31] 的边沿 (trap / MRET / SRET / 写 satp) 均同步更新
//        i_xlate_en_r <= satp[31] && (next_priv != PRIV_M)，让 VIPT I-Cache 直接由 FF
//        驱动虚实翻译使能，零组合逻辑开销！
//   2) mstatus / sstatus、mip / sip、mie / sie 共享物理寄存器视图:
//      - sstatus 是 mstatus 的 S-mode 受限子集视图 (仅暴露 MXR/SUM/SPP/SPIE/SIE)，
//        物理上共享同一组触发器，避免双份同步一致性隐患；
//      - sip = mip & mideleg、sie = mie & mideleg；按 Priv Spec §4.1.3，写 sip 仅允许
//        修改已委托的 SSIP，写 sie 仅允许修改已委托的 SSIE/STIE/SEIE；且硬件与软件
//        SEIP 相或 (seip_eff = mip_seip_sw || irq_sext) 符合 Spec §3.1.9 要求。
//   3) Round 6 四库并行 CSR 读出多路器 (5 级 LUT6 -> 3 级 LUT6):
//      - 按地址高 4 位 raddr[11:8] (r_hi) 将全部 CSR 拆为 4 个并行子库:
//        4'h1 (S-mode) / 4'h3 (M-mode) / 4'hB,4'hC (计数器) / 4'hF (只读 ID)，各库按
//        r_lo 并行查表后在末级 4:1 选出；存在性校验 exists_s/m/cnt/id 同步 4 库并行；
//      - Round 6B 同步异常委托预译码: 导出 medeleg_o 供 rv32_cpu.v 与原因码并行选通
//        trap_exc_deleg，并对 trap_deleg / we_active / waddr_eff 施加 max_fanout 限扇出。
//   4) RISC-V Priv Spec §3.1.9 严格中断仲裁优先级与 WFI 唤醒:
//      - 优先级: M-destined (MEI > MSI > MTI > 未委托 SEI > 未委托 SSI > 未委托 STI)
//                > S-destined (已委托 SEI > 已委托 SSI > 已委托 STI)；
//      - 全局使能: M 目标中断在 priv!=M 时无条件开启，在 M 态看 MIE；S 目标中断在 U 态
//        无条件开启，在 S 态看 SIE，在 M 态恒禁止 (绝不抢占 M-mode!)；
//      - WFI 唤醒 (wfi_wake): 严格遵照规范无视全局 MIE/SIE 与委托，只要任一 (mip & mie)!=0
//        即唤醒停顿中的 WFI 指令。
//   5) TVM / TW / TSR 与 Zicntr (mcounteren / scounteren) 权限陷阱:
//      - TVM=1: S-mode 读写 satp 由本模块 csr_tvm_bad 触发非法指令，SFENCE.VMA 由 rv32_cpu 拦截；
//      - TW=1 / TSR=1: 导出 mstatus_tw / mstatus_tsr 供 rv32_cpu 拦截 S-mode 的 WFI / SRET；
//      - mcounteren / scounteren ([0]=CY, [1]=TM, [2]=IR): S-mode 读 cycle/time/instret 需
//        mcounteren 放行，U-mode 需 mcounteren & scounteren 同时放行，否则置 csr_illegal。
//
// 【ASCII 特权级转换状态机与 mstatus/sstatus 共享位图】
//
//                    ┌─────────────── rst (上电默认进入 M) ───────────────┐
//                    ▼                                                    │
//             +-------------+   MRET (priv<=MPP, MIE<=MPIE, MPP<=U)       │
//             |   M-mode    | ───────────────────────────────────────┐    │
//             | (priv=2'b11)| ◄── trap (!trap_deleg) ──────────────┐ │    │
//             +-------------+                                      │ │    │
//                    │ MRET (MPP==S)                               │ ▼    │
//                    ▼                                             │┌───────┐
//             +-------------+   SRET (priv<={0,SPP}, SIE<=SPIE)    ││ U-mode│
//             |   S-mode    | ────────────────────────────────────►││(2'b00)│
//             | (priv=2'b01)| ◄── trap (trap_deleg, priv!=M) ──────┴┴───────┘
//             +-------------+
//
//   mstatus[31:0] 与 sstatus[31:0] 共享物理位布局 (* 标记为 sstatus 可见位):
//     bit: 22  21  20  19* 18* 17  [12:11]  8*   7    5*   3    1*
//          TSR TW  TVM MXR SUM MPRV  MPP   SPP MPIE SPIE MIE  SIE
// ============================================================================

module csr_file #(
  // --------------------------------------------------------------------------
  // 参数配置
  // --------------------------------------------------------------------------
  parameter        ENABLE_SU   = 1,          // 1=完整 M/S/U 特权 (Linux SoC); 0=纯 M-mode 兼容模式
  parameter [31:0] MTVEC_RESET = 32'h8000_0100, // 复位后默认机器态陷阱入口地址
  parameter [31:0] MISA_VALUE  = 32'd0       // 0=按 A_DIS 与 ENABLE_SU 自动拼装 misa; 非 0=强制覆盖
)(
  // ---- 全局时钟与异步复位 ----
  input  wire        clk,                    // CPU 主时钟 (100 MHz 上升沿)
  input  wire        rst,                    // 异步高有效全局复位

  // ---- Zicsr 读口与非法访问判定 (EX 级组合) ----
  input  wire        csr_op_en,              // 1 = 当前 EX 指令为有效 CSR 指令 (未遇 redir_kill)
  input  wire        csr_wr_req,             // 1 = 存在写意图 (CSRRW/I 恒 1; CSRRS/C 仅 rs1/uimm!=0)
  input  wire [11:0] raddr,                  // 12-bit CSR 读地址
  output reg  [31:0] rdata,                  // 4-Bank 并行读出的 32-bit CSR 原值
  output wire        csr_illegal,            // 1 = 不存在/写只读/特权不足/TVM拦截/计数器禁读 -> 非法异常

  // ---- Zicsr 写口 (同步上升沿写入，优先级低于 trap/mret/sret) ----
  input  wire        we,                     // 写使能 (上游已按特权级、stall、bus_fault 门控)
  input  wire [1:0]  csr_cmd,                // CSR 操作编码 (01=RW, 10=RS, 11=RC，专供 mip.SEIP 软件位独立更新)
  input  wire        csr_src_seip,           // CSR 源操作数 bit[9] (防止 CSRRS/C 将硬件 irq_sext 锁存进 mip_seip_sw)
  input  wire [11:0] waddr,                  // 12-bit CSR 写地址
  input  wire [31:0] wdata,                  // 经 RW/RS/RC 运算后的待写入新值

  // ---- 精确陷阱进入与向量化跳转控制 ----
  input  wire        trap_req,               // 1 = 本拍触发同步异常或异步中断 (最高优先)
  input  wire [4:0]  trap_cause,             // 5-bit 原因码: [4]=1 中断 / 0 异常, [3:0]=标准码值
  input  wire        trap_is_irq,            // 1 = 异步中断陷阱; 0 = 同步异常陷阱
  input  wire        trap_exc_deleg,         // 外部并行预译码好的同步异常 medeleg 委托结果
  input  wire [31:0] trap_pc,                // 保存入 mepc / sepc 的故障/被抢占指令 PC
  input  wire [31:0] trap_tval,              // 保存入 mtval / stval 的附加值 (故障地址或非法指令字)
  output wire        trap_enter,             // 陷阱进入确认 (= trap_req)
  output wire [31:0] trap_vector,            // 最终陷阱入口 PC (按委托选 mtvec/stvec 并含向量偏移)
  output wire [15:0] medeleg_o,              // 导出 medeleg 供 rv32_cpu.v 并行预译码同步异常委托

  // ---- MRET / SRET 陷阱返回控制 ----
  input  wire        mret_req,               // MRET 执行请求 (已校验处于 M-mode 且无停顿/异常)
  output wire        mret_taken,             // MRET 生效指示
  output wire [31:0] mret_pc,                // MRET 返回地址 (= mepc)

  input  wire        sret_req,               // SRET 执行请求 (已校验非 U-mode 且未触 TSR)
  output wire        sret_taken,             // SRET 生效指示
  output wire [31:0] sret_pc,                // SRET 返回地址 (= sepc)

  // ---- Zicntr 性能计数与 CLINT 实时时间输入 ----
  input  wire        instret_inc,            // WB 级每退休 1 条有效指令拉高 1 拍 (递加 minstret)
  input  wire [63:0] mtime_i,                // 来自外部 CLINT 的 64-bit mtime (映射至 time/timeh)

  // ---- 中断输入 (CLINT/PLIC) 与仲裁/WFI 唤醒输出 ----
  input  wire        irq_sw,                 // M-mode 软件中断电平 (CLINT msip -> mip.MSIP)
  input  wire        irq_timer,              // M-mode 定时中断电平 (CLINT mtip -> mip.MTIP)
  input  wire        irq_ext,                // M-mode 外部中断电平 (PLIC ctx0 -> mip.MEIP)
  input  wire        irq_sext,               // S-mode 外部中断电平 (PLIC ctx1 -> mip.SEIP 硬件部分)
  output wire        irq_pending,            // 1 = 存在满足当前特权与全局使能的可抢占中断
  output wire [4:0]  irq_cause,              // 最高优先级待响应中断编码 {1'b1, code[3:0]}
  output wire        wfi_wake,               // WFI 唤醒脉冲 (无视 MIE/SIE/委托，任一 mip&mie!=0 即为 1)

  // ---- 特权级与 Sv32 MMU / 陷阱拦截实时状态输出 ----
  output wire [1:0]  priv_o,                 // 当前有效特权级 (PRIV_U=00, PRIV_S=01, PRIV_M=11)
  output wire [31:0] satp_o,                 // Sv32 页表基址与模式寄存器 (ENABLE_SU=0 时恒 0)
  output wire        i_xlate_en_o,           // 寄存态取指翻译使能 (satp[31] && priv!=M, 0-LUT 供 VIPT I-Cache)
  output wire        mstatus_sum,            // Permit Supervisor User Memory access (S 态访问 U 页)
  output wire        mstatus_mxr,            // Make eXecutable Readable (可读可执行页)
  output wire        mstatus_mprv,           // Modify PRiVilege (M 态数据访存按 MPP 特权翻译)
  output wire [1:0]  mstatus_mpp,            // Machine Previous Privilege (MRET 目标 / MPRV 数据特权)
  output wire        mstatus_tvm,            // Trap Virtual Memory (S 态拦截 satp 与 SFENCE.VMA)
  output wire        mstatus_tw,             // Timeout Wait (S 态拦截 WFI)
  output wire        mstatus_tsr             // Trap SRET (S 态拦截 SRET)
);

  // --------------------------------------------------------------------------
  // 1) MISA 架构标识自动拼装
  //    bit[31:30]=2'b01 (MXL=32), bit12=M, bit8=I, bit0=A (受 A_DIS 控制),
  //    bit18=S (0x0004_0000), bit20=U (0x0010_0000) (受 ENABLE_SU 控制)
  // --------------------------------------------------------------------------
`ifndef A_DIS
  localparam [31:0] MISA_BASE = 32'h4000_1101; // RV32IMA
`else
  localparam [31:0] MISA_BASE = 32'h4000_1100; // RV32IM
`endif
  localparam [31:0] MISA_AUTO = (ENABLE_SU != 0) ? (MISA_BASE | 32'h0014_0000) : MISA_BASE;
  localparam [31:0] MISA_EFF  = (MISA_VALUE != 32'd0) ? MISA_VALUE : MISA_AUTO;

  // --------------------------------------------------------------------------
  // 2) 标准 RISC-V Privileged Spec v1.12 CSR 12-bit 地址表
  //    地址编码约定: [11:10]=2'b11 表示只读; [9:8] 表示最低要求特权级 (00=U,01=S,11=M)
  // --------------------------------------------------------------------------
  // S-mode CSR (r_hi = 4'h1)
  localparam [11:0] CSR_SSTATUS       = 12'h100;
  localparam [11:0] CSR_SIE           = 12'h104;
  localparam [11:0] CSR_STVEC         = 12'h105;
  localparam [11:0] CSR_SCOUNTEREN    = 12'h106;
  localparam [11:0] CSR_SENVCFG       = 12'h10A; // 只读恒 0 (OpenSBI/Linux 探测环境配置兼容)
  localparam [11:0] CSR_SSCRATCH      = 12'h140;
  localparam [11:0] CSR_SEPC          = 12'h141;
  localparam [11:0] CSR_SCAUSE        = 12'h142;
  localparam [11:0] CSR_STVAL         = 12'h143;
  localparam [11:0] CSR_SIP           = 12'h144;
  localparam [11:0] CSR_SATP          = 12'h180;

  // M-mode CSR (r_hi = 4'h3)
  localparam [11:0] CSR_MSTATUS       = 12'h300;
  localparam [11:0] CSR_MISA          = 12'h301;
  localparam [11:0] CSR_MEDELEG       = 12'h302;
  localparam [11:0] CSR_MIDELEG       = 12'h303;
  localparam [11:0] CSR_MIE           = 12'h304;
  localparam [11:0] CSR_MTVEC         = 12'h305;
  localparam [11:0] CSR_MCOUNTEREN    = 12'h306;
  localparam [11:0] CSR_MENVCFG       = 12'h30A; // 只读恒 0 (Sv32 无扩展环境位)
  localparam [11:0] CSR_MSTATUSH      = 12'h310; // RV32 专属高半部 (恒 0: 小端无大端切换)
  localparam [11:0] CSR_MENVCFGH      = 12'h31A; // RV32 专属高半部 (恒 0)
  localparam [11:0] CSR_MCOUNTINHIBIT = 12'h320;
  localparam [11:0] CSR_MSCRATCH      = 12'h340;
  localparam [11:0] CSR_MEPC          = 12'h341;
  localparam [11:0] CSR_MCAUSE        = 12'h342;
  localparam [11:0] CSR_MTVAL         = 12'h343;
  localparam [11:0] CSR_MIP           = 12'h344;

  // M-mode 可读写性能计数器 (r_hi = 4'hB)
  localparam [11:0] CSR_MCYCLE        = 12'hB00;
  localparam [11:0] CSR_MINSTRET      = 12'hB02;
  localparam [11:0] CSR_MCYCLEH       = 12'hB80;
  localparam [11:0] CSR_MINSTRETH     = 12'hB82;

  // U/S-mode 只读 Zicntr 影子计数器 (r_hi = 4'hC, 受 mcounteren/scounteren 管控)
  localparam [11:0] CSR_CYCLE         = 12'hC00;
  localparam [11:0] CSR_TIME          = 12'hC01;
  localparam [11:0] CSR_INSTRET       = 12'hC02;
  localparam [11:0] CSR_CYCLEH        = 12'hC80;
  localparam [11:0] CSR_TIMEH         = 12'hC81;
  localparam [11:0] CSR_INSTRETH      = 12'hC82;

  // M-mode 只读厂商与实现标识 (r_hi = 4'hF)
  localparam [11:0] CSR_MVENDORID     = 12'hF11;
  localparam [11:0] CSR_MARCHID       = 12'hF12;
  localparam [11:0] CSR_MIMPID        = 12'hF13; // 固定返回 32'h0001_0000
  localparam [11:0] CSR_MHARTID       = 12'hF14; // 单核 Hart 0 (恒 0)
  localparam [11:0] CSR_MCONFIGPTR    = 12'hF15; // 无配置结构指针 (恒 0)

  // mstatus 关键位索引
  localparam MSTATUS_SIE  = 1;
  localparam MSTATUS_MIE  = 3;
  localparam MSTATUS_SPIE = 5;
  localparam MSTATUS_MPIE = 7;
  localparam MSTATUS_SPP  = 8;
  localparam MSTATUS_MPRV = 17;
  localparam MSTATUS_SUM  = 18;
  localparam MSTATUS_MXR  = 19;
  localparam MSTATUS_TVM  = 20;
  localparam MSTATUS_TW   = 21;
  localparam MSTATUS_TSR  = 22;

  // mip / mie / sip / sie 标准中断位索引
  localparam BIT_SSIP = 1;
  localparam BIT_MSIP = 3;
  localparam BIT_STIP = 5;
  localparam BIT_MTIP = 7;
  localparam BIT_SEIP = 9;
  localparam BIT_MEIP = 11;

  // medeleg 合法 WARL 掩码 = 16'b1011_0011_1111_1111 (16'hB3FF):
  //   按规范严禁委托 ECALL_M (bit11) 以及保留异常号 bit10 / bit14，其余 0..9,12,13,15 可委托
  localparam [15:0] MEDELEG_MASK = 16'hB3FF;
  // mideleg 合法 WARL 掩码 = 12'b0010_0010_0010 (12'h222):
  //   按规范仅 S-mode 三类中断 SSIP(1) / STIP(5) / SEIP(9) 允许委托，M 中断绝不可委托
  localparam [11:0] MIDELEG_MASK = 12'h222;

  // --------------------------------------------------------------------------
  // 3) 物理状态寄存器定义
  //    注意: 保留 st_mie / st_mpie / st_mpp 命名以兼容 sim/tb_soc.v 层次化探针
  // --------------------------------------------------------------------------
  reg [1:0]  priv;                           // 当前特权级 (复位 PRIV_M=2'b11)
  reg        st_sie;                         // mstatus[1]  / sstatus[1] : S 态全局中断使能
  reg        st_mie;                         // mstatus[3]               : M 态全局中断使能
  reg        st_spie;                        // mstatus[5]  / sstatus[5] : 陷入 S 前的 SIE 备份
  reg        st_mpie;                        // mstatus[7]               : 陷入 M 前的 MIE 备份
  reg        st_spp;                         // mstatus[8]  / sstatus[8] : 陷入 S 前的特权级 (0=U, 1=S)
  reg [1:0]  st_mpp;                         // mstatus[12:11]           : 陷入 M 前的特权级 (00/01/11)
  reg        st_mprv;                        // mstatus[17]              : M 态数据访存采用 MPP 权限
  reg        st_sum;                         // mstatus[18] / sstatus[18]: 允许 S 态读写 U 页
  reg        st_mxr;                         // mstatus[19] / sstatus[19]: 允许读仅可执行 (X) 页
  reg        st_tvm;                         // mstatus[20]              : 拦截 S 态访问 satp/SFENCE.VMA
  reg        st_tw;                          // mstatus[21]              : 拦截 S 态执行 WFI
  reg        st_tsr;                         // mstatus[22]              : 拦截 S 态执行 SRET

  reg [15:0] medeleg;                        // 异常委托掩码 (1 = 委托给 S-mode 处理)
  reg [11:0] mideleg;                        // 中断委托掩码 (仅 bit 9/5/1 有效)
  reg [31:0] mtvec;                          // M 态陷阱入口向量 ([31:2]=BASE, [1:0]=00 Direct / 01 Vectored)
  reg [2:0]  mcounteren;                     // M 态放行计数器给 S/U 态: [0]=CY, [1]=TM, [2]=IR
  reg        inhibit_cy;                     // mcountinhibit[0]: 1 = 暂停 mcycle 递增
  reg        inhibit_ir;                     // mcountinhibit[2]: 1 = 暂停 minstret 递增
  reg [31:0] mscratch;                       // M 态暂存寄存器 (OpenSBI 上下文切换栈指针)
  reg [31:0] mepc;                           // M 态异常返回 PC (IALIGN=32 低 2 位恒 0)
  reg [31:0] mcause;                         // M 态陷阱原因 ([31]=中断标志, [30:0]=原因码)
  reg [31:0] mtval;                          // M 态陷阱附加值 (故障虚址 / 非法指令字 / 0)
  reg        ie_ssie, ie_msie, ie_stie, ie_mtie, ie_seie, ie_meie; // mie 各独立中断使能位
  reg        mip_ssip, mip_stip, mip_seip_sw;// 可软件写挂起位 (OpenSBI 注入 S 态软/定时/外部中断)

  // S-mode 专属寄存器 (Linux 内核异常/页表核心状态)
  reg [31:0] stvec;                          // S 态陷阱入口向量 (Direct / Vectored)
  reg [2:0]  scounteren;                     // S 态放行计数器给 U 态: [0]=CY, [1]=TM, [2]=IR
  reg [31:0] sscratch;                       // S 态暂存寄存器 (Linux 用户/内核栈切换)
  reg [31:0] sepc;                           // S 态异常返回 PC (低 2 位恒 0)
  reg [31:0] scause;                         // S 态陷阱原因
  reg [31:0] stval;                          // S 态陷阱附加值 (Linux 缺页处理句柄核心输入)
  reg [31:0] satp;                           // Sv32 地址转换控制: [31]=MODE(1=Sv32), [30:22]=ASID(0), [21:0]=PPN
  reg        i_xlate_en_r;                   // 寄存态 satp[31] && (priv != M)，为 VIPT I-Cache 提供 0-LUT 快路使能

  reg [63:0] mcycle_cnt;                     // 64-bit 周期计数器 (mcycle / mcycleh / cycle / cycleh)
  reg [63:0] minstret_cnt;                   // 64-bit 退休指令计数器 (minstret / minstreth / instret / instreth)

  wire su_en = (ENABLE_SU != 0);

  // --------------------------------------------------------------------------
  // 4) 有效特权级、MMU 控制输出与 mstatus/sstatus/mip/sip/mie/sie 共享视图组装
  //    - seip_eff = mip_seip_sw || irq_sext: 按 Spec §3.1.9，M-mode 软件写 mip.SEIP 与
  //      外部中断控制器 PLIC 的 S 态中断线按逻辑“或”合并，软件写 0 不会清除外部硬件挂起！
  //    - sip_val / sie_val 严格由 mip_val / mie_val 与 mideleg 按位“与”得出，未委托的
  //      S 态中断位在 S-mode 视图中读取恒为 0。
  // --------------------------------------------------------------------------
  wire [1:0] priv_eff = su_en ? priv : `PRIV_M;
  assign priv_o       = priv_eff;
  assign satp_o       = su_en ? satp : 32'd0;
  assign i_xlate_en_o = su_en && i_xlate_en_r;
  assign mstatus_sum  = su_en && st_sum;
  assign mstatus_mxr  = su_en && st_mxr;
  assign mstatus_mprv = su_en && st_mprv;
  assign mstatus_mpp  = su_en ? st_mpp : `PRIV_M;
  assign mstatus_tvm  = su_en && st_tvm;
  assign mstatus_tw   = su_en && st_tw;
  assign mstatus_tsr  = su_en && st_tsr;

  // mstatus / sstatus / mip / mie / sip / sie 共享视图
  wire seip_eff = su_en && (mip_seip_sw || irq_sext);
  wire stip_eff = su_en && mip_stip;
  wire ssip_eff = su_en && mip_ssip;

  wire [31:0] mstatus_val = su_en
    ? {9'b0, st_tsr, st_tw, st_tvm, st_mxr, st_sum, st_mprv, 4'b0,
       st_mpp, 2'b0, st_spp, st_mpie, 1'b0, st_spie, 1'b0, st_mie, 1'b0, st_sie, 1'b0}
    : {19'b0, 2'b11, 3'b0, st_mpie, 3'b0, st_mie, 3'b0};

  wire [31:0] sstatus_val =
    {12'b0, st_mxr, st_sum, 9'b0, st_spp, 2'b0, st_spie, 3'b0, st_sie, 1'b0};

  wire [31:0] mip_val = {20'b0, irq_ext, 1'b0, seip_eff, 1'b0, irq_timer, 1'b0,
                         stip_eff, 1'b0, irq_sw, 1'b0, ssip_eff, 1'b0};
  wire [31:0] mie_val = {20'b0, ie_meie, 1'b0, (su_en && ie_seie), 1'b0, ie_mtie, 1'b0,
                         (su_en && ie_stie), 1'b0, ie_msie, 1'b0, (su_en && ie_ssie), 1'b0};
  wire [31:0] mideleg_ext = {20'b0, mideleg};
  wire [31:0] sip_val = mip_val & mideleg_ext;
  wire [31:0] sie_val = mie_val & mideleg_ext;

  // --------------------------------------------------------------------------
  // 5) 4-Bank 并行 CSR 读出多路器与并行存在性/权限校验 (Round 6 时序优化)
  //    【为什么按 raddr[11:8] 拆成 4 个独立子库】
  //    - 传统单一 40+ 项 12-bit case(raddr) 在 Artix-7 上会综合为 5 级串行 LUT6 选择树，
  //      严重拖慢 EX 段 csr_rdata -> ex_result -> EX/MEM 与 csr_wdata 路径；
  //    - 利用 RISC-V CSR 地址天然按功能域聚类在高 4 位 r_hi=raddr[11:8] 的特性，先在
  //      4 个小型独立子库中并行用 8-bit r_lo 查表 (仅 2 级 LUT6)，末级再按 r_hi 做
  //      单级 4:1 归并，总深度压至 3 级 LUT6！
  //        * Bank 1 (r_hi=4'h1)     : S-mode CSRs (rdata_s)
  //        * Bank 2 (r_hi=4'h3)     : M-mode CSRs (rdata_m)
  //        * Bank 3 (r_hi=4'hB/4'hC): 64-bit 性能与实时计数器 (rdata_cnt)
  //        * Bank 4 (r_hi=4'hF)     : 只读 ID (仅 mimpid=0xF13 返回 32'h0001_0000，余恒 0)
  // --------------------------------------------------------------------------
  wire [3:0] r_hi = raddr[11:8];
  wire [7:0] r_lo = raddr[7:0];

  reg [31:0] rdata_s, rdata_m, rdata_cnt;

  // Bank 1: S-mode CSR 子库 (senvcfg=0x10A 落入 default 返回 0)
  always @(*) begin
    case (r_lo)
      8'h00:   rdata_s = sstatus_val;
      8'h04:   rdata_s = sie_val;
      8'h05:   rdata_s = stvec;
      8'h06:   rdata_s = {29'b0, scounteren};
      8'h40:   rdata_s = sscratch;
      8'h41:   rdata_s = sepc;
      8'h42:   rdata_s = scause;
      8'h43:   rdata_s = stval;
      8'h44:   rdata_s = sip_val;
      8'h80:   rdata_s = satp;
      default: rdata_s = 32'd0;
    endcase
  end

  // Bank 2: M-mode CSR 子库 (menvcfg/mstatush/menvcfgh 均为规范恒 0，落入 default)
  always @(*) begin
    case (r_lo)
      8'h00:   rdata_m = mstatus_val;
      8'h01:   rdata_m = MISA_EFF;
      8'h02:   rdata_m = {16'b0, medeleg};
      8'h03:   rdata_m = {20'b0, mideleg};
      8'h04:   rdata_m = mie_val;
      8'h05:   rdata_m = mtvec;
      8'h06:   rdata_m = {29'b0, mcounteren};
      8'h20:   rdata_m = {29'b0, inhibit_ir, 1'b0, inhibit_cy};
      8'h40:   rdata_m = mscratch;
      8'h41:   rdata_m = mepc;
      8'h42:   rdata_m = mcause;
      8'h43:   rdata_m = mtval;
      8'h44:   rdata_m = mip_val;
      default: rdata_m = 32'd0;
    endcase
  end

  // Bank 3: 计数器子库 (同时服务 0xBxx 机器计数器与 0xCxx 用户只读影子计数器)
  //   编码规律: r_hi[0]=1 表示 0xB(M态，无 time), r_hi[0]=0 表示 0xC(U/S 影子，含 time);
  //             r_lo[7]=0 取低 32 位, r_lo[7]=1 取高 32 位; r_lo[1:0] 区分 00=cycle/01=time/10=instret
  always @(*) begin
    rdata_cnt = 32'd0;
    if (r_lo[6:2] == 5'd0) begin
      case ({r_hi[0], r_lo[7], r_lo[1:0]})
        4'b1_0_00, 4'b0_0_00: rdata_cnt = mcycle_cnt[31:0];
        4'b1_1_00, 4'b0_1_00: rdata_cnt = mcycle_cnt[63:32];
        4'b0_0_01:            rdata_cnt = mtime_i[31:0];
        4'b0_1_01:            rdata_cnt = mtime_i[63:32];
        4'b1_0_10, 4'b0_0_10: rdata_cnt = minstret_cnt[31:0];
        4'b1_1_10, 4'b0_1_10: rdata_cnt = minstret_cnt[63:32];
        default:              rdata_cnt = 32'd0;
      endcase
    end
  end

  // 末级 4:1 Bank 汇总选择
  always @(*) begin
    case (r_hi)
      4'h1:    rdata = rdata_s;
      4'h3:    rdata = rdata_m;
      4'hB,
      4'hC:    rdata = rdata_cnt;
      4'hF:    rdata = (r_lo == 8'h13) ? 32'h0001_0000 : 32'd0;
      default: rdata = 32'd0;
    endcase
  end

  // 4-Bank 并行存在性判定 (ENABLE_SU=0 时隐藏全部 S-mode CSR 与 medeleg/mideleg/menvcfg)
  wire exists_s = su_en && (r_hi == 4'h1) && (
      (r_lo == 8'h00) || (r_lo == 8'h04) || (r_lo == 8'h05) || (r_lo == 8'h06) ||
      (r_lo == 8'h0A) || (r_lo == 8'h40) || (r_lo == 8'h41) || (r_lo == 8'h42) ||
      (r_lo == 8'h43) || (r_lo == 8'h44) || (r_lo == 8'h80));
  wire exists_m = (r_hi == 4'h3) && (
      (r_lo == 8'h00) || (r_lo == 8'h01) || (r_lo == 8'h04) || (r_lo == 8'h05) ||
      (r_lo == 8'h06) || (r_lo == 8'h10) || (r_lo == 8'h20) || (r_lo == 8'h40) ||
      (r_lo == 8'h41) || (r_lo == 8'h42) || (r_lo == 8'h43) || (r_lo == 8'h44) ||
      (su_en && ((r_lo == 8'h02) || (r_lo == 8'h03) || (r_lo == 8'h0A) || (r_lo == 8'h1A))));
  wire exists_cnt =
      ((r_hi == 4'hB) && ((r_lo == 8'h00) || (r_lo == 8'h02) || (r_lo == 8'h80) || (r_lo == 8'h82))) ||
      ((r_hi == 4'hC) && ((r_lo == 8'h00) || (r_lo == 8'h01) || (r_lo == 8'h02) ||
                          (r_lo == 8'h80) || (r_lo == 8'h81) || (r_lo == 8'h82)));
  wire exists_id  = (r_hi == 4'hF) && (r_lo[7:3] == 5'b00010) && (r_lo[2:0] >= 3'd1) && (r_lo[2:0] <= 3'd5);
  wire csr_exists = exists_s || exists_m || exists_cnt || exists_id;

  // 五大非法 CSR 访问规则 (全部汇总为 csr_illegal -> EX 级 1 拍精确非法指令陷阱):
  //   1) !csr_exists          : 访问未实现 CSR 地址
  //   2) csr_ro && csr_wr_req : 试图写入只读 CSR (raddr[11:10]==2'b11 且 csr_wr_req==1)
  //   3) csr_priv_bad         : 当前特权级低于 CSR 要求级别 (priv_eff < raddr[9:8])
  //   4) csr_tvm_bad          : mstatus.TVM=1 时 S-mode 读或写 satp 均须触发非法指令
  //   5) csr_cnt_bad          : Zicntr 访问受限 (S 态看 mcounteren; U 态看 mcounteren & scounteren)
  wire csr_ro       = (raddr[11:10] == 2'b11);
  wire csr_priv_bad = su_en && (priv_eff < raddr[9:8]);
  wire csr_tvm_bad  = su_en && (priv_eff == `PRIV_S) && st_tvm && (raddr == CSR_SATP);

  // Zicntr 访问控制 (cycle/time/instret 在 S 受 mcounteren 管控，在 U 受 mcounteren & scounteren 管控)
  wire is_ucnt_cy = (raddr == CSR_CYCLE)   || (raddr == CSR_CYCLEH);
  wire is_ucnt_tm = (raddr == CSR_TIME)    || (raddr == CSR_TIMEH);
  wire is_ucnt_ir = (raddr == CSR_INSTRET) || (raddr == CSR_INSTRETH);
  wire is_ucnt    = is_ucnt_cy || is_ucnt_tm || is_ucnt_ir;
  wire ucnt_m_ok  = (is_ucnt_cy && mcounteren[0]) ||
                    (is_ucnt_tm && mcounteren[1]) ||
                    (is_ucnt_ir && mcounteren[2]);
  wire ucnt_s_ok  = (is_ucnt_cy && scounteren[0]) ||
                    (is_ucnt_tm && scounteren[1]) ||
                    (is_ucnt_ir && scounteren[2]);
  wire csr_cnt_bad = su_en && is_ucnt && (
      ((priv_eff == `PRIV_S) && !ucnt_m_ok) ||
      ((priv_eff == `PRIV_U) && !(ucnt_m_ok && ucnt_s_ok))
  );

  assign csr_illegal = csr_op_en && (!csr_exists || (csr_ro && csr_wr_req) ||
                                     csr_priv_bad || csr_tvm_bad || csr_cnt_bad);

  // --------------------------------------------------------------------------
  // 6) 中断仲裁 (RISC-V Priv Spec §3.1.9) 与 WFI 唤醒逻辑
  //    - 独立位使能 (mip & mie): en_mei/msi/mti/sei/ssi/sti；
  //    - WFI 唤醒 (wfi_wake): 严格按规范忽略全局 mstatus.MIE/SIE 与委托，只要任一
  //      (mip & mie) != 0 即解除 WFI 停顿，使处理器退休 WFI 并在下一条 PC+4 处
  //      按正常中断使能规则决定是否进入中断处理程序；
  //    - 全局使能与严格优先级链:
  //        M 目标 (m_glob_en): MEI(11) > MSI(3) > MTI(7) > 未委托 SEI(9) > SSI(1) > STI(5)
  //        S 目标 (s_glob_en): 已委托 SEI(9) > 已委托 SSI(1) > 已委托 STI(5)
  //      且任意 M 目标中断严格优先于所有 S 目标中断 (在 M 态 s_glob_en=0 绝不抢占!)。
  // --------------------------------------------------------------------------
  wire en_mei = ie_meie && irq_ext;
  wire en_msi = ie_msie && irq_sw;
  wire en_mti = ie_mtie && irq_timer;
  wire en_sei = su_en && ie_seie && seip_eff;
  wire en_ssi = su_en && ie_ssie && ssip_eff;
  wire en_sti = su_en && ie_stie && stip_eff;

  // WFI 唤醒无视全局 MIE/SIE 与委托，只要任一 (mip & mie) != 0 即唤醒
  assign wfi_wake = en_mei || en_msi || en_mti || en_sei || en_ssi || en_sti;

  wire m_glob_en = (priv_eff != `PRIV_M) || st_mie;
  wire s_glob_en = su_en && ((priv_eff == `PRIV_U) || ((priv_eff == `PRIV_S) && st_sie));

  // 目标为 M-mode 的可触发中断 (未委托的 S 中断亦路由至 M-mode)
  wire take_mei_m = m_glob_en && en_mei;
  wire take_msi_m = m_glob_en && en_msi;
  wire take_mti_m = m_glob_en && en_mti;
  wire take_sei_m = m_glob_en && en_sei && !mideleg[BIT_SEIP];
  wire take_ssi_m = m_glob_en && en_ssi && !mideleg[BIT_SSIP];
  wire take_sti_m = m_glob_en && en_sti && !mideleg[BIT_STIP];

  // 目标为 S-mode 的可触发中断 (在 M-mode 下 s_glob_en=0 绝不抢占)
  wire take_sei_s = s_glob_en && en_sei && mideleg[BIT_SEIP];
  wire take_ssi_s = s_glob_en && en_ssi && mideleg[BIT_SSIP];
  wire take_sti_s = s_glob_en && en_sti && mideleg[BIT_STIP];

  assign irq_pending = take_mei_m || take_msi_m || take_mti_m ||
                       take_sei_m || take_ssi_m || take_sti_m ||
                       take_sei_s || take_ssi_s || take_sti_s;

  // 严格遵循 Priv Spec §3.1.9 优先级编码输出 5-bit {1'b1, code[3:0]}
  assign irq_cause = take_mei_m ? {1'b1, `IRQ_EXT}
                   : take_msi_m ? {1'b1, `IRQ_SW}
                   : take_mti_m ? {1'b1, `IRQ_TIMER}
                   : take_sei_m ? {1'b1, `IRQ_SEIP}
                   : take_ssi_m ? {1'b1, `IRQ_SSIP}
                   : take_sti_m ? {1'b1, `IRQ_STIP}
                   : take_sei_s ? {1'b1, `IRQ_SEIP}
                   : take_ssi_s ? {1'b1, `IRQ_SSIP}
                   :              {1'b1, `IRQ_STIP};

  // --------------------------------------------------------------------------
  // 7) 陷阱委托决策与向量化入口计算 (Round 6B 关键路径剪枝)
  //    - 规范铁律: M-mode 下发生的任何陷阱均严禁向下委托给 S-mode，故必须门控 (priv_eff != PRIV_M)；
  //    - 同步异常委托位由外部 rv32_cpu.v 利用 medeleg_o 与各异常源并行预译码后经 trap_exc_deleg 送入，
  //      避免了在 csr_file 内部用 4-bit trap_cause 再做 16:1 串行索引 medeleg[trap_cause[3:0]]；
  //    - (* max_fanout = 16 *) 限制 trap_deleg 扇出，减少其驱动 trap_vector 与多组 sepc/mepc 的布线延迟；
  //    - 向量化模式 (mtvec/stvec[1:0]==2'b01): 仅异步中断跳转至 BASE + 4*cause，同步异常恒跳 BASE！
  // --------------------------------------------------------------------------
  assign medeleg_o = su_en ? medeleg : 16'd0;

  wire irq_to_m = take_mei_m || take_msi_m || take_mti_m ||
                  take_sei_m || take_ssi_m || take_sti_m;
  wire irq_to_s = !irq_to_m && (take_sei_s || take_ssi_s || take_sti_s);

  (* max_fanout = 16 *) wire trap_deleg =
      su_en && (priv_eff != `PRIV_M) && (trap_is_irq ? irq_to_s : trap_exc_deleg);

  wire [31:0] mtvec_base = {mtvec[31:2], 2'b00};
  wire [31:0] m_irq_vec  = mtvec_base + {26'b0, irq_cause[3:0], 2'b00};
  wire [31:0] m_trap_vec = (trap_is_irq && (mtvec[1:0] == 2'b01)) ? m_irq_vec : mtvec_base;

  wire [31:0] stvec_base = {stvec[31:2], 2'b00};
  wire [31:0] s_irq_vec  = stvec_base + {26'b0, irq_cause[3:0], 2'b00};
  wire [31:0] s_trap_vec = (trap_is_irq && (stvec[1:0] == 2'b01)) ? s_irq_vec : stvec_base;

  assign trap_enter  = trap_req;
  assign trap_vector = trap_deleg ? s_trap_vec : m_trap_vec;

  assign mret_taken  = mret_req;
  assign mret_pc     = mepc;
  assign sret_taken  = sret_req;
  assign sret_pc     = sepc;

  // --------------------------------------------------------------------------
  // 8) 同步状态更新 (64 位计数器 + 特权级陷阱/MRET/SRET + 全 CSR 写回)
  //    事件互斥优先级: rst > trap_req > mret_req > sret_req > we_active (CSR 显式写)
  //    - mcycle_cnt / minstret_cnt 每拍先默认自增 (受 mcountinhibit 门控)，若本拍软件
  //      通过 we_active 显式写入对应高/低 32 位，则下方非阻塞赋值自然覆盖自增值！
  //    - Round 6 扇出拆分: (* max_fanout = 24 *) 限制 we_active 与 waddr_eff 扇出
  //      (原单一 we 驱动超过 138 个 FF CE 端导致跨区域长布线)，提升 100 MHz 时序裕量。
  // --------------------------------------------------------------------------
  wire [63:0] mcycle_next   = inhibit_cy ? mcycle_cnt   : (mcycle_cnt + 64'd1);
  wire [63:0] minstret_next = (!inhibit_ir && instret_inc) ? (minstret_cnt + 64'd1) : minstret_cnt;
  // Round 6: 限制 CSR 写使能总扇出 (原 fo=138)，避免布线跨越整个切片区
  (* max_fanout = 24 *) wire we_active = we && !trap_req && !mret_req && !(sret_req && su_en);
  (* max_fanout = 24 *) wire [11:0] waddr_eff = waddr;

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      // 复位后处于最高特权级 M-mode，关闭全部中断与分页 (i_xlate_en_r=0)，指向默认 MTVEC_RESET
      priv         <= `PRIV_M;
      st_sie       <= 1'b0;
      st_mie       <= 1'b0;
      st_spie      <= 1'b0;
      st_mpie      <= 1'b0;
      st_spp       <= 1'b0;
      st_mpp       <= `PRIV_M;
      st_mprv      <= 1'b0;
      st_sum       <= 1'b0;
      st_mxr       <= 1'b0;
      st_tvm       <= 1'b0;
      st_tw        <= 1'b0;
      st_tsr       <= 1'b0;
      medeleg      <= 16'd0;
      mideleg      <= 12'd0;
      mtvec        <= MTVEC_RESET;
      mcounteren   <= 3'b000;
      inhibit_cy   <= 1'b0;
      inhibit_ir   <= 1'b0;
      mscratch     <= 32'd0;
      mepc         <= 32'd0;
      mcause       <= 32'd0;
      mtval        <= 32'd0;
      ie_ssie      <= 1'b0;
      ie_msie      <= 1'b0;
      ie_stie      <= 1'b0;
      ie_mtie      <= 1'b0;
      ie_seie      <= 1'b0;
      ie_meie      <= 1'b0;
      mip_ssip     <= 1'b0;
      mip_stip     <= 1'b0;
      mip_seip_sw  <= 1'b0;
      stvec        <= 32'd0;
      scounteren   <= 3'b000;
      sscratch     <= 32'd0;
      sepc         <= 32'd0;
      scause       <= 32'd0;
      stval        <= 32'd0;
      satp         <= 32'd0;
      i_xlate_en_r <= 1'b0;
      mcycle_cnt   <= 64'd0;
      minstret_cnt <= 64'd0;
    end
    else begin
      // 性能计数器每拍推进 (若本拍有 CSR 显式写 mcycle/minstret 将在下方覆盖对应半字)
      mcycle_cnt   <= mcycle_next;
      minstret_cnt <= minstret_next;

      if (trap_req) begin
        // ---- 分支 A: 精确陷阱进入 (同步异常或异步中断) ----
        if (trap_deleg) begin
          // [委托至 S-mode] 保存现场至 sepc/scause/stval，压栈 SIE->SPIE、清 SIE、记 SPP，切入 S 态
          // 注: S 态仍位于分页域内，故 i_xlate_en_r 同步更新为 satp[31]
          sepc         <= trap_pc;
          scause       <= {trap_cause[4], 27'b0, trap_cause[3:0]};
          stval        <= trap_tval;
          st_spie      <= st_sie;
          st_sie       <= 1'b0;
          st_spp       <= priv_eff[0];
          priv         <= `PRIV_S;
          i_xlate_en_r <= satp[31];
        end
        else begin
          // [陷入 M-mode] 保存现场至 mepc/mcause/mtval，压栈 MIE->MPIE、清 MIE、记 MPP，切入 M 态
          // 注: M 态取指永不经 Sv32 地址翻译，立即置 i_xlate_en_r <= 1'b0
          mepc         <= trap_pc;
          mcause       <= {trap_cause[4], 27'b0, trap_cause[3:0]};
          mtval        <= trap_tval;
          st_mpie      <= st_mie;
          st_mie       <= 1'b0;
          if (su_en) st_mpp <= priv_eff;
          priv         <= `PRIV_M;
          i_xlate_en_r <= 1'b0;
        end
      end
      else if (mret_req) begin
        // ---- 分支 B: MRET 从 M-mode 陷阱返回 ----
        //   1) 弹栈恢复 MIE <= MPIE, MPIE <= 1；
        //   2) 恢复 priv <= MPP，并同步刷新 i_xlate_en_r <= satp[31] && (st_mpp != PRIV_M)；
        //   3) 按 Priv Spec v1.12 §3.1.6.1: 若返回特权级 < M 则必须清零 MPRV，随后 MPP 置为最低特权 U!
        st_mie  <= st_mpie;
        st_mpie <= 1'b1;
        if (su_en) begin
          priv         <= st_mpp;
          i_xlate_en_r <= satp[31] && (st_mpp != `PRIV_M);
          if (st_mpp != `PRIV_M) st_mprv <= 1'b0;
          st_mpp <= `PRIV_U;
        end
      end
      else if (sret_req && su_en) begin
        // ---- 分支 C: SRET 从 S-mode 陷阱返回 ----
        //   1) 弹栈恢复 SIE <= SPIE, SPIE <= 1；
        //   2) 恢复 priv <= {1'b0, SPP} (即 0->U 或 1->S)，两者均 < M，故 i_xlate_en_r <= satp[31]；
        //   3) 按规范 SPP 置 0 (U-mode) 且无条件清零 MPRV。
        st_sie       <= st_spie;
        st_spie      <= 1'b1;
        priv         <= {1'b0, st_spp};
        i_xlate_en_r <= satp[31];
        st_spp       <= 1'b0;
        st_mprv      <= 1'b0;
      end
      else if (we_active) begin
        // ---- 分支 D: Zicsr 显式写寄存器 (全部遵循 RISC-V WARL 字段约束) ----
        case (waddr_eff)
          CSR_MSTATUS : begin
            st_mie  <= wdata[MSTATUS_MIE];
            st_mpie <= wdata[MSTATUS_MPIE];
            if (su_en) begin
              st_sie  <= wdata[MSTATUS_SIE];
              st_spie <= wdata[MSTATUS_SPIE];
              st_spp  <= wdata[MSTATUS_SPP];
              // WARL 保护: 2'b10 为 RISC-V 保留未实现特权级，写入 2'b10 时保持原 st_mpp 不变
              if (wdata[12:11] != 2'b10) st_mpp <= wdata[12:11];
              st_mprv <= wdata[MSTATUS_MPRV];
              st_sum  <= wdata[MSTATUS_SUM];
              st_mxr  <= wdata[MSTATUS_MXR];
              st_tvm  <= wdata[MSTATUS_TVM];
              st_tw   <= wdata[MSTATUS_TW];
              st_tsr  <= wdata[MSTATUS_TSR];
            end
          end
          CSR_SSTATUS : if (su_en) begin
            // 仅更新 sstatus 可见的 5 个共享位，绝不影响 M-mode 专属控制位 (MIE/MPP/TVM/TW/TSR 等)
            st_sie  <= wdata[MSTATUS_SIE];
            st_spie <= wdata[MSTATUS_SPIE];
            st_spp  <= wdata[MSTATUS_SPP];
            st_sum  <= wdata[MSTATUS_SUM];
            st_mxr  <= wdata[MSTATUS_MXR];
          end
          CSR_MEDELEG : if (su_en) begin
            medeleg <= wdata[15:0] & MEDELEG_MASK;
          end
          CSR_MIDELEG : if (su_en) begin
            mideleg <= wdata[11:0] & MIDELEG_MASK;
          end
          CSR_MIE     : begin
            ie_msie <= wdata[BIT_MSIP];
            ie_mtie <= wdata[BIT_MTIP];
            ie_meie <= wdata[BIT_MEIP];
            if (su_en) begin
              ie_ssie <= wdata[BIT_SSIP];
              ie_stie <= wdata[BIT_STIP];
              ie_seie <= wdata[BIT_SEIP];
            end
          end
          CSR_SIE     : if (su_en) begin
            // S-mode 仅可修改已由 mideleg 委托的中断使能位
            if (mideleg[BIT_SSIP]) ie_ssie <= wdata[BIT_SSIP];
            if (mideleg[BIT_STIP]) ie_stie <= wdata[BIT_STIP];
            if (mideleg[BIT_SEIP]) ie_seie <= wdata[BIT_SEIP];
          end
          CSR_MIP     : if (su_en) begin
            // M-mode 可通过写 mip 软件注入 S 态软/定时/外部中断 (M 态中断位由 CLINT/PLIC 硬件只读驱动)
            mip_ssip <= wdata[BIT_SSIP];
            mip_stip <= wdata[BIT_STIP];
            // Priv Spec §3.1.9: mip.SEIP 读出为 (mip_seip_sw | irq_sext)，但 CSRRS/CSRRC 写回
            // 仅作用于软件位 mip_seip_sw，严禁将外部中断电平 irq_sext 永久锁存进 mip_seip_sw!
            case (csr_cmd)
              2'b01:   mip_seip_sw <= csr_src_seip;
              2'b10:   mip_seip_sw <= mip_seip_sw |  csr_src_seip;
              default: mip_seip_sw <= mip_seip_sw & ~csr_src_seip;
            endcase
          end
          CSR_SIP     : if (su_en) begin
            // Priv Spec §4.1.3: sip 仅允许写已委托的 SSIP 位 (STIP/SEIP 对 S-mode 只读)
            if (mideleg[BIT_SSIP]) mip_ssip <= wdata[BIT_SSIP];
          end
          CSR_MTVEC   : begin
            // WARL 约束: 仅支持 Direct (2'b00) 与 Vectored (2'b01)，其余保留模式强制回退为 Direct
            mtvec <= {wdata[31:2], 1'b0, (wdata[1:0] == 2'b01) ? 1'b1 : 1'b0};
          end
          CSR_STVEC   : if (su_en) begin
            stvec <= {wdata[31:2], 1'b0, (wdata[1:0] == 2'b01) ? 1'b1 : 1'b0};
          end
          CSR_MCOUNTEREN    : mcounteren <= wdata[2:0];
          CSR_SCOUNTEREN    : if (su_en) scounteren <= wdata[2:0];
          CSR_MCOUNTINHIBIT : begin
            inhibit_cy <= wdata[0];
            inhibit_ir <= wdata[2];          // bit1 (TM) 按规范恒 0 (mtime 不可由 CPU 暂停)
          end
          CSR_MSCRATCH      : mscratch <= wdata;
          CSR_MEPC          : mepc     <= {wdata[31:2], 2'b00}; // IALIGN=32: 低 2 位 WARL 恒 0
          CSR_MCAUSE        : mcause   <= wdata;
          CSR_MTVAL         : mtval    <= wdata;
          CSR_SSCRATCH      : if (su_en) sscratch <= wdata;
          CSR_SEPC          : if (su_en) sepc     <= {wdata[31:2], 2'b00}; // IALIGN=32: 低 2 位 WARL 恒 0
          CSR_SCAUSE        : if (su_en) scause   <= wdata;
          CSR_STVAL         : if (su_en) stval    <= wdata;
          CSR_SATP          : if (su_en && !((priv_eff == `PRIV_S) && st_tvm)) begin
            // 【就地 TVM 保护】上游 csr_we 为缩短关键路径未串联 csr_illegal，故此处就地校验 TVM!
            // WARL 约束: 本核 ASIDLEN=0，高 9 位 ASID[30:22] 硬件恒清零；并同步维护 i_xlate_en_r!
            satp         <= {wdata[31], 9'd0, wdata[21:0]};
            i_xlate_en_r <= wdata[31] && (priv_eff != `PRIV_M);
          end
          CSR_MCYCLE        : mcycle_cnt[31:0]    <= wdata;
          CSR_MCYCLEH       : mcycle_cnt[63:32]   <= wdata;
          CSR_MINSTRET      : minstret_cnt[31:0]  <= wdata;
          CSR_MINSTRETH     : minstret_cnt[63:32] <= wdata;
          default           : ;              // 写只读/恒零兼容 CSR (misa/mstatush/menvcfg/senvcfg) 静默忽略
        endcase
      end
    end
  end

endmodule
