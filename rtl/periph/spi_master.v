`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : spi_master (双视图 microSD SPI 主控制器)
// 编码规范 : 纯 Verilog-2001/2005 (零厂商原语，兼容 Vivado 综合与 Icarus 仿真)
// ----------------------------------------------------------------------------
// 【模块定位】
//   挂接于 soc_bus 的 0x1000_1000 .. 0x1000_1FFF (4 KB) 地址窗口，中断输出接入
//   PLIC Source 2，物理引脚直连 Nexys 4 DDR 板载 microSD 卡槽 (SPI 模式)。
//   本模块首创“双寄存器视图”共用同一套 8B TX/RX FIFO 与全模式 SPI 移位引擎：
//     - 视图 A (addr[8]=0, 0x1000_1000..0x1000_100F)：极简 BootROM / 裸机兼容视图，
//       同时暴露板级卡槽供电控制 SD_RESET 与插卡检测 SD_CD_N；
//     - 视图 B (addr[8]=1, 0x1000_1100..0x1000_117F)：标准 SiFive sifive,spi0 视图，
//       零补丁直连主线 Linux drivers/spi/spi-sifive.c + mmc_spi -> /dev/mmcblk0！
//
// 【双视图寄存器映射 (基址 0x1000_1000，is_sifive = addr[8]，off = addr[6:0])】
//   [视图 A — 传统 BootROM / 板级控制视图 (addr[8] == 0)]
//     +0x000 DATA : 写压入 TX FIFO (自动锁定 Mode 0 / MSB / 全双工 / 8-bit)；
//                   读返回最近一次收发锁存字节 rx_last 并弹出 RX FIFO
//     +0x004 STAT : [0]=BUSY (移位中或 TX 非空), [1]=SD_CD_N (2-FF 同步, 0=插卡),
//                   [2]=DONE_IRQ (单字节完成标志, 写 1 清零 W1C)
//     +0x008 CTRL : [0]=CS_N (写 1->OFF 拉高, 写 0->HOLD 拉低),
//                   [1]=SD_RESET (低有效使能卡槽供电, 复位=0), [2]=LEG_IRQ_EN
//     +0x00C DIV  : [11:0] 传统半周期分频 (= sckdiv + 1)
//
//   [视图 B — 标准 SiFive sifive,spi0 视图 (addr[8] == 1, 8 字节 TX/RX FIFO)]
//     +0x100 SCKDIV  : [11:0] f_sck = f_clk / (2 * (sckdiv + 1))
//     +0x104 SCKMODE : [1]=CPOL (空闲极性), [0]=CPHA (采样相位) -> 完整支持 Mode 0..3
//     +0x110 CSID    : [0]=0 (单片选 microSD，写忽略)
//     +0x114 CSDEF   : [0]=片选空闲电平 (复位=1，高电平无效)
//     +0x118 CSMODE  : [1:0]=0(AUTO 自动随帧拉低) / 2(HOLD 持续保持) / 3(OFF 强制释放)
//     +0x128 DELAY0  : [23:16]=sckcs, [7:0]=cssck (可读写配置保底寄存器)
//     +0x12C DELAY1  : [23:16]=interxfr, [7:0]=intercs (可读写配置保底寄存器)
//     +0x140 FMT     : [1:0]=proto, [2]=endian(0=MSB, 1=LSB),
//                      [3]=dir(0=全双工写入 RX FIFO, 1=仅 TX 丢弃 RX),
//                      [19:16]=len(每帧位数 1..8, 复位=8)
//     +0x148 TXDATA  : 写压入 TX FIFO；读返回 {[31]=tx_full, 31'd0}
//     +0x14C RXDATA  : 读弹出 RX FIFO 并返回 {[31]=rx_empty, 23'd0, data[7:0]}
//     +0x150 TXMARK  : [2:0] TX 水位阈值 (IP[0] = (tx_eff_cnt < txmark))
//     +0x154 RXMARK  : [2:0] RX 水位阈值 (IP[1] = (rx_cnt > rxmark))
//     +0x160 FCTRL   : 0 (只读，无 SPI Flash XIP 模式)
//     +0x164 FFMT    : 0 (只读)
//     +0x170 IE      : [0]=txwm_ie, [1]=rxwm_ie (水位中断使能)
//     +0x174 IP      : [0]=txwm_ip, [1]=rxwm_ip (只读电平水位中断状态)
//
// 【核心机制与设计指标】
//   1. 8 字节双 FIFO 的分布式 LUTRAM 推断：
//      tx_fifo[0:7] 与 rx_fifo[0:7] 刻意不放入异步复位分支 (仅保留 initial 供仿真初始化)，
//      Vivado 可将其直接推断为 Artix-7 分布式 LUTRAM (RAM32X1D/RAM32M)，零异步复位扇出。
//   2. 计入在途字节的 TXWM 水位 (tx_eff_cnt = tx_cnt + busy)：
//      Linux spi-sifive.c 发送尾包时设 TXMARK=1 并等待 TXWM (tx_eff_cnt < 1 即全发完)。
//      若仅比较 tx_cnt，最后 1 字节刚出 FIFO 尚未移位完成就会误报空闲，导致驱动提前拉高
//      CS_N 截断末尾字节！把 busy 计入 tx_eff_cnt 完美解决这一隐蔽竞争。
//   3. Mode 0..3 / MSB & LSB / 1..8-bit / FMT.dir 逐字节快照隔离：
//      每次从 TX FIFO 弹出字节启动移位时，将 sckmode/endian/dir 锁存到 sh_* 快照寄存器，
//      避免移位中途软件改写配置污染在途帧；FMT.dir=1 时直接抑制 rx_push_req，
//      避免 Linux 只写大块数据时 RX FIFO 溢出或软件被迫空读。
//   4. 板卡异步输入保护：SD_CD_N 经两级 (* ASYNC_REG = "TRUE" *) 同步器消除亚稳态。
//
// 【双视图与全模式移位引擎架构图】
//   soc_bus (addr[8]=0 视图A / addr[8]=1 视图B)
//     |
//     +---> 配置寄存器 (sckdiv, sckmode, csmode, csdef, fmt_*, txmark/rxmark, ie_*)
//     |        |                                                      |
//     |        | (启动快照 sh_pol/sh_pha/sh_endian/sh_dir)            v
//     |        v                                             [TXWM/RXWM/LEG 中断] -> irq_o
//     +---> [8B TX LUTRAM FIFO] ---> [SPI 全模式移位引擎] ---> spi_sck / spi_mosi   (PLIC #2)
//     |                              (phase=0 前沿 / 1 后沿)   spi_cs_n (AUTO/HOLD/OFF)
//     +<--- [8B RX LUTRAM FIFO] <--- [done_rx_byte 采样]  <--- spi_miso
//           (FMT.dir=1 时抑制写入)   (PHA=0 前沿 / PHA=1 后沿)
//
// 【时序与握手契约】
//   - 标准 soc_bus 单拍 req/ack 握手 (do_req = req && !ack)，所有寄存器读写均固定 1 拍应答。
//   - 实板 100 MHz 主频下顶层传入 DEFAULT_DIV=250 -> INIT_SCKDIV=249 -> f_sck=200 kHz
//     (满足 microSD 上电初始化 <= 400 kHz 规范)；Linux 驱动初始化后自动改写 SCKDIV 提速。
// ============================================================================

module spi_master #(
  // 默认传统半周期分频数 (f_sck = f_clk / (2 * DEFAULT_DIV))：
  //   - 默认 125 : 50 MHz 下 200 kHz
  //   - 实板 250 : top_nexys4_ddr @ 100 MHz -> 200 kHz SD 初始化时钟
  //   - 仿真可设 1..4 显著加速 SPI 帧传输
  parameter [15:0] DEFAULT_DIV = 16'd125
)(
  // ---- 全局时钟与复位 (sys_clk 域，典型 100 MHz) ----
  input  wire        clk,       // 系统主时钟
  input  wire        rst,       // 高有效异步复位

  // ---- soc_bus 32-bit 从设备握手接口 (单拍应答) ----
  input  wire        req,       // 事务请求有效 (soc_bus 译码 0x1000_1xxx)
  input  wire        we,        // 写使能 (1=写，0=读)
  input  wire [31:0] addr,      // 字节地址 (addr[8] 选视图，addr[6:0] 选寄存器偏移)
  input  wire [31:0] wdata,     // 32 位写数据
  input  wire [3:0]  wstrb,     // 4 位字节写使能
  output reg         ack,       // 事务完成应答 (单拍高脉冲)
  output reg  [31:0] rdata,     // 32 位读出数据

  // ---- microSD 物理引脚 (SPI 模式: CMD=MOSI, DAT0=MISO, DAT3=CS_N) ----
  output reg         spi_sck,   // SPI 串行时钟 (空闲电平由 CPOL=sckmode[1] 决定)
  output reg         spi_mosi,  // 主发从收数据线 (空闲默认拉高 1，满足 SD 卡总线空闲要求)
  input  wire        spi_miso,  // 主收从发数据线 (接 microSD DAT0)
  output wire        spi_cs_n,  // 片选输出 (受 CSMODE / CSDEF 组合控制，接 microSD DAT3)
  output reg         sd_reset,  // 卡槽电源控制 (Nexys 4 DDR 低有效上电，复位=0 自动供电)
  input  wire        sd_cd_n,   // 卡槽插卡检测 (异步机械开关输入，0=已插卡，1=无卡)

  // ---- 中断请求输出 ----
  output wire        irq_o      // 高电平有效中断输出 (接 PLIC Source 2，汇聚传统与 SiFive 水位中断)
);

  // 将传统分频值 DEFAULT_DIV 转换为 SiFive sckdiv (= DEFAULT_DIV - 1)，输入 0 时安全钳位为 0
  localparam [11:0] INIT_SCKDIV = (DEFAULT_DIV == 16'd0)
                                  ? 12'd0
                                  : (DEFAULT_DIV[11:0] - 12'd1);

  // --------------------------------------------------------------------------
  // 1. SiFive sifive,spi0 架构配置寄存器
  // --------------------------------------------------------------------------
  reg [11:0] sckdiv;          // 时钟分频器: 半周期 = sckdiv + 1 个 sys_clk
  reg [1:0]  sckmode;         // [1]=CPOL (空闲时钟电平), [0]=CPHA (0=前沿采样, 1=后沿采样)
  reg        csdef;           // 片选空闲电平，复位=1 (高电平无效)
  reg [1:0]  csmode;          // 0=AUTO (随事务自动拉有效), 2=HOLD (强制保持有效), 3=OFF (强制释放)
  reg [15:0] delay0_cfg;      // {sckcs[7:0], cssck[7:0]}，保留软件读写一致性
  reg [15:0] delay1_cfg;      // {interxfr[7:0], intercs[7:0]}，保留软件读写一致性
  reg [1:0]  fmt_proto;       // 协议模式字段 (仅单线 SPI，回读保持)
  reg        fmt_endian;      // 位序: 0=MSB-first (SD 标准), 1=LSB-first
  reg        fmt_dir;         // 方向: 0=全双工 (收到的字节压入 RX FIFO), 1=仅 TX (丢弃 MISO)
  reg [3:0]  fmt_len;         // 帧位宽: 1..8 bits (复位=8，非法值运行时归一化为 8)
  reg [2:0]  txmark;          // TX 水位中断门限 (0..7)
  reg [2:0]  rxmark;          // RX 水位中断门限 (0..7)
  reg        ie_txwm;         // TX 水位中断使能 (IE[0])
  reg        ie_rxwm;         // RX 水位中断使能 (IE[1])

  // --------------------------------------------------------------------------
  // 2. 传统兼容视图中断与卡槽异步检测同步器
  // --------------------------------------------------------------------------
  reg        leg_irq_en;      // 视图 A 完成中断使能 (CTRL[2])
  reg        leg_irq_pend;    // 视图 A 完成中断挂起 (每字节移位结束置 1，写 STAT[2]=1 清零)
  // 2-FF ASYNC_REG 同步链：隔离机械卡槽开关抖动导致的亚稳态风险
  (* ASYNC_REG = "TRUE" *) reg sd_cd_s1;
  (* ASYNC_REG = "TRUE" *) reg sd_cd_s2;

  // --------------------------------------------------------------------------
  // 3. 8 字节 TX / RX 环形 FIFO 存储体 (无异步复位 -> 综合推断分布式 LUTRAM)
  // --------------------------------------------------------------------------
  reg [7:0]  tx_fifo [0:7];
  reg [2:0]  tx_rd;           // TX 出队指针 (送移位引擎)
  reg [2:0]  tx_wr;           // TX 入队指针 (CPU 写 DATA/TXDATA)
  reg [3:0]  tx_cnt;          // TX FIFO 当前有效字节数 (0..8)

  reg [7:0]  rx_fifo [0:7];
  reg [2:0]  rx_rd;           // RX 出队指针 (CPU 读 DATA/RXDATA)
  reg [2:0]  rx_wr;           // RX 入队指针 (移位引擎完成)
  reg [3:0]  rx_cnt;          // RX FIFO 当前有效字节数 (0..8)
  reg [7:0]  rx_last;         // 最近一次完成移位的接收字节 (供视图 A 读 +0x000 DATA 使用)

  // --------------------------------------------------------------------------
  // 4. 全模式 SPI 移位引擎状态寄存器
  // --------------------------------------------------------------------------
  reg        busy;            // 1 = 移位引擎正在传输一字节
  reg [11:0] div_cnt;         // 半周期倒计时计数器 (由 sckdiv 倒数至 0)
  reg [2:0]  bit_cnt;         // 当前帧剩余待发位数 (eff_len-1 递减至 0)
  reg        phase;           // 时钟相位标志: 0=等待前沿 (pol->~pol), 1=等待后沿 (~pol->pol)
  reg [7:0]  tx_sh;           // 发送移位寄存器
  reg [7:0]  rx_sh;           // 接收移位寄存器
  // 启动字节时锁存的格式快照，防止传输中软件预写下一笔配置造成当前字节错乱
  reg        sh_pol;
  reg        sh_pha;
  reg        sh_endian;
  reg        sh_dir;

  // --------------------------------------------------------------------------
  // 地址视图解码、FIFO 水位、片选控制与中断合成组合逻辑
  // --------------------------------------------------------------------------
  wire       is_sifive = addr[8];       // 0 = 视图 A (+0x000..+0x00C), 1 = 视图 B (+0x100..+0x174)
  wire [6:0] off       = addr[6:0];     // 视图内寄存器字节偏移
  wire       do_req    = req && !ack;   // 单拍有效事务门控

  wire       tx_full   = (tx_cnt == 4'd8);
  wire       tx_empty  = (tx_cnt == 4'd0);
  wire       rx_full   = (rx_cnt == 4'd8);
  wire       rx_empty  = (rx_cnt == 4'd0);

  // TXWM 水位判定 (SiFive 规范关键细节)：
  //   tx_eff_cnt 将移位器内正在发送的字节 (busy) 计入在途字节数，
  //   确保 Linux spi-sifive.c 设 txmark=1 时，必须等最后 1 字节的最后 1 bit 彻底发完
  //   (tx_cnt==0 && busy==0) 才拉高 ip_txwm，杜绝片选提前释放。
  wire [3:0] tx_eff_cnt = tx_cnt + (busy ? 4'd1 : 4'd0);
  wire       ip_txwm    = (tx_eff_cnt < {1'b0, txmark});
  wire       ip_rxwm    = (rx_cnt > {1'b0, rxmark});

  // 片选生成逻辑：
  //   - CSMODE=2 (HOLD): 持续有效，支持跨多字节帧保持 CS_N=0 (Linux spi-sifive.c 常用)
  //   - CSMODE=0 (AUTO): 只要有在途字节或 TX FIFO 非空即自动拉有效，排空后自动释放
  //   - CSMODE=3 (OFF) : cs_active=0，强制输出空闲电平 csdef
  wire       cs_active  = (csmode == 2'd2) || ((csmode == 2'd0) && (busy || !tx_empty));
  assign     spi_cs_n   = cs_active ? ~csdef : csdef;

  // PLIC Source 2 电平中断：视图 A 完成中断与视图 B TXWM/RXWM 水位中断逻辑或
  assign     irq_o      = (leg_irq_en && leg_irq_pend) ||
                          (ie_txwm && ip_txwm) ||
                          (ie_rxwm && ip_rxwm);

  // --------------------------------------------------------------------------
  // FIFO 并发推进与 CPHA=0/1 末尾位采样对齐组合逻辑
  // --------------------------------------------------------------------------
  // TX 入队：视图 A 写 +0x000 DATA 或视图 B 写 +0x148 TXDATA 且未满
  wire tx_push_req = do_req && we && !tx_full && (
                       (!is_sifive && (off == 7'h00)) ||
                       ( is_sifive && (off == 7'h48)));
  // TX 出队：移位器空闲且 TX FIFO 非空，立即零拍衔接启动下一字节
  wire tx_pop_req  = !busy && !tx_empty;

  // 移位引擎半周期节拍与整字节结束判据
  wire shift_tick  = busy && (div_cnt == 12'd0);
  wire shift_done  = shift_tick && phase && (bit_cnt == 3'd0);

  // 末尾位采样拼装 (零额外周期入队 RX FIFO)：
  //   - sh_pha=0 (Mode 0/2): 最后 1 bit 已在前半拍 (phase=0) 采入 rx_sh，直接输出 rx_sh；
  //   - sh_pha=1 (Mode 1/3): 最后 1 bit 恰好在本拍后沿 (phase=1) 采样，须组合拼入 spi_miso！
  wire [7:0] done_rx_byte = sh_pha
                            ? (sh_endian ? {spi_miso, rx_sh[7:1]} : {rx_sh[6:0], spi_miso})
                            : rx_sh;

  // RX 入队：受 !sh_dir 门控 —— 当 FMT.dir=1 (TX-only) 时直接抑制写入 RX FIFO，避免垃圾堆积
  wire rx_push_req = shift_done && !sh_dir && !rx_full;
  // RX 出队：视图 A 读 +0x000 DATA 或视图 B 读 +0x14C RXDATA 且 RX 非空
  wire rx_pop_req  = do_req && !we && !rx_empty && (
                       (!is_sifive && (off == 7'h00)) ||
                       ( is_sifive && (off == 7'h4C)));

  // 启动一字节时的长度归一化 (1..8 bits，0 或 >8 统一按 8 处理) 与 MSB 左对齐预处理：
  //   当 fmt_len < 8 且 MSB-first 时，左移 (8 - eff_len) 使最高有效位对齐 bit[7] 统一移出。
  wire [3:0] eff_len     = (fmt_len == 4'd0 || fmt_len > 4'd8) ? 4'd8 : fmt_len;
  wire [7:0] tx_head     = tx_fifo[tx_rd];
  wire [7:0] tx_msb_load = tx_head << (4'd8 - eff_len);

  // 仿真初始化 FIFO 内容 (综合器将其转为 LUTRAM 初始值，不产生异步复位布线)
  integer fi;
  initial begin
    for (fi = 0; fi < 8; fi = fi + 1) begin
      tx_fifo[fi] = 8'd0;
      rx_fifo[fi] = 8'd0;
    end
  end

  // --------------------------------------------------------------------------
  // 主时序块：双 FIFO 维护、双视图寄存器译码与全模式 SPI 移位引擎
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      ack          <= 1'b0;
      rdata        <= 32'd0;
      sckdiv       <= INIT_SCKDIV;
      sckmode      <= 2'b00;        // 默认 SPI Mode 0 (CPOL=0, CPHA=0)
      csdef        <= 1'b1;         // 片选空闲高电平
      csmode       <= 2'd0;         // AUTO (空闲时 spi_cs_n = csdef = 1)
      delay0_cfg   <= 16'h0101;     // SiFive 规范复位默认值
      delay1_cfg   <= 16'h0001;
      fmt_proto    <= 2'd0;
      fmt_endian   <= 1'b0;         // 默认 MSB-first
      fmt_dir      <= 1'b0;         // 默认全双工
      fmt_len      <= 4'd8;         // 默认 8-bit 字节传输
      txmark       <= 3'd0;
      rxmark       <= 3'd0;
      ie_txwm      <= 1'b0;
      ie_rxwm      <= 1'b0;
      leg_irq_en   <= 1'b0;
      leg_irq_pend <= 1'b0;
      sd_cd_s1     <= 1'b1;         // 复位默认按未插卡状态初始化同步器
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
      // 两级同步板载卡槽检测信号
      sd_cd_s1 <= sd_cd_n;
      sd_cd_s2 <= sd_cd_s1;

      // ---- 1. TX FIFO 写入与并发计数维护 ----
      // 同拍若同时发生 CPU 推入与移位器弹出 ({1,1})，tx_cnt 保持不变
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

      // ---- 2. RX FIFO 写入与并发计数维护 ----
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

      // ---- 3. 双视图寄存器读写译码 (视图 A 兼容视图 + 视图 B SiFive sifive,spi0) ----
      if (do_req) begin
        if (we) begin
          rdata <= 32'd0;
          if (!is_sifive) begin
            // [视图 A 写译码: +0x000..+0x00C]
            case (off)
              7'h00: begin
                // 兼容视图单字节发射自动锁定 Mode 0 / MSB / 全双工 / 8-bit，
                // 确保 BootROM 裸机流程不因先前软件改过 SiFive FMT/SCKMODE 而出错
                sckmode    <= 2'b00;
                fmt_endian <= 1'b0;
                fmt_dir    <= 1'b0;
                fmt_len    <= 4'd8;
              end
              7'h04: begin
                // STAT[2]: W1C 清除传统单字节完成中断挂起位
                if (wdata[2]) leg_irq_pend <= 1'b0;
              end
              7'h08: begin
                // CTRL: 将传统 CS_N 位映射为 SiFive 的 csdef=1 + OFF/HOLD 模式
                csdef      <= 1'b1;
                csmode     <= wdata[0] ? 2'd3 : 2'd2; // 1=OFF(CS高), 0=HOLD(CS低)
                sd_reset   <= wdata[1];
                leg_irq_en <= wdata[2];
              end
              7'h0C: begin
                // DIV: 传统半周期分频值转 SiFive sckdiv (= div - 1)
                sckdiv <= (wdata[11:0] == 12'd0) ? 12'd0 : (wdata[11:0] - 12'd1);
              end
              default: ;
            endcase
          end
          else begin
            // [视图 B 写译码: 标准 SiFive sifive,spi0 +0x100..+0x170]
            case (off)
              7'h00: sckdiv <= wdata[11:0];
              7'h04: begin
                sckmode <= wdata[1:0];
                // 空闲时改写 CPOL 立即刷新 spi_sck 空闲极性，确保片选拉低前时钟已稳定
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
            // [视图 A 读译码: +0x000..+0x00C]
            case (off)
              7'h00:   rdata <= {24'd0, rx_last};
              7'h04:   rdata <= {29'd0, leg_irq_pend, sd_cd_s2, (busy || !tx_empty)};
              7'h08:   rdata <= {29'd0, leg_irq_en, sd_reset, spi_cs_n};
              7'h0C:   rdata <= {19'd0, ({1'b0, sckdiv} + 13'd1)};
              default: rdata <= 32'd0;
            endcase
          end
          else begin
            // [视图 B 读译码: 标准 SiFive sifive,spi0 +0x100..+0x174]
            case (off)
              7'h00:   rdata <= {20'd0, sckdiv};
              7'h04:   rdata <= {30'd0, sckmode};
              7'h10:   rdata <= 32'd0;                                         // CSID=0
              7'h14:   rdata <= {31'd0, csdef};
              7'h18:   rdata <= {30'd0, csmode};
              7'h28:   rdata <= {8'd0, delay0_cfg[15:8], 8'd0, delay0_cfg[7:0]};
              7'h2C:   rdata <= {8'd0, delay1_cfg[15:8], 8'd0, delay1_cfg[7:0]};
              7'h40:   rdata <= {12'd0, fmt_len, 12'd0, fmt_dir, fmt_endian, fmt_proto};
              7'h48:   rdata <= {tx_full, 31'd0};                              // TXDATA: bit[31]=FULL
              7'h4C:   rdata <= rx_empty ? {1'b1, 31'd0} : {1'b0, 23'd0, rx_fifo[rx_rd]}; // RXDATA: bit[31]=EMPTY
              7'h50:   rdata <= {29'd0, txmark};
              7'h54:   rdata <= {29'd0, rxmark};
              7'h60:   rdata <= 32'd0;                                         // FCTRL=0
              7'h64:   rdata <= 32'd0;                                         // FFMT=0
              7'h70:   rdata <= {30'd0, ie_rxwm, ie_txwm};
              7'h74:   rdata <= {30'd0, ip_rxwm, ip_txwm};
              default: rdata <= 32'd0;
            endcase
          end
        end
      end

      // ---- 4. 全模式 SPI 移位引擎 (完整支持 Mode 0/1/2/3 与 MSB/LSB 位序) ----
      if (!busy) begin
        if (tx_pop_req) begin
          // 启动新字节：锁存当前模式快照并装载半周期分频器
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
            // CPHA=0 (Mode 0/2): 在第一个时钟前沿到来之前，必须提前将第 1 位放到 MOSI 上稳定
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
            // CPHA=1 (Mode 1/3): 完整字节装入 tx_sh，留待第一个前沿 (phase=0) 才推出首位
            tx_sh <= fmt_endian ? tx_head : tx_msb_load;
          end
        end
        else begin
          // 彻底空闲时持续跟踪 sckmode[1] (CPOL) 空闲极性
          spi_sck <= sckmode[1];
        end
      end
      else begin
        if (div_cnt == 12'd0) begin
          div_cnt <= sckdiv;
          if (!phase) begin
            // ---- 前沿 (Leading Edge: CPOL -> ~CPOL) ----
            spi_sck <= ~sh_pol;
            phase   <= 1'b1;
            if (!sh_pha) begin
              // CPHA=0: 前沿采样 MISO (LSB-first 右移入高位，MSB-first 左移入低位)
              rx_sh <= sh_endian ? {spi_miso, rx_sh[7:1]} : {rx_sh[6:0], spi_miso};
            end
            else begin
              // CPHA=1: 前沿推出当前位 MOSI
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
            // ---- 后沿 (Trailing Edge: ~CPOL -> CPOL) ----
            spi_sck <= sh_pol;
            phase   <= 1'b0;
            if (sh_pha) begin
              // CPHA=1: 后沿采样 MISO
              rx_sh <= sh_endian ? {spi_miso, rx_sh[7:1]} : {rx_sh[6:0], spi_miso};
            end
            if (bit_cnt == 3'd0) begin
              // 本字节最后 1 bit 完成：释放 busy、刷新视图 A rx_last/完成中断、MOSI 归高
              // (若 !sh_dir，done_rx_byte 已同拍通过 rx_push_req 压入 RX FIFO)
              busy         <= 1'b0;
              rx_last      <= done_rx_byte;
              leg_irq_pend <= 1'b1;
              spi_mosi     <= 1'b1;
            end
            else begin
              bit_cnt <= bit_cnt - 3'd1;
              if (!sh_pha) begin
                // CPHA=0: 后沿提前切换下一位 MOSI，保证下一前沿有半个周期的建立时间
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
