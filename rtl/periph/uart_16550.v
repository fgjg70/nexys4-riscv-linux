`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// 模块名称 : uart_16550 (标准 NS16550A 兼容异步串口控制器)
// 编码规范 : 纯 Verilog-2001/2005 (零厂商原语，兼容 Vivado 综合与 Icarus 仿真)
// ----------------------------------------------------------------------------
// 【模块定位】
//   挂接于 soc_bus 的 0x1000_0000 .. 0x1000_0FFF 地址窗口，中断输出接入 PLIC
//   Source 1，直接驱动 Nexys 4 DDR 板载 FT2232HQ USB-UART 桥 (115200 8N1)。
//   按 reg-shift = 2 (32-bit 字对齐) 布局，零补丁兼容 OpenSBI 与 Linux 主线
//   drivers/tty/serial/8250/8250_of.c (设备树: compatible = "ns16550a"; reg-shift = <2>;)。
//
// 【寄存器映射 (基址 0x1000_0000，reg_sel = addr[4:2]，低 8 位有效)】
//   +0x00 (sel=0) : DLAB=0 读=RBR (弹出 RX FIFO), 写=THR (压入 TX FIFO)
//                   DLAB=1 读写=DLL (波特率分频低 8 位)
//   +0x04 (sel=1) : DLAB=0 读写=IER ([0]=RX 数据可用使能, [1]=THRE 空中断使能)
//                   DLAB=1 读写=DLM (波特率分频高 8 位)
//   +0x08 (sel=2) : 读=IIR (0xC4=RX 可用, 0xC2=THRE 空, 0xC1=无中断; bit[7:6]=11 表示 16550A FIFO)
//                   写=FCR ([1]=清空 RX FIFO, [2]=清空 TX FIFO)
//   +0x0C (sel=3) : LCR (复位 0x03=8N1; [7]=DLAB 分频锁存切换位)
//   +0x10 (sel=4) : MCR ([4]=LOOP 内部环回，将 uart_txd 内部回连至 RX 供驱动自检)
//   +0x14 (sel=5) : LSR (RO: [6]=TEMT 彻底发完, [5]=THRE TX FIFO 空, [1]=OE 接收溢出[读清], [0]=DR RX 非空)
//   +0x18 (sel=6) : MSR (RO: 固定返回 0xB0 = DCD/DSR/CTS 就绪，防止流控挂死)
//   +0x1C (sel=7) : SCR (R/W: 8-bit 暂存器，供 Linux 8250 驱动识别 16550A 芯片类型)
//
// 【核心机制与设计指标】
//   1. 16x 波特率分频 + 高精度中心点采样 RX 状态机：
//      完全遵循 NS16550A 的 16x 除数语义：Baud = CLK_HZ / (16 * {DLM, DLL})，
//      故每比特周期 bit_cycles = {DLM, DLL} * 16 (未编程 DLM/DLL 时默认用 CLK_HZ/BAUD_HZ)。
//      RX 侧不采用粗糙的 16 倍子时钟分频器，而是直接用 21-bit 系统时钟计数器在
//      检测到同步后起始位低电平 (rx_s2==0) 时等待 1.5*bit_cycles 精准对准 Bit 0 中心，
//      随后每 bit_cycles (重载 bit_reload = bit_cycles - 1) 依次采样 Bit 0..7 (LSB-first)
//      并在 Stop 位中心产生 rx_done_pulse，采样相位误差 < 1 个系统时钟周期 (10 ns @ 100 MHz)。
//   2. 防 Linux 8250 中断风暴的 thre_ip 边沿锁存机制 (最易踩坑点！)：
//      若简单把 THRE 中断写成电平式 (ier[1] && tx_empty)，当 Linux 8250 驱动无新字节可发、
//      仅通过读 IIR 确认中断后退出 ISR 时，irq_o 仍持续为高，将引发 PLIC 死循环中断风暴。
//      本模块实现标准 NS16550A 的 thre_ip 锁存器：仅在“复位 / TX 清空 / TX FIFO 最后 1 字节
//      出队变空瞬间 / TX 已空时软件置位 IER[1] 上升沿”置 1，并在“写 THR”或“读 IIR 且返回
//      THRE (0xC2，未被更高优先级的 RX 遮蔽)”时自动清 0，彻底消除中断风暴。
//   3. 16 字节 TX / RX 环形 FIFO：支持同拍并发推入/弹出；21-bit 计数器收敛消除 32-bit 冗余；
//      RX 物理输入经两级 (* ASYNC_REG = "TRUE" *) 同步器消除跨时钟域亚稳态。
//
// 【串口帧与 RX 中心点采样时序图 (8N1, LSB-first)】
//   uart_rxd : ~~~~\_____[ D0 ][ D1 ][ D2 ][ D3 ][ D4 ][ D5 ][ D6 ][ D7 ][STOP]~~~~
//                   ^        ^     ^     ^     ^     ^     ^     ^     ^     ^
//                rx_s2==0  +1.5T  +1T   +1T   +1T   +1T   +1T   +1T   +1T   +1T
//                触发接收  采D0   采D1  采D2  采D3  采D4  采D5  采D6  采D7  发 rx_done_pulse
//                (T = bit_cycles = (div_reg==0) ? CLK_HZ/BAUD_HZ : div_reg * 16)
//
// 【时序与握手契约】
//   - 标准 soc_bus 单拍 req/ack 握手 (do_req = req && !ack)，读写均固定 1 拍响应。
//   - 中断输出 irq_o 为高电平有效 (接 PLIC Source 1)，优先级：RX Data Available > THRE。
//   - 高有效异步复位 (posedge rst)：uart_txd 复位为 1 (空闲高电平)，thre_ip 复位为 1。
// ============================================================================

module uart_16550 #(
  parameter CLK_HZ     = 50_000_000, // 系统主时钟频率 (实板 rv32_soc 传入 100_000_000)
  parameter BAUD_HZ    = 115_200,    // 默认上电波特率 (DLM=DLL=0 时生效；仿真可调高加速)
  parameter FIFO_AW    = 4,          // TX FIFO 地址位宽 (4 -> 16B, 8 -> 256B LUTRAM)
  parameter RX_FIFO_AW = FIFO_AW     // RX FIFO 地址位宽 (12 -> 4096B 单块 RAMB36E1 硬核 BRAM = 355ms@115200!)
)(
  // ---- 全局时钟与复位 (sys_clk 域) ----
  input  wire        clk,           // 系统主时钟
  input  wire        rst,           // 高有效异步复位

  // ---- soc_bus 32-bit 从设备握手接口 (单拍应答) ----
  input  wire        req,           // 事务请求有效 (由 soc_bus 译码 0x1000_0xxx / 0x1000_6xxx)
  input  wire        we,            // 写使能 (1=写，0=读)
  input  wire [31:0] addr,          // 字节地址 (内部按 reg-shift=2 取 addr[4:2])
  input  wire [31:0] wdata,         // 32 位写数据 (仅低 8 位有效)
  input  wire [3:0]  wstrb,         // 4 位字节写使能
  output reg         ack,           // 事务完成应答 (单拍高脉冲)
  output reg  [31:0] rdata,         // 32 位读出数据 (有效字节位于 [7:0]，高 24 位补 0)

  // ---- 物理串口引脚、Modem 控制输出、辅助脚监测与中断输出 ----
  output reg         uart_txd,      // 串行发送脚 (空闲=1，起始位=0，8N1)
  input  wire        uart_rxd,      // 串行接收脚 (异步外部输入，内部经 2-FF 同步)
  output wire        dtr_n,         // 标准 NS16550A DTR# (~MCR[0]，复位高；UART1 接 ESP RST#)
  output wire        rts_n,         // 标准 NS16550A RTS# (~MCR[1]，复位高；UART1 接 ESP CH_PD)
  input  wire [3:0]  aux_in,        // 4 位辅助只读输入 (UART1 接 JD10/JD8/JD7/JD4，防 Vivado 裁剪 PULLUP)
  output wire        irq_o,         // 高电平有效中断请求 (接 PLIC Source 1 / Source 6)

  // ---- 仿真观测辅助输出 (仅用于 Testbench 零延迟抓取控制台打印，不影响综合功能) ----
  output reg         tx_push_pulse, // CPU 向 THR 写入 1 字节的当拍延迟一拍单周期脉冲
  output reg  [7:0]  tx_push_byte   // 与 tx_push_pulse 对齐的发送字节内容
);

  // 未编程 DLL/DLM 时使用的默认单比特系统时钟周期数 (100 MHz / 115200 ≈ 868)
  localparam [20:0]         DEFAULT_BIT_CYCLES = (CLK_HZ / BAUD_HZ);
  localparam                FIFO_DEPTH         = (1 << FIFO_AW);
  localparam [FIFO_AW:0]    FIFO_FULL          = (1 << FIFO_AW);
  localparam [FIFO_AW:0]    FIFO_ZERO          = {(FIFO_AW+1){1'b0}};
  localparam [FIFO_AW:0]    FIFO_ONE           = {{FIFO_AW{1'b0}}, 1'b1};
  localparam [FIFO_AW-1:0]  PTR_ZERO           = {FIFO_AW{1'b0}};
  localparam [FIFO_AW-1:0]  PTR_ONE            = {{(FIFO_AW-1){1'b0}}, 1'b1};

  localparam                RX_DEPTH           = (1 << RX_FIFO_AW);
  localparam [15:0]         RX_DEPTH_16        = (16'd1 << RX_FIFO_AW);
  localparam [RX_FIFO_AW:0] RX_FULL            = (1 << RX_FIFO_AW);
  localparam [RX_FIFO_AW:0] RX_ZERO            = {(RX_FIFO_AW+1){1'b0}};
  localparam [RX_FIFO_AW:0] RX_ONE             = {{RX_FIFO_AW{1'b0}}, 1'b1};
  localparam [RX_FIFO_AW-1:0] RX_PTR_ZERO      = {RX_FIFO_AW{1'b0}};
  localparam [RX_FIFO_AW-1:0] RX_PTR_ONE       = {{(RX_FIFO_AW-1){1'b0}}, 1'b1};

  // --------------------------------------------------------------------------
  // NS16550A 架构控制/状态寄存器
  // --------------------------------------------------------------------------
  reg [7:0] ier;        // Interrupt Enable Register (+0x04, DLAB=0): [0]=ERBFI, [1]=ETBEI
  reg [7:0] lcr;        // Line Control Register     (+0x0C): 复位 8'h03 (8N1), [7]=DLAB
  reg [7:0] mcr;        // Modem Control Register    (+0x10): [0]=DTR, [1]=RTS, [4]=LOOP
  reg [7:0] scr;        // Scratchpad Register       (+0x1C): 8-bit 通用暂存
  reg [7:0] dll;        // Divisor Latch Low         (+0x00, DLAB=1)
  reg [7:0] dlm;        // Divisor Latch High        (+0x04, DLAB=1)
  reg       thre_ip;    // 标准 NS16550A THRE 边沿触发式中断挂起锁存 (防 8250 中断风暴)
  reg       lsr_oe;     // LSR[1] RX Overrun Error (RX FIFO 满溢出置位，读 LSR 清零)

  wire dlab     = lcr[7];  // 1 = 偏移 +0x00/+0x04 切换为分频锁存器 DLL/DLM
  wire loop_en  = mcr[4];  // 1 = 将 uart_txd 内部环回至 RX 同步器输入
  assign dtr_n  = ~mcr[0]; // 复位 mcr=0 -> dtr_n=1 (释放外部器件复位)
  assign rts_n  = ~mcr[1]; // 复位 mcr=0 -> rts_n=1 (保持外部器件使能)

  // --------------------------------------------------------------------------
  // TX 环形 FIFO (256B 分布式 LUTRAM) + RX 环形 FIFO (4 KB 单块硬核 BRAM FWFT)
  // --------------------------------------------------------------------------
  (* ram_style = "distributed" *) reg [7:0] tx_fifo [0:FIFO_DEPTH-1];
  reg [FIFO_AW-1:0]    tx_head, tx_tail;
  reg [FIFO_AW:0]      tx_cnt;

  (* ram_style = "block" *) reg [7:0] rx_fifo [0:RX_DEPTH-1];
  reg [RX_FIFO_AW-1:0] rx_head, rx_tail;
  reg [RX_FIFO_AW:0]   rx_cnt;
  reg [7:0]            rx_bram_q;
  reg                  rx_byp_vld;
  reg [7:0]            rx_byp_data;

  wire tx_empty = (tx_cnt == FIFO_ZERO);
  wire tx_full  = (tx_cnt == FIFO_FULL);
  wire rx_empty = (rx_cnt == RX_ZERO);
  wire rx_full  = (rx_cnt == RX_FULL);
  wire [7:0] tx_head_data = tx_fifo[tx_head];
  wire [7:0] rx_head_data = rx_byp_vld ? rx_byp_data : rx_bram_q;

  // --------------------------------------------------------------------------
  // 16x 波特率分频换算逻辑 (21-bit 防溢出设计)
  // --------------------------------------------------------------------------
  // 为什么位宽精确选 21-bit？
  //   标准 NS16550A 16-bit 分频寄存器最大值为 65535，乘以 16x 得 1,048,560 < 2^20；
  //   但在 RX 接收启动时需要计算 1.5 * bit_cycles (最大 1,572,840 < 2^21)，
  //   因此 21-bit 既杜绝 1.5 倍加法溢出，又比 32-bit 节省比较器进位链与综合面积。
  wire [15:0] div_reg    = {dlm, dll};
  wire [20:0] bit_cycles = (div_reg == 16'd0) ? DEFAULT_BIT_CYCLES
                         : {1'b0, div_reg, 4'b0000};
  wire [20:0] bit_reload = (bit_cycles > 21'd1) ? (bit_cycles - 21'd1) : 21'd0;

  // --------------------------------------------------------------------------
  // TX 串行移位器状态寄存器
  // --------------------------------------------------------------------------
  reg        tx_busy;     // 1 = 正在发送一帧 (1 起始 + 8 数据 + 1 停止 = 10 bit)
  reg [9:0]  tx_sh;       // 10 位移位寄存器: {stop(1), data[7:0], start(0)}，逐位右移
  reg [3:0]  tx_bits;     // 剩余待发送位数 (10 递减至 1)
  reg [20:0] tx_cnt_cyc;  // 单比特周期倒计时器

  // --------------------------------------------------------------------------
  // RX 移位器与跨时钟域输入同步器 (支持 MCR[4] 内部环回)
  // --------------------------------------------------------------------------
  wire rxd_mux = loop_en ? uart_txd : uart_rxd;
  // ASYNC_REG 属性强制 Vivado 将两级同步触发器紧邻布置在同一 Slice 内，最大化 MTBF
  (* ASYNC_REG = "TRUE" *) reg       rx_s1;
  (* ASYNC_REG = "TRUE" *) reg       rx_s2;
  (* ASYNC_REG = "TRUE" *) reg [3:0] aux_s1;
  (* ASYNC_REG = "TRUE" *) reg [3:0] aux_s2;
  reg        rx_busy;        // 1 = 已检测到起始位，正在按中心点采样一帧
  reg [3:0]  rx_bits;        // 已采样数据位数 (0..7 采数据位，8 时采停止位中心结束)
  reg [7:0]  rx_sh;          // 接收移位缓冲 (右移实现 LSB-first)
  reg [20:0] rx_cnt_cyc;     // 采样点倒计时器 (首次装 1.5*bit_cycles，后续装 bit_reload)
  reg        rx_done_pulse;  // 一帧接收完成单拍脉冲，触发写入 RX FIFO 或置位 OE
  reg [7:0]  rx_done_byte;   // 锁存待入队的 8 位接收字节

  // --------------------------------------------------------------------------
  // 中断仲裁与 IIR / LSR 实时状态拼装 (严格优先级：RX Data Available > THRE)
  // --------------------------------------------------------------------------
  wire rx_irq_req = ier[0] && !rx_empty;               // 电平条件：允许 RX 中断且 FIFO 非空
  wire tx_irq_req = ier[1] && thre_ip && tx_empty;     // 受 thre_ip 门控，防止读 IIR 后风暴
  assign irq_o    = rx_irq_req || tx_irq_req;

  // IIR[7:6]=2'b11 固定声明 FIFO 已使能 (NS16550A 标识)；bit[0]=0 表示有挂起中断
  wire [7:0] iir_val = rx_irq_req ? 8'hC4    // FIFOs enabled + Received Data Available (优先级高)
                     : tx_irq_req ? 8'hC2    // FIFOs enabled + THR Empty (优先级次之)
                     :              8'hC1;   // FIFOs enabled + No interrupt pending
  // LSR: [7]=0, [6]=TEMT(全空), [5]=THRE(TX FIFO 空), [4:2]=BI/FE/PE(0), [1]=OE, [0]=DR(RX 非空)
  wire [7:0] lsr_val = {1'b0, (tx_empty && !tx_busy), tx_empty, 3'b000, lsr_oe, !rx_empty};

  // reg-shift = 2 地址解码：对 soc_bus 输入加 1 拍寄存隔离，彻底切断 dcache->soc_bus->UART BRAM 时序路径
  reg        req_q;
  reg        we_q;
  reg [3:0]  addr_q;  // {addr[5], addr[4:2]}
  reg [7:0]  wdata_q;
  wire       bus_fire = req && !ack && !req_q;
  wire       do_req   = req_q;
  wire       ext_reg  = addr_q[3];
  wire [2:0] reg_sel  = addr_q[2:0];

  // --------------------------------------------------------------------------
  // CPU 读写事件与 FIFO 并发动作解码 (全部源自本地 FF，零跨模块组合路径!)
  // --------------------------------------------------------------------------
  wire cpu_tx_push  = do_req && we_q  && !ext_reg && !dlab && (reg_sel == 3'd0) && !tx_full;   // 写 THR 且未满
  wire cpu_rx_pop   = do_req && !we_q && !ext_reg && !dlab && (reg_sel == 3'd0) && !rx_empty;  // 读 RBR 且非空
  wire cpu_tx_clear = do_req && we_q  && !ext_reg && (reg_sel == 3'd2) && wdata_q[2];          // 写 FCR[2] 清 TX FIFO
  wire cpu_rx_clear = do_req && we_q  && !ext_reg && (reg_sel == 3'd2) && wdata_q[1];          // 写 FCR[1] 清 RX FIFO
  wire cpu_iir_read = do_req && !we_q && !ext_reg && (reg_sel == 3'd2);                        // 读 IIR (可能清 thre_ip)
  wire cpu_lsr_read = do_req && !we_q && !ext_reg && (reg_sel == 3'd5);                        // 读 LSR (清 lsr_oe)
  wire cpu_ier_wr   = do_req && we_q  && !ext_reg && !dlab && (reg_sel == 3'd1);               // 写 IER (检测 IER[1] 上升沿)

  wire tx_pop_now   = !tx_busy && !tx_empty && !cpu_tx_clear;      // 移位器空闲且 TX FIFO 有数据
  wire rx_push_now  = rx_done_pulse && !rx_full && !cpu_rx_clear;  // 收到完整字节且 RX FIFO 未满
  wire rx_ovf_now   = rx_done_pulse &&  rx_full && !cpu_rx_clear;  // 收到完整字节但 RX FIFO 已满 -> OE
  wire rx_byp_hit   = rx_push_now && (cpu_rx_pop ? (rx_cnt == RX_ONE) : rx_empty);

  // --------------------------------------------------------------------------
  // 独立无复位同步存储体：TX=分布式 LUTRAM，RX=单块硬核 BRAM (SDP FWFT 预取)
  // --------------------------------------------------------------------------
  wire [RX_FIFO_AW-1:0] rx_rd_addr = cpu_rx_clear ? RX_PTR_ZERO
                                   : cpu_rx_pop   ? (rx_head + RX_PTR_ONE)
                                   :                rx_head;
  always @(posedge clk) begin
    if (!rst && !cpu_tx_clear && cpu_tx_push) tx_fifo[tx_tail] <= wdata_q;
    if (!rst && !cpu_rx_clear && rx_push_now) rx_fifo[rx_tail] <= rx_done_byte;
    rx_bram_q <= rx_fifo[rx_rd_addr];
  end

  // --------------------------------------------------------------------------
  // 主时序块：寄存器读写、THRE/OE 标志维护、双环形 FIFO 指针与 TX/RX 串行引擎
  // --------------------------------------------------------------------------
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      req_q         <= 1'b0;
      we_q          <= 1'b0;
      addr_q        <= 4'd0;
      wdata_q       <= 8'd0;
      ack           <= 1'b0;
      rdata         <= 32'd0;
      ier           <= 8'd0;
      lcr           <= 8'h03;  // 默认 8 位数据、无校验、1 位停止 (8N1)，DLAB=0
      mcr           <= 8'd0;
      scr           <= 8'd0;
      dll           <= 8'd0;
      dlm           <= 8'd0;
      thre_ip       <= 1'b1;   // 复位时 TX FIFO 为空，软件一旦置位 IER[1] 即可触发首次 THRE
      lsr_oe        <= 1'b0;
      tx_head       <= PTR_ZERO;
      tx_tail       <= PTR_ZERO;
      tx_cnt        <= FIFO_ZERO;
      rx_head       <= RX_PTR_ZERO;
      rx_tail       <= RX_PTR_ZERO;
      rx_cnt        <= RX_ZERO;
      rx_byp_vld    <= 1'b0;
      rx_byp_data   <= 8'd0;
      uart_txd      <= 1'b1;   // UART 空闲线电平必须为高 (Mark)
      tx_busy       <= 1'b0;
      tx_sh         <= 10'h3FF;
      tx_bits       <= 4'd0;
      tx_cnt_cyc    <= 21'd0;
      rx_s1         <= 1'b1;   // 同步器复位为 1，防止复位释放首拍误判成起始位 0
      rx_s2         <= 1'b1;
      aux_s1        <= 4'hF;
      aux_s2        <= 4'hF;
      rx_busy       <= 1'b0;
      rx_bits       <= 4'd0;
      rx_sh         <= 8'd0;
      rx_cnt_cyc    <= 21'd0;
      rx_done_pulse <= 1'b0;
      rx_done_byte  <= 8'd0;
      tx_push_pulse <= 1'b0;
      tx_push_byte  <= 8'd0;
    end
    else begin
      req_q         <= bus_fire;
      if (bus_fire) begin
        we_q        <= we;
        addr_q      <= addr[5:2];
        wdata_q     <= wdata[7:0];
      end
      ack           <= do_req;
      // 仿真观测边带：将每次合法的 THR 写入延迟 1 拍以脉冲方式抛出供 TB 直接打印字符
      tx_push_pulse <= cpu_tx_push;
      if (cpu_tx_push) tx_push_byte <= wdata_q;

      // ---- 1. LSR[1] Overrun Error (OE) 标志维护 ----
      // RX FIFO 满时仍有新字节到达则置位 OE；软件读 LSR 后清除 (溢出优先于同拍读清)
      if (rx_ovf_now)        lsr_oe <= 1'b1;
      else if (cpu_lsr_read) lsr_oe <= 1'b0;

      // ---- 2. 标准 NS16550A THRE 中断挂起锁存维护 (防 Linux 8250 中断风暴核心) ----
      // 优先级 1: CPU 向 THR 写入新字节 -> FIFO 不再为空，立刻清除旧 THRE 挂起
      if (cpu_tx_push) begin
        thre_ip <= 1'b0;
      end
      // 优先级 2: 三种标准置位事件：
      //   (a) FCR[2] 清空 TX FIFO；
      //   (b) TX FIFO 恰好从 1 字节出队变为 0 字节的变空边沿 (tx_pop_now && tx_cnt==1)；
      //   (c) TX FIFO 已空状态下软件将 IER[1] 由 0 写 1 (匹配 Linux serial8250_start_tx 契约)。
      else if (cpu_tx_clear || (tx_pop_now && (tx_cnt == FIFO_ONE)) ||
               (cpu_ier_wr && wdata_q[1] && !ier[1] && tx_empty)) begin
        thre_ip <= 1'b1;
      end
      // 优先级 3: CPU 读 IIR 且本次返回的是 THRE (0xC2，注意须确保未被更高优先级 rx_irq_req 遮蔽)
      //   -> 硬件自动清零 thre_ip，驱动处理完即可退出 ISR 而不会触发无限重入中断风暴！
      else if (cpu_iir_read && !rx_irq_req && tx_irq_req) begin
        thre_ip <= 1'b0;
      end

      // ---- 3. CPU 寄存器读写响应 ----
      if (do_req) begin
        if (we_q) begin
          rdata <= 32'd0;
          if (!ext_reg) begin
            case (reg_sel)
              3'd0: if (dlab) dll <= wdata_q;                 // DLAB=0 时写 THR 由 TX FIFO 逻辑接管
              3'd1: if (dlab) dlm <= wdata_q;
                    else      ier <= {4'd0, wdata_q[3:0]};    // NS16550A IER 高 4 位恒为 0
              3'd2: ;                                         // FCR 清空位已由 cpu_tx_clear/cpu_rx_clear 解码
              3'd3: lcr <= wdata_q;
              3'd4: mcr <= wdata_q;
              3'd7: scr <= wdata_q;
              default: ;
            endcase
          end
        end
        else if (ext_reg) begin
          case (reg_sel)
            3'd0: rdata <= {{(15-RX_FIFO_AW){1'b0}}, rx_cnt, {(15-FIFO_AW){1'b0}}, tx_cnt};
            3'd1: rdata <= {16'h4E58, RX_DEPTH_16};           // "NX" + RX FIFO 深度 (0x4E581000=4KB)
            3'd2: rdata <= {27'd0, rx_s2, aux_s2};            // +0x28: 实时脚电平 [4]=RXD, [3:0]=aux_in
            default: rdata <= 32'd0;
          endcase
        end
        else begin
          case (reg_sel)
            3'd0: rdata <= {24'd0, dlab ? dll : (rx_empty ? 8'd0 : rx_head_data)};
            3'd1: rdata <= {24'd0, dlab ? dlm : ier};
            3'd2: rdata <= {24'd0, iir_val};
            3'd3: rdata <= {24'd0, lcr};
            3'd4: rdata <= {24'd0, mcr};
            3'd5: rdata <= {24'd0, lsr_val};
            3'd6: rdata <= {24'd0, 8'hB0};                  // MSR: DCD=1, DSR=1, CTS=1
            3'd7: rdata <= {24'd0, scr};
            default: rdata <= 32'd0;
          endcase
        end
      end

      // ---- 4. TX FIFO 指针与计数维护 ----
      // FCR[2] 清空优先级最高；正常运行时用 2-bit {push, pop} 保证同拍一进一出时 tx_cnt 不变
      if (cpu_tx_clear) begin
        tx_head <= PTR_ZERO;
        tx_tail <= PTR_ZERO;
        tx_cnt  <= FIFO_ZERO;
      end
      else begin
        if (cpu_tx_push) begin
          tx_tail <= tx_tail + PTR_ONE;
        end
        if (tx_pop_now) begin
          tx_head <= tx_head + PTR_ONE;
        end
        case ({cpu_tx_push, tx_pop_now})
          2'b10: tx_cnt <= tx_cnt + FIFO_ONE;
          2'b01: tx_cnt <= tx_cnt - FIFO_ONE;
          default: ;
        endcase
      end

      // ---- 5. TX 串行发送状态机 (8N1 = 1 起始位 + 8 数据位 LSB-first + 1 停止位) ----
      if (tx_pop_now) begin
        // 从 TX FIFO 队头取 1 字节拼成 10-bit 帧并立刻拉低起始位，零空闲拍启动发送
        tx_busy    <= 1'b1;
        tx_sh      <= {1'b1, tx_head_data, 1'b0};
        tx_bits    <= 4'd10;
        tx_cnt_cyc <= bit_reload;
        uart_txd   <= 1'b0; // 立即拉低起始位
      end
      else if (tx_busy) begin
        if (tx_cnt_cyc == 21'd0) begin
          if (tx_bits == 4'd1) begin
            // 停止位保持满一个 bit_cycles 后结束本帧，恢复空闲高电平
            tx_busy  <= 1'b0;
            uart_txd <= 1'b1;
          end
          else begin
            // 右移 1 位并把下一待发位 (tx_sh[1]) 推到 uart_txd，高位补停止位 1
            tx_sh      <= {1'b1, tx_sh[9:1]};
            uart_txd   <= tx_sh[1];
            tx_bits    <= tx_bits - 4'd1;
            tx_cnt_cyc <= bit_reload;
          end
        end
        else begin
          tx_cnt_cyc <= tx_cnt_cyc - 21'd1;
        end
      end

      // ---- 6. RX 两级异步同步与高精度中心点采样接收状态机 ----
      rx_s1         <= rxd_mux;
      rx_s2         <= rx_s1;
      aux_s1        <= aux_in;
      aux_s2        <= aux_s1;
      rx_done_pulse <= 1'b0;

      if (!rx_busy) begin
        // 空闲态监测起始位低电平；装载 1.5 * bit_cycles 直接跨过起始位并精准命中 Bit 0 中点
        if (rx_s2 == 1'b0) begin
          rx_busy    <= 1'b1;
          rx_bits    <= 4'd0;
          rx_cnt_cyc <= {1'b0, bit_cycles[20:1]} + bit_cycles; // 1.5 位后采样 bit 0 中心
        end
      end
      else begin
        if (rx_cnt_cyc == 21'd0) begin
          if (rx_bits < 4'd8) begin
            // 逐位右移采集 D0..D7 (先到 LSB 最终落于 rx_sh[0]，后到 MSB 落于 rx_sh[7])
            rx_sh      <= {rx_s2, rx_sh[7:1]};
            rx_bits    <= rx_bits + 4'd1;
            rx_cnt_cyc <= bit_reload;
          end
          else begin
            // 第 9 次计数归零已抵达停止位中心：释放接收机并在下一拍将数据推入 RX FIFO
            rx_busy       <= 1'b0;
            rx_done_pulse <= 1'b1;
            rx_done_byte  <= rx_sh;
          end
        end
        else begin
          rx_cnt_cyc <= rx_cnt_cyc - 21'd1;
        end
      end

      // ---- 7. RX FIFO 指针、计数与 BRAM FWFT 写读同址旁路维护 ----
      if (cpu_rx_clear) begin
        rx_head     <= RX_PTR_ZERO;
        rx_tail     <= RX_PTR_ZERO;
        rx_cnt      <= RX_ZERO;
        rx_byp_vld  <= 1'b0;
      end
      else begin
        if (rx_push_now) begin
          rx_byp_data <= rx_done_byte;
        end
        rx_byp_vld <= rx_byp_hit;
        if (rx_push_now) begin
          rx_tail <= rx_tail + RX_PTR_ONE;
        end
        if (cpu_rx_pop) begin
          rx_head <= rx_head + RX_PTR_ONE;
        end
        case ({rx_push_now, cpu_rx_pop})
          2'b10: rx_cnt <= rx_cnt + RX_ONE;
          2'b01: rx_cnt <= rx_cnt - RX_ONE;
          default: ;
        endcase
      end
    end
  end

endmodule
