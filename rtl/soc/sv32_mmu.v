`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// sv32_mmu.v — RISC-V Sv32 虚拟内存管理单元 (双层 ITLB/DTLB + 一致性硬件 PTW)
// ----------------------------------------------------------------------------
// 【模块定位】
//   位于 rv32_cpu、icache 与 dcache 之间，是整颗 Linux SoC 实现虚拟内存隔离的
//   核心桥梁。严格遵循 RISC-V Privileged Spec v1.12 Sv32 规范，支持 OpenSBI
//   v1.x 与标准 Sv32 Linux v6.x 内核启动与用户态多进程地址空间切换。
//
// 【核心机制与设计指标 (面向 Artix-7 XC7A100T-1 @ 100 MHz)】
//   1. 两级地址翻译 (Sv32, satp[31]=1):
//      - 支持 4 KB 普通页 (Level 0 叶 PTE) 与 4 MB 巨页 (Level 1 叶 PTE，严格校验
//        PPN[0]==0 对齐)；支持 Bare 模式直通 (satp[31]=0 或 M-mode 非 MPRV 访存)。
//      - 硬件不自动置位 A/D 位：若 A=0 或写/AMO 访问 D=0，精确上报 Page Fault，
//        交由 Linux 内核软件处理（完全合规，同时避免 PTW 回写内存的复杂度）。
//      - 完整校验 V/R/W/X/U/A/D、SUM、MXR、MPRV+MPP、非叶 PTE 保留位 (D/A/U==0)、
//        以及 34-bit Sv32 物理地址映射到 32-bit SoC 总线的高位越界 Access Fault。
//   2. 分层 TLB 组织与资源推断 (纯寄存器 FF 阵列，零 BRAM 占用):
//      - L0 微型 TLB (1 项纯 FF u_itlb + 1 项纯 FF u_dtlb): 0 额外周期组合查表，
//        与 VIPT I-Cache tag_q、D-Cache tag_ram 及 256 B L0D 物理标签并行比对。
//      - L1 主 TLB (默认 8 项全相联主 ITLB + 8 项全相联主 DTLB，循环 FIFO 替换):
//        微型 TLB 缺失时进 M_CHECK 1 拍命中并回填微型 TLB；采用 3 级平衡二叉树
//        归约选出命中表项，替代 8 级串行优先编码链，显著缩短 100 MHz 关键路径。
//      - 时序隔离写块：主 TLB 数据阵列 (super/vpn/ppn/perm) 放在独立无异步复位的
//        always @(posedge clk) 中，写使能仅由本模块本地 FF + ptw_ack/ptw_rdata 驱动，
//        彻底隔断 CPU trap_redir/ibus_kill/satp_flush 到数百个 TLB 数据 FF 的大扇出 CE；
//        SFENCE.VMA 与写 satp 仅清零 valid 向量 (默认共 1+1+8+8 = 18 位 FF)。
//   3. 缓存一致性硬件 PTW:
//      - PTW 通过 dcache 的物理只读口 (ptw_req/addr/ack/rdata/err) 读取页表项，
//        天然命中回写 L1D 脏行。Linux 修改 PTE 后只需执行 SFENCE.VMA 即可立即可见，
//        无需刷洗整颗 D-Cache。
//
// 【Sv32 两级页表翻译与 32-bit PTE 格式】
//   虚拟地址 VA[31:0]:
//     +------------------+------------------+--------------------+
//     |  VPN[1] [31:22]  |  VPN[0] [21:12]  |  Page Offset [11:0]|
//     +--------+---------+--------+---------+---------+----------+
//              |                  |                   |
//   satp.PPN --+--> [L1 PTE]      |                   |
//              |  (pa = {satp[19:0], VPN[1], 2'b00})  |
//              |     |                                |
//              |     +-- (R=1||X=1, 4MB 巨页, 验 PPN0==0):
//              |     |     PA = { L1.PPN[19:10], VA[21:12], VA[11:0] }
//              |     |
//              |     +-- (R=0&&X=0, 指针 PTE, 验 D=A=U=0):
//              |           --> [L0 PTE] (pa = {L1.PPN[19:0], VPN[0], 2'b00})
//              |                 | (须为叶 PTE: R=1||X=1)
//              |                 v
//              |           PA = { L0.PPN[19:0], VA[11:0] }
//
//   32-bit Sv32 PTE 位段:
//     [31:20] PPN[1](12b) | [19:10] PPN[0](10b) | [9:8] RSW | [7]D [6]A [5]G [4]U [3]X [2]W [1]R [0]V
//     注: PPN 完整 22 位对应 34-bit PA；本 SoC 物理总线为 32-bit，故 PPN[21:20]!=0 报 Access Fault。
//
// 【双层 TLB 层次 + 平衡二叉树查找 + PTW 状态机】
//   快路 (0 拍组合, 与 VIPT I$/D$/L0D 并行):
//     ic_va ----------> [u_itlb (1-entry FF)] ---------> i_utlb_hit/perm_ok/ppn
//     dc_va / l0_va --> [u_dtlb (1-entry FF)] ---------> d_utlb_* / l0_utlb_*
//
//   慢路 (缺失仲裁: SFENCE > D-miss > I-miss):
//     dtlb_miss_req / itlb_miss_req
//       |
//       v
//     +--------+  miss_req   +---------+  主 TLB 命中 (8项 CAM -> 8->4->2->1 平衡二叉树)
//     | M_IDLE | ----------> | M_CHECK | ---------------------------------> 回填 uTLB, 返 M_IDLE
//     +--------+             +----+----+
//       ^   ^                     | 主 TLB 缺失 (且 satp[21:20]==0)
//       |   |                     v (发 L1 PTE 物理读: ptw_req=1)
//       |   |                +----------+  ptw_ack & 4MB 巨页叶 PTE / 故障 / discard
//       |   +----------------| M_PTW_L1 | ---------------------------------------> 返 M_IDLE
//       |                    +----+-----+
//       |                         | ptw_ack & 合法非叶指针 PTE (D=A=U=0, PPN[21:20]=0)
//       |                         v (发 L0 PTE 物理读: ptw_req=1)
//       |                    +----------+  ptw_ack (4KB 叶 PTE / 故障 / discard)
//       +--------------------| M_PTW_L0 | ---------------------------------------> 返 M_IDLE
//                            +----------+
//
// 【时序与握手契约】
//   - 微型 TLB 快查口 (ic_va / dc_va / l0_va): 纯组合查找，与外部寄存后的 VA 同拍输出。
//   - 缺失握手口 (itlb_miss_* / dtlb_miss_*): 下游缺失时保持 *_miss_req=1；MMU 完成查表或
//     PTW 后输出 1 拍高电平 *_resp_valid 脉冲（伴随 *_resp_pf / *_resp_af 及 D 侧 *_resp_pa）。
//   - sfence_req / sfence_done: 仅在 M_IDLE 受理并同拍拉高 sfence_done=1 且清零全部 valid FF；
//     若当前正在 PTW，则先等在途遍历结束回 M_IDLE 再完成 SFENCE。
//   - satp_flush: 写 satp 时由 CPU EX 段送入，同拍立即清零全部 valid FF；若此时恰好有在途
//     投机 I 侧 PTW，则置位 walk_discard=1，保证旧地址空间的遍历结果绝不污染新 TLB。
// ============================================================================

module sv32_mmu #(
  // 主 ITLB 表项数 (默认 8 项；注意下方 3 级平衡二叉树显式展开 0..7，修改表项数须同步调整归约树)
  parameter ITLB_ENTRIES = 8,
  // 主 DTLB 表项数 (默认 8 项；与主 ITLB 对称，8+1 项即可覆盖 Linux 热点工作集并稳守 100 MHz)
  parameter DTLB_ENTRIES = 8,
  // 主 ITLB 循环替换指针位宽 (= log2(ITLB_ENTRIES))
  parameter ITLB_IDX_W   = 3,
  // 主 DTLB 循环替换指针位宽 (= log2(DTLB_ENTRIES))
  parameter DTLB_IDX_W   = 3
)(
  // ---- 全局时钟与异步复位 (100 MHz CPU 主时钟域) ----
  input  wire        clk,             // 系统主时钟 (上升沿有效)
  input  wire        rst,             // 异步高有效全局复位

  // ---- CPU 特权级与 MMU 控制输入 (来自 rv32_cpu / csr_file) ----
  input  wire [1:0]  mmu_priv,        // 当前架构特权级 (00=U, 01=S, 11=M)
  input  wire [31:0] mmu_satp,        // satp CSR 当前值 ([31]=MODE, [30:22]=ASID, [21:0]=根页表 PPN)
  input  wire        mmu_i_xlate_en,  // 取指翻译使能 (csr_file 预寄存 FF: satp[31] && priv!=M，隔离关键路径)
  input  wire        mmu_sum,         // mstatus.SUM: 1=允许 S-mode 读写 U=1 页面 (绝不允许执行!)
  input  wire        mmu_mxr,         // mstatus.MXR: 1=允许将 X=1 可执行页视作可读
  input  wire        mmu_mprv,        // mstatus.MPRV: 1=M-mode 下数据访存改按 MPP 特权级翻译/保护
  input  wire [1:0]  mmu_mpp,         // mstatus.MPP: MPRV=1 时数据访存采用的有效特权级
  input  wire        sfence_req,      // SFENCE.VMA 刷新请求 (高有效，持续至 sfence_done=1)
  input  wire [31:0] sfence_vaddr,    // SFENCE.VMA 虚拟地址参数 (当前保守执行全量 TLB 刷新，合规且零开销)
  input  wire        satp_flush,      // 写 satp 同拍触发的 TLB 快速失效脉冲 (仅清 valid FF + 置 walk_discard)
  output wire        sfence_done,     // SFENCE.VMA 完成握手 (M_IDLE 且 sfence_req=1 时拉高 1 拍)

  // ---- I-Cache 微型 ITLB 快速组合查找口 (输入为 icache 已寄存的 req_pc_q) ----
  input  wire [31:0] ic_va,           // 待查指令虚拟地址 (req_pc_q)
  output wire        i_xlate_en,      // 指令侧翻译使能 (直出预寄存 mmu_i_xlate_en)
  output wire        i_utlb_hit,      // 微型 ITLB 命中标志 (已兼容 4KB/4MB 巨页 VPN 比较)
  output wire        i_utlb_perm_ok,  // 微型 ITLB 权限校验通过 (需同时满足 u_itlb_hit 才有效)
  output wire        i_utlb_super,    // 微型 ITLB 命中项是否为 4 MB 巨页 (供 I$ 并行选通低 10 位标签)
  output wire [19:0] i_utlb_ppn_raw,  // 微型 ITLB 原始 20-bit PPN (巨页低 10 位为 0，供 I$ 并行比较省 mux)
  output wire [19:0] i_utlb_ppn,      // 拼接后的完整 20-bit 物理页号 (巨页低 10 位已替换为 ic_va[21:12])

  // ---- I-Cache ITLB 缺失 / PTW 握手口 (对接 icache S_TLB_WAIT 状态) ----
  input  wire        itlb_miss_req,   // I-Cache 微型 ITLB 缺失请求 (高有效)
  input  wire [31:0] itlb_miss_va,    // I-Cache 缺失对应的虚拟 PC
  input  wire        itlb_miss_kill,  // I-Cache 缺失取消信号 (由 ibus_kill/flush 等合成，阻止 M_IDLE 启动无用遍历)
  output wire        itlb_serving,    // MMU 当前正在服务 I 侧查表/PTW (供 I$ 区分可立即退出还是须等 resp_valid)
  output reg         itlb_resp_valid, // I 侧查表/PTW 完成脉冲 (单拍高有效；成功时 u_itlb 已填入最新表项)
  output reg         itlb_resp_pf,    // I 侧响应为指令缺页异常 (Cause 12, 与 itlb_resp_valid 同拍)
  output reg         itlb_resp_af,    // I 侧响应为指令访问异常 (Cause 1, 含 PTE 读总线错或 PA[33:32]!=0)

  // ---- D-Cache 微型 DTLB 快速组合查找口 (MEM 段主口 + L0D 0 拍快读口) ----
  input  wire [31:0] dc_va,           // D-Cache 主查找虚拟地址 (MEM 段访存 VA)
  input  wire        dc_we,           // 本次数据访存是否为 Store (1=写，须查 W & D)
  input  wire        dc_is_amo,       // 本次数据访存是否为非 LR 的 AMO (1=原子改写，同 Store 须查 W & D)
  output wire        d_xlate_en,      // 数据侧翻译使能 (satp[31] && d_priv!=M，已计入 MPRV/MPP)
  output wire        d_utlb_hit,      // 微型 DTLB 命中标志
  output wire        d_utlb_perm_ok,  // 微型 DTLB 权限校验通过 (按 d_priv 与 dc_we||dc_is_amo 判定)
  output wire [19:0] d_utlb_ppn,      // 数据主口拼接后的 20-bit 物理页号

  input  wire [31:0] l0_va,           // L0D 0 拍快读口虚拟地址 (直连 CPU ex_mem_alu_out FF)
  output wire        l0_utlb_ok,      // L0D 复用微型 DTLB 命中且读权限通过 (L0D 仅服务 Load)
  output wire [19:0] l0_utlb_ppn,     // L0D 复用口输出的 20-bit 物理页号 (用于与 L0D 物理标签比对)

  // ---- D-Cache DTLB 缺失 / PTW 握手口 (对接 dcache cpu_dtlb_pend 挂起逻辑) ----
  input  wire        dtlb_miss_req,   // D-Cache 微型 DTLB 缺失请求 (优先级高于 I 侧，避免老指令饿死)
  input  wire [31:0] dtlb_miss_va,    // D-Cache 缺失对应的虚拟地址
  input  wire        dtlb_miss_we,    // 缺失请求是否为 Store
  input  wire        dtlb_miss_amo,   // 缺失请求是否为非 LR 的 AMO
  output reg         dtlb_resp_valid, // D 侧查表/PTW 完成脉冲 (单拍高有效)
  output reg  [31:0] dtlb_resp_pa,    // D 侧翻译得到的 32-bit 物理地址 (供 dcache S_REPLAY 重放)
  output reg         dtlb_resp_pf,    // D 侧响应为 Load/Store 缺页异常 (Cause 13/15)
  output reg         dtlb_resp_af,    // D 侧响应为 Load/Store 访问异常 (Cause 5/7)

  // ---- 一致性硬件 PTW 物理只读口 (接入 dcache 物理查找通道，可命中 L1D 脏行) ----
  output reg         ptw_req,         // PTW 物理页表字读请求 (高有效，持续至收到 ptw_ack)
  output reg  [31:0] ptw_addr,        // 待读 32-bit PTE 物理地址 (始终 4 字节对齐)
  input  wire        ptw_ack,         // D-Cache 返回 PTE 完成脉冲 (已寄存，隔断 BRAM 到 PTW 组合路径)
  input  wire [31:0] ptw_rdata,       // D-Cache 返回的 32-bit PTE 原始字
  input  wire        ptw_err          // 读取 PTE 时底层物理总线发生访问错误 (触发 Access Fault)
);

  // ==========================================================================
  // 1. Sv32 翻译使能与有效数据特权级 (MPRV/MPP 规则)
  // ==========================================================================
  // 规范依据 (RISC-V Priv Spec v1.12 §3.1.6.3 & §4.1.11):
  //   - satp[31]=1 开启 Sv32 分页，satp[31]=0 为 Bare 直通模式；
  //   - 取指 (I 侧) 永远只看当前架构特权级 mmu_priv，绝不受 mstatus.MPRV 影响；
  //     为把 satp[31]/priv 组合路径彻底移出 I-Cache 关键路径，直接采用 csr_file
  //     预寄存好的 mmu_i_xlate_en；
  //   - 数据访存 (D 侧) 仅在 M-mode 且 mstatus.MPRV=1 时改按 mstatus.MPP 计算有效
  //     特权级 d_priv (供 OpenSBI/M-mode 异常处理程序模拟 S/U-mode 读写用户内存)。
  wire       sv32_mode = mmu_satp[31];
  wire [1:0] d_priv    = ((mmu_priv == `PRIV_M) && mmu_mprv) ? mmu_mpp : mmu_priv;

  assign i_xlate_en = mmu_i_xlate_en;
  assign d_xlate_en = sv32_mode && (d_priv != `PRIV_M);

  // ==========================================================================
  // 2. Sv32 叶子页表项权限校验函数 (纯组合)
  // ==========================================================================
  // 权限位紧凑打包格式: perm[4:0] = {D, U, X, W, R}
  //   为什么不存 V 和 A？
  //     PTW 仅在 V=1 且 A=1 的合法叶 PTE 时才允许填入 TLB，因此进入 TLB 的所有表项
  //     天然满足 V=1、A=1，节省 2 bit × 全部 TLB 表项的寄存器与比较开销。
  //   硬件 A/D 策略:
  //     本核采用 RISC-V 规范允许的"软件管理 A/D 位"模型：若 A=0 或写操作遇 D=0，
  //     立即触发 Page Fault 交由 Linux 内核置位 A/D 或执行 Copy-on-Write (COW)。
  function check_perm;
    input [4:0] perm;
    input [1:0] priv;
    input       is_fetch;
    input       is_store;
    input       sum;
    input       mxr;
    reg         p_r, p_w, p_x, p_u, p_d;
    reg         u_ok, rwx_ok;
    begin
      p_r = perm[0];
      p_w = perm[1];
      p_x = perm[2];
      p_u = perm[3];
      p_d = perm[4];

      // (a) 特权级边界检查 (U 位 + SUM):
      //   - U-mode 只能访问 U=1 的用户页；
      //   - S-mode 默认只能访问 U=0 的内核页；仅当 mstatus.SUM=1 且"非取指"时，
      //     才允许 S-mode 读写 U=1 用户页 (如内核 copy_from_user / copy_to_user)；
      //   - 铁律: S-mode 绝对禁止执行 U=1 用户页，即使 SUM=1 也不允许 (!is_fetch 门控)，
      //     防止内核误执行用户态代码 (SMEP 等效硬件保护)。
      if (priv == `PRIV_U) begin
        u_ok = p_u;
      end
      else begin
        u_ok = !p_u || (!is_fetch && sum);
      end

      // (b) 读写执行与脏位检查 (R/W/X/D + MXR):
      //   - 取指: 必须具备执行权限 X=1；
      //   - 写/非 LR 的 AMO: 必须同时具备 W=1 且 D=1 (首次写干净页触发 Store PF)；
      //   - 读 (Load / LR): 具备 R=1，或 mstatus.MXR=1 且具备 X=1 (可读只执行代码页)。
      if (is_fetch) begin
        rwx_ok = p_x;
      end
      else if (is_store) begin
        rwx_ok = p_w && p_d;
      end
      else begin
        rwx_ok = p_r || (mxr && p_x);
      end

      check_perm = u_ok && rwx_ok;
    end
  endfunction

  // ==========================================================================
  // 3. 1 项纯 FF 微型 ITLB (u_itlb，0 拍组合，与 VIPT I-Cache tag_q 并行比对)
  // ==========================================================================
  // 结构说明:
  //   - ui_vld:   有效位 (仅此 1 bit 受 sfence_req / satp_flush 同步清零)
  //   - ui_super: 1=4 MB 巨页 (仅匹配高 10 位 VPN1，PPN 低 10 位透传 VA[21:12])
  //   - ui_vpn:   {VPN1[19:10], VPN0[9:0]} (巨页模式下低 10 位存 0)
  //   - ui_ppn:   {PPN1[19:10], PPN0[9:0]} (32-bit PA 的高 20 位；巨页低 10 位存 0)
  //   - ui_perm:  {D, U, X, W, R} 权限打包位
  // 时序亮点:
  //   额外导出 i_utlb_super 与 i_utlb_ppn_raw，让 icache 把 tag[20:10] 与 [9:0]
  //   拆成两条并行比较路径，避免把"巨页 PPN 拼接 mux"串在 tag 比较器之前！
  reg        ui_vld;
  reg        ui_super;
  reg [19:0] ui_vpn;
  reg [19:0] ui_ppn;
  reg [4:0]  ui_perm;

  wire ui_hi_eq = (ic_va[31:22] == ui_vpn[19:10]);
  wire ui_lo_eq = (ic_va[21:12] == ui_vpn[9:0]);
  assign i_utlb_hit     = ui_vld && ui_hi_eq && (ui_super || ui_lo_eq);
  assign i_utlb_perm_ok = check_perm(ui_perm, mmu_priv, 1'b1, 1'b0, mmu_sum, mmu_mxr);
  assign i_utlb_super   = ui_super;
  assign i_utlb_ppn_raw = ui_ppn;
  assign i_utlb_ppn     = ui_super ? {ui_ppn[19:10], ic_va[21:12]} : ui_ppn;

  // ==========================================================================
  // 4. 1 项纯 FF 微型 DTLB (u_dtlb，同时服务 D-Cache 主口与 256 B L0D 快读口)
  // ==========================================================================
  // 说明:
  //   - 主口 (dc_va): 需判断 dc_we || dc_is_amo，保证非 LR 的 RV32A 原子改写指令
  //     与 Store 一样严格校验 W & D 权限 (防止绕过只读/COW 页面保护)；
  //   - L0D 口 (l0_va): L0D 仅在单字对齐 Load 时使能，故 is_fetch=0、is_store=0，
  //     直接复用同一份 ud_* 触发器完成 0 拍物理标签翻译，不增加任何额外 TLB 面积。
  reg        ud_vld;
  reg        ud_super;
  reg [19:0] ud_vpn;
  reg [19:0] ud_ppn;
  reg [4:0]  ud_perm;

  wire ud_hi_eq = (dc_va[31:22] == ud_vpn[19:10]);
  wire ud_lo_eq = (dc_va[21:12] == ud_vpn[9:0]);
  assign d_utlb_hit     = ud_vld && ud_hi_eq && (ud_super || ud_lo_eq);
  assign d_utlb_perm_ok = check_perm(ud_perm, d_priv, 1'b0, (dc_we || dc_is_amo), mmu_sum, mmu_mxr);
  assign d_utlb_ppn     = ud_super ? {ud_ppn[19:10], dc_va[21:12]} : ud_ppn;

  wire l0_hi_eq  = (l0_va[31:22] == ud_vpn[19:10]);
  wire l0_lo_eq  = (l0_va[21:12] == ud_vpn[9:0]);
  wire l0_hit    = ud_vld && l0_hi_eq && (ud_super || l0_lo_eq);
  wire l0_perm   = check_perm(ud_perm, d_priv, 1'b0, 1'b0, mmu_sum, mmu_mxr);
  assign l0_utlb_ok  = l0_hit && l0_perm;
  assign l0_utlb_ppn = ud_super ? {ud_ppn[19:10], l0_va[21:12]} : ud_ppn;

  // ==========================================================================
  // 5. 主 ITLB + 主 DTLB 存储阵列 (默认各 8 项全相联，循环 FIFO 替换)
  // ==========================================================================
  // 物理资源与时序分离原则:
  //   - *_vld / *_repl: 归属下方带异步复位的主 FSM 块，刷新时仅清零 valid 位；
  //   - *_super / *_vpn / *_ppn / *_perm: 归属独立无异步复位的写数据块，脱离全局
  //     复位网络和 CPU 冲刷控制信号，避免数百个触发器被拉入长 CE 关键路径。
  reg [ITLB_ENTRIES-1:0] itlb_vld;
  reg [ITLB_ENTRIES-1:0] itlb_super;
  reg [19:0]             itlb_vpn  [0:ITLB_ENTRIES-1];
  reg [19:0]             itlb_ppn  [0:ITLB_ENTRIES-1];
  reg [4:0]              itlb_perm [0:ITLB_ENTRIES-1];
  reg [ITLB_IDX_W-1:0]   itlb_repl;

  reg [DTLB_ENTRIES-1:0] dtlb_vld;
  reg [DTLB_ENTRIES-1:0] dtlb_super;
  reg [19:0]             dtlb_vpn  [0:DTLB_ENTRIES-1];
  reg [19:0]             dtlb_ppn  [0:DTLB_ENTRIES-1];
  reg [4:0]              dtlb_perm [0:DTLB_ENTRIES-1];
  reg [DTLB_IDX_W-1:0]   dtlb_repl;

  // ==========================================================================
  // 6. PTW 与主 TLB 查表状态机定义
  // ==========================================================================
  localparam [1:0]
    M_IDLE   = 2'd0,   // 空闲态：按 SFENCE > D-miss > I-miss 优先级受理请求
    M_CHECK  = 2'd1,   // 主 TLB 1 拍全相联查表态：命中则回填 uTLB，缺失则发 L1 PTE 读
    M_PTW_L1 = 2'd2,   // 等待 Level 1 (根级) PTE 响应：处理 4MB 巨页或跳向 Level 0
    M_PTW_L0 = 2'd3;   // 等待 Level 0 (叶级) PTE 响应：处理 4KB 普通页并回填双层 TLB

  reg [1:0]  state;          // 当前 PTW FSM 状态
  reg        walk_is_d;      // 当前服务方向: 0=指令侧 (I-side), 1=数据侧 (D-side)
  reg [31:0] walk_va;        // 锁存的待翻译 32-bit 虚拟地址 (贯穿 M_CHECK/L1/L0)
  reg        walk_is_store;  // 锁存的写/AMO 标志 (仅 D 侧可能为 1，I 侧恒为 0)
  reg [1:0]  walk_priv;      // 锁存的有效特权级 (D 侧为 d_priv，I 侧为 mmu_priv)
  reg        walk_discard;   // 废弃标志: satp_flush 发生在遍历中途时置 1，禁止旧结果入 TLB 或报假错

  // SFENCE.VMA 仅在 M_IDLE 才置完成，确保任何在途 PTW 先干净收尾
  assign sfence_done  = sfence_req && (state == M_IDLE);
  // 告知 icache 本 MMU 是否已接管其 I-miss (若为 0，icache 遇 ibus_kill 可立刻脱离 S_TLB_WAIT)
  assign itlb_serving = (state != M_IDLE) && !walk_is_d;

  // ==========================================================================
  // 7. 主 TLB 全相联 CAM 查找与 3 级平衡二叉树归约 (Round 6B 关键路径优化)
  // ==========================================================================
  // 为什么用平衡二叉树替代经典 for-if 优先编码循环？
  //   传统 `for (k = 0; k < 8; k = k + 1) if (hit[k]) out = entry[k]` 会被综合成
  //   8 级串行 2:1 mux 链；改为 8->4->2->1 平衡二叉树后，逻辑深度从 8 级骤降至
  //   3 级 (省 ~3 级 LUT6 + 显著降低 Artix-7 布线拥塞)，且语义 100% 等价于"高索引优先"
  //   (同一 VA 正常情况下至多命中一项，高索引优先仅作多命中兜底确定性)。
  reg  [ITLB_ENTRIES-1:0] mi_m;   // 主 ITLB 8 路并行匹配独热/命中向量
  reg  [DTLB_ENTRIES-1:0] md_m;   // 主 DTLB 8 路并行匹配独热/命中向量
  integer k;
  always @(*) begin
    for (k = 0; k < ITLB_ENTRIES; k = k + 1) begin
      mi_m[k] = itlb_vld[k] && (walk_va[31:22] == itlb_vpn[k][19:10]) &&
                (itlb_super[k] || (walk_va[21:12] == itlb_vpn[k][9:0]));
    end
    for (k = 0; k < DTLB_ENTRIES; k = k + 1) begin
      md_m[k] = dtlb_vld[k] && (walk_va[31:22] == dtlb_vpn[k][19:10]) &&
                (dtlb_super[k] || (walk_va[21:12] == dtlb_vpn[k][9:0]));
    end
  end

  // 将每项打包为 46-bit 统一载体: {super(1), vpn(20), ppn(20), perm(5)}
  // ---- 主 ITLB 3 级平衡二叉树 (Level 1: 8->4, Level 2: 4->2, Level 3: 2->1) ----
  wire [45:0] mi_e0 = {itlb_super[0], itlb_vpn[0], itlb_ppn[0], itlb_perm[0]};
  wire [45:0] mi_e1 = {itlb_super[1], itlb_vpn[1], itlb_ppn[1], itlb_perm[1]};
  wire [45:0] mi_e2 = {itlb_super[2], itlb_vpn[2], itlb_ppn[2], itlb_perm[2]};
  wire [45:0] mi_e3 = {itlb_super[3], itlb_vpn[3], itlb_ppn[3], itlb_perm[3]};
  wire [45:0] mi_e4 = {itlb_super[4], itlb_vpn[4], itlb_ppn[4], itlb_perm[4]};
  wire [45:0] mi_e5 = {itlb_super[5], itlb_vpn[5], itlb_ppn[5], itlb_perm[5]};
  wire [45:0] mi_e6 = {itlb_super[6], itlb_vpn[6], itlb_ppn[6], itlb_perm[6]};
  wire [45:0] mi_e7 = {itlb_super[7], itlb_vpn[7], itlb_ppn[7], itlb_perm[7]};

  wire        mi_h01 = mi_m[0] || mi_m[1];
  wire        mi_h23 = mi_m[2] || mi_m[3];
  wire        mi_h45 = mi_m[4] || mi_m[5];
  wire        mi_h67 = mi_m[6] || mi_m[7];
  wire [45:0] mi_d01 = mi_m[1] ? mi_e1 : mi_e0;
  wire [45:0] mi_d23 = mi_m[3] ? mi_e3 : mi_e2;
  wire [45:0] mi_d45 = mi_m[5] ? mi_e5 : mi_e4;
  wire [45:0] mi_d67 = mi_m[7] ? mi_e7 : mi_e6;

  wire        mi_h03 = mi_h01 || mi_h23;
  wire        mi_h47 = mi_h45 || mi_h67;
  wire [45:0] mi_d03 = mi_h23 ? mi_d23 : mi_d01;
  wire [45:0] mi_d47 = mi_h67 ? mi_d67 : mi_d45;

  wire        mitlb_hit       = mi_h03 || mi_h47;
  wire [45:0] mi_best         = mi_h47 ? mi_d47 : mi_d03;
  wire        mitlb_hit_super = mitlb_hit ? mi_best[45]    : 1'b0;
  wire [19:0] mitlb_hit_vpn   = mitlb_hit ? mi_best[44:25] : 20'd0;
  wire [19:0] mitlb_hit_ppn   = mitlb_hit ? mi_best[24:5]  : 20'd0;
  wire [4:0]  mitlb_hit_perm  = mitlb_hit ? mi_best[4:0]   : 5'd0;

  // ---- 主 DTLB 3 级平衡二叉树 (与主 ITLB 完全对称) ----
  wire [45:0] md_e0 = {dtlb_super[0], dtlb_vpn[0], dtlb_ppn[0], dtlb_perm[0]};
  wire [45:0] md_e1 = {dtlb_super[1], dtlb_vpn[1], dtlb_ppn[1], dtlb_perm[1]};
  wire [45:0] md_e2 = {dtlb_super[2], dtlb_vpn[2], dtlb_ppn[2], dtlb_perm[2]};
  wire [45:0] md_e3 = {dtlb_super[3], dtlb_vpn[3], dtlb_ppn[3], dtlb_perm[3]};
  wire [45:0] md_e4 = {dtlb_super[4], dtlb_vpn[4], dtlb_ppn[4], dtlb_perm[4]};
  wire [45:0] md_e5 = {dtlb_super[5], dtlb_vpn[5], dtlb_ppn[5], dtlb_perm[5]};
  wire [45:0] md_e6 = {dtlb_super[6], dtlb_vpn[6], dtlb_ppn[6], dtlb_perm[6]};
  wire [45:0] md_e7 = {dtlb_super[7], dtlb_vpn[7], dtlb_ppn[7], dtlb_perm[7]};

  wire        md_h01 = md_m[0] || md_m[1];
  wire        md_h23 = md_m[2] || md_m[3];
  wire        md_h45 = md_m[4] || md_m[5];
  wire        md_h67 = md_m[6] || md_m[7];
  wire [45:0] md_d01 = md_m[1] ? md_e1 : md_e0;
  wire [45:0] md_d23 = md_m[3] ? md_e3 : md_e2;
  wire [45:0] md_d45 = md_m[5] ? md_e5 : md_e4;
  wire [45:0] md_d67 = md_m[7] ? md_e7 : md_e6;

  wire        md_h03 = md_h01 || md_h23;
  wire        md_h47 = md_h45 || md_h67;
  wire [45:0] md_d03 = md_h23 ? md_d23 : md_d01;
  wire [45:0] md_d47 = md_h67 ? md_d67 : md_d45;

  wire        mdtlb_hit       = md_h03 || md_h47;
  wire [45:0] md_best         = md_h47 ? md_d47 : md_d03;
  wire        mdtlb_hit_super = mdtlb_hit ? md_best[45]    : 1'b0;
  wire [19:0] mdtlb_hit_vpn   = mdtlb_hit ? md_best[44:25] : 20'd0;
  wire [19:0] mdtlb_hit_ppn   = mdtlb_hit ? md_best[24:5]  : 20'd0;
  wire [4:0]  mdtlb_hit_perm  = mdtlb_hit ? md_best[4:0]   : 5'd0;

  // ==========================================================================
  // 8. Sv32 PTE 译码、合规性校验与主 TLB 独立写使能
  // ==========================================================================
  // 全部仅依赖本模块纯 FF (state/walk_*) 与 dcache 寄存送来的 ptw_ack/ptw_rdata，
  // 绝不引入任何 CPU 或 I-Cache 组合信号！
  wire        pte_v         = ptw_rdata[0];       // Valid: 0=无效页表项
  wire        pte_r         = ptw_rdata[1];       // Read:  可读
  wire        pte_w         = ptw_rdata[2];       // Write: 可写 (R=0 && W=1 为规范保留非法编码!)
  wire        pte_x         = ptw_rdata[3];       // Exec:  可执行
  wire        pte_u         = ptw_rdata[4];       // User:  用户态可访问
  wire        pte_a         = ptw_rdata[6];       // Accessed: 已访问 (硬件不自动置 1，为 0 报 PF)
  wire        pte_d         = ptw_rdata[7];       // Dirty:    已脏 (写/AMO 遇 0 报 PF)
  wire [21:0] pte_ppn22     = ptw_rdata[31:10];   // 完整 22-bit Sv32 PPN (对应 34-bit 物理地址)

  // Priv Spec §4.3.1: V=0 或 (R=0 && W=1) 属于非法 PTE -> Page Fault
  wire        pte_invalid   = !pte_v || (!pte_r && pte_w);
  // R=1 或 X=1 即为叶 PTE (翻译终点)；R=0 && X=0 为指向下一级页表的非叶指针 PTE
  wire        pte_is_leaf   = pte_r || pte_x;
  wire [4:0]  pte_perm5     = {pte_d, pte_u, pte_x, pte_w, pte_r};

  // 34->32-bit 物理地址越界检查:
  //   本 SoC 物理总线宽度为 32-bit (仅覆盖 0x0000_0000 .. 0xFFFF_FFFF，即 PPN[19:0])；
  //   若 Sv32 22-bit PPN 的高 2 位 PPN[21:20] 非零，说明目标物理地址 >= 4 GB，
  //   绝不可静默截断丢弃高位，必须上报 Access Fault (而非 Page Fault)！
  wire        pte_pa_hi_err = (pte_ppn22[21:20] != 2'b00);

  // Level 1 4 MB 巨页对齐检查 (Priv Spec §4.3.1):
  //   Sv32 巨页要求 PPN[0] (即 pte_ppn22[9:0]) 必须全 0，否则报 Page Fault。
  wire        pte_super_mis = (pte_ppn22[9:0]   != 10'd0);

  // 按当前遍历方向与权限上下文校验叶 PTE 权限，并预构造 L1 巨页 / L0 普通页 20-bit PPN
  wire        walk_perm_ok  = check_perm(pte_perm5, walk_priv, !walk_is_d, walk_is_store, mmu_sum, mmu_mxr);
  wire [19:0] l1_leaf_ppn   = {pte_ppn22[19:10], walk_va[21:12]};
  wire [19:0] l0_leaf_ppn   = pte_ppn22[19:0];

  // M_CHECK 主 TLB 命中路径的物理页号拼接与权限复查
  // (注意: 即使主 TLB 命中，也可能因特权级/SUM/MXR/写意图改变而权限不符，仍须复查!)
  wire [19:0] mdtlb_res_ppn = mdtlb_hit_super ? {mdtlb_hit_ppn[19:10], walk_va[21:12]} : mdtlb_hit_ppn;
  wire        mdtlb_perm_ok = check_perm(mdtlb_hit_perm, walk_priv, 1'b0, walk_is_store, mmu_sum, mmu_mxr);
  wire        mitlb_perm_ok = check_perm(mitlb_hit_perm, walk_priv, 1'b1, 1'b0,          mmu_sum, mmu_mxr);

  // ---- 独立 PTW 写主 TLB 判据 ----
  // 严格只依赖本地纯 FF + ptw_ack/ptw_rdata，彻底断绝 CPU ibus_kill / trap_redir / satp_flush!
  // 为什么 fill_itlb_en 只需 !walk_discard 而不串 satp_flush？
  //   - 若 satp_flush 发生在遍历早先拍，walk_discard FF 已被置 1，直接抑制写入；
  //   - 若 satp_flush 恰好与 ptw_ack 同拍发生，下方 FSM 块尾的 `if (satp_flush)` 会后置覆盖
  //     把 itlb_vld 全部清 0，因此即使数据阵列本拍写了一个槽位，其 valid=0 永远不会被命中！
  //   这正是将"有效位控制"与"大数据阵列写使能"解耦的精髓。
  wire ptw_l1_ok = (state == M_PTW_L1) && ptw_ack && !ptw_err &&
                   !pte_invalid && pte_is_leaf && !pte_super_mis && !pte_pa_hi_err &&
                   pte_a && walk_perm_ok;
  wire ptw_l0_ok = (state == M_PTW_L0) && ptw_ack && !ptw_err &&
                   !pte_invalid && pte_is_leaf && !pte_pa_hi_err &&
                   pte_a && walk_perm_ok;
  wire ptw_fill_ok    = ptw_l1_ok || ptw_l0_ok;
  wire ptw_fill_super = ptw_l1_ok;
  // 4 MB 巨页将 VPN[0] / PPN[0] 统一归一化填 0，保证微 TLB 与主 TLB 内部表示一致
  wire [19:0] ptw_fill_vpn = ptw_l1_ok ? {walk_va[31:22], 10'd0}   : walk_va[31:12];
  wire [19:0] ptw_fill_ppn = ptw_l1_ok ? {pte_ppn22[19:10], 10'd0} : l0_leaf_ppn;

  // max_fanout = 16: 将大扇出写使能拆树复制，确保写 8×46-bit TLB FF 阵列满足 100 MHz 时序
  (* max_fanout = 16 *) wire fill_dtlb_en = ptw_fill_ok &&  walk_is_d;
  (* max_fanout = 16 *) wire fill_itlb_en = ptw_fill_ok && !walk_is_d && !walk_discard;

  // ==========================================================================
  // 9. 主 TLB 数据阵列独立写块 (无异步复位，时序隔离关键设计!)
  // ==========================================================================
  // 为什么单独拆出无异步复位的 always @(posedge clk)？
  //   1. 避免全局异步复位 rst 与 CPU 冲刷信号 (sfence_req / satp_flush / ibus_kill)
  //      绑定到 2 × 8 × 46 = 736 个数据触发器的异步清零/时钟使能引脚，彻底消除高扇出拥塞；
  //   2. 复位及刷新只须清零极窄的 valid 向量 (默认共 18 位)，任何 vld==0 的表项绝不会被命中；
  //   3. 仿真初态由下方 initial 块清零，避免 X 态在组合树中传播。
  always @(posedge clk) begin
    if (fill_dtlb_en) begin
      dtlb_super[dtlb_repl] <= ptw_fill_super;
      dtlb_vpn[dtlb_repl]   <= ptw_fill_vpn;
      dtlb_ppn[dtlb_repl]   <= ptw_fill_ppn;
      dtlb_perm[dtlb_repl]  <= pte_perm5;
    end
  end

  always @(posedge clk) begin
    if (fill_itlb_en) begin
      itlb_super[itlb_repl] <= ptw_fill_super;
      itlb_vpn[itlb_repl]   <= ptw_fill_vpn;
      itlb_ppn[itlb_repl]   <= ptw_fill_ppn;
      itlb_perm[itlb_repl]  <= pte_perm5;
    end
  end

  // 仿真/FPGA 上电初始清零 (确保无异步复位的主 TLB 数据阵列在仿真中无不定态 X)
  integer j;
  initial begin
    itlb_super = {ITLB_ENTRIES{1'b0}};
    dtlb_super = {DTLB_ENTRIES{1'b0}};
    for (j = 0; j < ITLB_ENTRIES; j = j + 1) begin
      itlb_vpn[j]  = 20'd0;
      itlb_ppn[j]  = 20'd0;
      itlb_perm[j] = 5'd0;
    end
    for (j = 0; j < DTLB_ENTRIES; j = j + 1) begin
      dtlb_vpn[j]  = 20'd0;
      dtlb_ppn[j]  = 20'd0;
      dtlb_perm[j] = 5'd0;
    end
  end

  // ==========================================================================
  // 10. PTW 主状态机、微型 TLB 回填与 valid 向量维护
  // ==========================================================================
  // 总体策略:
  //   - 每拍默认将所有 *_resp_valid / *_resp_pf / *_resp_af 归零，故响应均为单拍脉冲；
  //   - 微型 TLB (u_itlb / u_dtlb) 仅有 1 项且位宽极小，直接随主 FSM 维护；
  //   - 主 TLB 的 valid 位与 repl 指针在此维护，而大数据字段 (super/vpn/ppn/perm)
  //     由上方独立无异步复位块同拍并行写入，两处同步保持完全一致；
  //   - 块尾 `if (satp_flush)` 具有最高写优先权 (后置覆盖)，确保写 satp 同拍所有
  //     valid 归零并对在途 I 侧遍历立标 walk_discard=1。
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      state           <= M_IDLE;
      walk_is_d       <= 1'b0;
      walk_va         <= 32'd0;
      walk_is_store   <= 1'b0;
      walk_priv       <= `PRIV_M;
      walk_discard    <= 1'b0;
      ui_vld          <= 1'b0;
      ui_super        <= 1'b0;
      ui_vpn          <= 20'd0;
      ui_ppn          <= 20'd0;
      ui_perm         <= 5'd0;
      ud_vld          <= 1'b0;
      ud_super        <= 1'b0;
      ud_vpn          <= 20'd0;
      ud_ppn          <= 20'd0;
      ud_perm         <= 5'd0;
      itlb_vld        <= {ITLB_ENTRIES{1'b0}};
      itlb_repl       <= {ITLB_IDX_W{1'b0}};
      dtlb_vld        <= {DTLB_ENTRIES{1'b0}};
      dtlb_repl       <= {DTLB_IDX_W{1'b0}};
      ptw_req         <= 1'b0;
      ptw_addr        <= 32'd0;
      itlb_resp_valid <= 1'b0;
      itlb_resp_pf    <= 1'b0;
      itlb_resp_af    <= 1'b0;
      dtlb_resp_valid <= 1'b0;
      dtlb_resp_pa    <= 32'd0;
      dtlb_resp_pf    <= 1'b0;
      dtlb_resp_af    <= 1'b0;
    end
    else begin
      // 默认清除单拍响应脉冲
      itlb_resp_valid <= 1'b0;
      itlb_resp_pf    <= 1'b0;
      itlb_resp_af    <= 1'b0;
      dtlb_resp_valid <= 1'b0;
      dtlb_resp_pf    <= 1'b0;
      dtlb_resp_af    <= 1'b0;

      case (state)
        // --------------------------------------------------------------------
        // M_IDLE: 空闲仲裁态
        //   进入条件: 复位初始态，或前一次查表/PTW/废弃完成后返回。
        //   优先级:   sfence_req > dtlb_miss_req > itlb_miss_req
        //     - 为何 D 侧优先于 I 侧？MEM 段访存指令比 IF 段取指更老，必须优先解除
        //       后端停顿以防流水线死锁；
        //     - `!dtlb_resp_valid` / `!itlb_resp_valid`: 防止刚发出响应脉冲的次拍、
        //       下游尚未撤销 miss_req 时重复受理同一请求；
        //     - `!itlb_miss_kill && !satp_flush`: 若分支重定向/异常冲刷 (ibus_kill)
        //       或写 satp 已取消该次 I-Cache 缺失，直接拒收避免启动无用 PTW。
        //       (注: 若 I 侧 PTW 已启动，icache 看到 itlb_serving=1 会用 refill_killed
        //        等待本机干净返回 itlb_resp_valid 再切 S_RELOOKUP，从而彻底免去将
        //        ibus_kill 引入主 TLB CE 路径的时序代价。)
        // --------------------------------------------------------------------
        M_IDLE: begin
          ptw_req      <= 1'b0;
          walk_discard <= 1'b0;

          if (sfence_req) begin
            // 全量清零微 TLB + 主 TLB valid FF (sfence_done 组合逻辑同拍拉高完成握手)
            ui_vld   <= 1'b0;
            ud_vld   <= 1'b0;
            itlb_vld <= {ITLB_ENTRIES{1'b0}};
            dtlb_vld <= {DTLB_ENTRIES{1'b0}};
          end
          else if (dtlb_miss_req && !dtlb_resp_valid) begin
            // 锁存 D 侧缺失上下文并进入 M_CHECK 查主 DTLB
            walk_is_d     <= 1'b1;
            walk_va       <= dtlb_miss_va;
            walk_is_store <= dtlb_miss_we || dtlb_miss_amo;
            walk_priv     <= d_priv;
            state         <= M_CHECK;
          end
          else if (itlb_miss_req && !itlb_miss_kill && !itlb_resp_valid && !satp_flush) begin
            // 锁存 I 侧缺失上下文并进入 M_CHECK 查主 ITLB
            walk_is_d     <= 1'b0;
            walk_va       <= itlb_miss_va;
            walk_is_store <= 1'b0;
            walk_priv     <= mmu_priv;
            state         <= M_CHECK;
          end
        end

        // --------------------------------------------------------------------
        // M_CHECK: 主 TLB 1 拍查找 & 根页表合法性预检
        //   进入条件: 由 M_IDLE 受理 D-miss 或 I-miss 进入，walk_* 已稳定锁存。
        //   本拍动作与跳转:
        //     1. 若 I 侧且 walk_discard=1 (中途遇 satp_flush): 直接发 itlb_resp_valid
        //        回 M_IDLE，不写 u_itlb 也不报假 PF/AF；
        //     2. 若命中 8 项主 TLB: 1 拍回填 1 项微型 TLB (u_dtlb/u_itlb)，按当前
        //        权限复查结果决定正常返回还是置 *_resp_pf=1，回到 M_IDLE；
        //     3. 若主 TLB 缺失且 satp.PPN[21:20]!=0 (根页表物理地址 >= 4 GB):
        //        无法访问超出 32 位总线的根页表，直接报 Access Fault 回 M_IDLE；
        //     4. 否则拼接 L1 PTE 物理地址 {satp[19:0], VPN1, 2'b00}，拉高 ptw_req
        //        转入 M_PTW_L1 等待 D-Cache 一致性物理读返回。
        // --------------------------------------------------------------------
        M_CHECK: begin
          if (walk_is_d) begin
            if (mdtlb_hit) begin
              // 主 DTLB 命中: 回填 u_dtlb 并同步返回 PA 与权限复查结果
              ud_vld          <= 1'b1;
              ud_super        <= mdtlb_hit_super;
              ud_vpn          <= mdtlb_hit_vpn;
              ud_ppn          <= mdtlb_hit_ppn;
              ud_perm         <= mdtlb_hit_perm;
              dtlb_resp_valid <= 1'b1;
              dtlb_resp_pa    <= {mdtlb_res_ppn, walk_va[11:0]};
              dtlb_resp_pf    <= !mdtlb_perm_ok;
              dtlb_resp_af    <= 1'b0;
              state           <= M_IDLE;
            end
            else if (mmu_satp[21:20] != 2'b00) begin
              // Sv32 根页表基址超出 32-bit 物理地址范围 -> Access Fault
              dtlb_resp_valid <= 1'b1;
              dtlb_resp_pf    <= 1'b0;
              dtlb_resp_af    <= 1'b1;
              state           <= M_IDLE;
            end
            else begin
              // 发起 Level 1 根页表项物理字读 (每项 4 字节，故最低 2 位补 2'b00)
              ptw_req  <= 1'b1;
              ptw_addr <= {mmu_satp[19:0], walk_va[31:22], 2'b00};
              state    <= M_PTW_L1;
            end
          end
          else begin
            if (walk_discard) begin
              // 旧地址空间 I 侧请求被 satp_flush 废弃: 仅返回完成脉冲解锁 I-Cache
              itlb_resp_valid <= 1'b1;
              state           <= M_IDLE;
            end
            else if (mitlb_hit) begin
              // 主 ITLB 命中: 回填 u_itlb 并按当前特权级复查执行权限
              ui_vld          <= 1'b1;
              ui_super        <= mitlb_hit_super;
              ui_vpn          <= mitlb_hit_vpn;
              ui_ppn          <= mitlb_hit_ppn;
              ui_perm         <= mitlb_hit_perm;
              itlb_resp_valid <= 1'b1;
              itlb_resp_pf    <= !mitlb_perm_ok;
              itlb_resp_af    <= 1'b0;
              state           <= M_IDLE;
            end
            else if (mmu_satp[21:20] != 2'b00) begin
              // Sv32 根页表基址超出 32-bit 物理地址范围 -> 指令 Access Fault
              itlb_resp_valid <= 1'b1;
              itlb_resp_pf    <= 1'b0;
              itlb_resp_af    <= 1'b1;
              state           <= M_IDLE;
            end
            else begin
              // 发起 Level 1 根页表项物理字读
              ptw_req  <= 1'b1;
              ptw_addr <= {mmu_satp[19:0], walk_va[31:22], 2'b00};
              state    <= M_PTW_L1;
            end
          end
        end

        // --------------------------------------------------------------------
        // M_PTW_L1: 等待并处理 Sv32 Level 1 (根级) PTE
        //   进入条件: 由 M_CHECK 发起 L1 PTE 物理读后等待 D-Cache 返回 ptw_ack。
        //   严格检查顺序 (满足 RISC-V Priv Spec §4.3.1):
        //     1. !walk_is_d && walk_discard -> 丢弃旧 satp 遍历，直接回 M_IDLE；
        //     2. ptw_err                    -> 底层总线错 -> Access Fault；
        //     3. pte_invalid (!V || !R&W)   -> 非法 PTE   -> Page Fault；
        //     4. pte_is_leaf (R || X)       -> 4 MB 巨页分支:
        //          a) pte_super_mis (PPN[0]!=0) -> 巨页未对齐 -> Page Fault；
        //          b) pte_pa_hi_err (PPN[21:20]!=0) -> 34->32b 越界 -> Access Fault；
        //          c) !pte_a || !walk_perm_ok -> A=0 或权限不足 -> Page Fault；
        //          d) 全部通过 -> 同拍回填微型 TLB 与主 TLB (数据由独立块写入)，回 M_IDLE；
        //     5. 非叶指针 PTE (!R && !X)    -> 指向 Level 0 页表:
        //          a) D/A/U 任一位非 0 (Priv Spec §4.3.1 保留位) -> Page Fault；
        //          b) pte_pa_hi_err (次级页表基址 >= 4 GB) -> Access Fault；
        //          c) 合法 -> 拼接 L0 PTE 物理地址 {PPN[19:0], VPN0, 2'b00}，进 M_PTW_L0。
        // --------------------------------------------------------------------
        M_PTW_L1: begin
          if (ptw_ack) begin
            ptw_req <= 1'b0;
            if (!walk_is_d && walk_discard) begin
              itlb_resp_valid <= 1'b1;
              state           <= M_IDLE;
            end
            else if (ptw_err) begin
              if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_af <= 1'b1; end
              else           begin itlb_resp_valid <= 1'b1; itlb_resp_af <= 1'b1; end
              state <= M_IDLE;
            end
            else if (pte_invalid) begin
              if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_pf <= 1'b1; end
              else           begin itlb_resp_valid <= 1'b1; itlb_resp_pf <= 1'b1; end
              state <= M_IDLE;
            end
            else if (pte_is_leaf) begin
              // ---- Level 1 叶 PTE: 4 MB 巨页校验与回填 ----
              if (pte_super_mis) begin
                // 4 MB 巨页要求 PPN[0] (pte[19:10]) == 0，违例报 Page Fault
                if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_pf <= 1'b1; end
                else           begin itlb_resp_valid <= 1'b1; itlb_resp_pf <= 1'b1; end
                state <= M_IDLE;
              end
              else if (pte_pa_hi_err) begin
                // 物理页号高 2 位 PPN[21:20]!=0 (超出 32-bit PA 空间) -> Access Fault
                if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_af <= 1'b1; end
                else           begin itlb_resp_valid <= 1'b1; itlb_resp_af <= 1'b1; end
                state <= M_IDLE;
              end
              else if (!pte_a || !walk_perm_ok) begin
                // A=0 (软件置位策略) 或 U/SUM/R/W/X/D/MXR 权限不满足 -> Page Fault
                if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_pf <= 1'b1; end
                else           begin itlb_resp_valid <= 1'b1; itlb_resp_pf <= 1'b1; end
                state <= M_IDLE;
              end
              else begin
                // 合法 4 MB 巨页: 更新微型 TLB、置位主 TLB valid 并推进循环指针 (主数据块同拍写入)
                if (walk_is_d) begin
                  ud_vld              <= 1'b1;
                  ud_super            <= 1'b1;
                  ud_vpn              <= {walk_va[31:22], 10'd0};
                  ud_ppn              <= {pte_ppn22[19:10], 10'd0};
                  ud_perm             <= pte_perm5;
                  dtlb_vld[dtlb_repl] <= 1'b1;
                  dtlb_repl           <= dtlb_repl + {{(DTLB_IDX_W-1){1'b0}}, 1'b1};
                  dtlb_resp_valid     <= 1'b1;
                  dtlb_resp_pa        <= {l1_leaf_ppn, walk_va[11:0]};
                end
                else begin
                  ui_vld              <= 1'b1;
                  ui_super            <= 1'b1;
                  ui_vpn              <= {walk_va[31:22], 10'd0};
                  ui_ppn              <= {pte_ppn22[19:10], 10'd0};
                  ui_perm             <= pte_perm5;
                  itlb_vld[itlb_repl] <= 1'b1;
                  itlb_repl           <= itlb_repl + {{(ITLB_IDX_W-1){1'b0}}, 1'b1};
                  itlb_resp_valid     <= 1'b1;
                end
                state <= M_IDLE;
              end
            end
            else begin
              // ---- Level 1 非叶指针 PTE: 校验保留位后发起 Level 0 页表读 ----
              // RISC-V Priv Spec §4.3.1: 非叶 PTE 的 D/A/U 保留位必须全为 0，否则触发 Page Fault
              if (pte_d || pte_a || pte_u) begin
                if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_pf <= 1'b1; end
                else           begin itlb_resp_valid <= 1'b1; itlb_resp_pf <= 1'b1; end
                state <= M_IDLE;
              end
              else if (pte_pa_hi_err) begin
                // 次级页表基址超出 32-bit 物理地址空间 -> Access Fault
                if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_af <= 1'b1; end
                else           begin itlb_resp_valid <= 1'b1; itlb_resp_af <= 1'b1; end
                state <= M_IDLE;
              end
              else begin
                // 拼接 Level 0 PTE 物理地址并继续下潜一级
                ptw_req  <= 1'b1;
                ptw_addr <= {pte_ppn22[19:0], walk_va[21:12], 2'b00};
                state    <= M_PTW_L0;
              end
            end
          end
        end

        // --------------------------------------------------------------------
        // M_PTW_L0: 等待并处理 Sv32 Level 0 (末级 4 KB) PTE
        //   进入条件: 由 M_PTW_L1 遇到合法非叶指针 PTE 后发起 L0 物理读进入。
        //   检查要点:
        //     - Level 0 已是页表最底层，不再允许非叶指针 PTE，故 `pte_invalid || !pte_is_leaf`
        //       统一判为 Page Fault；
        //     - 依次校验 walk_discard、ptw_err (AF)、pte_invalid/!leaf (PF)、
        //       pte_pa_hi_err (AF)、!pte_a/!walk_perm_ok (PF)；
        //     - 全部通过后回填 4 KB 普通页 (super=0) 至微 TLB 与主 TLB，返回 M_IDLE。
        // --------------------------------------------------------------------
        M_PTW_L0: begin
          if (ptw_ack) begin
            ptw_req <= 1'b0;
            if (!walk_is_d && walk_discard) begin
              itlb_resp_valid <= 1'b1;
              state           <= M_IDLE;
            end
            else if (ptw_err) begin
              if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_af <= 1'b1; end
              else           begin itlb_resp_valid <= 1'b1; itlb_resp_af <= 1'b1; end
              state <= M_IDLE;
            end
            else if (pte_invalid || !pte_is_leaf) begin
              // L0 末级遇无效项或非叶指针 (R=0 && X=0) -> Page Fault
              if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_pf <= 1'b1; end
              else           begin itlb_resp_valid <= 1'b1; itlb_resp_pf <= 1'b1; end
              state <= M_IDLE;
            end
            else if (pte_pa_hi_err) begin
              // 34->32-bit 物理地址高位越界 -> Access Fault
              if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_af <= 1'b1; end
              else           begin itlb_resp_valid <= 1'b1; itlb_resp_af <= 1'b1; end
              state <= M_IDLE;
            end
            else if (!pte_a || !walk_perm_ok) begin
              // A=0 或权限违例 (含写/AMO 时 D=0) -> Page Fault
              if (walk_is_d) begin dtlb_resp_valid <= 1'b1; dtlb_resp_pf <= 1'b1; end
              else           begin itlb_resp_valid <= 1'b1; itlb_resp_pf <= 1'b1; end
              state <= M_IDLE;
            end
            else begin
              // 合法 4 KB 普通页: 更新微 TLB、置位主 TLB valid 并推进循环指针 (主数据块同拍写入)
              if (walk_is_d) begin
                ud_vld              <= 1'b1;
                ud_super            <= 1'b0;
                ud_vpn              <= walk_va[31:12];
                ud_ppn              <= l0_leaf_ppn;
                ud_perm             <= pte_perm5;
                dtlb_vld[dtlb_repl] <= 1'b1;
                dtlb_repl           <= dtlb_repl + {{(DTLB_IDX_W-1){1'b0}}, 1'b1};
                dtlb_resp_valid     <= 1'b1;
                dtlb_resp_pa        <= {l0_leaf_ppn, walk_va[11:0]};
              end
              else begin
                ui_vld              <= 1'b1;
                ui_super            <= 1'b0;
                ui_vpn              <= walk_va[31:12];
                ui_ppn              <= l0_leaf_ppn;
                ui_perm             <= pte_perm5;
                itlb_vld[itlb_repl] <= 1'b1;
                itlb_repl           <= itlb_repl + {{(ITLB_IDX_W-1){1'b0}}, 1'b1};
                itlb_resp_valid     <= 1'b1;
              end
              state <= M_IDLE;
            end
          end
        end

        default: state <= M_IDLE;
      endcase

      // ----------------------------------------------------------------------
      // satp_flush 后置最高优先级覆盖:
      //   - 当 CPU 在 EX 段写入 satp 时，仅清零全部 valid FF (默认共 1+1+8+8 = 18 位)，
      //     完全不碰主 TLB 数据阵列 CE，零大扇出时序违例；
      //   - 若此时 state != M_IDLE，因 CPU id_sys_stall 已排空全部在途数据访存，
      //     在途遍历必为投机取指触发的 I 侧 PTW；立即置位 walk_discard <= 1'b1，
      //     保证旧页表遍历结束时既不回填 ITLB/u_itlb，也不误报过时的 PF/AF。
      // ----------------------------------------------------------------------
      if (satp_flush) begin
        ui_vld   <= 1'b0;
        ud_vld   <= 1'b0;
        itlb_vld <= {ITLB_ENTRIES{1'b0}};
        dtlb_vld <= {DTLB_ENTRIES{1'b0}};
        if (state != M_IDLE) walk_discard <= 1'b1;
      end
    end
  end

endmodule
