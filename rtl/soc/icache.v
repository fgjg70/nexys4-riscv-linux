`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// icache.v — 8 KB 2 路组相联 VIPT 指令缓存 + Sv32 微型 ITLB 集成 (纯 Verilog-2001)
// ============================================================================
// 【模块定位】
//   - 位于 rv32_cpu 取指通道 (IF 级) 与 soc_bus Master 1 之间，同时与 sv32_mmu 的
//     指令侧微型 ITLB / 主 ITLB / 硬件 PTW 紧密协同。
//   - 为流水线提供稳态 1 指令/拍的零等待取指吞吐，同时完整支持 Sv32 虚拟内存、
//     FENCE.I 全表冲刷、流水线停顿冻结 (ibus_hold) 及分支/异常推测取消 (ibus_kill)。
//
// 【核心微架构与 FPGA 资源推断】
//   1. 8 KB 2 路 VIPT 零虚拟别名 (Zero Virtual Aliasing):
//      - 几何组织: 2 路 × 64 组 × 64 B/行 (16 × 32-bit 字) = 8 KB (每路恰为 4 KB)。
//      - 地址切分:
//          VA[31:12] --(Sv32 ITLB)--> PA[31:12] : 20-bit 物理标签 ptag
//          VA[11:6]  ==(恒等)==>      PA[11:6]  : 6-bit 组索引 (0..63, 严格位于 4 KB 页内!)
//          VA[5:2]   ==(恒等)==>      PA[5:2]   : 4-bit 行内字偏移 (0..15)
//          VA[1:0]   : 字节偏移 (指令 4 B 对齐)
//      - 零别名原理: 由于单路容量 (4 KB) == Sv32 基本页大小 (4 KB)，组索引 VA[11:6]
//        完全落在页内偏移 [11:0] 内，虚实地址恒等不变；配合 20-bit 物理标签 PA[31:12]，
//        同一物理指令行无论被映射到多少个虚拟地址，都必定落入唯一组号，彻底杜绝 VIPT
//        虚拟别名，同时允许在 IF 拍直接用 VA[11:2] 提前并发读出 BRAM 与 Tag！
//   2. 存储阵列与原语推断 (服务 100 MHz 时序收敛):
//      - data_ram0 / data_ram1 (各 1024×32b): 独立无异步复位 posedge clk 块
//        -> 100% 稳定推断为 2 块硬核 RAMB36E1。
//      - tag_ram0 / tag_ram1 (各 64×21b): 将 valid 位打包至 tag[20]，即 {valid, ptag[19:0]}；
//        深度 64 恰好映射到 Xilinx 原生单级 RAM64M (零级联多路器)，同步锁存至 FF
//        tag0_q / tag1_q；比对时将 valid==1 直接并入 CARRY4 比较器，省去独立 valid 串联逻辑。
//      - 4 KB 页与 4 MiB 超页并行比对: 将高 11b (含 valid)、低 10b (4KB) 与低 10b (超页)
//        三条比较器完全并行化，仅在末级按 i_utlb_super 单级 LUT6 选通。
//   3. 两级流水、ibus_hold 冻结与 ibus_kill 推测取消:
//      - 命中稳态 (S_RUN): 拍 T 用 ibus_addr 同步读 BRAM/Tag，拍 T+1 用已寄存的
//        req_pc_q 查微型 ITLB 并比对 tag0_q/tag1_q，命中则组合直出 ibus_valid/ibus_rdata。
//      - ibus_hold=1 (下游停顿): 关闭 do_lookup 且不推进 req_pc_q/state，原地冻结
//        tag_q/data_q (或 miss_word_r)，保证停顿解除前持续输出同一条指令不丢指。
//      - ibus_kill=1 (分支预测失败/异常重定向):
//        * 在 S_RUN/S_RESP_* 中立即压过 ibus_hold，当拍重触发 do_lookup 预读新 PC；
//        * 在 S_TLB_WAIT 中置 itlb_miss_kill=1，未进 PTW (!itlb_serving) 立即转 S_RELOOKUP，
//          已进 PTW 则置 refill_killed=1 等其安全结束再丢弃；
//        * 在 S_REFILL/S_UNCACHED 中严禁中途撤销 mem_req (会破坏 soc_bus 握手)，而是锁存
//          refill_killed=1，待总线事务自然完成后跳 S_RELOOKUP 重取新 PC。
//
// 【整体框图与 8 状态 FSM 流转图】
//
//   CPU IF ──ibus_addr[11:2]──> [ Data BRAM 0/1 (2×RAMB36E1) ] ──data0/1_q──> [ LUT5 MUX ]──> ibus_rdata
//          ──ibus_addr[11:6]──> [ Tag RAM64M 0/1 (64×21b)    ] ──tag0/1_q───> [ 并行比较 ]──> q_hit/valid
//          ──req_pc_q[31:12]──> [ sv32_mmu 微型 ITLB / PTW   ] ──i_utlb_*───> [ 权限/PPN ]
//                                                                                    |
//                                                                             (缺失/非缓存)
//                                                                                    v
//                                                                             [ soc_bus M1 ]
//
//   (rst / flush_all)
//          |
//          v
//     +---------+  flush_cnt==63   +------------+  1拍后  +-------+ <-----(u_itlb命中保留tag/data)---+
//     | S_FLUSH |----------------->| S_RELOOKUP |-------->| S_RUN |                                  |
//     +---------+                  +------------+         +-------+                                  |
//          ^                          ^   ^   ^            |  |  |                                   |
//          | (flush_all/flush_pend)   |   |   |  (uITLB缺) |  |  +--(权限错)---> +------------+        |
//          +--------------------------+---+---+------------+  |                 | S_RESP_ERR |        |
//                                     |   |   |               |                 +------------+        |
//                                     |   |   +--(kill且!srv)-|--------> +------------+  |            |
//                                     |   |                   |          | S_TLB_WAIT |--+(pf/af->ERR)|
//                                     |   |                   |          +------------+---------------+
//                                     |   | (kill完成)         | (可缓存缺)    | (不可缓存缺)
//                                     |   +-------------------+-------+       v
//                                     |                               v   +------------+
//                                     |                          +----------+ S_UNCACHED |
//                                     +--(kill完成)--------------| S_REFILL |-----+------+
//                                                                +----------+     | (ok)
//                                                                   |   |         v
//                                                              (err)|   +--(ok)-> +-----------+
//                                                                   v             | S_RESP_OK |
//                                                             (S_RESP_ERR)        +-----------+
//                                                                   |                   |
//                                                                   +---(kill/!hold)--->+---> (回 S_RUN)
// ============================================================================

module icache #(
  // ---- 可缓存物理地址区间参数 (与 soc_bus / rv32_defs.vh 保持一致) ----
  parameter [31:0] RAM_BASE = `SOC_RAM_BASE, // 主存基址，默认 32'h8000_0000
  parameter [31:0] RAM_MASK = `SOC_RAM_MASK, // 主存掩码，默认 32'hF800_0000 (匹配 128 MB)
  parameter [31:0] ROM_BASE = `SOC_ROM_BASE, // BootROM 基址，默认 32'h0000_1000
  parameter [31:0] ROM_MASK = 32'hFFFF_C000  // BootROM 掩码参数 (保留兼容; 实际判断用 16 KB 区间)
)(
  // ---- 系统时钟、复位与 FENCE.I 冲刷控制 (SoC 主时钟域, 100 MHz) ----
  input  wire        clk,
  input  wire        rst,
  input  wire        flush_all,              // 全表失效请求 (来自 dcache FENCE.I 清洗完毕脉冲)

  // ---- CPU 指令总线接口 (接 rv32_cpu IF 级) ----
  input  wire        ibus_req,               // 取指请求有效
  input  wire [31:0] ibus_addr,              // 32-bit 虚拟取指 PC (页内低 12 位与物理地址恒等)
  input  wire        ibus_kill,              // 取消当前在途取指 (分支跳转/陷阱重定向，优先级高于 hold)
  input  wire        ibus_hold,              // 流水线停顿冻结 (1=保持当前指令输出不变，不推进查表)
  output reg  [31:0] ibus_rdata,             // 输出给 IF/ID 的 32-bit 指令字
  output reg         ibus_valid,             // 当前拍 ibus_rdata (或异常标志) 有效
  output reg         ibus_fault,             // 指令物理访问错 (Insn Access Fault, Cause 1)
  output reg         ibus_page_fault,        // 指令缺页/无执行权限错 (Insn Page Fault, Cause 12)

  // ---- Sv32 MMU 指令侧接口 (微型 ITLB 0 拍快查 + 主 ITLB/PTW 缺失握手) ----
  output wire [31:0] ic_va,                  // 送给微型 ITLB 的已寄存虚拟 PC (即 req_pc_q)
  input  wire        i_xlate_en,             // 指令侧 Sv32 地址翻译使能 (satp.MODE==1 且非 M 态)
  input  wire        i_utlb_hit,             // 微型 ITLB 命中
  input  wire        i_utlb_perm_ok,         // 微型 ITLB 执行权限校验通过 (X/U/SUM 等)
  input  wire        i_utlb_super,           // 微型 ITLB 命中项为 4 MiB 超页 (用于低 10b 并行比对)
  input  wire [19:0] i_utlb_ppn_raw,         // 微型 ITLB 原始表项 PPN (未合并超页低 10 位，缩短路径)
  input  wire [19:0] i_utlb_ppn,             // 微型 ITLB 完整物理页号 PPN (已合并超页偏移，供回填用)
  output wire        itlb_miss_req,          // 向 sv32_mmu 发起主 ITLB / 硬件 PTW 查询请求
  output wire [31:0] itlb_miss_va,           // 缺失查询的虚拟地址
  output wire        itlb_miss_kill,         // 通知 sv32_mmu 本次取指已被重定向或冲刷，可安全取消
  input  wire        itlb_serving,           // 1=sv32_mmu 已经接管并在执行 PTW (须等 resp_valid 返回)
  input  wire        itlb_resp_valid,        // sv32_mmu 翻译完成单拍应答脉冲
  input  wire        itlb_resp_pf,           // PTW 结果: 指令缺页/权限异常 (Cause 12)
  input  wire        itlb_resp_af,           // PTW 结果: 遍历页表时遭遇物理总线错 (Cause 1)

  // ---- 底层统一内存总线主接口 (接 soc_bus Master 1, 纯只读物理地址) ----
  output reg         mem_req,                // 总线读请求有效
  output wire        mem_we,                 // 恒为 0 (I-Cache 永不写内存)
  output reg  [31:0] mem_addr,               // 32-bit 物理字地址
  output wire [31:0] mem_wdata,              // 恒为 0
  output wire [3:0]  mem_wstrb,              // 恒为 4'b0000
  input  wire        mem_ack,                // soc_bus 读完成应答脉冲
  input  wire [31:0] mem_rdata,              // 读回的 32-bit 指令字
  input  wire        mem_err                 // soc_bus 物理访问错
);

  // ==========================================================================
  // 1. 常量与 8 状态主控 FSM 编码
  // ==========================================================================
  localparam SETS = 64;                      // 每路 64 组 (64 × 64 B = 4 KB/路)

  localparam [2:0]
    S_RUN      = 3'd0, // 正常流水查表态: 命中即 1 拍直出指令，缺失则转 TLB/REFILL/UNCACHED
    S_REFILL   = 3'd1, // 可缓存缺失回填态: 连续从 soc_bus 顺序读回 16 字 (64 B) 写入替换路
    S_UNCACHED = 3'd2, // 不可缓存区取指态: 单字旁路读 (不写入 Cache 阵列)
    S_RESP_OK  = 3'd3, // 正常应答保持态: 呈递 miss_word_r，遇 ibus_hold=1 时冻结保持
    S_RESP_ERR = 3'd4, // 异常应答保持态: 呈递 ibus_fault 或 ibus_page_fault，支持 ibus_hold 冻结
    S_RELOOKUP = 3'd5, // 重查衔接态: Flush/Kill 结束后借 1 拍对当前 ibus_addr 同步预读 BRAM/Tag
    S_FLUSH    = 3'd6, // 全表清零态: 复位或 FENCE.I 后用 64 拍将两路 tag_ram[0..63] 写 0 失效
    S_TLB_WAIT = 3'd7; // ITLB/PTW 等待态: 保留已读出的 tag_q/data_q，等待 MMU 填表后原地回 S_RUN

  // I-Cache 为纯只读主机，写通道信号恒定置零
  assign mem_we    = 1'b0;
  assign mem_wdata = 32'd0;
  assign mem_wstrb = 4'b0000;

  // ==========================================================================
  // 2. 存储阵列、流水寄存器与缺失/回填状态寄存器
  // ==========================================================================
  // 2 路存储阵列:
  //   - lru_arr[63:0]    : 每组 1-bit 真 LRU 替换指针 (0=下次优先替换路0, 1=替换路1)
  //   - tag_ram0/1[0:63] : 21-bit 分布式单级 RAM64M，格式 {valid[20], ptag[19:0]}
  //   - data_ram0/1[0:1023]: 1024×32b 硬核 Block RAM (RAMB36E1)，按 {set[5:0], word[3:0]} 寻址
  reg  [SETS-1:0] lru_arr;
  (* ram_style = "distributed" *) reg [20:0] tag_ram0  [0:SETS-1];
  (* ram_style = "distributed" *) reg [20:0] tag_ram1  [0:SETS-1];
  (* ram_style = "block" *)       reg [31:0] data_ram0 [0:1023];
  (* ram_style = "block" *)       reg [31:0] data_ram1 [0:1023];

  reg  [2:0]  state;          // 当前 FSM 状态 (复位进 S_FLUSH)
  reg         req_valid_q;    // 拍 T+1 阶段是否有待裁决的取指请求
  reg  [31:0] req_pc_q;       // 拍 T+1 虚拟 PC (页内偏移 [11:0] 与 PA 恒等，同时送微型 ITLB)
  reg  [20:0] tag0_q;         // 路 0 同步读出的 {valid, ptag[19:0]} 输出寄存器
  reg  [20:0] tag1_q;         // 路 1 同步读出的 {valid, ptag[19:0]} 输出寄存器
  reg  [31:0] data0_q;        // 路 0 BRAM 同步读出的 32-bit 指令字
  reg  [31:0] data1_q;        // 路 1 BRAM 同步读出的 32-bit 指令字

  reg  [31:0] miss_pc;        // 翻译后的 32-bit 物理地址 (用于 S_REFILL / S_UNCACHED 与回填物理 tag)
  reg         repl_way;       // 本次缺失选定的替换路 (0=路0, 1=路1)
  reg  [3:0]  word_cnt;       // 64 B 缓存行回填字计数器 (0..15)
  reg  [5:0]  flush_cnt;      // S_FLUSH 全表清零组索引计数器 (0..63)
  reg         flush_pend;     // 回填或 PTW 在途期间捕获到 flush_all，置位以在事务节点立即转 S_FLUSH
  reg  [31:0] miss_word_r;    // 截获目标偏移 word_cnt==miss_pc[5:2] 的指令字，供 S_RESP_OK 直接输出
  reg         refill_killed;  // 锁存回填/PTW 在途期间发生的 ibus_kill，完成后丢弃结果转 S_RELOOKUP
  reg         refill_err;     // 锁存 16 字突发回填中任意一字出现的 mem_err (触发整行作废并报 Cause 1)
  reg         resp_is_pf;     // S_RESP_ERR 错误区分: 1=指令缺页 (Cause 12), 0=指令总线访问错 (Cause 1)

  // 可缓存物理区间判定函数: 仅 128 MB 主存 (0x8000_0000..0x87FF_FFFF) 与 16 KB BootROM 可缓存；
  // 其余地址 (如 MMIO 或未映射区) 走 S_UNCACHED 单字旁路，避免预取副作用或污染缓存。
  function is_cacheable;
    input [31:0] a;
    begin
      is_cacheable = (((a & RAM_MASK) == RAM_BASE) ||
                      ((a >= ROM_BASE) && (a < (ROM_BASE + 32'h0000_4000))));
    end
  endfunction

  // ==========================================================================
  // 3. MMU 握手信号与 VIPT 零别名并行标签比对逻辑
  // ==========================================================================
  // 始终把已寄存的 req_pc_q 送给微型 ITLB；进入 S_TLB_WAIT 时拉高 itlb_miss_req 通知 MMU，
  // 若等待期间发生跳转取消或 FENCE.I 冲刷则拉高 itlb_miss_kill 让 MMU 尽早中止。
  assign ic_va          = req_pc_q;
  assign itlb_miss_req  = (state == S_TLB_WAIT);
  assign itlb_miss_va   = req_pc_q;
  assign itlb_miss_kill = ibus_kill || refill_killed || flush_all || flush_pend;

  // IF 拍预读地址切分: 对 in_idx 施加 max_fanout 约束，防止高扇出布线拖累 2 路 RAM64M 建立时间
  (* max_fanout = 24 *) wire [5:0] in_idx = ibus_addr[11:6];
  wire [9:0]  in_word      = ibus_addr[11:2];

  // 拍 T+1 组索引、物理页号与 TLB 放行判定:
  //   - Bare 模式 (!i_xlate_en) 下 PA==VA，无需 TLB 翻译直接放行 (i_tlb_ok=1)；
  //   - Sv32 模式 (i_xlate_en) 下须同时满足微型 ITLB 命中且执行权限合法。
  wire [5:0]  q_idx        = req_pc_q[11:6];
  wire [19:0] q_ptag       = i_xlate_en ? i_utlb_ppn : req_pc_q[31:12];
  wire        i_tlb_ok     = !i_xlate_en || (i_utlb_hit && i_utlb_perm_ok);
  wire [5:0]  ms_idx       = miss_pc[11:6];

  // 并行 FF 含有效位标签比对 (100 MHz 关键路径核心优化):
  //   - 将 tag[20] 有效位直接拼进 21b/11b 相等比较器 ({1'b1, ptag})，借助 Artix-7 CARRY4
  //     快速进位链一次完成“有效+标签相等”判定，彻底消灭 tag_match && valid 的额外 LUT 级数；
  //   - Sv32 下把高 10b PPN (tag[20:10]) 与低 10b (4 KB 页比对 i_utlb_ppn_raw[9:0]，
  //     4 MiB 超页比对 req_pc_q[21:12]) 并行展开，将 i_utlb_super 选通压至末级单 LUT6!
  //   - q_way1 作为 32-bit ibus_rdata 多路器的选择端，施加 max_fanout=12 迫使综合器复制驱动。
  wire        q_vld0         = tag0_q[20];
  wire        q_vld1         = tag1_q[20];
  wire        tag0_vld_bare  = (tag0_q[20:0]  == {1'b1, req_pc_q[31:12]});
  wire        tag0_vld_hi    = (tag0_q[20:10] == {1'b1, i_utlb_ppn_raw[19:10]});
  wire        tag0_eq_lo4k   = (tag0_q[9:0]   == i_utlb_ppn_raw[9:0]);
  wire        tag0_eq_losup  = (tag0_q[9:0]   == req_pc_q[21:12]);
  wire        q_way0         = i_xlate_en ? (tag0_vld_hi && (i_utlb_super ? tag0_eq_losup : tag0_eq_lo4k))
                                          : tag0_vld_bare;

  wire        tag1_vld_bare  = (tag1_q[20:0]  == {1'b1, req_pc_q[31:12]});
  wire        tag1_vld_hi    = (tag1_q[20:10] == {1'b1, i_utlb_ppn_raw[19:10]});
  wire        tag1_eq_lo4k   = (tag1_q[9:0]   == i_utlb_ppn_raw[9:0]);
  wire        tag1_eq_losup  = (tag1_q[9:0]   == req_pc_q[21:12]);
  (* max_fanout = 12 *) wire q_way1 =
      i_xlate_en ? (tag1_vld_hi && (i_utlb_super ? tag1_eq_losup : tag1_eq_lo4k))
                 : tag1_vld_bare;

  wire        q_hit0         = req_valid_q && i_tlb_ok && q_way0;
  wire        q_hit1         = req_valid_q && i_tlb_ok && q_way1;
  wire        q_hit          = q_hit0 || q_hit1;
  wire        q_cacheable    = is_cacheable({q_ptag, req_pc_q[11:0]});

  // ==========================================================================
  // 4. 存储阵列读写使能控制 (do_lookup 冻结保护 + 回填/冲刷写控)
  // ==========================================================================
  // 何时允许同步预读新一拍的 Data/Tag (do_lookup=1)？
  //   1) S_RUN 态: 空泡 (!req_valid_q)、被取消 (ibus_kill)、或命中且未停顿 (q_hit && !ibus_hold)；
  //      反之，一旦发生缺失/ITLB 缺失或 ibus_hold=1，do_lookup 立即拉低，稳稳冻住 tag_q/data_q！
  //      (尤为精妙: 进入 S_TLB_WAIT 时 tag_q/data_q 全程保持原值，待 PTW 填完 uITLB 返回 S_RUN
  //      可直接用冻结的 tag_q/data_q 原地复判，免去重新读 BRAM 的周期开销！)
  //   2) S_RESP_OK / S_RESP_ERR 态: 当拍被取消或未停顿，则提前为下拍回到 S_RUN 预读新 PC；
  //   3) S_RELOOKUP 态: 冲刷/取消收尾拍，无条件预读当前 ibus_addr。
  wire do_lookup = !flush_all && (
      ((state == S_RUN) && (!req_valid_q || ibus_kill || (q_hit && !ibus_hold))) ||
      ((state == S_RESP_OK)  && (ibus_kill || !ibus_hold)) ||
      ((state == S_RESP_ERR) && (ibus_kill || !ibus_hold)) ||
      (state == S_RELOOKUP));

  // Data BRAM 写控: S_REFILL 期间每收到 1 拍 mem_ack，按 word_cnt (0..15) 顺序写入替换路；
  // 若中途遇到 flush_all/flush_pend 则立刻屏蔽写使能，避免写入过时数据。
  wire       data_we    = (state == S_REFILL) && mem_ack && !flush_all && !flush_pend;
  wire       data_we0   = data_we && !repl_way;
  wire       data_we1   = data_we &&  repl_way;
  wire [9:0] data_waddr = {ms_idx, word_cnt};

  // Tag RAM64M 写控:
  //   - S_FLUSH: 64 拍内同时向两路 tag_ram[flush_cnt] 写 21'd0 (valid=0)，完成全表冲刷；
  //   - S_REFILL 末字 (word_cnt==15):
  //       * 16 字全部无错 (tag_we_ok): 向替换路写入 {1'b1, miss_pc[31:12]} 正式生效；
  //       * 任一字遇总线错 (tag_inval_err): 写 21'd0 强制将该替换路标为无效，防止半残行被后续误命中！
  wire        flush_we      = (state == S_FLUSH);
  wire        refill_done   = (state == S_REFILL) && mem_ack && (word_cnt == 4'd15) &&
                              !flush_all && !flush_pend;
  wire        tag_inval_err = refill_done &&  (mem_err || refill_err);
  wire        tag_we_ok     = refill_done && !(mem_err || refill_err);
  wire        tag_we_line   = tag_we_ok || tag_inval_err;
  wire        tag_we0       = flush_we || (tag_we_line && !repl_way);
  wire        tag_we1       = flush_we || (tag_we_line &&  repl_way);
  wire [5:0]  tag_waddr     = flush_we ? flush_cnt : ms_idx;
  wire [20:0] tag_wdata     = (flush_we || tag_inval_err) ? 21'd0 : {1'b1, miss_pc[31:12]};

  // ==========================================================================
  // 5. 独立无异步复位存储访问块 (确保 2×RAMB36E1 + 2×RAM64M 100% 稳定推断)
  // ==========================================================================
  // 为什么 4 个阵列各拆一个无异步复位的 always @(posedge clk)？
  //   - Xilinx RAMB36E1 不支持数据阵异步复位，且单端口/简单双端口独立块结构最易被 Vivado
  //     识别为原生 Block RAM (data_ram0/1) 和单级原生分布式 RAM64M (tag_ram0/1)；
  //   - 读写互斥保障: 写仅发生在 S_REFILL / S_FLUSH，读 (do_lookup) 仅发生在 S_RUN / S_RESP_* /
  //     S_RELOOKUP，因此不会出现同拍同址读写冲突，无需额外写透旁路逻辑。
  always @(posedge clk) begin
    if (data_we0)
      data_ram0[data_waddr] <= mem_rdata;
    if (do_lookup)
      data0_q <= data_ram0[in_word];
  end

  always @(posedge clk) begin
    if (data_we1)
      data_ram1[data_waddr] <= mem_rdata;
    if (do_lookup)
      data1_q <= data_ram1[in_word];
  end

  always @(posedge clk) begin
    if (tag_we0)
      tag_ram0[tag_waddr] <= tag_wdata;
    if (do_lookup)
      tag0_q <= tag_ram0[in_idx];
  end

  always @(posedge clk) begin
    if (tag_we1)
      tag_ram1[tag_waddr] <= tag_wdata;
    if (do_lookup)
      tag1_q <= tag_ram1[in_idx];
  end

  // ==========================================================================
  // 6. 组合输出驱动 (CPU 指令返回通道 & soc_bus 取指请求通道)
  // ==========================================================================
  // 时序技巧: 将 ibus_rdata 的 3 选 1 (miss_word_r / data1_q / data0_q) 提到 case 外，
  // 综合为极浅的单级 LUT5 选通，直接缩短 BRAM -> CPU IF/ID 的建立时间路径。
  wire        ibus_is_resp  = (state == S_RESP_OK);
  wire [31:0] ibus_run_word = q_way1 ? data1_q : data0_q;

  always @(*) begin
    ibus_valid      = 1'b0;
    ibus_rdata      = ibus_is_resp ? miss_word_r : ibus_run_word;
    ibus_fault      = 1'b0;
    ibus_page_fault = 1'b0;
    mem_req         = 1'b0;
    mem_addr        = 32'd0;

    case (state)
      S_RUN: begin
        // 仅在命中且未收到 FENCE.I 全清脉冲时拉高 ibus_valid
        if (q_hit && !flush_all) begin
          ibus_valid = 1'b1;
        end
      end
      S_REFILL: begin
        // 64 B 行按物理行基址 {miss_pc[31:6], word_cnt[3:0], 2'b00} 顺序突发 16 字
        // (连续顺序访问配合 mig_ddr2_bridge 的 128-bit 读行缓冲仅需 4 次跨时钟域 DDR2 突发!)
        mem_req  = 1'b1;
        mem_addr = {miss_pc[31:6], word_cnt, 2'b00};
      end
      S_UNCACHED: begin
        // 非缓存区单字直接按物理字地址取指
        mem_req  = 1'b1;
        mem_addr = {miss_pc[31:2], 2'b00};
      end
      S_RESP_OK: begin
        // 缺失回填或非缓存取指成功返回 miss_word_r
        if (!flush_all) begin
          ibus_valid = 1'b1;
        end
      end
      S_RESP_ERR: begin
        // 精确区分指令缺页 (resp_is_pf=1 -> Cause 12) 与物理访问错 (resp_is_pf=0 -> Cause 1)
        if (!flush_all) begin
          ibus_valid      = 1'b1;
          ibus_fault      = !resp_is_pf;
          ibus_page_fault =  resp_is_pf;
        end
      end
      default: ;
    endcase
  end

  // ==========================================================================
  // 7. 仿真与上电初始态 (防止仿真初拍读取 BRAM/RAM64M 产生 X 态传播)
  // ==========================================================================
  integer i;
  initial begin
    lru_arr = {SETS{1'b0}};
    tag0_q  = 21'd0;
    tag1_q  = 21'd0;
    data0_q = `INSTR_NOP;
    data1_q = `INSTR_NOP;
    for (i = 0; i < SETS; i = i + 1) begin
      tag_ram0[i] = 21'd0;
      tag_ram1[i] = 21'd0;
    end
    for (i = 0; i < 1024; i = i + 1) begin
      data_ram0[i] = `INSTR_NOP;
      data_ram1[i] = `INSTR_NOP;
    end
  end

  // ==========================================================================
  // 8. 8 状态主控状态机 (时序更新逻辑)
  // ==========================================================================
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      // 复位直接进入 S_FLUSH，用 64 拍将 RAM64M 两路 valid 位全部物理清零，
      // 避免硬件复位热重启后残留旧的 tag_ram 内容导致误命中!
      state         <= S_FLUSH;
      lru_arr       <= {SETS{1'b0}};
      req_valid_q   <= 1'b0;
      req_pc_q      <= 32'd0;
      miss_pc       <= 32'd0;
      repl_way      <= 1'b0;
      word_cnt      <= 4'd0;
      flush_cnt     <= 6'd0;
      flush_pend    <= 1'b0;
      miss_word_r   <= `INSTR_NOP;
      refill_killed <= 1'b0;
      refill_err    <= 1'b0;
      resp_is_pf    <= 1'b0;
    end
    else begin
      case (state)
        // --------------------------------------------------------------------
        // [S_FLUSH] 64 拍全表失效清零态
        //   进入条件: 硬件复位、FENCE.I 触发 flush_all、或挂起的 flush_pend 生效。
        //   本拍动作: tag_we0/1=1 同时向两路 tag_ram[flush_cnt] 写 21'd0。
        //   跳转去向: 若中途再收 flush_all 则归零重扫；扫完 63 组后清空 lru_arr 并进 S_RELOOKUP。
        // --------------------------------------------------------------------
        S_FLUSH: begin
          req_valid_q <= 1'b0;
          flush_pend  <= 1'b0;
          if (flush_all) begin
            flush_cnt <= 6'd0;
          end
          else if (flush_cnt == 6'd63) begin
            lru_arr   <= {SETS{1'b0}};
            flush_cnt <= 6'd0;
            state     <= S_RELOOKUP;
          end
          else begin
            flush_cnt <= flush_cnt + 6'd1;
          end
        end

        // --------------------------------------------------------------------
        // [S_RUN] 正常流水取指态 (稳态 1 指令/拍)
        //   优先级从高到低:
        //     1) flush_all -> 立刻中断并转 S_FLUSH；
        //     2) 空泡 / 命中 / 被 kill -> 若未停顿 (或被 kill/空泡) 则更新 LRU 并接纳下一 PC；
        //        若命中且 ibus_hold=1 则原地冻结 req_valid_q/req_pc_q 维持本拍指令输出；
        //     3) 微型 ITLB 命中但无执行权限 -> 立即转 S_RESP_ERR (Cause 12)；
        //     4) 微型 ITLB 缺失 -> 冻结 tag_q/data_q，转 S_TLB_WAIT 查主 ITLB/PTW；
        //     5) TLB 已就绪但 Cache 缺失 -> 优先选空路，否则按 LRU 选替换路，锁存物理
        //        地址 miss_pc，可缓存区转 S_REFILL，不可缓存区转 S_UNCACHED。
        // --------------------------------------------------------------------
        S_RUN: begin
          if (flush_all) begin
            req_valid_q <= 1'b0;
            flush_cnt   <= 6'd0;
            flush_pend  <= 1'b0;
            state       <= S_FLUSH;
          end
          else if (!req_valid_q || q_hit || ibus_kill) begin
            if (!req_valid_q || ibus_kill || !ibus_hold) begin
              if (q_hit && !ibus_kill) begin
                // 命中路 0 则把 LRU 指向路 1 (下次优先换路 1)，反之指向路 0
                lru_arr[q_idx] <= q_hit0 ? 1'b1 : 1'b0;
              end
              req_valid_q <= ibus_req;
              req_pc_q    <= ibus_addr;
            end
          end
          else if (i_xlate_en && i_utlb_hit && !i_utlb_perm_ok) begin
            // 微型 ITLB 命中但权限不符 -> 立即返回指令缺页异常 (Cause 12)
            resp_is_pf <= 1'b1;
            state      <= S_RESP_ERR;
          end
          else if (i_xlate_en && !i_utlb_hit) begin
            // 微型 ITLB 缺失 -> 查主 ITLB / PTW (保留 tag0_q/tag1_q/data0_q/data1_q)
            refill_killed <= 1'b0;
            flush_pend    <= 1'b0;
            state         <= S_TLB_WAIT;
          end
          else begin
            // TLB 已就绪但 I-Cache 缺失 -> 按物理地址 miss_pc 回填
            miss_pc       <= {q_ptag, req_pc_q[11:0]};
            repl_way      <= !q_vld0 ? 1'b0 : (!q_vld1 ? 1'b1 : lru_arr[q_idx]);
            word_cnt      <= 4'd0;
            refill_killed <= 1'b0;
            refill_err    <= 1'b0;
            resp_is_pf    <= 1'b0;
            if (q_cacheable) state <= S_REFILL;
            else             state <= S_UNCACHED;
          end
        end

        // --------------------------------------------------------------------
        // [S_TLB_WAIT] 等待 sv32_mmu 主 ITLB / 硬件 PTW 返回态
        //   进入条件: S_RUN 中微型 ITLB 缺失。
        //   本拍动作: 维持 itlb_miss_req=1，同时冻结 BRAM/Tag 输出 (do_lookup=0)。
        //   跳转去向:
        //     - 收到 itlb_resp_valid:
        //         * 若挂起 flush -> S_FLUSH；
        //         * 若在途被 kill -> S_RELOOKUP 丢弃结果重取新 PC；
        //         * 若缺页/访问错 -> S_RESP_ERR；
        //         * 翻译成功 -> 原地回 S_RUN (此时 uITLB 已填好，直接拿保留的 tag_q/data_q 复判，
        //           若指令本就在 I-Cache 里甚至无需访问 DDR2，直接 1 拍命中!)
        //     - 未收到 resp 但突发 flush_all / ibus_kill:
        //         * 若 MMU 尚未接管 (!itlb_serving) 可直接安全撤退；
        //         * 若 MMU 已在跑 PTW (itlb_serving) 必须记下 flush_pend/refill_killed 等其收尾。
        // --------------------------------------------------------------------
        S_TLB_WAIT: begin
          if (itlb_resp_valid) begin
            if (flush_pend || flush_all) begin
              req_valid_q <= 1'b0;
              flush_cnt   <= 6'd0;
              flush_pend  <= 1'b0;
              state       <= S_FLUSH;
            end
            else if (refill_killed || ibus_kill) begin
              state <= S_RELOOKUP;
            end
            else if (itlb_resp_pf || itlb_resp_af) begin
              resp_is_pf <= itlb_resp_pf;
              state      <= S_RESP_ERR;
            end
            else begin
              // u_itlb 已填入有效表项，tag_q/data_q 完整保留，原地返回 S_RUN 复判
              state <= S_RUN;
            end
          end
          else if (flush_all) begin
            if (!itlb_serving) begin
              req_valid_q <= 1'b0;
              flush_cnt   <= 6'd0;
              flush_pend  <= 1'b0;
              state       <= S_FLUSH;
            end
            else begin
              refill_killed <= 1'b1;
              flush_pend    <= 1'b1;
            end
          end
          else if (ibus_kill) begin
            if (!itlb_serving) begin
              state <= S_RELOOKUP;
            end
            else begin
              refill_killed <= 1'b1;
            end
          end
        end

        // --------------------------------------------------------------------
        // [S_REFILL] 64 B (16 字) 缓存行突发回填态
        //   进入条件: S_RUN 可缓存物理地址缺失。
        //   本拍动作: 依次请求 word_cnt=0..15，每拍 mem_ack 写入替换路 data_ram，并在命中目标字
        //             word_cnt==miss_pc[5:2] 时旁路截获至 miss_word_r。
        //   跳转去向:
        //     - 若遇 flush_all/flush_pend: 等当前在途单字 mem_ack 返回以守住总线握手，随后立刻进 S_FLUSH；
        //     - word_cnt==15 完成末字: 更新 LRU (无错时)，随后按 kill -> err -> ok 优先级分别跳转
        //       S_RELOOKUP / S_RESP_ERR / S_RESP_OK。
        // --------------------------------------------------------------------
        S_REFILL: begin
          if (ibus_kill) refill_killed <= 1'b1;
          if (flush_all) begin
            refill_killed <= 1'b1;
            flush_pend    <= 1'b1;
          end

          if (mem_ack) begin
            if (flush_pend || flush_all) begin
              req_valid_q <= 1'b0;
              flush_cnt   <= 6'd0;
              flush_pend  <= 1'b0;
              state       <= S_FLUSH;
            end
            else begin
              if (word_cnt == miss_pc[5:2]) miss_word_r <= mem_rdata;
              if (mem_err) refill_err <= 1'b1;

              if (word_cnt == 4'd15) begin
                if (!(mem_err || refill_err)) begin
                  lru_arr[ms_idx] <= ~repl_way;
                end
                if (refill_killed || ibus_kill) begin
                  state <= S_RELOOKUP;
                end
                else if (mem_err || refill_err) begin
                  resp_is_pf <= 1'b0;
                  state      <= S_RESP_ERR;
                end
                else begin
                  state <= S_RESP_OK;
                end
              end
              else begin
                word_cnt <= word_cnt + 4'd1;
              end
            end
          end
        end

        // --------------------------------------------------------------------
        // [S_UNCACHED] 非缓存区间单字旁路取指态
        //   进入条件: S_RUN 中缺失地址落在 RAM/ROM 以外的不可缓存区。
        //   本拍动作: 仅发 1 次物理字读请求，不写 Data/Tag 阵列，同时锁存途中的 kill/flush。
        //   跳转去向: 收到 mem_ack 后按 flush -> kill -> mem_err -> ok 转相应下一状态。
        // --------------------------------------------------------------------
        S_UNCACHED: begin
          if (ibus_kill) refill_killed <= 1'b1;
          if (flush_all) begin
            refill_killed <= 1'b1;
            flush_pend    <= 1'b1;
          end

          if (mem_ack) begin
            miss_word_r <= mem_rdata;
            if (flush_pend || flush_all) begin
              req_valid_q <= 1'b0;
              flush_cnt   <= 6'd0;
              flush_pend  <= 1'b0;
              state       <= S_FLUSH;
            end
            else if (refill_killed || ibus_kill) begin
              state <= S_RELOOKUP;
            end
            else if (mem_err) begin
              resp_is_pf <= 1'b0;
              state      <= S_RESP_ERR;
            end
            else begin
              state <= S_RESP_OK;
            end
          end
        end

        // --------------------------------------------------------------------
        // [S_RESP_OK] 缺失/非缓存正常指令交付态
        //   进入条件: S_REFILL 或 S_UNCACHED 无错完成且未被取消。
        //   本拍动作: 组合输出 ibus_valid=1 与 miss_word_r；若下游 ibus_hold=1 则驻留本态冻结。
        //   跳转去向: 收到 flush_all -> S_FLUSH；若 ibus_kill 或 !ibus_hold -> 同步预读下条 PC 回 S_RUN。
        // --------------------------------------------------------------------
        S_RESP_OK: begin
          if (flush_all) begin
            req_valid_q <= 1'b0;
            flush_cnt   <= 6'd0;
            flush_pend  <= 1'b0;
            state       <= S_FLUSH;
          end
          else if (ibus_kill || !ibus_hold) begin
            state       <= S_RUN;
            req_valid_q <= ibus_req;
            req_pc_q    <= ibus_addr;
          end
        end

        // --------------------------------------------------------------------
        // [S_RESP_ERR] 精确取指异常交付态 (Cause 1 访问错 / Cause 12 缺页错)
        //   进入条件: S_RUN 权限违例、S_TLB_WAIT 返回 pf/af、或 S_REFILL/S_UNCACHED 遇 mem_err。
        //   本拍动作: 组合输出 ibus_valid=1 与对应 fault/page_fault；支持 ibus_hold 冻结保持，
        //             直至 CPU 接走异常 (或被更老的后端异常 ibus_kill 冲掉) 才回 S_RUN。
        // --------------------------------------------------------------------
        S_RESP_ERR: begin
          if (flush_all) begin
            req_valid_q <= 1'b0;
            flush_cnt   <= 6'd0;
            flush_pend  <= 1'b0;
            state       <= S_FLUSH;
          end
          else if (ibus_kill || !ibus_hold) begin
            state       <= S_RUN;
            req_valid_q <= ibus_req;
            req_pc_q    <= ibus_addr;
          end
        end

        // --------------------------------------------------------------------
        // [S_RELOOKUP] 冲刷或取消后的 1 拍重查衔接态
        //   进入条件: S_FLUSH 扫完 64 组，或 S_TLB_WAIT/S_REFILL/S_UNCACHED 在途被 ibus_kill。
        //   本拍动作: 借助本拍 do_lookup=1 对当前最新的 ibus_addr 同步读 BRAM/Tag 并锁存 req_pc_q，
        //             保证下拍进入 S_RUN 时 tag_q/data_q 与 req_pc_q 严丝合缝对齐。
        // --------------------------------------------------------------------
        S_RELOOKUP: begin
          if (flush_all) begin
            req_valid_q <= 1'b0;
            flush_cnt   <= 6'd0;
            flush_pend  <= 1'b0;
            state       <= S_FLUSH;
          end
          else begin
            state       <= S_RUN;
            req_valid_q <= ibus_req;
            req_pc_q    <= ibus_addr;
          end
        end

        default: state <= S_RUN;
      endcase
    end
  end

endmodule
