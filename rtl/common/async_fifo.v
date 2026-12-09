`timescale 1ns/1ps

// ============================================================================
// async_fifo.v — 纯 Verilog-2001 格雷码双时钟异步 FIFO (零厂商原语)
// ============================================================================
// 【模块定位】
//   全芯片核心跨时钟域 (CDC, Clock Domain Crossing) 数据缓冲基础构件，被多处关键通道复用:
//     - mig_ddr2_bridge : 100 MHz CPU <-> 75 MHz MIG 128-bit 读写命令/数据解耦
//     - vga_dma         :  75 MHz MIG ->  25 MHz VGA 128×128-bit 帧缓冲行 FIFO (2×RAMB36E1)
//     - cam_dma         : ~24 MHz PCLK -> 75 MHz MIG 128×130-bit 采集打包 FIFO (2×RAMB36E1)
//     - ov5640_capture  : ~24 MHz PCLK -> 100 MHz CPU 1024×16-bit 调试像素 FIFO (1×RAMB18E1)
//
// 【核心机制与设计指标】
//   1) N+1 位格雷码 (Gray Code) 指针跨时钟域传递:
//      - 深度 DEPTH = 2^ADDR_W，采用 (ADDR_W+1) 位指针，最高位 [ADDR_W] 作为回绕 (Wrap) 标志。
//      - 二进制计数器加 1 可能同时翻转多位 (如 4'b0111 -> 4'b1000 四位齐翻)；在异步时钟边沿采样时，
//        由于各位布线延迟不同 (CDC Skew)，目的域可能采到既非旧值也非新值的"伪造指针" (如 4'b1111)，
//        导致瞬间误判空/满或数据错乱！
//      - 格雷码相邻数值仅变化 1 bit (G = (B >> 1) ^ B)，即使采样边沿恰好落在跳变窗口引发亚稳态，
//        经 2-FF 同步器稳定后，该位要么保持旧值、要么落到新值——两种结果均合法，顶多使空/满标志
//        保守延迟 1~2 拍 (悲观空/满)，绝对不会出现"漏写覆盖"或"空读脏数"！
//   2) 2-FF ASYNC_REG 亚稳态同步链:
//      - rd_gray_sync1/2 与 wr_gray_sync1/2 均显式标注 (* ASYNC_REG = "TRUE" *)，指示 Vivado 将
//        两级触发器紧邻摆放在同一 Slice 中，最大化亚稳态恢复时间与 MTBF (平均无故障时间)。
//   3) 100% 块 RAM (BRAM) 推断:
//      - 存储体 mem 使用 (* ram_style = "block" *)，且将写/读分别放入无异步复位的独立
//        always @(posedge clk) 块中，严格符合 Xilinx 7-Series Simple Dual-Port BRAM 模板:
//        默认 1024×16-bit = 16 Kb -> 1×RAMB18E1；128×128/130-bit -> 2×RAMB36E1。
//
// 【时序与握手契约】
//   - 写端口 (wr_clk 域): wr_en=1 且 wr_full=0 时在 posedge wr_clk 写入 mem；
//     若 wr_en=1 且 wr_full=1，写入被静默屏蔽，同时组合输出 1 拍 wr_ovf_pulse=1 供上层告警。
//   - 读端口 (rd_clk 域，标准 1 拍同步读，非 FWFT):
//     rd_en=1 且 rd_empty=0 时在 posedge rd_clk 触发 BRAM 同步读，下一拍 rd_data 输出该字！
//     注意: 下游消费端 (如 vga_dma / cam_dma / ov5640_capture) 必须留出 1 拍等待 rd_data 就绪。
//   - 复位要求: 读写两侧复位 wr_rst / rd_rst 应分别在各自时钟域内完成同步释放 (Async-Assert,
//     Sync-Deassert)，且建议两侧同时复位以防一侧指针清零后另一侧尚未清零造成短暂伪满。
//
// 【双时钟格雷码指针交叉同步架构图】
//
//        wr_clk 写时钟域               |               rd_clk 读时钟域
//   ===================================|===================================
//   wr_en & !wr_full -> do_wr          |          do_rd <- rd_en & !rd_empty
//        |                             |                             |
//        v                             |                             v
//   [wr_bin] --(addr)--> +-------------+-------------+ <--(addr)-- [rd_bin]
//        |               |  Simple Dual-Port BRAM    |               |
//     +do_wr             |  mem[0 : 2^ADDR_W - 1]    |            +do_rd
//        v               | (独立无复位同步写/同步读)   |               v
//   wr_bin_next          +-------------+-------------+          rd_bin_next
//        |                             |                             |
//    Bin->Gray                         |                         Bin->Gray
//        v                             |                             v
//   [wr_gray] =====(CDC 格雷码)========+===> [wr_gray_sync1] -> [wr_gray_sync2]
//        |                             |       (ASYNC_REG)        (ASYNC_REG)
//        |                             |                             |
//        |                             |                             v
//        |                             |                  rd_gray == wr_gray_sync2
//        |                             |                       ==> rd_empty
//        v                             |
//   wr_gray == {~rd_gray_sync2[W:W-1], |
//                rd_gray_sync2[W-2:0]} |
//        ==> wr_full                   |
//        ^                             |
//        |                             |
//   [rd_gray_sync2] <- [rd_gray_sync1] <=====(CDC 格雷码)======= [rd_gray]
//     (ASYNC_REG)        (ASYNC_REG)   |
// ============================================================================

module async_fifo #(
  parameter DATA_W = 16,                // 单字数据位宽 (典型值: 16 / 128 / 130)
  parameter ADDR_W = 10                 // 地址位宽，深度 DEPTH = 2^ADDR_W (要求 ADDR_W >= 2)
)(
  // ---- 写时钟域端口 (例如 cam_pclk / mig_clk / sys_clk) ----
  input  wire              wr_clk,      // 写侧时钟 (上升沿有效)
  input  wire              wr_rst,      // 写侧异步高有效复位 (须在 wr_clk 域同步释放)
  input  wire              wr_en,       // 写使能 (高有效；满时写入被抑制并触发 wr_ovf_pulse)
  input  wire [DATA_W-1:0] wr_data,     // 写入数据
  output wire              wr_full,     // 写满标志 (高有效，组合比较当前 wr_gray 与同步后读指针)
  output wire [ADDR_W:0]    wr_level,   // 写侧保守水位 (wr_bin - rd_bin_sync，供流水 DMA 做信用防溢出)
  output wire              wr_ovf_pulse,// 溢出指示脉冲 (wr_en && wr_full，用于摄像头丢像素告警)

  // ---- 读时钟域端口 (例如 sys_clk / vga_clk / mig_clk) ----
  input  wire              rd_clk,      // 读侧时钟 (上升沿有效)
  input  wire              rd_rst,      // 读侧异步高有效复位 (须在 rd_clk 域同步释放)
  input  wire              rd_en,       // 读使能 (高有效；空时忽略；有效后下一拍 rd_data 就绪)
  output reg  [DATA_W-1:0] rd_data,     // 同步读出数据 (BRAM 输出寄存器，滞后 rd_en 1 拍)
  output wire              rd_empty     // 读空标志 (高有效，组合比较当前 rd_gray 与同步后写指针)
);

  // ==========================================================================
  // 1. 存储体与双时钟域指针/同步器寄存器定义
  // ==========================================================================
  localparam DEPTH = (1 << ADDR_W);

  // 强制综合工具映射为 Artix-7 Block RAM (RAMB18E1/RAMB36E1)，避免消耗大量分布式 LUTRAM/FF
  (* ram_style = "block" *) reg [DATA_W-1:0] mem [0:DEPTH-1];

  // 写时钟域指针 + 读指针格雷码 2-FF 同步链:
  //   - 指针宽度为 ADDR_W+1 (即 [ADDR_W:0]): 低 ADDR_W 位作 BRAM 物理地址，最高位作绕圈标志
  //   - rd_gray_sync1/2 将 rd_clk 域的 rd_gray 安全同步至 wr_clk 域以生成保守的 wr_full
  reg  [ADDR_W:0] wr_bin;
  reg  [ADDR_W:0] wr_gray;
  (* ASYNC_REG = "TRUE" *) reg [ADDR_W:0] rd_gray_sync1;
  (* ASYNC_REG = "TRUE" *) reg [ADDR_W:0] rd_gray_sync2;

  // 读时钟域指针 + 写指针格雷码 2-FF 同步链:
  //   - wr_gray_sync1/2 将 wr_clk 域的 wr_gray 安全同步至 rd_clk 域以生成保守的 rd_empty
  reg  [ADDR_W:0] rd_bin;
  reg  [ADDR_W:0] rd_gray;
  (* ASYNC_REG = "TRUE" *) reg [ADDR_W:0] wr_gray_sync1;
  (* ASYNC_REG = "TRUE" *) reg [ADDR_W:0] wr_gray_sync2;

  // ==========================================================================
  // 2. 有效读写门控、次态格雷码计算与精确空/满判据
  // ==========================================================================
  // 内部保护门控: 满时禁止覆盖旧数据，空时禁止指针越界推进
  wire do_wr = wr_en && !wr_full;
  wire do_rd = rd_en && !rd_empty;

  // 实时引出溢出脉冲 (wr_clk 域)，供摄像头等实时流外设翻转告警标志上报 CPU
  assign wr_ovf_pulse = wr_en && wr_full;

  // 次态二进制指针与格雷码转换: Gray = (Bin >> 1) ^ Bin
  // 在组合逻辑中提前算出次态格雷码并于时钟沿直接打入 wr_gray / rd_gray 寄存器，
  // 确保跨时钟域送出的永远是无毛刺的纯寄存器输出 (绝不将组合逻辑直接跨时钟域！)
  wire [ADDR_W:0] wr_bin_next  = wr_bin + {{ADDR_W{1'b0}}, do_wr};
  wire [ADDR_W:0] wr_gray_next = (wr_bin_next >> 1) ^ wr_bin_next;

  wire [ADDR_W:0] rd_bin_next  = rd_bin + {{ADDR_W{1'b0}}, do_rd};
  wire [ADDR_W:0] rd_gray_next = (rd_bin_next >> 1) ^ rd_bin_next;

  // 满/空判据数学推导 (以 ADDR_W=2, DEPTH=4 为例，指针 3 位 [2:0]):
  //   Bin : 000(0) 001(1) 010(2) 011(3) | 100(4) 101(5) 110(6) 111(7)
  //   Gray: 000    001    011    010    | 110    111    101    100
  //   观察"领先恰好一圈 (差值为 DEPTH=4)"的任意配对，例如 000 vs 100、001 vs 101、010 vs 110:
  //     - 000(G=000) 与 100(G=110): 最高两位 00 vs 11 相反，其余位 0 == 0 相等！
  //     - 001(G=001) 与 101(G=111): 最高两位 00 vs 11 相反，其余位 1 == 1 相等！
  //     - 010(G=011) 与 110(G=101): 最高两位 01 vs 10 相反，其余位 1 == 1 相等！
  //   原因: 二进制最高位翻转时，格雷码的次高位 G[W-1] = B[W] ^ B[W-1] 也必然同时取反，
  //   而低位 G[W-2:0] 对称不变。因此:
  //     - 满判据: 最高两位相反，其余各位相等 (说明写指针恰比读指针多跑完一整圈 DEPTH)
  //     - 空判据: 全部位完全相等 (说明读写指针位于同一圈的同一地址)
  //   注: 此处直接对已寄存的当前 wr_gray / rd_gray 做组合比较 (而非寄存次态 *_gray_next 判据)，
  //   好处是复位撤销瞬间立即呈现准确空/满状态且省去重复维护满/空寄存器的状态一致性风险。
  assign wr_full  = (wr_gray == {~rd_gray_sync2[ADDR_W:ADDR_W-1], rd_gray_sync2[ADDR_W-2:0]});
  assign rd_empty = (rd_gray == wr_gray_sync2);
  // 写侧保守占用水位 (wr_level):
  //   通过格雷码逆变换 bin[i] = ^(gray >> i) 将 2-FF 同步到写域的读指针还原为二进制 rd_bin_sync；
  //   由于同步存在 2 拍滞后，wr_level = wr_bin - rd_bin_sync 永远 >= 真实占用量 (最大为 DEPTH)，
  //   供多笔在途流水 DMA (如 8 深度 vga_dma) 用 (wr_level + in_flight < DEPTH) 实现严格零溢出信用流控。
  wire [ADDR_W:0] rd_bin_sync;
  genvar bit_index;
  generate
    for (bit_index = 0; bit_index <= ADDR_W; bit_index = bit_index + 1) begin: decode_read_pointer
      assign rd_bin_sync[bit_index] = ^(rd_gray_sync2 >> bit_index);
    end
  endgenerate
  assign wr_level = wr_bin - rd_bin_sync;

  // 仿真/比特流初始清零: 消除上电仿真初期未写先读时的 X 态传播 (Vivado 同时支持 BRAM 初始值综合)
  integer k;
  initial begin
    rd_data = {DATA_W{1'b0}};
    for (k = 0; k < DEPTH; k = k + 1) mem[k] = {DATA_W{1'b0}};
  end

  // ==========================================================================
  // 3. 独立无异步复位 BRAM 读写块 (严格满足 Vivado 简单双口 RAMB18/RAMB36 推断)
  // ==========================================================================
  // 为什么必须拆出独立且不带 posedge rst 的 always 块？
  //   Xilinx 7-Series 物理 BRAM 阵列没有"异步清零全部存储单元"的硬件连线；若将 mem 写入
  //   放进带 posedge wr_rst 的 always 块，综合器无法映射为 BRAM，会灾难性地回退成上万个
  //   触发器 (FF) 与多路选择器！拆成纯同步、无复位的单写块 + 单读块即可 100% 推断为真 BRAM。
  always @(posedge wr_clk) begin
    if (do_wr) mem[wr_bin[ADDR_W-1:0]] <= wr_data;
  end

  always @(posedge rd_clk) begin
    if (do_rd) rd_data <= mem[rd_bin[ADDR_W-1:0]];
  end

  // ==========================================================================
  // 4. 写时钟域指针推进与读格雷码 2-FF 同步
  // ==========================================================================
  // wr_bin 与 wr_gray 同拍更新；rd_gray 经两级触发器打拍入写域。
  // 由于同步存在 2 拍延迟，写侧看到的 rd_gray_sync2 可能略滞后于真实读进度，
  // 从而提前 1~2 拍拉高 wr_full ("假满"保守策略)，绝不会误放写入导致覆盖未读数据。
  always @(posedge wr_clk or posedge wr_rst) begin
    if (wr_rst) begin
      wr_bin        <= {(ADDR_W+1){1'b0}};
      wr_gray       <= {(ADDR_W+1){1'b0}};
      rd_gray_sync1 <= {(ADDR_W+1){1'b0}};
      rd_gray_sync2 <= {(ADDR_W+1){1'b0}};
    end
    else begin
      wr_bin        <= wr_bin_next;
      wr_gray       <= wr_gray_next;
      rd_gray_sync1 <= rd_gray;
      rd_gray_sync2 <= rd_gray_sync1;
    end
  end

  // ==========================================================================
  // 5. 读时钟域指针推进与写格雷码 2-FF 同步
  // ==========================================================================
  // 同理，读侧看到的 wr_gray_sync2 可能略滞后于真实写进度，导致延迟 1~2 拍撤销
  // rd_empty ("假空"保守策略)，保证读出 BRAM 数据时该地址早在 2+ 拍前就已稳定落入。
  always @(posedge rd_clk or posedge rd_rst) begin
    if (rd_rst) begin
      rd_bin        <= {(ADDR_W+1){1'b0}};
      rd_gray       <= {(ADDR_W+1){1'b0}};
      wr_gray_sync1 <= {(ADDR_W+1){1'b0}};
      wr_gray_sync2 <= {(ADDR_W+1){1'b0}};
    end
    else begin
      rd_bin        <= rd_bin_next;
      rd_gray       <= rd_gray_next;
      wr_gray_sync1 <= wr_gray;
      wr_gray_sync2 <= wr_gray_sync1;
    end
  end

endmodule
