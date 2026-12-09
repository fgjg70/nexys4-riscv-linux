`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : mmio_subsys (基线一体化 MMIO 外设子系统 — 面向 core.v / tb_soc 兼容)
// 编码规范 : 纯 Verilog-2001/2005 (零厂商原语，兼容 Vivado 综合与 Icarus 仿真)
// ----------------------------------------------------------------------------
// 【模块定位 — 与完整 Linux-Ready SoC (rv32_soc.v) 外设总线的区别】
//   本模块是面向早期独立核包装层 rtl/cpu/core.v 以及裸机回归/跑分仿真台
//   (tb_soc / tb_sw) 的轻量一体化 MMIO 外设封装，直接挂接于 core.v 的无握手
//   ext_we / ext_re / ext_addr / ext_rdata 接口 (基址 0xA000_0000)：
//     - 对比完整 rv32_soc.v：完整 Linux SoC 通过 soc_bus 标准 req/ack/err 握手
//       总线分立挂接标准 SiFive CLINT (0x0200_0000)、PLIC (0x0C00_0000)、
//       NS16550A UART (0x1000_0000)、SPI/VGA/OV5640/GPIO/PS2；
//     - 本模块 mmio_subsys.v 专为无 Cache / 无 soc_bus 的轻量裸机测试保留向后兼容，
//       将精简 GPIO、64 位周期/定时器、单缓冲 8N1 UART 与类似 tohost 的测试签名钩子
//       (mark / done / result) 集成于一体，确保旧裸机软件与回归测试台零修改通过。
//
// 【寄存器映射 (全部常量宏定义于 rv32_defs.vh，基址 0xA000_0000，整字 32-bit 访问)】
//   0xA000_0000 (`MMIO_GPIO_OUT`,   W)   : 32 位 GPIO 输出寄存器
//   0xA000_0004 (`MMIO_GPIO_IN`,    R)   : 32 位 GPIO 输入直读
//   0xA000_0008 (`MMIO_CYCLE_LO`,   R)   : 64 位自由运行周期计数低 32 位
//   0xA000_000C (`MMIO_CYCLE_HI`,   R)   : 64 位自由运行周期计数高 32 位
//   0xA000_0010 (`MMIO_UART_TX`,    W)   : 写低 8 位启动 8N1 发送 (无 FIFO，先查 UART_STAT[0]==0)
//   0xA000_0014 (`MMIO_UART_STAT`,  R)   : [0]=tx_busy (1=发送移位中)
//   0xA000_0018 (`MMIO_UART_RX`,    R)   : [7:0]=rx_byte (读同时自动清零 rx_rdy)
//   0xA000_001C (`MMIO_UART_RSTAT`, R)   : [0]=rx_rdy (1=收到新字节待读)
//   0xA000_0020 (`MMIO_MARK`,       W)   : 跑分打点钩子 (写任意值产生单拍 mark 脉冲)
//   0xA000_0024 (`MMIO_RESULT`,     R/W) : 类 tohost 结束签名口 (写锁存 result 并拉高 done=1)
//   0xA000_0028 (`MMIO_MTIMECMP_LO`,R/W) : 64 位定时比较值低 32 位 (复位全 1)
//   0xA000_002C (`MMIO_MTIMECMP_HI`,R/W) : 64 位定时比较值高 32 位 (复位全 1)
//   0xA000_0030 (`MMIO_MTIME_LO`,   R)   : 复用 cycle_cnt[31:0]
//   0xA000_0034 (`MMIO_MTIME_HI`,   R)   : 复用 cycle_cnt[63:32]
//
// 【核心机制与时序契约】
//   1. 无 ack 握手 + 组合读回 (配合 core.v 外置 1 拍打拍寄存器)：
//      写操作在 we=1 当拍上升沿立即生效；读操作采用组合 always @(*) 零拍输出 rdata，
//      由 core.v 中的 ext_rdata_r 在下一时钟沿寄存，从而与片上同步 dmem 1 拍读时序严密对齐。
//   2. 同步复位设计：本模块全部 always @(posedge clk) 均采用高有效同步复位 (与 rv32_soc 独立
//      外设的异步复位风格区分)。
//   3. 寄存定时中断：irq_timer_r 打一拍寄存 (cycle_cnt >= mtimecmp)，与 clint.v 同理优化时序。
//
// 【UART RX 四状态接收状态机转移图】
//                    rxd_sync[2:1]==2'b10 (下降沿)
//     +----------+ --------------------------------> +----------+
//     | RX_IDLE  |                                   | RX_START | (等半位 BAUD_DIV>>1)
//     +----------+ <-------------------------------- +----------+
//        ^   ^          半位二次采样 != 0 (毛刺误触)      | 半位采样 == 0 (真起始位)
//        |   |                                            v
//        |   | rx_div==BAUD_DIV-1 (停止位中心)       +----------+
//        |   +---- 锁存 rx_byte, 置 rx_rdy/rx_done   | RX_DATA  | (采 8 位 LSB-first)
//        |                                           +----+-----+
//        |             +----------+                       | rx_bit==7 且满 1 位
//        +-------------| RX_STOP  |<----------------------+
//                      +----------+
// ============================================================================

module mmio_subsys #(
  parameter CLK_HZ  = 50_000_000,   // 系统时钟频率 (用于计算简易 UART 波特率分频)
  parameter BAUD_HZ = 115_200       // 简易 UART 波特率 (仿真时可调大加快串口回环验证)
)(
  // ---- 全局时钟与同步复位 ----
  input  wire        clk,           // 系统时钟
  input  wire        rst,           // 高有效同步复位

  // ---- 来自 core.v 的无握手外部 MMIO 总线接口 ----
  input  wire        we,            // 写使能 (高有效，单拍生效)
  input  wire        re,            // 读使能 (高有效，用于读 MMIO_UART_RX 时清 rx_rdy)
  input  wire [31:0] addr,          // 32 位字节地址 (与 rv32_defs.vh 中 MMIO_* 精确匹配)
  input  wire [31:0] wdata,         // 32 位写数据
  input  wire [3:0]  wstrb,         // 字节写使能 (端口保留以对齐 core.v，内部按 32-bit 整字写)
  output reg  [31:0] rdata,         // 组合读出数据 (由 core.v 外部打拍对齐 WB 段)

  // ---- 简易 GPIO 与 8N1 串口物理口 ----
  output reg  [31:0] gpio_out,      // 32 位通用输出口
  input  wire [31:0] gpio_in,       // 32 位通用输入口
  output wire        uart_txd,      // 串口发送脚 (空闲=1)
  input  wire        uart_rxd,      // 串口接收脚 (内部经 3-FF 同步与边沿检测)

  // ---- 仿真统计与类 tohost 观测钩子 (供 tb_soc / tb_sw 校验测试结果与性能) ----
  output wire [31:0] tx_byte_count, // 累计发送字节数统计
  output wire [31:0] rx_byte_count, // 累计接收字节数统计
  output reg         mark,          // 写 MMIO_MARK 产生的单拍打点脉冲 (供 TB 记录区间周期)
  output reg         done,          // 写 MMIO_RESULT 后置 1 并保持 (通知 TB 测试结束)
  output reg  [31:0] result,        // 写 MMIO_RESULT 锁存的 32 位返回签名 (类 tohost 退出码)

  // ---- 机器级定时中断输出 ----
  output wire        irq_timer      // 寄存电平输出 (cycle_cnt >= mtimecmp -> core.v irq_timer)
);

  // 单比特时钟周期数 (16-bit 满足常见波特率，如 50 MHz / 115200 = 434)
  localparam [15:0] BAUD_DIV = CLK_HZ / BAUD_HZ;

  // --------------------------------------------------------------------------
  // 全地址精确译码 (对照 rv32_defs.vh 基址 0xA000_0000 起的 14 个寄存器槽)
  // --------------------------------------------------------------------------
  wire sel_gpio_out    = (addr == `MMIO_GPIO_OUT);
  wire sel_gpio_in     = (addr == `MMIO_GPIO_IN);
  wire sel_cyc_lo      = (addr == `MMIO_CYCLE_LO);
  wire sel_cyc_hi      = (addr == `MMIO_CYCLE_HI);
  wire sel_uart_tx     = (addr == `MMIO_UART_TX);
  wire sel_uart_stat   = (addr == `MMIO_UART_STAT);
  wire sel_uart_rx     = (addr == `MMIO_UART_RX);
  wire sel_uart_rstat  = (addr == `MMIO_UART_RSTAT);
  wire sel_mark        = (addr == `MMIO_MARK);
  wire sel_result      = (addr == `MMIO_RESULT);
  wire sel_mtimecmp_lo = (addr == `MMIO_MTIMECMP_LO);
  wire sel_mtimecmp_hi = (addr == `MMIO_MTIMECMP_HI);
  wire sel_mtime_lo    = (addr == `MMIO_MTIME_LO);
  wire sel_mtime_hi    = (addr == `MMIO_MTIME_HI);

  // 常用写触发门控信号
  wire wr_gpio_out     = we && sel_gpio_out;
  wire wr_uart_tx      = we && sel_uart_tx;
  wire wr_mtimecmp_lo  = we && sel_mtimecmp_lo;
  wire wr_mtimecmp_hi  = we && sel_mtimecmp_hi;

  // --------------------------------------------------------------------------
  // 1. 跑分打点与类 tohost 结束签名观测寄存器 (mark / done / result)
  // --------------------------------------------------------------------------
  // mark 仅维持单拍脉冲便于 TB 多次抓取基准测试起点/终点；
  // done 一旦被软件写 MMIO_RESULT 置 1 即锁存至复位，向 TB 发出仿真停机信号。
  always @(posedge clk) begin
    if (rst) begin
      mark   <= 1'b0;
      done   <= 1'b0;
      result <= 32'd0;
    end
    else begin
      mark <= 1'b0;
      if (we && sel_mark) mark <= 1'b1;
      if (we && sel_result) begin
        result <= wdata;
        done   <= 1'b1;
      end
    end
  end

  // --------------------------------------------------------------------------
  // 2. 简易 32 位 GPIO 输出寄存器 (0xA000_0000)
  // --------------------------------------------------------------------------
  always @(posedge clk) begin
    if (rst)              gpio_out <= 32'h0;
    else if (wr_gpio_out) gpio_out <= wdata;
  end

  // --------------------------------------------------------------------------
  // 3. 64 位自由运行周期计数器 (同时作为 MMIO_CYCLE_* 与 MMIO_MTIME_* 时间源)
  // --------------------------------------------------------------------------
  reg [63:0] cycle_cnt;
  always @(posedge clk) begin
    if (rst) cycle_cnt <= 64'd0;
    else     cycle_cnt <= cycle_cnt + 64'd1;
  end

  // --------------------------------------------------------------------------
  // 4. 简易 64 位定时器比较器 (mtimecmp 复位全 1 防误触发，中断输出打一拍寄存)
  // --------------------------------------------------------------------------
  reg [63:0] mtimecmp;
  always @(posedge clk) begin
    if (rst) begin
      mtimecmp <= 64'hFFFF_FFFF_FFFF_FFFF;
    end
    else begin
      if (wr_mtimecmp_lo) mtimecmp[31:0]  <= wdata;
      if (wr_mtimecmp_hi) mtimecmp[63:32] <= wdata;
    end
  end

  reg irq_timer_r;
  always @(posedge clk) begin
    if (rst) irq_timer_r <= 1'b0;
    else     irq_timer_r <= (cycle_cnt >= mtimecmp);
  end
  assign irq_timer = irq_timer_r;

  // --------------------------------------------------------------------------
  // 5. 简易单缓冲 UART 发送引擎 (10-bit 8N1: Start=0, D0..D7 LSB-first, Stop=1)
  // --------------------------------------------------------------------------
  reg [9:0]  tx_frame;  // 锁存待发送的完整 10 位帧: {1'b1(Stop), byte[7:0], 1'b0(Start)}
  reg [3:0]  tx_idx;    // 当前发送位索引 (0..9)
  reg [15:0] tx_cnt;    // 单比特周期计数器 (0 .. BAUD_DIV-1)
  reg        tx_busy;   // 1 = 正在发送中，此时新的 wr_uart_tx 会被忽略 (软件须先查 STAT)
  reg        tx_line;   // 寄存输出线电平，空闲恒为 1

  always @(posedge clk) begin
    if (rst) begin
      tx_busy  <= 1'b0;
      tx_idx   <= 4'd0;
      tx_cnt   <= 16'd0;
      tx_frame <= 10'h3FF;
      tx_line  <= 1'b1;
    end
    else if (!tx_busy) begin
      tx_line <= 1'b1;
      if (wr_uart_tx) begin
        tx_frame <= {1'b1, wdata[7:0], 1'b0};
        tx_busy  <= 1'b1;
        tx_idx   <= 4'd0;
        tx_cnt   <= 16'd0;
      end
    end
    else begin
      // 逐位按 tx_idx 输出帧内容，每满 BAUD_DIV 拍切换下一位，发完第 9 位 (Stop) 退出
      tx_line <= tx_frame[tx_idx];
      if (tx_cnt == (BAUD_DIV - 16'd1)) begin
        tx_cnt <= 16'd0;
        if (tx_idx == 4'd9) tx_busy <= 1'b0;
        else                tx_idx  <= tx_idx + 4'd1;
      end
      else begin
        tx_cnt <= tx_cnt + 16'd1;
      end
    end
  end
  assign uart_txd = tx_line;

  // 仿真观测计数器：统计软件向 MMIO_UART_TX 写入的总次数
  reg [31:0] tx_cnt_bytes;
  always @(posedge clk) begin
    if (rst)             tx_cnt_bytes <= 32'd0;
    else if (wr_uart_tx) tx_cnt_bytes <= tx_cnt_bytes + 32'd1;
  end
  assign tx_byte_count = tx_cnt_bytes;

  // --------------------------------------------------------------------------
  // 6. 简易单缓冲 UART 接收引擎 (3-FF 同步 + 4 状态半位中心采样 FSM)
  // --------------------------------------------------------------------------
  localparam [1:0] RX_IDLE = 2'd0, RX_START = 2'd1, RX_DATA = 2'd2, RX_STOP = 2'd3;

  reg [2:0]  rxd_sync;  // 3 级同步移位链: [1:0] 消亚稳态，[2:1]==2'b10 提取同步下降沿
  reg [1:0]  rx_state;  // 4 状态接收 FSM
  reg [15:0] rx_div;    // 波特率位周期计数器
  reg [3:0]  rx_bit;    // 数据位序号 (0..7)
  reg [7:0]  rx_sh, rx_byte;  // 移位暂存器与已接收就绪锁存字节
  reg        rx_rdy;    // 1 = rx_byte 有效待读，CPU 读 MMIO_UART_RX 后自动清零
  reg        rx_done;   // 收完一字节产生的单拍脉冲 (驱动 rx_cnt_bytes 累加)

  always @(posedge clk) begin
    if (rst) begin
      rxd_sync <= 3'b111;
      rx_state <= RX_IDLE;
      rx_div   <= 16'd0;
      rx_bit   <= 4'd0;
      rx_sh    <= 8'd0;
      rx_byte  <= 8'd0;
      rx_rdy   <= 1'b0;
      rx_done  <= 1'b0;
    end
    else begin
      rxd_sync <= {rxd_sync[1:0], uart_rxd};
      rx_done  <= 1'b0;
      // 读清除语义：CPU 读取 MMIO_UART_RX 即消费当前字节
      if (rx_rdy && re && sel_uart_rx) rx_rdy <= 1'b0;

      case (rx_state)
        // [RX_IDLE] 监测同步后 uart_rxd 下降沿，进入起始位验证态
        RX_IDLE: begin
          if (rxd_sync[2:1] == 2'b10) begin
            rx_state <= RX_START;
            rx_div   <= 16'd0;
          end
        end
        // [RX_START] 延迟半个比特周期 (BAUD_DIV >> 1) 在起始位中点复检仍为 0，
        //   过滤短毛刺误触发；确认后以每整位间隔自动对准后续 D0..D7 中心
        RX_START: begin
          if (rx_div == (BAUD_DIV >> 1)) begin
            rx_div <= 16'd0;
            if (rxd_sync[2] == 1'b0) begin
              rx_state <= RX_DATA;
              rx_bit   <= 4'd0;
            end
            else begin
              rx_state <= RX_IDLE;
            end
          end
          else begin
            rx_div <= rx_div + 16'd1;
          end
        end
        // [RX_DATA] 每满 BAUD_DIV 拍右移采集 1 位 (LSB-first)，收满 8 位进 RX_STOP
        RX_DATA: begin
          if (rx_div == (BAUD_DIV - 16'd1)) begin
            rx_div <= 16'd0;
            rx_sh  <= {rxd_sync[2], rx_sh[7:1]};
            if (rx_bit == 4'd7) rx_state <= RX_STOP;
            else                rx_bit   <= rx_bit + 4'd1;
          end
          else begin
            rx_div <= rx_div + 16'd1;
          end
        end
        // [RX_STOP] 等待 1 个比特周期抵达停止位中心，提交 rx_byte 并置位 rx_rdy/rx_done
        RX_STOP: begin
          if (rx_div == (BAUD_DIV - 16'd1)) begin
            rx_div   <= 16'd0;
            rx_state <= RX_IDLE;
            rx_byte  <= rx_sh;
            rx_rdy   <= 1'b1;
            rx_done  <= 1'b1;
          end
          else begin
            rx_div <= rx_div + 16'd1;
          end
        end
        default: rx_state <= RX_IDLE;
      endcase
    end
  end

  // 仿真观测计数器：统计串口成功接收的字节总数
  reg [31:0] rx_cnt_bytes;
  always @(posedge clk) begin
    if (rst)          rx_cnt_bytes <= 32'd0;
    else if (rx_done) rx_cnt_bytes <= rx_cnt_bytes + 32'd1;
  end
  assign rx_byte_count = rx_cnt_bytes;

  // --------------------------------------------------------------------------
  // 7. 组合读回多路器 (0 拍延迟，配合 core.v 内部的 ext_rdata_r 形成标准 1 拍读)
  // --------------------------------------------------------------------------
  always @(*) begin
    rdata = 32'h0;
    if      (sel_gpio_in)     rdata = gpio_in;
    else if (sel_cyc_lo)      rdata = cycle_cnt[31:0];
    else if (sel_cyc_hi)      rdata = cycle_cnt[63:32];
    else if (sel_uart_stat)   rdata = {31'b0, tx_busy};
    else if (sel_uart_rx)     rdata = {24'b0, rx_byte};
    else if (sel_uart_rstat)  rdata = {31'b0, rx_rdy};
    else if (sel_result)      rdata = result;
    else if (sel_mtimecmp_lo) rdata = mtimecmp[31:0];
    else if (sel_mtimecmp_hi) rdata = mtimecmp[63:32];
    else if (sel_mtime_lo)    rdata = cycle_cnt[31:0];
    else if (sel_mtime_hi)    rdata = cycle_cnt[63:32];
  end

endmodule
