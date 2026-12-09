`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : btb.v — 128 项分布式 LUTRAM Taken-Only BTB + 8-bit Epoch + 8K BRAM BHT
// 所属层级 : rv32_cpu.v -> IF 取指前端分支预测子系统 (纯 Verilog-2001/2005)
// ----------------------------------------------------------------------------
// 【模块定位与上下游连接】
//   - 上游 (IF 级) : 接收当前取指地址 pred_pc (组合寻址 BTB) 与下一拍预取地址
//                    pred_pc_next + pred_en (提前 1 拍同步预读子模块 u_bht)；
//   - 下游 (IF 级) : 组合输出 pred_hit / pred_taken / pred_target / pred_is_ret /
//                    pred_ctr。其中 pred_is_ret 送给外部 RAS (u_ras) 决定是否用
//                    返回栈顶覆盖 pred_target；pred_ctr 随指令经 id_ex_reg 透传
//                    至 EX 段供更新 BHT 使用；
//   - 反馈 (EX 级) : 当控制流指令在 EX 段解析完成 (upd_en=1) 时，条件分支总是更新
//                    u_bht，已跳转控制流 (upd_taken=1) 按 Taken-Only 策略分配/更新
//                    BTB；遇到 FENCE.I / SFENCE.VMA / 写 satp 时由 flush_all 批量失效。
//
// 【核心微架构与 FPGA 资源映射 (Artix-7 XC7A100T-1 @ 100 MHz)】
//   1) 128 项分布式 LUTRAM (meta_ram + tgt_ram, 约 2 组 RAM64M/RAMD64E):
//      - 组合异步读：直接由寄存后的 pc (pred_pc) 寻址，同拍产出目标与元数据；
//      - 同步单口写：无异步复位块保证 Vivado 稳定推断为分布式 RAM 而非寄存器堆。
//   2) 8-bit Epoch O(1) 批量失效机制 (替代传统 128-bit valid_arr 触发器阵列):
//      - 设计动机：在 Linux 运行场景下，每次上下文切换 (写 satp) 或页表/指令同步
//        (SFENCE.VMA / FENCE.I) 均需整体清空 BTB。若使用 128 个 valid FF，不仅消耗
//        大量寄存器与 128:1 读 MUX，还会引入 flush_all 的 128 高扇出布线瓶颈；若改为
//        每次 flush 花 128 拍逐项清 RAM，又会造成严重的上下文切换停顿损失；
//      - Epoch 方案：每个表项元数据存入 8-bit 纪元号 p_epoch，约定 epoch=0 恒为非法态，
//        cur_epoch 复位初始为 1 (取值范围 1..255)。常规 flush_all 只需单拍 O(1) 执行
//        cur_epoch <= cur_epoch + 1，所有旧纪元表项立即因 p_epoch != cur_epoch 失效，
//        零停顿且 100% 等价于清空 valid_arr；
//      - 回绕防伪命中 (Wrap-Around Scrubbing)：当第 255 次 flush_all 到来 (cur_epoch
//        == 255) 时，若直接回绕到 1，此前残留在 RAM 中 epoch=1 的远古陈旧项会复活并
//        造成跨代伪命中。因此回绕时重置 cur_epoch <= 1 并置位 scrubbing=1，启动 128 拍
//        后台擦除计数器 scrub_cnt=0..127 将 meta_ram 全部写零；擦除期间屏蔽 pred_hit
//        (安全退化为不预测顺序取指，不阻塞 CPU 流水线!) 并把 meta_ram 写口让给擦除器；
//      - 零额外比较级数：{p_epoch, p_tag} == {cur_epoch, ptag} 合计 31-bit 并入单条
//        3 级 CARRY4 进位比较链，与原本 23-bit Tag 比较延迟几乎完全持平。
//   3) Taken-Only 分配策略 (upd_en && upd_taken):
//      - 永不跳转的条件分支无需占据宝贵的 128 项 BTB 槽位 (未命中默认顺序执行 PC+4)，
//        大幅降低冲突缺失，使 128 项物理存储获得约 220+ 项的等效容量。
//   4) BTB 与 8K BRAM BHT 协同隐藏延迟:
//      - 子模块 u_bht 占用单块 RAMB18E1，经 pred_pc_next 提前 1 拍预读，其 ~2.45 ns
//        读输出完全藏在分布式 BTB 31-bit Tag 比较 (~3.5 ns) 之下，零额外关键路径开销。
//
// 【时序与握手契约】
//   - 预测读 : pred_pc -> 组合输出 pred_hit / pred_is_ret / pred_target (0 拍延迟);
//              pred_pc_next + pred_en -> u_bht 同步 1 拍输出 pred_ctr -> 组合 pred_taken。
//   - EX 更新: upd_en 有效且 !rst && !flush_all && !scrubbing && upd_taken 时，
//              在 clk 上升沿写入 meta_ram/tgt_ram；条件分支无视 scrubbing 更新 u_bht。
//   - 批量失效: flush_all 高有效 1 拍触发 cur_epoch+1 (常态 O(1)) 或 128 拍后台清零。
//
// 【ASCII 架构与 Epoch 状态流转图】
//
//   pred_pc ──┬─► pidx[8:2] ──► meta_ram[128] (LUTRAM) ─► {p_epoch, p_is_cond, p_is_ret, p_tag}
//             │                                                      │
//             ├─► ptag[31:9] ───────────────────────► {cur_epoch,ptag} == {p_epoch,p_tag} & !scrubbing
//             │                                                      │                  │
//             └─► pidx[8:2] ──► tgt_ram[128]  (LUTRAM) ─► pred_target│                  ▼
//                                                                    ▼              pred_hit
//   pred_pc_next + pred_en ──► u_bht (8K×2b RAMB18E1) ──► pred_ctr[1] ──► (p_is_cond?ctr[1]:1) & hit
//                                                                                       │
//                                                                                       ▼
//                                                                                  pred_taken
//
//   Epoch 批量失效 FSM:
//     [正常态 scrubbing=0, cur_epoch=1..255]
//        ├── flush_all && cur_epoch < 255 ──► cur_epoch <= cur_epoch + 1  (O(1) 单拍失效!)
//        └── flush_all && cur_epoch == 255 ─► cur_epoch <= 1, scrubbing <= 1, scrub_cnt <= 0
//                                                    │
//     [后台擦除态 scrubbing=1, 屏蔽 pred_hit] ◄───────┘
//        ├── scrub_cnt < 127 ──► meta_ram[scrub_cnt] <= 0, scrub_cnt <= scrub_cnt + 1
//        └── scrub_cnt == 127 ─► meta_ram[127] <= 0, scrubbing <= 0 (回到正常态)
// ============================================================================

module btb #(
  // --------------------------------------------------------------------------
  // 参数配置 (默认面向 32-bit 完整地址空间的 Linux SoC)
  // --------------------------------------------------------------------------
  parameter        IDX_BITS   = 7,           // BTB 索引位宽: 2^7 = 128 项 (恰好 2×RAM64M)
  parameter        PC_TOP     = 32,          // 参与 Tag/Target 存储的 PC 最高位 (32=完整虚拟地址)
  parameter [31:0] PC_BASE    = `IMEM_BASE,  // PC_TOP < 32 时用于拼回高位基址 (默认 0x8000_0000)
  parameter        PHT_BITS   = 13,          // 子模块 BHT 索引位宽: 2^13 = 8,192 项 (单块 RAMB18E1)
  parameter        EPOCH_BITS = 8            // 批量失效纪元位宽: 255 次 O(1) flush 后触发 1 次清零
)(
  // ---- 全局时钟、复位与批量失效 ----
  input  wire        clk,                    // CPU 主时钟 (100 MHz 上升沿)
  input  wire        rst,                    // 异步高有效全局复位
  input  wire        flush_all,              // 单拍高有效批量冲刷 (来自 FENCE.I / SFENCE.VMA / 写 satp)

  // ---- IF 级预测查询口: BTB 异步组合读 (pc) + BHT 同步预读 (pc_next 提前一拍) ----
  input  wire [31:0] pred_pc,                // 当前 IF 段 PC (寄存态，组合索引 BTB)
  input  wire        pred_en,                // BHT 预读使能 (= rst || !pc_hold_sel，停顿时锁存输出)
  input  wire [31:0] pred_pc_next,           // 下一拍进入 IF 的 PC (提前 1 拍寻址 BHT BRAM)
  output wire        pred_hit,               // BTB 命中标志 (非擦除态且 Epoch+Tag 全匹配)
  output wire        pred_taken,             // 最终预测是否跳转 (无条件跳必取，条件分支看 pred_ctr[1])
  output wire [31:0] pred_target,            // 预测跳转目标地址 (4 字节对齐，低 2 位恒 2'b00)
  output wire        pred_is_ret,            // 命中项是否为返回指令 (送外部 RAS 覆写 pred_target)
  output wire [1:0]  pred_ctr,               // 当前 PC 对应的 2-bit BHT 饱和计数器 (透传至 EX 更新)

  // ---- EX 级分支解析反馈更新口 ----
  input  wire        upd_en,                 // EX 级有效控制流更新使能 (已屏蔽错路/停顿/异常)
  input  wire [31:0] upd_pc,                 // EX 级控制流指令自身 PC
  input  wire        upd_taken,              // EX 级实际跳转方向 (1=跳转, 0=不跳)
  input  wire [31:0] upd_target,             // EX 级实际跳转目标地址
  input  wire        upd_is_ret,             // EX 级指令是否为 RISC-V 规范函数返回 (JALR rs1=x1/x5)
  input  wire        upd_is_cond,            // EX 级指令是否为条件分支 (仅条件分支更新 BHT)
  input  wire [1:0]  upd_old_ctr             // 取指时随指令流转到 EX 的原始 2-bit BHT 计数器值
);

  // --------------------------------------------------------------------------
  // 衍生常量与元数据位宽计算
  //   默认配置 (IDX_BITS=7, PC_TOP=32, EPOCH_BITS=8):
  //     N=128, TAG_BITS=23 (PC[31:9]), TGT_BITS=30 (Target[31:2])
  //     META_W = 8(epoch) + 1(is_cond) + 1(is_ret) + 23(tag) = 33 bit
  // --------------------------------------------------------------------------
  localparam N        = (1 << IDX_BITS);
  localparam TAG_BITS = PC_TOP - IDX_BITS - 2;
  localparam TGT_BITS = PC_TOP - 2;
  localparam META_W   = EPOCH_BITS + 2 + TAG_BITS; // {epoch[32:25], is_cond[24], is_ret[23], tag[22:0]}
  localparam [EPOCH_BITS-1:0] EPOCH_ONE = {{(EPOCH_BITS-1){1'b0}}, 1'b1}; // 合法起始纪元 = 1 (0 保留作非法态)
  localparam [EPOCH_BITS-1:0] EPOCH_MAX = {EPOCH_BITS{1'b1}};             // 最大纪元 = 255，再次 flush 触发回绕清零
  localparam [IDX_BITS-1:0]   IDX_MAX   = {IDX_BITS{1'b1}};               // 擦除末项索引 = 127

  // --------------------------------------------------------------------------
  // Epoch 纪元状态与后台清零 (Scrubbing) 控制寄存器
  // --------------------------------------------------------------------------
  reg  [EPOCH_BITS-1:0] cur_epoch;           // 当前有效纪元号 (复位为 1，范围 1..255)
  reg                   scrubbing;           // 1 = 正在执行 128 拍后台清零 (期间屏蔽命中与分配)
  reg  [IDX_BITS-1:0]   scrub_cnt;           // 后台清零扫描地址指针 (0 -> 127)

  // --------------------------------------------------------------------------
  // BTB 分布式 LUTRAM 存储体 (拆分为元数据表与目标地址表)
  //   - meta_ram: 128 × 33-bit，每项打包 {epoch, is_cond, is_ret, tag}
  //   - tgt_ram : 128 × 30-bit，因 IALIGN=32 指令 4 字节对齐，省去低 2 位 2'b00
  // --------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg [META_W-1:0]   meta_ram [0:N-1];
  (* ram_style = "distributed" *) reg [TGT_BITS-1:0] tgt_ram  [0:N-1];

  // --------------------------------------------------------------------------
  // 1) PC 索引与标签切片 (跳过恒零的 4 字节对齐低 2 位 PC[1:0])
  // --------------------------------------------------------------------------
  wire [IDX_BITS-1:0] pidx = pred_pc[IDX_BITS+1:2];
  wire [TAG_BITS-1:0] ptag = pred_pc[PC_TOP-1:IDX_BITS+2];

  wire [IDX_BITS-1:0] uidx = upd_pc[IDX_BITS+1:2];
  wire [TAG_BITS-1:0] utag = upd_pc[PC_TOP-1:IDX_BITS+2];

  // --------------------------------------------------------------------------
  // 2) 8K 项单块 RAMB18E1 同步双态方向预测器 (BHT) 子模块
  //    由 pred_pc_next 提前 1 拍寻址，使本拍输出的 pred_ctr 与 pred_pc 严格对齐
  // --------------------------------------------------------------------------
  bht #(
    .IDX_BITS (PHT_BITS)
  ) u_bht (
    .clk          (clk),
    .rst          (rst),
    .pred_en      (pred_en),
    .pred_pc_next (pred_pc_next),
    .pred_ctr     (pred_ctr),
    .upd_en       (upd_en),
    .upd_pc       (upd_pc),
    .upd_taken    (upd_taken),
    .upd_is_cond  (upd_is_cond),
    .upd_old_ctr  (upd_old_ctr)
  );

  // --------------------------------------------------------------------------
  // 3) IF 级组合异步读与单链比较逻辑
  //    - 直接从分布式 LUTRAM 组合读出当前 pidx 对应的元数据与目标地址；
  //    - 将 8-bit Epoch 与 23-bit Tag 拼接为 31-bit 等值比较，综合映射为单条
  //      3 级 CARRY4 链，消除额外的 Epoch 有效门控层级；
  //    - 无条件跳转 (JAL / JALR, p_is_cond=0) 只要命中就无条件预测跳转，
  //      条件分支 (p_is_cond=1) 则取决于 BHT 2-bit 饱和计数器最高位 pred_ctr[1]。
  // --------------------------------------------------------------------------
  wire [META_W-1:0]     p_meta    = meta_ram[pidx];
  wire [TGT_BITS-1:0]   p_tgt     = tgt_ram[pidx];
  wire [EPOCH_BITS-1:0] p_epoch   = p_meta[META_W-1 : TAG_BITS+2];
  wire                  p_is_cond = p_meta[TAG_BITS+1];
  wire                  p_is_ret  = p_meta[TAG_BITS];
  wire [TAG_BITS-1:0]   p_tag     = p_meta[TAG_BITS-1:0];

  // {p_epoch, p_tag} == {cur_epoch, ptag} 单条 3-CARRY4 比较链; pred_is_ret 并行直出供 RAS 选择
  assign pred_hit    = !scrubbing && ({p_epoch, p_tag} == {cur_epoch, ptag});
  assign pred_is_ret = p_is_ret;
  assign pred_taken  = pred_hit && (p_is_cond ? pred_ctr[1] : 1'b1);

  // 目标地址重建：默认 PC_TOP=32 直接补低 2 位 2'b00；若裁减高位则由 PC_BASE 拼回
  generate
    if (PC_TOP == 32) begin : gen_full32
      assign pred_target = {p_tgt, 2'b00};
    end else begin : gen_part_pc
      assign pred_target = {PC_BASE[31:PC_TOP], p_tgt, 2'b00};
    end
  endgenerate

  // --------------------------------------------------------------------------
  // 4) Taken-Only 写口仲裁与高扇出写使能优化
  //    - 仅在 !rst && !flush_all && upd_en && upd_taken 时分配新表项 (Taken-Only)；
  //      若本拍同时出现 flush_all，则禁止写入旧纪元表项，避免新写入项立刻错配；
  //    - 后台清零态 (scrubbing=1) 拥有 meta_ram 写口最高优先级，强制向 scrub_cnt
  //      写入全 0 (其中 epoch=0 永不与任何合法 cur_epoch=1..255 匹配)；
  //    - tgt_ram 无需在 scrubbing 期间清零 (未命中时目标值被忽略)，节省布线与功耗；
  //    - (* max_fanout = 12 *) 指导 Vivado 自动复制 meta_we 驱动缓冲，防止 33-bit
  //      分布式 RAM (RAMD64E) 的 WE 端口扇出拥塞拖慢 100 MHz 时序。
  // --------------------------------------------------------------------------
  wire                btb_en_ok = !rst && !flush_all && upd_en;
  wire                btb_alloc = !scrubbing && btb_en_ok && upd_taken;
  (* max_fanout = 12 *) wire meta_we = (!rst && scrubbing) || (btb_en_ok && upd_taken);
  wire [IDX_BITS-1:0] meta_widx = scrubbing ? scrub_cnt : uidx;
  wire [META_W-1:0]   meta_wdat = scrubbing
                                  ? {META_W{1'b0}}
                                  : {cur_epoch, upd_is_cond, upd_is_ret, utag};

  // --------------------------------------------------------------------------
  // 5) 上电/仿真初始值 (FPGA 比特流配置后 meta_ram 全 0 -> epoch=0 天然全无效)
  // --------------------------------------------------------------------------
  integer i;
  initial begin
    cur_epoch = EPOCH_ONE;
    scrubbing = 1'b0;
    scrub_cnt = {IDX_BITS{1'b0}};
    for (i = 0; i < N; i = i + 1) begin
      meta_ram[i] = {META_W{1'b0}};
      tgt_ram[i]  = {TGT_BITS{1'b0}};
    end
`ifndef SYNTHESIS
    $display("[btb] LUTRAM %0d-BIT EPOCH BTB + 8K-BRAM BIMODAL TAKEN-ONLY ACTIVE: BTB=%0d (IDX=%0d TAG=%0d PC_TOP=%0d) PHT=%0d",
             EPOCH_BITS, N, IDX_BITS, TAG_BITS, PC_TOP, (1 << PHT_BITS));
`endif
  end

  // --------------------------------------------------------------------------
  // 6) Epoch 纪元递增与回绕后台擦除状态机 (带异步复位)
  //    优先级: rst > scrubbing 进行中 > flush_all
  //    - 复位后 cur_epoch=1，RAM 内残余旧项在复位清零或上电全 0 时均不会误命中；
  //      (注意：若软复位时 RAM 非全 0，软件启动阶段很快经 FENCE.I/SFENCE 步进纪元)
  //    - 擦除期间若再次收到 flush_all：因为此时所有表项正在被清零且禁止新分配，
  //      无需重复计数或重启，等待本轮 128 拍清零完毕即可安全恢复预测。
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      cur_epoch <= EPOCH_ONE;
      scrubbing <= 1'b0;
      scrub_cnt <= {IDX_BITS{1'b0}};
    end
    else if (scrubbing) begin
      // 后台逐项擦除 meta_ram[0..127]，末项写完后退出擦除态
      if (scrub_cnt == IDX_MAX) begin
        scrubbing <= 1'b0;
        scrub_cnt <= {IDX_BITS{1'b0}};
      end
      else begin
        scrub_cnt <= scrub_cnt + {{(IDX_BITS-1){1'b0}}, 1'b1};
      end
    end
    else if (flush_all) begin
      if (cur_epoch == EPOCH_MAX) begin
        // 第 255 次冲刷触发纪元回绕: 复位为 1 并启动 128 拍全表清零根除跨代伪命中
        cur_epoch <= EPOCH_ONE;
        scrubbing <= 1'b1;
        scrub_cnt <= {IDX_BITS{1'b0}};
      end
      else begin
        // 常规情况: O(1) 单拍纪元加 1，瞬间使所有旧纪元表项逻辑失效
        cur_epoch <= cur_epoch + EPOCH_ONE;
      end
    end
  end

  // --------------------------------------------------------------------------
  // 7) 分布式 LUTRAM 同步写块 (刻意拆出且不带异步复位!)
  //    【为什么这样写】Xilinx Artix-7 的分布式 RAM 原语 (RAM64M/RAMD64E) 不支持
  //    异步清零，必须放在无异步复位敏感列表的独立 always @(posedge clk) 中，才能
  //    被 Vivado 综合器 100% 稳定推断为 LUTRAM，而非数千个分立触发器 (FF)。
  // --------------------------------------------------------------------------
  always @(posedge clk) begin
    if (meta_we) begin
      meta_ram[meta_widx] <= meta_wdat;
    end
    if (!rst && btb_alloc) begin
      tgt_ram[uidx] <= upd_target[PC_TOP-1:2];
    end
  end

endmodule
