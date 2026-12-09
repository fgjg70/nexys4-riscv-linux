`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// tb_difftest.v — 纯 Verilog-2001 逐指令提交追踪测试台 (配合 tools/difftest.py)
// ----------------------------------------------------------------------------
// 用途:
//   挂接完整 rv32_soc (8 KB VIPT I$/D$ + 256 B L0D + Sv32 MMU + CLINT/PLIC/UART/SPI)
//   并输出逐条退休指令与陷阱/xRET 精确事件流至 +trace=<path>，供独立 Python
//   RV32IMA-Zicsr-Sv32 黄金参考模型逐条指令比对 (PC / rd / wdata / trap / priv)。
//
// plusargs:
//   +ram=<hex>         加载至 0x8000_0000 的统一镜像 (每行 32-bit hex)
//   +trace=<file>      输出提交追踪日志路径 (默认 difftest.trace)
//   +max_cycles=<N>    最大仿真周期 (默认 500000)
//   +ram_lat=<N>       主存响应延迟拍数 (默认 4)
//   +direct=1          直接从 0x8000_0000 启动 (跳过 BootROM 10 拍跳转，便于纯镜像比对)
// 结束协议:
//   软件写 tohost (0x8003_F000) != 0 (+ fence.i) 即停机退出。
// ============================================================================

module tb_difftest;
  localparam TCLK_HALF  = 5;              // 100 MHz 等效时钟
  localparam RAM_WORDS  = 65536;          // 256 KB 统一 RAM (0x8000_0000 .. 0x8003_FFFF)
  localparam TOHOST_IDX = 32'h0003_F000 / 4;

  reg        clk;
  reg        rst;
  reg [31:0] cycles;
  reg [31:0] max_cycles;
  integer    ram_lat;
  integer    trace_fd;

  initial begin
    clk        = 1'b0;
    rst        = 1'b1;
    cycles     = 32'd0;
    max_cycles = 32'd500000;
    ram_lat    = 4;
    trace_fd   = 0;
  end
  always #(TCLK_HALF) clk = ~clk;

  wire        ram_req, ram_we;
  wire [31:0] ram_addr, ram_wdata;
  wire [3:0]  ram_wstrb;
  reg         ram_ack;
  reg  [31:0] ram_rdata;
  reg         ram_err;

  wire        uart_txd;
  wire        spi_sck, spi_mosi, spi_cs_n, sd_reset;
  wire [3:0]  vga_r, vga_g, vga_b;
  wire        vga_hs, vga_vs;
  wire        cam_pwdn, cam_rst_n, cam_sio_c, cam_sio_d_oe;
  wire [31:0] dbg_pc, dbg_id_pc, dbg_instr;
  wire        dbg_illegal;
  wire        uart_tx_pulse;
  wire [7:0]  uart_tx_byte;

  reg         vga_clk;
  initial     vga_clk = 1'b0;
  always #20  vga_clk = ~vga_clk;

  rv32_soc #(
    .RESET_PC        (`SOC_RAM_BASE),
    .CLK_HZ          (100_000_000),
    .BAUD_HZ         (115_200),
    .CLINT_TICK_DIV  (1),
    .SPI_DEFAULT_DIV (16'd2),
    .SCCB_HZ         (1_000_000)
  ) u_soc (
    .clk               (clk),
    .rst               (rst),
    .ram_req           (ram_req),
    .ram_we            (ram_we),
    .ram_addr          (ram_addr),
    .ram_wdata         (ram_wdata),
    .ram_wstrb         (ram_wstrb),
    .ram_ack           (ram_ack),
    .ram_rdata         (ram_rdata),
    .ram_err           (ram_err),
    .uart_txd          (uart_txd),
    .uart_rxd          (1'b1),
    .uart1_txd         (),
    .uart1_rxd         (1'b1),
    .uart1_dtr_n       (),
    .uart1_rts_n       (),
    .uart1_aux_in      (4'hF),
    .spi_sck           (spi_sck),
    .spi_mosi          (spi_mosi),
    .spi_miso          (spi_mosi),
    .spi_cs_n          (spi_cs_n),
    .sd_reset          (sd_reset),
    .sd_cd_n           (1'b0),
    .vga_clk           (vga_clk),
    .vga_rst           (rst),
    .vga_dma_en        (),
    .vga_fb_base       (),
    .vga_dma_underrun  (1'b0),
    .vga_px_active     (),
    .vga_px_x          (),
    .vga_px_y          (),
    .vga_px_rgb565     (16'd0),
    .vga_r             (vga_r),
    .vga_g             (vga_g),
    .vga_b             (vga_b),
    .vga_hs            (vga_hs),
    .vga_vs            (vga_vs),
    .cam_pclk          (1'b0),
    .cam_vsync         (1'b0),
    .cam_href          (1'b0),
    .cam_d             (8'd0),
    .cam_pwdn          (cam_pwdn),
    .cam_rst_n         (cam_rst_n),
    .cam_sio_c         (cam_sio_c),
    .cam_sio_d_oe      (cam_sio_d_oe),
    .cam_sio_d_in      (1'b1),
    .cam_stream_rd_en  (1'b0),
    .cam_stream_rgb565 (),
    .cam_stream_empty  (),
    .cam_dma_en        (),
    .cam_dma_dbl       (),
    .cam_dma_vsync_inv (),
    .cam_dma_byte_swap (),
    .cam_dma_base0     (),
    .cam_dma_base1     (),
    .cam_dma_done_tgl  (1'b0),
    .cam_dma_last_buf  (1'b0),
    .cam_dma_ovf_tgl   (1'b0),
    .cam_dma_busy      (1'b0),
    .gpio_in           (29'd0),
    .gpio_out          (),
    .gpio_oe           (),
    .ps2_clk_i         (1'b1),
    .ps2_clk_oe        (),
    .ps2_dat_i         (1'b1),
    .ps2_dat_oe        (),
    .seg_cathode       (),
    .seg_dp            (),
    .seg_an            (),
    .ext_irq_in        (2'd0),
    .dbg_pc            (dbg_pc),
    .dbg_id_pc         (dbg_id_pc),
    .dbg_instr         (dbg_instr),
    .dbg_illegal       (dbg_illegal),
    .uart_tx_pulse     (uart_tx_pulse),
    .uart_tx_byte      (uart_tx_byte)
  );

  // ---- 256 KB 行为统一 RAM (可配多拍延迟) ----
  reg [31:0] ram_mem [0:RAM_WORDS-1];
  reg        ram_pend;
  integer    ram_cnt;
  reg [31:0] ram_addr_q, ram_wdata_q;
  reg [3:0]  ram_wstrb_q;
  reg        ram_we_q;

  wire [31:0] ram_off   = ram_addr   - `SOC_RAM_BASE;
  wire [31:0] ram_off_q = ram_addr_q - `SOC_RAM_BASE;

  integer i, rc;
  reg [8*256-1:0] ram_file;
  reg [8*256-1:0] trace_file;

  initial begin
    for (i = 0; i < RAM_WORDS; i = i + 1) ram_mem[i] = 32'd0;
    if ($value$plusargs("ram=%s", ram_file)) begin
      $readmemh(ram_file, ram_mem);
      $display("[tb_difftest] loaded RAM: %0s", ram_file);
    end
    trace_file = "difftest.trace";
    rc = $value$plusargs("trace=%s", trace_file);
    rc = $value$plusargs("max_cycles=%d", max_cycles);
    rc = $value$plusargs("ram_lat=%d", ram_lat);
    if (ram_lat < 1) ram_lat = 1;

    trace_fd = $fopen(trace_file, "w");
    if (trace_fd == 0) begin
      $display("ERROR: failed to open trace file %0s", trace_file);
      $finish;
    end

    repeat (5) @(posedge clk);
    rst = 1'b0;
  end

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ram_ack     <= 1'b0;
      ram_rdata   <= 32'd0;
      ram_err     <= 1'b0;
      ram_pend    <= 1'b0;
      ram_cnt     <= 0;
      ram_addr_q  <= 32'd0;
      ram_wdata_q <= 32'd0;
      ram_wstrb_q <= 4'b0000;
      ram_we_q    <= 1'b0;
    end
    else begin
      ram_ack <= 1'b0;
      ram_err <= 1'b0;

      if (!ram_pend) begin
        if (ram_req && !ram_ack) begin
          if (ram_lat == 1) begin
            ram_ack <= 1'b1;
            if (ram_off >= (RAM_WORDS * 4)) begin
              ram_err   <= 1'b1;
              ram_rdata <= 32'd0;
            end
            else if (ram_we) begin
              if (ram_wstrb[0]) ram_mem[ram_off[17:2]][ 7: 0] <= ram_wdata[ 7: 0];
              if (ram_wstrb[1]) ram_mem[ram_off[17:2]][15: 8] <= ram_wdata[15: 8];
              if (ram_wstrb[2]) ram_mem[ram_off[17:2]][23:16] <= ram_wdata[23:16];
              if (ram_wstrb[3]) ram_mem[ram_off[17:2]][31:24] <= ram_wdata[31:24];
              ram_rdata <= 32'd0;
            end
            else begin
              ram_rdata <= ram_mem[ram_off[17:2]];
            end
          end
          else begin
            ram_pend    <= 1'b1;
            ram_cnt     <= ram_lat - 1;
            ram_addr_q  <= ram_addr;
            ram_wdata_q <= ram_wdata;
            ram_wstrb_q <= ram_wstrb;
            ram_we_q    <= ram_we;
          end
        end
      end
      else begin
        if (ram_cnt == 1) begin
          ram_pend <= 1'b0;
          ram_ack  <= 1'b1;
          if (ram_off_q >= (RAM_WORDS * 4)) begin
            ram_err   <= 1'b1;
            ram_rdata <= 32'd0;
          end
          else if (ram_we_q) begin
            if (ram_wstrb_q[0]) ram_mem[ram_off_q[17:2]][ 7: 0] <= ram_wdata_q[ 7: 0];
            if (ram_wstrb_q[1]) ram_mem[ram_off_q[17:2]][15: 8] <= ram_wdata_q[15: 8];
            if (ram_wstrb_q[2]) ram_mem[ram_off_q[17:2]][23:16] <= ram_wdata_q[23:16];
            if (ram_wstrb_q[3]) ram_mem[ram_off_q[17:2]][31:24] <= ram_wdata_q[31:24];
            ram_rdata <= 32'd0;
          end
          else begin
            ram_rdata <= ram_mem[ram_off_q[17:2]];
          end
        end
        else begin
          ram_cnt <= ram_cnt - 1;
        end
      end
    end
  end

  // ---- 精确逐拍追踪退休指令与陷阱 (仅使用纯 Verilog-2001 分层观测，零 RTL 侵入) ----
  // 将 EX 拍执行时的特权级随 EX/MEM -> MEM/WB 流水寄存器同步打两拍，确保 mret/sret 退休时记录其原特权级
  reg [1:0] ex_mem_priv_d;
  reg [1:0] mem_wb_priv_d;
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ex_mem_priv_d <= `PRIV_M;
      mem_wb_priv_d <= `PRIV_M;
    end
    else begin
      if (u_soc.u_cpu.trap_enter)
        ex_mem_priv_d <= `PRIV_M;
      else if (!u_soc.u_cpu.hold_mem)
        ex_mem_priv_d <= u_soc.u_cpu.priv_o;

      if (u_soc.u_cpu.any_bus_fault)
        mem_wb_priv_d <= `PRIV_M;
      else if (!u_soc.u_cpu.hold_mem)
        mem_wb_priv_d <= ex_mem_priv_d;
    end
  end

  wire        retire_en = !rst && u_soc.u_cpu.instret_inc;
  wire [31:0] retire_pc = u_soc.u_cpu.mem_wb_pc;
  wire [4:0]  retire_rd = u_soc.u_cpu.wb_reg_write ? u_soc.u_cpu.wb_rd : 5'd0;
  wire [31:0] retire_wd = u_soc.u_cpu.wb_reg_write ? u_soc.u_cpu.wb_data : 32'd0;

  wire        trap_en   = !rst && u_soc.u_cpu.trap_enter;
  wire        trap_busf = u_soc.u_cpu.any_bus_fault;
  wire [31:0] trap_c32  = {u_soc.u_cpu.trap_cause[4], 27'd0, u_soc.u_cpu.trap_cause[3:0]};
  wire [31:0] trap_epc  = u_soc.u_cpu.trap_pc_sel;
  wire [31:0] trap_tval = u_soc.u_cpu.trap_tval;
  wire        trap_del  = u_soc.u_cpu.u_csr.trap_deleg;
  wire [1:0]  trap_oprv = u_soc.u_cpu.priv_o;

  // 非总线错陷阱 (exc_req / irq_take / ex_pend_trap_fire) 在 EX 拍触发时，其更老一条驻留
  // EX/MEM 的指令将在下一拍 (MEM/WB) 退休；延迟 1 拍写出该陷阱事件即可 100% 保持精确程序序!
  reg         pend_trap_vld;
  reg [31:0]  pend_trap_c32;
  reg [31:0]  pend_trap_epc;
  reg [31:0]  pend_trap_tval;
  reg         pend_trap_del;
  reg [1:0]   pend_trap_oprv;

  reg [31:0] retired_cnt;
  reg [31:0] trap_cnt;
  wire [31:0] tohost_word = ram_mem[TOHOST_IDX];

  always @(posedge clk or posedge rst) begin
    if (rst) begin
      retired_cnt    <= 32'd0;
      trap_cnt       <= 32'd0;
      pend_trap_vld  <= 1'b0;
      pend_trap_c32  <= 32'd0;
      pend_trap_epc  <= 32'd0;
      pend_trap_tval <= 32'd0;
      pend_trap_del  <= 1'b0;
      pend_trap_oprv <= 2'd0;
    end
    else begin
      cycles <= cycles + 32'd1;

      // 程序顺序: 1) 当前 WB 退休指令 -> 2) 上一拍挂起的 EX 陷阱 -> 3) 本拍总线错陷阱
      if (retire_en) begin
        $fwrite(trace_fd, "C %08x %02d %08x %0d\n", retire_pc, retire_rd, retire_wd, mem_wb_priv_d);
        retired_cnt <= retired_cnt + 32'd1;
      end
      if (pend_trap_vld) begin
        $fwrite(trace_fd, "T %08x %08x %08x %0d %0d\n",
                pend_trap_c32, pend_trap_epc, pend_trap_tval, pend_trap_del, pend_trap_oprv);
        trap_cnt      <= trap_cnt + 32'd1;
        pend_trap_vld <= 1'b0;
      end
      if (trap_en) begin
        if (trap_busf) begin
          $fwrite(trace_fd, "T %08x %08x %08x %0d %0d\n", trap_c32, trap_epc, trap_tval, trap_del, trap_oprv);
          trap_cnt <= trap_cnt + 32'd1;
        end
        else begin
          pend_trap_vld  <= 1'b1;
          pend_trap_c32  <= trap_c32;
          pend_trap_epc  <= trap_epc;
          pend_trap_tval <= trap_tval;
          pend_trap_del  <= trap_del;
          pend_trap_oprv <= trap_oprv;
        end
      end

      if (cycles > max_cycles) begin
        $fclose(trace_fd);
        $display("[tb_difftest] TIMEOUT (%0d cycles, retired=%0d, traps=%0d, pc=0x%08x)",
                 max_cycles, retired_cnt, trap_cnt, dbg_pc);
        $display("RESULT : TIMEOUT");
        $finish;
      end

      if (dbg_illegal) begin
        $fclose(trace_fd);
        $display("[tb_difftest] FAIL: unhandled illegal id_pc=0x%08x instr=0x%08x", dbg_id_pc, dbg_instr);
        $display("RESULT : FAIL");
        $finish;
      end

      if (tohost_word != 32'd0) begin
        $fclose(trace_fd);
        $display("[tb_difftest] DONE tohost=0x%08x cycles=%0d retired=%0d traps=%0d",
                 tohost_word, cycles, retired_cnt, trap_cnt);
        $display("RESULT : DONE");
        $finish;
      end
    end
  end

endmodule
