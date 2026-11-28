`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// tb_periph_stage2.v — Stage 2 Nexys 4 DDR 全部新增外设与 MIG 桥独立压测台
// 纯 Verilog-2001，逐项覆盖:
//   1) spi_master     : SPI Mode 0 环回收发、分频、CS_N/SD_RESET、W1C 中断
//   2) vga_ctrl       : 640×480@60Hz VESA 整帧 HS/VS 时序、8 色彩条、RGB565 流模式、VSYNC CDC 中断
//   3) ov5640_sccb    : 真实 16-bit 寄存器地址 SCCB 开漏写 + 两段式读回 + ACK 校验
//   4) ov5640_capture : 真实异步 cam_pclk(33.3MHz)->sys_clk(50MHz) RGB565 打包 + async_fifo 弹出 + 帧中断
//   5) mig_ddr2_bridge: 真实异步 100 MHz <-> 75 MHz 128-bit 双异步 FIFO 解耦桥 + 随机反压 +
//                       Posted Write 满队反压 + 严格写后读保序 + 4x 读行缓冲 + 字节掩码读写
// ============================================================================

module tb_periph_stage2;

  reg sys_clk;
  reg sys_rst;
  reg vga_clk;
  reg vga_rst;
  reg cam_pclk;
  reg mig_sys_clk;
  reg mig_sys_rst;
  reg mig_clk;
  reg mig_rst;

  initial begin
    sys_clk     = 1'b0;
    vga_clk     = 1'b0;
    cam_pclk    = 1'b0;
    mig_sys_clk = 1'b0;
    mig_clk     = 1'b0;
  end
  always #10    sys_clk     = ~sys_clk;      // 50.0 MHz
  always #20    vga_clk     = ~vga_clk;      // 25.0 MHz
  always #15    cam_pclk    = ~cam_pclk;     // 33.3 MHz (与 sys_clk 真正异步)
  always #5     mig_sys_clk = ~mig_sys_clk;  // 100.0 MHz (Round 4 SoC 主频)
  always #6.667 mig_clk     = ~mig_clk;      // 75.0 MHz (MIG ui_clk, 与 100 MHz 真正异步)

  integer fail_cnt;

  task check_eq;
    input [31:0] got;
    input [31:0] exp;
    input [8*48-1:0] label;
    begin
      if (got !== exp) begin
        $display("ERROR: [%0s] got=0x%08x exp=0x%08x @t=%0t", label, got, exp, $time);
        fail_cnt = fail_cnt + 1;
      end
    end
  endtask

  // ==========================================================================
  // 1. SPI Master (Mode 0 环回)
  // ==========================================================================
  reg         spi_req, spi_we;
  reg  [31:0] spi_addr, spi_wdata;
  wire        spi_ack;
  wire [31:0] spi_rdata;
  wire        spi_sck, spi_mosi, spi_cs_n, sd_reset, spi_irq;

  spi_master #(.DEFAULT_DIV(16'd2)) u_spi (
    .clk      (sys_clk),
    .rst      (sys_rst),
    .req      (spi_req),
    .we       (spi_we),
    .addr     (spi_addr),
    .wdata    (spi_wdata),
    .wstrb    (4'hF),
    .ack      (spi_ack),
    .rdata    (spi_rdata),
    .spi_sck  (spi_sck),
    .spi_mosi (spi_mosi),
    .spi_miso (spi_mosi),   // 外部回环
    .spi_cs_n (spi_cs_n),
    .sd_reset (sd_reset),
    .sd_cd_n  (1'b0),
    .irq_o    (spi_irq)
  );

  task spi_mmio_wr;
    input [31:0] a;
    input [31:0] d;
    begin
      @(negedge sys_clk);
      spi_req = 1'b1; spi_we = 1'b1; spi_addr = a; spi_wdata = d;
      @(posedge sys_clk);
      while (!spi_ack) @(posedge sys_clk);
      @(negedge sys_clk);
      spi_req = 1'b0; spi_we = 1'b0;
    end
  endtask

  task spi_mmio_rd;
    input  [31:0] a;
    output [31:0] d;
    begin
      @(negedge sys_clk);
      spi_req = 1'b1; spi_we = 1'b0; spi_addr = a; spi_wdata = 32'd0;
      @(posedge sys_clk);
      while (!spi_ack) @(posedge sys_clk);
      d = spi_rdata;
      @(negedge sys_clk);
      spi_req = 1'b0;
    end
  endtask

  // ==========================================================================
  // 2. VGA Controller (640x480@60Hz)
  // ==========================================================================
  reg         vga_req, vga_we;
  reg  [31:0] vga_addr, vga_wdata;
  wire        vga_ack, vga_irq;
  wire [31:0] vga_rdata;
  wire        vga_px_active;
  wire [9:0]  vga_px_x, vga_px_y;
  reg  [15:0] vga_px_rgb565;
  wire [3:0]  vga_r, vga_g, vga_b;
  wire        vga_hs, vga_vs;

  vga_ctrl u_vga (
    .sys_clk        (sys_clk),
    .sys_rst        (sys_rst),
    .req            (vga_req),
    .we             (vga_we),
    .addr           (vga_addr),
    .wdata          (vga_wdata),
    .wstrb          (4'hF),
    .ack            (vga_ack),
    .rdata          (vga_rdata),
    .irq_o          (vga_irq),
    .dma_en_o       (),
    .fb_base_o      (),
    .dma_underrun_i (1'b0),
    .vga_clk        (vga_clk),
    .vga_rst        (vga_rst),
    .px_active      (vga_px_active),
    .px_x           (vga_px_x),
    .px_y           (vga_px_y),
    .px_rgb565      (vga_px_rgb565),
    .vga_r          (vga_r),
    .vga_g          (vga_g),
    .vga_b          (vga_b),
    .vga_hs         (vga_hs),
    .vga_vs         (vga_vs)
  );

  task vga_mmio_wr;
    input [31:0] a;
    input [31:0] d;
    begin
      @(negedge sys_clk);
      vga_req = 1'b1; vga_we = 1'b1; vga_addr = a; vga_wdata = d;
      @(posedge sys_clk);
      while (!vga_ack) @(posedge sys_clk);
      @(negedge sys_clk);
      vga_req = 1'b0; vga_we = 1'b0;
    end
  endtask

  task vga_mmio_rd;
    input  [31:0] a;
    output [31:0] d;
    begin
      @(negedge sys_clk);
      vga_req = 1'b1; vga_we = 1'b0; vga_addr = a; vga_wdata = 32'd0;
      @(posedge sys_clk);
      while (!vga_ack) @(posedge sys_clk);
      d = vga_rdata;
      @(negedge sys_clk);
      vga_req = 1'b0;
    end
  endtask

  // ==========================================================================
  // 3 & 4. OV5640 Capture + 16-bit SCCB + Behavioral OV5640 SCCB Slave
  // ==========================================================================
  reg         cam_req, cam_we;
  reg  [31:0] cam_addr, cam_wdata;
  wire        cam_ack, cam_irq;
  wire [31:0] cam_rdata;
  reg         cam_vsync, cam_href;
  reg  [7:0]  cam_d;
  wire        cam_pwdn, cam_rst_n;
  wire        cam_sio_c, cam_sio_d_oe;
  wire        cam_stream_empty;
  wire [15:0] cam_stream_rgb565;

  // 开漏上拉 SIOD 总线 (主从均可拉低)
  reg         slave_siod_oe;
  wire        siod_line = (cam_sio_d_oe || slave_siod_oe) ? 1'b0 : 1'b1;

  wire        cam_dma_en_w, cam_dma_dbl_w, cam_dma_vsi_w, cam_dma_bsw_w;
  wire [31:0] cam_dma_b0_w, cam_dma_b1_w;
  wire        cam_dma_done_w, cam_dma_lbuf_w, cam_dma_ovf_w, cam_dma_busy_w;

  ov5640_capture #(
    .CLK_HZ  (50_000_000),
    .SCCB_HZ (1_000_000)      // 仿真加速至 1 MHz (每季度 12 拍)
  ) u_cam (
    .sys_clk         (sys_clk),
    .sys_rst         (sys_rst),
    .req             (cam_req),
    .we              (cam_we),
    .addr            (cam_addr),
    .wdata           (cam_wdata),
    .wstrb           (4'hF),
    .ack             (cam_ack),
    .rdata           (cam_rdata),
    .irq_o           (cam_irq),
    .cam_pclk        (cam_pclk),
    .cam_vsync       (cam_vsync),
    .cam_href        (cam_href),
    .cam_d           (cam_d),
    .cam_pwdn        (cam_pwdn),
    .cam_rst_n       (cam_rst_n),
    .sio_c           (cam_sio_c),
    .sio_d_oe        (cam_sio_d_oe),
    .sio_d_in        (siod_line),
    .stream_rd_en    (1'b0),
    .stream_rgb565   (cam_stream_rgb565),
    .stream_empty    (cam_stream_empty),
    .dma_en_o        (cam_dma_en_w),
    .dma_dbl_o       (cam_dma_dbl_w),
    .dma_vsync_inv_o (cam_dma_vsi_w),
    .dma_byte_swap_o (cam_dma_bsw_w),
    .dma_base0_o     (cam_dma_b0_w),
    .dma_base1_o     (cam_dma_b1_w),
    .dma_done_tgl_i  (cam_dma_done_w),
    .dma_last_buf_i  (cam_dma_lbuf_w),
    .dma_ovf_tgl_i   (cam_dma_ovf_w),
    .dma_busy_i      (cam_dma_busy_w)
  );

  // 简易行为 OV5640 16-bit SCCB 从设备模型 (地址 0x3C, 内置 4 个测试寄存器)
  reg [7:0]  sccb_reg_300a; // Chip ID H = 0x56
  reg [7:0]  sccb_reg_300b; // Chip ID L = 0x40
  reg [7:0]  sccb_reg_3103; // SCCB system ctrl
  reg [15:0] sccb_ptr;
  reg [7:0]  sccb_rx_byte;
  reg [7:0]  sccb_tx_byte;
  reg [3:0]  sccb_bit_cnt;
  reg [1:0]  sccb_byte_phase; // 0=dev, 1=addr_hi, 2=addr_lo, 3=data
  reg        sccb_active;
  reg        sccb_rd_mode;
  reg        sio_c_prev, siod_prev;

  function [7:0] sccb_read_reg;
    input [15:0] a;
    begin
      case (a)
        16'h300A: sccb_read_reg = sccb_reg_300a;
        16'h300B: sccb_read_reg = sccb_reg_300b;
        16'h3103: sccb_read_reg = sccb_reg_3103;
        default:  sccb_read_reg = 8'hA5;
      endcase
    end
  endfunction

  always @(posedge sys_clk or posedge sys_rst) begin
    if (sys_rst) begin
      slave_siod_oe   <= 1'b0;
      sccb_reg_300a   <= 8'h56;
      sccb_reg_300b   <= 8'h40;
      sccb_reg_3103   <= 8'h00;
      sccb_ptr        <= 16'd0;
      sccb_rx_byte    <= 8'd0;
      sccb_tx_byte    <= 8'd0;
      sccb_bit_cnt    <= 4'd0;
      sccb_byte_phase <= 2'd0;
      sccb_active     <= 1'b0;
      sccb_rd_mode    <= 1'b0;
      sio_c_prev      <= 1'b1;
      siod_prev       <= 1'b1;
    end
    else begin
      sio_c_prev <= cam_sio_c;
      siod_prev  <= siod_line;

      // START 条件: SCL=1 期间 SDA 下降沿
      if (cam_sio_c && sio_c_prev && siod_prev && !siod_line) begin
        sccb_active     <= 1'b1;
        sccb_bit_cnt    <= 4'd0;
        sccb_byte_phase <= 2'd0;
        sccb_rd_mode    <= 1'b0;
        slave_siod_oe   <= 1'b0;
      end
      // STOP 条件: SCL=1 期间 SDA 上升沿
      else if (cam_sio_c && sio_c_prev && !siod_prev && siod_line) begin
        sccb_active   <= 1'b0;
        slave_siod_oe <= 1'b0;
      end
      else if (sccb_active) begin
        // SCL 上升沿: 采样主发来的数据位并递增已采样位数 (1..9)
        if (cam_sio_c && !sio_c_prev) begin
          if (!sccb_rd_mode && (sccb_bit_cnt < 4'd8)) begin
            sccb_rx_byte <= {sccb_rx_byte[6:0], siod_line};
          end
          sccb_bit_cnt <= sccb_bit_cnt + 4'd1;
        end
        // SCL 下降沿: 在第 8 位后出 ACK、第 9 位后换字节、读模式第 1..7 位后推下一位
        else if (!cam_sio_c && sio_c_prev) begin
          if (sccb_bit_cnt == 4'd8) begin
            if (!sccb_rd_mode) begin
              if (sccb_byte_phase == 2'd0) begin
                if (sccb_rx_byte[7:1] == 7'h3C) begin
                  slave_siod_oe <= 1'b1;
                  if (sccb_rx_byte[0] == 1'b1) begin
                    sccb_tx_byte <= sccb_read_reg(sccb_ptr);
                  end
                end
              end
              else begin
                slave_siod_oe <= 1'b1;
                if (sccb_byte_phase == 2'd1)      sccb_ptr[15:8] <= sccb_rx_byte;
                else if (sccb_byte_phase == 2'd2) sccb_ptr[7:0]  <= sccb_rx_byte;
                else if (sccb_byte_phase == 2'd3) begin
                  if (sccb_ptr == 16'h300A) sccb_reg_300a <= sccb_rx_byte;
                  if (sccb_ptr == 16'h300B) sccb_reg_300b <= sccb_rx_byte;
                  if (sccb_ptr == 16'h3103) sccb_reg_3103 <= sccb_rx_byte;
                end
              end
            end
            else begin
              // 读模式第 8 位发完 -> 释放总线等待主 NACK
              slave_siod_oe <= 1'b0;
            end
          end
          else if (sccb_bit_cnt == 4'd9) begin
            sccb_bit_cnt <= 4'd0;
            if (!sccb_rd_mode && (sccb_byte_phase == 2'd0) && (sccb_rx_byte == 8'h79)) begin
              sccb_rd_mode  <= 1'b1;
              slave_siod_oe <= ~sccb_tx_byte[7];
              sccb_tx_byte  <= {sccb_tx_byte[6:0], 1'b0};
            end
            else if (!sccb_rd_mode) begin
              slave_siod_oe   <= 1'b0;
              sccb_byte_phase <= sccb_byte_phase + 2'd1;
            end
            else begin
              slave_siod_oe <= 1'b0;
            end
          end
          else if (sccb_rd_mode && (sccb_bit_cnt >= 4'd1) && (sccb_bit_cnt <= 4'd7)) begin
            slave_siod_oe <= ~sccb_tx_byte[7];
            sccb_tx_byte  <= {sccb_tx_byte[6:0], 1'b0};
          end
        end
      end
    end
  end

  task cam_mmio_wr;
    input [31:0] a;
    input [31:0] d;
    begin
      @(negedge sys_clk);
      cam_req = 1'b1; cam_we = 1'b1; cam_addr = a; cam_wdata = d;
      @(posedge sys_clk);
      while (!cam_ack) @(posedge sys_clk);
      @(negedge sys_clk);
      cam_req = 1'b0; cam_we = 1'b0;
    end
  endtask

  task cam_mmio_rd;
    input  [31:0] a;
    output [31:0] d;
    begin
      @(negedge sys_clk);
      cam_req = 1'b1; cam_we = 1'b0; cam_addr = a; cam_wdata = 32'd0;
      @(posedge sys_clk);
      while (!cam_ack) @(posedge sys_clk);
      d = cam_rdata;
      @(negedge sys_clk);
      cam_req = 1'b0;
    end
  endtask

  // ==========================================================================
  // 5. MIG 7 Series 128-bit Native Bridge + 带独立随机反压的行为 MIG 模型
  // ==========================================================================
  reg          br_req, br_we;
  reg  [31:0]  br_addr, br_wdata;
  reg  [3:0]   br_wstrb;
  wire         br_ack, br_err;
  wire [31:0]  br_rdata;

  reg          mig_calib;
  wire [26:0]  app_addr;
  wire [2:0]   app_cmd;
  wire         app_en;
  reg          app_rdy;
  wire [127:0] app_wdf_data;
  wire [15:0]  app_wdf_mask;
  wire         app_wdf_wren;
  wire         app_wdf_end;
  reg          app_wdf_rdy;
  reg  [127:0] app_rd_data;
  reg          app_rd_data_valid;

  wire         dma_rd_req;
  wire [26:0]  dma_rd_addr;
  wire         dma_rd_gnt;
  wire         dma_rd_valid;
  wire [127:0] dma_rd_data;

  wire         dma_wr_req;
  wire [26:0]  dma_wr_addr;
  wire [127:0] dma_wr_data;
  wire [15:0]  dma_wr_mask;
  wire         dma_wr_gnt;

  mig_ddr2_bridge u_mig_br (
    .sys_clk             (mig_sys_clk),
    .sys_rst             (mig_sys_rst),
    .ram_req             (br_req),
    .ram_we              (br_we),
    .ram_addr            (br_addr),
    .ram_wdata           (br_wdata),
    .ram_wstrb           (br_wstrb),
    .ram_ack             (br_ack),
    .ram_rdata           (br_rdata),
    .ram_err             (br_err),
    .mig_clk             (mig_clk),
    .mig_rst             (mig_rst),
    .dma_rd_req          (dma_rd_req),
    .dma_rd_addr         (dma_rd_addr),
    .dma_rd_gnt          (dma_rd_gnt),
    .dma_rd_valid        (dma_rd_valid),
    .dma_rd_data         (dma_rd_data),
    .dma_wr_req          (dma_wr_req),
    .dma_wr_addr         (dma_wr_addr),
    .dma_wr_data         (dma_wr_data),
    .dma_wr_mask         (dma_wr_mask),
    .dma_wr_gnt          (dma_wr_gnt),
    .init_calib_complete (mig_calib),
    .app_addr            (app_addr),
    .app_cmd             (app_cmd),
    .app_en              (app_en),
    .app_rdy             (app_rdy),
    .app_wdf_data        (app_wdf_data),
    .app_wdf_mask        (app_wdf_mask),
    .app_wdf_wren        (app_wdf_wren),
    .app_wdf_end         (app_wdf_end),
    .app_wdf_rdy         (app_wdf_rdy),
    .app_rd_data         (app_rd_data),
    .app_rd_data_valid   (app_rd_data_valid)
  );

  // ==========================================================================
  // 8. OV5640 Write DMA (33.3 MHz cam_pclk -> 75 MHz MIG, 16x4 双缓冲压测)
  // ==========================================================================
  cam_dma #(
    .H_ACTIVE    (10'd16),
    .V_ACTIVE    (10'd4),
    .FIFO_ADDR_W (4)
  ) u_cam_dma (
    .dma_en_sys          (cam_dma_en_w),
    .dma_dbl_sys         (cam_dma_dbl_w),
    .vsync_inv_sys       (cam_dma_vsi_w),
    .byte_swap_sys       (cam_dma_bsw_w),
    .base0_sys           (cam_dma_b0_w),
    .base1_sys           (cam_dma_b1_w),
    .done_tgl_o          (cam_dma_done_w),
    .last_buf_o          (cam_dma_lbuf_w),
    .ovf_tgl_o           (cam_dma_ovf_w),
    .busy_o              (cam_dma_busy_w),
    .cam_pclk            (cam_pclk),
    .cam_vsync           (cam_vsync),
    .cam_href            (cam_href),
    .cam_d               (cam_d),
    .mig_clk             (mig_clk),
    .mig_rst             (mig_rst),
    .init_calib_complete (mig_calib),
    .dma_wr_req          (dma_wr_req),
    .dma_wr_addr         (dma_wr_addr),
    .dma_wr_data         (dma_wr_data),
    .dma_wr_mask         (dma_wr_mask),
    .dma_wr_gnt          (dma_wr_gnt)
  );

  // ==========================================================================
  // 6. Board MMIO GPIO (brcm,bcm6345-gpio 兼容: LED[15:0] + SW[7:0])
  // ==========================================================================
  reg         gpio_req, gpio_we;
  reg  [31:0] gpio_addr, gpio_wdata;
  reg  [3:0]  gpio_wstrb;
  wire        gpio_ack;
  wire [31:0] gpio_rdata;
  reg  [23:0] gpio_in_tb;
  wire [23:0] gpio_out_tb, gpio_oe_tb;

  gpio_mmio #(.WIDTH(24)) u_gpio (
    .clk      (sys_clk),
    .rst      (sys_rst),
    .req      (gpio_req),
    .we       (gpio_we),
    .addr     (gpio_addr),
    .wdata    (gpio_wdata),
    .wstrb    (gpio_wstrb),
    .ack      (gpio_ack),
    .rdata    (gpio_rdata),
    .gpio_in  (gpio_in_tb),
    .gpio_out (gpio_out_tb),
    .gpio_oe  (gpio_oe_tb)
  );

  task gpio_mmio_wr;
    input [31:0] a;
    input [31:0] d;
    input [3:0]  s;
    begin
      @(negedge sys_clk);
      gpio_req = 1'b1; gpio_we = 1'b1; gpio_addr = a; gpio_wdata = d; gpio_wstrb = s;
      @(posedge sys_clk);
      while (!gpio_ack) @(posedge sys_clk);
      @(negedge sys_clk);
      gpio_req = 1'b0; gpio_we = 1'b0;
    end
  endtask

  task gpio_mmio_rd;
    input  [31:0] a;
    output [31:0] d;
    begin
      @(negedge sys_clk);
      gpio_req = 1'b1; gpio_we = 1'b0; gpio_addr = a; gpio_wdata = 32'd0; gpio_wstrb = 4'h0;
      @(posedge sys_clk);
      while (!gpio_ack) @(posedge sys_clk);
      d = gpio_rdata;
      @(negedge sys_clk);
      gpio_req = 1'b0;
    end
  endtask

  // ==========================================================================
  // 7. VGA Read DMA (75 MHz MIG -> 25 MHz VGA, 16x4 压缩帧三时钟域压测)
  // ==========================================================================
  reg         dma_en_tb;
  reg  [31:0] dma_fb_base_tb;
  reg         dma_scan_en;
  reg  [9:0]  dma_x, dma_y;
  wire        dma_px_active = dma_scan_en && (dma_x < 10'd16) && (dma_y < 10'd4);
  wire [15:0] dma_px_rgb565;
  wire        dma_underrun_tgl;

  vga_dma #(
    .H_ACTIVE    (10'd16),
    .V_ACTIVE    (10'd4),
    .H_TOTAL     (10'd40),
    .V_TOTAL     (10'd12),
    .FIFO_ADDR_W (4)
  ) u_vga_dma (
    .dma_en_sys          (dma_en_tb),
    .fb_base_sys         (dma_fb_base_tb),
    .mig_clk             (mig_clk),
    .mig_rst             (mig_rst),
    .init_calib_complete (mig_calib),
    .dma_rd_req          (dma_rd_req),
    .dma_rd_addr         (dma_rd_addr),
    .dma_rd_gnt          (dma_rd_gnt),
    .dma_rd_valid        (dma_rd_valid),
    .dma_rd_data         (dma_rd_data),
    .vga_clk             (vga_clk),
    .vga_rst             (vga_rst),
    .px_active           (dma_px_active),
    .px_x                (dma_x),
    .px_y                (dma_y),
    .px_rgb565           (dma_px_rgb565),
    .underrun_tgl        (dma_underrun_tgl)
  );

  always @(posedge vga_clk or posedge vga_rst) begin
    if (vga_rst) begin
      dma_x <= 10'd0;
      dma_y <= 10'd4;
    end
    else if (!dma_scan_en) begin
      dma_x <= 10'd0;
      dma_y <= 10'd4;
    end
    else begin
      if (dma_x == 10'd39) begin
        dma_x <= 10'd0;
        if (dma_y == 10'd11) dma_y <= 10'd0;
        else                 dma_y <= dma_y + 10'd1;
      end
      else begin
        dma_x <= dma_x + 10'd1;
      end
    end
  end

  // 行为 128-bit DDR2 MIG 存储 (工作在 75 MHz mig_clk 域, 64 个 128-bit 突发块 = 1 KB)
  reg [127:0] ddr_mem [0:63];
  reg [7:0]   lfsr;
  reg         wr_cmd_pend, wr_dat_pend;
  reg [5:0]   wr_cmd_idx;
  reg [127:0] wr_dat_buf;
  reg [15:0]  wr_msk_buf;
  reg         rd_pipe_v1, rd_pipe_v2;
  reg [5:0]   rd_pipe_a1, rd_pipe_a2;
  integer     bi, mi;
  integer     mig_rd_cmd_cnt;

  always @(posedge mig_clk or posedge mig_rst) begin
    if (mig_rst) begin
      lfsr              <= 8'h5A;
      app_rdy           <= 1'b0;
      app_wdf_rdy       <= 1'b0;
      app_rd_data       <= 128'd0;
      app_rd_data_valid <= 1'b0;
      wr_cmd_pend       <= 1'b0;
      wr_dat_pend       <= 1'b0;
      wr_cmd_idx        <= 6'd0;
      wr_dat_buf        <= 128'd0;
      wr_msk_buf        <= 16'hFFFF;
      rd_pipe_v1        <= 1'b0;
      rd_pipe_v2        <= 1'b0;
      rd_pipe_a1        <= 6'd0;
      rd_pipe_a2        <= 6'd0;
      mig_rd_cmd_cnt    <= 0;
      for (mi = 0; mi < 64; mi = mi + 1) ddr_mem[mi] <= 128'd0;
    end
    else begin
      // 伪随机独立反压 app_rdy 与 app_wdf_rdy (强制覆盖 4 种握手先后次序)
      lfsr        <= {lfsr[6:0], lfsr[7] ^ lfsr[5] ^ lfsr[4] ^ lfsr[3]};
      app_rdy     <= lfsr[0];
      app_wdf_rdy <= lfsr[2];

      // 读流水 (2 拍延迟返回 128-bit)
      rd_pipe_v1        <= 1'b0;
      rd_pipe_v2        <= rd_pipe_v1;
      rd_pipe_a2        <= rd_pipe_a1;
      app_rd_data_valid <= rd_pipe_v2;
      if (rd_pipe_v2) app_rd_data <= ddr_mem[rd_pipe_a2];

      // 接收命令口
      if (app_en && app_rdy) begin
        if (app_cmd == 3'b001) begin
          rd_pipe_v1     <= 1'b1;
          rd_pipe_a1     <= app_addr[8:3];
          mig_rd_cmd_cnt <= mig_rd_cmd_cnt + 1;
        end
        else if (app_cmd == 3'b000) begin
          wr_cmd_pend <= 1'b1;
          wr_cmd_idx  <= app_addr[8:3];
        end
      end

      // 接收写数据口
      if (app_wdf_wren && app_wdf_rdy && app_wdf_end) begin
        wr_dat_pend <= 1'b1;
        wr_dat_buf  <= app_wdf_data;
        wr_msk_buf  <= app_wdf_mask;
      end

      // 命令与写数据两者都齐时按 16-bit 掩码 (0=写, 1=屏蔽) 写入 ddr_mem
      if ((wr_cmd_pend || (app_en && app_rdy && (app_cmd == 3'b000))) &&
          (wr_dat_pend || (app_wdf_wren && app_wdf_rdy && app_wdf_end))) begin : commit_wr
        reg [5:0]   c_idx;
        reg [127:0] c_dat;
        reg [15:0]  c_msk;
        c_idx = wr_cmd_pend ? wr_cmd_idx : app_addr[8:3];
        c_dat = wr_dat_pend ? wr_dat_buf : app_wdf_data;
        c_msk = wr_dat_pend ? wr_msk_buf : app_wdf_mask;
        for (bi = 0; bi < 16; bi = bi + 1) begin
          if (!c_msk[bi]) begin
            ddr_mem[c_idx][bi*8 +: 8] <= c_dat[bi*8 +: 8];
          end
        end
        wr_cmd_pend <= 1'b0;
        wr_dat_pend <= 1'b0;
      end
    end
  end

  task mig_wr;
    input [31:0] a;
    input [31:0] d;
    input [3:0]  s;
    begin
      @(negedge mig_sys_clk);
      br_req = 1'b1; br_we = 1'b1; br_addr = a; br_wdata = d; br_wstrb = s;
      @(posedge mig_sys_clk);
      while (!br_ack) @(posedge mig_sys_clk);
      @(negedge mig_sys_clk);
      br_req = 1'b0; br_we = 1'b0;
    end
  endtask

  task mig_rd;
    input  [31:0] a;
    output [31:0] d;
    begin
      @(negedge mig_sys_clk);
      br_req = 1'b1; br_we = 1'b0; br_addr = a; br_wdata = 32'd0; br_wstrb = 4'h0;
      @(posedge mig_sys_clk);
      while (!br_ack) @(posedge mig_sys_clk);
      d = br_rdata;
      @(negedge mig_sys_clk);
      br_req = 1'b0;
    end
  endtask

  // ==========================================================================
  // 主测试序列
  // ==========================================================================
  reg [31:0] rd_val;
  integer    k, px_i, hs_low_cnt, vs_low_cnt, rd_cnt_before, dma_px_seen;
  reg [15:0] exp_px;
  reg        ur_before;

  initial begin
    fail_cnt      = 0;
    sys_rst       = 1'b1;
    vga_rst       = 1'b1;
    gpio_req      = 1'b0;
    gpio_we       = 1'b0;
    gpio_addr     = 32'd0;
    gpio_wdata    = 32'd0;
    gpio_wstrb    = 4'h0;
    gpio_in_tb    = 24'hA5_1234;
    dma_en_tb     = 1'b0;
    dma_fb_base_tb = 32'h8000_0100;
    dma_scan_en   = 1'b0;
    mig_sys_rst   = 1'b1;
    mig_rst       = 1'b1;
    spi_req       = 1'b0; spi_we = 1'b0; spi_addr = 32'd0; spi_wdata = 32'd0;
    vga_req       = 1'b0; vga_we = 1'b0; vga_addr = 32'd0; vga_wdata = 32'd0;
    vga_px_rgb565 = 16'hF800; // 纯红 RGB565 -> RGB444 = 0xF00
    cam_req       = 1'b0; cam_we = 1'b0; cam_addr = 32'd0; cam_wdata = 32'd0;
    cam_vsync     = 1'b0; cam_href = 1'b0; cam_d = 8'd0;
    br_req        = 1'b0; br_we = 1'b0; br_addr = 32'd0; br_wdata = 32'd0; br_wstrb = 4'h0;
    mig_calib     = 1'b0;

    repeat (6) @(posedge sys_clk);
    sys_rst     = 1'b0;
    vga_rst     = 1'b0;
    mig_rst     = 1'b0;
    repeat (4) @(posedge mig_sys_clk);
    mig_sys_rst = 1'b0;

    // ------------------------------------------------------------------------
    // Test 1: SPI Master Mode 0 环回 + 控制引脚 + W1C IRQ
    // ------------------------------------------------------------------------
    $display("[stage2] 1/5 Testing spi_master...");
    spi_mmio_wr(32'h08, 32'b100); // CS_N=0, SD_RESET=0, IRQ_EN=1
    check_eq({31'd0, spi_cs_n}, 32'd0, "spi_cs_n_low");
    check_eq({31'd0, sd_reset}, 32'd0, "sd_reset_pwr_on");
    spi_mmio_wr(32'h0C, 32'd2);   // DIV=2

    spi_mmio_wr(32'h00, 32'hA5);
    spi_mmio_rd(32'h04, rd_val);
    while (rd_val[0]) spi_mmio_rd(32'h04, rd_val);
    check_eq({31'd0, spi_irq}, 32'd1, "spi_irq_high");
    spi_mmio_rd(32'h00, rd_val);
    check_eq(rd_val, 32'hA5, "spi_rx_A5");

    spi_mmio_wr(32'h04, 32'b100); // W1C 清除中断
    check_eq({31'd0, spi_irq}, 32'd0, "spi_irq_cleared");

    spi_mmio_wr(32'h00, 32'h3C);
    spi_mmio_rd(32'h04, rd_val);
    while (rd_val[0]) spi_mmio_rd(32'h04, rd_val);
    spi_mmio_rd(32'h00, rd_val);
    check_eq(rd_val, 32'h3C, "spi_rx_3C");
    spi_mmio_wr(32'h04, 32'b100); // 清除旧中断
    spi_mmio_wr(32'h08, 32'b001); // 关闭旧中断使能, CS_N=1

    // ---- Test 1b: 标准 SiFive sifive,spi0 视图 (+0x100..+0x174, 8B FIFO/Mode3/DIR/Watermark IRQ) ----
    $display("[stage2] 1b/5 Testing spi_master sifive,spi0 Linux view...");
    spi_mmio_wr(32'h100, 32'd1);            // SCKDIV = 1 -> f_clk/4
    spi_mmio_rd(32'h100, rd_val);
    check_eq(rd_val, 32'd1, "sifive_sckdiv_rd");
    spi_mmio_wr(32'h104, 32'd0);            // SCKMODE = Mode 0
    spi_mmio_wr(32'h114, 32'd1);            // CSDEF = 1 (active low)
    spi_mmio_wr(32'h118, 32'd0);            // CSMODE = AUTO
    check_eq({31'd0, spi_cs_n}, 32'd1, "sifive_cs_auto_idle_high");
    spi_mmio_wr(32'h140, 32'h0008_0000);    // FMT: len=8, dir=0(RX), endian=0(MSB), proto=0
    spi_mmio_wr(32'h150, 32'd1);            // TXMARK = 1
    spi_mmio_wr(32'h154, 32'd7);            // RXMARK = 7 (8 字节到达触发 RXWM)
    spi_mmio_wr(32'h170, 32'b10);           // IE: enable RXWM IRQ

    // 连续压入 8 字节 (填满 8B TX FIFO) 并校验 RXWM 中断与顺序回读
    spi_mmio_wr(32'h148, 32'h11);
    spi_mmio_wr(32'h148, 32'h22);
    spi_mmio_wr(32'h148, 32'h33);
    spi_mmio_wr(32'h148, 32'h44);
    spi_mmio_wr(32'h148, 32'h55);
    spi_mmio_wr(32'h148, 32'h66);
    spi_mmio_wr(32'h148, 32'h77);
    spi_mmio_wr(32'h148, 32'h88);
    check_eq({31'd0, spi_cs_n}, 32'd0, "sifive_cs_auto_active_low");

    spi_mmio_rd(32'h174, rd_val);
    while (!rd_val[1]) spi_mmio_rd(32'h174, rd_val); // 等待 IP.RXWM (8 字节就绪)
    check_eq({31'd0, spi_irq}, 32'd1, "sifive_rxwm_irq_high");
    check_eq({31'd0, spi_cs_n}, 32'd1, "sifive_cs_auto_released");

    spi_mmio_rd(32'h14C, rd_val); check_eq(rd_val, 32'h0000_0011, "sifive_rx_b0");
    spi_mmio_rd(32'h14C, rd_val); check_eq(rd_val, 32'h0000_0022, "sifive_rx_b1");
    spi_mmio_rd(32'h14C, rd_val); check_eq(rd_val, 32'h0000_0033, "sifive_rx_b2");
    spi_mmio_rd(32'h14C, rd_val); check_eq(rd_val, 32'h0000_0044, "sifive_rx_b3");
    spi_mmio_rd(32'h14C, rd_val); check_eq(rd_val, 32'h0000_0055, "sifive_rx_b4");
    spi_mmio_rd(32'h14C, rd_val); check_eq(rd_val, 32'h0000_0066, "sifive_rx_b5");
    spi_mmio_rd(32'h14C, rd_val); check_eq(rd_val, 32'h0000_0077, "sifive_rx_b6");
    spi_mmio_rd(32'h14C, rd_val); check_eq(rd_val, 32'h0000_0088, "sifive_rx_b7");
    spi_mmio_rd(32'h14C, rd_val); check_eq(rd_val[31], 1'b1,       "sifive_rx_empty_flag");
    check_eq({31'd0, spi_irq}, 32'd0, "sifive_rxwm_irq_cleared");

    // 验证 FMT.dir=1 (TX-only: 丢弃 RX 字节不污染 RX FIFO) + TXWM 中断 + CSMODE=HOLD
    spi_mmio_wr(32'h118, 32'd2);            // CSMODE = HOLD
    check_eq({31'd0, spi_cs_n}, 32'd0, "sifive_cs_hold_low");
    spi_mmio_wr(32'h140, 32'h0008_0008);    // FMT: len=8, dir=1 (TX-only)
    spi_mmio_wr(32'h170, 32'b01);           // IE: enable TXWM IRQ
    spi_mmio_wr(32'h148, 32'hDE);
    spi_mmio_wr(32'h148, 32'hAD);
    spi_mmio_rd(32'h174, rd_val);
    while (!rd_val[0]) spi_mmio_rd(32'h174, rd_val); // 等待 IP.TXWM (tx_eff_cnt < 1)
    check_eq({31'd0, spi_irq}, 32'd1, "sifive_txwm_irq_high");
    spi_mmio_rd(32'h14C, rd_val);
    check_eq(rd_val[31], 1'b1, "sifive_dir1_no_rx_push");
    spi_mmio_wr(32'h170, 32'd0);            // 关闭中断
    check_eq({31'd0, spi_irq}, 32'd0, "sifive_irq_masked");

    // 验证 SPI Mode 3 (POL=1, PHA=1) + LSB-first (endian=1)
    spi_mmio_wr(32'h104, 32'b11);           // SCKMODE = Mode 3
    spi_mmio_wr(32'h140, 32'h0008_0004);    // FMT: len=8, dir=0, endian=1 (LSB)
    spi_mmio_wr(32'h148, 32'hB6);
    spi_mmio_rd(32'h174, rd_val);
    while (!rd_val[0]) spi_mmio_rd(32'h174, rd_val);
    spi_mmio_rd(32'h14C, rd_val);
    check_eq(rd_val, 32'h0000_00B6, "sifive_mode3_lsb_B6");
    spi_mmio_wr(32'h118, 32'd3);            // CSMODE = OFF
    check_eq({31'd0, spi_cs_n}, 32'd1, "sifive_cs_off_high");

    // ------------------------------------------------------------------------
    // Test 2: VGA 640x480@60Hz VESA 整帧时序 + 8 色彩条 + RGB565 流模式 + VSYNC IRQ
    // ------------------------------------------------------------------------
    $display("[stage2] 2/5 Testing vga_ctrl (1 full VESA frame)...");
    vga_mmio_wr(32'h00, 32'b101); // EN=1, MODE=0(彩条), VSYNC_IRQ_EN=1
    vga_mmio_wr(32'h08, 32'h8200_0000);
    vga_mmio_rd(32'h08, rd_val);
    check_eq(rd_val, 32'h8200_0000, "vga_fb_base");
    vga_mmio_rd(32'h0C, rd_val);
    check_eq(rd_val, 32'h0280_01E0, "vga_res_id_640x480");

    // 扫描第一行核对 8 色彩条与 HS 脉宽 (96 像素)
    hs_low_cnt = 0;
    for (k = 0; k < 800; k = k + 1) begin
      @(posedge vga_clk);
      #1;
      if (vga_px_y == 10'd0) begin
        if (vga_px_x == 10'd10)  check_eq({20'd0, vga_r, vga_g, vga_b}, 32'hFFF, "vga_bar0_white");
        if (vga_px_x == 10'd100) check_eq({20'd0, vga_r, vga_g, vga_b}, 32'hFF0, "vga_bar1_yellow");
        if (vga_px_x == 10'd180) check_eq({20'd0, vga_r, vga_g, vga_b}, 32'h0FF, "vga_bar2_cyan");
        if (vga_px_x == 10'd260) check_eq({20'd0, vga_r, vga_g, vga_b}, 32'h0F0, "vga_bar3_green");
        if (vga_px_x == 10'd340) check_eq({20'd0, vga_r, vga_g, vga_b}, 32'hF0F, "vga_bar4_magenta");
        if (vga_px_x == 10'd420) check_eq({20'd0, vga_r, vga_g, vga_b}, 32'hF00, "vga_bar5_red");
        if (vga_px_x == 10'd500) check_eq({20'd0, vga_r, vga_g, vga_b}, 32'h00F, "vga_bar6_blue");
        if (vga_px_x == 10'd600) check_eq({20'd0, vga_r, vga_g, vga_b}, 32'h000, "vga_bar7_black");
        if (vga_px_x == 10'd700) check_eq({20'd0, vga_r, vga_g, vga_b}, 32'h000, "vga_hblank_zero");
      end
      if (!vga_hs) hs_low_cnt = hs_low_cnt + 1;
    end
    check_eq(hs_low_cnt, 32'd96, "vga_hs_width_96");

    // 切换 MODE=1 验证 RGB565 -> RGB444 截位通路 (0x07E0 纯绿 -> 0x0F0)
    vga_px_rgb565 = 16'h07E0;
    vga_mmio_wr(32'h00, 32'b111); // EN=1, MODE=1, IRQ_EN=1
    repeat (6) @(posedge vga_clk);
    #1;
    check_eq({20'd0, vga_r, vga_g, vga_b}, 32'h0F0, "vga_stream_rgb565_green");

    // 跑完剩余 524 行验证 VS 脉宽 (2 行 = 1600 像素) 与 VSYNC 跨时钟域中断
    vs_low_cnt = 0;
    for (k = 0; k < (524 * 800); k = k + 1) begin
      @(posedge vga_clk);
      #1;
      if (!vga_vs) vs_low_cnt = vs_low_cnt + 1;
    end
    check_eq(vs_low_cnt, 32'd1600, "vga_vs_width_2lines");

    repeat (10) @(posedge sys_clk);
    check_eq({31'd0, vga_irq}, 32'd1, "vga_vsync_irq");
    vga_mmio_rd(32'h04, rd_val);
    check_eq(rd_val[31:16], 16'd1, "vga_frame_cnt_1");
    vga_mmio_wr(32'h04, 32'd1); // W1C
    check_eq({31'd0, vga_irq}, 32'd0, "vga_irq_cleared");

    // ------------------------------------------------------------------------
    // Test 3: OV5640 16-bit 寄存器地址 SCCB 读/写验证
    // ------------------------------------------------------------------------
    $display("[stage2] 3/5 Testing ov5640_sccb (16-bit reg read & write)...");
    // 读 OV5640 芯片 ID 高字节 0x300A (应返回 0x56)
    cam_mmio_wr(32'h08, 32'h0000_300A);
    cam_mmio_wr(32'h00, 32'b001010); // CAM_RST_N=1, SCCB_RD=1
    cam_mmio_rd(32'h04, rd_val);
    while (rd_val[0]) cam_mmio_rd(32'h04, rd_val);
    check_eq({31'd0, rd_val[1]}, 32'd0, "sccb_rd_300a_ack");
    cam_mmio_rd(32'h0C, rd_val);
    check_eq(rd_val, 32'h56, "sccb_chip_id_hi");

    // 写 0x3103 = 0x11，再读回核对
    cam_mmio_wr(32'h08, 32'h0011_3103);
    cam_mmio_wr(32'h00, 32'b001001); // CAM_RST_N=1, SCCB_WR=1
    cam_mmio_rd(32'h04, rd_val);
    while (rd_val[0]) cam_mmio_rd(32'h04, rd_val);
    check_eq({31'd0, rd_val[1]}, 32'd0, "sccb_wr_3103_ack");

    cam_mmio_wr(32'h08, 32'h0000_3103);
    cam_mmio_wr(32'h00, 32'b001010); // SCCB_RD=1
    cam_mmio_rd(32'h04, rd_val);
    while (rd_val[0]) cam_mmio_rd(32'h04, rd_val);
    cam_mmio_rd(32'h0C, rd_val);
    check_eq(rd_val, 32'h11, "sccb_rd_3103_match");

    // ------------------------------------------------------------------------
    // Test 4: OV5640 异步 cam_pclk RGB565 采集 + async_fifo + 帧完成中断
    // ------------------------------------------------------------------------
    $display("[stage2] 4/5 Testing ov5640_capture + async_fifo...");
    cam_mmio_wr(32'h00, 32'b111000); // IRQ_EN=1, CAP_EN=1, CAM_RST_N=1
    repeat (6) @(posedge cam_pclk);  // 等待 cap_en 同步进 cam_pclk 域

    // 模拟 1 帧 16 像素 RGB565 数据 (高字节先、低字节后)
    @(negedge cam_pclk); cam_vsync = 1'b0; cam_href = 1'b1;
    for (px_i = 0; px_i < 16; px_i = px_i + 1) begin
      exp_px = 16'hA000 + (px_i * 16'h0111);
      cam_d = exp_px[15:8];
      @(negedge cam_pclk);
      cam_d = exp_px[7:0];
      @(negedge cam_pclk);
    end
    cam_href = 1'b0;
    repeat (3) @(negedge cam_pclk);
    // 帧界 VSYNC 脉冲
    cam_vsync = 1'b1;
    repeat (3) @(negedge cam_pclk);
    cam_vsync = 1'b0;

    repeat (10) @(posedge sys_clk);
    check_eq({31'd0, cam_irq}, 32'd1, "cam_frame_irq");
    cam_mmio_rd(32'h14, rd_val);
    check_eq(rd_val, 32'd1, "cam_frame_cnt_1");

    // 逐像素通过 MMIO +0x10 弹出，核对 2 拍 BRAM 同步读零错位、零丢帧!
    for (px_i = 0; px_i < 16; px_i = px_i + 1) begin
      exp_px = 16'hA000 + (px_i * 16'h0111);
      cam_mmio_rd(32'h10, rd_val);
      check_eq(rd_val, {15'd0, 1'b1, exp_px}, "cam_fifo_px_match");
    end
    // 空读必须返回 valid=0
    cam_mmio_rd(32'h10, rd_val);
    check_eq(rd_val, 32'd0, "cam_fifo_empty_rd");
    cam_mmio_wr(32'h04, 32'b100); // W1C
    check_eq({31'd0, cam_irq}, 32'd0, "cam_irq_cleared");

    // Round 1 新特性验证: CTRL[7]=BYTE_SWAP + CTRL[6]=VSYNC_INV + CTRL[8]=FIFO_CLR
    @(negedge cam_pclk); cam_vsync = 1'b1; cam_href = 1'b0;
    cam_mmio_wr(32'h00, 32'b0_1101_1000); // BYTE_SWAP=1, VSYNC_INV=1, CAP_EN=1, CAM_RST_N=1
    repeat (6) @(posedge cam_pclk);
    @(negedge cam_pclk); cam_href = 1'b1;
    cam_d = 8'h34; @(negedge cam_pclk);
    cam_d = 8'h12; @(negedge cam_pclk);
    cam_d = 8'h78; @(negedge cam_pclk);
    cam_d = 8'h56; @(negedge cam_pclk);
    cam_href = 1'b0;
    repeat (6) @(posedge sys_clk);
    cam_mmio_rd(32'h10, rd_val);
    check_eq(rd_val, 32'h0001_1234, "cam_byte_swap_px0");
    // 仍有第 2 个像素在 FIFO 中，使用 CTRL[8]=FIFO_CLR 软清 FIFO
    cam_mmio_wr(32'h00, 32'b1_0000_1000); // FIFO_CLR=1, CAP_EN=0, CAM_RST_N=1
    repeat (8) @(posedge cam_pclk);
    repeat (6) @(posedge sys_clk);
    cam_mmio_rd(32'h10, rd_val);
    check_eq(rd_val, 32'd0, "cam_fifo_clr_empty");

    // ------------------------------------------------------------------------
    // Test 5: MIG 7 Series 100MHz<->75MHz 异步 FIFO 桥 + 满队反压 + 4x 读行缓冲 + 保序
    // ------------------------------------------------------------------------
    $display("[stage2] 5/5 Testing mig_ddr2_bridge (100MHz<->75MHz async FIFO + backpressure + 128b rd_buf)...");
    mig_calib = 1'b1;
    // 写入 16 个连续 32-bit 字 (覆盖 4 个 128-bit 突发块 × 全部 4 个 lane)
    for (k = 0; k < 16; k = k + 1) begin
      mig_wr(32'h8000_0000 + (k * 4), 32'hC0DE_0000 ^ (k * 32'h0102_0304), 4'b1111);
    end
    // 部分字节掩码改写 (第 17..20 次写超过 16 项 FIFO 深度，同步压测 req_wr_full 反压!)
    mig_wr(32'h8000_0000, 32'h0000_5500, 4'b0010); // lane 0 byte 1 -> 0x55
    mig_wr(32'h8000_0004, 32'hAA00_0000, 4'b1000); // lane 1 byte 3 -> 0xAA
    mig_wr(32'h8000_0008, 32'h00BB_0000, 4'b0100); // lane 2 byte 2 -> 0xBB
    mig_wr(32'h8000_000C, 32'h0000_00CC, 4'b0001); // lane 3 byte 0 -> 0xCC

    // 读回校验全部 16 个字，同时验证 100MHz 侧 128-bit 读行缓冲压缩为精确 4 次 MIG 读突发!
    rd_cnt_before = mig_rd_cmd_cnt;
    for (k = 0; k < 16; k = k + 1) begin : verify_mig
      reg [31:0] exp_w;
      exp_w = 32'hC0DE_0000 ^ (k * 32'h0102_0304);
      if (k == 0) exp_w[15: 8] = 8'h55;
      if (k == 1) exp_w[31:24] = 8'hAA;
      if (k == 2) exp_w[23:16] = 8'hBB;
      if (k == 3) exp_w[ 7: 0] = 8'hCC;
      mig_rd(32'h8000_0000 + (k * 4), rd_val);
      check_eq(rd_val, exp_w, "mig_ddr2_word_match");
    end
    check_eq(mig_rd_cmd_cnt - rd_cnt_before, 32'd4, "mig_rd_buf_4x_burst");

    // 写命中当前缓存的 128-bit 行 (line 3: 0x8000_0030..0x8000_003C) 必须失效 rd_buf -> 读回新值
    rd_cnt_before = mig_rd_cmd_cnt;
    mig_wr(32'h8000_0038, 32'hDEAD_BEEF, 4'b1111);
    mig_rd(32'h8000_0038, rd_val);
    check_eq(rd_val, 32'hDEAD_BEEF, "mig_rd_buf_snoop_inval");
    mig_rd(32'h8000_003C, rd_val);
    check_eq(rd_val, 32'hC0DE_0000 ^ (15 * 32'h0102_0304), "mig_rd_buf_refill_hit");
    check_eq(mig_rd_cmd_cnt - rd_cnt_before, 32'd1, "mig_rd_buf_1_refetch");

    // 突发 24 次 Posted Write 压测 (深度 16 连续满队反压 + 紧接读回严格保序 + 精确 6 次 MIG 读突发)
    for (k = 0; k < 24; k = k + 1) begin
      mig_wr(32'h8000_0040 + (k * 4), 32'hA5A5_0000 ^ (k * 32'h1122_3344), 4'b1111);
    end
    rd_cnt_before = mig_rd_cmd_cnt;
    for (k = 0; k < 24; k = k + 1) begin
      mig_rd(32'h8000_0040 + (k * 4), rd_val);
      check_eq(rd_val, 32'hA5A5_0000 ^ (k * 32'h1122_3344), "mig_cdc_burst_order");
    end
    check_eq(mig_rd_cmd_cnt - rd_cnt_before, 32'd6, "mig_cdc_burst_6x_rd");

    // 同址写->读->写->读高频交替压测 (验证 100MHz<->75MHz 连续相位滑移下零陈旧数据)
    for (k = 0; k < 8; k = k + 1) begin
      mig_wr(32'h8000_00A0, 32'hFACE_0000 + k, 4'b1111);
      mig_rd(32'h8000_00A0, rd_val);
      check_eq(rd_val, 32'hFACE_0000 + k, "mig_cdc_wr_rd_toggle");
    end

    // ------------------------------------------------------------------------
    // Test 6: Board MMIO GPIO (brcm,bcm6345-gpio: DIROUT/DAT/INPUT_RAW + 字节掩码)
    // ------------------------------------------------------------------------
    $display("[stage2] 6/7 Testing gpio_mmio (brcm,bcm6345-gpio LED/SW)...");
    repeat (4) @(posedge sys_clk);
    gpio_mmio_rd(32'h00, rd_val); check_eq(rd_val, 32'h0000_0000, "gpio_dirout_rst0");
    gpio_mmio_rd(32'h04, rd_val); check_eq(rd_val, 32'h00A5_1234, "gpio_dat_input_sync");
    gpio_mmio_rd(32'h08, rd_val); check_eq(rd_val, 32'h00A5_1234, "gpio_raw_input_sync");
    // 接管低 8 路 LED 输出 (DIROUT=0x00FF)，驱动 0x005A，高 8 路 LED 与 8 路 SW 仍反映物理输入
    gpio_mmio_wr(32'h00, 32'h0000_00FF, 4'b0001);
    gpio_mmio_wr(32'h04, 32'h0000_005A, 4'b0001);
    check_eq({8'd0, gpio_oe_tb},  32'h0000_00FF, "gpio_oe_low8");
    check_eq({8'd0, gpio_out_tb}, 32'h0000_005A, "gpio_out_5A");
    gpio_mmio_rd(32'h04, rd_val); check_eq(rd_val, 32'h00A5_125A, "gpio_dat_mixed_io");
    // 更新物理开关输入 SW=0x3C，验证 2-FF 同步更新
    gpio_in_tb = 24'h3C_5678;
    repeat (4) @(posedge sys_clk);
    gpio_mmio_rd(32'h04, rd_val); check_eq(rd_val, 32'h003C_565A, "gpio_dat_sw_updated");
    gpio_mmio_rd(32'h08, rd_val); check_eq(rd_val, 32'h003C_5678, "gpio_raw_sw_updated");

    // ------------------------------------------------------------------------
    // Test 7: 3-Clock-Domain VGA Read DMA (100MHz CPU -> 75MHz MIG -> 25MHz VGA + 翻页)
    // ------------------------------------------------------------------------
    $display("[stage2] 7/7 Testing vga_dma + mig_ddr2_bridge (100MHz/75MHz/25MHz streaming + page flip)...");
    // 写入双缓冲两帧 (Buffer A @ 0x8000_0100, Buffer B @ 0x8000_0180, 每帧 16x4=64 RGB565 = 32 字)
    for (k = 0; k < 32; k = k + 1) begin : init_fb
      reg [15:0] p0, p1, q0, q1;
      p0 = 16'h1000 + (k * 2);
      p1 = 16'h1000 + (k * 2) + 16'd1;
      q0 = 16'hA000 + (k * 2);
      q1 = 16'hA000 + (k * 2) + 16'd1;
      mig_wr(32'h8000_0100 + (k * 4), {p1, p0}, 4'b1111);
      mig_wr(32'h8000_0180 + (k * 4), {q1, q0}, 4'b1111);
    end
    // 读回尾字确保全部 Posted Write 均已落盘至 75 MHz ddr_mem
    mig_rd(32'h8000_01FC, rd_val);
    check_eq(rd_val, {16'hA03F, 16'hA03E}, "vga_dma_fb_drain_sync");

    ur_before      = dma_underrun_tgl;
    dma_fb_base_tb = 32'h8000_0100;
    dma_en_tb      = 1'b1;
    repeat (6) @(posedge vga_clk);
    dma_scan_en    = 1'b1;

    // 扫描第 1 帧 (Buffer A @ 0x8000_0100): 同时并发执行 CPU 读写压测 75 MHz 轮询仲裁
    dma_px_seen = 0;
    fork
      begin : frame1_check
        while (dma_px_seen < 64) begin
          @(posedge vga_clk);
          if (dma_px_active) begin
            exp_px = 16'h1000 + dma_px_seen[15:0];
            check_eq({16'd0, dma_px_rgb565}, {16'd0, exp_px}, "vga_dma_f1_px");
            dma_px_seen = dma_px_seen + 1;
          end
        end
      end
      begin : cpu_concurrent_load
        integer cj;
        reg [31:0] crd;
        for (cj = 0; cj < 16; cj = cj + 1) begin
          mig_wr(32'h8000_0200 + (cj * 4), 32'h55AA_0000 + cj, 4'b1111);
          mig_rd(32'h8000_0200 + (cj * 4), crd);
          check_eq(crd, 32'h55AA_0000 + cj, "vga_dma_conc_cpu");
        end
      end
    join
    check_eq({31'd0, dma_underrun_tgl}, {31'd0, ur_before}, "vga_dma_f1_no_underrun");

    // 立即切换帧缓冲基址至 Buffer B (0x8000_0180)，验证 VBLANK 无撕裂自动翻页!
    dma_fb_base_tb = 32'h8000_0180;
    dma_px_seen    = 0;
    while (dma_px_seen < 64) begin
      @(posedge vga_clk);
      if (dma_px_active) begin
        exp_px = 16'hA000 + dma_px_seen[15:0];
        check_eq({16'd0, dma_px_rgb565}, {16'd0, exp_px}, "vga_dma_f2_flip_px");
        dma_px_seen = dma_px_seen + 1;
      end
    end
    check_eq({31'd0, dma_underrun_tgl}, {31'd0, ur_before}, "vga_dma_f2_no_underrun");
    dma_scan_en = 1'b0;
    dma_en_tb   = 1'b0;

    // ------------------------------------------------------------------------
    // Test 8: OV5640 Write DMA -> DDR2 双缓冲乒乓 -> VGA 实时预览 + ONESHOT 抓拍
    //         (4 时钟域并发: 33.3MHz cam_pclk / 100MHz CPU / 75MHz MIG / 25MHz VGA)
    // ------------------------------------------------------------------------
    $display("[stage2] 8/8 Testing cam_dma -> MIG 3-way arbiter -> vga_dma live preview + oneshot...");
    // 配置双缓冲 BASE0=0x8000_0280, BASE1=0x8000_0300 (均落在 1 KB ddr_mem 范围内)
    cam_mmio_wr(32'h18, 32'h8000_0280);
    cam_mmio_wr(32'h1C, 32'h8000_0300);
    cam_mmio_rd(32'h18, rd_val); check_eq(rd_val, 32'h8000_0280, "cam_dma_base0_rd");
    cam_mmio_rd(32'h1C, rd_val); check_eq(rd_val, 32'h8000_0300, "cam_dma_base1_rd");
    cam_mmio_wr(32'h04, 32'h1A4); // W1C 清除所有历史中断与溢出
    // 开启 DMA_EN(bit9) | DMA_DBL_BUF(bit10) | FRAME_IRQ_EN(bit5) | CAM_RST_N(bit3)
    @(negedge cam_pclk); cam_vsync = 1'b0; cam_href = 1'b0;
    cam_mmio_wr(32'h00, 32'h0000_0628);
    repeat (6) @(posedge cam_pclk);

    // 发射 Frame 1 (64 RGB565 像素: 0x3000..0x303F) -> 应自动写入 BASE0 (0x8000_0280)
    @(negedge cam_pclk); cam_vsync = 1'b1;
    repeat (3) @(negedge cam_pclk);
    cam_vsync = 1'b0;
    repeat (2) @(negedge cam_pclk);
    cam_href = 1'b1;
    for (px_i = 0; px_i < 64; px_i = px_i + 1) begin
      exp_px = 16'h3000 + px_i[15:0];
      cam_d = exp_px[15:8]; @(negedge cam_pclk);
      cam_d = exp_px[7:0];  @(negedge cam_pclk);
    end
    cam_href = 1'b0;

    // 等待 DMA_DONE_IRQ (STAT[7]) 置位，校验 LAST_BUF==0 (BASE0) 与零溢出
    cam_mmio_rd(32'h04, rd_val);
    while (!rd_val[7]) cam_mmio_rd(32'h04, rd_val);
    check_eq({31'd0, rd_val[9]}, 32'd0, "cam_dma_f1_last_buf0");
    check_eq({31'd0, rd_val[8]}, 32'd0, "cam_dma_f1_no_ovf");
    check_eq({31'd0, cam_irq},   32'd1, "cam_dma_f1_irq_high");
    cam_mmio_wr(32'h04, 32'h0000_0084); // W1C DMA_DONE_IRQ + FRAME_IRQ

    // 启动 VGA Read DMA 指向 BASE0，同时并发发射 OV5640 Frame 2 (0x7000..0x703F -> BASE1) 与 CPU 读!
    ur_before      = dma_underrun_tgl;
    dma_fb_base_tb = 32'h8000_0280;
    dma_en_tb      = 1'b1;
    repeat (6) @(posedge vga_clk);
    dma_scan_en    = 1'b1;

    dma_px_seen = 0;
    fork
      // 通道 1 (25 MHz VGA Read DMA): 从 BASE0 实时扫描 Frame 1 全部 64 像素
      begin : live_vga_preview_f1
        while (dma_px_seen < 64) begin
          @(posedge vga_clk);
          if (dma_px_active) begin
            exp_px = 16'h3000 + dma_px_seen[15:0];
            check_eq({16'd0, dma_px_rgb565}, {16'd0, exp_px}, "cam2vga_live_f1_px");
            dma_px_seen = dma_px_seen + 1;
          end
        end
      end
      // 通道 2 (33.3 MHz OV5640 Write DMA): 同步将 Frame 2 写入乒乓缓冲 BASE1 (0x8000_0300)
      begin : cam_write_f2
        integer pi2;
        reg [15:0] px2;
        @(negedge cam_pclk); cam_vsync = 1'b1;
        repeat (3) @(negedge cam_pclk);
        cam_vsync = 1'b0;
        repeat (2) @(negedge cam_pclk);
        cam_href = 1'b1;
        for (pi2 = 0; pi2 < 64; pi2 = pi2 + 1) begin
          px2 = 16'h7000 + pi2[15:0];
          cam_d = px2[15:8]; @(negedge cam_pclk);
          cam_d = px2[7:0];  @(negedge cam_pclk);
        end
        cam_href = 1'b0;
      end
      // 通道 3 (100 MHz CPU): 并发回读 DDR2 校验 3 路仲裁零饿死
      begin : cpu_3way_check
        reg [31:0] c0;
        mig_rd(32'h8000_0280, c0);
        check_eq(c0, {16'h3001, 16'h3000}, "cam_dma_f1_cpu_readback");
      end
    join
    check_eq({31'd0, dma_underrun_tgl}, {31'd0, ur_before}, "cam2vga_f1_no_underrun");

    // 校验 Frame 2 落盘至 BASE1 (LAST_BUF==1)，并将 VGA 翻页至 BASE1 验证 64 像素实时预览
    cam_mmio_rd(32'h04, rd_val);
    while (!rd_val[7]) cam_mmio_rd(32'h04, rd_val);
    check_eq({31'd0, rd_val[9]}, 32'd1, "cam_dma_f2_last_buf1");
    check_eq({31'd0, rd_val[8]}, 32'd0, "cam_dma_f2_no_ovf");
    cam_mmio_wr(32'h04, 32'h0000_0084);

    dma_fb_base_tb = 32'h8000_0300;
    dma_px_seen    = 0;
    while (dma_px_seen < 64) begin
      @(posedge vga_clk);
      if (dma_px_active) begin
        exp_px = 16'h7000 + dma_px_seen[15:0];
        check_eq({16'd0, dma_px_rgb565}, {16'd0, exp_px}, "cam2vga_live_f2_px");
        dma_px_seen = dma_px_seen + 1;
      end
    end
    check_eq({31'd0, dma_underrun_tgl}, {31'd0, ur_before}, "cam2vga_f2_no_underrun");
    dma_scan_en = 1'b0;
    dma_en_tb   = 1'b0;

    // 验证 DMA_ONESHOT (bit11): 采完 1 帧 (0xB000..0xB03F -> BASE0) 后自动清零 DMA_EN!
    cam_mmio_wr(32'h00, 32'h0000_0A08); // ONESHOT=1, DBL=0, DMA_EN=1, CAM_RST_N=1
    repeat (6) @(posedge cam_pclk);
    @(negedge cam_pclk); cam_vsync = 1'b1;
    repeat (3) @(negedge cam_pclk);
    cam_vsync = 1'b0;
    repeat (2) @(negedge cam_pclk);
    cam_href = 1'b1;
    for (px_i = 0; px_i < 64; px_i = px_i + 1) begin
      exp_px = 16'hB000 + px_i[15:0];
      cam_d = exp_px[15:8]; @(negedge cam_pclk);
      cam_d = exp_px[7:0];  @(negedge cam_pclk);
    end
    cam_href = 1'b0;
    cam_mmio_rd(32'h04, rd_val);
    while (!rd_val[7]) cam_mmio_rd(32'h04, rd_val);
    cam_mmio_rd(32'h00, rd_val);
    check_eq({31'd0, rd_val[9]}, 32'd0, "cam_dma_oneshot_autoclr");
    mig_rd(32'h8000_0280, rd_val);
    check_eq(rd_val, {16'hB001, 16'hB000}, "cam_dma_oneshot_px01");

    if (fail_cnt == 0) begin
      $display("=================================================");
      $display("  Stage 2 Peripherals (SPI/VGA/DMA/GPIO/OV5640+DMA/MIG) PASS");
      $display("  RESULT : PASS");
    end
    else begin
      $display("  Stage 2 Peripherals FAIL (%0d errors)", fail_cnt);
      $display("  RESULT : FAIL");
    end
    $finish;
  end

endmodule
