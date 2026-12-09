`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// mig_ddr2_bridge.v — 100 MHz SoC <-> 75 MHz MIG 7 Series 128-bit 异步 FIFO 解耦桥
// ============================================================================
// 【模块定位】
//   - 挂载于 Nexys 4 DDR 实板顶层，桥接 100 MHz rv32_soc (soc_bus Slave 9, 32-bit 主存口)
//     与 75 MHz Xilinx MIG 7 Series DDR2 控制器 (MT47H64M16HR-25E, 128 MB, 128-bit Native 口)，
//     同时在 75 MHz 侧以零侵入方式聚合 VGA Read DMA 与 OV5640 Write DMA 两路 128-bit 视频流。
//   - 纯 Verilog-2001，复用无厂商原语的格雷码 async_fifo.v，兼顾实板综合与行为仿真。
//
// 【核心微架构与性能/一致性机制】
//   1. 100 MHz <-> 75 MHz 128-bit 宽边界双异步 FIFO 解耦:
//      - u_req_fifo (16 项 × 172-bit): {is_write[1], app_addr[26:0], wmask[15:0], wdata[127:0]}，
//        按程序顺序统一承载 CPU 写请求与读缺失请求，深度 16 可一口气吞下 2 整行 32 B D$ 回写。
//      - u_rsp_fifo (8 项 × 128-bit): 将 MIG 读回的整行 128-bit (16 B = 4 字) 回传至 100 MHz 域。
//   2. 128-bit 读行缓冲 (rd_buf) —— 4× Cache 回填加速:
//      - 驻留在 100 MHz 前端，缓存最近一次非 DMA 区 DDR2 读回的 4 个连续 32-bit 字。
//      - 顺序突发填充时仅首字穿透跨时钟域 FIFO，同 16 B 行内后 3 字在 100 MHz 侧 1 拍 (10 ns)
//        直出、零 CDC 延迟：32 B D-Cache 缺失仅需 2 次 MIG 读、64 B I-Cache 仅需 4 次！
//      - 一致性护栏: (a) 顶端 2 MiB DMA/帧缓冲窗 (0x87E0_0000..0x87FF_FFFF, ram_addr[26:21]==6'b111111)
//        禁止命中/装填 rd_buf；(b) CPU 写命中 rd_buf 当拍失效；(c) 75 MHz OV5640 Write DMA 每次
//        提交写均翻转 dma_wr_tgl_mig，经 2-FF ASYNC_REG + 边沿检测跨时钟立即失效 rd_buf。
//   3. 16 项 Posted Write (非阻塞缓冲写) + 严格写后读 (RAW) 保序:
//      - 只要 u_req_fifo 未满，写请求入队当拍即回送 1 拍 ram_ack (8 字脏行回写仅 80 ns)，
//        100% 隐藏写 CDC 与 DDR2 写延迟；
//      - 写命中 rd_buf 立刻失效之，且后继读缺失请求排入同一条 u_req_fifo，75 MHz 后端按严格
//        FIFO 顺序先将所有先序写提交至 MIG 再发起该读，绝对不会读到陈旧数据。
//   4. 75 MHz 3 路公平轮询仲裁 + UG586 独立双通道写握手:
//      - arb_ptr 在 VGA Read DMA / OV5640 Write DMA / CPU 三路间逐笔轮转，保证实时视频不撕裂
//        且 CPU 永不饥饿；
//      - M_WRITE 中严格按 Xilinx UG586 分别跟踪 cmd_done (app_en & app_rdy) 与 wdf_done
//        (app_wdf_wren & app_wdf_rdy)，彻底消除 MIG 双通道背压不同步引发的死锁。
//
// 【双时钟域架构与状态机流转图】
//
//    ================== sys_clk (100 MHz) ================== | ================= mig_clk (75 MHz) =================
//                                                            |
//    soc_bus (32b)                                           |        +--> VGA Read DMA  (128b只读)
//      |--ram_req/we/addr/wdata/wstrb                        |        |
//      v                                                     |        +--> CAM Write DMA (128b只写) --+-> dma_wr_tgl_mig
//    +-----------------------------------+                   |        |                               |   (2-FF 失效rd_buf)
//    | 前端 FSM (S_IDLE/S_RD_WAIT/DONE)  |--(写/读缺 172b)-->| [u_req_fifo] -->+                      |
//    |   * Posted Write (1拍 ram_ack)    |                   |   (16×172b)     v                      |
//    |   * 128-bit rd_buf (4字行缓冲)     |<--(128b 读回)-----|<-[u_rsp_fifo] [3路公平轮询 + MIG FSM] |
//    +-----------------------------------+                   |   (8×128b)      | (M_IDLE/M_LAUNCH/    |
//      ^                                                     |                 |  M_WRITE/M_READ_*)   |
//      +-- calib_sync[1:0] (2-FF ASYNC_REG) <----------------+-----------------+----------------------+
//                                                            |                 v
//                                                            |     [ Xilinx MIG 7 Series 128-bit Native ]
//
//    前端 FSM (100 MHz):
//      S_IDLE --(写/rd_buf命中)--> 1拍 ram_ack 留 S_IDLE
//             --(读缺且!req_full)--> S_RD_WAIT --(!rsp_empty弹出)--> S_RD_DONE --(填rd_buf+ram_ack)--> S_IDLE
//
//    后端 FSM (75 MHz):
//      M_IDLE --(pick_vga)--> M_READ_CMD --(app_rdy)--> M_READ_DAT --(rd_valid)--> M_IDLE
//             --(pick_cam)--> M_WRITE ----(cmd_done && wdf_done)-----------------> M_IDLE
//             --(pick_cpu)--> M_LAUNCH --(m_is_wr)---> M_WRITE ------------------> M_IDLE
//                                      --(!m_is_wr)--> M_READ_CMD -> M_READ_DAT -> M_IDLE
// ============================================================================

module mig_ddr2_bridge #(
  // ---- 异步 FIFO 深度参数 (须为 2 的幂) ----
  parameter REQ_ADDR_W = 4,   // 请求异步 FIFO 深度 = 2^4 = 16 (可无停顿容纳 2 行完整 32 B D$ 脏行回写)
  parameter RSP_ADDR_W = 3    // 读响应异步 FIFO 深度 = 2^3 = 8 (容纳 8 行 128-bit 突发读回数据)
)(
  // ---- SoC 侧时钟与复位 (sys_clk = 100 MHz) ----
  input  wire         sys_clk,                // SoC 主时钟 (100 MHz)
  input  wire         sys_rst,                // SoC 域异步高有效复位

  // ---- 来自 rv32_soc 的 32-bit 统一主存口 (sys_clk 域, 接 soc_bus Slave 9) ----
  input  wire         ram_req,                // CPU/Cache 主存事务请求 (高有效)
  input  wire         ram_we,                 // 写使能 (1=Posted Write, 0=Read)
  input  wire [31:0]  ram_addr,               // 32-bit 物理字节地址 (0x8000_0000..0x87FF_FFFF)
  input  wire [31:0]  ram_wdata,              // 32-bit 写数据
  input  wire [3:0]   ram_wstrb,              // 4-bit 字节写使能 (高有效; 后端取反转为低有效 wdf_mask)
  output reg          ram_ack,                // 单拍事务完成脉冲 (写/行缓冲命中 1 拍应答)
  output reg  [31:0]  ram_rdata,              // 32-bit 读回数据 (随 ram_ack 有效)
  output wire         ram_err,                // 恒为 0 (DDR2 物理通道无总线译码错)

  // ---- MIG 侧时钟与复位 (mig_clk = ui_clk = 75 MHz) ----
  input  wire         mig_clk,                // MIG 7 Series 用户接口时钟 (75 MHz = 300 MHz DDR2 / 4)
  input  wire         mig_rst,                // MIG 域复位 (接 ui_clk_sync_rst)

  // ---- 75 MHz MIG 侧独立 128-bit DMA 只读端口 (供 VGA Read DMA 使用，零侵入 100 MHz CPU 路径) ----
  input  wire         dma_rd_req,             // VGA DMA 128-bit 读请求
  input  wire [26:0]  dma_rd_addr,            // MIG 半字突发对齐地址 (16 B 对齐，低 3 位为 3'b000)
  output wire         dma_rd_gnt,             // 仲裁授权脉冲 (1 拍，表示请求已接收并立即发射至 MIG)
  output wire         dma_rd_valid,           // 读回数据有效脉冲 (归属 VGA 的 app_rd_data_valid)
  output wire [127:0] dma_rd_data,            // 128-bit 像素突发数据 (8 个 RGB565 像素)

  // ---- 75 MHz MIG 侧独立 128-bit DMA 只写端口 (供 OV5640 Write DMA 使用，零侵入 100 MHz CPU 路径) ----
  input  wire         dma_wr_req,             // OV5640 DMA 128-bit 写请求
  input  wire [26:0]  dma_wr_addr,            // MIG 半字突发对齐地址 (16 B 对齐)
  input  wire [127:0] dma_wr_data,            // 128-bit 摄像头像素突发数据
  input  wire [15:0]  dma_wr_mask,            // 16-bit 字节掩码 (MIG 约定: 0=写入, 1=屏蔽)
  output wire         dma_wr_gnt,             // 仲裁授权脉冲 (1 拍，同时翻转 dma_wr_tgl_mig 通知 CPU 侧)

  // ---- Xilinx MIG 7 Series Native 128-bit 用户接口 (mig_clk 域, 严格遵循 UG586) ----
  input  wire         init_calib_complete,    // DDR2 PHY 上电校准完成标志 (高有效)
  output reg  [26:0]  app_addr,               // 27-bit MIG 地址 (以 16-bit 半字为单位, BL8 步进 8)
  output reg  [2:0]   app_cmd,                // 命令编码: 3'b000=WRITE, 3'b001=READ
  output reg          app_en,                 // 命令有效 (须保持至 app_rdy=1)
  input  wire         app_rdy,                // MIG 命令队列就绪
  output reg  [127:0] app_wdf_data,           // 128-bit 写突发数据
  output reg  [15:0]  app_wdf_mask,           // 16-bit 写字节屏蔽掩码 (1=屏蔽不写, 0=正常写入)
  output reg          app_wdf_wren,           // 写数据有效 (须保持至 app_wdf_rdy=1)
  output wire         app_wdf_end,            // 4:1 PHY 下 1 拍即传完 128-bit (BL8)，故恒等于 app_wdf_wren
  input  wire         app_wdf_rdy,            // MIG 写数据 FIFO 就绪 (与 app_rdy 彼此独立!)
  input  wire [127:0] app_rd_data,            // MIG 返回的 128-bit 读数据
  input  wire         app_rd_data_valid       // MIG 读数据有效脉冲
);

  // ==========================================================================
  // 0. 常量定义与固定直连输出
  // ==========================================================================
  localparam [2:0] CMD_WRITE = 3'b000;            // MIG 7 Series Native 写命令码
  localparam [2:0] CMD_READ  = 3'b001;            // MIG 7 Series Native 读命令码
  localparam       REQ_W     = 1 + 27 + 16 + 128; // u_req_fifo 单项位宽 = 172 bits

  assign ram_err     = 1'b0;
  // 4:1 控制器模式 + 16-bit DDR2 + BL8 => 单笔 128-bit 写数据 1 拍传输完毕，app_wdf_end 与 wren 同步
  assign app_wdf_end = app_wdf_wren;

  // ==========================================================================
  // 1. init_calib_complete 跨时钟域同步 (mig_clk -> sys_clk)
  // ==========================================================================
  // 使用标准 2-FF ASYNC_REG 同步器将 75 MHz 域电平信号同步至 100 MHz 域，
  // 防止亚稳态传播，并在 DDR2 校准未完成前安全挂起 CPU 主存访问。
  (* ASYNC_REG = "TRUE" *) reg [1:0] calib_sync;
  always @(posedge sys_clk or posedge sys_rst) begin
    if (sys_rst) calib_sync <= 2'b00;
    else         calib_sync <= {calib_sync[0], init_calib_complete};
  end
  wire calib_done_sys = calib_sync[1];

  // ==========================================================================
  // 2. 双时钟 128-bit 异步 FIFO (零厂商原语，复用已验证 async_fifo.v)
  // ==========================================================================
  // - u_req_fifo (sys_clk 写 -> mig_clk 读): 16×172b，承载写请求与读缺失请求，保证严格顺序性；
  // - u_rsp_fifo (mig_clk 写 -> sys_clk 读): 8×128b，回传归属 CPU 的 128-bit 读行数据。
  wire             req_wr_en;
  wire [REQ_W-1:0] req_wr_data;
  wire             req_wr_full;
  wire             req_rd_en;
  wire [REQ_W-1:0] req_rd_data;
  wire             req_rd_empty;

  async_fifo #(
    .DATA_W (REQ_W),
    .ADDR_W (REQ_ADDR_W)
  ) u_req_fifo (
    .wr_clk       (sys_clk),
    .wr_rst       (sys_rst),
    .wr_en        (req_wr_en),
    .wr_data      (req_wr_data),
    .wr_full      (req_wr_full),
    .wr_ovf_pulse (),
    .rd_clk       (mig_clk),
    .rd_rst       (mig_rst),
    .rd_en        (req_rd_en),
    .rd_data      (req_rd_data),
    .rd_empty     (req_rd_empty)
  );

  wire         rsp_wr_en;
  wire         rsp_wr_full;
  wire         rsp_rd_en;
  wire [127:0] rsp_rd_data;
  wire         rsp_rd_empty;

  async_fifo #(
    .DATA_W (128),
    .ADDR_W (RSP_ADDR_W)
  ) u_rsp_fifo (
    .wr_clk       (mig_clk),
    .wr_rst       (mig_rst),
    .wr_en        (rsp_wr_en),
    .wr_data      (app_rd_data),
    .wr_full      (rsp_wr_full),
    .wr_ovf_pulse (),
    .rd_clk       (sys_clk),
    .rd_rst       (sys_rst),
    .rd_en        (rsp_rd_en),
    .rd_data      (rsp_rd_data),
    .rd_empty     (rsp_rd_empty)
  );

  // ==========================================================================
  // 3. sys_clk (100 MHz) 前端状态机 + 128-bit 读行缓冲 + Posted Write
  // ==========================================================================
  localparam [1:0]
    S_IDLE    = 2'd0, // 空闲/单拍应答态: 处理 Posted Write、rd_buf 命中直出或发射读缺失
    S_RD_WAIT = 2'd1, // 等待读回态: 阻塞等待 u_rsp_fifo 非空并在非空当拍发出 rsp_rd_en 弹出
    S_RD_DONE = 2'd2; // 读交付态: 将刚弹出的 128-bit 数据写入 rd_buf (非 DMA 区) 并返回目标字

  reg [1:0]   s_state;        // 100 MHz 前端状态机
  reg [1:0]   lane_r;         // 锁存本次读缺失请求的 32-bit 槽位索引 ram_addr[3:2] (0..3)
  reg [22:0]  req_line_r;     // 锁存本次读缺失请求的 16 B 行号 ram_addr[26:4]

  // 128-bit (4 字) 读行缓冲 (工作在 100 MHz sys_clk 域)
  // DMA 一致性防护:
  //   1) 75 MHz 侧每次提交 OV5640 Write DMA 都会翻转 dma_wr_tgl_mig；
  //   2) 100 MHz 侧经 dw_s1/dw_s2 (2-FF ASYNC_REG 消亚稳态) + dw_s3 (1-FF 异或边沿检测)
  //      产生单拍脉冲 dma_wr_inval_sys，立刻失效 rd_buf_valid 并阻止当拍命中与装填；
  //   3) 顶端 2 MiB DMA/FB 窗口 (ram_addr[26:21]==6'b111111) 本身亦永久绕过 rd_buf。
  reg                          rd_buf_valid;
  reg [22:0]                   rd_buf_line;
  reg [127:0]                  rd_buf_data;
  reg                          dma_wr_tgl_mig;
  (* ASYNC_REG = "TRUE" *) reg dw_s1;
  (* ASYNC_REG = "TRUE" *) reg dw_s2;
  reg                          dw_s3;
  wire                         dma_wr_inval_sys = dw_s2 ^ dw_s3;

  // 地址转换与 128-bit 读行缓冲命中判定:
  //   - in_lane    = ram_addr[3:2]  : 选择 16 B 行内的第 0/1/2/3 个 32-bit 字；
  //   - in_line    = ram_addr[26:4] : 128 MB 内共 2^23 个 16 B 行；
  //   - mig_addr_w = {1'b0, in_line, 3'b000}: 16-bit 宽 DDR2 每 16 B 占 8 个半字 (低 3 位恒 0)，
  //     23+3=26 位覆盖全部 64M 半字 (128 MB)，最高位补 0 对齐 27-bit MIG app_addr 端口!
  wire [1:0]   in_lane     = ram_addr[3:2];
  wire [22:0]  in_line     = ram_addr[26:4];
  wire         in_is_dma   = (ram_addr[26:21] == 6'b111111); // 0x87E0_0000 .. 0x87FF_FFFF
  wire [26:0]  mig_addr_w  = {1'b0, in_line, 3'b000};
  wire         rd_buf_hit  = rd_buf_valid && !dma_wr_inval_sys && !in_is_dma && (rd_buf_line == in_line);

  // 32-bit -> 128-bit 写拼装 (零数据移位开销):
  //   将 32-bit ram_wdata 直接复制 4 份铺满 128-bit，仅靠 16-bit 掩码 wmask_128 精准选通
  //   目标 4-byte 槽位 (MIG 掩码高有效屏蔽，故有效槽放 ~ram_wstrb，其余三槽全填 4'hF)。
  wire [127:0] wdata_128   = {4{ram_wdata}};
  wire [15:0]  wmask_128   = (in_lane == 2'd0) ? {12'hFFF, ~ram_wstrb} :
                             (in_lane == 2'd1) ? {8'hFF,   ~ram_wstrb, 4'hF} :
                             (in_lane == 2'd2) ? {4'hF,    ~ram_wstrb, 8'hFF} :
                                                 {~ram_wstrb, 12'hFFF};

  // 128-bit -> 32-bit 槽位切片: buf_lane_w 用于 S_IDLE 命中直出，rsp_lane_w 用于 S_RD_DONE 交付
  wire [31:0]  buf_lane_w  = (in_lane == 2'd0) ? rd_buf_data[ 31:  0] :
                             (in_lane == 2'd1) ? rd_buf_data[ 63: 32] :
                             (in_lane == 2'd2) ? rd_buf_data[ 95: 64] :
                                                 rd_buf_data[127: 96];

  wire [31:0]  rsp_lane_w  = (lane_r == 2'd0)  ? rsp_rd_data[ 31:  0] :
                             (lane_r == 2'd1)  ? rsp_rd_data[ 63: 32] :
                             (lane_r == 2'd2)  ? rsp_rd_data[ 95: 64] :
                                                 rsp_rd_data[127: 96];

  // 前端入队/出队组合控制:
  //   - `!ram_ack` 防止响应拍上游尚未撤销 ram_req 时被重复接收；
  //   - 写请求与读缺失共享 u_req_fifo，FIFO 满时自动反压 (不发 ack，CPU 侧自然等待)。
  wire sys_can_accept = (s_state == S_IDLE) && calib_done_sys && ram_req && !ram_ack;
  wire req_push_wr    = sys_can_accept &&  ram_we && !req_wr_full;
  wire req_push_rd    = sys_can_accept && !ram_we && !rd_buf_hit && !req_wr_full;

  assign req_wr_en    = req_push_wr || req_push_rd;
  assign req_wr_data  = {ram_we, mig_addr_w, wmask_128, wdata_128};
  assign rsp_rd_en    = (s_state == S_RD_WAIT) && !rsp_rd_empty;

  // 100 MHz 前端时序状态机: 负责 Posted Write 快速应答、128-bit 读行缓冲维护及读响应交付
  always @(posedge sys_clk or posedge sys_rst) begin
    if (sys_rst) begin
      s_state      <= S_IDLE;
      ram_ack      <= 1'b0;
      ram_rdata    <= 32'd0;
      lane_r       <= 2'd0;
      req_line_r   <= 23'd0;
      rd_buf_valid <= 1'b0;
      rd_buf_line  <= 23'd0;
      rd_buf_data  <= 128'd0;
      dw_s1        <= 1'b0;
      dw_s2        <= 1'b0;
      dw_s3        <= 1'b0;
    end
    else begin
      ram_ack <= 1'b0;
      // 跨时钟同步 75 MHz DMA 写翻转标志，检测任意跳变即立刻清零 rd_buf_valid
      dw_s1   <= dma_wr_tgl_mig;
      dw_s2   <= dw_s1;
      dw_s3   <= dw_s2;
      if (dma_wr_inval_sys) begin
        rd_buf_valid <= 1'b0;
      end

      case (s_state)
        // [S_IDLE] 接收 CPU 主存事务:
        //   1) 写事务: 队列未满即入队并 1 拍应答 (Posted Write)；若写地址命中 rd_buf 则立即作废之；
        //   2) 读命中 rd_buf: 1 拍直出 32-bit 槽位，零跨时钟域开销；
        //   3) 读缺失: 入队至同一 u_req_fifo (排在所有先序写之后) 并转 S_RD_WAIT 等待回传。
        S_IDLE: begin
          if (sys_can_accept) begin
            if (ram_we) begin
              // Posted Write: 只要 u_req_fifo 未满即刻入队并 1 拍应答；命中读行缓冲时失效
              if (!req_wr_full) begin
                if (rd_buf_hit) rd_buf_valid <= 1'b0;
                ram_ack <= 1'b1;
              end
            end
            else if (rd_buf_hit) begin
              // 128-bit 读行缓冲 100 MHz 侧 1 拍直出，免去跨时钟域与重复 MIG 突发
              ram_rdata <= buf_lane_w;
              ram_ack   <= 1'b1;
            end
            else if (!req_wr_full) begin
              // 读缺失入队至同一条 u_req_fifo (严格排在全部先序写之后)
              lane_r     <= in_lane;
              req_line_r <= in_line;
              s_state    <= S_RD_WAIT;
            end
          end
        end

        // [S_RD_WAIT] 等待 75 MHz 后端完成 MIG 读并将 128-bit 数据写入 u_rsp_fifo:
        //   async_fifo 为标准同步读出模式 (非 FWFT)，rsp_rd_en=1 于本拍上升沿将目标字驱动至
        //   rsp_rd_data，故下一拍转入 S_RD_DONE 锁存有效数据。
        S_RD_WAIT: begin
          if (!rsp_rd_empty) begin
            // rsp_rd_en=1 于本拍上升沿弹出 128-bit 数据，下拍进入 S_RD_DONE 锁存
            s_state <= S_RD_DONE;
          end
        end

        // [S_RD_DONE] 交付读回的 32-bit 目标字并按条件装填 128-bit 读行缓冲:
        //   仅当该行不属于顶端 2 MiB DMA/FB 窗 (req_line_r[22:17] != 6'b111111，即 PA[26:21])
        //   且本拍未收到 DMA 写失效脉冲时才缓存整行，确保后续同 16 B 行内 3 字 1 拍直出。
        S_RD_DONE: begin
          if ((req_line_r[22:17] != 6'b111111) && !dma_wr_inval_sys) begin
            rd_buf_valid <= 1'b1;
            rd_buf_line  <= req_line_r;
            rd_buf_data  <= rsp_rd_data;
          end
          ram_rdata    <= rsp_lane_w;
          ram_ack      <= 1'b1;
          s_state      <= S_IDLE;
        end

        default: s_state <= S_IDLE;
      endcase
    end
  end

  // ==========================================================================
  // 4. mig_clk (75 MHz) 后端状态机 (CPU / VGA Read DMA / OV5640 Write DMA 三路公平轮询 + UG586)
  // ==========================================================================
  localparam [2:0]
    M_IDLE     = 3'd0, // 空闲仲裁态: 轮询选择 VGA Read / CAM Write / CPU，DMA 当拍直接发射 MIG 命令
    M_LAUNCH   = 3'd1, // CPU 发射态: u_req_fifo 同步弹出后 1 拍在此解包并送往 MIG 命令/写数据口
    M_WRITE    = 3'd2, // MIG 写握手态: 独立等待 app_en&app_rdy 与 app_wdf_wren&app_wdf_rdy 均完成
    M_READ_CMD = 3'd3, // MIG 读命令态: CPU 单笔读保持 app_en=1 直至 app_rdy=1 接收读命令
    M_READ_DAT = 3'd4, // MIG 读数据态: 等待 CPU app_rd_data_valid 写入 u_rsp_fifo
    M_VGA_READ = 3'd5; // VGA 流水读突发态: 单轮最多连续发射 8 笔 128-bit 读并同步收回数据

  reg [2:0] m_state;        // 75 MHz 后端状态机
  reg       cmd_done;       // UG586 写命令通道 (app_en && app_rdy) 握手完成标志
  reg       wdf_done;       // UG586 写数据通道 (app_wdf_wren && app_wdf_rdy) 握手完成标志
  reg       m_rd_owner;     // 在途读突发归属: 0 = CPU (写 u_rsp_fifo), 1 = VGA Read DMA (M_VGA_READ)
  reg [3:0] vga_pending;    // VGA 当前已发往 MIG 且尚未收回数据的在途读数量 (1..8)
  reg [3:0] vga_batch_count;// 本轮仲裁已发射的 VGA 读计数 (上限 8 笔，届满后让出仲裁防饿死 CPU/CAM)
  reg [1:0] arb_ptr;        // 3 路公平轮询优先级指针: 0=VGA Read 优先, 1=CAM Write 优先, 2=CPU 优先

  // 解包从 u_req_fifo 弹出的 172-bit CPU 请求载荷
  wire         m_is_wr = req_rd_data[171];
  wire [26:0]  m_addr  = req_rd_data[170:144];
  wire [15:0]  m_wmask = req_rd_data[143:128];
  wire [127:0] m_wdata = req_rd_data[127:0];

  wire cpu_has_req = !req_rd_empty;
  wire vga_has_req = dma_rd_req;
  wire cam_has_req = dma_wr_req;
  wire idle_ok     = (m_state == M_IDLE) && init_calib_complete;

  // 3 路循环优先级组合仲裁器:
  //   仅在后端处于 M_IDLE 且 DDR2 校准完成后裁决；按 arb_ptr 旋转优先级
  //   (0: VGA->CAM->CPU, 1: CAM->CPU->VGA, 2: CPU->VGA->CAM)，满载下三路均分带宽绝不饿死。
  reg pick_vga, pick_cam, pick_cpu;
  always @(*) begin
    pick_vga = 1'b0;
    pick_cam = 1'b0;
    pick_cpu = 1'b0;
    if (idle_ok) begin
      case (arb_ptr)
        2'd0: begin
          if      (vga_has_req) pick_vga = 1'b1;
          else if (cam_has_req) pick_cam = 1'b1;
          else if (cpu_has_req) pick_cpu = 1'b1;
        end
        2'd1: begin
          if      (cam_has_req) pick_cam = 1'b1;
          else if (cpu_has_req) pick_cpu = 1'b1;
          else if (vga_has_req) pick_vga = 1'b1;
        end
        default: begin
          if      (cpu_has_req) pick_cpu = 1'b1;
          else if (vga_has_req) pick_vga = 1'b1;
          else if (cam_has_req) pick_cam = 1'b1;
        end
      endcase
    end
  end

  // 授权信号与读回数据分流:
  //   - CPU 读回写 u_rsp_fifo (受 !rsp_wr_full 保护)；
  //   - VGA DMA 读回直连 dma_rd_valid/dma_rd_data，零额外 FIFO 延迟。
  assign req_rd_en    = pick_cpu;
  wire take_vga_follow = (m_state == M_VGA_READ) && (!app_en || app_rdy) &&
                         dma_rd_req && (vga_batch_count < 4'd8);
  assign dma_rd_gnt   = pick_vga || take_vga_follow;
  assign dma_wr_gnt   = pick_cam;
  assign rsp_wr_en    = (m_state == M_READ_DAT) && !m_rd_owner && app_rd_data_valid && !rsp_wr_full;
  assign dma_rd_valid = (m_state == M_VGA_READ) && app_rd_data_valid;
  assign dma_rd_data  = app_rd_data;

  // 75 MHz MIG Native 主控状态机
  always @(posedge mig_clk or posedge mig_rst) begin
    if (mig_rst) begin
      m_state      <= M_IDLE;
      app_addr     <= 27'd0;
      app_cmd      <= CMD_READ;
      app_en       <= 1'b0;
      app_wdf_data <= 128'd0;
      app_wdf_mask <= 16'hFFFF;
      app_wdf_wren <= 1'b0;
      cmd_done     <= 1'b0;
      wdf_done     <= 1'b0;
      m_rd_owner     <= 1'b0;
      vga_pending    <= 4'd0;
      vga_batch_count <= 4'd0;
      arb_ptr        <= 2'd0;
      dma_wr_tgl_mig <= 1'b0;
    end
    else begin
      case (m_state)
        // --------------------------------------------------------------------
        // [M_IDLE] 3 路公平仲裁派发态
        //   - pick_vga: 直接装载 dma_rd_addr 并发起首笔 CMD_READ，轮转 arb_ptr<=1，进 M_VGA_READ；
        //   - pick_cam: 直接装载 dma_wr_* 并发起 CMD_WRITE，同时翻转 dma_wr_tgl_mig 失效
        //               100 MHz 侧 rd_buf，轮转 arb_ptr<=2，进 M_WRITE；
        //   - pick_cpu: 借本拍 req_rd_en=1 从 u_req_fifo 同步弹出请求，轮转 arb_ptr<=0，
        //               下拍在 M_LAUNCH 装载并向 MIG 发射。
        // --------------------------------------------------------------------
        M_IDLE: begin
          app_en       <= 1'b0;
          app_wdf_wren <= 1'b0;
          if (pick_vga) begin
            m_rd_owner <= 1'b1;
            vga_pending <= 4'd1;
            vga_batch_count <= 4'd1;
            arb_ptr    <= 2'd1;
            app_addr   <= dma_rd_addr;
            app_cmd    <= CMD_READ;
            app_en     <= 1'b1;
            m_state    <= M_VGA_READ;
          end
          else if (pick_cam) begin
            m_rd_owner     <= 1'b0;
            arb_ptr        <= 2'd2;
            dma_wr_tgl_mig <= ~dma_wr_tgl_mig;
            app_addr       <= dma_wr_addr;
            app_cmd      <= CMD_WRITE;
            app_en       <= 1'b1;
            app_wdf_data <= dma_wr_data;
            app_wdf_mask <= dma_wr_mask;
            app_wdf_wren <= 1'b1;
            cmd_done     <= 1'b0;
            wdf_done     <= 1'b0;
            m_state      <= M_WRITE;
          end
          else if (pick_cpu) begin
            // req_rd_en=1 于本拍上升沿弹出 CPU 请求，下拍在 M_LAUNCH 发射至 MIG
            m_rd_owner <= 1'b0;
            arb_ptr    <= 2'd0;
            m_state    <= M_LAUNCH;
          end
        end

        // --------------------------------------------------------------------
        // [M_VGA_READ] VGA 8 深度流水化 DDR2 读突发态 (根除高延迟下实板 VGA 欠载)
        //   - 当上一条读命令被接纳 (!app_en || app_rdy) 且 vga_dma 仍有请求且本轮未满 8 笔
        //     (vga_batch_count < 8) 时，通过 take_vga_follow 背靠背续发下一条读命令；
        //   - vga_pending 同步追踪“新发射 (+1)”与“MIG 返回数据 (-1)”，同拍收发时净变化 0；
        //   - 当最后一笔在途读返回且无后续续发 (vga_pending==1 && app_rd_data_valid && !take_vga_follow)
        //     时安全回到 M_IDLE，将仲裁机会公平轮转给 CAM/CPU。
        // --------------------------------------------------------------------
        M_VGA_READ: begin
          if (!app_en || app_rdy) begin
            app_en <= take_vga_follow;
            if (take_vga_follow) begin
              app_addr <= dma_rd_addr;
              app_cmd <= CMD_READ;
              vga_batch_count <= vga_batch_count + 4'd1;
            end
          end
          case ({take_vga_follow, app_rd_data_valid})
            2'b10: vga_pending <= vga_pending + 4'd1;
            2'b01: vga_pending <= vga_pending - 4'd1;
            default: ;
          endcase
          if ((vga_pending == 4'd1) && app_rd_data_valid && !take_vga_follow) begin
            app_en <= 1'b0;
            m_state <= M_IDLE;
          end
        end

        // --------------------------------------------------------------------
        // [M_LAUNCH] CPU 事务发射态 (承接 u_req_fifo 1 拍同步读出延迟)
        //   根据解包出的 m_is_wr 分别启动 MIG 写 (M_WRITE) 或 MIG 读 (M_READ_CMD)。
        // --------------------------------------------------------------------
        M_LAUNCH: begin
          app_addr <= m_addr;
          if (m_is_wr) begin
            app_cmd      <= CMD_WRITE;
            app_en       <= 1'b1;
            app_wdf_data <= m_wdata;
            app_wdf_mask <= m_wmask;
            app_wdf_wren <= 1'b1;
            cmd_done     <= 1'b0;
            wdf_done     <= 1'b0;
            m_state      <= M_WRITE;
          end
          else begin
            app_cmd <= CMD_READ;
            app_en  <= 1'b1;
            m_state <= M_READ_CMD;
          end
        end

        // --------------------------------------------------------------------
        // [M_WRITE] MIG 7 Series 双独立写通道握手态 (UG586 防死锁核心)
        //   为什么不能写成 `if (app_rdy && app_wdf_rdy)` 同时等待？
        //     MIG 的命令 FIFO (app_rdy) 与写数据 FIFO (app_wdf_rdy) 各自独立就绪、可能错拍拉高；
        //     若 app_rdy 先为 1 而继续保持 app_en=1 等待 app_wdf_rdy，MIG 会重复接收多条写命令！
        //   正确做法:
        //     - 哪一通道先握手成功，当拍立刻撤销其使能 (app_en<=0 或 app_wdf_wren<=0) 并记下
        //       cmd_done / wdf_done；
        //     - 当两通道均已握手 (允许同拍或分拍完成)，立刻回归 M_IDLE 进行下一笔仲裁。
        // --------------------------------------------------------------------
        M_WRITE: begin
          if (app_en && app_rdy) begin
            app_en   <= 1'b0;
            cmd_done <= 1'b1;
          end
          if (app_wdf_wren && app_wdf_rdy) begin
            app_wdf_wren <= 1'b0;
            wdf_done     <= 1'b1;
          end
          if ((cmd_done || (app_en && app_rdy)) &&
              (wdf_done || (app_wdf_wren && app_wdf_rdy))) begin
            m_state <= M_IDLE;
          end
        end

        // --------------------------------------------------------------------
        // [M_READ_CMD] MIG 读命令握手态
        //   保持 app_en=1 与 app_addr/CMD_READ 不变，直至 app_rdy=1 被 MIG 接收，
        //   随后撤销 app_en 并转入 M_READ_DAT 等待 DDR2 读潜伏期后的返回数据。
        // --------------------------------------------------------------------
        M_READ_CMD: begin
          if (app_en && app_rdy) begin
            app_en  <= 1'b0;
            m_state <= M_READ_DAT;
          end
        end

        // --------------------------------------------------------------------
        // [M_READ_DAT] MIG 128-bit 读数据回传态
        //   - m_rd_owner==1 (VGA DMA): 收到 app_rd_data_valid 当拍经组合 dma_rd_valid 直出，回 M_IDLE；
        //   - m_rd_owner==0 (CPU)    : 收到 app_rd_data_valid 且 !rsp_wr_full 时压入 u_rsp_fifo，回 M_IDLE。
        // --------------------------------------------------------------------
        M_READ_DAT: begin
          if (m_rd_owner) begin
            if (app_rd_data_valid) begin
              m_state <= M_IDLE;
            end
          end
          else if (app_rd_data_valid && !rsp_wr_full) begin
            // rsp_wr_en=1 于本拍上升沿写入 128-bit app_rd_data 到 u_rsp_fifo
            m_state <= M_IDLE;
          end
        end

        default: m_state <= M_IDLE;
      endcase
    end
  end

endmodule
