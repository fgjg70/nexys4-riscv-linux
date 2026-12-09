`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// dcache.v — 8 KB 2 路 VIPT 回写 L1D + 256 B 物理标签 L0D + Sv32 一致性 PTW 读口
// ============================================================================
// 【模块定位】
//   - 位于 rv32_cpu 数据访存通道 (MEM/WB 级)、sv32_mmu 数据侧 DTLB/硬件 PTW 与
//     soc_bus Master 0 (高优先级) 之间，是整个 Linux-Ready SoC 最核心的存储子系统。
//   - 纯 Verilog-2001，面向 Artix-7 (Nexys 4 DDR) 100 MHz 时序收敛与标准 Linux v6.x。
//
// 【核心微架构与关键设计机制】
//   1. 8 KB 2 路 VIPT 回写 L1D + 256 B 0 拍物理标签 L0D 双层结构:
//      - L1D (8 KB): 2 路 × 128 组 × 32 B/行 (8 × 32-bit 字)，每路恰为 4 KB == Sv32 页大小。
//        组索引 VA[11:5] 与字偏移 VA[4:2] 全落在 4 KB 页内 (PA[11:0] == VA[11:0])，
//        配合 20-bit 物理标签 PA[31:12] 实现 VIPT 零虚拟别名!
//        数据阵 2×1024×32b 推断为 2×RAMB36E1；标签阵 2×128×20b 推断为分布式 LUTRAM。
//      - L0D (256 B): 64 字 × 32-bit 直接映射物理标签异步读缓存 (单级 RAM64M 零 bank mux)。
//        索引 VA[7:2] 同样位于 4 KB 页内，标签为 24-bit 物理标签 {PA[31:12], VA[11:8]}。
//        MEM 拍当拍 0 拍返回 dbus_fast_hit/dbus_fast_rdata，彻底消除热数据 Load-Use 停顿!
//        Round 6B 优化将 l0_ctrl_ok / l0_tag_eq / (!d_xlate_en || l0_utlb_ok) 三路并行收敛，
//        砍掉 3 级串联 LUT6 (~1.4 ns)。
//   2. 顶端 2 MiB 硬件非缓存 DMA / 帧缓冲窗口 (0x87E0_0000 .. 0x87FF_FFFF):
//      - 当物理地址满足 lk_pa[26:21] == 6'b111111 时强制 lk_cacheable=0，所有读写自动走
//        S_UNCACHED 直通 DDR2、不进 L1D/L0D。使无硬件 Snoop 的 75 MHz VGA Read DMA 与
//        OV5640 Write DMA 在 Linux /dev/fb0 下天然保持 100% 零脏行一致性!
//   3. 背靠背访存冒险前递 (same_word_fwd + eff_drt/eff_lru):
//      - same_word_fwd: 上拍命中 Store 正在本拍 WB 写入 BRAM，同时本拍 MEM 紧邻访问同一
//        物理字时，关闭 BRAM 读避开同址读写冲突，直接将 store_merged 锁入 fwd_data_q 零停顿旁路!
//      - eff_drt0/1 & eff_lru: 当本拍查找落入与刚命中/标脏事务相同的组 (lk_idx == q_idx) 时，
//        实时前递本拍即将提交的脏位与 LRU，防止误把刚写脏的行当成干净行直接覆盖丢数据!
//   4. 一致性硬件 PTW 页表只读路径 (S_PTW_LK 打拍解耦):
//      - sv32_mmu 硬件 PTW 经 ptw_* 接口接入 L1D，可直接命中回写 L1D 脏行中的最新 PTE，
//        完美契合 RISC-V 规范 (Linux 更新页表仅执行 SFENCE.VMA 而无需刷洗 D-Cache)。
//      - S_IDLE 收到 ptw_req 不直接组合驱动 tag_ram，而是先打 1 拍锁存 ptw_addr_r 进 S_PTW_LK：
//        既砍掉 in_req -> ptw_accept -> tag_ram 的 ~5.0 ns 关键路径，又确保 S_IDLE 本拍
//        正在进行的 store_hit 先写入 BRAM 再被 PTW 查到！
//   5. 纯 FF 高扇出控制输出 (dbus_stall_r / dbus_fault_r / dbus_pf_r):
//      - dbus_stall 广播至 CPU 全流水线各级，全部由预判寄存器纯 FF 直出，保障 100 MHz 收敛。
//
// 【完整 11 状态 FSM 状态流转图】
//
//                        +--(FENCE.I 空闲)---> [ S_FLUSH_SCAN ] <--(8字写完未到255)--+
//                        |                         |      | (遇到脏行)               |
//                        |                (扫完255)|      v                          |
//                        |                         |  [ S_FLUSH_WB ] ----------------+
//                        |                         v      | (8字写完且==255)
//                        |                   [ S_FLUSH_DONE ] (发 fencei_done + icache_flush)
//                        |                         | (1拍后)
//                        |                         v
//     +------------------+------------------> [ S_IDLE ] <----(1拍完成/PTW命中)------+
//     |                                       |  |  |  |                             |
//     |             +---(PTW 请求打拍)--------+  |  |  +---(DTLB 命中权限错)----+    |
//     |             v                            |  |                           |    |
//     |       [ S_PTW_LK ]                       |  +--(DTLB 缺失: 置pend留IDLE)|    |
//     |        |   |   |  \                      |      等 dtlb_resp_valid:     |    |
//     |   (命中)|  |   |   \                     |       * pf/af -------------->+    |
//     |        v   |   |    \                    |       * ok -> [ S_REPLAY ]   |    |
//     |     (回IDLE)|  |     \                   |                |  |  |   \   |    |
//     |            |   |      \                  |          (命中)|  |  |    \  |    |
//     |            |   |       \                 |                v  |  |     \ |    |
//     |            |   |        \                |        [ S_REPLAY_HIT ]     ||    |
//     |            |   |         \               |                |            ||    |
//     |            |   |          \              |           (1拍)|            ||    |
//     |     (非缓) |   |(脏牺牲行) |(干净/空路)  |                v            vv    |
//     |            v   v           v             |            +---[ S_RESP ]---+     |
//     |     [ S_UNCACHED ] [ S_WB ] -> [ S_REFILL ]          |       |              |
//     |         |     |                   |     |             |       | (1拍同步接下  |
//     |    (PTW)|     +-----(CPU)-------->+-----+-------------+       |  一条CPU请求) |
//     |         +---------(PTW 完成发 ptw_ack_r)----------------------+--------------+
//     +---------------------------------------------------------------+
// ============================================================================

module dcache #(
  // ---- 可缓存物理主存区间与 L0D 几何参数 ----
  parameter [31:0] RAM_BASE = `SOC_RAM_BASE, // 主存基址，默认 32'h8000_0000
  parameter [31:0] RAM_MASK = `SOC_RAM_MASK, // 主存掩码，默认 32'hF800_0000 (128 MB)
  parameter        L0_BITS  = 6              // L0D 索引位宽: 2^6 = 64 字 = 256 B (单级 RAM64M 零 bank mux 甜点)
)(
  // ---- 系统时钟与复位 (SoC 主时钟域, 实板 100 MHz) ----
  input  wire        clk,
  input  wire        rst,

  // ---- CPU 数据总线接口 (MEM 拍发起虚拟地址 VA，WB 拍返回数据 / 纯 FF 停顿与精确异常) ----
  input  wire        dbus_re,                // CPU 读使能 (Load / AMO 读阶段)
  input  wire        dbus_we,                // CPU 写使能 (Store / AMO 写阶段)
  input  wire        dbus_is_amo,            // 1=当前访存为 RV32A 原子指令 (供 MMU 权限校验按写权限检查)
  input  wire [31:0] dbus_addr,              // 32-bit 虚拟地址 VA (页内偏移 [11:0] 与 PA 恒等)
  input  wire [31:0] dbus_wdata,             // 32-bit 写数据 (已按字节对齐至目标槽位)
  input  wire [3:0]  dbus_wstrb,             // 4-bit 字节写选通 (高有效)
  output reg  [31:0] dbus_rdata,             // WB 拍返回给 CPU 的 32-bit 读数据
  output wire        dbus_stall,             // 纯 FF 流水线停顿请求 (高有效，冻结 CPU 全流水线)
  output wire        dbus_fault,             // 纯 FF 物理总线访问错 (Cause 5 Load / Cause 7 Store/AMO)
  output wire        dbus_page_fault,        // 纯 FF 缺页/权限违例错 (Cause 13 Load / Cause 15 Store/AMO)

  // ---- L0D 0 拍异步快读口 (dbus_l0_addr 直连 ex_mem_alu_out FF，dbus_l0_en 保证处于 S_IDLE 单字对齐读) ----
  input  wire        dbus_l0_en,             // CPU 指示当前 MEM 级为单字对齐 Load，允许尝试 L0D 快读
  input  wire [31:0] dbus_l0_addr,           // 直连 EX/MEM 流水线寄存器的 32-bit 虚拟地址 (避开组合旁路)
  output wire        dbus_fast_hit,          // 0 拍 L0D 命中标志 (当拍前递给 EX 级消除 Load-Use 停顿)
  output wire [31:0] dbus_fast_rdata,        // 0 拍 L0D 异步读出数据

  // ---- FENCE.I / SFENCE.VMA 一致性握手 ----
  input  wire        fencei_req,             // CPU 发起 FENCE.I: 须先将全部 L1D 脏行写回 DDR2 再冲刷 I-Cache
  input  wire        sfence_req,             // CPU 发起 SFENCE.VMA: 单拍清空 L0D 有效位防旧页表残留
  output reg         fencei_done,            // FENCE.I 清洗完毕单拍完成脉冲 (通知 CPU 恢复取指)
  output reg         icache_flush,           // 同步触发 u_icache 全表冲刷 (仅在所有 L1D 脏行回写完成后拉高!)

  // ---- Sv32 MMU 数据侧微型 DTLB 快查与主 DTLB/PTW 缺失握手口 ----
  input  wire        d_xlate_en,             // 数据侧 Sv32 翻译使能 (含 mstatus.MPRV 语义，由 sv32_mmu 计算)
  input  wire        d_utlb_hit,             // 主访存口微型 DTLB 命中
  input  wire        d_utlb_perm_ok,         // 主访存口微型 DTLB 读/写/SUM/MXR 权限合法
  input  wire [19:0] d_utlb_ppn,             // 主访存口翻译出的 20-bit 物理页号
  input  wire        l0_utlb_ok,             // L0D 专用微型 DTLB 命中且读权限合法
  input  wire [19:0] l0_utlb_ppn,            // L0D 专用微型 DTLB 输出的 20-bit 物理页号

  output wire        dtlb_miss_req,          // 向 sv32_mmu 发起主 DTLB / 硬件 PTW 查询请求 (=cpu_dtlb_pend)
  output wire [31:0] dtlb_miss_va,           // 被挂起 CPU 访存的 32-bit 虚拟地址
  output wire        dtlb_miss_we,           // 被挂起 CPU 访存是否为写
  output wire        dtlb_miss_amo,          // 被挂起 CPU 访存是否为 AMO
  input  wire        dtlb_resp_valid,        // sv32_mmu 翻译完成单拍应答脉冲
  input  wire [31:0] dtlb_resp_pa,           // sv32_mmu 返回的完整 32-bit 物理地址
  input  wire        dtlb_resp_pf,           // sv32_mmu 返回缺页/权限异常 (Cause 13/15)
  input  wire        dtlb_resp_af,           // sv32_mmu 返回页表遍历物理访问错 (Cause 5/7)

  // ---- Sv32 硬件 PTW 一致性只读口 (物理地址, 可直接命中回写 L1D 脏行中的最新 PTE!) ----
  input  wire        ptw_req,                // 硬件 PTW 读页表项 (PTE) 请求
  input  wire [31:0] ptw_addr,               // 32-bit 物理 PTE 地址 (已 4 字节对齐)
  output wire        ptw_ack,                // 寄存单拍应答脉冲 (隔断 BRAM -> MMU 组合环)
  output wire [31:0] ptw_rdata,              // 寄存读出的 32-bit PTE 数据
  output wire        ptw_err,                // 寄存物理访问错误标志

  // ---- 下游统一内存总线主口 (接 soc_bus Master 0 高优先级, 32-bit 物理字事务) ----
  output reg         mem_req,
  output reg         mem_we,
  output reg  [31:0] mem_addr,
  output reg  [31:0] mem_wdata,
  output reg  [3:0]  mem_wstrb,
  input  wire        mem_ack,
  input  wire [31:0] mem_rdata,
  input  wire        mem_err
);

  // ==========================================================================
  // 1. 几何常量与 11 状态主控 FSM 编码
  // ==========================================================================
  localparam SETS     = 128;                 // L1D 组数: 128 组 × 32 B × 2 路 = 8 KB (4 KB/路)
  localparam L0_N     = (1 << L0_BITS);      // L0D 槽位数: 64 字 = 256 B
  localparam L0_TAG_W = 32 - L0_BITS - 2;    // L0D 物理标签位宽: 32 - 6 - 2 = 24 bit (PA[31:8])

  localparam [3:0]
    S_IDLE       = 4'd0,  // 稳态流水态: 1 拍吞吐命中 L1D/L0D，处理 PTW 命中返回、缺失分发、DTLB 挂起与 FENCE.I 入口
    S_WB         = 4'd1,  // 脏牺牲行回写态: 将待替换脏行 8 字依次从 BRAM 读出并写回 soc_bus
    S_REFILL     = 4'd2,  // 缓存行缺失填充态: 从 soc_bus 顺序读回 8 字 (32 B) 写入 BRAM，Store 缺失同步合并
    S_UNCACHED   = 4'd3,  // 非缓存直通态: MMIO 与顶端 2 MiB DMA/FB 窗口单字读写旁路，不污染 L1D/L0D
    S_RESP       = 4'd4,  // CPU 应答释放态: 交付缺失/异常结果 (dbus_stall_r=0) 并同拍前瞻接收下一条 CPU 请求
    S_FLUSH_SCAN = 4'd5,  // FENCE.I 扫描态: 逐项扫描 256 个槽位 (2 路 × 128 组)，发现脏行即转 S_FLUSH_WB
    S_FLUSH_WB   = 4'd6,  // FENCE.I 脏行写回态: 将当前扫描到的脏行 8 字写回 DDR2 并清脏位 (保留有效位!)
    S_FLUSH_DONE = 4'd7,  // FENCE.I 完成脉冲态: 同步拉高 1 拍 fencei_done 与 icache_flush 后返回 S_IDLE
    S_REPLAY     = 4'd8,  // DTLB 重放查找态: 使用翻译好的物理地址 cpu_pa_r 查 L1D Tag/Data 并分流命中或缺失
    S_REPLAY_HIT = 4'd9,  // DTLB 重放命中态: 承接 S_REPLAY 同步 BRAM 1 拍读出，完成写合并/标脏并转 S_RESP
    S_PTW_LK     = 4'd10; // PTW 打拍查找态: 使用寄存物理地址 ptw_addr_r 独立查 L1D，彻底砍断 CPU->Tag 关键路径

  // ==========================================================================
  // 2. 存储阵列 (8 KB L1D + 256 B L0D) 与在途事务/控制寄存器
  // ==========================================================================
  // ---- 8 KB 2 路 VIPT 物理标签 L1D 存储阵列 ----
  //   - valid0/1, dirty0/1, lru_arr: 触发器向量 (每路 128 bit)，复位单拍清零且支持同拍前递；
  //   - tag_ram0/1 (128×20b): 分布式 LUTRAM，支持同拍组合查表 (用于 MEM 拍直接预判 dbus_stall_r!)；
  //   - data_ram0/1 (1024×32b): 硬核 Block RAM (2×RAMB36E1)，同步读出至 data_ram0_q/1_q。
  reg  [SETS-1:0] valid0;
  reg  [SETS-1:0] valid1;
  reg  [SETS-1:0] dirty0;
  reg  [SETS-1:0] dirty1;
  reg  [SETS-1:0] lru_arr;
  (* ram_style = "distributed" *) reg [19:0] tag_ram0  [0:SETS-1];
  (* ram_style = "distributed" *) reg [19:0] tag_ram1  [0:SETS-1];
  (* ram_style = "block" *)       reg [31:0] data_ram0 [0:1023];
  (* ram_style = "block" *)       reg [31:0] data_ram1 [0:1023];

  reg  [31:0] data_ram0_q;                   // 路 0 Data BRAM 同步读出寄存器
  reg  [31:0] data_ram1_q;                   // 路 1 Data BRAM 同步读出寄存器

  // ---- 256 B 物理标签 0 拍直写 L0D (64×24b Tag + 64×32b Data -> 单级 RAM64M) ----
  reg  [L0_N-1:0]                     l0_valid;
  (* ram_style = "distributed" *) reg [L0_TAG_W-1:0] l0_tag  [0:L0_N-1];
  (* ram_style = "distributed" *) reg [31:0]         l0_data [0:L0_N-1];

  reg  [3:0]  state;                         // 当前 11 状态主控 FSM

  // 当前在途缓存事务寄存器 (WB 拍正在交付/处理中的 CPU 或 PTW 请求)
  reg         q_valid;                       // WB 拍事务有效标志
  reg         q_is_ptw;                      // 1=当前在途事务来自硬件 PTW，0=来自 CPU
  reg         q_we;                          // 写使能
  reg         q_is_amo;                      // 是否为 AMO 原子指令
  reg  [31:0] q_addr;                        // 物理地址 PA (若 q_dtlb_miss=1 则暂存原始 VA 供送往 MMU)
  reg  [31:0] q_wdata;                       // 写数据
  reg  [3:0]  q_wstrb;                       // 写字节选通
  reg         q_hit0_r;                      // 锁存的 L1D 路 0 命中标志
  reg         q_hit1_r;                      // 锁存的 L1D 路 1 命中标志
  reg         q_l0_hit_r;                    // 锁存的 L0D 0 拍命中标志 (允许 L0D 命中即使 L1D 刚好被替换也免停顿!)
  reg         q_cacheable_r;                 // 锁存的可缓存标志 (已排除 MMIO 与顶端 2 MiB DMA/FB 窗)
  reg         q_dtlb_miss;                   // 锁存的微型 DTLB 缺失标志 (需挂起 CPU 请求并调用 MMU)
  reg         q_dtlb_pf;                     // 锁存的微型 DTLB 权限违例标志 (直接经 S_RESP 报缺页 Cause 13/15)

  // 暂停等待 DTLB/PTW 翻译的 CPU 请求上下文备份 + PTW 物理地址打拍寄存器
  // (当 CPU 因 DTLB 缺失挂起时，L1D 通道被彻底腾空用于服务 sv32_mmu 的多次 PTW 页表读!)
  reg         cpu_dtlb_pend;                 // 1=有一条 CPU 访存正在等待 DTLB/PTW 返回物理地址
  reg  [31:0] cpu_va_r;                      // 挂起 CPU 请求的虚拟地址
  reg  [31:0] cpu_pa_r;                      // DTLB/PTW 翻译完成后锁存的物理地址 (供 S_REPLAY 使用)
  reg  [31:0] ptw_addr_r;                    // S_PTW_LK 专用的打拍物理地址 (隔断上游组合路径)
  reg         cpu_we_r;                      // 挂起 CPU 请求的写使能
  reg         cpu_amo_r;                     // 挂起 CPU 请求的 AMO 标志
  reg  [31:0] cpu_wdata_r;                   // 挂起 CPU 请求的写数据
  reg  [3:0]  cpu_wstrb_r;                   // 挂起 CPU 请求的写掩码

  // 纯 FF 直出控制响应 (维持 100 MHz 主频的关键: 零组合逻辑出端口!)
  reg         dbus_stall_r;
  reg         dbus_fault_r;
  reg         dbus_pf_r;

  // PTW 寄存响应脉冲 (彻底隔断 D-Cache BRAM -> MMU PTW 组合路径)
  reg         ptw_ack_r;
  reg  [31:0] ptw_rdata_r;
  reg         ptw_err_r;

  // 锁存的牺牲行元数据 (在 MEM/REPLAY/PTW_LK 查表拍同步算出，供 S_WB/S_REFILL 直接使用)
  reg         repl_way_q;                    // 选定的替换路 (0/1)
  reg         vld_q;                         // 牺牲行是否有效
  reg         drt_q;                         // 牺牲行是否为脏 (vld_q && drt_q -> 先 S_WB 再 S_REFILL)
  reg  [19:0] tag_q;                         // 牺牲行旧物理标签 (用于拼出 S_WB / S_FLUSH_WB 写回地址)

  // 旁路覆盖寄存器 (用于: 1. 背靠背同物理字 Store->Load; 2. L0D 命中保底; 3. 缺失填充目标字回传)
  reg         use_fwd_q;
  reg  [31:0] fwd_data_q;

  // 缺失回写 / 填充 / FENCE.I 清洗状态寄存器
  reg  [2:0]  word_cnt;                      // 32 B 行内字计数器 (0..7)
  reg  [7:0]  flush_slot;                    // FENCE.I 扫描槽位 (bit[7]=way 0..1, bit[6:0]=set 0..127, 共 256 槽)
  reg         wb_read_wait;                  // S_WB / S_FLUSH_WB 两拍节拍器: 1=读 BRAM 拍, 0=发总线写拍
  reg  [31:0] resp_rdata;                    // S_RESP 交付给 CPU (与 L0D) 的 32-bit 数据
  reg         resp_err;                      // S_RESP 错误标志 (用于阻止出错数据写入 L0D 并失效旧 L0D 槽)
  reg         rf_err;                        // 锁存 S_REFILL 8 字突发中任意一字出现的总线错误

  wire        flush_way = flush_slot[7];
  wire [6:0]  flush_idx = flush_slot[6:0];

  // 按 4-bit 字节写选通将新写数据 new_w 合并进旧字 old_w (支持 SB / SH / SW 与回填中写合并)
  function [31:0] merge_bytes;
    input [31:0] old_w;
    input [31:0] new_w;
    input [3:0]  strb;
    begin
      merge_bytes[ 7: 0] = strb[0] ? new_w[ 7: 0] : old_w[ 7: 0];
      merge_bytes[15: 8] = strb[1] ? new_w[15: 8] : old_w[15: 8];
      merge_bytes[23:16] = strb[2] ? new_w[23:16] : old_w[23:16];
      merge_bytes[31:24] = strb[3] ? new_w[31:24] : old_w[31:24];
    end
  endfunction

  // ==========================================================================
  // 3. 纯 FF 控制输出绑定 & WB 拍在途数据选通/写合并通路
  // ==========================================================================
  assign dbus_stall      = dbus_stall_r;
  assign dbus_fault      = dbus_fault_r;
  assign dbus_page_fault = dbus_pf_r;

  assign dtlb_miss_req   = cpu_dtlb_pend;
  assign dtlb_miss_va    = cpu_va_r;
  assign dtlb_miss_we    = cpu_we_r;
  assign dtlb_miss_amo   = cpu_amo_r;

  assign ptw_ack         = ptw_ack_r;
  assign ptw_rdata       = ptw_rdata_r;
  assign ptw_err         = ptw_err_r;

  // 在途事务命中判定:
  //   - q_l1_hit : 命中 L1D (两路之一);
  //   - q_hit    : 命中 L1D 或命中 L0D (对 Load 而言只要 L0D 命中就已满足 0 拍直出，无需缺失填充!);
  //   - q_miss   : 位于 S_IDLE 且既未命中 L1D 又未命中 L0D (涵盖 DTLB 缺失/权限错/非缓存/Cache 缺失);
  //   - store_hit: WB 拍正在执行 L1D 命中写，需向 BRAM 写回 store_merged 并置脏位。
  wire        q_l1_hit  = q_valid && (q_hit0_r || q_hit1_r);
  wire        q_hit_way = q_hit1_r;
  wire        q_hit     = q_valid && (q_hit0_r || q_hit1_r || q_l0_hit_r);
  wire        q_miss    = (state == S_IDLE) && q_valid && !q_hit;
  wire        store_hit = (state == S_IDLE) && !q_is_ptw && q_l1_hit && q_we;

  wire [31:0] l1_data_q     = q_hit1_r ? data_ram1_q : data_ram0_q;
  wire [31:0] data_q        = use_fwd_q ? fwd_data_q : l1_data_q;
  wire [31:0] store_merged  = merge_bytes(data_q, q_wdata, q_wstrb);
  wire [31:0] refill_merged = merge_bytes(mem_rdata, q_wdata, q_wstrb);
  wire [31:0] wb_data_q     = (state == S_WB)
                              ? (repl_way_q ? data_ram1_q : data_ram0_q)
                              : (flush_way  ? data_ram1_q : data_ram0_q);

  wire [6:0]  q_idx   = q_addr[11:5];
  wire [2:0]  q_wrd   = q_addr[4:2];
  wire [19:0] q_tag   = q_addr[31:12];

  // ==========================================================================
  // 4. 统一 L1D 查找多路复用、顶端 2 MiB DMA 窗口过滤与背靠背冒险前递
  // ==========================================================================
  // ---- 统一查找多路复用: CPU MEM / S_PTW_LK / S_REPLAY (三者严格互斥, 全部由纯 FF 选通!) ----
  // 时序关键优化: S_IDLE 中接受 ptw_req 仅打拍进 S_PTW_LK，绝不把 in_req -> ptw_accept 串入
  // lk_idx -> tag_ram0/1 (彻底砍掉 ~5.0 ns 路径，且 S_IDLE 的 store_hit 在进 S_PTW_LK 前已写盘!)
  wire        in_req       = dbus_re || dbus_we;
  wire        d_tlb_ok     = !d_xlate_en || (d_utlb_hit && d_utlb_perm_ok);
  wire [19:0] d_pa_hi      = d_xlate_en ? d_utlb_ppn : dbus_addr[31:12];
  wire [31:0] cpu_in_pa    = {d_pa_hi, dbus_addr[11:0]};

  // S_IDLE 调度仲裁条件:
  //   - idle_free   : 处于 S_IDLE 且既无未处理缺失也没有尚未交付的在途 PTW 命中；
  //   - dtlb_fin_now: 挂起的 CPU DTLB 翻译刚好在本拍完成 (最高优先恢复 CPU 执行)；
  //   - ptw_accept  : 当 CPU 因 DTLB 挂起 (cpu_dtlb_pend=1) 或完全空闲 (!q_valid && !in_req && !fencei_req,
  //                   如 I-Cache 触发的指令侧 PTW!) 时，接纳硬件 PTW 请求打拍进 S_PTW_LK；
  //   - cpu_accept  : 在 S_IDLE 空闲态或 S_RESP 释放态 (无缝背靠背!) 接纳新一条 CPU 访存请求。
  wire        idle_free    = (state == S_IDLE) && !q_miss && !(q_valid && q_is_ptw);
  wire        dtlb_fin_now = idle_free && cpu_dtlb_pend && dtlb_resp_valid;
  wire        ptw_accept   = idle_free && !dtlb_fin_now && ptw_req && !ptw_ack_r &&
                             (cpu_dtlb_pend || (!q_valid && !in_req && !fencei_req));
  wire        cpu_accept   = (idle_free && !cpu_dtlb_pend && !(fencei_req && !in_req) && in_req) ||
                             ((state == S_RESP) && in_req);
  wire        is_replay    = (state == S_REPLAY);
  wire        is_ptw_lk    = (state == S_PTW_LK);

  // 统一物理查找地址与 L1D 2 路标签比对:
  //   - lk_is_dma_fb: 硬件识别 128 MB DDR2 顶端 2 MiB (0x87E0_0000..0x87FF_FFFF, PA[26:21]==6'b111111)
  //     作为 VGA/OV5640 非缓存帧缓冲/DMA 窗口，令 lk_cacheable=0 彻底免除软件清 Cache 开销；
  //   - same_word_fwd: 检测背靠背“前拍命中 Store 写盘 + 本拍 CPU 读/写同一物理字”，触发零停顿旁路！
  wire [31:0] lk_pa        = is_replay ? cpu_pa_r :
                             is_ptw_lk ? ptw_addr_r : cpu_in_pa;
  wire [6:0]  lk_idx       = lk_pa[11:5];
  wire [9:0]  lk_word      = lk_pa[11:2];
  wire [19:0] lk_tag       = lk_pa[31:12];
  wire        lk_tlb_ok    = is_replay || is_ptw_lk || d_tlb_ok;
  // 顶端 2 MiB (0x87E0_0000 .. 0x87FF_FFFF) 划作 VGA/DMA 非缓存帧缓冲窗口，确保 Linux /dev/fb0 零脏行一致性
  wire        lk_is_dma_fb = (lk_pa[26:21] == 6'b111111);
  wire        lk_cacheable = ((lk_pa & RAM_MASK) == RAM_BASE) && !lk_is_dma_fb;
  wire        lk_hit0      = lk_tlb_ok && lk_cacheable && valid0[lk_idx] && (tag_ram0[lk_idx] == lk_tag);
  wire        lk_hit1      = lk_tlb_ok && lk_cacheable && valid1[lk_idx] && (tag_ram1[lk_idx] == lk_tag);
  wire        same_word_fwd = store_hit && cpu_accept && lk_tlb_ok &&
                              (lk_pa[31:2] == q_addr[31:2]);

  // 同组紧邻访问的精确 LRU / 脏位前递:
  //   本拍 WB 的 store_hit / q_l1_hit 要在上升沿才更新 dirty0/1 与 lru_arr；若本拍新查找恰好
  //   命中同一组 (lk_idx == q_idx) 且缺失，必须用前递后的 eff_drt0/1 与 eff_lru 选出真实牺牲路，
  //   杜绝“刚被标脏的行被误判为干净而遭静默覆盖”的经典缓存一致性 Bug！
  wire        same_set_hit_idle = (state == S_IDLE) && q_l1_hit && (lk_idx == q_idx);
  wire        same_set_st_idle  = store_hit && (lk_idx == q_idx);
  wire        eff_drt0          = (same_set_st_idle && !q_hit_way) ? 1'b1 : dirty0[lk_idx];
  wire        eff_drt1          = (same_set_st_idle &&  q_hit_way) ? 1'b1 : dirty1[lk_idx];
  wire        eff_lru           = same_set_hit_idle ? ~q_hit_way : lru_arr[lk_idx];
  wire        vic_way           = !valid0[lk_idx] ? 1'b0 : (!valid1[lk_idx] ? 1'b1 : eff_lru);
  wire        vic_vld           = vic_way ? valid1[lk_idx] : valid0[lk_idx];
  wire        vic_drt           = vic_way ? eff_drt1       : eff_drt0;
  wire [19:0] vic_tag           = vic_way ? tag_ram1[lk_idx] : tag_ram0[lk_idx];

  // ==========================================================================
  // 5. 256 B 物理标签 0 拍 L0D 异步快读 & WB 确认提交逻辑 (Round 6B 时序收敛)
  // ==========================================================================
  // ---- 256 B 物理标签 L0D 异步 0 拍读 (与微型 DTLB 并行收敛，Sv32 下零虚拟别名) ----
  //   - l0_ridx = dbus_l0_addr[7:2]: 6-bit 索引落于 4 KB 页内，直驱单级 RAM64M 零译码延时；
  //   - l0_rtag = {PA[31:12], VA[11:8]}: 24-bit 完整物理字标签；
  //   - l0_st_haz: 若 WB 拍正有 store_hit 改写同一 L0D 槽，阻止当拍 L0D 命中以免读出旧值
  //     (该读会平滑回退到 L1D + same_word_fwd 精确旁路!)；
  //   - (* keep = "true" *) 防止综合器把 l0_ctrl_ok / l0_tag_eq 与迟到的 l0_utlb_ok 重组串联。
  wire [L0_BITS-1:0]  l0_ridx  = dbus_l0_addr[L0_BITS+1:2];
  wire [19:0]         l0_pa_hi = d_xlate_en ? l0_utlb_ppn : dbus_l0_addr[31:12];
  wire [L0_TAG_W-1:0] l0_rtag  = {l0_pa_hi, dbus_l0_addr[11:L0_BITS+2]};
  wire [L0_BITS-1:0]  l0_widx  = q_addr[L0_BITS+1:2];
  wire [L0_TAG_W-1:0] l0_wtag  = q_addr[31:L0_BITS+2];
  wire [31:0]         l0_rdata = l0_data[l0_ridx];
  wire                l0_st_haz = store_hit && (l0_ridx == l0_widx);
  // Round 6B: 将迟到的 (!d_xlate_en || l0_utlb_ok) 移出 l0_ctrl_ok 直入末级 l0_rd_hit，
  // 砍掉 3 级串联 LUT6 (~1.4 ns)，让 l0_ctrl_ok / l0_tag_eq / l0_utlb_ok 三路并行收敛!
  (* keep = "true" *) wire l0_ctrl_ok = (state == S_IDLE) && !dbus_stall_r && !cpu_dtlb_pend &&
                                        !q_is_ptw && !fencei_req && !sfence_req &&
                                        dbus_l0_en && !l0_st_haz && l0_valid[l0_ridx];
  (* keep = "true" *) wire l0_tag_eq  = (l0_tag[l0_ridx] == l0_rtag);
  wire                l0_rd_hit = l0_ctrl_ok && l0_tag_eq && (!d_xlate_en || l0_utlb_ok);

  assign dbus_fast_hit   = l0_rd_hit;
  assign dbus_fast_rdata = l0_rdata;

  // ---- 256 B 物理标签 L0D WB 确认提交写 (绝不由 PTW 或出错访存污染) ----
  //   仅对普通 CPU 可缓存无错访存在 WB 拍提交进 L0D:
  //     1) S_IDLE 命中且为 Store (保持 L0D 与 L1D 同步最新) 或仅 L1D 命中未进 L0D 的 Load；
  //     2) S_RESP 缺失填充/重放命中且无错 (!resp_err)；
  //   若 S_RESP 携带错误 (l0_inval_err)，则主动失效对应 l0_valid 槽位以防残留陈旧副本。
  wire                l0_commit_ok =
      ((state == S_IDLE) && !q_is_ptw && q_hit && q_cacheable_r && (q_we || !q_l0_hit_r)) ||
      ((state == S_RESP) && !q_is_ptw && q_cacheable_r && !resp_err);
  wire                l0_inval_err = (state == S_RESP) && !q_is_ptw && q_cacheable_r && resp_err;
  wire [31:0]         l0_commit_wdata = (state == S_IDLE)
                                        ? (q_we ? store_merged : data_q)
                                        : resp_rdata;

  // ==========================================================================
  // 6. L1D Data BRAM / Tag RAM / L0D RAM64M 独立无异步复位访问块
  // ==========================================================================
  // ---- 2 路 Data BRAM 驱动 (独立无异步复位块 -> 2×RAMB36E1) ----
  //   写场景: (a) S_IDLE 的 store_hit 或 S_REPLAY_HIT 的写命中写入 store_merged；
  //           (b) S_REFILL 每收 1 拍 mem_ack 顺序写入替换路 (若是 Store 缺失的目标字则写入 refill_merged)。
  //   读场景: (a) 新查找 dc_lookup_en 且未触发 same_word_fwd (避免 BRAM 同址读写冲突!)；
  //           (b) S_WB / S_FLUSH_WB 的 wb_read_wait=1 拍预读脏字准备送出总线。
  wire dc_lookup_en = cpu_accept || is_ptw_lk || is_replay;
  wire dc_wb_rd_en  = ((state == S_WB) || (state == S_FLUSH_WB)) && wb_read_wait;

  wire        replay_st_hit = (state == S_REPLAY_HIT) && q_we;
  wire        dc_data_we0   = ((store_hit || replay_st_hit) && !q_hit_way) ||
                              ((state == S_REFILL) && mem_ack && !repl_way_q);
  wire        dc_data_we1   = ((store_hit || replay_st_hit) &&  q_hit_way) ||
                              ((state == S_REFILL) && mem_ack &&  repl_way_q);
  wire [9:0]  dc_data_waddr = ((state == S_IDLE) || (state == S_REPLAY_HIT))
                              ? q_addr[11:2] : {q_idx, word_cnt};
  wire [31:0] dc_data_wdata = ((state == S_IDLE) || (state == S_REPLAY_HIT)) ? store_merged :
                              (((word_cnt == q_wrd) && q_we) ? refill_merged : mem_rdata);

  wire        dc_data_re    = (dc_lookup_en && !same_word_fwd) || dc_wb_rd_en;
  wire [9:0]  dc_data_raddr = (state == S_WB)       ? {q_idx, word_cnt} :
                              (state == S_FLUSH_WB) ? {flush_idx, word_cnt} :
                                                      lk_word;

  // Tag RAM 仅在 S_REFILL 第 8 字 (word_cnt==7) 且整行无任何总线错误时写入新物理标签 q_tag
  wire        dc_tag_we     = (state == S_REFILL) && mem_ack && (word_cnt == 3'd7) &&
                              !(mem_err || rf_err);

  // 独立无异步复位 posedge 块 -> 100% 稳定推断为 2 块硬核 RAMB36E1 (Data) + 分布式 LUTRAM (Tag/L0D)
  always @(posedge clk) begin
    if (dc_data_we0)
      data_ram0[dc_data_waddr] <= dc_data_wdata;
    if (dc_data_re)
      data_ram0_q <= data_ram0[dc_data_raddr];
  end

  always @(posedge clk) begin
    if (dc_data_we1)
      data_ram1[dc_data_waddr] <= dc_data_wdata;
    if (dc_data_re)
      data_ram1_q <= data_ram1[dc_data_raddr];
  end

  always @(posedge clk) begin
    if (dc_tag_we && !repl_way_q) tag_ram0[q_idx] <= q_tag;
    if (dc_tag_we &&  repl_way_q) tag_ram1[q_idx] <= q_tag;
  end

  always @(posedge clk) begin
    if (!rst && !fencei_req && !sfence_req && l0_commit_ok) begin
      l0_tag[l0_widx]  <= l0_wtag;
      l0_data[l0_widx] <= l0_commit_wdata;
    end
  end

  // ==========================================================================
  // 7. 组合输出控制 (CPU 读数据、FENCE.I 脉冲与 soc_bus 物理请求驱动)
  // ==========================================================================
  // 注: dbus_stall / dbus_fault / dbus_page_fault 已全部寄存为纯 FF，不在此组合块内生成。
  always @(*) begin
    dbus_rdata   = data_q;
    fencei_done  = 1'b0;
    icache_flush = 1'b0;
    mem_req      = 1'b0;
    mem_we       = 1'b0;
    mem_addr     = 32'd0;
    mem_wdata    = 32'd0;
    mem_wstrb    = 4'b0000;

    case (state)
      S_IDLE: begin
        dbus_rdata = data_q;
      end

      S_WB: begin
        // 仅在 BRAM 数据就绪拍 (!wb_read_wait) 向 soc_bus 发出写请求，按旧 tag_q 拼出物理写回地址
        if (!wb_read_wait) begin
          mem_req   = 1'b1;
          mem_we    = 1'b1;
          mem_addr  = {tag_q, q_idx, word_cnt, 2'b00};
          mem_wdata = wb_data_q;
          mem_wstrb = 4'b1111;
        end
      end

      S_REFILL: begin
        // 32 B 行按 {q_addr[31:5], word_cnt[2:0], 2'b00} 顺序突发读 8 字 (配合 MIG 读行缓冲仅 2 次 CDC!)
        mem_req    = 1'b1;
        mem_we     = 1'b0;
        mem_addr   = {q_addr[31:5], word_cnt, 2'b00};
      end

      S_UNCACHED: begin
        // MMIO 或顶端 2 MiB DMA/FB 窗口单字直通读写 (精确透传原始 q_wstrb!)
        mem_req    = 1'b1;
        mem_we     = q_we;
        mem_addr   = {q_addr[31:2], 2'b00};
        mem_wdata  = q_wdata;
        mem_wstrb  = q_we ? q_wstrb : 4'b0000;
      end

      S_RESP: begin
        dbus_rdata = resp_rdata;
      end

      S_FLUSH_SCAN: ;

      S_FLUSH_WB: begin
        // FENCE.I 清洗期间按扫描到的 flush_idx 与旧 tag_q 将脏行 8 字全字写回主存
        if (!wb_read_wait) begin
          mem_req   = 1'b1;
          mem_we    = 1'b1;
          mem_addr  = {tag_q, flush_idx, word_cnt, 2'b00};
          mem_wdata = wb_data_q;
          mem_wstrb = 4'b1111;
        end
      end

      S_FLUSH_DONE: begin
        // 所有脏行写回完毕后单拍通知 CPU FENCE.I 完成，并同步触发 I-Cache 全表失效
        fencei_done  = 1'b1;
        icache_flush = 1'b1;
      end

      default: ;
    endcase
  end

  // ==========================================================================
  // 8. 仿真与上电初始态 (清零全部存储阵与元数据防 X 态传播)
  // ==========================================================================
  integer i;
  initial begin
    valid0      = {SETS{1'b0}};
    valid1      = {SETS{1'b0}};
    dirty0      = {SETS{1'b0}};
    dirty1      = {SETS{1'b0}};
    lru_arr     = {SETS{1'b0}};
    l0_valid    = {L0_N{1'b0}};
    data_ram0_q = 32'd0;
    data_ram1_q = 32'd0;
    for (i = 0; i < SETS; i = i + 1) begin
      tag_ram0[i] = 20'd0;
      tag_ram1[i] = 20'd0;
    end
    for (i = 0; i < 1024; i = i + 1) begin
      data_ram0[i] = 32'd0;
      data_ram1[i] = 32'd0;
    end
    for (i = 0; i < L0_N; i = i + 1) begin
      l0_tag[i]  = {L0_TAG_W{1'b0}};
      l0_data[i] = 32'd0;
    end
  end

  // ==========================================================================
  // 9. 11 状态主控状态机 (时序更新逻辑)
  // ==========================================================================
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      state         <= S_IDLE;
      valid0        <= {SETS{1'b0}};
      valid1        <= {SETS{1'b0}};
      dirty0        <= {SETS{1'b0}};
      dirty1        <= {SETS{1'b0}};
      lru_arr       <= {SETS{1'b0}};
      l0_valid      <= {L0_N{1'b0}};
      q_valid       <= 1'b0;
      q_is_ptw      <= 1'b0;
      q_we          <= 1'b0;
      q_is_amo      <= 1'b0;
      q_addr        <= 32'd0;
      q_wdata       <= 32'd0;
      q_wstrb       <= 4'b0000;
      q_hit0_r      <= 1'b0;
      q_hit1_r      <= 1'b0;
      q_l0_hit_r    <= 1'b0;
      q_cacheable_r <= 1'b0;
      q_dtlb_miss   <= 1'b0;
      q_dtlb_pf     <= 1'b0;
      cpu_dtlb_pend <= 1'b0;
      cpu_va_r      <= 32'd0;
      cpu_pa_r      <= 32'd0;
      ptw_addr_r    <= 32'd0;
      cpu_we_r      <= 1'b0;
      cpu_amo_r     <= 1'b0;
      cpu_wdata_r   <= 32'd0;
      cpu_wstrb_r   <= 4'b0000;
      dbus_stall_r  <= 1'b0;
      dbus_fault_r  <= 1'b0;
      dbus_pf_r     <= 1'b0;
      ptw_ack_r     <= 1'b0;
      ptw_rdata_r   <= 32'd0;
      ptw_err_r     <= 1'b0;
      repl_way_q    <= 1'b0;
      vld_q         <= 1'b0;
      drt_q         <= 1'b0;
      tag_q         <= 20'd0;
      use_fwd_q     <= 1'b0;
      fwd_data_q    <= 32'd0;
      word_cnt      <= 3'd0;
      flush_slot    <= 8'd0;
      wb_read_wait  <= 1'b0;
      resp_rdata    <= 32'd0;
      resp_err      <= 1'b0;
      rf_err        <= 1'b0;
    end
    else begin
      // PTW 单拍应答脉冲默认清零 (仅在命中或回填/非缓存结束当拍置位 1 拍)
      ptw_ack_r <= 1'b0;
      ptw_err_r <= 1'b0;

      // L0D 有效位维护: FENCE.I / SFENCE.VMA 单拍全清，出错失效，WB 确认提交置位
      if (fencei_req || sfence_req) begin
        l0_valid <= {L0_N{1'b0}};
      end
      else if (l0_inval_err) begin
        l0_valid[l0_widx] <= 1'b0;
      end
      else if (l0_commit_ok) begin
        l0_valid[l0_widx] <= 1'b1;
      end

      case (state)
        // --------------------------------------------------------------------
        // [S_IDLE] 稳态流水调度态 (严格按 7 级优先级裁决)
        //   前置动作: 若上拍有 L1D 命中则更新 LRU；若是 store_hit 则将命中路标脏
        //             (同拍 BRAM 已将 store_merged 写盘，确保后续任何访问/PTW 立即可见)。
        //   7 级优先级分支:
        //     1) 上拍从 S_PTW_LK 命中 L1D 回到 S_IDLE -> 打拍交付 ptw_ack_r/ptw_rdata_r；
        //     2) 当前事务缺失 (q_miss):
        //        - 微型 DTLB 权限错 -> 立刻经 S_RESP 报缺页 (dbus_pf_r=1)；
        //        - 微型 DTLB 缺失   -> 备份 CPU 访存上下文、置 cpu_dtlb_pend=1 释放 L1D 给 PTW；
        //        - 普通缺失/非缓存  -> 分别进入 S_UNCACHED / S_WB (脏牺牲行) / S_REFILL (干净行)；
        //     3) 挂起 CPU 请求收到 dtlb_resp_valid:
        //        - pf/af -> 直接经 S_RESP 报精确异常；
        //        - 成功  -> 锁存 cpu_pa_r 并进 S_REPLAY 查 L1D；
        //     4) 接纳硬件 PTW 请求 (ptw_accept) -> 仅锁存 ptw_addr_r 并进 S_PTW_LK (隔离关键路径)；
        //     5) CPU 仍在等 DTLB 且当前无 PTW 请求 -> 保持 dbus_stall_r=1 原地等待；
        //     6) CPU 发起 FENCE.I 且无新访存 -> 进入 S_FLUSH_SCAN 扫描清洗全部脏行；
        //     7) 正常接纳下一条 CPU 访存请求 -> 同拍预判命中并寄存下一拍 dbus_stall_r、牺牲行
        //        信息及 same_word_fwd / L0D 旁路数据，实现稳态 1 事务/拍！
        // --------------------------------------------------------------------
        S_IDLE: begin
          if (q_l1_hit) begin
            lru_arr[q_idx] <= ~q_hit_way;
          end
          if (store_hit) begin
            if (!q_hit_way) dirty0[q_idx] <= 1'b1;
            else            dirty1[q_idx] <= 1'b1;
          end

          // 1) PTW 1 拍命中 L1D: 直接打拍返回 ptw_ack_r/ptw_rdata_r
          if (q_valid && q_is_ptw && q_l1_hit) begin
            ptw_ack_r    <= 1'b1;
            ptw_rdata_r  <= data_q;
            ptw_err_r    <= 1'b0;
            q_valid      <= 1'b0;
            q_is_ptw     <= 1'b0;
            dbus_stall_r <= cpu_dtlb_pend;
            dbus_fault_r <= 1'b0;
            dbus_pf_r    <= 1'b0;
          end
          // 2) 当前事务缺失 (DTLB 缺失/权限错 或 L1D/MMIO 缺失)
          else if (q_miss) begin
            word_cnt     <= 3'd0;
            rf_err       <= 1'b0;
            dbus_fault_r <= 1'b0;
            dbus_pf_r    <= 1'b0;

            if (!q_is_ptw && q_dtlb_pf) begin
              // 微型 DTLB 命中但权限不足 -> 立即经 S_RESP 报缺页异常 (Cause 13/15)
              q_valid       <= 1'b0;
              q_dtlb_miss   <= 1'b0;
              q_dtlb_pf     <= 1'b0;
              q_cacheable_r <= 1'b0;
              resp_rdata    <= 32'd0;
              resp_err      <= 1'b1;
              dbus_stall_r  <= 1'b0;
              dbus_pf_r     <= 1'b1;
              state         <= S_RESP;
            end
            else if (!q_is_ptw && q_dtlb_miss) begin
              // 微型 DTLB 缺失 -> 挂起 CPU 请求，释放 L1D 通道供 PTW 一致性读页表
              cpu_dtlb_pend <= 1'b1;
              cpu_va_r      <= q_addr;
              cpu_we_r      <= q_we;
              cpu_amo_r     <= q_is_amo;
              cpu_wdata_r   <= q_wdata;
              cpu_wstrb_r   <= q_wstrb;
              q_valid       <= 1'b0;
              q_dtlb_miss   <= 1'b0;
              q_dtlb_pf     <= 1'b0;
              dbus_stall_r  <= 1'b1;
            end
            else begin
              dbus_stall_r <= 1'b1;
              if (!q_cacheable_r) begin
                state <= S_UNCACHED;
              end
              else if (vld_q && drt_q) begin
                wb_read_wait <= 1'b1;
                state        <= S_WB;
              end
              else begin
                state <= S_REFILL;
              end
            end
          end
          // 3) 挂起的 CPU DTLB 翻译完成
          else if (cpu_dtlb_pend && dtlb_resp_valid) begin
            cpu_dtlb_pend <= 1'b0;
            q_valid       <= 1'b0;
            q_is_ptw      <= 1'b0;
            if (dtlb_resp_pf || dtlb_resp_af) begin
              q_cacheable_r <= 1'b0;
              resp_rdata    <= 32'd0;
              resp_err      <= 1'b1;
              dbus_stall_r  <= 1'b0;
              dbus_fault_r  <= dtlb_resp_af;
              dbus_pf_r     <= dtlb_resp_pf;
              state         <= S_RESP;
            end
            else begin
              cpu_pa_r     <= dtlb_resp_pa;
              dbus_stall_r <= 1'b1;
              dbus_fault_r <= 1'b0;
              dbus_pf_r    <= 1'b0;
              state        <= S_REPLAY;
            end
          end
          // 4) 接受硬件 PTW 一致性物理读请求 -> 打一拍进入 S_PTW_LK (隔离 tag_ram 关键路径)
          else if (ptw_accept) begin
            ptw_addr_r   <= ptw_addr;
            q_valid      <= 1'b0;
            q_is_ptw     <= 1'b1;
            dbus_stall_r <= 1'b1;
            dbus_fault_r <= 1'b0;
            dbus_pf_r    <= 1'b0;
            state        <= S_PTW_LK;
          end
          // 5) 仍在等待 DTLB 响应且无 PTW 读请求: 保持停顿
          else if (cpu_dtlb_pend) begin
            q_valid      <= 1'b0;
            q_is_ptw     <= 1'b0;
            dbus_stall_r <= 1'b1;
            dbus_fault_r <= 1'b0;
            dbus_pf_r    <= 1'b0;
          end
          // 6) FENCE.I 清洗 D-Cache 脏行
          else if (fencei_req && !in_req) begin
            q_valid      <= 1'b0;
            q_is_ptw     <= 1'b0;
            dbus_stall_r <= 1'b0;
            dbus_fault_r <= 1'b0;
            dbus_pf_r    <= 1'b0;
            flush_slot   <= 8'd0;
            state        <= S_FLUSH_SCAN;
          end
          // 7) 正常接受 CPU 访存请求
          else begin
            q_valid      <= in_req;
            q_is_ptw     <= 1'b0;
            q_we         <= dbus_we;
            q_is_amo     <= dbus_is_amo;
            q_addr       <= d_tlb_ok ? cpu_in_pa : dbus_addr;
            q_wdata      <= dbus_wdata;
            q_wstrb      <= dbus_wstrb;
            q_dtlb_miss  <= in_req && !d_tlb_ok;
            q_dtlb_pf    <= in_req && d_xlate_en && d_utlb_hit && !d_utlb_perm_ok;
            dbus_stall_r <= in_req && !(lk_hit0 || lk_hit1 || l0_rd_hit);
            dbus_fault_r <= 1'b0;
            dbus_pf_r    <= 1'b0;
            if (in_req) begin
              q_hit0_r      <= lk_hit0;
              q_hit1_r      <= lk_hit1;
              q_l0_hit_r    <= l0_rd_hit;
              q_cacheable_r <= lk_cacheable;
              repl_way_q    <= vic_way;
              vld_q         <= vic_vld;
              drt_q         <= vic_drt;
              tag_q         <= vic_tag;
              use_fwd_q     <= same_word_fwd || l0_rd_hit;
              if (same_word_fwd)  fwd_data_q <= store_merged;
              else if (l0_rd_hit) fwd_data_q <= l0_rdata;
            end
          end
        end

        // --------------------------------------------------------------------
        // [S_PTW_LK] 硬件 PTW 一致性物理查表态 (独立流水打拍级)
        //   进入条件: S_IDLE 接纳 ptw_req 并锁存 ptw_addr_r。
        //   本拍动作: 以纯 FF ptw_addr_r 查 Tag RAM 并同步触发 Data BRAM 读 (dc_lookup_en=1)。
        //   跳转去向:
        //     - 命中 L1D (含脏行!) -> 回 S_IDLE，下拍分支 1 直接读出 data_q 发出 ptw_ack_r；
        //     - 非缓存物理地址     -> 转 S_UNCACHED；
        //     - 缺失且牺牲行脏     -> 先转 S_WB 写回脏行再填充；
        //     - 缺失且牺牲行干净   -> 直接转 S_REFILL 读入整行页表缓存进 L1D！
        // --------------------------------------------------------------------
        S_PTW_LK: begin
          // 使用已寄存物理地址 ptw_addr_r 查找 L1D (无任何上游 CPU 控制路径依赖)
          q_valid       <= 1'b1;
          q_is_ptw      <= 1'b1;
          q_we          <= 1'b0;
          q_is_amo      <= 1'b0;
          q_addr        <= ptw_addr_r;
          q_wdata       <= 32'd0;
          q_wstrb       <= 4'b0000;
          q_dtlb_miss   <= 1'b0;
          q_dtlb_pf     <= 1'b0;
          q_hit0_r      <= lk_hit0;
          q_hit1_r      <= lk_hit1;
          q_l0_hit_r    <= 1'b0;
          q_cacheable_r <= lk_cacheable;
          repl_way_q    <= vic_way;
          vld_q         <= vic_vld;
          drt_q         <= vic_drt;
          tag_q         <= vic_tag;
          use_fwd_q     <= 1'b0;
          word_cnt      <= 3'd0;
          rf_err        <= 1'b0;
          dbus_stall_r  <= 1'b1;
          dbus_fault_r  <= 1'b0;
          dbus_pf_r     <= 1'b0;

          if (lk_hit0 || lk_hit1) begin
            state <= S_IDLE;
          end
          else if (!lk_cacheable) begin
            state <= S_UNCACHED;
          end
          else if (vic_vld && vic_drt) begin
            wb_read_wait <= 1'b1;
            state        <= S_WB;
          end
          else begin
            state <= S_REFILL;
          end
        end

        // --------------------------------------------------------------------
        // [S_REPLAY] DTLB 翻译完成后的 CPU 访存重放查表态
        //   进入条件: S_IDLE 中挂起的 CPU 请求收到无错 dtlb_resp_valid 并锁存 cpu_pa_r。
        //   本拍动作: 恢复备份的 cpu_*_r 上下文，以物理地址 cpu_pa_r 查 Tag 并同步预读 Data BRAM。
        //   跳转去向: 命中 -> S_REPLAY_HIT；非缓存 -> S_UNCACHED；脏缺失 -> S_WB；净缺失 -> S_REFILL。
        // --------------------------------------------------------------------
        S_REPLAY: begin
          // 使用翻译后的物理地址 cpu_pa_r 查找 L1D
          q_valid       <= 1'b1;
          q_is_ptw      <= 1'b0;
          q_we          <= cpu_we_r;
          q_is_amo      <= cpu_amo_r;
          q_addr        <= cpu_pa_r;
          q_wdata       <= cpu_wdata_r;
          q_wstrb       <= cpu_wstrb_r;
          q_dtlb_miss   <= 1'b0;
          q_dtlb_pf     <= 1'b0;
          q_hit0_r      <= lk_hit0;
          q_hit1_r      <= lk_hit1;
          q_l0_hit_r    <= 1'b0;
          q_cacheable_r <= lk_cacheable;
          repl_way_q    <= vic_way;
          vld_q         <= vic_vld;
          drt_q         <= vic_drt;
          tag_q         <= vic_tag;
          use_fwd_q     <= 1'b0;
          word_cnt      <= 3'd0;
          rf_err        <= 1'b0;
          dbus_stall_r  <= 1'b1;
          dbus_fault_r  <= 1'b0;
          dbus_pf_r     <= 1'b0;

          if (lk_hit0 || lk_hit1) begin
            state <= S_REPLAY_HIT;
          end
          else if (!lk_cacheable) begin
            state <= S_UNCACHED;
          end
          else if (vic_vld && vic_drt) begin
            wb_read_wait <= 1'b1;
            state        <= S_WB;
          end
          else begin
            state <= S_REFILL;
          end
        end

        // --------------------------------------------------------------------
        // [S_REPLAY_HIT] 重放命中 BRAM 数据就绪态
        //   进入条件: S_REPLAY 命中 L1D (此时 BRAM 同步读出的 l1_data_q 刚好在本拍有效)。
        //   本拍动作: 更新 LRU；若为 Store 则同拍经 replay_st_hit 写盘 store_merged 并标脏，
        //             将结果装入 resp_rdata，同时撤销 dbus_stall_r=0 准备下拍在 S_RESP 释放 CPU!
        // --------------------------------------------------------------------
        S_REPLAY_HIT: begin
          // BRAM 数据刚读出: 完成写合并/标脏并经 S_RESP 释放 CPU
          lru_arr[q_idx] <= ~q_hit_way;
          if (q_we) begin
            if (!q_hit_way) dirty0[q_idx] <= 1'b1;
            else            dirty1[q_idx] <= 1'b1;
            resp_rdata <= store_merged;
          end
          else begin
            resp_rdata <= l1_data_q;
          end
          resp_err     <= 1'b0;
          dbus_stall_r <= 1'b0;
          dbus_fault_r <= 1'b0;
          dbus_pf_r    <= 1'b0;
          state        <= S_RESP;
        end

        // --------------------------------------------------------------------
        // [S_WB] 脏牺牲行 8 字写回态 (每字 2 拍节拍: 读 BRAM -> 写 soc_bus)
        //   进入条件: S_IDLE / S_PTW_LK / S_REPLAY 发生缺失且牺牲行 vld && drt。
        //   本拍动作: wb_read_wait==1 时同步读 BRAM 字到 data_ram*_q；wb_read_wait==0 时
        //             驱动 mem_req/mem_we 写回 DDR2，收到 mem_ack 后递增 word_cnt。
        //   跳转去向: 第 8 字 (word_cnt==7) 写回完成后清除该路脏位并转入 S_REFILL 填充新行。
        // --------------------------------------------------------------------
        S_WB: begin
          dbus_stall_r <= 1'b1;
          dbus_fault_r <= 1'b0;
          dbus_pf_r    <= 1'b0;
          if (wb_read_wait) begin
            wb_read_wait <= 1'b0;
          end
          else if (mem_ack) begin
            if (word_cnt == 3'd7) begin
              if (!repl_way_q) dirty0[q_idx] <= 1'b0;
              else             dirty1[q_idx] <= 1'b0;
              word_cnt <= 3'd0;
              state    <= S_REFILL;
            end
            else begin
              word_cnt     <= word_cnt + 3'd1;
              wb_read_wait <= 1'b1;
            end
          end
        end

        // --------------------------------------------------------------------
        // [S_REFILL] 32 B (8 字) 缺失缓存行突发填充态
        //   进入条件: 干净牺牲行缺失直达，或 S_WB 写回完成后衔接进入。
        //   本拍动作: 顺序读入 word_cnt=0..7 写入替换路 BRAM；命中目标字 word_cnt==q_wrd 时，
        //             若是写分配 Store 则写入并截获 refill_merged，否则截获 mem_rdata。
        //   末字收尾 (word_cnt==7):
        //     - 8 字均无错: 置 valid=1、dirty=q_we、更新 LRU (且 dc_tag_we 写新物理 tag)；
        //     - 任一字遇 mem_err: 强制置 valid=0, dirty=0 作废半残行；
        //     - 若为 PTW 填充 (q_is_ptw): 直接打拍发 ptw_ack_r 返回 S_IDLE
        //       (注: 若目标字恰为第 7 字，resp_rdata 下拍才更新，故须旁路直取 mem_rdata!)；
        //     - 若为 CPU 填充: 提前拉低 dbus_stall_r=0 (并寄存 dbus_fault_r) 进入 S_RESP 释放 CPU！
        // --------------------------------------------------------------------
        S_REFILL: begin
          if (mem_ack) begin
            if ((word_cnt == q_wrd) && q_we) begin
              resp_rdata <= refill_merged;
              use_fwd_q  <= 1'b1;
              fwd_data_q <= refill_merged;
            end
            else if (word_cnt == q_wrd) begin
              resp_rdata <= mem_rdata;
              use_fwd_q  <= 1'b1;
              fwd_data_q <= mem_rdata;
            end

            if (mem_err) rf_err <= 1'b1;

            if (word_cnt == 3'd7) begin
              if (!(mem_err || rf_err)) begin
                if (!repl_way_q) begin
                  valid0[q_idx] <= 1'b1;
                  dirty0[q_idx] <= q_we;
                end
                else begin
                  valid1[q_idx] <= 1'b1;
                  dirty1[q_idx] <= q_we;
                end
                lru_arr[q_idx] <= ~repl_way_q;
              end
              else begin
                if (!repl_way_q) begin
                  valid0[q_idx] <= 1'b0;
                  dirty0[q_idx] <= 1'b0;
                end
                else begin
                  valid1[q_idx] <= 1'b0;
                  dirty1[q_idx] <= 1'b0;
                end
              end

              if (q_is_ptw) begin
                // PTW 缺失填充完成: 直接打拍回送 ptw_ack_r 并返回 S_IDLE
                ptw_ack_r    <= 1'b1;
                ptw_rdata_r  <= (q_wrd == 3'd7) ? mem_rdata : resp_rdata;
                ptw_err_r    <= mem_err || rf_err;
                q_valid      <= 1'b0;
                q_is_ptw     <= 1'b0;
                dbus_stall_r <= cpu_dtlb_pend;
                dbus_fault_r <= 1'b0;
                dbus_pf_r    <= 1'b0;
                state        <= S_IDLE;
              end
              else begin
                resp_err     <= mem_err || rf_err;
                dbus_stall_r <= 1'b0;
                dbus_fault_r <= mem_err || rf_err;
                dbus_pf_r    <= 1'b0;
                state        <= S_RESP;
              end
            end
            else begin
              word_cnt     <= word_cnt + 3'd1;
              dbus_stall_r <= 1'b1;
              dbus_fault_r <= 1'b0;
              dbus_pf_r    <= 1'b0;
            end
          end
          else begin
            dbus_stall_r <= 1'b1;
            dbus_fault_r <= 1'b0;
            dbus_pf_r    <= 1'b0;
          end
        end

        // --------------------------------------------------------------------
        // [S_UNCACHED] 非缓存区间单字直通读写态 (MMIO / BootROM 读 / 顶端 2 MiB DMA 窗)
        //   进入条件: !lk_cacheable (不写入 L1D 也不写入 L0D)。
        //   跳转去向: 收到 mem_ack 后，PTW 路径直发 ptw_ack_r 回 S_IDLE，CPU 路径释放
        //             dbus_stall_r=0 并携带 mem_rdata/mem_err 进入 S_RESP 交付。
        // --------------------------------------------------------------------
        S_UNCACHED: begin
          if (mem_ack) begin
            if (q_is_ptw) begin
              ptw_ack_r    <= 1'b1;
              ptw_rdata_r  <= mem_rdata;
              ptw_err_r    <= mem_err;
              q_valid      <= 1'b0;
              q_is_ptw     <= 1'b0;
              dbus_stall_r <= cpu_dtlb_pend;
              dbus_fault_r <= 1'b0;
              dbus_pf_r    <= 1'b0;
              state        <= S_IDLE;
            end
            else begin
              resp_rdata   <= mem_rdata;
              use_fwd_q    <= 1'b1;
              fwd_data_q   <= mem_rdata;
              resp_err     <= mem_err;
              dbus_stall_r <= 1'b0;
              dbus_fault_r <= mem_err;
              dbus_pf_r    <= 1'b0;
              state        <= S_RESP;
            end
          end
          else begin
            dbus_stall_r <= 1'b1;
            dbus_fault_r <= 1'b0;
            dbus_pf_r    <= 1'b0;
          end
        end

        // --------------------------------------------------------------------
        // [S_RESP] CPU 缺失/重放/异常结果交付态 (单拍无缝流水衔接)
        //   进入条件: S_REFILL / S_UNCACHED / S_REPLAY_HIT 完成，或 DTLB 报缺页/访问错。
        //   本拍动作: 本拍 dbus_stall_r==0，CPU WB 级采样 resp_rdata / dbus_fault_r / dbus_pf_r；
        //             与此同时流水线推进，MEM 级已送入下一条 CPU 访存请求 (in_req)！因此本态
        //             直接与 S_IDLE 分支 7 一样同拍接收新请求、预读 BRAM 并回到 S_IDLE，零空泡！
        //             (注: S_RESP 拍 l0_ctrl_ok==0 故 q_l0_hit_r 恒为 0，由 L1D 承担该拍查找。)
        // --------------------------------------------------------------------
        S_RESP: begin
          state        <= S_IDLE;
          q_valid      <= in_req;
          q_is_ptw     <= 1'b0;
          q_we         <= dbus_we;
          q_is_amo     <= dbus_is_amo;
          q_addr       <= d_tlb_ok ? cpu_in_pa : dbus_addr;
          q_wdata      <= dbus_wdata;
          q_wstrb      <= dbus_wstrb;
          q_dtlb_miss  <= in_req && !d_tlb_ok;
          q_dtlb_pf    <= in_req && d_xlate_en && d_utlb_hit && !d_utlb_perm_ok;
          dbus_stall_r <= in_req && !(lk_hit0 || lk_hit1);
          dbus_fault_r <= 1'b0;
          dbus_pf_r    <= 1'b0;
          if (in_req) begin
            q_hit0_r      <= lk_hit0;
            q_hit1_r      <= lk_hit1;
            q_l0_hit_r    <= 1'b0;
            q_cacheable_r <= lk_cacheable;
            repl_way_q    <= vic_way;
            vld_q         <= vic_vld;
            drt_q         <= vic_drt;
            tag_q         <= vic_tag;
            use_fwd_q     <= 1'b0;
          end
        end

        // --------------------------------------------------------------------
        // [S_FLUSH_SCAN] FENCE.I 脏行全表扫描态 (共 2 路 × 128 组 = 256 槽)
        //   进入条件: S_IDLE 空闲时收到 fencei_req。
        //   本拍动作: 检查当前 flush_slot 是否 valid && dirty:
        //     - 是脏行: 锁存该槽 tag_q，置 wb_read_wait=1 转 S_FLUSH_WB 写回 8 字；
        //     - 干净/无效: 若已扫完第 255 槽转 S_FLUSH_DONE，否则 flush_slot + 1 继续快扫
        //       (干净行每拍跳过 1 槽，全干净时仅需 256 拍 = 2.56 us @ 100 MHz)。
        // --------------------------------------------------------------------
        S_FLUSH_SCAN: begin
          dbus_stall_r <= 1'b0;
          dbus_fault_r <= 1'b0;
          dbus_pf_r    <= 1'b0;
          if (flush_way ? (valid1[flush_idx] && dirty1[flush_idx])
                        : (valid0[flush_idx] && dirty0[flush_idx])) begin
            tag_q        <= flush_way ? tag_ram1[flush_idx] : tag_ram0[flush_idx];
            word_cnt     <= 3'd0;
            wb_read_wait <= 1'b1;
            state        <= S_FLUSH_WB;
          end
          else if (flush_slot == 8'd255) begin
            state <= S_FLUSH_DONE;
          end
          else begin
            flush_slot <= flush_slot + 8'd1;
          end
        end

        // --------------------------------------------------------------------
        // [S_FLUSH_WB] FENCE.I 脏行 8 字清洗写回态
        //   进入条件: S_FLUSH_SCAN 命中一个脏行。
        //   本拍动作: 与 S_WB 相同采用 2 拍节拍读 BRAM -> 写 DDR2；8 字写完后仅清除 dirty 位
        //             (保留 valid=1 以免 FENCE.I 后数据缓存变冷!)，扫完 255 槽则转 S_FLUSH_DONE，
        //             否则槽位递增回 S_FLUSH_SCAN。
        // --------------------------------------------------------------------
        S_FLUSH_WB: begin
          dbus_stall_r <= 1'b0;
          dbus_fault_r <= 1'b0;
          dbus_pf_r    <= 1'b0;
          if (wb_read_wait) begin
            wb_read_wait <= 1'b0;
          end
          else if (mem_ack) begin
            if (word_cnt == 3'd7) begin
              if (!flush_way) dirty0[flush_idx] <= 1'b0;
              else            dirty1[flush_idx] <= 1'b0;
              if (flush_slot == 8'd255) begin
                state <= S_FLUSH_DONE;
              end
              else begin
                flush_slot <= flush_slot + 8'd1;
                state      <= S_FLUSH_SCAN;
              end
            end
            else begin
              word_cnt     <= word_cnt + 3'd1;
              wb_read_wait <= 1'b1;
            end
          end
        end

        // --------------------------------------------------------------------
        // [S_FLUSH_DONE] FENCE.I 清洗完毕单拍完成态
        //   进入条件: 全部 256 个槽位的脏行已全部写回主存 (对 I-Cache 可见)。
        //   本拍动作: 组合块输出 1 拍 fencei_done=1 & icache_flush=1，下拍干净回归 S_IDLE。
        // --------------------------------------------------------------------
        S_FLUSH_DONE: begin
          state        <= S_IDLE;
          q_valid      <= 1'b0;
          q_is_ptw     <= 1'b0;
          dbus_stall_r <= 1'b0;
          dbus_fault_r <= 1'b0;
          dbus_pf_r    <= 1'b0;
        end

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
