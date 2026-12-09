`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// rv32_cpu.v — 总线解耦单发射 5 级顺序流水线 RV32IMA + Zicsr + Zicntr + Zifencei 核
// ----------------------------------------------------------------------------
// 【模块定位】
//   整颗 Nexys 4 DDR (XC7A100T-1) Linux SoC 的处理器核心，纯 Verilog-2001/2005、
//   零厂商原语，完整实现 M/S/U 特权架构，可运行 OpenSBI v1.x 与标准 Sv32 Linux v6.x。
//   外部通过解耦总线分别对接：
//     - 指令侧 ibus_*        <-> icache.v (8 KB 2 路 VIPT，1 拍命中 + 多拍缺失/ITLB 缺失)
//     - 数据侧 dbus_*        <-> dcache.v (8 KB 2 路 VIPT 回写 L1D + 256 B 0 拍 L0D)
//     - 虚存控制 mmu_*       <-> sv32_mmu.v (双层 ITLB/DTLB + 一致性硬件 PTW)
//     - 中断与时钟 irq/mtime <-> clint.v + plic.v
//
// 【核心微架构与 100 MHz 时序收敛亮点】
//   1. 同步取指合并 IF/ID 边界 (无冗余 if_id_reg):
//      N 拍 IF 段送出 ibus_addr (= pc_adv) 供外部同步 I-Cache 寄存并预读 BRAM；
//      N+1 拍 u_pc 同步推进到该地址，恰好与外部返回的 ibus_rdata 对齐，同拍直接进入
//      ID 译码、读堆与前递预选，寄存进 u_id_ex！同时 BHT RAMB18E1 用 pc_adv 提前索引。
//   2. 动态分支预测与寄存重定向:
//      128 项分布式 RAM Taken-Only BTB + 8K 项 RAMB18E1 2-bit Bimodal BHT + 16 项 RAS；
//      预测错误走 C-11/C-15 寄存 1 拍重定向 br_redir_r，次拍由 redir_kill 全面封杀
//      错路径指令 X0 的一切副作用，彻底剪断 branch_unit -> pc_next -> I-Cache 长链。
//   3. 前递预选与 L0D 0 拍快读加速:
//      ID 段预选前递控制并打拍成 id_ex_fwd_a/b (C-10)；WB_PC4 在 EX 段并入 ex_result；
//      L0D 0 拍快读命中 (mem_fast_load=1) 时在 MEM 拍即完成字节提取并锁入 mem_wb_load_data，
//      使 Load-Use 气泡由 2 拍压降至距离 1 仅 1 拍、距离 2 零气泡。
//   4. 精确异常与 100 MHz 关键路径剪枝:
//      - 异常优先级严格遵守最老指令优先: wb_fault > mem_fault > ex_pend_trap_r > exc_req > irq_take；
//      - 依赖 ex_rs1/csr_illegal 的异常 (非法指令 / 跳转非对齐 / AMO 非对齐) 经 1 拍寄存
//        精确陷阱 ex_pend_trap_r 触发，剪断 ex_rs1 -> trap_vector -> pc_next -> I$/BHT；
//      - Round 6B 4 路 trap_exc_deleg 并行预译码，消除 medeleg 16:1 串行查表；
//      - WB 段 1-bit wb_committed FF 保证更老 WB 指令在 MEM 多拍停顿/故障期间绝不丢失或重复提交。
//
// 【5 级流水线与前递/总线架构图】
//
//             +-----------------------(br_tgt_r / trap_vector / xret_pc)-----------------------+
//             |                                                                                |
//             v            (ibus_addr/hold/kill)                  (dbus_re/we/addr/wdata)      |
//   +-------------------+   +------------------+                  +----------------------+     |
//   |  IF: u_pc + BTB   |-->| 外部 I-Cache/MMU |                  | 外部 D-Cache + L0D   |     |
//   |  (BHT 8K + RAS16) |<--| (N+1拍返回同步字)|                  | + Sv32 MMU (mmu_*)   |     |
//   +---------+---------+   +--------+---------+                  +----+-----------+-----+     |
//             | pc / pred_*          | ibus_rdata/valid/fault/pf       ^           |           |
//             v                      v                                 |           |           |
//   +------------------------------------------+                       | (dbus_l0) | (dbus_    |
//   | ID: u_ctrl + u_imm + u_regfile + u_hazard|                       | 0拍快读   |  rdata /  |
//   |     (id_sys_stall 串行化 + 前递预选 C-10)|<==(WB 回写 rd/wdata)  |           |  fast_hit)|
//   +---------------------+--------------------+                       |           v           |
//                         |                                            |                       |
//               [ id_ex_reg + id_ex_fwd_a/b + id_ex_jr_p ]             |                       |
//                         |                                            |                       |
//                         v                                            |                       |
//   +----------------------------------------------------+             |                       |
//   | EX: 3:1前递Mux (FWD_EX_MEM / FWD_MEM_WB / FWD_REG) |             |                       |
//   |     u_alu + u_muldiv (md_held) + u_branch (C-14)   |             |                       |
//   |     u_csr + 4路并行委托 + br_redir_r/ex_pend_trap_r|-------------+-----------------------+
//   +-----------------------+----------------------------+             |
//                           |  (前递: ex_mem_alu_out)                  |
//                 [ ex_mem_reg (含 needs_split) ]                      |
//                           |                                          |
//                           +----------------------->------------------+
//                           v                                          |
//   +----------------------------------------------------+             |
//   | MEM: u_lsu (非对齐拆分 + LR/SC res_clear)          |<------------+
//   |      + u_amo_alu (RV32A 原子改写 ALU)              |
//   |      + L0D 快读字节提取 -> mem_fast_load_data      |
//   +-----------------------+----------------------------+
//                           |
//                 [ mem_wb_reg (含 fast_load / is_mem / is_load) ]
//                           |
//                           v
//   +----------------------------------------------------+
//   | WB: wb_data Mux (fast_load ? mem_wb_load_data      |
//   |                            : mem_load_data/alu_out)|
//   |     + wb_committed (防老指令丢失/重提交)           |---> 前递回 EX (fwd_wb_data)
//   |     + wb_reg_write -> u_regfile & instret_inc      |
//   +----------------------------------------------------+
//
// 【总线接口时序契约】
//   - ibus (指令侧): N 拍送 ibus_addr/ibus_kill/ibus_hold；N+1 拍返回 ibus_rdata +
//     ibus_valid + ibus_fault + ibus_page_fault (命中 1 拍零停顿，缺失拉低 ibus_valid)。
//   - dbus (数据侧): N 拍 MEM 段送 dbus_re/dbus_we/dbus_is_amo/dbus_addr/dbus_wdata/dbus_wstrb；
//     N+1 拍 WB 段返回 dbus_rdata + dbus_stall + dbus_fault + dbus_page_fault；
//     L0D 快读口 dbus_l0_en/dbus_l0_addr 命中则在 MEM 同拍返回 dbus_fast_hit/dbus_fast_rdata。
//   - fencei_req / fencei_done: FENCE.I 握手，等待 D$ 回写脏行 + I$ 失效后清 BTB/RAS 跳 PC+4。
//   - sfence_req / sfence_done: SFENCE.VMA 握手，等待 MMU 刷新 TLB 后清 BTB/RAS 跳 PC+4。
// ============================================================================

module rv32_cpu #(
  parameter        ENABLE_SU    = 1,             // 1=启用完整 M/S/U 特权级与 Sv32 Linux 支持; 0=纯 M-mode 兼容模式
  parameter [31:0] RESET_PC     = `PC_RESET,     // 复位起始取指地址 (路线 B SoC 通常覆盖为 0x0000_1000 BootROM)
  parameter [31:0] MTVEC_RESET  = 32'h8000_0100, // mtvec 复位默认陷阱入口向量
  parameter        BTB_IDX_BITS = 7,             // BTB 索引位宽 (默认 7 -> 128 项分布式 RAM Taken-Only BTB)
  parameter        BTB_PC_TOP   = 32             // BTB 标签覆盖的 PC 最高位 (32 表示覆盖完整 32 位虚拟地址空间)
)(
  // ---- 全局时钟与异步复位 (100 MHz CPU 主时钟域) ----
  input  wire        clk,             // 系统主时钟 (上升沿有效)
  input  wire        rst,             // 异步高有效全局复位

  // ---- 指令总线接口 (接 icache.v 或裸机片上 imem) ----
  output wire        ibus_req,        // 指令读请求有效 (!rst 期间恒为 1)
  output wire [31:0] ibus_addr,       // 下一拍待取指令虚拟地址 (Round 6D: 正常停顿期不回退，由 ibus_hold 冻结)
  output wire        ibus_kill,       // 重定向/陷阱冲刷取消信号 (= pc_flush，通知 I$ 放弃在途缺失/回填)
  output wire        ibus_hold,       // 前端停顿冻结信号 (stall_pc_fast && !pc_flush，通知 I$ 保持当前输出字)
  input  wire [31:0] ibus_rdata,      // 上一拍请求对应的 32-bit 指令字
  input  wire        ibus_valid,      // 指令返回有效 (1=本拍命中/完成，0=I$ 或 ITLB 缺失等待)
  input  wire        ibus_fault,      // 取指物理访问异常 (Cause 1: Instruction Access Fault)
  input  wire        ibus_page_fault, // 取指 Sv32 缺页异常 (Cause 12: Instruction Page Fault)

  // ---- 数据总线主接口 (接 dcache.v 或片上 dmem/MMIO) ----
  output wire        dbus_re,         // 精确读使能 (仅实际 LOAD/AMO 读相拉高，杜绝空周期误触 MMIO)
  output wire        dbus_we,         // 精确写使能 (Store 或 AMO 写相拉高；req_cancel 时自动屏蔽)
  output wire        dbus_is_amo,     // 非 LR 的原子改写标识 (通知 MMU/D$ 按 Store 校验 W & D 权限)
  output wire [31:0] dbus_addr,       // 字对齐数据访存虚拟地址 (头字或非对齐拆分尾字)
  output wire [31:0] dbus_wdata,      // 已按字节偏移移位后的 32-bit 写数据
  output wire [3:0]  dbus_wstrb,      // 4-bit 字节写使能掩码 (bit i 对应 byte i)
  input  wire [31:0] dbus_rdata,      // 上一拍访存返回的 32-bit 读数据 (WB 拍有效)
  input  wire        dbus_stall,      // 数据总线停顿 (1=D$/DTLB 缺失或外设慢速等待，冻结后端)
  input  wire        dbus_fault,      // 数据物理访问异常 (仅 dbus_stall=0 响应拍有效，Cause 5/7)
  input  wire        dbus_page_fault, // 数据 Sv32 缺页异常 (仅 dbus_stall=0 响应拍有效，Cause 13/15)

  // ---- L0D 0 拍异步快读口 (dbus_l0_addr 直连 ex_mem_alu_out FF，跳过 LSU mux; 无 L0D 时 fast_hit 恒接 0) ----
  output wire        dbus_l0_en,      // L0D 快读资格使能 (仅 LSU 处于 S_IDLE 的单字对齐 Load 拉高)
  output wire [31:0] dbus_l0_addr,    // L0D 快读虚拟地址 (直连 EX/MEM 流水寄存器，极短路径)
  input  wire        dbus_fast_hit,   // L0D 0 拍命中指示 (MEM 同拍拉高，缩短 Load-Use 气泡)
  input  wire [31:0] dbus_fast_rdata, // L0D 0 拍异步读出的 32-bit 字数据

  // ---- FENCE.I 缓存同步握手 (无 Cache 时 fencei_done 直接恒接 1'b1) ----
  output wire        fencei_req,      // 请求 D-Cache 回写脏行并失效 I-Cache
  input  wire        fencei_done,     // 缓存同步完成握手 (拉高后 CPU 清 BTB/RAS 并跳 PC+4)

  // ---- SFENCE.VMA TLB 刷新握手与 Sv32 MMU 控制输出 (无 MMU 时 sfence_done 恒接 1'b1) ----
  output wire        sfence_req,      // 请求 sv32_mmu 刷新 TLB
  output wire [31:0] sfence_vaddr,    // SFENCE.VMA 传入的虚拟地址 rs1 (供 MMU 局部/全量刷新)
  output wire        satp_flush,      // 写 satp 同拍快速刷新脉冲 (通知 MMU 清 valid FF 并置 walk_discard)
  input  wire        sfence_done,     // MMU TLB 刷新完成握手
  output wire [1:0]  mmu_priv,        // 当前架构特权级 (00=U, 01=S, 11=M)
  output wire [31:0] mmu_satp,        // satp CSR 当前值
  output wire        mmu_i_xlate_en,  // 预寄存取指翻译使能 FF (隔离 I-Cache 关键路径)
  output wire        mmu_sum,         // mstatus.SUM (S-mode 读写 U 页许可)
  output wire        mmu_mxr,         // mstatus.MXR (X 页可读许可)
  output wire        mmu_mprv,        // mstatus.MPRV (M-mode 数据访存改用 MPP 特权级)
  output wire [1:0]  mmu_mpp,         // mstatus.MPP

  // ---- 实时计数器与 M/S-mode 中断输入 (来自 CLINT & PLIC) ----
  input  wire [63:0] mtime_i,         // CLINT 64-bit 实时计数器 (映射到只读 CSR time/timeh)
  input  wire        irq_sw,          // M-mode 软件中断 (MSIP, 来自 CLINT)
  input  wire        irq_timer,       // M-mode 定时器中断 (MTIP, 来自 CLINT)
  input  wire        irq_ext,         // M-mode 外部中断 (MEIP, 来自 PLIC Context 0)
  input  wire        irq_sext,        // S-mode 外部中断 (SEIP, 来自 PLIC Context 1)

  // ---- 调试与仿真观测接口 ----
  output wire [31:0] dbg_pc,          // 当前 PC (同步 I-Cache 对应指令地址)
  output wire [31:0] dbg_id_pc,       // ID 段指令 PC (= if_pc)
  output wire [31:0] dbg_instr,       // ID 段指令字 (= if_instr)
  output reg         dbg_illegal,     // 未被精确陷阱接管的致命非法指令哨兵 (正常陷阱不置位)
  input  wire [4:0]  dbg_raddr,       // 外部只读窥探通用寄存器索引
  output wire [31:0] dbg_rdata,       // 外部只读窥探通用寄存器值
  output wire        dbg_mem_we,      // 数据总线有效写标志 (dbus_we && wstrb!=0)
  output wire [31:0] dbg_mem_addr,    // 数据总线访存地址
  output wire [31:0] dbg_mem_wdata,   // 数据总线写数据
  output wire        dbg_stall,       // 流水线停顿观测 (pipe_stall || !ibus_valid)
  output wire        dbg_redirect     // EX 分支预测错误重定向观测
);

  localparam XLEN = `RV32_XLEN;       // 架构字宽 32-bit

  // ==========================================================================
  // 内部互连信号声明 (按流水段分组；max_fanout 属性供 Vivado 拆树保 100 MHz 时序)
  // ==========================================================================
  // ---- IF 与 LSU/AMO 控制连线 ----
  wire [31:0] pc, pc_plus4, pc_target;         // 当前 PC、PC+4、预测跳转目标
  (* max_fanout = 16 *) wire pc_src;           // 预测跳转选择 (1=采用 pred_target, 0=PC+4)
  (* max_fanout = 16 *) wire redirect, redirect_raw; // EX 分支误预测重定向 (经停顿门控 / 原始)
  wire        lsu_stall;                       // LSU 内部多拍状态机或外部 dbus_stall 引起的后端停顿
  wire        lsu_mem_resp, lsu_in_tail;       // LSU 响应是否归属 MEM 多拍中间拍 / 是否处于拆分尾字拍
  wire        amo_write_phase;                 // RV32A 进入写相标志 (驱动 amo_newdata 选通)
  wire [31:0] amo_old, amo_wb_val;             // RV32A 读相旧值 (送 u_amo_alu) / 锁存待写回值
  wire        amo_is_lr, amo_is_sc, amo_sc_ok; // LR.W / SC.W 识别与预约成功判定
  wire        id_ex_bubble;                    // ID 段停顿向 EX 注入气泡使能

  // ---- 动态分支预测 (BTB + BHT + RAS) 互连 ----
  wire        pred_hit, pred_taken, btb_upd_en, is_ctrl_flow; // 预测命中/采用、BTB 更新使能、控制流标识
  wire [31:0] pred_target, actual_target;      // 最终预测目标 (含 RAS 覆盖) / EX 算出的真实次 PC
  wire        pred_is_ret;                     // BTB 识别该 PC 为函数返回 (JALR ret)
  wire [1:0]  pred_ctr;                        // BHT 读出的 2-bit 饱和计数器 (随流水线流至 EX 做增量更新)
  wire        ex_is_call, ex_is_ret, ex_is_cond; // EX 确认的 call/ret (RAS push/pop) 与条件分支标志
  (* max_fanout = 16 *) wire actual_taken;     // EX 确认的实际跳转是否成立
  wire        pred_ok;                         // EX 比对预测方向与目标均正确
  wire [31:0] btb_pred_target;                 // BTB 原始预测目标 (未叠加 RAS 栈顶)
  wire        btb_flush_all;                   // FENCE.I / SFENCE.VMA / 写 satp 时全清 BTB+RAS

  // ---- IF -> ID 同步对齐指令包 (由同步 I-Cache 返回，与 u_pc 天然对齐) ----
  wire [31:0] if_pc, if_pc_plus4, if_instr;    // 对齐后的当前指令 PC、PC+4、32-bit 指令字
  wire        if_pred_taken;                   // 本条指令在 IF 拍采用的分支预测方向
  wire [31:0] if_pred_target;                  // 本条指令在 IF 拍采用的预测目标地址
  wire [1:0]  if_pred_ctr;                     // 本条指令的 BHT 原始 2-bit 计数器值
  wire        if_fault, if_pf;                 // 经 id_en 门控后的取指访问错 / 取指缺页错

  // ---- ID 段译码、读寄存器与冒险比较信号 ----
  wire [`CTRL_W-1:0] id_ctrl_raw;              // control_unit 原始 57-bit 控制束
  reg  [`CTRL_W-1:0] id_ctrl;                  // 遇 !id_en 或取指异常时强清为 CTRL_NOP 的安全控制束
  wire               id_en;                    // 当前 IF->ID 指令有效 (boot_done && ibus_valid)
  wire [31:0]        id_imm, id_rs1_data, id_rs2_data; // 立即数与寄存器堆读出的源操作数
  wire [4:0]         id_rs1, id_rs2, id_rd;    // 指令源/目的寄存器索引
  wire [4:0]         id_rs1_haz, id_rs2_haz;   // 直连冒险比较器的源寄存器索引

  // ---- ID/EX 流水寄存器输出 ----
  wire [`CTRL_W-1:0] id_ex_ctrl;
  wire               id_ex_valid;
  wire               id_ex_if_fault, id_ex_if_pf;
  wire [31:0]        id_ex_instr;              // 保留原始 32-bit 指令字 (非法指令陷入时填入 mtval/stval)
  wire [31:0]        id_ex_pc, id_ex_pc_plus4, id_ex_rs1_data, id_ex_rs2_data, id_ex_imm;
  wire [4:0]         id_ex_rs1, id_ex_rs2, id_ex_rd;
  wire               id_ex_pred_taken;
  wire [31:0]        id_ex_pred_target;
  wire [1:0]         id_ex_pred_ctr;
  reg  [31:0]        id_ex_jr_p;               // C-14 预计算寄存器: if_pred_target - id_imm，供 EX 单链比对 JALR 目标

  // ---- EX 段前递、ALU、RV32M 乘除法与分支判定 ----
  wire [1:0]         fwd_a_pre, fwd_b_pre;     // ID 段 hazard_unit 预选的下一拍前递控制 (C-10)
  (* max_fanout = 16 *) reg [1:0] id_ex_fwd_a, id_ex_fwd_b; // 已寄存的 EX 3:1 前递 mux 选择端
  reg  [31:0]        ex_rs1, ex_rs2, ex_a, ex_b, ex_amo_addr; // 前递后源值、ALU 输入与 AMO 有效地址
  wire [31:0]        ex_alu_out, ex_pc_target; // ALU 输出与跳转目标地址
  wire [31:0]        ex_result, md_result;     // EX 统一汇流结果 / muldiv 原始结果
  wire               md_busy;                  // 乘除法停顿请求 (送 ex_busy_all)
  reg                is_muldiv;                // EX 当前为 RV32M 乘除法指令
  reg  [31:0]        md_a_r, md_b_r;           // C-12c 操作数寄存 (斩断前递 -> DSP48E1/除法器长链)
  reg  [4:0]         md_op_r;                  // 锁存的 RV32M 操作码
  reg                md_served;                // 1=当前 EX 乘除法已发射，防止重复启动
  reg                md_held;                  // 1=乘除法已完成但遇 lsu_stall，结果暂存于 md_res_hold
  reg  [31:0]        md_res_hold;              // 重叠停顿期间暂存的 32-bit 乘除法结果
  wire               md_busy_raw;              // muldiv 子模块原始忙标志
  wire               ex_taken;                 // branch_unit 条件分支成立判定

  // ---- Zicsr / WFI / FENCE.I / SFENCE.VMA / M-S-U 特权陷阱 ----
  wire [31:0] csr_rdata, csr_wdata, csr_src;   // CSR 读值、待写值、源操作数 (rs1 或 uimm)
  wire        csr_we, is_csr, csr_wr_req, csr_illegal; // CSR 写使能/指令识别/写意图/非法访问判定
  wire        is_wfi, wfi_wake, wfi_stall;     // WFI 识别、中断唤醒与停顿
  wire        is_fencei, fencei_stall, fencei_taken; // FENCE.I 识别、等待缓存与完成重定向脉冲
  wire        is_sfence, sfence_stall, sfence_taken, satp_we_taken; // SFENCE.VMA 与写 satp 串行化
  wire        exc_req, irq_take, trap_req, trap_enter, trap_redir;  // 同步异常/异步中断/总陷入/重定向
  wire        mret_req_int, sret_req_int;      // MRET / SRET 提交请求 (送 csr_file)
  (* max_fanout = 16 *) wire any_redir;        // 任意控制流重定向/冲刷汇总
  wire [4:0]  trap_cause, irq_cause;           // 5-bit 原因码 ({is_irq, code[3:0]})
  wire [3:0]  exc_cause;                       // 即时 EX 同步异常 4-bit 原因码
  wire [31:0] trap_vector, mret_pc, sret_pc, trap_tval; // 陷阱入口向量、xRET 返回地址与 mtval/stval
  wire        irq_pending, mret_taken, sret_taken, is_mret, is_sret;
  wire        insn_misalign_fast, br_misalign_cond, insn_misalign; // IALIGN=32 目标非对齐标志
  wire [1:0]  priv_o, mstatus_mpp;
  wire [31:0] satp_o;
  wire        i_xlate_en_o;
  wire        mstatus_sum, mstatus_mxr, mstatus_mprv;
  wire        mstatus_tvm, mstatus_tw, mstatus_tsr;

  // 将 csr_file 实时特权/MMU 状态直接透传至外部 sv32_mmu.v
  assign mmu_priv       = priv_o;
  assign mmu_satp       = satp_o;
  assign mmu_i_xlate_en = i_xlate_en_o;
  assign mmu_sum        = mstatus_sum;
  assign mmu_mxr  = mstatus_mxr;
  assign mmu_mprv = mstatus_mprv;
  assign mmu_mpp  = mstatus_mpp;

  // ---- EX/MEM 流水寄存器输出 ----
  wire               ex_mem_valid;
  wire [31:0]        ex_mem_pc;
  wire [`CTRL_W-1:0] ex_mem_ctrl;
  wire [31:0]        ex_mem_alu_out, ex_mem_store_data, ex_mem_pc_plus4;
  wire [4:0]         ex_mem_rd;
  wire               ex_mem_needs_split;       // EX 段预判的跨 4 字节边界非对齐访存拆分标志

  // ---- MEM 段数据返回 (慢路径 BRAM L1D + 快路径 0 拍 L0D) ----
  wire [31:0] mem_load_data;                   // WB 拍由 LSU 字节抽取后的标准 Load/AMO 读数据
  wire        mem_fast_load;                   // MEM 拍 L0D 0 拍快读命中标志
  wire [31:0] mem_fast_load_data;              // MEM 拍即完成字节提取的快读数据 (送 mem_wb_reg 锁存)

  // ---- MEM/WB 流水寄存器输出与访存异常 ----
  wire               mem_wb_valid;
  wire [31:0]        mem_wb_pc;
  wire [`CTRL_W-1:0] mem_wb_ctrl;
  wire [31:0]        mem_wb_alu_out, mem_wb_load_data, mem_wb_pc_plus4;
  wire               mem_wb_fast_load;         // WB 指令是否已通过 L0D 快读提前拿齐数据
  wire [4:0]         mem_wb_rd;
  (* max_fanout = 16 *) wire [1:0] mem_wb_wb_src = mem_wb_ctrl[`CTRL_WB_SRC];
  wire               wb_is_mem;                // mem_wb_reg 预寄存的 WB 访存标志 (单级 LUT 算 wb_fault)
  wire               wb_is_load;               // mem_wb_reg 预寄存的 WB 读/LR 标志 (区分 Load/Store 异常)
  wire               wb_fault;                 // WB 段最老访存总线/缺页故障
  wire [3:0]         wb_fault_cause;
  wire               mem_fault;                // MEM 多拍中间阶段 (拆分/AMO 读相) 总线/缺页故障
  wire [3:0]         mem_fault_cause;
  wire [31:0]        mem_fault_tval;
  (* max_fanout = 24 *) wire any_bus_fault = wb_fault || mem_fault; // 任意数据总线故障 (高扇出拆树)

  // ---- WB 段写回与指令退休计数 ----
  reg  [31:0] wb_data;                         // 最终写回通用寄存器堆的数据
  wire [4:0]  wb_rd;                           // 写回目的寄存器编号
  wire        wb_reg_write;                    // 写回使能 (受 wb_retire_ok 门控且屏蔽 x0)
  wire        instret_inc;                     // minstret 精确退休计数器 +1 脉冲

  // ---- 流水线全局停顿、冲刷与 C-11/C-15 寄存重定向 ----
  (* max_fanout = 32 *) wire pipe_stall;       // 完整流水线停顿信号 (供观测与调试哨兵)
  wire        stall_pc_fast;                   // 剥离 ibus_valid 后的快速 PC/前端停顿信号
  wire        if_id_flush, hold_mem;           // 前端冲刷 / 后端冻结 (lsu_stall || ex_busy)
  wire        br_redir, br_redir_eff;          // EX 分支误预测重定向 (经停顿门控 / 再排异常与错路径)
  reg         br_redir_r;                      // C-11/C-15 寄存 1 拍重定向标志 (次拍触发 pc_flush & redir_kill)
  wire        redir_flush, pc_flush;           // 前端重定向冲刷 / PC 与 I-Cache 最终冲刷使能
  wire        redir_kill, id_ex_flush;         // 次拍封杀 EX 错路径指令 X0 / 清空 ID/EX 寄存器
  reg  [31:0] br_tgt_r;                        // C-11 锁存的正确跳转目标地址
  wire [31:0] pc_flush_pc;                     // 优先级仲裁后的 PC 强制重定向目标地址
`ifndef SYNTHESIS
  reg         br_redir_r2;                     // 仅仿真用: 延迟 2 拍检查错路径指令绝未滑入 MEM
`endif

  // ==========================================================================
  // 1. IF 段：PC 更新、同步取指握手与 Round 6D 时序解耦
  // ==========================================================================
  // ---- boot_done 冷启动首拍屏蔽 ----
  // 同步读 I-Cache (RAMB36E1) 在复位释放后的第 0 拍刚刚把 RESET_PC 锁入地址端，
  // 第 0 拍的 ibus_rdata 尚未对准 RESET_PC；因此用 1-bit boot_done_r 屏蔽首拍
  // (让 u_pc 停在 RESET_PC，待第 1 拍 I-Cache 返回首条指令后再置 boot_done=1)。
  // 若裸机仿真定义了 `IMEM_COMB_READ (组合异步读 imem)，则首拍即有效，恒接 1'b1。
  wire boot_done;
`ifdef IMEM_COMB_READ
  assign boot_done = 1'b1;
`else
  reg boot_done_r;
  always @(posedge clk or posedge rst) begin
    if (rst) boot_done_r <= 1'b0;
    else     boot_done_r <= 1'b1;
  end
  assign boot_done = boot_done_r;
`endif

  // ---- pc_hold_sel 布尔恒等化简 (100 MHz 关键路径剪枝) ----
  // 逻辑推导:
  //   完整语义为 (!id_en || pipe_stall) && !pc_flush，其中 id_en = boot_done && ibus_valid，
  //   而 pipe_stall 内含 (id_valid && load_use_raw)。根据布尔恒等式:
  //     !A || (A && X)  ===  !A || X
  //   当 id_en=0 时前项 (!boot_done || !ibus_valid) 已恒为 1，根本不需要再把 ibus_valid
  //   串入 hazard_unit 的 stall_pc_fast！从而彻底砍掉 ibus_valid -> id_en -> load_use -> PC
  //   的 4 级串行 LUT；末端 && !pc_flush 确保重定向/陷阱始终优先于停顿。
  (* max_fanout = 16 *) wire pc_hold_sel =
      (!boot_done || !ibus_valid || stall_pc_fast) && !pc_flush;

  pc #(.XLEN(XLEN), .RESET_PC(RESET_PC)) u_pc (
    .clk       (clk),
    .rst       (rst),
    .stall     (pc_hold_sel),
    .flush     (pc_flush),
    .flush_pc  (pc_flush_pc),
    .pc_src    (pc_src),
    .pc_target (pc_target),
    .pc        (pc),
    .pc_plus4  (pc_plus4)
  );

  // PC 推进候选树:
  //   - pc_seq_pred: 正常前推候选 (预测跳走则选 pred_target，否则顺序 PC+4)；
  //   - pc_adv:      不含停顿的下一有效 PC (若 pc_flush=1 则切入强制重定向目标 pc_flush_pc)；
  //   - pc_next:     u_pc 下一拍实际将锁存的值 (停顿时保持 pc，否则推进至 pc_adv)。
  wire [31:0] pc_seq_pred = pc_src ? pc_target : pc_plus4;
  wire [31:0] pc_adv      = pc_flush ? pc_flush_pc : pc_seq_pred;
  wire [31:0] pc_next     = pc_hold_sel ? pc : pc_adv;

  // ---- 外部指令总线 ibus_* 驱动 (Round 6D 彻底斩断 I-Cache -> Hazard -> I-Cache 环路) ----
  // 为什么不直接把 pc_next 接给 ibus_addr？
  //   若 ibus_addr = pc_next，则停顿信号 stall_pc_fast (依赖 hazard_unit <- if_instr <- icache tag1_q)
  //   会绕一圈回到 icache 的 BRAM/tag_ram 读地址端口，形成长达 11 级的组合闭环！
  //   Round 6D 巧妙解法:
  //     - ibus_addr 仅在冷启动或 I-Cache 缺失 (!boot_done || !ibus_valid) 且无冲刷时保持在 pc，
  //       其余所有时刻直接送 pc_adv，彻底脱离 stall_pc_fast/load_use/hazard_unit！
  //     - 当发生后端停顿 (stall_pc_fast && !pc_flush) 时，通过独立的 ibus_hold=1 通知 icache
  //       冻结当前已经读出的 req_pc_q / tag_q / data_q / miss_word_r (停掉 do_lookup)，
  //       等停顿撤销的同一拍再沿 pc_adv 继续预读下一条指令！
  //     - ibus_kill = pc_flush: 一旦重定向/陷入，无论 I-Cache 处于命中还是缺失回填/ITLB 等待，
  //       立即取消旧取指流并转向 pc_flush_pc。
  assign ibus_req  = !rst;
`ifdef IMEM_COMB_READ
  assign ibus_addr = pc;
  assign ibus_hold = 1'b0;
`else
  wire ibus_use_pc = (!boot_done || !ibus_valid) && !pc_flush;
  assign ibus_addr = ibus_use_pc ? pc : pc_adv;
  assign ibus_hold = stall_pc_fast && !pc_flush;
`endif
  assign ibus_kill = pc_flush;

  assign if_id_flush = any_redir;

  // ==========================================================================
  // 2. 动态分支预测 (128 项分布式 RAM Taken-Only BTB + 8K RAMB18E1 BHT + 16 项 RAS)
  // ==========================================================================
  // 自修改代码 (FENCE.I) 或虚拟地址空间/页表切换 (SFENCE.VMA / 写 satp) 时，
  // 旧虚拟 PC 对应的跳转目标可能已经失效或映射到别的物理指令，必须全量清空 BTB 与 RAS。
  assign btb_flush_all = fencei_taken || sfence_taken || satp_we_taken;

  // Round 6C BHT RAMB18E1 读地址剪枝:
  //   BHT 采用同步读 BRAM (RAMB18E1)，需在 N 拍提前送入 N+1 拍的 PC 才能在 N+1 拍输出与 pc 对齐的 pred_ctr。
  //   注意到 bht_pred_en = rst || !pc_hold_sel：当 !rst 且 bht_pred_en==1 时必有 pc_hold_sel==0，
  //   此时 pc_next 恒等于 pc_adv！直接喂给 BHT pc_adv 彻底切断 icache -> hazard -> pc_hold_sel -> RAMB18E1/ADDR！
  wire        bht_pred_en      = rst || !pc_hold_sel;
  wire [31:0] bht_pred_pc_next = rst ? RESET_PC : pc_adv;

  btb #(
    .IDX_BITS (BTB_IDX_BITS),
    .PC_TOP   (BTB_PC_TOP),
    .PC_BASE  (RESET_PC),
    .PHT_BITS (13)
  ) u_btb (
    .clk          (clk),
    .rst          (rst),
    .flush_all    (btb_flush_all),
    .pred_pc      (pc),
    .pred_en      (bht_pred_en),
    .pred_pc_next (bht_pred_pc_next),
    .pred_hit     (pred_hit),
    .pred_taken   (pred_taken),
    .pred_target  (btb_pred_target),
    .pred_is_ret  (pred_is_ret),
    .pred_ctr     (pred_ctr),
    .upd_en       (btb_upd_en),
    .upd_pc       (id_ex_pc),
    .upd_taken    (actual_taken),
    .upd_target   (ex_pc_target),
    .upd_is_ret   (ex_is_ret),
    .upd_is_cond  (ex_is_cond),
    .upd_old_ctr  (id_ex_pred_ctr)
  );

  assign ex_is_cond = (id_ex_ctrl[`CTRL_PC_SEL] == `PC_BR);

  // ---- RAS 与 BTB 更新门控解耦 ----
  // btb_upd_base 仅排除停顿/复位/错路径/总线错以及无条件跳转非对齐 (insn_misalign_fast)，
  // 特意剥离了依赖 32-bit branch_unit 比较结果的条件分支非对齐 br_misalign_cond：
  //   - RAS 仅由 JAL/JALR 触发，本来就与条件分支无关，直接用 btb_upd_base 彻底剪断
  //     32-bit branch_unit -> ex_taken -> u_ras 关键路径；
  //   - BTB 更新才叠加 !br_misalign_cond，确保触发对齐异常的条件分支绝不污染 BTB。
  wire btb_upd_base = is_ctrl_flow && !hold_mem && !rst && !redir_kill && !any_bus_fault && !insn_misalign_fast;

`ifndef RAS_DIS
  wire [31:0] ras_top;
  wire        ras_empty;
  // RISC-V Unprivileged Spec Table 2.1 标准 Call/Ret 推栈/弹栈判定:
  //   - link 寄存器为 x1 (ra) 或 x5 (t0)；
  //   - Call (push): JAL/JALR 且 rd 为 link；
  //   - Ret  (pop):  JALR 且 rs1 为 link，且 (rd 非 link 或 rd != rs1)；
  //   - 特别支持协程切换 (rd 与 rs1 同为 link 且 rd != rs1，如 jalr x1, x5) 同拍 pop + push！
  wire ex_rd_link  = (id_ex_rd  == 5'd1) || (id_ex_rd  == 5'd5);
  wire ex_rs1_link = (id_ex_rs1 == 5'd1) || (id_ex_rs1 == 5'd5);
  wire ex_is_jal   = (id_ex_ctrl[`CTRL_PC_SEL] == `PC_J);
  wire ex_is_jalr  = (id_ex_ctrl[`CTRL_PC_SEL] == `PC_JR);

  wire ex_is_call_w = btb_upd_base && ((ex_is_jal || ex_is_jalr) && ex_rd_link);
  wire ex_is_ret_w  = btb_upd_base && ex_is_jalr && ex_rs1_link &&
                      (!ex_rd_link || (id_ex_rd != id_ex_rs1));
  assign ex_is_call  = ex_is_call_w;
  assign ex_is_ret   = ex_is_ret_w;

  ras #(.DEPTH(16)) u_ras (
    .clk       (clk),
    .rst       (rst),
    .flush_all (btb_flush_all),
    .push_en   (ex_is_call),
    .push_pc   (id_ex_pc_plus4),
    .pop_en    (ex_is_ret),
    .top       (ras_top),
    .empty     (ras_empty)
  );

  // 若 BTB 标记该 PC 为函数返回指令且 RAS 非空，优先采用 RAS 栈顶预测目标 (解决多调用点返回误预测)
  assign pred_target = (pred_is_ret && !ras_empty) ? ras_top : btb_pred_target;
`else
  assign ex_is_call  = 1'b0;
  assign ex_is_ret   = 1'b0;
  assign pred_target = btb_pred_target;
`endif

  assign is_ctrl_flow = (id_ex_ctrl[`CTRL_PC_SEL] != `PC_NEXT);
  assign btb_upd_en   = btb_upd_base && !br_misalign_cond;

  // ---- IF -> ID 指令包对齐汇合 ----
  // 因同步 I-Cache 已经在上一拍锁存并读出对应于当前 u_pc 的指令字，此处 pc、pred_* 与
  // ibus_rdata 天然处于同一条指令的时间切片，无需额外 if_id_reg 直接送入 ID 段！
  assign if_pc          = pc;
  assign if_pc_plus4    = pc_plus4;
  assign if_instr       = ibus_rdata;
  assign if_pred_taken  = pred_taken;
  assign if_pred_target = pred_target;
  assign if_pred_ctr    = pred_ctr;
  assign id_en          = boot_done && ibus_valid;
  assign if_fault       = id_en && ibus_fault;
  assign if_pf          = id_en && ibus_page_fault;

  // ==========================================================================
  // 3. ID 段：指令译码、寄存器读、取指异常屏蔽与 ID/EX 寄存
  // ==========================================================================
  assign id_rs1 = if_instr[19:15];
  assign id_rs2 = if_instr[24:20];
  assign id_rd  = if_instr[11:7];

  // 原始源寄存器索引直接送入 hazard_unit 比较器，由 id_valid 在末级门控 load_use，
  // 打破 I-Cache 命中/有效标志 -> 比较器的串行依赖链，缩短 ID 停顿关键路径。
  assign id_rs1_haz = id_rs1;
  assign id_rs2_haz = id_rs2;

  control_unit #(.XLEN(XLEN)) u_ctrl (
    .instr (if_instr),
    .ctrl  (id_ctrl_raw)
  );

  // 取指未就绪 (!id_en) 或本条指令已触发取指访问/缺页异常时，将控制束强置为 CTRL_NOP，
  // 防止损坏的指令字误触发访存/写寄存器/CSR，同时保留 if_fault/if_pf 与 pc 流至 EX 精确陷入。
  always @(*) begin
    id_ctrl = (id_en && !if_fault && !if_pf) ? id_ctrl_raw : `CTRL_NOP;
  end

  imm_gen #(.XLEN(XLEN)) u_imm (
    .instr   (if_instr),
    .fmt     (id_ctrl[`CTRL_IMM_FMT]),
    .imm_out (id_imm)
  );

  // 32×32-bit 通用寄存器堆 (内部带 WB->ID 同拍写回前递旁路，x0 恒为 0)
  regfile #(.XLEN(XLEN), .NUM_REGS(32)) u_regfile (
    .clk       (clk),
    .we        (wb_reg_write),
    .waddr     (wb_rd),
    .wdata     (wb_data),
    .raddr1    (id_rs1),
    .raddr2    (id_rs2),
    .rdata1    (id_rs1_data),
    .rdata2    (id_rs2_data),
    .dbg_raddr (dbg_raddr),
    .dbg_rdata (dbg_rdata)
  );

  // ID/EX 流水寄存器: 内部控制段优先级 flush > !stall(hold_mem) > bubble(id_ex_bubble)，
  // 数据段仅受 !hold_mem 门控 (脱离 load_use/pipe_stall 关键路径)。
  id_ex_reg u_id_ex (
    .clk            (clk),
    .rst            (rst),
    .flush          (id_ex_flush),
    .stall          (hold_mem),
    .bubble         (id_ex_bubble),
    .valid_in       (id_en),
    .if_fault_in    (if_fault),
    .if_pf_in       (if_pf),
    .instr_in       (if_instr),
    .ctrl_in        (id_ctrl),
    .pc_in          (if_pc),
    .pc_plus4_in    (if_pc_plus4),
    .rs1_data_in    (id_rs1_data),
    .rs2_data_in    (id_rs2_data),
    .imm_in         (id_imm),
    .rs1_addr_in    (id_rs1),
    .rs2_addr_in    (id_rs2),
    .rd_addr_in     (id_rd),
    .pred_taken_in  (if_pred_taken),
    .pred_target_in (if_pred_target),
    .pred_ctr_in    (if_pred_ctr),
    .ctrl           (id_ex_ctrl),
    .valid          (id_ex_valid),
    .if_fault       (id_ex_if_fault),
    .if_pf          (id_ex_if_pf),
    .instr          (id_ex_instr),
    .pc             (id_ex_pc),
    .pc_plus4       (id_ex_pc_plus4),
    .rs1_data       (id_ex_rs1_data),
    .rs2_data       (id_ex_rs2_data),
    .imm            (id_ex_imm),
    .rs1_addr       (id_ex_rs1),
    .rs2_addr       (id_ex_rs2),
    .rd_addr        (id_ex_rd),
    .pred_taken     (id_ex_pred_taken),
    .pred_target    (id_ex_pred_target),
    .pred_ctr       (id_ex_pred_ctr)
  );

  // ==========================================================================
  // 4. EX 段：前递多路复用、ALU、RV32M 乘除法与分支判定
  // ==========================================================================
  // ---- 前递数据源与 3:1 前递 Mux (C-10 预选 + Round 2/3 加速) ----
  //   - FWD_EX_MEM: 来自 EX/MEM 寄存器的 ex_mem_alu_out (JAL/JALR 的 PC+4、CSR 读值、
  //                 乘除法结果已在上一拍 EX 统合进 ex_result，无需在 MEM 段再做多路选择)；
  //   - FWD_MEM_WB: 来自 MEM/WB 寄存器；若上一条 Load 在 MEM 拍命中 256 B L0D (mem_wb_fast_load=1)，
  //                 已由纯 FF mem_wb_load_data 直接前递，使 Load-Use 距离 1 仅需 1 拍气泡、距离 2 零气泡！
  //   - FWD_REG:    直接采用 ID 拍读入并寄存的 id_ex_rs1_data / id_ex_rs2_data。
  wire [31:0] ex_mem_fwd_data = ex_mem_alu_out;
  wire [31:0] fwd_wb_data     = mem_wb_fast_load ? mem_wb_load_data : mem_wb_alu_out;

  always @(*) begin
    ex_rs1 = (id_ex_fwd_a == `FWD_EX_MEM) ? ex_mem_fwd_data :
             (id_ex_fwd_a == `FWD_MEM_WB) ? fwd_wb_data : id_ex_rs1_data;
    ex_rs2 = (id_ex_fwd_b == `FWD_EX_MEM) ? ex_mem_fwd_data :
             (id_ex_fwd_b == `FWD_MEM_WB) ? fwd_wb_data : id_ex_rs2_data;
    ex_a   = (id_ex_ctrl[`CTRL_ALU_A_SRC] == `ALU_A_PC)   ? id_ex_pc :
             (id_ex_ctrl[`CTRL_ALU_A_SRC] == `ALU_A_ZERO) ? 32'd0 : ex_rs1;
    ex_b   = (id_ex_ctrl[`CTRL_ALU_B_SRC] == `ALU_B_IMM)  ? id_ex_imm : ex_rs2;
    // RV32A 原子指令无立即数偏移，有效地址直接等于 rs1
    ex_amo_addr = ex_rs1;
  end

  alu #(.XLEN(XLEN)) u_alu (
    .a   (ex_a),
    .b   (ex_b),
    .op  (id_ex_ctrl[`CTRL_ALU_OP]),
    .out (ex_alu_out)
  );

  // ---- RV32M 乘除法单元发射与 md_held 重叠停顿保护 (C-12c) ----
  // 为什么要加 1 拍操作数寄存 (md_a_r / md_b_r / md_op_r)？
  //   彻底斩断 "前递 Mux -> 32×32 DSP48E1 乘法器 / 恢复余数除法器" 组合长链！
  // 为什么必须引入 md_held 与 md_res_hold？
  //   设想如下典型重叠场景：EX 段的 MUL/DIV 刚好算完 (md_done=1)，但同一拍 MEM 段的
  //   D-Cache 缺失或非对齐拆分拉高了 lsu_stall=1，导致 hold_mem=1 冻结整个后端，EX 指令
  //   本拍无法推进到 EX/MEM！
  //     - 若直接清零 md_served，次拍该指令仍留在 EX，md_start 会再次拉高导致重复发射；
  //     - 若不清零也不锁存结果，muldiv 输出可能随 op 撤销丢失。
  //   解法：当 md_done && lsu_stall 时，把 md_result 锁入 md_res_hold，置 md_held <= 1'b1
  //   并保持 md_served=1 (同时 md_op_eff 退回 ALU_ADD 让 muldiv 归空闲)，拉低 md_busy；
  //   待 lsu_stall 撤销后，ex_result 经 md_result_eff 取回锁存结果顺利流入 EX/MEM，再清双标志！
  //   若中途爆出 any_bus_fault，立即清零 md_served/md_held，防止异常冲刷后残留脏状态。
  always @(*) begin
    case (id_ex_ctrl[`CTRL_ALU_OP])
      `ALU_MUL, `ALU_MULH, `ALU_MULHSU, `ALU_MULHU,
      `ALU_DIV, `ALU_DIVU, `ALU_REM,    `ALU_REMU: is_muldiv = 1'b1;
      default:                                     is_muldiv = 1'b0;
    endcase
  end

  wire       is_muldiv_eff = is_muldiv && !redir_kill && !any_bus_fault;
  wire       md_start      = is_muldiv_eff && !md_served;
  wire       md_done       = md_served && !md_held && !md_busy_raw;
  wire [4:0] md_op_eff     = (md_served && !md_held) ? md_op_r : `ALU_ADD;
  assign     md_busy       = md_start || (md_served && !md_done && !md_held);
  wire [31:0] md_result_eff = md_held ? md_res_hold : md_result;

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      md_a_r      <= 32'd0;
      md_b_r      <= 32'd0;
      md_op_r     <= `ALU_ADD;
      md_served   <= 1'b0;
      md_held     <= 1'b0;
      md_res_hold <= 32'd0;
    end
    else if (any_bus_fault) begin
      // 后端出现总线/缺页故障冲刷流水线，撤销在途乘除法状态
      md_served <= 1'b0;
      md_held   <= 1'b0;
    end
    else begin
      if (md_start) begin
        // 首拍发射: 锁存前递后的操作数与操作码，置 md_served=1 避免重复启动
        md_a_r    <= ex_rs1;
        md_b_r    <= ex_rs2;
        md_op_r   <= id_ex_ctrl[`CTRL_ALU_OP];
        md_served <= 1'b1;
        md_held   <= 1'b0;
      end
      else if (md_done) begin
        if (lsu_stall) begin
          // 与 D-Cache 缺失/LSU 停顿重叠: 锁存结果并保持 md_served=1，防止重复发射
          md_held     <= 1'b1;
          md_res_hold <= md_result;
        end
        else begin
          // 后端畅通: 本拍随 EX/MEM 锁存前进，复位乘除法握手状态
          md_served <= 1'b0;
          md_held   <= 1'b0;
        end
      end
      else if (md_held && !lsu_stall) begin
        // 重叠停顿解除: 暂存结果本拍已送入 EX/MEM，清理双标志
        md_served <= 1'b0;
        md_held   <= 1'b0;
      end
    end
  end

  muldiv #(.XLEN(XLEN)) u_muldiv (
    .clk    (clk),
    .rst    (rst),
    .cancel (any_bus_fault),
    .op     (md_op_eff),
    .a      (md_a_r),
    .b      (md_b_r),
    .result (md_result),
    .busy   (md_busy_raw)
  );

  // EX 段写回/地址统一汇流 (Round 2: 将 JAL/JALR 的 PC+4、乘除法、CSR 读值、AMO 地址全部
  // 在 EX 合并进单一 32-bit ex_result，令后续 EX/MEM 前递与 WB 选择极度精简)
  assign ex_result = (id_ex_ctrl[`CTRL_WB_SRC] == `WB_PC4) ? id_ex_pc_plus4
                   : is_muldiv                             ? md_result_eff
                   : is_csr                                ? csr_rdata
                   : id_ex_ctrl[`CTRL_AMO_EN]              ? ex_amo_addr
                   :                                         ex_alu_out;

  // ---- 条件分支判定与跳转目标计算 ----
  branch_unit #(.XLEN(XLEN)) u_branch (
    .rs1         (ex_rs1),
    .rs2         (ex_rs2),
    .branch_type (id_ex_ctrl[`CTRL_BRANCH_TYPE]),
    .taken       (ex_taken)
  );

  // JALR 目标 = (rs1 + imm) & ~1；JAL / BRANCH 目标 = pc + imm
  wire [31:0] ex_ctrl_operand_a = (id_ex_ctrl[`CTRL_PC_SEL] == `PC_JR) ? ex_rs1 : id_ex_pc;
  wire [31:0] ex_ctrl_sum       = ex_ctrl_operand_a + id_ex_imm;

  // C-14 单链 JALR 目标预测比对优化:
  //   常规写法需先算 ex_ctrl_sum = ex_rs1 + id_ex_imm (32-bit 加法)，再和 id_ex_pred_target 比较，
  //   构成两条串行进位链。利用恒等式 (rs1 + imm) & ~1 == pred_target <=> (rs1 - (pred_target - imm))[31:1] == 0
  //   (因 pred_target 已保证 4 字节对齐，bit0=0)，在 ID 拍预算出 id_jr_p = if_pred_target - id_imm
  //   并寄存为 id_ex_jr_p，EX 拍仅需 1 次减法判高 31 位全 0，彻底省掉 1 条 32-bit 进位链！
  wire [31:0] ex_jr_diff  = ex_rs1 - id_ex_jr_p;
  wire        ex_jr_match = (ex_jr_diff[31:1] == 31'd0);

  assign ex_pc_target = (id_ex_ctrl[`CTRL_PC_SEL] == `PC_JR)
                        ? {ex_ctrl_sum[31:1], 1'b0}
                        : ex_ctrl_sum;

  assign actual_taken = ((id_ex_ctrl[`CTRL_PC_SEL] == `PC_BR) && ex_taken) ||
                        (id_ex_ctrl[`CTRL_PC_SEL] == `PC_J) ||
                        (id_ex_ctrl[`CTRL_PC_SEL] == `PC_JR);

  // ---- IALIGN=32 指令目标地址非对齐检查 (Cause 0: Instruction Address Misaligned) ----
  // 本核不实现 RVC (16-bit 压缩指令)，因此任何生效跳转的目标地址必须 4 字节对齐 (bit[1:0]==00；
  // JALR 已硬件清零 bit0，故仅需检查 bit1)。
  // 精妙之处：
  //   1. 仅用低 2 位直接判断非对齐 (ex_jr_lo2[1] / ex_bj_mis)，不依赖完整 32-bit 加法器；
  //   2. 拆分为 insn_misalign_fast (JAL/JALR) 与 br_misalign_cond (条件分支)，并最终全部经
  //      1 拍寄存精确陷阱 ex_pend_trap_r 触发，彻底斩断 branch_unit 32-bit 比较链 ->
  //      trap_enter -> pc_flush -> ibus_addr -> I-Cache 关键路径！
  wire [1:0] ex_jr_lo2          = ex_rs1[1:0] + id_ex_imm[1:0];
  wire       ex_bj_mis          = id_ex_pc[1] ^ id_ex_imm[1];
  assign     insn_misalign_fast = ((id_ex_ctrl[`CTRL_PC_SEL] == `PC_JR) && ex_jr_lo2[1]) ||
                                  ((id_ex_ctrl[`CTRL_PC_SEL] == `PC_J)  && ex_bj_mis);
  assign     br_misalign_cond   = (id_ex_ctrl[`CTRL_PC_SEL] == `PC_BR) && ex_taken && ex_bj_mis;
  assign     insn_misalign      = insn_misalign_fast || br_misalign_cond;

  assign actual_target = actual_taken ? ex_pc_target : id_ex_pc_plus4;

  // 预测正确判据: 方向一致，且若实际跳走则预测目标与真实目标完全匹配
  wire ex_tgt_match = (id_ex_ctrl[`CTRL_PC_SEL] == `PC_JR) ? ex_jr_match
                                                           : (ex_pc_target == id_ex_pred_target);
  assign pred_ok      = (actual_taken == id_ex_pred_taken) &&
                        (!actual_taken || ex_tgt_match);
  // 仅当 EX 存在有效指令 (id_ex_valid) 且非错路/非对齐/总线故障时才允许重定向，
  // 防止 I-Cache 缺失气泡期间残留预测位误触发分支纠正跳过真实指令！
  assign redirect_raw = id_ex_valid && !pred_ok && !redir_kill && !insn_misalign && !any_bus_fault;

  // ==========================================================================
  // 5. EX 段特权子系统：Zicsr / FENCE.I / SFENCE.VMA / WFI 与精确陷阱仲裁
  // ==========================================================================
  wire su_en = (ENABLE_SU != 0);

  // ---- Zicsr 指令读写与 Round 6 写使能时序剪枝 ----
  // 规范 §2.8:
  //   - CSRRW / CSRRWI (cmd=01): 始终产生写意图 (csr_wr_req=1)；
  //   - CSRRS / CSRRC / CSRRSI / CSRRCI (cmd=10/11): 仅当 rs1 编号!=0 或 uimm!=0 时构成写意图
  //     (若为 0 则仅为纯读，访问只读 CSR 不会触发非法指令异常)。
  // Round 6 剪枝:
  //   1. ex_csr_addr 限扇出 24 (原 114 -> 24)，压缩 CSR 读写译码布线延迟；
  //   2. csr_we 仅以 1 级特权级比对 csr_priv_ok (priv_o >= addr[9:8]) 门控，彻底绕过
  //      csr_file 内部 5 级 csr_exists / csr_cnt_bad / csr_illegal 组合树！(安全依据:
  //      只读/计数器/不存在 CSR 本来就不在 csr_file 写 case 中，satp.TVM 在 csr_file
  //      就地拦截，且 is_csr=1 时同拍 exc_req 恒 0。)
  assign is_csr     = (id_ex_ctrl[`CTRL_SYS_OP] == `SYS_CSR) && !redir_kill;
  assign csr_src    = id_ex_ctrl[`CTRL_CSR_SRC_IMM] ? {27'b0, id_ex_ctrl[`CTRL_CSR_UIMM]} : ex_rs1;
  assign csr_wdata  = (id_ex_ctrl[`CTRL_CSR_CMD] == 2'b01) ? csr_src
                    : (id_ex_ctrl[`CTRL_CSR_CMD] == 2'b10) ? (csr_rdata |  csr_src)
                    :                                        (csr_rdata & ~csr_src);
  (* max_fanout = 24 *) wire [11:0] ex_csr_addr = id_ex_ctrl[`CTRL_CSR_ADDR];
  wire csr_priv_ok  = !su_en || (priv_o >= ex_csr_addr[9:8]);
  assign csr_wr_req = (id_ex_ctrl[`CTRL_CSR_CMD] == 2'b01) ||
                      (id_ex_ctrl[`CTRL_CSR_SRC_IMM] ? (id_ex_ctrl[`CTRL_CSR_UIMM] != 5'd0)
                                                     : (id_ex_rs1 != 5'd0));
  assign csr_we     = is_csr && !lsu_stall && !any_bus_fault && csr_wr_req && csr_priv_ok;

  // ---- 特权指令合法性校验 (RISC-V Priv Spec v1.12 §3.1.6.5 / §3.3.2 / §3.3.3 / §4.2.1) ----
  //   - MRET:       仅 M-mode 合法；
  //   - SRET:       须开启 S/U、非 U-mode，且 S-mode 下若 mstatus.TSR=1 则触发非法指令陷阱；
  //   - WFI:        U-mode 非法，S-mode 下若 mstatus.TW=1 则触发非法指令陷阱；
  //   - SFENCE.VMA: 须开启 S/U、非 U-mode，且 S-mode 下若 mstatus.TVM=1 则触发非法指令陷阱。
  wire is_mret_op     = (id_ex_ctrl[`CTRL_SYS_OP] == `SYS_MRET);
  wire is_sret_op     = (id_ex_ctrl[`CTRL_SYS_OP] == `SYS_SRET);
  wire is_wfi_op      = (id_ex_ctrl[`CTRL_SYS_OP] == `SYS_WFI);
  wire is_sfence_op   = (id_ex_ctrl[`CTRL_SYS_OP] == `SYS_SFENCE);

  wire mret_illegal   = is_mret_op   && su_en && (priv_o != `PRIV_M);
  wire sret_illegal   = is_sret_op   && (!su_en || (priv_o == `PRIV_U) || ((priv_o == `PRIV_S) && mstatus_tsr));
  wire wfi_illegal    = is_wfi_op    && su_en && ((priv_o == `PRIV_U) || ((priv_o == `PRIV_S) && mstatus_tw));
  wire sfence_illegal = is_sfence_op && (!su_en || (priv_o == `PRIV_U) || ((priv_o == `PRIV_S) && mstatus_tvm));
  wire priv_illegal   = mret_illegal || sret_illegal || wfi_illegal || sfence_illegal;

  assign is_mret      = is_mret_op && !mret_illegal;
  assign mret_req_int = is_mret && !lsu_stall && !any_bus_fault && !redir_kill;

  assign is_sret      = is_sret_op && !sret_illegal;
  assign sret_req_int = is_sret && !lsu_stall && !any_bus_fault && !redir_kill;

  // ---- FENCE.I 指令缓存同步握手 ----
  // 等待外部 D-Cache 回写全部脏行且 I-Cache 完成全量失效 (fencei_done=1) 后，
  // 同步清空 BTB/RAS 并冲刷已预取的旧指令流，从 PC+4 重新取指。
  assign is_fencei    = (id_ex_ctrl[`CTRL_SYS_OP] == `SYS_FENCEI) && !redir_kill && !any_bus_fault;
  assign fencei_req   = is_fencei && !lsu_stall;
  assign fencei_stall = is_fencei && !fencei_done;
  assign fencei_taken = is_fencei && fencei_done && !lsu_stall;

  // ---- SFENCE.VMA 虚存 TLB 刷新握手 ----
  // 通知 sv32_mmu 刷新 ITLB/DTLB (等待 sfence_done=1)，同步清空 BTB/RAS 并重定向至 PC+4。
  assign is_sfence    = is_sfence_op && !sfence_illegal && !redir_kill && !any_bus_fault;
  assign sfence_req   = is_sfence && !lsu_stall;
  assign sfence_vaddr = ex_rs1;
  assign sfence_stall = is_sfence && !sfence_done;
  assign sfence_taken = is_sfence && sfence_done && !lsu_stall;

  // ---- 写 satp 后立即刷新 TLB 并串行化流水线 ----
  // Linux/OpenSBI 切换页表写入 satp (0x180) 后，同拍送出 satp_flush 清空 MMU valid FF，
  // 并经 satp_we_taken 冲刷 BTB/RAS 与前端预取流，确保 PC+4 立即按新页表翻译！
  wire satp_addr_hit   = (ex_csr_addr == 12'h180);
  wire satp_priv_ok    = (priv_o == `PRIV_M) || ((priv_o == `PRIV_S) && !mstatus_tvm);
  assign satp_we_taken = su_en && is_csr && csr_wr_req && satp_addr_hit && satp_priv_ok &&
                         !lsu_stall && !any_bus_fault && !redir_kill;
  assign satp_flush    = su_en && is_csr && csr_wr_req && satp_addr_hit && satp_priv_ok;

  // ---- WFI 低功耗等待中断 ----
  // 停顿直到任一使能中断挂起 (wfi_wake 无视全局 mstatus.MIE/SIE，符合 Spec §3.3.3)；
  // 唤醒后本条 WFI 顺序退休，由紧随的 PC+4 处决定是否陷入中断。
  assign is_wfi    = is_wfi_op && !wfi_illegal && !redir_kill && !any_bus_fault;
  assign wfi_stall = is_wfi && !wfi_wake;

  // ---- WB 段与 MEM 多拍阶段总线访问/缺页故障判别 ----
  // 总线契约: dcache/sv32_mmu 仅在响应拍 (dbus_stall=0) 才拉高 dbus_fault 或 dbus_page_fault。
  // 故障归属区分 (lsu_mem_resp):
  //   - lsu_mem_resp=1 (LSU 处于 S_HEAD / S_TAIL 拆分访存或 S_AMO 读相): 响应归属仍在 MEM 段的指令 -> mem_fault；
  //     若是拆分尾字出错 (lsu_in_tail=1)，依规范 mtval/stval 填跨边界的尾字起始地址 ({addr[31:2], 2'b00} + 4)；
  //   - lsu_mem_resp=0 (普通单字 Load/Store 或 AMO 写相): 指令上一拍已进入 WB 段 -> wb_fault；
  //     须叠加 `!wb_committed` 保护，防止 WB 更老指令已安全退休后被后续停顿期间的异常误伤！
  // Round 6B: wb_is_mem / wb_is_load 已在 mem_wb_reg 预寄存为纯 FF，wb_fault 缩至单级 LUT！
  wire any_dbus_err      = dbus_fault || dbus_page_fault;
  wire mem_fault_is_load = ex_mem_ctrl[`CTRL_MEM_READ] ||
                           (ex_mem_ctrl[`CTRL_AMO_EN] && (ex_mem_ctrl[`CTRL_AMO_OP] == `AMO_LR));

  reg        wb_committed;
  assign mem_fault       = any_dbus_err && lsu_mem_resp && ex_mem_valid;
  assign wb_fault        = any_dbus_err && !lsu_mem_resp && wb_is_mem && !wb_committed;
  assign wb_fault_cause  = dbus_page_fault
                           ? (wb_is_load        ? `CAUSE_LOAD_PAGE   : `CAUSE_STORE_PAGE)
                           : (wb_is_load        ? `CAUSE_LOAD_ACCESS : `CAUSE_STORE_ACCESS);
  assign mem_fault_cause = dbus_page_fault
                           ? (mem_fault_is_load ? `CAUSE_LOAD_PAGE   : `CAUSE_STORE_PAGE)
                           : (mem_fault_is_load ? `CAUSE_LOAD_ACCESS : `CAUSE_STORE_ACCESS);
  assign mem_fault_tval  = lsu_in_tail ? ({ex_mem_alu_out[31:2], 2'b00} + 32'd4) : ex_mem_alu_out;

  // AMO 原子指令规范要求天然 4 字节对齐 (低 2 位非零报 Load/Store Address Misaligned)
  wire amo_misalign = id_ex_ctrl[`CTRL_AMO_EN] && (ex_amo_addr[1:0] != 2'b00);
  wire ex_illegal   = id_ex_ctrl[`CTRL_ILLEGAL] || csr_illegal || priv_illegal;

  // 1 拍寄存精确陷阱寄存器组 (服务 ex_illegal / insn_misalign / amo_misalign)
  reg        ex_pend_trap_r;
  reg [3:0]  ex_pend_cause_r;
  reg [31:0] ex_pend_pc_r;
  reg [31:0] ex_pend_tval_r;

  // 在途访存跟踪 (供 id_sys_stall 串行化 SYSTEM/FENCE/取指异常 与 irq_take 防冲突)
  wire ex_mem_is_mem = ex_mem_valid &&
                       (ex_mem_ctrl[`CTRL_MEM_READ] || ex_mem_ctrl[`CTRL_MEM_WRITE] || ex_mem_ctrl[`CTRL_AMO_EN]);
  wire id_ex_is_mem  = id_ex_valid && !redir_kill &&
                       (id_ex_ctrl[`CTRL_MEM_READ] || id_ex_ctrl[`CTRL_MEM_WRITE] || id_ex_ctrl[`CTRL_AMO_EN]);

  wire [3:0] ecall_cause = (!su_en || (priv_o == `PRIV_M)) ? `CAUSE_ECALL_M
                         : (priv_o == `PRIV_S)             ? `CAUSE_ECALL_S
                         :                                   `CAUSE_ECALL_U;

  // ---- 精确异常优先级链与 100 MHz 关键路径解耦 ----
  // 为什么把 ex_illegal / insn_misalign / amo_misalign 延后 1 拍走 ex_pend_trap_r，
  // 而将 if_pf / if_fault / ECALL / EBREAK 留在即时 exc_req？
  //   - 后四者完全来自 id_ex_reg 纯 FF，不依赖 ex_rs1 前递也不依赖 csr_illegal 大树，
  //     直接进 trap_req -> trap_enter -> pc_flush -> pc_next 时序极短；
  //   - 前三者依赖 ex_rs1 (L0D 前递/加法器/分支比较器) 或 csr_illegal 译码树，若直接进
  //     trap_req 会形成 u_mem_wb -> ex_rs1 -> trap_to_s -> pc_next -> I$/BHT 致命违例！
  //   - 经 ex_pend_trap_r 寄存 1 拍后变为纯 FF，同拍由 ex_mem_squash 阻止该条错误指令进 MEM，
  //     次拍由 redir_kill 全面杀死已滑入 EX 的错路径指令 X0，100% 等价于精确异常！
  //
  // 全局精确陷阱优先级 (严格遵守程序顺序，最老指令最高优先):
  //   1. wb_fault       (最老: WB 段访存物理访问错 / 缺页错, mepc=mem_wb_pc)
  //   2. mem_fault      (次老: MEM 段多拍拆分/AMO 读相错, mepc=ex_mem_pc)
  //   3. ex_pend_trap_r (上拍 EX 寄存陷阱: 非法指令 / 跳转非对齐 / AMO 非对齐, mepc=ex_pend_pc_r)
  //   4. exc_req        (本拍 EX 即时同步异常: 取指缺页 > 取指访问错 > ECALL > EBREAK, mepc=id_ex_pc)
  //   5. irq_take       (最低: 异步外部/定时/软件中断, 附着在合法可重启的 id_ex_pc 上)
  assign exc_req    = !lsu_stall && !redir_kill && !any_bus_fault && (
                        id_ex_if_pf ||
                        id_ex_if_fault ||
                        (id_ex_ctrl[`CTRL_SYS_OP] == `SYS_ECALL) ||
                        (id_ex_ctrl[`CTRL_SYS_OP] == `SYS_EBREAK));

  assign exc_cause  = id_ex_if_pf                                ? `CAUSE_INSN_PAGE
                    : id_ex_if_fault                             ? `CAUSE_INSN_ACCESS
                    : (id_ex_ctrl[`CTRL_SYS_OP] == `SYS_ECALL)   ? ecall_cause
                    :                                              `CAUSE_BREAKPOINT;

  // 异步中断受理屏蔽条件:
  //   不在 CSR / xRET / WFI / FENCE.I / SFENCE 指令上抢占 (杜绝 csr_we 与 irq_take 同拍竞争)；
  //   不在 MEM 尚有在途访存 (!ex_mem_is_mem) 时抢占 (避免老访存异常与异步中断纠缠)；
  //   不在可能触发条件分支非对齐的指令上抢占 (确保同步异常优先于异步中断)。
  assign irq_take   = irq_pending && !hold_mem && !exc_req && !any_bus_fault &&
                      !is_csr && !is_mret && !is_sret && !is_wfi && !is_fencei && !is_sfence && !ex_mem_is_mem &&
                      !((id_ex_ctrl[`CTRL_PC_SEL] == `PC_BR) && ex_bj_mis) &&
                      id_ex_valid && !redir_kill;

  // 精确异常保序: 若 WB 段仍有更老访存在途 (dbus_stall=1)，必须等其返回 (退休或优先报 wb_fault)
  // 后才触发年轻指令的 ex_pend_trap_r，杜绝特权级提前切换篡改 PTW walk_priv 或双重陷阱覆盖 sepc/scause!
  wire ex_pend_trap_fire = ex_pend_trap_r && !dbus_stall;

  assign trap_req   = wb_fault || mem_fault || ex_pend_trap_fire || exc_req || irq_take;
  assign trap_cause = wb_fault          ? {1'b0, wb_fault_cause}
                    : mem_fault         ? {1'b0, mem_fault_cause}
                    : ex_pend_trap_fire ? {1'b0, ex_pend_cause_r}
                    : exc_req           ? {1'b0, exc_cause}
                    :                     irq_cause;
  wire [31:0] trap_pc_sel = wb_fault          ? mem_wb_pc
                          : mem_fault         ? ex_mem_pc
                          : ex_pend_trap_fire ? ex_pend_pc_r
                          :                     id_ex_pc;
  assign trap_tval  = wb_fault                       ? mem_wb_alu_out
                    : mem_fault                      ? mem_fault_tval
                    : ex_pend_trap_fire              ? ex_pend_tval_r
                    : (id_ex_if_pf || id_ex_if_fault)? id_ex_pc
                    :                                  32'd0;

  wire [15:0] csr_medeleg;

  // ---- Round 6B: 4 路并行异常委托预译码 (trap_exc_deleg) ----
  // 为什么不在 csr_file 里直接算 `medeleg[trap_cause[3:0]]`？
  //   若先多级优先仲裁出 4-bit trap_cause，再做 16:1 索引 medeleg，就会把
  //   any_bus_fault -> trap_cause -> medeleg[16:1] -> trap_to_s -> trap_vector -> pc_next -> BHT/I$
  //   串成 100 MHz 最大时序瓶颈！
  //   改为 4 路完全并行预查 medeleg 固定位 (Load/Store PF=13/15, AF=5/7, Insn PF=12, AF=1,
  //   ECALL_S/U=9/8, EBREAK=3; ex_pend_cause_r 本身是纯 FF)，再用与 trap_cause 同构的 4:1
  //   选择输出 trap_exc_deleg，彻底斩断该条关键路径！
  wire deleg_wb   = dbus_page_fault ? (wb_is_load        ? csr_medeleg[13] : csr_medeleg[15])
                                    : (wb_is_load        ? csr_medeleg[5]  : csr_medeleg[7]);
  wire deleg_mem  = dbus_page_fault ? (mem_fault_is_load ? csr_medeleg[13] : csr_medeleg[15])
                                    : (mem_fault_is_load ? csr_medeleg[5]  : csr_medeleg[7]);
  wire deleg_pend = csr_medeleg[ex_pend_cause_r];
  wire deleg_ecall = (priv_o == `PRIV_S) ? csr_medeleg[9] :
                     (priv_o == `PRIV_U) ? csr_medeleg[8] : 1'b0;
  wire deleg_exc  = id_ex_if_pf                                ? csr_medeleg[12]
                  : id_ex_if_fault                             ? csr_medeleg[1]
                  : (id_ex_ctrl[`CTRL_SYS_OP] == `SYS_ECALL)   ? deleg_ecall
                  :                                              csr_medeleg[3];
  wire trap_exc_deleg = wb_fault          ? deleg_wb
                      : mem_fault         ? deleg_mem
                      : ex_pend_trap_fire ? deleg_pend
                      :                     deleg_exc;
  wire trap_is_irq    = !(wb_fault || mem_fault || ex_pend_trap_fire || exc_req);

  csr_file #(
    .ENABLE_SU   (ENABLE_SU),
    .MTVEC_RESET (MTVEC_RESET)
  ) u_csr (
    .clk            (clk),
    .rst            (rst),
    .csr_op_en      (is_csr),
    .csr_wr_req     (csr_wr_req),
    .raddr          (ex_csr_addr),
    .rdata          (csr_rdata),
    .csr_illegal    (csr_illegal),
    .we             (csr_we),
    .csr_cmd        (id_ex_ctrl[`CTRL_CSR_CMD]),
    .csr_src_seip   (csr_src[9]),
    .waddr          (ex_csr_addr),
    .wdata          (csr_wdata),
    .trap_req       (trap_req),
    .trap_cause     (trap_cause),
    .trap_is_irq    (trap_is_irq),
    .trap_exc_deleg (trap_exc_deleg),
    .trap_pc        (trap_pc_sel),
    .trap_tval      (trap_tval),
    .trap_enter     (trap_enter),
    .trap_vector    (trap_vector),
    .medeleg_o      (csr_medeleg),
    .mret_req     (mret_req_int),
    .mret_taken   (mret_taken),
    .mret_pc      (mret_pc),
    .sret_req     (sret_req_int),
    .sret_taken   (sret_taken),
    .sret_pc      (sret_pc),
    .instret_inc  (instret_inc),
    .mtime_i      (mtime_i),
    .irq_sw       (irq_sw),
    .irq_timer    (irq_timer),
    .irq_ext      (irq_ext),
    .irq_sext     (irq_sext),
    .irq_pending  (irq_pending),
    .irq_cause    (irq_cause),
    .wfi_wake     (wfi_wake),
    .priv_o       (priv_o),
    .satp_o       (satp_o),
    .i_xlate_en_o (i_xlate_en_o),
    .mstatus_sum  (mstatus_sum),
    .mstatus_mxr  (mstatus_mxr),
    .mstatus_mprv (mstatus_mprv),
    .mstatus_mpp  (mstatus_mpp),
    .mstatus_tvm  (mstatus_tvm),
    .mstatus_tw   (mstatus_tw),
    .mstatus_tsr  (mstatus_tsr)
  );

  // ==========================================================================
  // 6. C-11/C-15 寄存重定向 (br_redir_r) + 1 拍寄存精确陷阱 (ex_pend_trap_r)
  // ==========================================================================
  // 两拍精准协作时间轴 (以 EX 发现分支误预测 br_redir_eff=1 或延迟异常 ex_pend_trap_eff=1 为 T 拍):
  //   - T 拍:
  //       * 锁存 br_redir_r / br_tgt_r 或 ex_pend_trap_r / cause / pc / tval；
  //       * 若为分支误预测: 分支指令本身 (如 JAL/JALR 写 rd) 正常流出到 EX/MEM；
  //       * 若为延迟异常:   ex_mem_squash=1 当拍把该异常指令抹除为 NOP，确保绝不进 MEM 或写 rd！
  //       * 此时原本紧跟在 ID 段的错路径指令 X0 随正常时钟沿滑入 ID/EX。
  //   - T+1 拍:
  //       * redir_kill = br_redir_r || ex_pend_trap_r 立即拉高！
  //       * 全面封杀已在 EX 的错路径指令 X0 的一切副作用 (CSR 写、异常、中断、xRET、BTB/RAS、
  //         乘除法、分支重定向、load-use 前递源以及 ex_mem_squash 禁入 MEM)；
  //       * 若为 br_redir_r: pc_flush=1 经 br_tgt_r 冲刷 PC 与 I-Cache，id_ex_flush=1 清空 ID/EX；
  //       * 若为 ex_pend_trap_r: trap_req=1 -> trap_enter=1 -> trap_redir=1，经 trap_vector 冲刷
  //         PC 与 I-Cache，同时块内 `else if (trap_redir)` 清零 br_redir_r/ex_pend_trap_r。
  //   - 优先级兜底: 若 T+1 拍恰好有更老的 wb_fault / mem_fault 触发 trap_redir，直接清零
  //     br_redir_r 与 ex_pend_trap_r，确保老访存异常绝对优先！
  assign br_redir     = redirect;
  assign br_redir_eff = br_redir && !trap_redir && !redir_kill && !any_bus_fault;
  // 若指令在取指阶段已报 if_fault/if_pf，其控制束已被置 NOP，不再重复触发非法指令异常
  wire   ill_defer_cond   = ex_illegal && !id_ex_if_fault && !id_ex_if_pf;
  wire   ex_pend_trap_eff = id_ex_valid && (ill_defer_cond || insn_misalign || amo_misalign) &&
                            !hold_mem && !trap_redir && !redir_kill && !any_bus_fault;
  // 延迟陷阱原因码优先级: 非法指令 > 跳转目标非对齐 > AMO 地址非对齐 (LR 归 Load, 其余归 Store)
  wire [3:0] ex_pend_cause_in = ill_defer_cond                         ? `CAUSE_ILLEGAL
                              : insn_misalign                          ? `CAUSE_INSN_MISALIGN
                              : (id_ex_ctrl[`CTRL_AMO_OP] == `AMO_LR)  ? `CAUSE_LOAD_MISALIGN
                              :                                          `CAUSE_STORE_MISALIGN;
  // 依 RISC-V 规范填入对应 mtval/stval: 非法指令填指令码、跳转非对齐填目标 PC、AMO 填访存地址
  wire [31:0] ex_pend_tval_in = ill_defer_cond ? id_ex_instr
                              : insn_misalign  ? ex_pc_target
                              :                  ex_amo_addr;

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      br_redir_r      <= 1'b0;
`ifndef SYNTHESIS
      br_redir_r2     <= 1'b0;
`endif
      br_tgt_r        <= 32'd0;
      ex_pend_trap_r  <= 1'b0;
      ex_pend_cause_r <= 4'd0;
      ex_pend_pc_r    <= 32'd0;
      ex_pend_tval_r  <= 32'd0;
    end
    else if (trap_redir) begin
      // 任何即时陷入/xRET/FENCE.I/SFENCE/satp 重定向发生时，清空寄存重定向与挂起陷阱防串扰
      br_redir_r      <= 1'b0;
`ifndef SYNTHESIS
      br_redir_r2     <= 1'b0;
`endif
      br_tgt_r        <= 32'd0;
      ex_pend_trap_r  <= 1'b0;
      ex_pend_cause_r <= 4'd0;
      ex_pend_pc_r    <= 32'd0;
      ex_pend_tval_r  <= 32'd0;
    end
    else begin
      br_redir_r      <= br_redir_eff;
`ifndef SYNTHESIS
      br_redir_r2     <= br_redir_r && !hold_mem;
`endif
      br_tgt_r        <= actual_target;
      if (!(ex_pend_trap_r && dbus_stall)) begin
        ex_pend_trap_r  <= ex_pend_trap_eff;
        ex_pend_cause_r <= ex_pend_cause_in;
        ex_pend_pc_r    <= id_ex_pc;
        ex_pend_tval_r  <= ex_pend_tval_in;
      end
    end
  end

  // 全局冲刷与 PC 重定向优先级汇总:
  //   trap_enter > mret_taken > sret_taken > fencei/sfence/satp (PC+4) > br_redir_r (br_tgt_r)
  assign redir_kill  = br_redir_r || ex_pend_trap_r;
  assign redir_flush = br_redir_eff || br_redir_r || ex_pend_trap_eff || ex_pend_trap_r;
  assign trap_redir  = trap_enter || mret_taken || sret_taken || fencei_taken || sfence_taken || satp_we_taken;
  assign any_redir   = redir_flush || trap_redir;
  assign id_ex_flush = trap_redir || br_redir_r;

  assign pc_flush    = trap_redir || (br_redir_r && !ex_pend_trap_r);
  assign pc_flush_pc = trap_enter                                      ? trap_vector
                     : mret_taken                                      ? mret_pc
                     : sret_taken                                      ? sret_pc
                     : (fencei_taken || sfence_taken || satp_we_taken) ? id_ex_pc_plus4
                     :                                                   br_tgt_r;
  assign pc_src      = pred_taken;
  assign pc_target   = pred_target;

  // ==========================================================================
  // 7. 冒险处理单元、id_sys_stall 精确串行化与 C-10/C-14 ID 预选寄存
  // ==========================================================================
  // ---- id_sys_stall 串行化机制 ----
  // 为什么在 ID 阶段要暂停 SYSTEM (CSR/ECALL/EBREAK/MRET/SRET/WFI/SFENCE.VMA)、
  // MISC_MEM (FENCE/FENCE.I) 以及取指故障指令直到在途访存排空 (id_mem_in_flight=0)？
  //   1. 精确异常保证: 若前方 Load/Store 还在 EX/MEM，随后紧跟的 CSR 写 (如改写 satp/mstatus)
  //      或 ECALL 提前在 EX 生效，结果次拍更老的访存才在 WB 爆出 Page/Access Fault，就会造成
  //      不可逆的 CSR 污染或异常顺序倒置；
  //   2. MMU satp_flush 安全性: 保证写 satp 时没有任何在途 D 侧访存或 DTLB/PTW 遍历，
  //      让 sv32_mmu 只需把在途遍历当作投机 I 侧丢弃即可；
  //   3. 100 MHz 时序技巧: id_is_sys_opc 仅比对 5-bit if_instr[6:2] == 5'b11100 (SYSTEM)
  //      或 5'b00011 (MISC_MEM)，只需单级 LUT5！至于非法操作码或非法 funct，全部交由 EX 级
  //      ex_pend_trap_r 1 拍寄存陷阱兜底，在 100% 保证精确异常的同时再砍掉 1 级 LUT6 (~0.85 ns)。
  wire id_is_sys_opc    = (if_instr[6:2] == 5'b11100) || (if_instr[6:2] == 5'b00011);
  wire id_mem_in_flight = id_ex_is_mem || ex_mem_is_mem;
  wire id_sys_stall_raw = id_mem_in_flight && (ibus_fault || ibus_page_fault || id_is_sys_opc);
  wire id_sys_stall     = id_en && id_sys_stall_raw;
  // EX 级多拍功能单元/同步指令忙汇总 (冻结前端、ID/EX、EX/MEM、MEM/WB)
  wire ex_busy_all      = md_busy || wfi_stall || fencei_stall || sfence_stall;

  hazard_unit u_hazard (
    .id_ex_mem_read   ((id_ex_ctrl[`CTRL_MEM_READ] || id_ex_ctrl[`CTRL_AMO_EN]) && !redir_kill),
    .id_ex_reg_write  (id_ex_ctrl[`CTRL_REG_WRITE] && !redir_kill),
    .id_ex_rd         (id_ex_rd),
    .ex_mem_reg_write (ex_mem_ctrl[`CTRL_REG_WRITE]),
    .ex_mem_mem_read  (ex_mem_ctrl[`CTRL_MEM_READ] || ex_mem_ctrl[`CTRL_AMO_EN]),
    .mem_fast_load    (mem_fast_load),
    .ex_mem_rd        (ex_mem_rd),
    .if_id_rs1        (id_rs1_haz),
    .if_id_rs2        (id_rs2_haz),
    .id_valid         (id_en && !if_fault && !if_pf),
    .lsu_stall        (lsu_stall),
    .ex_busy          (ex_busy_all),
    .id_sys_stall     (id_sys_stall),
    .id_sys_stall_raw (id_sys_stall_raw),
    .redirect_raw     (redirect_raw),
    .fwd_a_pre        (fwd_a_pre),
    .fwd_b_pre        (fwd_b_pre),
    .pipe_stall       (pipe_stall),
    .stall_pc_fast    (stall_pc_fast),
    .id_ex_bubble     (id_ex_bubble),
    .hold_mem         (hold_mem),
    .redirect         (redirect)
  );

  // C-14 预计算: 在 ID 段先算出 (pred_target - imm)，随 ID/EX 一起在 !hold_mem 时打拍进入 EX；
  // C-10 预选寄存: ID 段提前算好下一拍 EX 所需前递源 fwd_a_pre/fwd_b_pre，打拍成纯 FF 驱动 EX 前递 Mux。
  wire [31:0] id_jr_p = if_pred_target - id_imm;

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      id_ex_fwd_a <= `FWD_REG;
      id_ex_fwd_b <= `FWD_REG;
      id_ex_jr_p  <= 32'd0;
    end
    else if (!hold_mem) begin
      id_ex_fwd_a <= fwd_a_pre;
      id_ex_fwd_b <= fwd_b_pre;
      id_ex_jr_p  <= id_jr_p;
    end
  end

  // ==========================================================================
  // 8. EX/MEM 流水寄存器与 2-bit 跨字非对齐拆分预判
  // ==========================================================================
  // 时序关键优化:
  //   传统写法在 MEM 段根据 32-bit ex_mem_alu_out[1:0] 判断访存是否跨 4 字节字边界，
  //   会拉长 MEM 段 needs_split -> lsu_stall -> trap_req 路径；本设计改在 EX 段仅用
  //   2-bit 加法 (ex_rs1[1:0] + id_ex_imm[1:0]) 提前算出 ex_needs_split_in (半字偏移=3
  //   或字偏移!=0) 并寄存入 ex_mem_reg，彻底绕开 32-bit ALU/SLTU/CSR 树 (~5.5 ns)!
  // 安全抹除 (ex_mem_squash):
  //   若当前 EX 为无效气泡、被 redir_kill 杀死的错路径指令 X0、或本拍触发延迟陷阱
  //   (ex_pend_trap_eff，如非法 CSR/指令/非对齐跳转/AMO 非对齐)，同步把 valid_in 置 0
  //   且把 ctrl_in 归零为 CTRL_NOP，绝对杜绝非法指令写 rd 或触发访存！
  wire [1:0] ex_mem_lo2  = ex_rs1[1:0] + id_ex_imm[1:0];
  wire ex_mem_squash     = !id_ex_valid || redir_kill || ex_pend_trap_eff;
  wire ex_needs_split_in = !ex_mem_squash &&
                           (id_ex_ctrl[`CTRL_MEM_READ] || id_ex_ctrl[`CTRL_MEM_WRITE]) &&
                           (((id_ex_ctrl[`CTRL_MEM_SIZE] == `MEM_HALF) && (ex_mem_lo2 == 2'd3)) ||
                            ((id_ex_ctrl[`CTRL_MEM_SIZE] == `MEM_WORD) && (ex_mem_lo2 != 2'd0)));

  // 关键修复: 仅在 trap_enter 时冲刷 EX/MEM，严禁再用 br_redir_r 冲刷！
  // 当更老 sw/lw 缺失触发 dbus_stall (hold_mem=1) 且紧随其后的失误预测 jal/jalr 正驻留
  // EX/MEM 等待写回 ra 时，br_redir_r 若冲刷 EX/MEM 会直接抹杀 ra 写回导致函数 ret 跑飞；
  // 而错路指令 X0 在 !hold_mem 时已由 ex_mem_squash (含 redir_kill) 精确清零为 CTRL_NOP。
  ex_mem_reg u_ex_mem (
    .clk            (clk),
    .rst            (rst),
    .stall          (hold_mem),
    .flush          (trap_enter),
    .valid_in       (!ex_mem_squash),
    .pc_in          (id_ex_pc),
    .ctrl_in        (ex_mem_squash ? `CTRL_NOP : id_ex_ctrl),
    .alu_out_in     (ex_result),
    .store_data_in  (ex_rs2),
    .pc_plus4_in    (id_ex_pc_plus4),
    .rd_addr_in     (id_ex_rd),
    .needs_split_in (ex_needs_split_in),
    .valid          (ex_mem_valid),
    .pc             (ex_mem_pc),
    .ctrl           (ex_mem_ctrl),
    .alu_out        (ex_mem_alu_out),
    .store_data     (ex_mem_store_data),
    .pc_plus4       (ex_mem_pc_plus4),
    .rd_addr        (ex_mem_rd),
    .needs_split    (ex_mem_needs_split)
  );

  // ==========================================================================
  // 9. MEM 段：LSU (非对齐拆分 + LR/SC 预约) + RV32A AMO ALU + 外部数据总线
  // ==========================================================================
  wire [31:0] amo_newdata;
`ifndef A_DIS
  wire [31:0] amo_new_comb;
`endif

  // L0D 0 拍快读地址直连 ex_mem_alu_out 触发器，跳过 LSU 地址 mux 与字节移位逻辑；
  // dbus_is_amo 仅对非 LR 的原子操作 (SC 与 AMO*.W) 置高，指示 MMU 按写权限 (W & D) 校验。
  assign dbus_l0_addr = ex_mem_alu_out;
  assign dbus_is_amo  = ex_mem_ctrl[`CTRL_AMO_EN] && (ex_mem_ctrl[`CTRL_AMO_OP] != `AMO_LR);

  // load_store_unit:
  //   - req_cancel = any_bus_fault: 若更老的 WB 访存已报错，立即屏蔽本拍 MEM 请求防越界写/读 MMIO；
  //   - res_clear = trap_enter || mret_taken || sret_taken || sfence_taken || satp_we_taken:
  //     任何异常陷入、特权返回或页表刷新都强制清除 LR.W/SC.W 预约寄存器，防止跨进程/上下文误成功！
  load_store_unit u_lsu (
    .clk             (clk),
    .rst             (rst),
    .req_read        (ex_mem_ctrl[`CTRL_MEM_READ]),
    .req_write       (ex_mem_ctrl[`CTRL_MEM_WRITE]),
    .req_size        (ex_mem_ctrl[`CTRL_MEM_SIZE]),
    .req_unsigned    (ex_mem_ctrl[`CTRL_MEM_UNSIGNED]),
    .req_addr        (ex_mem_alu_out),
    .req_wdata       (ex_mem_store_data),
    .req_cancel      (any_bus_fault),
    .ex_hold         (md_busy),
    .req_needs_split (ex_mem_needs_split),
    .dmem_addr       (dbus_addr),
    .dmem_wdata      (dbus_wdata),
    .dmem_wstrb      (dbus_wstrb),
    .dmem_we         (dbus_we),
    .dmem_re         (dbus_re),
    .dmem_rdata      (dbus_rdata),
    .dbus_stall      (dbus_stall),
    .dbus_l0_en      (dbus_l0_en),
    .dbus_fast_hit   (dbus_fast_hit),
    .dbus_fast_rdata (dbus_fast_rdata),
    .load_data       (mem_load_data),
    .fast_load_hit   (mem_fast_load),
    .fast_load_data  (mem_fast_load_data),
    .lsu_stall       (lsu_stall),
    .lsu_mem_resp    (lsu_mem_resp),
    .lsu_in_tail     (lsu_in_tail),
    .amo_en          (ex_mem_ctrl[`CTRL_AMO_EN]),
    .amo_newdata     (amo_newdata),
    .amo_lr          (amo_is_lr),
    .amo_sc          (amo_is_sc),
    .res_clear       (trap_enter || mret_taken || sret_taken || sfence_taken || satp_we_taken),
    .amo_write_phase (amo_write_phase),
    .amo_old_out     (amo_old),
    .amo_sc_ok       (amo_sc_ok),
    .amo_wb_out      (amo_wb_val)
  );

`ifndef A_DIS
  // ---- RV32A 原子读-改-写专用 ALU (位于 MEM 段) ----
  // 全程直接消费被 hold_mem 冻结在 EX/MEM 里的 ex_mem_ctrl[`CTRL_AMO_OP] 与 ex_mem_store_data，
  // 将读相返回的旧值 amo_old 与 rs2 算出待写回的新值 amo_new_comb，彻底隔离背靠背 AMO / LR->SC 序列。
  wire [4:0]  mem_amo_op = ex_mem_ctrl[`CTRL_AMO_OP];
  wire [31:0] amo_rs2    = ex_mem_store_data;

  assign amo_is_lr = (mem_amo_op == `AMO_LR);
  assign amo_is_sc = (mem_amo_op == `AMO_SC);

  wire [4:0] amo_alu_op =
        (mem_amo_op == `AMO_SWAP) ? `ALU_AMO_SWAP :
        (mem_amo_op == `AMO_ADD)  ? `ALU_AMO_ADD  :
        (mem_amo_op == `AMO_XOR)  ? `ALU_AMO_XOR  :
        (mem_amo_op == `AMO_AND)  ? `ALU_AMO_AND  :
        (mem_amo_op == `AMO_OR)   ? `ALU_AMO_OR   :
        (mem_amo_op == `AMO_MIN)  ? `ALU_AMO_MIN  :
        (mem_amo_op == `AMO_MAX)  ? `ALU_AMO_MAX  :
        (mem_amo_op == `AMO_MINU) ? `ALU_AMO_MINU :
        (mem_amo_op == `AMO_MAXU) ? `ALU_AMO_MAXU :
                                    `ALU_AMO_ADD;

  alu #(.XLEN(XLEN)) u_amo_alu (
    .a   (amo_old),
    .b   (amo_rs2),
    .op  (amo_alu_op),
    .out (amo_new_comb)
  );

  // 仅在 AMO 写相输出有效写数据: LR 不写，SC 仅在预约有效 (amo_sc_ok=1) 时写入 rs2，AMO* 写入算术结果
  assign amo_newdata = !amo_write_phase ? 32'd0
                     : amo_is_lr        ? 32'd0
                     : amo_is_sc        ? (amo_sc_ok ? amo_rs2 : 32'd0)
                     :                    amo_new_comb;
`else
  assign amo_newdata = 32'd0;
  assign amo_is_lr   = 1'b0;
  assign amo_is_sc   = 1'b0;
`endif

  // ==========================================================================
  // 10. MEM/WB 流水寄存器与 WB 退休段 (含 wb_committed 防老指令丢失保护)
  // ==========================================================================
  // 关键端口说明:
  //   - load_data_in / fast_load_in: 若 MEM 拍命中 L0D 0 拍快读，将已抽取好的 Load 结果
  //     直接打入 mem_wb_load_data，次拍既可零延迟写回，也可直通前递给 EX；
  //   - is_mem_in / is_load_in: 预寄存为纯 FF (wb_is_mem / wb_is_load)，压缩 wb_fault 逻辑深度；
  //   - flush = any_bus_fault: WB/MEM 发生数据总线异常时清空 MEM/WB，防错误访存被后续提交。
  mem_wb_reg u_mem_wb (
    .clk          (clk),
    .rst          (rst),
    .stall        (hold_mem),
    .flush        (any_bus_fault),
    .valid_in     (ex_mem_valid),
    .pc_in        (ex_mem_pc),
    .ctrl_in      (ex_mem_ctrl),
    .alu_out_in   (ex_mem_alu_out),
    .load_data_in (mem_fast_load ? mem_fast_load_data : 32'h0),
    .fast_load_in (mem_fast_load),
    .pc_plus4_in  (ex_mem_pc_plus4),
    .rd_addr_in   (ex_mem_rd),
    .is_mem_in    (ex_mem_is_mem),
    .is_load_in   (mem_fault_is_load),
    .valid        (mem_wb_valid),
    .pc           (mem_wb_pc),
    .ctrl         (mem_wb_ctrl),
    .alu_out      (mem_wb_alu_out),
    .load_data    (mem_wb_load_data),
    .fast_load    (mem_wb_fast_load),
    .pc_plus4     (mem_wb_pc_plus4),
    .rd_addr      (mem_wb_rd),
    .is_mem       (wb_is_mem),
    .is_load      (wb_is_load)
  );

  // WB 写回数据选择: 访存读指令区分 L0D 快读寄存器与 LSU 标准 BRAM 路径，其余统一取 mem_wb_alu_out
  always @(*) begin
    if (mem_wb_wb_src == `WB_MEM) begin
      wb_data = mem_wb_fast_load ? mem_wb_load_data : mem_load_data;
    end
    else begin
      wb_data = mem_wb_alu_out;
    end
  end

  // ---- wb_committed 1-bit FF: 防 WB 老指令在 MEM 多拍停顿/故障期间丢失或重复提交 ----
  // 典型边界场景剖析:
  //   假设 WB 段停着一条更老的有效指令 I_old (如单拍 Load 或 ALU)，而同一拍 MEM 段是一条
  //   更年轻的多拍指令 I_young (如非对齐拆分访存、AMO 或 D-Cache 缺失)，使 hold_mem=1 冻结 MEM/WB！
  //     - 若简单写成 `wb_retire_ok = !hold_mem`，那么一旦 I_young 几拍后爆出 mem_fault 触发
  //       any_bus_fault 冲刷掉 MEM/WB，早已执行完的 I_old 就会被连坐抹杀而丢失！
  //     - 本设计的正确做法: 只要 !dbus_stall 且 !wb_fault，I_old 在进入 WB 的第 1 拍立刻完成
  //       唯一一次写回寄存器与 minstret+1，同时若 hold_mem 仍为 1 则置位 wb_committed <= 1'b1；
  //     - 在后续 MEM 停顿拍中，wb_committed=1 会禁止 I_old 重复写回/重复计数，并在 wb_fault
  //       公式里排除 I_old，避免把之后属于 I_young 的 dbus_fault 错栽赃给已退休的 I_old；
  //     - 一旦 hold_mem 解除或出现 any_bus_fault 冲刷，wb_committed 同步归零迎接下一条指令。
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      wb_committed <= 1'b0;
    end
    else if (any_bus_fault || !hold_mem) begin
      wb_committed <= 1'b0;
    end
    else if (!dbus_stall) begin
      wb_committed <= 1'b1;
    end
  end

  wire wb_retire_ok   = !dbus_stall && !wb_fault && !wb_committed;
  assign wb_reg_write = mem_wb_ctrl[`CTRL_REG_WRITE] && (mem_wb_rd != 5'd0) && wb_retire_ok;
  assign wb_rd        = mem_wb_rd;
  assign instret_inc  = mem_wb_valid && wb_retire_ok;

  // ==========================================================================
  // 11. 调试观测接口、致命非法指令哨兵与仿真不变量断言 (纯 Verilog-2001)
  // ==========================================================================
  assign dbg_pc        = pc;
  assign dbg_id_pc     = if_pc;
  assign dbg_instr     = if_instr;
  assign dbg_mem_we    = dbus_we && (dbus_wstrb != 4'b0000);
  assign dbg_mem_addr  = dbus_addr;
  assign dbg_mem_wdata = dbus_wdata;
  assign dbg_stall     = pipe_stall || !ibus_valid;
  assign dbg_redirect  = redirect;

  // ---- dbg_illegal 致命哨兵语义 ----
  // 正常运行时，任何非法指令/特权违例都会走 ex_pend_trap_eff -> redir_flush=1 (次拍 trap_enter=1)
  // 精确陷入 mtvec/stvec (如 OpenSBI 模拟扩展或 Linux SIGILL)，绝不会置位 dbg_illegal！
  // 仅当发生极异常微架构漏网 (ex_illegal=1 却既未停顿、未被重定向/延迟陷阱拦截、也未陷入)
  // 时才锁存 dbg_illegal=1 作为致命故障哨兵，供裸机自检或仿真定位回归。
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      dbg_illegal <= 1'b0;
    end
    else if (ex_illegal && !pipe_stall && !redir_flush && !trap_enter) begin
      dbg_illegal <= 1'b1;
    end
  end

  // ---- 非综合仿真自检断言 (编译至 FPGA 综合时自动剔除，零硬件开销) ----
  // 实时监控 5 条核心微架构不变量，任何一条违例立即打印现场并 $finish 暴露根因:
  //   1. pc_flush_pc 必须 4 字节对齐 (IALIGN=32)；
  //   2. C-14 预测目标 id_ex_pred_target 必须 4 字节对齐 (保证 ex_jr_diff[31:1]==0 等价性)；
  //   3. R-01 无效 EX 气泡绝不可触发即时 trap_enter (排除总线错与延迟寄存陷阱后)；
  //   4. C-15 被 redir_kill 标记的错路径指令 X0 在 EX 段严禁产生任何架构副作用；
  //   5. C-15 寄存重定向 2 拍后 (br_redir_r2)，错路径指令绝不可滑入 EX/MEM (ctrl 须为 NOP)。
`ifndef SYNTHESIS
  always @(posedge clk) begin
    if (!rst && pc_flush && (pc_flush_pc[1:0] != 2'b00)) begin
      $display("ERROR: pc_flush_pc not word-aligned: target=%h", pc_flush_pc);
      $finish;
    end
    if (!rst && id_ex_valid && (id_ex_pred_target[1:0] != 2'b00)) begin
      $display("ERROR: C-14 predicted target not word-aligned: %h", id_ex_pred_target);
      $finish;
    end
    if (!rst && trap_enter && !any_bus_fault && !ex_pend_trap_fire && !id_ex_valid) begin
      $display("ERROR: trap_enter on invalid EX instruction (R-01): pc=0x%08x cause=0x%02x",
               id_ex_pc, trap_cause);
      $finish;
    end
    if (!rst && redir_kill &&
        (csr_we || exc_req || irq_take || mret_req_int || sret_req_int || btb_upd_en || br_redir_eff || fencei_taken || sfence_taken || satp_we_taken)) begin
      $display("ERROR: C-15 wrong-path X0 had side effect in EX (csr=%b exc=%b irq=%b mret=%b sret=%b btb=%b redir=%b fi=%b sf=%b pc=0x%08x)",
               csr_we, exc_req, irq_take, mret_req_int, sret_req_int, btb_upd_en, br_redir_eff, fencei_taken, sfence_taken, id_ex_pc);
      $finish;
    end
    if (!rst && br_redir_r2 && (ex_mem_ctrl != `CTRL_NOP)) begin
      $display("ERROR: C-15 wrong-path instruction reached MEM (ex_mem_ctrl != 0)");
      $finish;
    end
  end
`endif

endmodule
