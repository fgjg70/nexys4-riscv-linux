`timescale 1ns/1ps

// ============================================================================
// cam_dma.v — OV5640 cam_pclk -> 75 MHz MIG 128-bit DDR2 双缓冲 Write DMA (纯 Verilog-2001)
// ============================================================================
// 【模块定位】
//   高速摄像头直写 DDR2 的专用 Write DMA 引擎，完全旁路 100 MHz CPU/Cache 主总线:
//     - 上游视频源: OV5640 DVP 并行接口 (cam_pclk ~24 MHz，8-bit 像素字节流)
//     - 控制面连接: ov5640_capture.v (MMIO 0x1000_3000 下发使能/双缓冲/基址并接收完成中断)
//     - 下游存储器: mig_ddr2_bridge.v 的 dma_wr_* 端口 (75 MHz MIG ui_clk，128-bit/突发)
//     - 像素内存布局: 小端 8×RGB565 (pix0=[15:0] .. pix7=[127:112])，与 vga_dma.v 及
//       Linux simple-framebuffer r5g6b5 完全一致，可实现摄像头 -> DDR2 -> VGA 零拷贝实时预览！
//
// 【跨时钟域数据流与 3 态消费状态机架构图】
//
//   cam_pclk (~24 MHz 生产端)           |          mig_clk (75 MHz 消费端)
//  =====================================|===================================================
//  [OV5640 D[7:0], HREF, VSYNC]         |
//     |                                 |
//     v  1) VSYNC 上升沿武装 frame_armed |
//  [2字节 -> 16b RGB565] (支持 BYTE_SWAP)|
//     |                                 |
//     v  2) 凑齐 8 像素打包 130-bit:    |
//  {is_sof, is_eof, pix7..pix0}         |
//     |  (burst_cnt==0 / TOTAL_BURSTS-1)|
//     v                                 |
//  +------------------------------------+----------------------------------+
//  |           u_cam_fifo (async_fifo 128 × 130-bit = 2×RAMB36E1)          |
//  |  容量 = 1,024 像素 (1.6 条 640px 扫描行)，带内携载 SOF/EOF 帧界标记！   |
//  +------------------------------------+----------------------------------+
//                                       | fifo_rd_data[129:0] (1 拍同步 BRAM 读)
//                                       v
//                    +--------------------------------------+
//                    |      75 MHz 消费状态机 (3-State)      |
//                    |                                      |
//                    |  [W_IDLE] --(!empty & calib)--> [W_LOAD]
//                    |     ^   \                        |    |
//                    |     |    \(!en_m2 & empty:       |    +-(wr_cnt>=TOTAL_BURSTS: 丢弃防越界)
//                    |     |     复位 in_frame/cur_buf) |    |
//                    |     |                            v    | (SOF || !in_frame: 重装 BASE0/1!)
//                    |     +-------(dma_wr_gnt)------ [W_SEND]
//                    |              | (若 is_eof: 翻转 done_tgl_o, 更新 last_buf_o, 切乒乓缓冲)
//                    +--------------+-----------------------+
//                                   v
//                     mig_ddr2_bridge (dma_wr_req / addr / data[127:0] / mask=0)
//
// 【四大核心架构巧思 (为什么这样设计?)】
//   1) 为什么 130-bit ({is_sof, is_eof, 8×RGB565}) 仍然只占 2×RAMB36E1 (零额外 BRAM 开销)?
//      - Artix-7 单块 RAMB36E1 在 Simple Dual-Port (SDP) 模式下最大支持 72-bit × 512 深度
//        (含 8 位奇偶校验位)。128-bit 负载本身就需并行使用 2 块 RAMB36E1 (合计 144-bit 宽)。
//      - 在 128-bit 数据高位拼入 2 bit 带内帧界标记 (bit[129]=is_sof, bit[128]=is_eof) 后
//        总宽 130-bit <= 144-bit，直接利用 2×RAMB36E1 已有富余位宽，零额外 BRAM 代价，
//        却让帧起止边界与像素数据原子绑定、无任何跨时钟域错拍风险！
//   2) 三重防越界/防回绕加固机制 (彻底根除中途关停或短帧写穿 DDR2 邻区):
//      - 机制 A (SOF 强锚定): W_LOAD 只要看到 is_sof==1 (或 !in_frame)，强制重装 BASE0/BASE1
//        并归零 wr_cnt，即使上一帧因传感器切分辨率或中途异常提前结束 (缺 EOF) 也绝不漂移；
//      - 机制 B (wr_cnt >= TOTAL_BURSTS 硬件上界护栏): 即使输入异常超长、迟迟不来 EOF，一旦
//        写满 38,400 次突发立即丢弃后续字，绝不越界写穿相邻的 VGA 帧缓冲或 Linux 内核内存；
//      - 机制 C (!en_m2 && fifo_rd_empty 空闲自动复位): 若软件中途关停 DMA_EN (生产端停发且未发 EOF)，
//        待 FIFO 排空后在 W_IDLE 自动清零 in_frame/wr_cnt/cur_buf，防止 busy_o 永久卡死。
//   3) 双缓冲乒乓 (Ping-Pong Double Buffering):
//      - dma_dbl_sys=0: 始终写入 BASE0 (默认 0x87E0_0000)；
//      - dma_dbl_sys=1: cur_buf 在每帧 EOF 真实获 MIG gnt 落盘后自动在 0 (BASE0) 与
//        1 (BASE1, 默认 0x87F0_0000) 间翻转，同时更新 last_buf_o 并翻转 done_tgl_o；
//        软件收到 PLIC #4 中断后读取 STAT[9]=DMA_LAST_BUF 即可将刚写完的整帧交给 VGA 显示，
//        而摄像头后台继续写另一槽位，实现零撕裂实时视频预览。
//   4) 带宽余量: 640×480@30fps RGB565 仅需 ~18.4 MB/s (峰值 ~24 MB/s)，75 MHz MIG 128-bit
//      带宽高达 1,200 MB/s，128 深度 FIFO (1,024 像素) 绰绰有余。
// ============================================================================

module cam_dma #(
  parameter [9:0] H_ACTIVE    = 10'd640, // 采集有效水平像素数 (须为 8 的整数倍)
  parameter [9:0] V_ACTIVE    = 10'd480, // 采集有效垂直行数
  parameter       FIFO_ADDR_W = 7        // 异步 FIFO 地址位宽: 深度 128 × 130-bit = 1,024 像素 (2×RAMB36E1)
)(
  // ---- 来自 ov5640_capture 的准静态控制与多域反馈接口 ----
  input  wire         dma_en_sys,        // DMA 总使能 (sys_clk 域)
  input  wire         dma_dbl_sys,       // 乒乓双缓冲使能 (0=单写 BASE0, 1=BASE0/BASE1 交替)
  input  wire         vsync_inv_sys,     // VSYNC 极性反转 (sys_clk 域)
  input  wire         byte_swap_sys,     // RGB565 高低字节交换 (sys_clk 域)
  input  wire [31:0]  base0_sys,         // 缓冲 A 物理基址 (16 字节对齐，默认 0x87E0_0000)
  input  wire [31:0]  base1_sys,         // 缓冲 B 物理基址 (16 字节对齐，默认 0x87F0_0000)
  output reg          done_tgl_o,        // mig_clk 域翻转信号: 整帧最后一笔突发获 MIG gnt 后翻转
  output reg          last_buf_o,        // mig_clk 域: 最近落盘完整帧所在缓冲 (0=BASE0, 1=BASE1)
  output reg          ovf_tgl_o,         // cam_pclk 域翻转信号: 写 FIFO 满溢出告警
  output wire         busy_o,            // mig_clk 域忙指示 (仍在帧中 / FSM 忙 / FIFO 非空)

  // ---- OV5640 DVP 物理输入 (cam_pclk 时钟域) ----
  input  wire         cam_pclk,          // 传感器像素时钟 (~24 MHz)
  input  wire         cam_vsync,         // 场同步信号
  input  wire         cam_href,          // 行数据有效使能
  input  wire [7:0]   cam_d,             // 8-bit 并行像素数据

  // ---- 75 MHz MIG 写 DMA 接口 (对接 mig_ddr2_bridge dma_wr_*) ----
  input  wire         mig_clk,           // MIG 用户时钟 ui_clk (75 MHz)
  input  wire         mig_rst,           // MIG 高有效同步复位 (ui_clk_sync_rst)
  input  wire         init_calib_complete,// DDR2 校准完成标志
  output wire         dma_wr_req,        // 向桥接器发起 128-bit 写突发请求
  output wire [26:0]  dma_wr_addr,       // MIG 16-bit 字地址 ({1'b0, cur_line, 3'b000})
  output wire [127:0] dma_wr_data,       // 128-bit 小端 8 像素写数据
  output wire [15:0]  dma_wr_mask,       // 字节写屏蔽 (低有效；恒 16'h0000 表示全部 16 字节写入)
  input  wire         dma_wr_gnt         // 桥接器接受本次写请求的授权脉冲
);

  // 每帧 128-bit 写突发总数: 640 × 480 / 8 = 38,400 次 (614,400 字节)
  localparam [15:0] TOTAL_BURSTS = (H_ACTIVE * V_ACTIVE) / 8;

  // ==========================================================================
  // 1. cam_pclk 域异步复位同步 + VSYNC 帧对齐 + 8 像素 (128-bit) 打包
  // ==========================================================================
  // 将 MIG 复位异步置位、并在 cam_pclk 域两拍同步释放，保证 FIFO 写侧与打包逻辑干净启动
  (* ASYNC_REG = "TRUE" *) reg pclk_rst_s1;
  (* ASYNC_REG = "TRUE" *) reg pclk_rst_s2;
  always @(posedge cam_pclk or posedge mig_rst) begin
    if (mig_rst) begin
      pclk_rst_s1 <= 1'b1;
      pclk_rst_s2 <= 1'b1;
    end
    else begin
      pclk_rst_s1 <= 1'b0;
      pclk_rst_s2 <= pclk_rst_s1;
    end
  end
  wire pclk_rst = pclk_rst_s2;

  // 控制信号从 sys_clk 域经 2-FF ASYNC_REG 同步入 cam_pclk 域
  (* ASYNC_REG = "TRUE" *) reg en_p1, en_p2;
  (* ASYNC_REG = "TRUE" *) reg vsi_p1, vsi_p2;
  (* ASYNC_REG = "TRUE" *) reg bsw_p1, bsw_p2;

  reg         vs_d1;        // 上一拍有效 VSYNC，用于捕获场消隐上升沿
  reg         frame_armed;  // 帧武装标志: 仅在 VSYNC 帧界置 1，采满 TOTAL_BURSTS 自动清 0
  reg         byte_hi_vld;  // 奇偶字节相位: 0=先收高字节, 1=拼装完整 RGB565
  reg [7:0]   byte_hi;      // 暂存本像素先到的字节
  reg [111:0] pack_lo;      // 暂存当前 128-bit 字的前 7 个像素 (pix0=[15:0] .. pix6=[111:96])
  reg [2:0]   pack_idx;     // 当前打包组内像素序号 0..7
  reg [15:0]  burst_cnt;    // 本帧已推入 FIFO 的 128-bit 突发计数 (0 .. TOTAL_BURSTS-1)
  reg         fifo_wr_en;   // 异步 FIFO 写使能 (每 16 个 DVP 字节拉高 1 拍)
  reg [129:0] fifo_wr_data; // 带内帧界封包: {bit129=is_sof, bit128=is_eof, pix7..pix0}

  wire        fifo_wr_full;
  wire        fifo_wr_ovf;
  // 统一归一化 VSYNC 极性 (高电平表示场消隐) 与当前 RGB565 字节序
  wire        vsync_eff = vsi_p2 ? ~cam_vsync : cam_vsync;
  wire [15:0] cur_px    = bsw_p2 ? {cam_d, byte_hi} : {byte_hi, cam_d};

  // ---- cam_pclk 域帧对齐采集与 8 像素打包主进程 ----
  always @(posedge cam_pclk or posedge pclk_rst) begin
    if (pclk_rst) begin
      en_p1        <= 1'b0;
      en_p2        <= 1'b0;
      vsi_p1       <= 1'b0;
      vsi_p2       <= 1'b0;
      bsw_p1       <= 1'b0;
      bsw_p2       <= 1'b0;
      vs_d1        <= 1'b0;
      frame_armed  <= 1'b0;
      byte_hi_vld  <= 1'b0;
      byte_hi      <= 8'd0;
      pack_lo      <= 112'd0;
      pack_idx     <= 3'd0;
      burst_cnt    <= 16'd0;
      fifo_wr_en   <= 1'b0;
      fifo_wr_data <= 130'd0;
      ovf_tgl_o    <= 1'b0;
    end
    else begin
      en_p1      <= dma_en_sys;
      en_p2      <= en_p1;
      vsi_p1     <= vsync_inv_sys;
      vsi_p2     <= vsi_p1;
      bsw_p1     <= byte_swap_sys;
      bsw_p2     <= bsw_p1;
      vs_d1      <= vsync_eff;
      fifo_wr_en <= 1'b0;

      // 捕获 FIFO 溢出脉冲并翻转告警标志送回 ov5640_capture
      if (fifo_wr_ovf) ovf_tgl_o <= ~ovf_tgl_o;

      if (!en_p2) begin
        // 停用时保持未武装并清空零散半字，杜绝重新启用时混入残留旧像素
        frame_armed <= 1'b0;
        byte_hi_vld <= 1'b0;
        pack_idx    <= 3'd0;
        burst_cnt   <= 16'd0;
      end
      else if (vsync_eff && !vs_d1) begin
        // 仅在真实 VSYNC 上升沿武装新帧，确保帧首 (0,0) 像素绝对对齐，绝不从画面中途切入
        frame_armed <= 1'b1;
        byte_hi_vld <= 1'b0;
        pack_idx    <= 3'd0;
        burst_cnt   <= 16'd0;
      end
      else if (frame_armed && cam_href && !vsync_eff) begin
        if (!byte_hi_vld) begin
          byte_hi     <= cam_d;
          byte_hi_vld <= 1'b1;
        end
        else begin
          byte_hi_vld <= 1'b0;
          if (burst_cnt < TOTAL_BURSTS) begin
            // 小端序逐像素填充 128-bit 突发: pix0 放最低 16 位，与 RV32/VGA/Linux r5g6b5 完全对齐
            case (pack_idx)
              3'd0: begin pack_lo[ 15:  0] <= cur_px; pack_idx <= 3'd1; end
              3'd1: begin pack_lo[ 31: 16] <= cur_px; pack_idx <= 3'd2; end
              3'd2: begin pack_lo[ 47: 32] <= cur_px; pack_idx <= 3'd3; end
              3'd3: begin pack_lo[ 63: 48] <= cur_px; pack_idx <= 3'd4; end
              3'd4: begin pack_lo[ 79: 64] <= cur_px; pack_idx <= 3'd5; end
              3'd5: begin pack_lo[ 95: 80] <= cur_px; pack_idx <= 3'd6; end
              3'd6: begin pack_lo[111: 96] <= cur_px; pack_idx <= 3'd7; end
              default: begin
                // 第 8 像素齐备: 拼入带内 SOF/EOF 标志推入 130-bit 异步 FIFO
                //   bit[129] = is_sof (本帧第 0 笔突发)
                //   bit[128] = is_eof (本帧最后 1 笔即第 38,399 笔突发)
                fifo_wr_en   <= 1'b1;
                fifo_wr_data <= {(burst_cnt == 16'd0), (burst_cnt == (TOTAL_BURSTS - 16'd1)), cur_px, pack_lo};
                pack_idx     <= 3'd0;
                burst_cnt    <= burst_cnt + 16'd1;
                if (burst_cnt == (TOTAL_BURSTS - 16'd1)) begin
                  // 本帧恰好采满 TOTAL_BURSTS 笔突发后立即撤防，忽略尾随多余像素直至下一次 VSYNC
                  frame_armed <= 1'b0;
                end
              end
            endcase
          end
        end
      end
      else if (!cam_href) begin
        // 行消隐期复位奇偶字节标志，防止单行干扰传播到下一行
        byte_hi_vld <= 1'b0;
      end
    end
  end

  // ==========================================================================
  // 2. 128 × 130-bit BRAM 异步 FIFO (cam_pclk -> mig_clk 75 MHz)
  // ==========================================================================
  // 130-bit 宽度恰好落在 2 块 Artix-7 RAMB36E1 SDP (2×72 = 144-bit) 容量内，零额外 BRAM 开销！
  wire         fifo_rd_en;
  wire [129:0] fifo_rd_data;
  wire         fifo_rd_empty;

  async_fifo #(
    .DATA_W (130),
    .ADDR_W (FIFO_ADDR_W)
  ) u_cam_fifo (
    .wr_clk       (cam_pclk),
    .wr_rst       (pclk_rst),
    .wr_en        (fifo_wr_en),
    .wr_data      (fifo_wr_data),
    .wr_full      (fifo_wr_full),
    .wr_ovf_pulse (fifo_wr_ovf),
    .rd_clk       (mig_clk),
    .rd_rst       (mig_rst),
    .rd_en        (fifo_rd_en),
    .rd_data      (fifo_rd_data),
    .rd_empty     (fifo_rd_empty)
  );

  // ==========================================================================
  // 3. mig_clk (75 MHz) 消费状态机 + SOF 强锚定 + 上界护栏 + 双缓冲乒乓地址管理
  // ==========================================================================
  // 将 sys_clk 域准静态控制同步入 75 MHz MIG 域
  (* ASYNC_REG = "TRUE" *) reg en_m1, en_m2;
  (* ASYNC_REG = "TRUE" *) reg dbl_m1, dbl_m2;

  localparam [1:0]
    W_IDLE = 2'd0,  // 空闲/取数态: 等待 FIFO 非空并发起 1 拍同步 BRAM 读；关停排空后自动复位帧态
    W_LOAD = 2'd1,  // 解析校验态: 检查带内 SOF 锚定基址，并执行 wr_cnt 上界护栏防越界
    W_SEND = 2'd2;  // 写突发态: 驱动 dma_wr_req 等待 MIG 桥接器 dma_wr_gnt，遇 EOF 切帧并通知软件

  reg [1:0]  w_state;
  reg        in_frame;      // 1 = 正在写一帧中, 0 = 下一字视作新帧首字并重装帧基址
  reg        cur_buf;       // 当前乒乓写入缓冲索引: 0=BASE0, 1=BASE1
  reg [22:0] cur_line;      // 当前 16-byte 对齐行地址 (byte_addr[26:4])
  reg [15:0] wr_cnt;        // 本帧已成功发往 MIG 的突发计数 (用于上界越界护栏)

  // 组合输出译码:
  //   - fifo_rd_en : 仅在 W_IDLE 且 DDR2 校准完成、FIFO 非空时拉高 1 拍，下一拍进 W_LOAD 数据就绪
  //   - dma_wr_req : 在 W_SEND 持续保持高电平直到获 dma_wr_gnt 授权
  //   - dma_wr_addr: 16B 行索引转为 27-bit MIG 16-bit 字地址 (低 3 位 3'b000 对齐 BL8)
  //   - dma_wr_mask: 全 0 表示 16 字节全部有效写入 (MIG mask 为低有效)
  //   - busy_o     : 帧未落盘、状态机非空或 FIFO 尚有积压时保持为 1，供软件轮询安全停机
  assign fifo_rd_en  = (w_state == W_IDLE) && init_calib_complete && !fifo_rd_empty;
  assign dma_wr_req  = (w_state == W_SEND);
  assign dma_wr_addr = {1'b0, cur_line, 3'b000};
  assign dma_wr_data = fifo_rd_data[127:0];
  assign dma_wr_mask = 16'h0000;
  assign busy_o      = in_frame || (w_state != W_IDLE) || !fifo_rd_empty;

  // ---- 75 MHz 消费端 3 态 FSM ----
  always @(posedge mig_clk or posedge mig_rst) begin
    if (mig_rst) begin
      en_m1      <= 1'b0;
      en_m2      <= 1'b0;
      dbl_m1     <= 1'b0;
      dbl_m2     <= 1'b0;
      w_state    <= W_IDLE;
      in_frame   <= 1'b0;
      cur_buf    <= 1'b0;
      cur_line   <= 23'h7E0000;  // 对应默认缓冲 A 基址 0x87E0_0000 的 [26:4]
      wr_cnt     <= 16'd0;
      done_tgl_o <= 1'b0;
      last_buf_o <= 1'b0;
    end
    else begin
      en_m1  <= dma_en_sys;
      en_m2  <= en_m1;
      dbl_m1 <= dma_dbl_sys;
      dbl_m2 <= dbl_m1;

      case (w_state)
        // [W_IDLE] 消费入口: 触发同步 BRAM 读或在软件停用且 FIFO 排空后自动清理残余帧态
        W_IDLE: begin
          if (init_calib_complete && !fifo_rd_empty) begin
            // 同步 BRAM 读: 本拍组合拉高 fifo_rd_en，下拍进入 W_LOAD 后 fifo_rd_data[129:0] 就绪
            w_state <= W_LOAD;
          end
          else if (!en_m2 && fifo_rd_empty) begin
            // 防呆复位: 若软件中途关闭 DMA_EN (生产端未发 EOF 即停止)，待 FIFO 排空后
            // 自动清零 in_frame / wr_cnt / cur_buf，彻底杜绝残留态与 busy_o 永久卡死
            in_frame <= 1'b0;
            wr_cnt   <= 16'd0;
            cur_buf  <= 1'b0;
          end
        end

        // [W_LOAD] 带内帧界解码 + 基址强锚定 + 上界越界保护
        W_LOAD: begin
          if (fifo_rd_data[129] || !in_frame) begin
            // SOF 强锚定 (bit[129]==1) 或新帧首突发:
            //   强制重装目标缓冲基址 (BASE0 或 BASE1) 并归零 wr_cnt，
            //   即使前一帧为缺 EOF 的短帧或异常中断帧，本帧也 100% 从正确首地址起写，绝不漂移回绕！
            in_frame <= 1'b1;
            cur_line <= (dbl_m2 && cur_buf) ? base1_sys[26:4] : base0_sys[26:4];
            wr_cnt   <= 16'd0;
            w_state  <= W_SEND;
          end
          else if (wr_cnt >= TOTAL_BURSTS) begin
            // 硬件上界护栏: 若已写满一帧配额仍出现非 SOF 字，直接丢弃 (不发起 dma_wr_req)，
            // 绝对防止越界写穿相邻的 VGA 帧缓冲或 Linux 内核内存；若恰好携带 EOF 则顺便收尾切帧
            if (fifo_rd_data[128]) begin
              in_frame   <= 1'b0;
              wr_cnt     <= 16'd0;
              last_buf_o <= (dbl_m2 && cur_buf);
              done_tgl_o <= ~done_tgl_o;
              cur_buf    <= dbl_m2 ? ~cur_buf : 1'b0;
            end
            w_state <= W_IDLE;
          end
          else begin
            // 正常帧内突发: 地址已在上一笔 W_SEND 递增完毕，直接送往 MIG
            w_state <= W_SEND;
          end
        end

        // [W_SEND] 向 MIG 桥接器提交 128-bit 写突发，等待 dma_wr_gnt 握手完成
        W_SEND: begin
          if (dma_wr_gnt) begin
            if (fifo_rd_data[128]) begin
              // EOF (bit[128]==1) 突发已被 MIG 接纳:
              //   1) 退出帧态并归零计数；
              //   2) 同拍记录本次落盘槽位 last_buf_o 并翻转 done_tgl_o 通知 CPU (PLIC #4)；
              //   3) 双缓冲模式下自动切换 cur_buf (0 <-> 1)，准备承接下一帧画面！
              in_frame   <= 1'b0;
              wr_cnt     <= 16'd0;
              last_buf_o <= (dbl_m2 && cur_buf);
              done_tgl_o <= ~done_tgl_o;
              cur_buf    <= dbl_m2 ? ~cur_buf : 1'b0;
            end
            else begin
              // 非末突发: 线性推进至下一 16 字节 DDR2 行地址
              cur_line <= cur_line + 23'd1;
              wr_cnt   <= wr_cnt + 16'd1;
            end
            w_state <= W_IDLE;
          end
        end

        default: w_state <= W_IDLE;
      endcase
    end
  end

endmodule
