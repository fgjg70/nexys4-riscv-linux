`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : load_store_unit.v — 访存单元 (字节通道 + 非对齐拆分 + L0D 快读 + RV32A)
// 所属层级 : rv32_cpu.v -> MEM/WB 访存段 -> u_lsu (纯 Verilog-2001/2005)
// ----------------------------------------------------------------------------
// 【模块定位与上下游连接】
//   - 上游 (EX/MEM 流水段): 接收访存控制与地址/写数据 (req_read/req_write/req_size/
//     req_unsigned/req_addr/req_wdata/req_needs_split) 及 RV32A 原子控制 (amo_en/
//     amo_lr/amo_sc/amo_newdata/res_clear)，以及 WB 异常撤销信号 req_cancel；
//   - 下游 (数据总线 / D-Cache): 输出精确对齐的字地址 dmem_addr、移位后的写数据与字节
//     写使能 (dmem_wdata/dmem_wstrb/dmem_we)、精确读使能 dmem_re (杜绝空拍误读 MMIO)，
//     以及 L0D 0 拍快读资格 dbus_l0_en；接收同步返回的 dmem_rdata、多拍停顿 dbus_stall、
//     以及 L0D 组合命中响应 (dbus_fast_hit/dbus_fast_rdata)；
//   - 返回 (MEM/WB 写回段): 输出 WB 组合对齐加载值 load_data、MEM 0 拍快读值 fast_load_data
//     与命中标志 fast_load_hit、流水线停顿 lsu_stall、多拍异常归属标志 lsu_mem_resp /
//     lsu_in_tail，以及供外部 u_amo_alu 使用的 amo_write_phase / amo_old_out / amo_sc_ok。
//
// 【核心微架构与 100 MHz 时序优化要点】
//   1) 四状态核心 FSM (S_IDLE / S_HEAD / S_TAIL / S_AMO):
//      - 普通对齐单字访存 : 始终停留在 S_IDLE，第 N 拍发请求、第 N+1 拍 WB 收数 (或 L0D 0 拍命中)；
//      - 跨字边界非对齐访存 (req_needs_split=1，如 LH/SH 在 off==3 或 LW/SW 在 off!=0):
//        拆为首字 (head_addr) 与尾字 (head_addr+4) 两次 32-bit 字访问，自动在 WB 段拼接；
//      - RV32A 原子访存 (amo_en=1): LR.W/AMO*.W 执行“读旧值->整拍算新值->写回”三拍原子序列，
//        SC.W 专享“免读相直入写相”快路优化，预约失败时零总线访问且缩短 2 拍延迟！
//   2) Round 3 尾字地址预寄存与 EX 拆分预判 (消灭 2.4 ns CARRY4 关键路径):
//      - req_needs_split 在 EX 级仅用 2-bit (ex_rs1[1:0]+imm[1:0]) 提前寄存，斩断
//        alu_out_reg -> needs_split -> lsu_stall -> trap_req 关键路径；
//      - 拆分尾字地址 tail_addr = head_addr + 4 在 S_IDLE->S_HEAD 边沿预寄存进 amo_addr_r
//        (因 S_AMO 与 S_HEAD/S_TAIL 严格互斥，硬件复用零额外 FF)，dmem_addr 退化为纯 2:1 MUX！
//   3) L0D 0 拍异步快读路径 (消除单字 Load-Use 停顿):
//      - 仅对处于 S_IDLE 的单字不跨边界普通 Load 且无 cancel 时置高 dbus_l0_en；
//      - 送入 dcache 并行门控 l0_ctrl_ok，使返回的 dbus_fast_hit 零额外 LUT 直通为 fast_load_hit；
//      - 命中时在 MEM 拍即完成移位与扩展输出 fast_load_data，经 mem_wb_load_data 寄存供次拍前递！
//   4) 完整 RV32A LR.W / SC.W 预约协议与 WB 写回隔离锁存 (amo_wb_r):
//      - 单字粒度预约寄存器 (res_valid + res_addr[29:0])；
//      - 预约失效全覆盖：同字地址普通 Store、同字地址 AMO*.W、任意 SC.W 消耗、以及来自
//        Trap / MRET / SRET / SFENCE.VMA / 写 satp 的 res_clear (即使处于 dbus_stall 冻结期!)；
//      - 仅在 AMO 离开 MEM 进 WB 那一拍 (S_AMO && amo_phase) 将写回值锁入 amo_wb_r，彻底隔离
//        背靠背 LR.W -> SC.W 时后一条改写 amo_old/sc_ok_r 对前一条 WB 写回值的破坏！
//
// 【ASCII 4 状态 FSM 流转图与总线条目契约】
//
//                          req_cancel (任意状态立即复位回 S_IDLE 并撤销预约)
//         ┌───────────────────────────────────────────────────────────────────────┐
//         ▼                                                                       │
//   +-----------+  普通对齐单字 Load/Store (needs_split=0, amo_en=0)              │
//   |  S_IDLE   |◄──┐ (dmem_addr=head_addr, lsu_fsm_stall=0, L0D 快读使能)        │
//   +-----------+───┘                                                             │
//     │      │                                                                    │
//     │      │ needs_split=1 (发首字 head_addr, 预寄存 amo_addr_r<=head_addr+4)   │
//     │      ▼                                                                    │
//     │  +-----------+  !dbus_stall (锁存首字 head_word_r<=dmem_rdata,            │
//     │  |  S_HEAD   |   同时发尾字 amo_addr_r, lsu_mem_resp=1 捕首字故障)        │
//     │  +-----------+                                                            │
//     │        │ !dbus_stall                                                      │
//     │        ▼                                                                  │
//     │  +-----------+  !dbus_stall (收尾字响应, lsu_mem_resp=1 & lsu_in_tail=1   │
//     │  |  S_TAIL   |   捕尾字故障 tval=head+4, dmem_re/we=0, lsu_fsm_stall=0    │
//     │  +-----------+   放行进 WB, dmem_addr 维持尾字使 dmem_rdata 在 WB 有效)───┼─► S_IDLE
//     │                                                                           │
//     │ amo_en=1:                                                                 │
//     │   * LR.W / AMO*.W: 发读请求 dmem_re=1, amo_wait<=1, amo_phase<=0          │
//     │   * SC.W (免读相): 不发读请求, 判 sc_ok_r & 清 res_valid, amo_phase<=1    │
//     ▼                                                                           │
//   +-----------+                                                                 │
//   |   S_AMO   |──► 拍 1 (amo_wait=1) : 锁存 amo_old<=dmem_rdata (lsu_mem_resp=1)│
//   | (子相控)  |──► 拍 2 (wait=0,ph=0): 留整拍给外部 u_amo_alu 算 amo_newdata    │
//   +-----------+──► 拍 3 (amo_phase=1): 发写(LR/失败SC 屏蔽), 锁 amo_wb_r 放行 ──┘
//                                        (lsu_fsm_stall=0 -> 次拍回 S_IDLE)
//
//   注: 任何时候 dbus_stall=1 均冻结 FSM 与所有数据寄存器，仅保持响应 res_clear 清除预约！
// ============================================================================

module load_store_unit (
  // ---- 全局时钟与异步复位 ----
  input  wire        clk,                    // CPU 主时钟 (100 MHz 上升沿)
  input  wire        rst,                    // 异步高有效全局复位

  // ---- 上游 EX/MEM 访存请求接口 ----
  input  wire        req_read,               // 普通 Load 读请求 (来自 ex_mem_ctrl)
  input  wire        req_write,              // 普通 Store 写请求 (来自 ex_mem_ctrl)
  input  wire [1:0]  req_size,               // 访存宽度: MEM_BYTE(0) / MEM_HALF(1) / MEM_WORD(2)
  input  wire        req_unsigned,           // 1 = LBU/LHU 无符号零扩展; 0 = LB/LH 有符号扩展
  input  wire [31:0] req_addr,               // 访存字节有效地址 (可非对齐，AMO 已在 EX 检 4B 对齐)
  input  wire [31:0] req_wdata,              // Store 待写数据 (原寄存器 rs2 值，低位对齐)
  input  wire        req_cancel,             // 总线异常取消信号 (any_bus_fault: 屏蔽本拍请求并复位 FSM)
  input  wire        ex_hold,                // EX 级多拍停顿 (md_busy: 冻结 EX/MEM 时屏蔽 S_IDLE 重复发射总线/MMIO 请求)
  input  wire        req_needs_split,        // EX 级预寄存的跨字边界拆分标志 (免 MEM 级组合判断)

  // ---- RV32A 原子指令控制与结果输入 ----
  input  wire        amo_en,                 // 1 = 当前 MEM 指令为 RV32A (LR.W / SC.W / AMO*.W)
  input  wire [31:0] amo_newdata,            // 写相待写回内存的新值 (来自外部 u_amo_alu 或 SC 的 rs2)
  input  wire        amo_lr,                 // 1 = LR.W (读旧值并建立单字预约，屏蔽写相总线写)
  input  wire        amo_sc,                 // 1 = SC.W (免读相直入写相，成功写内存返 0，失败零流量返 1)
  input  wire        res_clear,              // 预约强制清除 (Trap / MRET / SRET / SFENCE.VMA / 写 satp)

  // ---- 下游数据总线 / D-Cache 同步接口 (N 拍送请求, N+1 拍出数据或拉高 dbus_stall) ----
  output wire [31:0] dmem_addr,              // 4 字节对齐字地址 (低 2 位恒 2'b00)
  output wire [31:0] dmem_wdata,             // 按字节通道移位对齐后的 32-bit 写数据
  output wire [3:0]  dmem_wstrb,             // 4-bit 字节写使能掩码 (每个 bit 对应 1 个字节通道)
  output wire        dmem_we,                // 精确写使能 (屏蔽 req_cancel / LR.W / 失败 SC.W / S_TAIL)
  output wire        dmem_re,                // 精确读使能 (仅实际读拍拉高，防空周期误触发只读清零 MMIO)
  input  wire [31:0] dmem_rdata,             // 同步返回的 32-bit 读数据字
  input  wire        dbus_stall,             // 下游 D-Cache 缺失 / DDR2 / 慢速外设多拍等待停顿

  // ---- L0 D-Cache 0 拍异步快读口 (MEM 拍命中直接完成字节提取 -> mem_wb_load_data) ----
  output wire        dbus_l0_en,             // L0D 快读资格使能 (单字不拆分非 AMO 普通 Load)
  input  wire        dbus_fast_hit,          // L0D 组合命中反馈 (dcache 内已与 dbus_l0_en 门控)
  input  wire [31:0] dbus_fast_rdata,        // L0D 0 拍异步读出的 32-bit 对齐字

  // ---- 上游流水线写回、停顿与 AMO 状态反馈 ----
  output reg  [31:0] load_data,              // WB 段对齐并符号/零扩展后的最终 Load / AMO 写回值
  output wire        fast_load_hit,          // L0D 快读命中指示 (直通 dbus_fast_hit，零额外 LUT)
  output reg  [31:0] fast_load_data,         // MEM 拍即完成字节提取与扩展的 0 拍快读数据
  output wire        lsu_stall,              // 总访存停顿 (= lsu_fsm_stall || dbus_stall)
  output wire        lsu_mem_resp,           // 1 = 本拍总线响应仍归属 MEM 段指令 (多拍拆分/AMO 读相故障捕获)
  output wire        lsu_in_tail,            // 1 = 处于 S_TAIL (指示 rv32_cpu 将尾字异常 tval 设为 head+4)
  output wire        amo_write_phase,        // 1 = 处于 S_AMO 写相 (选通外部 u_amo_alu/SC 新值输出)
  output wire [31:0] amo_old_out,            // 锁存的原子读出旧值 (送外部 u_amo_alu 运算新值)
  output wire        amo_sc_ok,              // 锁存的 SC.W 预约校验结果 (1=成功, 0=失败)
  output wire [31:0] amo_wb_out              // 锁存的 AMO 写回值观测输出
);

  // --------------------------------------------------------------------------
  // 1) 状态机编码与内部状态/锁存寄存器
  // --------------------------------------------------------------------------
  localparam [1:0] S_IDLE = 2'd0,            // 空闲 / 单拍对齐访存 / 多拍事务发起拍
                   S_HEAD = 2'd1,            // 非对齐拆分: 接收首字响应，同拍发起尾字请求
                   S_TAIL = 2'd2,            // 非对齐拆分: 接收尾字响应与故障校验，放行指令进 WB
                   S_AMO  = 2'd3;            // RV32A 原子序列 (读等 -> 算新值 -> 写回)

  reg [1:0]  state;                          // 4 状态主 FSM 寄存器
  reg        amo_phase;                      // S_AMO 子相标志: 0=读/算相, 1=写相 (放行拍)
  reg        amo_wait;                       // S_AMO 读等标志: 1=本拍正等待同步总线返回 amo_old
  reg        amo_active;                     // 1=AMO 事务在途 (用于生成 amo_write_phase)
  reg [31:0] amo_old;                        // 锁存 AMO/LR 读相返回的 32-bit 内存旧值
  reg [31:0] amo_wb_r;                       // 锁存离开 MEM 进入 WB 的 AMO 写回值，彻底隔离背靠背 LR->SC
  reg [31:0] amo_addr_r;                     // 复用寄存地址: S_AMO 存对齐原址; S_HEAD/S_TAIL 存尾字 head_addr+4
  reg        amo_mode_r;                     // WB 段数据源选择: 1=取 amo_wb_r (AMO/LR/SC); 0=取 dmem_rdata

  // LR.W / SC.W 单字粒度预约寄存器 (RISC-V RV32A 单核保留集)
  reg        res_valid;                      // 1 = 当前存在有效 LR.W 预约
  reg [29:0] res_addr;                       // 预约的 32-bit 字地址 (addr[31:2])
  reg        sc_ok_r;                        // 锁存本次 SC.W 是否命中有效预约 (1=成功写内存返回0)

  // WB 段非对齐加载拼接与字节扩展元数据 (在指令离开 MEM 进入 WB 那一拍同步锁存)
  reg [31:0] head_word_r;                    // 拆分 Load 在 S_HEAD 拍捕回的首字 32-bit 数据
  reg [1:0]  off_wb;                         // 进入 WB 的原始字节偏移 req_addr[1:0]
  reg [1:0]  size_wb;                        // 进入 WB 的访存宽度 (MEM_BYTE/HALF/WORD)
  reg        uns_wb;                         // 进入 WB 的无符号扩展标志
  reg        split_wb;                       // 进入 WB 的跨字拆分标志 (1=拼接 {tail, head_word_r})

  // --------------------------------------------------------------------------
  // 2) 地址对齐与尾字预寄存复用 (Round 3 核心时序优化)
  //    - head_addr 屏蔽低 2 位得 4 字节对齐首字地址；
  //    - 当处于 S_HEAD / S_TAIL 时，amo_addr_r 已在 S_IDLE->S_HEAD 边沿寄存了 head_addr+4；
  //    - 当处于 S_AMO 时，amo_addr_r 已在 S_IDLE->S_AMO 边沿寄存了 head_addr；
  //    - 因非对齐拆分与 AMO 严格互斥，dmem_addr 只需一级 2:1 MUX，彻底移除总线地址上的 32 位加法器!
  // --------------------------------------------------------------------------
  wire [1:0]  off         = req_addr[1:0];
  wire [31:0] size_bytes  = (req_size == `MEM_BYTE) ? 32'd1 :
                            (req_size == `MEM_HALF) ? 32'd2 : 32'd4;
  // 预寄存自 EX 段，消除 MEM 段 alu_out_reg[1] -> needs_split -> lsu_stall -> trap_req 关键路径
  wire        needs_split = req_needs_split;

  wire [31:0] head_addr = {req_addr[31:2], 2'b00};
  // Round 3 时序优化: 拆分尾字地址 tail_addr (head_addr+4) 在 S_IDLE->S_HEAD 边沿寄存入 amo_addr_r
  // (S_AMO 与 S_HEAD/S_TAIL 严格互斥), 彻底消除 dmem_addr 路径上的 32 位 CARRY4 加法器 (~2.4 ns)!
  assign dmem_addr = (state == S_IDLE) ? head_addr : amo_addr_r;

  // --------------------------------------------------------------------------
  // 3) Store 字节通道移位与双字写使能掩码生成
  //    示例: SH (size_bytes=2 -> size_mask=8'b0000_0011) 写到 off=3 (跨字边界!):
  //      - store_shifted = {32'b0, req_wdata} << 24:
  //          低 32 位 [31:0]  把 req_wdata[7:0]  放到字节 3 (首字最高字节)
  //          高 32 位 [63:32] 把 req_wdata[15:8] 放到字节 0 (尾字最低字节)
  //      - strobe8 = 8'b0000_0011 << 3 = 8'b0001_1000:
  //          head_strb = 4'b1000 (首字仅写 byte3), tail_strb = 4'b0001 (尾字仅写 byte0)
  // --------------------------------------------------------------------------
  wire [63:0] store_shifted = {32'b0, req_wdata} << {off, 3'b000};
  wire [7:0]  size_mask     = (8'd1 << size_bytes[3:0]) - 8'd1;
  wire [7:0]  strobe8       = size_mask << off;
  wire [3:0]  head_strb     = strobe8[3:0];
  wire [3:0]  tail_strb     = strobe8[7:4];

  // --------------------------------------------------------------------------
  // 4) 下游数据总线驱动控制 (dmem_wdata / dmem_wstrb / dmem_we / dmem_re)
  //    - amo_no_write: LR.W 永不写内存；预约失败的 SC.W (!sc_ok_r) 屏蔽总线写 (零总线流量!)；
  //    - S_TAIL 拍绝不再发 dmem_we 或 dmem_re，防止重复提交尾字事务或误触发有副作用的 MMIO；
  //    - SC.W 在 S_IDLE 拍由 (amo_en && !amo_sc) 屏蔽 dmem_re，直接跳过无意义的读相!
  //    - req_cancel 最高优先屏蔽一切总线读写，防止 WB 已有异常时让年轻指令产生外部副作用。
  // --------------------------------------------------------------------------
  wire amo_wr       = amo_active & amo_phase;
  wire amo_no_write = amo_lr || (amo_sc && !sc_ok_r);

  // 关键保护 (ex_hold): 当 EX 级多拍指令 (mul/div) 冻结 EX/MEM (hold_mem=1) 时，
  // 严禁在 S_IDLE 提前向 D-Cache/MMIO 发射总线请求，杜绝 EX/MEM 停顿期间同一条
  // MMIO 写/读被重复执行多次或丢弃 dbus_fault!
  wire req_block = req_cancel || ex_hold;

  assign dmem_wdata = (state == S_AMO)  ? amo_newdata
                    : (state == S_IDLE) ? store_shifted[31:0]
                                        : store_shifted[63:32];
  assign dmem_wstrb = req_block ? 4'b0000
                    : (state == S_AMO) ? ((amo_wr && !amo_no_write) ? 4'b1111 : 4'b0000)
                    : (req_write && (state != S_TAIL))
                      ? ((state == S_IDLE) ? head_strb : tail_strb) : 4'b0000;
  assign dmem_we    = !req_block && (
                        (state == S_AMO) ? (amo_wr && !amo_no_write)
                                         : (req_write && (state != S_TAIL))
                      );
  assign dmem_re    = !req_block && (
                        (state == S_IDLE) ? (req_read || (amo_en && !amo_sc))
                      : (state == S_HEAD) ? req_read
                      :                     1'b0
                      );

  // --------------------------------------------------------------------------
  // 5) 流水线停顿、异常归属指示与外部观测输出
  //    - lsu_fsm_stall=1 的三种情形 (均需把当前指令留在 MEM 级，不放行到 WB):
  //        1) S_IDLE 遇到非对齐拆分或任意 AMO (尚需后续拍)；
  //        2) S_HEAD (正在收首字并刚发出尾字请求，尚需在 S_TAIL 等待尾字响应)；
  //        3) S_AMO 的读等拍与 ALU 计算拍 (amo_wait || !amo_phase)；
  //      反之，普通对齐访存的 S_IDLE、拆分的 S_TAIL、AMO 的写相 (amo_phase=1) 均为放行拍
  //      (lsu_fsm_stall=0)，只要 !dbus_stall 即于时钟沿推进至 WB 段!
  //    - lsu_mem_resp=1 精准标出“本拍总线返回的响应属于 MEM 指令而非 WB 指令”的三类场景：
  //      S_HEAD (首字响应)、S_TAIL (尾字响应)、S_AMO && amo_wait (AMO 读相响应)，供
  //      rv32_cpu.v 准确触发 mem_fault 并避免误伤 WB 段更老指令。
  // --------------------------------------------------------------------------
  wire lsu_fsm_stall = (state == S_HEAD) ||
                       ((state == S_IDLE) && (needs_split || amo_en)) ||
                       ((state == S_AMO) && (amo_wait || !amo_phase));

  assign lsu_stall       = lsu_fsm_stall || dbus_stall;
  // 多拍事务的中间响应拍仍归属 MEM 段指令，用于捕获拆分访存与 AMO 读相总线故障
  assign lsu_mem_resp    = (state == S_HEAD) || (state == S_TAIL) || ((state == S_AMO) && amo_wait);
  assign lsu_in_tail     = (state == S_TAIL);
  assign amo_write_phase = amo_wr;
  assign amo_old_out     = amo_old;
  assign amo_sc_ok       = sc_ok_r;
  assign amo_wb_out      = amo_wb_r;

  // --------------------------------------------------------------------------
  // 6) WB 段 Load / AMO 数据拼接与字节提取 (纯组合逻辑)
  //    - 若前一条离开 MEM 的是 AMO/LR/SC (amo_mode_r=1)，直接选通隔离锁存的 amo_wb_r
  //      (不受当前 MEM 段新指令总线数据或背靠背 SC.W 改写 amo_old 的任何干扰!)；
  //    - 拆分 Load (split_wb=1) 将本拍 dmem_rdata (尾字) 与 head_word_r (首字) 拼为 64-bit
  //      小端窗口 s0 = {tail_word, head_word_r}；
  //    - 【为什么手写 4:1 直选 wr_off0..3】比 s0 >> {off_wb, 3'b000} 避免综合出多余的 64 位
  //      桶形移位器，仅消耗 1 级 LUT6 即可提取对齐的 32-bit 原始字 load_raw，再做字节/半字扩展。
  // --------------------------------------------------------------------------
`ifndef A_DIS
  wire [31:0] rdata_eff = amo_mode_r ? amo_wb_r : dmem_rdata;
`else
  wire [31:0] rdata_eff = dmem_rdata;
`endif

  wire [63:0] s0       = split_wb ? {rdata_eff, head_word_r} : {32'b0, rdata_eff};
  wire [31:0] wr_off0  = s0[31:0];
  wire [31:0] wr_off1  = {s0[39:32], s0[31:8]};
  wire [31:0] wr_off2  = {s0[47:40], s0[39:16]};
  wire [31:0] wr_off3  = {s0[55:48], s0[47:24]};
  wire [31:0] load_raw = (off_wb == 2'd0) ? wr_off0
                       : (off_wb == 2'd1) ? wr_off1
                       : (off_wb == 2'd2) ? wr_off2
                                          : wr_off3;

  always @(*) begin
    case (size_wb)
      `MEM_BYTE: load_data = uns_wb ? {24'b0, load_raw[7:0]}
                                    : {{24{load_raw[7]}}, load_raw[7:0]};
      `MEM_HALF: load_data = uns_wb ? {16'b0, load_raw[15:0]}
                                    : {{16{load_raw[15]}}, load_raw[15:0]};
      default:   load_data = load_raw;
    endcase
  end

  // --------------------------------------------------------------------------
  // 7) MEM 拍 L0D 0 拍异步快读资格与即时字节提取
  //    - 仅限处于 S_IDLE、不跨字边界 (!needs_split)、非写/非 AMO/非取消的普通单字 Load；
  //    - dbus_l0_en 送入 dcache 与地址命中信号并行相与生成 dbus_fast_hit，因此本模块直接
  //      透传 fast_load_hit = dbus_fast_hit，不增加关键路径上的任何 LUT 级数；
  //    - 当命中时，用当前 MEM 拍的 off / req_size / req_unsigned 即时提取出 fast_load_data，
  //      时钟沿打入 mem_wb_load_data 寄存器，次拍直接参与 EX 前递 -> 实现 0 拍 Load-Use!
  // --------------------------------------------------------------------------
  assign dbus_l0_en    = (state == S_IDLE) && req_read && !req_write &&
                         !needs_split && !amo_en && !req_block;
  assign fast_load_hit = dbus_fast_hit;

  wire [31:0] fast_raw = (off == 2'd0) ? dbus_fast_rdata :
                         (off == 2'd1) ? {8'd0,  dbus_fast_rdata[31:8]} :
                         (off == 2'd2) ? {16'd0, dbus_fast_rdata[31:16]} :
                                         {24'd0, dbus_fast_rdata[31:24]};

  always @(*) begin
    case (req_size)
      `MEM_BYTE: fast_load_data = req_unsigned ? {24'b0, fast_raw[7:0]}
                                               : {{24{fast_raw[7]}}, fast_raw[7:0]};
      `MEM_HALF: fast_load_data = req_unsigned ? {16'b0, fast_raw[15:0]}
                                               : {{16{fast_raw[15]}}, fast_raw[15:0]};
      default:   fast_load_data = fast_raw;
    endcase
  end

  // --------------------------------------------------------------------------
  // 8) 主时序逻辑: 4 状态 FSM + 尾字地址预寄存 + RV32A 预约管理 + WB 元数据锁存
  //    分支优先级: rst > req_cancel > !dbus_stall (正常步进) > dbus_stall (冻结但仍响应 res_clear)
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      state       <= S_IDLE;
      amo_active  <= 1'b0;
      amo_wait    <= 1'b0;
      amo_phase   <= 1'b0;
      amo_old     <= 32'd0;
      amo_wb_r    <= 32'd0;
      amo_addr_r  <= 32'd0;
      amo_mode_r  <= 1'b0;
      res_valid   <= 1'b0;
      res_addr    <= 30'd0;
      sc_ok_r     <= 1'b0;
      head_word_r <= 32'd0;
      off_wb      <= 2'd0;
      size_wb     <= `MEM_WORD;
      uns_wb      <= 1'b0;
      split_wb    <= 1'b0;
    end
    else if (req_cancel) begin
      // 更老指令在 WB 段发生总线/缺页异常 (any_bus_fault):
      //   立刻终止在途多拍 FSM 并撤销 LR/SC 预约，防止异常现场残留中间状态
      state      <= S_IDLE;
      amo_active <= 1'b0;
      amo_wait   <= 1'b0;
      amo_phase  <= 1'b0;
      amo_mode_r <= 1'b0;
      res_valid  <= 1'b0;
    end
    else if (!dbus_stall && !ex_hold) begin
      // ---- (a) 4 状态 FSM 转移 (仅在无总线停顿且无 EX 乘除法冻结时推进) ----
      case (state)
        S_IDLE:  if (amo_en)           state <= S_AMO;
                 else if (needs_split) state <= S_HEAD;
        S_HEAD:  state <= S_TAIL;
        S_AMO:   state <= amo_phase ? S_IDLE : S_AMO;
        default: state <= S_IDLE;            // S_TAIL 完成尾字响应后无条件回归 S_IDLE
      endcase

      // ---- (b) RV32A 启动/子相推进、尾字地址预寄存与 LR/SC 预约状态维护 ----
      if ((state == S_IDLE) && amo_en) begin
        // [S_IDLE -> S_AMO] 启动原子指令: 锁存对齐字地址并按指令类型配置子相
        amo_active <= 1'b1;
        // SC.W 免读相直入写相 (不发冗余读事务，失败时零总线访问且缩短 2 拍延迟)
        amo_wait   <= amo_sc ? 1'b0 : 1'b1;
        amo_phase  <= amo_sc ? 1'b1 : 1'b0;
        amo_addr_r <= head_addr;
        if (res_clear) begin
          // 与 Trap/xRET/SFENCE/写satp 同拍: 优先强制清除预约并判定 SC 失败
          res_valid <= 1'b0;
          if (amo_sc) sc_ok_r <= 1'b0;
        end
        else if (amo_lr) begin
          // LR.W: 建立单字粒度预约集合 (保存对齐字地址 [31:2])
          res_valid <= 1'b1;
          res_addr  <= head_addr[31:2];
        end
        else if (amo_sc) begin
          // SC.W: 校验预约命中并按规范无条件消耗预约 (无论成功失败均清除 res_valid)
          sc_ok_r   <= res_valid && (res_addr == head_addr[31:2]);
          res_valid <= 1'b0;
        end
        else if (head_addr[31:2] == res_addr) begin
          // 同字地址 AMO*.W 原子改写必须使既有 LR.W 预约失效
          res_valid <= 1'b0;
        end
      end
      else begin
        // 非 AMO 启动拍:
        if ((state == S_IDLE) && needs_split) begin
          // [S_IDLE -> S_HEAD] 预计算并寄存尾字地址 (head_addr+4) 到 amo_addr_r，
          // 下拍 S_HEAD 与 S_TAIL 直接从寄存器输出 dmem_addr，零组合加法器延迟!
          amo_addr_r <= head_addr + 32'd4;
        end
        // Trap/MRET/SRET/SFENCE/写SATP 或普通 Store 写入同字地址时立即清除 LR/SC 预约
        if (res_clear || (req_write && !amo_en && dmem_we && (dmem_addr[31:2] == res_addr))) begin
          res_valid <= 1'b0;
        end
        if (state == S_AMO) begin
          // S_AMO 子相顺序推进: (wait=1,phase=0) -> (wait=0,phase=0) -> (wait=0,phase=1) -> 结束
          if (amo_wait)        amo_wait   <= 1'b0;
          else if (!amo_phase) amo_phase  <= 1'b1;
          else begin
            amo_active <= 1'b0;
            amo_phase  <= 1'b0;
          end
        end
      end

      // ---- (c) 中间读数据捕获 ----
      if (state == S_HEAD)              head_word_r <= dmem_rdata; // 捕获非对齐拆分首字
      if ((state == S_AMO) && amo_wait) amo_old     <= dmem_rdata; // 捕获 LR.W/AMO*.W 旧值

      // ---- (d) 指令离开 MEM 进入 WB 时的写回元数据与 AMO 结果隔离锁存 ----
      // 仅在 AMO 真正离开 MEM 进入 WB 那一拍 (S_AMO && amo_phase) 锁存 WB 写回值，
      // 防止背靠背 LR.W -> SC.W 时后一条进入 MEM 破坏前一条在 WB 的读数 (SC 成功返 0 / 失败返 1)。
      if ((state == S_AMO) && amo_phase) begin
        off_wb     <= 2'd0;
        size_wb    <= `MEM_WORD;
        uns_wb     <= 1'b0;
        split_wb   <= 1'b0;
        amo_mode_r <= 1'b1;
        amo_wb_r   <= amo_sc ? {31'b0, ~sc_ok_r} : amo_old;
      end
      else if (!lsu_fsm_stall) begin
        // 普通对齐访存 (S_IDLE) 或拆分尾拍 (S_TAIL) 离开 MEM 进入 WB:
        //   清除 amo_mode_r 使 WB 选择 dmem_rdata，并锁存字节偏移/宽度/符号/拆分标志
        amo_mode_r <= 1'b0;
        if (req_read || req_write) begin
          off_wb   <= off;
          size_wb  <= req_size;
          uns_wb   <= req_unsigned;
          split_wb <= needs_split;
        end
      end
    end
    else begin
      // dbus_stall 冻结期: 严禁推进 FSM 或覆盖寄存器，但仍必须响应 Trap/xRET 清除 LR/SC 预约!
      if (res_clear) res_valid <= 1'b0;
    end
  end

endmodule
