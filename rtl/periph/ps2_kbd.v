`timescale 1ns/1ps

// ============================================================================
// 模块名称 : ps2_kbd (双向 PS/2 键盘控制器, Altera PS/2 IP 寄存器兼容)
// 编码规范 : 纯 Verilog-2001/2005 (零厂商原语，兼容 Vivado 综合与 Icarus 仿真)
// ----------------------------------------------------------------------------
// 【模块定位】
//   挂接于 soc_bus 的 0x1000_5000 .. 0x1000_5FFF 地址窗口，电平中断接入 PLIC
//   Source 5，物理开漏接口连接 Digilent Nexys 4 DDR 板载 USB-HID -> PS/2
//   桥接芯片 PIC24FJ128GB106 (PS2_CLK=F4, PS2_DATA=B2, 开漏 + 上拉)。
//   100% 兼容主线 Linux 零补丁驱动 drivers/input/serio/altera_ps2.c：
//     Device Tree : compatible = "altr,ps2-1.0"; reg = <0x10005000 0x10>;
//     Linux 驱动链: altera_ps2 -> serio -> atkbd -> Linux TTY / 桌面输入子系统！
//
// 【寄存器映射 (基址 0x1000_5000，按 addr[7:2] 译码，32-bit 访存)】
//   +0x00 DATA    (R/W):
//     读 (弹出 1 字节):
//       - 若 RX FIFO 非空，弹出队头字节并返回：
//           [ 7: 0] DATA   = 最旧接收字节 (扫描码或键盘响应 0xFA/0xAA 等)
//           [15]    RVALID = 1 (数据有效标志)
//           [31:16] RAVAIL = 弹出“前”FIFO 中可用字节数 (1..16)
//           【极其关键的 Linux 驱动契约】：altera_ps2.c 中断处理函数使用
//             `while ((status = readl(base)) & 0xffff0000)` 轮询读取字节；
//             如果返回弹出“后”的剩余字节数，当 FIFO 仅剩最后 1 字节时 RAVAIL=0，
//             驱动会直接退出循环从而吞掉最后一个扫描码！返回弹出前 rx_count 完美对齐！
//       - 若 RX FIFO 为空，返回 32'h0000_0000 (RAVAIL=0, RVALID=0)。
//     写 (压入 4 字节 TX FIFO，受 wstrb[0] 门控):
//       将 wdata[7:0] 入队，由硬件状态机自动完成 PS/2 Host-to-Device 完整发送序列
//       (如 Linux atkbd 发送 0xFF Reset、0xF2 Read ID、0xED 控制 Caps/Num LED)；
//       若 TX FIFO 已满 (4 字节且本拍未出队)，置位 CONTROL[10] CE 错误标志。
//   +0x04 CONTROL (R/W):
//     [0]  RE      (R/W, wstrb[0]): RX 中断使能 (1 = 允许拉高 irq_o)
//     [8]  RI      (RO)           : RX 中断挂起状态 (= ctrl_re && rx_nonemp)
//     [9]  TX_BUSY (RO)           : 发送忙状态 (状态机非 IDLE 或 TX FIFO 非空)
//     [10] CE      (RO, 写清零)   : 通信错误标志 (TX FIFO 满/设备超时/无 ACK)；
//                                   对 CONTROL 的任意写操作均清零 CE。
//
// 【核心机制与设计指标】
//   1. 两级 ASYNC_REG 同步 + 4 拍一致性滞回毛刺滤波：
//      PS/2 时钟与数据线完全异步于 100 MHz 主时钟，先经 2-FF (* ASYNC_REG = "TRUE" *)
//      消除亚稳态，再经 4 拍移位寄存器做全 1/全 0 一致性滤波 (滤除 <=30 ns 窄毛刺与
//      开漏上升沿振铃)，提取干净的单拍下降沿脉冲 clk_fall。
//   2. RX 奇校验 + 停止位严格检验与 500 us 防卡死看门狗：
//      每帧 11 位 (Start=0, D0..D7 LSB-first, 奇校验位 P, Stop=1)，仅当 Stop==1 且
//      (^rx_shift ^ rx_par)==1 时才入队 RX FIFO；若帧中途超过 500 us 未见时钟下降沿
//      (如热插拔断帧)，rx_to_cnt 归零自动复位 rx_bit_cnt 防止后续永久错位。
//   3. 20 ms TX 看门狗 (面向 PIC24F USB-HID -> PS/2 桥接芯片)：
//      Nexys 4 DDR 板载 PIC24F 桥需把 PS/2 命令翻译成 USB HID 报文，响应比纯机械
//      PS/2 键盘慢；20 ms 看门狗既给足 PIC24F 响应裕量，又保证未插键盘时不会死锁状态机。
//   4. 分布式 LUTRAM FIFO：
//      16B RX FIFO 与 4B TX FIFO 的写端口拆分为独立无异步复位的 always @(posedge clk) 块，
//      综合直接推断为 Artix-7 分布式 LUTRAM，彻底消除存储体异步复位扇出。
//
// 【7 状态双向 PS/2 收发状态机转移图】
//                 +--------------------------------------------------------------+
//                 | (任意 TX 等待态超时 timer==0 -> 置 CE, 释放总线返回 IDLE)      |
//                 v                                                              |
//     +-------------------------+   tx_start_pop (TX非空且rx_bit_cnt==0)         |
//     |        ST_IDLE          |----------------------------------------+       |
//     | clk_oe=0, dat_oe=0      |                                        |       |
//     | 监听 clk_fall 收 11-bit  |                                        v       |
//     | 500us rx_to_cnt 防卡死   |                               +---------------+
//     +-------------------------+                               | ST_TX_INHIBIT |
//                 ^                                             | 拉低CLK>=105us|
//                 | clk_f && dat_f (双线释放空闲)               +-------+-------+
//                 |                                                     | timer==0
//       +---------+---------+                                           v (拉低DATA起始位)
//       |   ST_TX_RELEASE   |                                   +---------------+
//       | clk_oe=0,dat_oe=0 |                                   |  ST_TX_START  |
//       | 等待设备释放双线   |                                   | 保持2us建立时间|
//       +---------+---------+                                   +-------+-------+
//                 ^                                                     | timer==0
//                 | 第11个clk_fall (采ACK: dat_f!=0 置CE)               v (释放CLK, RTS)
//       +---------+---------+                                   +---------------+
//       |     ST_TX_ACK     |                                   |ST_TX_WAIT_CLK |
//       | clk_oe=0,dat_oe=0 |                                   |  等待clk_f==1 |
//       | 等待设备拉低 ACK  |                                   +-------+-------+
//       +---------+---------+                                           | clk_f==1
//                 ^                                                     v
//                 | 第10个clk_fall (tx_bit_cnt==9, 释放DATA发Stop=1) +-----------+
//                 +-------------------------------------------------|ST_TX_SHIFT|
//                                                                   |clk_fall发 |
//                                                                   |D0..D7+Par |
//                                                                   +-----------+
//
// 【时序与握手契约】
//   - 标准 soc_bus 单拍 req/ack 握手 (do_req = req && !ack)，所有寄存器读写固定 1 拍应答。
//   - 高有效异步复位 (posedge rst)：开漏使能均清零 (释放双线高阻)，同步/滤波器复位全 1。
// ============================================================================

module ps2_kbd #(
  parameter INHIBIT_CYCLES    = 10500,    // 105 us @ 100 MHz (PS/2 规范要求主机拉低 CLK >= 100 us)
  parameter TIMEOUT_CYCLES    = 2000000,  // 20 ms @ 100 MHz TX 看门狗 (兼容 PIC24F USB-HID 桥响应裕量)
  parameter RX_TIMEOUT_CYCLES = 50000     // 500 us @ 100 MHz RX 帧间防卡死看门狗 (仿真可按比例缩小)
)(
  // ---- 全局时钟与复位 (sys_clk 域，典型 100 MHz) ----
  input  wire        clk,         // 系统主时钟
  input  wire        rst,         // 高有效异步复位

  // ---- soc_bus 32-bit 从设备握手接口 (单拍应答) ----
  input  wire        req,         // 事务请求有效 (soc_bus 译码 0x1000_5xxx)
  input  wire        we,          // 写使能 (1=写，0=读)
  input  wire [31:0] addr,        // 字节地址 (addr[7:2]: 0=DATA, 1=CONTROL)
  input  wire [31:0] wdata,       // 32 位写数据
  input  wire [3:0]  wstrb,       // 4 位字节写使能
  output reg         ack,         // 事务完成应答 (单拍高脉冲)
  output reg  [31:0] rdata,       // 32 位读出数据

  // ---- 中断请求输出 ----
  output wire        irq_o,       // PLIC Source 5 电平中断 (= ctrl_re && !rx_empty)

  // ---- 开漏 PS/2 物理口 (顶层三态: oe=1 驱动 0，oe=0 释放高阻由上拉拉高) ----
  input  wire        ps2_clk_i,   // PS2_CLK 引脚采样输入 (异步)
  output reg         ps2_clk_oe,  // PS2_CLK 下拉使能 (1=拉低时钟线，0=释放)
  input  wire        ps2_dat_i,   // PS2_DATA 引脚采样输入 (异步)
  output reg         ps2_dat_oe   // PS2_DATA 下拉使能 (1=拉低数据线，0=释放)
);

  // 拉低 DATA 起始位后、释放 CLK 前的保持周期：实板 200 拍 (2 us @ 100 MHz)，仿真小参数自动缩为 2 拍
  localparam START_HOLD_CYCLES = (INHIBIT_CYCLES > 32) ? 200 : 2;

  // --------------------------------------------------------------------------
  // 7 状态双向 PS/2 状态机编码
  // --------------------------------------------------------------------------
  localparam [2:0] ST_IDLE           = 3'd0;  // 空闲监听 Device->Host 接收；空闲且 TX 非空则切发送
  localparam [2:0] ST_TX_INHIBIT     = 3'd1;  // Host->Device 第 1 步：拉低 CLK >= 100 us 抑制设备
  localparam [2:0] ST_TX_START       = 3'd2;  // Host->Device 第 2 步：拉低 DATA 作为 Start=0 并保持建立时间
  localparam [2:0] ST_TX_WAIT_CLK_HI = 3'd3;  // Host->Device 第 3 步：释放 CLK 后等上拉回高，防伪下降沿
  localparam [2:0] ST_TX_SHIFT       = 3'd4;  // Host->Device 第 4 步：随设备 CLK 下降沿送 D0..D7 + Par + Stop
  localparam [2:0] ST_TX_ACK         = 3'd5;  // Host->Device 第 5 步：第 11 个下降沿采样设备 ACK (DATA==0)
  localparam [2:0] ST_TX_RELEASE     = 3'd6;  // Host->Device 第 6 步：等待设备彻底释放 CLK/DATA 回归双高

  // --------------------------------------------------------------------------
  // 2-FF ASYNC_REG 同步器 + 4 拍毛刺一致性滤波器
  // --------------------------------------------------------------------------
  // ASYNC_REG 属性保证两级同步寄存器紧邻布局在同一 Slice，防止亚稳态传播至滤波器
  (* ASYNC_REG = "TRUE" *) reg [1:0] clk_sync;
  (* ASYNC_REG = "TRUE" *) reg [1:0] dat_sync;
  reg [3:0] clk_filt_sr;  // PS2_CLK 连续 4 拍历史移位窗口
  reg [3:0] dat_filt_sr;  // PS2_DATA 连续 4 拍历史移位窗口
  reg       clk_f;        // 滤波后稳定 PS2_CLK 电平
  reg       clk_f_d;      // clk_f 延迟 1 拍，用于提取单拍下降沿
  reg       dat_f;        // 滤波后稳定 PS2_DATA 电平

  wire [3:0] clk_sr_next = {clk_filt_sr[2:0], clk_sync[1]};
  wire [3:0] dat_sr_next = {dat_filt_sr[2:0], dat_sync[1]};
  wire       clk_fall    = clk_f_d && !clk_f;   // 干净的单拍 PS2_CLK 下降沿脉冲

  // --------------------------------------------------------------------------
  // 16 字节 RX FIFO 与 4 字节 TX FIFO (由独立无复位 always 块综合为 LUTRAM)
  // --------------------------------------------------------------------------
  reg [7:0] rx_fifo [0:15];
  reg [3:0] rx_wr_ptr;
  reg [3:0] rx_rd_ptr;
  reg [4:0] rx_count;     // 0..16，直接填充 DATA 寄存器的 RAVAIL 字段

  reg [7:0] tx_fifo [0:3];
  reg [1:0] tx_wr_ptr;
  reg [1:0] tx_rd_ptr;
  reg [2:0] tx_count;     // 0..4

  // --------------------------------------------------------------------------
  // 控制/状态、RX 移位与 TX 状态机寄存器
  // --------------------------------------------------------------------------
  reg       ctrl_re;      // CONTROL[0]: RX 中断使能
  reg       ce_flag;      // CONTROL[10]: 通信/超时/溢出错误标志 (写 CONTROL 清零)

  reg [3:0]  rx_bit_cnt;  // 当前 RX 帧位索引: 0=等起始位, 1..8=D0..D7, 9=奇校验, 10=停止位
  reg [7:0]  rx_shift;    // RX 8 位数据移位缓冲 (LSB-first)
  reg        rx_par;      // 锁存接收到的第 10 位奇校验位
  reg [19:0] rx_to_cnt;   // 500 us RX 帧间看门狗倒计时器 (20-bit 最大 1,048,575 拍 > 50,000)

  reg [2:0]  state;       // 7 状态双向 FSM 当前状态
  reg [8:0]  tx_shift;    // 9 位发送移位寄存器: {odd_parity, data[7:0]}，LSB 先出
  reg [3:0]  tx_bit_cnt;  // TX 已发位数计数 (0..8 发 9 位，9 发停止位释放 DATA)
  reg [21:0] timer;       // 通用超时/延时倒计时器 (22-bit 最大 ~4.19M 拍 > 20 ms @ 100 MHz)

  // --------------------------------------------------------------------------
  // MMIO 事务解码、RX 帧合法性校验与 TX 出队判据组合逻辑
  // --------------------------------------------------------------------------
  wire       do_req    = req && !ack;
  wire       off_data  = (addr[7:2] == 6'd0);                     // +0x00 DATA
  wire       off_ctrl  = (addr[7:2] == 6'd1);                     // +0x04 CONTROL
  wire       rx_nonemp = (rx_count != 5'd0);
  wire       rx_pop    = do_req && !we && off_data && rx_nonemp;  // 读 DATA 且非空 -> 弹出
  wire       tx_push   = do_req &&  we && off_data && wstrb[0];   // 写 DATA 低字节 -> 入队 TX
  wire       tx_busy   = (state != ST_IDLE) || (tx_count != 3'd0);

  // RX 帧完整性校验 (在 ST_IDLE 第 11 个下降沿评估)：
  //   1) 停止位必须为高电平 (dat_f == 1'b1)；
  //   2) 8 位数据与 1 位校验位异或和必须为 1 (标准 PS/2 奇校验: 9 位中 1 的个数为奇数)；
  //   3) RX FIFO 未满 (< 16) 时产生 rx_push 写入 LUTRAM。
  wire       rx_frame_done = (state == ST_IDLE) && clk_fall && (rx_bit_cnt == 4'd10);
  wire       rx_frame_ok   = rx_frame_done && (dat_f == 1'b1) && ((^rx_shift ^ rx_par) == 1'b1);
  wire       rx_push       = rx_frame_ok && (rx_count < 5'd16);

  // TX FIFO 出队条件：必须位于 ST_IDLE、TX FIFO 非空且当前不在接收半帧 (rx_bit_cnt==0)，
  // 防止主机强行拉低 CLK 截断键盘正在发送的扫描码帧。
  wire       tx_start_pop  = (state == ST_IDLE) && (tx_count != 3'd0) && (rx_bit_cnt == 4'd0);
  wire [7:0] tx_head_byte  = tx_fifo[tx_rd_ptr];
  // 计算奇校验位：若 tx_head_byte 有偶数个 1 (^==0)，则校验位补 1 凑成奇数个 1
  wire       tx_head_par   = ~(^tx_head_byte);

  // PLIC Source 5 电平中断：允许中断且 RX FIFO 至少有 1 字节可读
  assign irq_o = ctrl_re && rx_nonemp;

  // --------------------------------------------------------------------------
  // 独立同步写块 (无异步复位 -> 综合推断 Xilinx 分布式 LUTRAM)
  // --------------------------------------------------------------------------
  // 为什么单独拆出此 always 块？
  //   若将数组写入放在带 posedge rst 的主块中，Vivado 无法映射到 LUTRAM (RAM32X1D)，
  //   被迫展开为 160 个触发器并挂接全局复位网络；拆出后零复位扇出、面积更小且时序更优。
  always @(posedge clk) begin
    if (rx_push) begin
      rx_fifo[rx_wr_ptr] <= rx_shift;
    end
    if (tx_push && (tx_count < 3'd4)) begin
      tx_fifo[tx_wr_ptr] <= wdata[7:0];
    end
  end

  // --------------------------------------------------------------------------
  // 主时序块：同步滤波、MMIO 响应、双 FIFO 指针维护与 7 状态 PS/2 协议引擎
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ack         <= 1'b0;
      rdata       <= 32'd0;
      // PS/2 总线空闲为高电平，同步器与滤波器全部复位为全 1，避免复位释放首拍误触发下降沿
      clk_sync    <= 2'b11;
      dat_sync    <= 2'b11;
      clk_filt_sr <= 4'hF;
      dat_filt_sr <= 4'hF;
      clk_f       <= 1'b1;
      clk_f_d     <= 1'b1;
      dat_f       <= 1'b1;

      rx_wr_ptr   <= 4'd0;
      rx_rd_ptr   <= 4'd0;
      rx_count    <= 5'd0;

      tx_wr_ptr   <= 2'd0;
      tx_rd_ptr   <= 2'd0;
      tx_count    <= 3'd0;

      ctrl_re     <= 1'b0;
      ce_flag     <= 1'b0;

      rx_bit_cnt  <= 4'd0;
      rx_shift    <= 8'd0;
      rx_par      <= 1'b0;
      rx_to_cnt   <= 20'd0;

      state       <= ST_IDLE;
      tx_shift    <= 9'd0;
      tx_bit_cnt  <= 4'd0;
      timer       <= 22'd0;
      ps2_clk_oe  <= 1'b0;  // 复位释放开漏总线，禁止误拉低键盘时钟或数据线
      ps2_dat_oe  <= 1'b0;
    end
    else begin
      ack <= do_req;

      // ---- 1. 物理信号 2-FF 同步与 4 拍滞回毛刺滤波 ----
      // 仅当连续 4 个同步采样全为 1 或全为 0 时才更新 clk_f/dat_f，中间抖动保持原态
      clk_sync    <= {clk_sync[0], ps2_clk_i};
      dat_sync    <= {dat_sync[0], ps2_dat_i};
      clk_filt_sr <= clk_sr_next;
      dat_filt_sr <= dat_sr_next;
      clk_f_d     <= clk_f;
      if (clk_sr_next == 4'b1111)      clk_f <= 1'b1;
      else if (clk_sr_next == 4'b0000) clk_f <= 1'b0;
      if (dat_sr_next == 4'b1111)      dat_f <= 1'b1;
      else if (dat_sr_next == 4'b0000) dat_f <= 1'b0;

      // ---- 2. MMIO 读写响应 (100% 对齐 Linux altera_ps2.c 寄存器布局) ----
      if (do_req) begin
        if (we) begin
          rdata <= 32'd0;
          if (off_ctrl) begin
            // 写 CONTROL：低字节更新 RE，同时按 Altera 规范清零错误标志 CE
            if (wstrb[0]) ctrl_re <= wdata[0];
            ce_flag <= 1'b0;
          end
          else if (off_data && wstrb[0]) begin
            // 写 DATA 但 4 字节 TX FIFO 已满且未在同拍腾空 -> 报告发送溢出错误 CE
            if (tx_count == 3'd4 && !tx_start_pop) begin
              ce_flag <= 1'b1;
            end
          end
        end
        else begin
          if (off_data) begin
            if (rx_nonemp) begin
              // 格式: [31:16]=RAVAIL(弹出前 rx_count, >=1), [15]=RVALID(1), [14:8]=0, [7:0]=DATA
              rdata <= {11'd0, rx_count, 1'b1, 7'd0, rx_fifo[rx_rd_ptr]};
            end
            else begin
              rdata <= 32'd0;
            end
          end
          else if (off_ctrl) begin
            // 格式: [10]=CE, [9]=TX_BUSY, [8]=RI(irq_o), [7:1]=0, [0]=RE
            rdata <= {21'd0, ce_flag, tx_busy, irq_o, 7'd0, ctrl_re};
          end
          else begin
            rdata <= 32'd0;
          end
        end
      end

      // ---- 3. 16 字节 RX FIFO 并发入队/出队指针与计数更新 ----
      if (rx_push) begin
        rx_wr_ptr <= rx_wr_ptr + 4'd1;
      end
      if (rx_pop) begin
        rx_rd_ptr <= rx_rd_ptr + 4'd1;
      end
      case ({rx_push, rx_pop})
        2'b10:   rx_count <= rx_count + 5'd1;
        2'b01:   rx_count <= rx_count - 5'd1;
        default: ;
      endcase

      // ---- 4. 4 字节 TX FIFO 并发入队/出队指针与计数更新 ----
      if (tx_push && (tx_count < 3'd4)) begin
        tx_wr_ptr <= tx_wr_ptr + 2'd1;
      end
      if (tx_start_pop) begin
        tx_rd_ptr <= tx_rd_ptr + 2'd1;
      end
      case ({(tx_push && (tx_count < 3'd4)), tx_start_pop})
        2'b10:   tx_count <= tx_count + 3'd1;
        2'b01:   tx_count <= tx_count - 3'd1;
        default: ;
      endcase

      // ---- 5. 7 状态双向 PS/2 收发协议状态机 ----
      case (state)
        // [状态 0: ST_IDLE] 总线释放态，默认执行 Device-to-Host 接收；
        //   当且仅当 TX FIFO 有待发命令且当前不在半帧接收中 (rx_bit_cnt==0) 时转入发送流程。
        ST_IDLE: begin
          ps2_clk_oe <= 1'b0;
          ps2_dat_oe <= 1'b0;

          if (tx_start_pop) begin
            // 发起 Host-to-Device：装载 {奇校验, 数据}，拉低 PS2_CLK >= 105 us 抑制设备
            tx_shift   <= {tx_head_par, tx_head_byte};
            ps2_clk_oe <= 1'b1;
            ps2_dat_oe <= 1'b0;
            timer      <= INHIBIT_CYCLES[21:0];
            state      <= ST_TX_INHIBIT;
          end
          else if (clk_fall) begin
            // Device-to-Host：PS/2 规范要求主机在 PS2_CLK 下降沿采样 PS2_DATA
            case (rx_bit_cnt)
              4'd0: begin
                // 位 0 = Start bit (必须为 0)；检测成功后启动 500 us 帧间看门狗
                if (dat_f == 1'b0) begin
                  rx_bit_cnt <= 4'd1;
                  rx_to_cnt  <= RX_TIMEOUT_CYCLES[19:0];
                end
              end
              4'd1, 4'd2, 4'd3, 4'd4, 4'd5, 4'd6, 4'd7, 4'd8: begin
                // 位 1..8 = D0..D7 (LSB 先到，右移进入 rx_shift 最高位)
                rx_shift   <= {dat_f, rx_shift[7:1]};
                rx_bit_cnt <= rx_bit_cnt + 4'd1;
                rx_to_cnt  <= RX_TIMEOUT_CYCLES[19:0];
              end
              4'd9: begin
                // 位 9 = 奇校验位，暂存至 rx_par 待第 10 位一起校验
                rx_par     <= dat_f;
                rx_bit_cnt <= 4'd10;
                rx_to_cnt  <= RX_TIMEOUT_CYCLES[19:0];
              end
              4'd10: begin
                // 位 10 = Stop bit：停止位与奇校验已在组合逻辑 rx_push 完成并同拍写 LUTRAM，
                // 此处复位位计数器和看门狗，准备接收下一字节
                rx_bit_cnt <= 4'd0;
                rx_to_cnt  <= 20'd0;
              end
              default: begin
                rx_bit_cnt <= 4'd0;
                rx_to_cnt  <= 20'd0;
              end
            endcase
          end
          else if (rx_bit_cnt != 4'd0) begin
            // 500 us RX 看门狗：若帧中途长时间无后续时钟，丢弃残帧恢复对齐
            if (rx_to_cnt == 20'd0) begin
              rx_bit_cnt <= 4'd0;
            end
            else begin
              rx_to_cnt <= rx_to_cnt - 20'd1;
            end
          end
        end

        // [状态 1: ST_TX_INHIBIT] 保持拉低 PS2_CLK 满 INHIBIT_CYCLES (105 us)，
        //   计时归零后先拉低 PS2_DATA 作为 Start bit=0，再转入 ST_TX_START。
        ST_TX_INHIBIT: begin
          ps2_clk_oe <= 1'b1;
          ps2_dat_oe <= 1'b0;
          if (timer == 22'd0) begin
            ps2_dat_oe <= 1'b1; // 拉低 DATA 作为 Start bit = 0
            timer      <= START_HOLD_CYCLES[21:0];
            state      <= ST_TX_START;
          end
          else begin
            timer <= timer - 22'd1;
          end
        end

        // [状态 2: ST_TX_START] 同时拉低 CLK 与 DATA 保持 START_HOLD_CYCLES (2 us)
        //   建立时间，随后释放 CLK (发出标准 Request-to-Send) 并装入 20 ms 看门狗。
        ST_TX_START: begin
          ps2_clk_oe <= 1'b1;
          ps2_dat_oe <= 1'b1;
          if (timer == 22'd0) begin
            ps2_clk_oe <= 1'b0; // 释放 CLK (Request-to-Send)
            timer      <= TIMEOUT_CYCLES[21:0];
            state      <= ST_TX_WAIT_CLK_HI;
          end
          else begin
            timer <= timer - 22'd1;
          end
        end

        // [状态 3: ST_TX_WAIT_CLK_HI] 等待上拉电阻将 PS2_CLK 真正拉高并通过同步/滤波
        //   (clk_f==1) 后才允许检测设备生成的时钟下降沿，防止残留低电平触发误移位；
        //   若 20 ms 超时 (如外部短路或异常)，置 CE 释放总线回归 ST_IDLE。
        ST_TX_WAIT_CLK_HI: begin
          ps2_clk_oe <= 1'b0;
          ps2_dat_oe <= 1'b1;
          if (clk_f == 1'b1) begin
            tx_bit_cnt <= 4'd0;
            timer      <= TIMEOUT_CYCLES[21:0];
            state      <= ST_TX_SHIFT;
          end
          else if (timer == 22'd0) begin
            ce_flag    <= 1'b1;
            ps2_dat_oe <= 1'b0;
            state      <= ST_IDLE;
          end
          else begin
            timer <= timer - 22'd1;
          end
        end

        // [状态 4: ST_TX_SHIFT] 由键盘/PIC24F 桥产生 PS2_CLK：主机在每个时钟下降沿更新
        //   DATA (设备将在随后的上升沿采样)。前 9 个下降沿依次送出 D0..D7 与奇校验位，
        //   第 10 个下降沿释放 DATA 输出 Stop bit=1 并转入 ST_TX_ACK；20 ms 超时置 CE 退出。
        ST_TX_SHIFT: begin
          ps2_clk_oe <= 1'b0;
          if (clk_fall) begin
            timer <= TIMEOUT_CYCLES[21:0];
            if (tx_bit_cnt < 4'd9) begin
              // 依次发送 D0..D7 与奇校验位 (开漏逻辑: 待发 bit=0 -> oe=1 拉低, bit=1 -> oe=0 释放)
              ps2_dat_oe <= ~tx_shift[0];
              tx_shift   <= {1'b1, tx_shift[8:1]};
              tx_bit_cnt <= tx_bit_cnt + 4'd1;
            end
            else begin
              // 第 10 个下降沿: 释放 DATA 发送 Stop bit = 1，等待设备第 11 个时钟的 ACK
              ps2_dat_oe <= 1'b0;
              state      <= ST_TX_ACK;
            end
          end
          else if (timer == 22'd0) begin
            ce_flag    <= 1'b1;
            ps2_dat_oe <= 1'b0;
            state      <= ST_IDLE;
          end
          else begin
            timer <= timer - 22'd1;
          end
        end

        // [状态 5: ST_TX_ACK] 双线全释放，等待设备发出第 11 个时钟下降沿并拉低 DATA=0 应答；
        //   若采到 dat_f!=0 (NACK) 或 20 ms 超时则置位 CE，否则转入 ST_TX_RELEASE。
        ST_TX_ACK: begin
          ps2_clk_oe <= 1'b0;
          ps2_dat_oe <= 1'b0;
          if (clk_fall) begin
            // 第 11 个下降沿: 设备应已将 DATA 拉低作为 ACK
            if (dat_f != 1'b0) begin
              ce_flag <= 1'b1;
            end
            timer <= TIMEOUT_CYCLES[21:0];
            state <= ST_TX_RELEASE;
          end
          else if (timer == 22'd0) begin
            ce_flag <= 1'b1;
            state   <= ST_IDLE;
          end
          else begin
            timer <= timer - 22'd1;
          end
        end

        // [状态 6: ST_TX_RELEASE] 等待设备完成 ACK 周期并释放 CLK/DATA 回归空闲高电平
        //   (clk_f && dat_f)，避免立即返回 ST_IDLE 时将 ACK 尾沿误识别为新 RX 帧的起始位。
        ST_TX_RELEASE: begin
          ps2_clk_oe <= 1'b0;
          ps2_dat_oe <= 1'b0;
          if (clk_f && dat_f) begin
            state <= ST_IDLE;
          end
          else if (timer == 22'd0) begin
            ce_flag <= 1'b1;
            state   <= ST_IDLE;
          end
          else begin
            timer <= timer - 22'd1;
          end
        end

        // 防御性兜底：异常状态编码安全释放开漏双线并回归 ST_IDLE
        default: begin
          ps2_clk_oe <= 1'b0;
          ps2_dat_oe <= 1'b0;
          state      <= ST_IDLE;
        end
      endcase
    end
  end

endmodule
