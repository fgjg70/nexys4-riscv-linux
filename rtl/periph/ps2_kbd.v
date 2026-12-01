`timescale 1ns/1ps

// ============================================================================
// ps2_kbd.v — 双向 PS/2 键盘控制器 (纯 Verilog-2001)
// ----------------------------------------------------------------------------
// 面向 Digilent Nexys 4 DDR 板载 USB-HID -> PS/2 桥接芯片 (PIC24FJ128GB106):
//   - PS2_CLK  (F4, 开漏 + 上拉)
//   - PS2_DATA (B2, 开漏 + 上拉)
// 100% 兼容主线 Linux 零补丁驱动 drivers/input/serio/altera_ps2.c:
//   Device Tree: compatible = "altr,ps2-1.0"; reg = <0x10005000 0x10>;
//   PLIC Source 5 (电平中断: irq_o = ctrl_re && (rx_count != 0))
// ----------------------------------------------------------------------------
// 寄存器映射 (基址 0x1000_5000, 32-bit 访存):
//   +0x00 DATA    (RW):
//     读: 若 RX FIFO 非空，弹出 1 字节并返回:
//         [ 7: 0] DATA   = 最旧接收字节
//         [15]    RVALID = 1 (数据有效)
//         [31:16] RAVAIL = 弹出前 FIFO 中可用字节数 (>= 1, 满足 altera_ps2.c
//                          `while ((status = readl(base)) & 0xffff0000)` 契约!)
//         若 RX FIFO 为空，返回 32'h0000_0000。
//     写: 将 wdata[7:0] 压入 4 字节 TX FIFO，硬件自动执行 PS/2 Host-to-Device 帧发送
//         (拉低 CLK >= 100us -> 拉低 DATA 起始位 -> 释放 CLK -> 8 位数据 + 奇校验 + 停止位 -> 采样设备 ACK)。
//   +0x04 CONTROL (RW):
//     [0]  RE      (RW): RX 中断使能 (1=允许 irq_o)
//     [8]  RI      (RO): RX 中断挂起 (RE && !rx_empty)
//     [9]  TX_BUSY (RO): TX 发送引擎忙或 TX FIFO 非空
//     [10] CE      (RO, 写 CONTROL 清零): 主机发送错误标志 (超时或无设备 ACK)
// ============================================================================

module ps2_kbd #(
  parameter INHIBIT_CYCLES    = 10500,    // 105 us @ 100 MHz (PS/2 规范要求 >= 100 us)
  parameter TIMEOUT_CYCLES    = 2000000,  // 20 ms @ 100 MHz TX 看门狗 (兼容 PIC24F USB-HID->PS/2 桥响应裕量)
  parameter RX_TIMEOUT_CYCLES = 50000     // 500 us @ 100 MHz RX 帧间防卡死看门狗
)(
  input  wire        clk,
  input  wire        rst,

  // 32-bit soc_bus 从设备接口
  input  wire        req,
  input  wire        we,
  input  wire [31:0] addr,
  input  wire [31:0] wdata,
  input  wire [3:0]  wstrb,
  output reg         ack,
  output reg  [31:0] rdata,

  // PLIC Source 5 电平中断
  output wire        irq_o,

  // 开漏 PS/2 物理口 (oe=1 驱动 0, oe=0 高阻上拉)
  input  wire        ps2_clk_i,
  output reg         ps2_clk_oe,
  input  wire        ps2_dat_i,
  output reg         ps2_dat_oe
);

  localparam START_HOLD_CYCLES = (INHIBIT_CYCLES > 32) ? 200 : 2;

  // ---- 状态机编码 ----
  localparam [2:0] ST_IDLE           = 3'd0;
  localparam [2:0] ST_TX_INHIBIT     = 3'd1;
  localparam [2:0] ST_TX_START       = 3'd2;
  localparam [2:0] ST_TX_WAIT_CLK_HI = 3'd3;
  localparam [2:0] ST_TX_SHIFT       = 3'd4;
  localparam [2:0] ST_TX_ACK         = 3'd5;
  localparam [2:0] ST_TX_RELEASE     = 3'd6;

  // ---- 2-FF ASYNC_REG 同步器 + 4 拍毛刺一致性滤波 ----
  (* ASYNC_REG = "TRUE" *) reg [1:0] clk_sync;
  (* ASYNC_REG = "TRUE" *) reg [1:0] dat_sync;
  reg [3:0] clk_filt_sr;
  reg [3:0] dat_filt_sr;
  reg       clk_f;
  reg       clk_f_d;
  reg       dat_f;

  wire [3:0] clk_sr_next = {clk_filt_sr[2:0], clk_sync[1]};
  wire [3:0] dat_sr_next = {dat_filt_sr[2:0], dat_sync[1]};
  wire       clk_fall    = clk_f_d && !clk_f;

  // ---- 16 字节 RX FIFO ----
  reg [7:0] rx_fifo [0:15];
  reg [3:0] rx_wr_ptr;
  reg [3:0] rx_rd_ptr;
  reg [4:0] rx_count;

  // ---- 4 字节 TX FIFO ----
  reg [7:0] tx_fifo [0:3];
  reg [1:0] tx_wr_ptr;
  reg [1:0] tx_rd_ptr;
  reg [2:0] tx_count;

  // ---- 控制/状态寄存器 ----
  reg       ctrl_re;
  reg       ce_flag;

  // ---- RX 移位寄存器与看门狗 ----
  reg [3:0]  rx_bit_cnt;
  reg [7:0]  rx_shift;
  reg        rx_par;
  reg [19:0] rx_to_cnt;

  // ---- TX 状态机寄存器 ----
  reg [2:0]  state;
  reg [8:0]  tx_shift;    // {odd_parity, data[7:0]}
  reg [3:0]  tx_bit_cnt;
  reg [21:0] timer;

  wire       do_req    = req && !ack;
  wire       off_data  = (addr[7:2] == 6'd0);
  wire       off_ctrl  = (addr[7:2] == 6'd1);
  wire       rx_nonemp = (rx_count != 5'd0);
  wire       rx_pop    = do_req && !we && off_data && rx_nonemp;
  wire       tx_push   = do_req &&  we && off_data && wstrb[0];
  wire       tx_busy   = (state != ST_IDLE) || (tx_count != 3'd0);

  // RX 字节接收完成条件 (ST_IDLE 下第 11 个下降沿, 停止位=1 且奇校验通过)
  wire       rx_frame_done = (state == ST_IDLE) && clk_fall && (rx_bit_cnt == 4'd10);
  wire       rx_frame_ok   = rx_frame_done && (dat_f == 1'b1) && ((^rx_shift ^ rx_par) == 1'b1);
  wire       rx_push       = rx_frame_ok && (rx_count < 5'd16);

  // TX FIFO 出队条件 (ST_IDLE 且未处于 RX 帧接收中)
  wire       tx_start_pop  = (state == ST_IDLE) && (tx_count != 3'd0) && (rx_bit_cnt == 4'd0);
  wire [7:0] tx_head_byte  = tx_fifo[tx_rd_ptr];
  wire       tx_head_par   = ~(^tx_head_byte);

  assign irq_o = ctrl_re && rx_nonemp;

  // 独立同步写块，确保综合为分布式 LUTRAM (零异步复位扇出)
  always @(posedge clk) begin
    if (rx_push) begin
      rx_fifo[rx_wr_ptr] <= rx_shift;
    end
    if (tx_push && (tx_count < 3'd4)) begin
      tx_fifo[tx_wr_ptr] <= wdata[7:0];
    end
  end

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ack         <= 1'b0;
      rdata       <= 32'd0;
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
      ps2_clk_oe  <= 1'b0;
      ps2_dat_oe  <= 1'b0;
    end
    else begin
      ack <= do_req;

      // ---- 1. 物理信号同步与毛刺滤波 ----
      clk_sync    <= {clk_sync[0], ps2_clk_i};
      dat_sync    <= {dat_sync[0], ps2_dat_i};
      clk_filt_sr <= clk_sr_next;
      dat_filt_sr <= dat_sr_next;
      clk_f_d     <= clk_f;
      if (clk_sr_next == 4'b1111)      clk_f <= 1'b1;
      else if (clk_sr_next == 4'b0000) clk_f <= 1'b0;
      if (dat_sr_next == 4'b1111)      dat_f <= 1'b1;
      else if (dat_sr_next == 4'b0000) dat_f <= 1'b0;

      // ---- 2. MMIO 读写响应 ----
      if (do_req) begin
        if (we) begin
          rdata <= 32'd0;
          if (off_ctrl) begin
            if (wstrb[0]) ctrl_re <= wdata[0];
            ce_flag <= 1'b0;
          end
          else if (off_data && wstrb[0]) begin
            if (tx_count == 3'd4 && !tx_start_pop) begin
              ce_flag <= 1'b1;
            end
          end
        end
        else begin
          if (off_data) begin
            if (rx_nonemp) begin
              rdata <= {11'd0, rx_count, 1'b1, 7'd0, rx_fifo[rx_rd_ptr]};
            end
            else begin
              rdata <= 32'd0;
            end
          end
          else if (off_ctrl) begin
            rdata <= {21'd0, ce_flag, tx_busy, irq_o, 7'd0, ctrl_re};
          end
          else begin
            rdata <= 32'd0;
          end
        end
      end

      // ---- 3. RX FIFO 并发入队/出队指针更新 ----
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

      // ---- 4. TX FIFO 并发入队/出队指针更新 ----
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

      // ---- 5. PS/2 收发状态机 ----
      case (state)
        ST_IDLE: begin
          ps2_clk_oe <= 1'b0;
          ps2_dat_oe <= 1'b0;

          if (tx_start_pop) begin
            // 发起 Host-to-Device: 拉低 PS2_CLK 至少 100 us
            tx_shift   <= {tx_head_par, tx_head_byte};
            ps2_clk_oe <= 1'b1;
            ps2_dat_oe <= 1'b0;
            timer      <= INHIBIT_CYCLES[21:0];
            state      <= ST_TX_INHIBIT;
          end
          else if (clk_fall) begin
            // Device-to-Host: 在 PS2_CLK 下降沿采样 PS2_DATA
            case (rx_bit_cnt)
              4'd0: begin
                if (dat_f == 1'b0) begin
                  rx_bit_cnt <= 4'd1;
                  rx_to_cnt  <= RX_TIMEOUT_CYCLES[19:0];
                end
              end
              4'd1, 4'd2, 4'd3, 4'd4, 4'd5, 4'd6, 4'd7, 4'd8: begin
                rx_shift   <= {dat_f, rx_shift[7:1]};
                rx_bit_cnt <= rx_bit_cnt + 4'd1;
                rx_to_cnt  <= RX_TIMEOUT_CYCLES[19:0];
              end
              4'd9: begin
                rx_par     <= dat_f;
                rx_bit_cnt <= 4'd10;
                rx_to_cnt  <= RX_TIMEOUT_CYCLES[19:0];
              end
              4'd10: begin
                // 停止位与奇校验检查已在 rx_push 组合逻辑完成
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
            if (rx_to_cnt == 20'd0) begin
              rx_bit_cnt <= 4'd0;
            end
            else begin
              rx_to_cnt <= rx_to_cnt - 20'd1;
            end
          end
        end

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

        ST_TX_SHIFT: begin
          ps2_clk_oe <= 1'b0;
          if (clk_fall) begin
            timer <= TIMEOUT_CYCLES[21:0];
            if (tx_bit_cnt < 4'd9) begin
              // 依次发送 D0..D7 与奇校验位 (开漏: bit=0 -> oe=1, bit=1 -> oe=0)
              ps2_dat_oe <= ~tx_shift[0];
              tx_shift   <= {1'b1, tx_shift[8:1]};
              tx_bit_cnt <= tx_bit_cnt + 4'd1;
            end
            else begin
              // 第 10 个下降沿: 释放 DATA 发送 Stop bit = 1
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

        default: begin
          ps2_clk_oe <= 1'b0;
          ps2_dat_oe <= 1'b0;
          state      <= ST_IDLE;
        end
      endcase
    end
  end

endmodule
