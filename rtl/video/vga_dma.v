`timescale 1ns/1ps

// ============================================================================
// vga_dma.v — 75 MHz MIG 128-bit -> 40 MHz SVGA RGB565 帧缓冲 Read DMA (纯 Verilog-2001)
// ============================================================================
// 【模块定位】
//   连接 DDR2 内存子系统与 SVGA 显示前端的独立读 DMA 引擎，完全旁路 100 MHz CPU 主总线:
//     - 上游数据源: mig_ddr2_bridge.v 的 dma_rd_* 端口 (75 MHz MIG ui_clk 域，128-bit/突发)
//     - 下游消费端: vga_ctrl.v 的 px_* 像素流端口 (40 MHz vga_clk 域，16-bit RGB565/拍)
//     - 控制面输入: 来自 vga_ctrl.v 的准静态控制信号 (dma_en_sys, fb_base_sys)
//     - 完美兼容 Linux 主线 simple-framebuffer (format = "r5g6b5", 800×600 = 960 KB)。
//
// 【数据流与流水线架构图】
//
//   mig_clk (75 MHz, 128-bit = 8px/突发)          |        vga_clk (40 MHz, 16-bit = 1px/拍)
//  ===============================================|================================================
//  [mig_ddr2_bridge]                              |
//    dma_rd_req/addr <--- [D_IDLE / D_RUN FSM]    |
//    dma_rd_gnt      --->  in_flight (最多8笔流水) |
//    dma_rd_valid    -+    cur_line++ (16B/行)    |
//    dma_rd_data[127:0]    bursts_left (60000->0) |
//                     |                           |
//                     v                           |
//           +---------+---------------------------+----------+
//           |       u_px_fifo (async_fifo 256×128-bit)       |
//           |  容量 = 4 KB = 2,048 像素 = 2.56 条 800px 扫描行|
//           |  推断资源 = 4×RAMB36E1 (零厂商原语，1拍同步读)   |
//           +-------------------------+----------------------+
//                                     | fifo_rd_data[127:0] (小端: pix0=[15:0]..pix7=[127:112])
//                                     v
//                        [px_buf[127:0] 8像素移位解包器]
//                          - 每拍右移 16-bit 输出 px_buf[15:0] -> px_rgb565
//                          - px_idx==6 提前 1 拍发 fifo_rd_en (隐藏 BRAM 1 拍读延迟!)
//                          - px_idx==7 结束时无缝载入下一组 8 像素 -> 0 气泡连续输出
//                                     |
//                                     v
//                          vga_ctrl (RGB565 -> RGB444 -> VGA Pin)
//
//   控制与同步闭环:
//     vga_clk VBLANK 行601 (px_x==0) --(frame_start_tgl 3-FF)--> mig_clk fs_pulse
//        -> 原子锁存 fb_base_sys[26:4] (无撕裂翻页!) + 在剩余 27 行 VBLANK (~0.71 ms) 预填满 FIFO!
//     vga_clk 欠载告警 (fifo_rd_empty) --(underrun_tgl 翻转)--> vga_ctrl STAT[1] (W1C)
//
// 【核心设计指标与时序契约】
//   1) 带宽冗余: 800×600@60Hz RGB565 有效行峰值带宽 = 40 MHz × 2 B = 80 MB/s (平均 ~57.6 MB/s)，
//      75 MHz MIG 128-bit 峰值理论带宽 = 1,200 MB/s；配合 8 深度流水读，彻底消除高延迟欠载。
//   2) 帧同步、VBLANK 清空与无撕裂原子翻页 (Zero-Tearing Page Flip):
//      - 行 V_ACTIVE (600) 整行: 清空 FIFO 中可能残留的任何陈旧字 (<=256 拍)，杜绝开关错位；
//      - 行 V_ACTIVE+1 (601), x=0: 翻转 frame_start_tgl -> MIG 侧仅在此刻锁存一次 fb_base_sys[26:4]，
//        随后在剩余 27 行 VBLANK 内将 2,048 像素 FIFO 预填满！
//   3) 精确 0 气泡首组预读与末组保护:
//      - 行 V_TOTAL-1 (627), x=H_TOTAL-3 (1053): 触发首组 BRAM 读；下拍 (0,0) 像素 0 稳定输出；
//      - 末组像素 (y=599, x>=792) 拉高 last_group 抑制多余预取，全帧精确消耗
//        (800×600)/8 = 60,000 次 128-bit 突发，不多读 1 字、不欠读 1 字。
// ============================================================================

module vga_dma #(
  parameter [10:0] H_ACTIVE    = 11'd800, // 有效显示水平像素数 (须为 8 的整数倍)
  parameter [10:0] V_ACTIVE    = 11'd600, // 有效显示垂直行数
  parameter [10:0] H_TOTAL     = 11'd1056,// 单行总像素时钟数 (含消隐)
  parameter [10:0] V_TOTAL     = 11'd628, // 单帧总扫描行数 (含消隐)
  parameter        FIFO_ADDR_W = 8        // 异步 FIFO 地址位宽: 深度 2^8 = 256 × 128-bit = 2,048 像素
)(
  // ---- 来自 vga_ctrl 的准静态控制输入 (sys_clk 域) ----
  input  wire         dma_en_sys,        // DMA 总使能 (vga_ctrl.reg_en && reg_mode)
  input  wire [31:0]  fb_base_sys,       // 帧缓冲 DDR2 字节基址 (16 字节对齐，VBLANK 原子锁存)

  // ---- 75 MHz MIG 侧读 DMA 接口 (对接 mig_ddr2_bridge dma_rd_*) ----
  input  wire         mig_clk,           // MIG 用户界面时钟 ui_clk (75 MHz)
  input  wire         mig_rst,           // MIG 高有效同步复位 (ui_clk_sync_rst)
  input  wire         init_calib_complete,// DDR2 物理层校准完成标志 (高有效)
  output wire         dma_rd_req,        // 向桥接器发起 128-bit 读请求
  output wire [26:0]  dma_rd_addr,       // MIG 16-bit 字地址 ({1'b0, byte_addr[26:4], 3'b000})
  input  wire         dma_rd_gnt,        // 桥接器仲裁授权脉冲 (req && gnt 表示命令被接纳)
  input  wire         dma_rd_valid,      // 读数据返回有效脉冲 (高有效，持续 1 拍)
  input  wire [127:0] dma_rd_data,       // 返回的 128-bit 8 像素小端数据包

  // ---- 40 MHz SVGA 像素时钟域接口 (对接 vga_ctrl px_*) ----
  input  wire         vga_clk,           // 40 MHz 像素扫描时钟
  input  wire         vga_rst,           // 40 MHz 域同步释放复位
  input  wire         px_active,         // 当前处于 800×600 有效显示区域
  input  wire [10:0]  px_x,              // 当前水平像素坐标 [0..1055]
  input  wire [10:0]  px_y,              // 当前垂直扫描行号 [0..627]
  output wire [15:0]  px_rgb565,         // 送往 vga_ctrl 的当前 RGB565 像素
  output reg          underrun_tgl       // 欠载翻转指示 (vga_clk 域，每次空读翻转送 vga_ctrl)
);

  // 每帧需要读取的 128-bit 突发总数: 800 × 600 / 8 = 60,000 次 (960,000 字节)
  localparam [16:0] TOTAL_BURSTS = (H_ACTIVE * V_ACTIVE) / 8;

  // ==========================================================================
  // 1. 128-bit 双时钟行异步 FIFO (mig_clk 75 MHz -> vga_clk 25 MHz)
  // ==========================================================================
  // 128 深度 × 128-bit = 2 KB = 1,024 像素 (超过 1.6 条 640px 扫描行)，足以吸收
  // CPU 突发访存、DDR2 自动刷新 (tRFC) 与摄像头 Write DMA 并发仲裁带来的延迟抖动。
  // 注: 因 MIG 侧由 (fifo_wr_level + in_flight) < DEPTH 严格信用背压，绝不溢出，故 wr_ovf_pulse 悬空。
  wire         fifo_wr_en;
  wire         fifo_wr_full;
  wire [FIFO_ADDR_W:0] fifo_wr_level;
  wire         fifo_rd_en;
  wire [127:0] fifo_rd_data;
  wire         fifo_rd_empty;

  async_fifo #(
    .DATA_W (128),
    .ADDR_W (FIFO_ADDR_W)
  ) u_px_fifo (
    .wr_clk       (mig_clk),
    .wr_rst       (mig_rst),
    .wr_en        (fifo_wr_en),
    .wr_data      (dma_rd_data),
    .wr_full      (fifo_wr_full),
    .wr_level     (fifo_wr_level),
    .wr_ovf_pulse (),
    .rd_clk       (vga_clk),
    .rd_rst       (vga_rst),
    .rd_en        (fifo_rd_en),
    .rd_data      (fifo_rd_data),
    .rd_empty     (fifo_rd_empty)
  );

  // ==========================================================================
  // 2. vga_clk (25 MHz) 帧同步、VBLANK 清空/预读与 8 像素串行解包
  // ==========================================================================
  // dma_en_sys 跨时钟域同步至 25 MHz 域
  (* ASYNC_REG = "TRUE" *) reg en_v1;
  (* ASYNC_REG = "TRUE" *) reg en_v2;
  reg         frame_start_tgl;  // 行 481 翻转一次，通知 75 MHz MIG 域启动下一帧预填充
  reg [127:0] px_buf;           // 当前正在移位输出的 8 像素移位寄存器 (低 16 位即当前像素)
  reg [2:0]   px_idx;           // 当前组内像素序号 0..7
  reg         px_loaded;        // 1 = 本帧首组像素已成功装入 px_buf，允许移位输出
  reg         preload_pend;     // 1 = 上一拍已发起首组 BRAM 读，本拍锁存 fifo_rd_data
  reg         refill_pend;      // 1 = px_idx==6 时已发起下组 BRAM 读，px_idx==7 末尾锁存

  // ---- 关键扫描时空窗口译码 ----
  // 1) vblank_drain: 场消隐第 0 行整行 (1056 拍远大于 FIFO 深度 256)，排空任何残余陈旧字
  wire vblank_drain  = (px_y == V_ACTIVE);
  // 2) vblank_kick: 场消隐第 1 行第 0 拍，排空已完成，翻转 frame_start_tgl 触发 MIG 侧预填下一帧
  wire vblank_kick   = (px_y == (V_ACTIVE + 11'd1)) && (px_x == 11'd0);
  // 3) preload_cycle: 场消隐末行 (627) 倒数第 3 拍发起首组 BRAM 读 -> 次拍锁入 px_buf -> (0,0) 立即输出!
  wire preload_cycle = (px_y == (V_TOTAL - 11'd1))  && (px_x == (H_TOTAL - 11'd3));
  // 4) last_group: 有效区末行最后 8 像素，禁止发起第 60,001 次多余预取
  wire last_group    = (px_y == (V_ACTIVE - 11'd1)) && (px_x >= (H_ACTIVE - 11'd8));
  // 5) need_refill: 在每组第 7 个像素 (px_idx==6) 时提前 1 拍触发同步 BRAM 读，完美掩盖 1 拍读延迟
  wire need_refill   = en_v2 && px_active && px_loaded && (px_idx == 3'd6) && !last_group;
  wire need_preload  = en_v2 && preload_cycle;

  // 合并三种合法 FIFO 读场景 (清残余 / 帧首预取 / 行中无缝补货)，均带 !fifo_rd_empty 防空读
  assign fifo_rd_en = (vblank_drain && !fifo_rd_empty) ||
                      (need_preload && !fifo_rd_empty) ||
                      (need_refill  && !fifo_rd_empty);
  // 有效且已装载时输出当前小端最低 16-bit 像素，否则输出纯黑 (16'd0)
  assign px_rgb565  = (en_v2 && px_loaded) ? px_buf[15:0] : 16'd0;

  // ---- 25 MHz 像素解包与帧界协调主进程 ----
  always @(posedge vga_clk or posedge vga_rst) begin
    if (vga_rst) begin
      en_v1           <= 1'b0;
      en_v2           <= 1'b0;
      frame_start_tgl <= 1'b0;
      px_buf          <= 128'd0;
      px_idx          <= 3'd0;
      px_loaded       <= 1'b0;
      preload_pend    <= 1'b0;
      refill_pend     <= 1'b0;
      underrun_tgl    <= 1'b0;
    end
    else begin
      en_v1 <= dma_en_sys;
      en_v2 <= en_v1;

      // preload_pend 默认仅保持 1 拍，对应 BRAM 同步读的 1 拍延迟
      preload_pend <= 1'b0;

      // 帧尾 VBLANK 行 0 第 0 拍: 复位本地解包状态，同时该行由 vblank_drain 自动排空 FIFO
      if (px_y == V_ACTIVE && px_x == 11'd0) begin
        px_loaded   <= 1'b0;
        px_idx      <= 3'd0;
        refill_pend <= 1'b0;
      end

      // 帧尾 VBLANK 行 1 第 0 拍: 若 DMA 使能则触发 MIG 侧原子锁存 fb_base 并开始预填充
      if (vblank_kick && en_v2) begin
        frame_start_tgl <= ~frame_start_tgl;
      end

      // VBLANK 末行倒数第 3 拍 (x=797): 预取本帧首组 8 像素；若此时 FIFO 仍空则报欠载
      if (need_preload) begin
        if (!fifo_rd_empty) begin
          preload_pend <= 1'b1;
        end
        else begin
          underrun_tgl <= ~underrun_tgl;
        end
      end
      // 下一拍 (x=798): BRAM 读出数据就绪，装入 px_buf 并拉高 px_loaded，准备迎接 (0,0)
      if (preload_pend) begin
        px_buf    <= fifo_rd_data;
        px_idx    <= 3'd0;
        px_loaded <= 1'b1;
      end

      // 有效显示期逐像素右移输出 RGB565，每 8 像素零气泡装载下一组 128-bit
      if (px_active && en_v2 && px_loaded) begin
        // 在 px_idx==6 提前 1 拍发起下组读请求 (除末组外)；若 FIFO 为空则翻转欠载标志并清 refill_pend
        if (px_idx == 3'd6 && !last_group) begin
          if (!fifo_rd_empty) begin
            refill_pend <= 1'b1;
          end
          else begin
            refill_pend  <= 1'b0;
            underrun_tgl <= ~underrun_tgl;
          end
        end

        // 在 px_idx==7 结束时 (此时 BRAM 在 px_idx==6 发起的读数据恰好就绪!) 一次性载入新 128-bit
        if (px_idx == 3'd7) begin
          px_buf      <= refill_pend ? fifo_rd_data : 128'd0;
          px_idx      <= 3'd0;
          refill_pend <= 1'b0;
        end
        else begin
          // 小端序逐像素右移 16 位: 下一拍 px_buf[15:0] 自动切换为 pix(k+1)
          px_buf <= {16'd0, px_buf[127:16]};
          px_idx <= px_idx + 3'd1;
        end
      end
    end
  end

  // ==========================================================================
  // 3. mig_clk (75 MHz) 帧突发读取状态机
  // ==========================================================================
  // 将 sys_clk 域 dma_en_sys 与 vga_clk 域 frame_start_tgl 安全同步至 75 MHz MIG 域
  (* ASYNC_REG = "TRUE" *) reg en_m1;
  (* ASYNC_REG = "TRUE" *) reg en_m2;
  (* ASYNC_REG = "TRUE" *) reg fs_m1;
  (* ASYNC_REG = "TRUE" *) reg fs_m2;
  reg                          fs_m3;
  // 3-FF 翻转转单拍脉冲: 每帧 VBLANK 行 1 在 mig_clk 域精准产生 1 拍启动触发
  wire                         fs_pulse = fs_m2 ^ fs_m3;

  localparam D_IDLE = 1'b0;  // 空闲态: 等待 DDR2 校准完成、DMA 使能与下一帧 fs_pulse
  localparam D_RUN  = 1'b1;  // 运行态: 按序从 DDR2 发起 TOTAL_BURSTS 次 128-bit 读突发

  reg        d_state;
  reg [3:0]  in_flight;      // 当前已获 gnt 且尚未收到 dma_rd_valid 的在途读突发数 (0..8)
  reg [22:0] cur_line;       // 当前 16 字节对齐行地址 (即字节地址 byte_addr[26:4])
  reg [16:0] bursts_left;    // 本帧剩余待发射 128-bit 突发次数 (60,000 -> 0)

  // 显式扩展至 11-bit 无符号宽度，避免 FIFO 深度扩展到 256/512 时位宽溢出
  wire [10:0] fifo_level_ext = {{(11 - FIFO_ADDR_W - 1){1'b0}}, fifo_wr_level};
  wire [10:0] fifo_cap_ext   = (11'd1 << FIFO_ADDR_W);

  // 8 深度流水信用防溢出机制 (配合 mig_ddr2_bridge.M_VGA_READ 根除高延迟下实板 SVGA 欠载):
  //   1) 允许最多 8 笔读突发同时在 MIG 流水线中飞行 (in_flight < 8)，将 DDR2 读延迟摊薄 8 倍；
  //   2) 以 async_fifo 保守写水位 + 在途数量 < FIFO 深度 ((fifo_level_ext + in_flight) < fifo_cap_ext)
  //      作为信用准入门槛，确保全部在途数据返回时 FIFO 必有空槽，100% 杜绝溢出！
  assign dma_rd_req  = (d_state == D_RUN) && en_m2 && (in_flight < 4'd8) &&
                       (bursts_left != 17'd0) && !fifo_wr_full &&
                       ((fifo_level_ext + {7'd0, in_flight}) < fifo_cap_ext);
  // 16 字节对齐行索引 -> 27-bit MIG 16-bit 字地址 (低 3 位恒 3'b000 对应 BL8 突发边界)
  assign dma_rd_addr = {1'b0, cur_line, 3'b000};
  // 仅在运行态且确认有在途读请求 (in_flight != 0) 时，将返回的 128-bit 数据写入异步 FIFO
  assign fifo_wr_en  = (d_state == D_RUN) && (in_flight != 4'd0) && dma_rd_valid;

  // ---- 75 MHz MIG 读控制 FSM ----
  always @(posedge mig_clk or posedge mig_rst) begin
    if (mig_rst) begin
      en_m1       <= 1'b0;
      en_m2       <= 1'b0;
      fs_m1       <= 1'b0;
      fs_m2       <= 1'b0;
      fs_m3       <= 1'b0;
      d_state     <= D_IDLE;
      in_flight   <= 4'd0;
      cur_line    <= 23'h7F0000;  // 对应默认帧缓冲 0x87F0_0000 的 [26:4]
      bursts_left <= 17'd0;
    end
    else begin
      en_m1 <= dma_en_sys;
      en_m2 <= en_m1;
      fs_m1 <= frame_start_tgl;
      fs_m2 <= fs_m1;
      fs_m3 <= fs_m2;

      case (d_state)
        // [D_IDLE] 等待 VBLANK 帧启动脉冲；锁存 fb_base_sys[26:4] 实现无撕裂原子翻页
        D_IDLE: begin
          in_flight <= 4'd0;
          if (init_calib_complete && en_m2 && fs_pulse) begin
            cur_line    <= fb_base_sys[26:4];
            bursts_left <= TOTAL_BURSTS;
            d_state     <= D_RUN;
          end
        end

        // [D_RUN] 持续读取本帧全部 60,000 个 128-bit 字直到完毕或软件关闭 DMA
        D_RUN: begin
          // 命令握手成功: 推进到下一个 16 字节行地址并递减待发射突发数
          if (dma_rd_req && dma_rd_gnt) begin
            cur_line    <= cur_line + 23'd1;
            bursts_left <= bursts_left - 17'd1;
          end

          // 在途读计数同步维护: 仅发射 (+1)、仅收数 (-1)、同拍收发净变化 0
          case ({dma_rd_req && dma_rd_gnt, fifo_wr_en})
            2'b10: in_flight <= in_flight + 4'd1;
            2'b01: in_flight <= in_flight - 4'd1;
            default: ;
          endcase
          // 必须等全部在途读突发完全排空 (in_flight == 0) 且本帧发完或软件关闭 en_m2 时才回 D_IDLE，
          // 确保与 mig_ddr2_bridge.vga_pending 严格对齐、绝不丢弃在途响应
          if ((in_flight == 4'd0) && ((bursts_left == 17'd0) || !en_m2)) begin
            d_state <= D_IDLE;
          end
        end

        default: d_state <= D_IDLE;
      endcase
    end
  end

endmodule
