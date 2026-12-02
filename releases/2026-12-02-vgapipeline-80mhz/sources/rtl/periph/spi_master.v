`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// spi_master.v — 双视图 microSD SPI 主控制器 (纯 Verilog-2001)
//   - 0x1000_1000..0x1000_100F (addr[8]=0): 兼容简化寄存器视图 + 板级 SD_CD_N / SD_RESET
//   - 0x1000_1100..0x1000_117F (addr[8]=1): 标准 SiFive sifive,spi0 兼容视图
//       (直连 Linux 主线 drivers/spi/spi-sifive.c + mmc_spi -> /dev/mmcblk0!)
// ----------------------------------------------------------------------------
// 视图 A — 兼容/板级控制视图 (addr[8] == 0):
//   +0x000 DATA : 写压入 TX FIFO (自动置 Mode 0 / MSB / 全双工); 读返回 rx_last 并弹出 RX
//   +0x004 STAT : [0]=BUSY (移位中或 TX 非空), [1]=SD_CD_N(0=插卡), [2]=DONE_IRQ(W1C)
//   +0x008 CTRL : [0]=CS_N(1->OFF, 0->HOLD), [1]=SD_RESET(低有效上电,复位=0), [2]=LEG_IRQ_EN
//   +0x00C DIV  : [11:0] 传统半周期分频 (= sckdiv + 1)
//
// 视图 B — 标准 SiFive sifive,spi0 视图 (addr[8] == 1, 8 字节 TX/RX FIFO):
//   +0x100 SCKDIV  : [11:0] f_sck = f_clk / (2 * (sckdiv + 1))
//   +0x104 SCKMODE : [1]=CPOL, [0]=CPHA (完整支持 SPI Mode 0/1/2/3)
//   +0x110 CSID    : [0]=0 (单片选 microSD)
//   +0x114 CSDEF   : [0]=片选空闲电平 (复位=1)
//   +0x118 CSMODE  : [1:0]=0(AUTO) / 2(HOLD) / 3(OFF)
//   +0x128 DELAY0  : [23:16]=sckcs, [7:0]=cssck
//   +0x12C DELAY1  : [23:16]=interxfr, [7:0]=intercs
//   +0x140 FMT     : [1:0]=proto, [2]=endian(0=MSB,1=LSB), [3]=dir(0=全双工,1=仅TX丢弃RX),
//                    [19:16]=len(1..8, 复位=8)
//   +0x148 TXDATA  : W 写入 TX FIFO; R 返回 {[31]=full, 31'd0}
//   +0x14C RXDATA  : R 弹出 RX FIFO 并返回 {[31]=empty, 23'd0, data[7:0]}
//   +0x150 TXMARK  : [2:0] TX 水位阈值 (IP[0] = (tx_eff_cnt < txmark))
//   +0x154 RXMARK  : [2:0] RX 水位阈值 (IP[1] = (rx_cnt > rxmark))
//   +0x160 FCTRL   : 0 (无 XIP)
//   +0x164 FFMT    : 0
//   +0x170 IE      : [0]=txwm_ie, [1]=rxwm_ie
//   +0x174 IP      : [0]=txwm_ip, [1]=rxwm_ip (只读电平状态)
// ============================================================================

module spi_master #(
  parameter [15:0] DEFAULT_DIV = 16'd125
)(
  input  wire        clk,
  input  wire        rst,

  input  wire        req,
  input  wire        we,
  input  wire [31:0] addr,
  input  wire [31:0] wdata,
  input  wire [3:0]  wstrb,
  output reg         ack,
  output reg  [31:0] rdata,

  // microSD 物理引脚 (SPI 模式: CMD=MOSI, DAT0=MISO, DAT3=CS_N)
  output reg         spi_sck,
  output reg         spi_mosi,
  input  wire        spi_miso,
  output wire        spi_cs_n,
  output reg         sd_reset,
  input  wire        sd_cd_n,

  output wire        irq_o
);

  localparam [11:0] INIT_SCKDIV = (DEFAULT_DIV == 16'd0)
                                  ? 12'd0
                                  : (DEFAULT_DIV[11:0] - 12'd1);

  // ---- SiFive sifive,spi0 配置与状态寄存器 ----
  reg [11:0] sckdiv;
  reg [1:0]  sckmode;         // [1]=pol, [0]=pha
  reg        csdef;           // 复位=1 (高电平空闲)
  reg [1:0]  csmode;          // 0=AUTO, 2=HOLD, 3=OFF
  reg [15:0] delay0_cfg;      // {sckcs[7:0], cssck[7:0]}
  reg [15:0] delay1_cfg;      // {interxfr[7:0], intercs[7:0]}
  reg [1:0]  fmt_proto;
  reg        fmt_endian;      // 0=MSB-first, 1=LSB-first
  reg        fmt_dir;         // 0=RX/FullDuplex, 1=TX-only (不写入 RX FIFO)
  reg [3:0]  fmt_len;         // 1..8 (复位=8)
  reg [2:0]  txmark;
  reg [2:0]  rxmark;
  reg        ie_txwm;
  reg        ie_rxwm;

  // ---- 传统兼容视图中断与卡槽同步 ----
  reg        leg_irq_en;
  reg        leg_irq_pend;
  (* ASYNC_REG = "TRUE" *) reg sd_cd_s1;
  (* ASYNC_REG = "TRUE" *) reg sd_cd_s2;

  // ---- 8 字节 TX FIFO 与 8 字节 RX FIFO ----
  reg [7:0]  tx_fifo [0:7];
  reg [2:0]  tx_rd;
  reg [2:0]  tx_wr;
  reg [3:0]  tx_cnt;

  reg [7:0]  rx_fifo [0:7];
  reg [2:0]  rx_rd;
  reg [2:0]  rx_wr;
  reg [3:0]  rx_cnt;
  reg [7:0]  rx_last;

  // ---- 移位引擎状态 ----
  reg        busy;
  reg [11:0] div_cnt;
  reg [2:0]  bit_cnt;
  reg        phase;           // 0=前半拍, 1=后半拍
  reg [7:0]  tx_sh;
  reg [7:0]  rx_sh;
  reg        sh_pol;
  reg        sh_pha;
  reg        sh_endian;
  reg        sh_dir;

  wire       is_sifive = addr[8];
  wire [6:0] off       = addr[6:0];
  wire       do_req    = req && !ack;

  wire       tx_full   = (tx_cnt == 4'd8);
  wire       tx_empty  = (tx_cnt == 4'd0);
  wire       rx_full   = (rx_cnt == 4'd8);
  wire       rx_empty  = (rx_cnt == 4'd0);

  // tx_eff_cnt 计入移位器内正在发送的字节，确保 txmark=1 时最后一个字节完整发完才报 TXWM
  wire [3:0] tx_eff_cnt = tx_cnt + (busy ? 4'd1 : 4'd0);
  wire       ip_txwm    = (tx_eff_cnt < {1'b0, txmark});
  wire       ip_rxwm    = (rx_cnt > {1'b0, rxmark});

  wire       cs_active  = (csmode == 2'd2) || ((csmode == 2'd0) && (busy || !tx_empty));
  assign     spi_cs_n   = cs_active ? ~csdef : csdef;

  assign     irq_o      = (leg_irq_en && leg_irq_pend) ||
                          (ie_txwm && ip_txwm) ||
                          (ie_rxwm && ip_rxwm);

  // FIFO 并发推进判据 (在 posedge 同步精确计算 tx_cnt / rx_cnt)
  wire tx_push_req = do_req && we && !tx_full && (
                       (!is_sifive && (off == 7'h00)) ||
                       ( is_sifive && (off == 7'h48)));
  wire tx_pop_req  = !busy && !tx_empty;

  wire shift_tick  = busy && (div_cnt == 12'd0);
  wire shift_done  = shift_tick && phase && (bit_cnt == 3'd0);
  wire [7:0] done_rx_byte = sh_pha
                            ? (sh_endian ? {spi_miso, rx_sh[7:1]} : {rx_sh[6:0], spi_miso})
                            : rx_sh;
  wire rx_push_req = shift_done && !sh_dir && !rx_full;
  wire rx_pop_req  = do_req && !we && !rx_empty && (
                       (!is_sifive && (off == 7'h00)) ||
                       ( is_sifive && (off == 7'h4C)));

  // 启动一字节时的长度归一化 (1..8 bits, 默认 8)
  wire [3:0] eff_len     = (fmt_len == 4'd0 || fmt_len > 4'd8) ? 4'd8 : fmt_len;
  wire [7:0] tx_head     = tx_fifo[tx_rd];
  wire [7:0] tx_msb_load = tx_head << (4'd8 - eff_len);

  integer fi;
  initial begin
    for (fi = 0; fi < 8; fi = fi + 1) begin
      tx_fifo[fi] = 8'd0;
      rx_fifo[fi] = 8'd0;
    end
  end

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ack          <= 1'b0;
      rdata        <= 32'd0;
      sckdiv       <= INIT_SCKDIV;
      sckmode      <= 2'b00;
      csdef        <= 1'b1;
      csmode       <= 2'd0;         // AUTO (空闲时 spi_cs_n = csdef = 1)
      delay0_cfg   <= 16'h0101;
      delay1_cfg   <= 16'h0001;
      fmt_proto    <= 2'd0;
      fmt_endian   <= 1'b0;
      fmt_dir      <= 1'b0;
      fmt_len      <= 4'd8;
      txmark       <= 3'd0;
      rxmark       <= 3'd0;
      ie_txwm      <= 1'b0;
      ie_rxwm      <= 1'b0;
      leg_irq_en   <= 1'b0;
      leg_irq_pend <= 1'b0;
      sd_cd_s1     <= 1'b1;
      sd_cd_s2     <= 1'b1;
      sd_reset     <= 1'b0;         // Nexys 4 DDR SD_RESET 低有效使能卡槽供电
      tx_rd        <= 3'd0;
      tx_wr        <= 3'd0;
      tx_cnt       <= 4'd0;
      rx_rd        <= 3'd0;
      rx_wr        <= 3'd0;
      rx_cnt       <= 4'd0;
      rx_last      <= 8'hFF;
      busy         <= 1'b0;
      div_cnt      <= 12'd0;
      bit_cnt      <= 3'd0;
      phase        <= 1'b0;
      tx_sh        <= 8'hFF;
      rx_sh        <= 8'hFF;
      sh_pol       <= 1'b0;
      sh_pha       <= 1'b0;
      sh_endian    <= 1'b0;
      sh_dir       <= 1'b0;
      spi_sck      <= 1'b0;
      spi_mosi     <= 1'b1;
    end
    else begin
      ack      <= do_req;
      sd_cd_s1 <= sd_cd_n;
      sd_cd_s2 <= sd_cd_s1;

      // ---- 1. TX FIFO 写入与计数维护 ----
      if (tx_push_req) begin
        tx_fifo[tx_wr] <= wdata[7:0];
        tx_wr          <= tx_wr + 3'd1;
      end
      if (tx_pop_req) begin
        tx_rd <= tx_rd + 3'd1;
      end
      case ({tx_push_req, tx_pop_req})
        2'b10:   tx_cnt <= tx_cnt + 4'd1;
        2'b01:   tx_cnt <= tx_cnt - 4'd1;
        default: tx_cnt <= tx_cnt;
      endcase

      // ---- 2. RX FIFO 写入与计数维护 ----
      if (rx_push_req) begin
        rx_fifo[rx_wr] <= done_rx_byte;
        rx_wr          <= rx_wr + 3'd1;
      end
      if (rx_pop_req) begin
        rx_rd <= rx_rd + 3'd1;
      end
      case ({rx_push_req, rx_pop_req})
        2'b10:   rx_cnt <= rx_cnt + 4'd1;
        2'b01:   rx_cnt <= rx_cnt - 4'd1;
        default: rx_cnt <= rx_cnt;
      endcase

      // ---- 3. 寄存器读写译码 (兼容视图 + SiFive sifive,spi0 视图) ----
      if (do_req) begin
        if (we) begin
          rdata <= 32'd0;
          if (!is_sifive) begin
            case (off)
              7'h00: begin
                // 兼容视图单字节发射自动锁定 Mode 0 / MSB / 全双工 / 8-bit
                sckmode    <= 2'b00;
                fmt_endian <= 1'b0;
                fmt_dir    <= 1'b0;
                fmt_len    <= 4'd8;
              end
              7'h04: begin
                if (wdata[2]) leg_irq_pend <= 1'b0;
              end
              7'h08: begin
                csdef      <= 1'b1;
                csmode     <= wdata[0] ? 2'd3 : 2'd2; // 1=OFF(CS高), 0=HOLD(CS低)
                sd_reset   <= wdata[1];
                leg_irq_en <= wdata[2];
              end
              7'h0C: begin
                sckdiv <= (wdata[11:0] == 12'd0) ? 12'd0 : (wdata[11:0] - 12'd1);
              end
              default: ;
            endcase
          end
          else begin
            case (off)
              7'h00: sckdiv <= wdata[11:0];
              7'h04: begin
                sckmode <= wdata[1:0];
                if (!busy) spi_sck <= wdata[1];
              end
              7'h10: ; // CSID: 固定 0 (单卡槽)
              7'h14: csdef  <= wdata[0];
              7'h18: csmode <= wdata[1:0];
              7'h28: delay0_cfg <= {wdata[23:16], wdata[7:0]};
              7'h2C: delay1_cfg <= {wdata[23:16], wdata[7:0]};
              7'h40: begin
                fmt_proto  <= wdata[1:0];
                fmt_endian <= wdata[2];
                fmt_dir    <= wdata[3];
                fmt_len    <= wdata[19:16];
              end
              7'h48: ; // TXDATA: 已由 tx_push_req 压入 TX FIFO
              7'h50: txmark <= wdata[2:0];
              7'h54: rxmark <= wdata[2:0];
              7'h60: ; // FCTRL: 无 XIP，忽略写 0
              7'h64: ; // FFMT
              7'h70: begin
                ie_txwm <= wdata[0];
                ie_rxwm <= wdata[1];
              end
              default: ;
            endcase
          end
        end
        else begin
          if (!is_sifive) begin
            case (off)
              7'h00:   rdata <= {24'd0, rx_last};
              7'h04:   rdata <= {29'd0, leg_irq_pend, sd_cd_s2, (busy || !tx_empty)};
              7'h08:   rdata <= {29'd0, leg_irq_en, sd_reset, spi_cs_n};
              7'h0C:   rdata <= {19'd0, ({1'b0, sckdiv} + 13'd1)};
              default: rdata <= 32'd0;
            endcase
          end
          else begin
            case (off)
              7'h00:   rdata <= {20'd0, sckdiv};
              7'h04:   rdata <= {30'd0, sckmode};
              7'h10:   rdata <= 32'd0;
              7'h14:   rdata <= {31'd0, csdef};
              7'h18:   rdata <= {30'd0, csmode};
              7'h28:   rdata <= {8'd0, delay0_cfg[15:8], 8'd0, delay0_cfg[7:0]};
              7'h2C:   rdata <= {8'd0, delay1_cfg[15:8], 8'd0, delay1_cfg[7:0]};
              7'h40:   rdata <= {12'd0, fmt_len, 12'd0, fmt_dir, fmt_endian, fmt_proto};
              7'h48:   rdata <= {tx_full, 31'd0};
              7'h4C:   rdata <= rx_empty ? {1'b1, 31'd0} : {1'b0, 23'd0, rx_fifo[rx_rd]};
              7'h50:   rdata <= {29'd0, txmark};
              7'h54:   rdata <= {29'd0, rxmark};
              7'h60:   rdata <= 32'd0;
              7'h64:   rdata <= 32'd0;
              7'h70:   rdata <= {30'd0, ie_rxwm, ie_txwm};
              7'h74:   rdata <= {30'd0, ip_rxwm, ip_txwm};
              default: rdata <= 32'd0;
            endcase
          end
        end
      end

      // ---- 4. 全模式 SPI 移位引擎 (支持 Mode 0/1/2/3 与 MSB/LSB) ----
      if (!busy) begin
        if (tx_pop_req) begin
          busy      <= 1'b1;
          sh_pol    <= sckmode[1];
          sh_pha    <= sckmode[0];
          sh_endian <= fmt_endian;
          sh_dir    <= fmt_dir;
          spi_sck   <= sckmode[1];
          bit_cnt   <= eff_len[2:0] - 3'd1;
          phase     <= 1'b0;
          div_cnt   <= sckdiv;
          rx_sh     <= 8'd0;
          if (!sckmode[0]) begin
            // PHA=0: 前沿前先输出首位
            if (fmt_endian) begin
              spi_mosi <= tx_head[0];
              tx_sh    <= {1'b1, tx_head[7:1]};
            end
            else begin
              spi_mosi <= tx_msb_load[7];
              tx_sh    <= {tx_msb_load[6:0], 1'b1};
            end
          end
          else begin
            // PHA=1: 完整字节留待第一个前沿推出
            tx_sh <= fmt_endian ? tx_head : tx_msb_load;
          end
        end
        else begin
          spi_sck <= sckmode[1];
        end
      end
      else begin
        if (div_cnt == 12'd0) begin
          div_cnt <= sckdiv;
          if (!phase) begin
            // 前沿 (pol -> ~pol)
            spi_sck <= ~sh_pol;
            phase   <= 1'b1;
            if (!sh_pha) begin
              // PHA=0: 前沿采样 MISO
              rx_sh <= sh_endian ? {spi_miso, rx_sh[7:1]} : {rx_sh[6:0], spi_miso};
            end
            else begin
              // PHA=1: 前沿推出 MOSI
              if (sh_endian) begin
                spi_mosi <= tx_sh[0];
                tx_sh    <= {1'b1, tx_sh[7:1]};
              end
              else begin
                spi_mosi <= tx_sh[7];
                tx_sh    <= {tx_sh[6:0], 1'b1};
              end
            end
          end
          else begin
            // 后沿 (~pol -> pol)
            spi_sck <= sh_pol;
            phase   <= 1'b0;
            if (sh_pha) begin
              // PHA=1: 后沿采样 MISO
              rx_sh <= sh_endian ? {spi_miso, rx_sh[7:1]} : {rx_sh[6:0], spi_miso};
            end
            if (bit_cnt == 3'd0) begin
              busy         <= 1'b0;
              rx_last      <= done_rx_byte;
              leg_irq_pend <= 1'b1;
              spi_mosi     <= 1'b1;
            end
            else begin
              bit_cnt <= bit_cnt - 3'd1;
              if (!sh_pha) begin
                // PHA=0: 后沿更新下一位 MOSI
                if (sh_endian) begin
                  spi_mosi <= tx_sh[0];
                  tx_sh    <= {1'b1, tx_sh[7:1]};
                end
                else begin
                  spi_mosi <= tx_sh[7];
                  tx_sh    <= {tx_sh[6:0], 1'b1};
                end
              end
            end
          end
        end
        else begin
          div_cnt <= div_cnt - 12'd1;
        end
      end
    end
  end

endmodule
