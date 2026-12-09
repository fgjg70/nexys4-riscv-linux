`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// soc_bus.v — 2 主 (D-Cache / I-Cache) × 10 从 统一片上总线仲裁与地址译码器
// ============================================================================
// 【模块定位】
//   - 位于 L1 Cache (Master 0: dcache, Master 1: icache) 与全部片上外设、BootROM、
//     外部 128 MB DDR2/RAM 之间，负责单一物理地址空间 (PA) 下的主设备仲裁、
//     地址译码、读写路由及非法访问精确报错。
//   - 纯 Verilog-2001，采用标准 32-bit `req / ack / err` 事务握手，杜绝组合环路。
//
// 【完整物理地址映射表 (与 rv32_defs.vh 及 Linux 设备树 DTS 严格对齐)】
//   +---------------------------+--------+---------+-----------------------------+------------------+
//   | 物理地址区间               | 容量   | 从端口  | 目标外设 / 存储器           | 特性与 PLIC 中断 |
//   +---------------------------+--------+---------+-----------------------------+------------------+
//   | 0x0000_1000..0x0000_4FFF  |  16 KB | Slave 0 | BootROM (bootrom.v)         | 只读/可缓存;写err|
//   | 0x0200_0000..0x0200_FFFF  |  64 KB | Slave 1 | CLINT (msip/mtimecmp/mtime) | MMIO;核内SW/Timer|
//   | 0x0C00_0000..0x0C3F_FFFF  |   4 MB | Slave 2 | PLIC (Source 1..7)          | MMIO;核外MEIP/SEIP|
//   | 0x1000_0000..0x1000_0FFF  |   4 KB | Slave 3 | NS16550A UART (8250 兼容)   | MMIO; PLIC Src 1 |
//   | 0x1000_1000..0x1000_1FFF  |   4 KB | Slave 4 | SPI microSD (Mode 0)        | MMIO; PLIC Src 2 |
//   | 0x1000_2000..0x1000_2FFF  |   4 KB | Slave 5 | VGA 640x480 控制器 + DMA基址| MMIO; PLIC Src 3 |
//   | 0x1000_3000..0x1000_3FFF  |   4 KB | Slave 6 | OV5640 摄像头 + SCCB/DMA    | MMIO; PLIC Src 4 |
//   | 0x1000_4000..0x1000_4FFF  |   4 KB | Slave 7 | GPIO(LED/SW/BTN) + 7段数码管| MMIO; bcm6345兼容|
//   | 0x1000_5000..0x1000_5FFF  |   4 KB | Slave 8 | PS/2 键盘 (altr,ps2-1.0)    | MMIO; PLIC Src 5 |
//   | 0x8000_0000..0x87FF_FFFF  | 128 MB | Slave 9 | 统一主存 (仿真RAM/MIG DDR2) | 可缓存(顶2M非缓) |
//   | 其余任意未映射地址         |   --   | 内部Err | err_ack_r 虚拟错误从设备    | 1拍返回ack=1,err=1|
//   +---------------------------+--------+---------+-----------------------------+------------------+
//
// 【核心仲裁与防错机制】
//   1. D-Side 严格优先于 I-Side (m0 > m1):
//      - 在五级顺序流水线中，D-Cache (MEM 级访存/脏行回写/MMU PTW 页表遍历) 处于
//        I-Cache (IF 级取指) 的下游。若 I-Cache 抢占总线，会阻塞已进入流水线后端
//        的访存指令，形成反压甚至拖慢关键的页表遍历；让 D-Cache 优先可第一时间
//        排空流水线后端，最大化整机 IPC。
//   2. 事务级非抢占锁定 (busy + owner):
//      - 总线空闲 (busy==0) 时采用 0 拍组合直通仲裁 (grant_m0/grant_m1)，零额外延迟；
//      - 一旦获权主机发起的事务未在当拍完成 (!bus_ack)，下拍立即锁存 busy=1 与
//        owner，强行保持该主机独占总线直至收到对应从设备的 bus_ack 才释放，防止
//        多拍 DDR2 事务在中途被另一主设备切换地址导致数据错乱。
//   3. 精确未映射与只读 BootROM 写错误 (err_ack_r):
//      - 对 BootROM 的写操作 (sel_rom && bus_we) 会屏蔽 rom_req 并触发 rom_wr_err；
//      - 任何未命中 10 个从设备的地址触发 unmapped；
//      - 两者统一经单拍寄存 `err_ack_r` 回送 `ack=1, err=1`，既与正常同步从设备
//        波形同构、杜绝组合环路，又让 CPU 精确捕获 Load/Store/Insn Access Fault。
//
// 【总线架构示意图】
//   +------------+                                        +-> Slave 0: BootROM (只读)
//   | Master 0   |--m0_*--+  [ 优先级 + 事务锁定仲裁 ]    +-> Slave 1: CLINT
//   | (D-Cache)  |        +-> busy/owner -> grant_m0/m1 ->+-> Slave 2: PLIC
//   +------------+        |      |                        +-> Slave 3..8: UART/SPI/VGA/CAM/GPIO/PS2
//   +------------+        |      v                        +-> Slave 9: 128 MB DDR2 / RAM (带 ram_err)
//   | Master 1   |--m1_*--+  [ 地址译码器 sel_* ] --------+-> 内部 err_ack_r (rom_wr_err || unmapped)
//   | (I-Cache)  |                                                |
//   +------------+  <------ bus_ack / bus_rdata / bus_err <-------+ (多路回传至当前获权主机)
// ============================================================================

module soc_bus (
  // ---- 系统时钟与复位 (SoC 主时钟域, 实板 100 MHz) ----
  input  wire        clk,
  input  wire        rst,

  // ---- Master 0: D-Cache (高优先级，涵盖 CPU 数据访存、脏行回写、MMIO 与硬件 PTW 读) ----
  input  wire        m0_req,      // 主 0 请求有效 (事务期间须保持至 m0_ack=1)
  input  wire        m0_we,       // 主 0 写使能 (1=写, 0=读)
  input  wire [31:0] m0_addr,     // 主 0 32-bit 物理字节地址 (字对齐)
  input  wire [31:0] m0_wdata,    // 主 0 32-bit 写数据
  input  wire [3:0]  m0_wstrb,    // 主 0 4-bit 字节写选通 (高有效)
  output wire        m0_ack,      // 主 0 事务完成应答脉冲 (高有效)
  output wire [31:0] m0_rdata,    // 主 0 32-bit 读回数据 (随 m0_ack 有效)
  output wire        m0_err,      // 主 0 总线访问错误 (随 m0_ack 有效，触发 Cause 5/7 或 PTW 错误)

  // ---- Master 1: I-Cache (低优先级，仅只读取指，涵盖缓存行回填与非缓存取指) ----
  input  wire        m1_req,      // 主 1 请求有效 (事务期间须保持至 m1_ack=1)
  input  wire        m1_we,       // 主 1 写使能 (I-Cache 恒绑 0，端口保留以维持对称总线格式)
  input  wire [31:0] m1_addr,     // 主 1 32-bit 物理取指地址 (字对齐)
  input  wire [31:0] m1_wdata,    // 主 1 写数据 (未用，恒为 0)
  input  wire [3:0]  m1_wstrb,    // 主 1 字节写选通 (未用，恒为 0)
  output wire        m1_ack,      // 主 1 事务完成应答脉冲
  output wire [31:0] m1_rdata,    // 主 1 32-bit 指令字
  output wire        m1_err,      // 主 1 总线访问错误 (触发 Insn Access Fault, Cause 1)

  // ---- Slave 0: BootROM (0x0000_1000 .. 0x0000_4FFF, 16 KB 只读) ----
  output wire        rom_req,
  output wire [31:0] rom_addr,
  input  wire        rom_ack,
  input  wire [31:0] rom_rdata,

  // ---- Slave 1: CLINT (0x0200_0000 .. 0x0200_FFFF, 64 KB) ----
  output wire        clint_req,
  output wire        clint_we,
  output wire [31:0] clint_addr,
  output wire [31:0] clint_wdata,
  output wire [3:0]  clint_wstrb,
  input  wire        clint_ack,
  input  wire [31:0] clint_rdata,

  // ---- Slave 2: PLIC (0x0C00_0000 .. 0x0C3F_FFFF, 4 MB) ----
  output wire        plic_req,
  output wire        plic_we,
  output wire [31:0] plic_addr,
  output wire [31:0] plic_wdata,
  output wire [3:0]  plic_wstrb,
  input  wire        plic_ack,
  input  wire [31:0] plic_rdata,

  // ---- Slave 3: NS16550A UART (0x1000_0000 .. 0x1000_0FFF, 4 KB, PLIC Source 1) ----
  output wire        uart_req,
  output wire        uart_we,
  output wire [31:0] uart_addr,
  output wire [31:0] uart_wdata,
  output wire [3:0]  uart_wstrb,
  input  wire        uart_ack,
  input  wire [31:0] uart_rdata,

  // ---- Slave 4: SPI microSD (0x1000_1000 .. 0x1000_1FFF, 4 KB, PLIC Source 2) ----
  output wire        spi_req,
  output wire        spi_we,
  output wire [31:0] spi_addr,
  output wire [31:0] spi_wdata,
  output wire [3:0]  spi_wstrb,
  input  wire        spi_ack,
  input  wire [31:0] spi_rdata,

  // ---- Slave 5: VGA 控制器 (0x1000_2000 .. 0x1000_2FFF, 4 KB, PLIC Source 3) ----
  output wire        vga_req,
  output wire        vga_we,
  output wire [31:0] vga_addr,
  output wire [31:0] vga_wdata,
  output wire [3:0]  vga_wstrb,
  input  wire        vga_ack,
  input  wire [31:0] vga_rdata,

  // ---- Slave 6: OV5640 摄像头控制器 (0x1000_3000 .. 0x1000_3FFF, 4 KB, PLIC Source 4) ----
  output wire        cam_req,
  output wire        cam_we,
  output wire [31:0] cam_addr,
  output wire [31:0] cam_wdata,
  output wire [3:0]  cam_wstrb,
  input  wire        cam_ack,
  input  wire [31:0] cam_rdata,

  // ---- Slave 7: 板载 GPIO (LED + SW + BTN) + 7 段数码管 (0x1000_4000 .. 0x1000_4FFF, 4 KB) ----
  output wire        gpio_req,
  output wire        gpio_we,
  output wire [31:0] gpio_addr,
  output wire [31:0] gpio_wdata,
  output wire [3:0]  gpio_wstrb,
  input  wire        gpio_ack,
  input  wire [31:0] gpio_rdata,

  // ---- Slave 8: USB-HID -> PS/2 键盘控制器 (0x1000_5000 .. 0x1000_5FFF, 4 KB, PLIC Source 5) ----
  output wire        ps2_req,
  output wire        ps2_we,
  output wire [31:0] ps2_addr,
  output wire [31:0] ps2_wdata,
  output wire [3:0]  ps2_wstrb,
  input  wire        ps2_ack,
  input  wire [31:0] ps2_rdata,

  // ---- Slave 10: NS16550A UART1 / Pmod JD ESP8266 无线协处理器 (0x1000_6000 .. 0x1000_6FFF, PLIC Src 6) ----
  output wire        uart1_req,
  output wire        uart1_we,
  output wire [31:0] uart1_addr,
  output wire [31:0] uart1_wdata,
  output wire [3:0]  uart1_wstrb,
  input  wire        uart1_ack,
  input  wire [31:0] uart1_rdata,

  // ---- Slave 9: 统一主存 (0x8000_0000 .. 0x87FF_FFFF, 128 MB DDR2 / 仿真 RAM) ----
  output wire        ram_req,
  output wire        ram_we,
  output wire [31:0] ram_addr,
  output wire [31:0] ram_wdata,
  output wire [3:0]  ram_wstrb,
  input  wire        ram_ack,
  input  wire [31:0] ram_rdata,
  input  wire        ram_err      // 外部主存口可返回额外错误 (如仿真越界检查；实板 MIG 桥恒为 0)
);

  // ==========================================================================
  // 1. 事务锁定型固定优先级仲裁 (m0 D-Cache > m1 I-Cache)
  // ==========================================================================
  // - busy==0 (空闲): 当拍组合裁决。只要 m0_req=1 就立即授予 m0；仅当 !m0_req && m1_req
  //   时授予 m1。零仲裁周期开销。
  // - busy==1 (在途): 严格维持已锁定的 owner 不变，即使另一主机此刻拉起 req 也不打断当前
  //   未完成事务，确保从设备看到的 addr/we/wdata 在 req->ack 全程保持稳定。
  reg  busy;
  reg  owner;    // 0 = m0 (D-Cache), 1 = m1 (I-Cache)

  wire grant_m0 = busy ? (owner == 1'b0) : m0_req;
  wire grant_m1 = busy ? (owner == 1'b1) : (!m0_req && m1_req);

  // 经仲裁多路复用后的统一总线请求通道 (任意时刻至多一个主设备驱动总线)
  wire        bus_req   = grant_m0 ? m0_req   : (grant_m1 ? m1_req   : 1'b0);
  wire        bus_we    = grant_m0 ? m0_we    : m1_we;
  wire [31:0] bus_addr  = grant_m0 ? m0_addr  : m1_addr;
  wire [31:0] bus_wdata = grant_m0 ? m0_wdata : m1_wdata;
  wire [3:0]  bus_wstrb = grant_m0 ? m0_wstrb : m1_wstrb;

  // ==========================================================================
  // 2. 物理地址空间译码与非法访问检测
  // ==========================================================================
  // 所有区间严格两两互斥，高位定长比对降低译码门级数，利于 100 MHz 时序收敛:
  //   - sel_rom  : [0x0000_1000, 0x0000_5000) -> 16 KB (注意不是从 0x0000_0000 开始，故用范围比较)
  //   - sel_clint: [0x0200_0000, 0x0201_0000) -> 64 KB (高 16 位精确匹配 16'h0200)
  //   - sel_plic : [0x0C00_0000, 0x0C40_0000) -> 4 MB  (高 10 位精确匹配 0x0C0>>2)
  //   - sel_uart .. sel_ps2: 各占 4 KB (1 页)，高 20 位依次为 20'h10000 .. 20'h10005，
  //     每外设独立 4 KB 页对齐，便于 Linux Sv32 ioremap 按页做独立 MMIO 映射!
  //   - sel_ram  : [0x8000_0000, 0x8800_0000) -> 128 MB (`SOC_RAM_MASK = 32'hF800_0000)
  wire sel_rom   = (bus_addr >= `SOC_ROM_BASE) && (bus_addr < (`SOC_ROM_BASE + 32'h0000_4000));
  wire sel_clint = (bus_addr[31:16] == 16'h0200);
  wire sel_plic  = (bus_addr[31:22] == 10'b0000_1100_00); // 0x0C00_0000 .. 0x0C3F_FFFF
  wire sel_uart  = (bus_addr[31:12] == 20'h10000);        // 0x1000_0000 .. 0x1000_0FFF
  wire sel_spi   = (bus_addr[31:12] == 20'h10001);        // 0x1000_1000 .. 0x1000_1FFF
  wire sel_vga   = (bus_addr[31:12] == 20'h10002);        // 0x1000_2000 .. 0x1000_2FFF
  wire sel_cam   = (bus_addr[31:12] == 20'h10003);        // 0x1000_3000 .. 0x1000_3FFF
  wire sel_gpio  = (bus_addr[31:12] == 20'h10004);        // 0x1000_4000 .. 0x1000_4FFF
  wire sel_ps2   = (bus_addr[31:12] == 20'h10005);        // 0x1000_5000 .. 0x1000_5FFF
  wire sel_uart1 = (bus_addr[31:12] == 20'h10006);        // 0x1000_6000 .. 0x1000_6FFF (Pmod JD ESP8266)
  wire sel_ram   = ((bus_addr & `SOC_RAM_MASK) == `SOC_RAM_BASE);

  // 两类总线级非法访问:
  //   1) rom_wr_err: 企图向只读 BootROM 发起写操作 (保护片上引导代码)
  //   2) unmapped  : 物理地址落入全部已分配区间之外的空洞 (如 0x0000_0000 NULL 指针解引用或越界 RAM)
  wire rom_wr_err = bus_req && sel_rom && bus_we;
  wire unmapped   = bus_req && !(sel_rom || sel_clint || sel_plic ||
                                 sel_uart || sel_spi || sel_vga || sel_cam ||
                                 sel_gpio || sel_ps2 || sel_uart1 || sel_ram);

  // ==========================================================================
  // 3. 从设备请求路由与广播扇出
  // ==========================================================================
  // 仅 req 经地址译码门控，we/addr/wdata/wstrb 直接广播至各从设备，减少不必要的多路门控。
  // 特别注意: rom_req 额外与 `!bus_we` 相与，从硬件上彻底隔绝对 BootROM 的任何写触发。
  assign rom_req     = bus_req && sel_rom && !bus_we;
  assign rom_addr    = bus_addr;

  assign clint_req   = bus_req && sel_clint;
  assign clint_we    = bus_we;
  assign clint_addr  = bus_addr;
  assign clint_wdata = bus_wdata;
  assign clint_wstrb = bus_wstrb;

  assign plic_req    = bus_req && sel_plic;
  assign plic_we     = bus_we;
  assign plic_addr   = bus_addr;
  assign plic_wdata  = bus_wdata;
  assign plic_wstrb  = bus_wstrb;

  assign uart_req    = bus_req && sel_uart;
  assign uart_we     = bus_we;
  assign uart_addr   = bus_addr;
  assign uart_wdata  = bus_wdata;
  assign uart_wstrb  = bus_wstrb;

  assign spi_req     = bus_req && sel_spi;
  assign spi_we      = bus_we;
  assign spi_addr    = bus_addr;
  assign spi_wdata   = bus_wdata;
  assign spi_wstrb   = bus_wstrb;

  assign vga_req     = bus_req && sel_vga;
  assign vga_we      = bus_we;
  assign vga_addr    = bus_addr;
  assign vga_wdata   = bus_wdata;
  assign vga_wstrb   = bus_wstrb;

  assign cam_req     = bus_req && sel_cam;
  assign cam_we      = bus_we;
  assign cam_addr    = bus_addr;
  assign cam_wdata   = bus_wdata;
  assign cam_wstrb   = bus_wstrb;

  assign gpio_req    = bus_req && sel_gpio;
  assign gpio_we     = bus_we;
  assign gpio_addr   = bus_addr;
  assign gpio_wdata  = bus_wdata;
  assign gpio_wstrb  = bus_wstrb;

  assign ps2_req     = bus_req && sel_ps2;
  assign ps2_we      = bus_we;
  assign ps2_addr    = bus_addr;
  assign ps2_wdata   = bus_wdata;
  assign ps2_wstrb   = bus_wstrb;

  assign uart1_req   = bus_req && sel_uart1;
  assign uart1_we    = bus_we;
  assign uart1_addr  = bus_addr;
  assign uart1_wdata = bus_wdata;
  assign uart1_wstrb = bus_wstrb;

  assign ram_req     = bus_req && sel_ram;
  assign ram_we      = bus_we;
  assign ram_addr    = bus_addr;
  assign ram_wdata   = bus_wdata;
  assign ram_wstrb   = bus_wstrb;

  // ==========================================================================
  // 4. 非法/未映射地址单拍寄存错误应答 + 从设备响应汇聚回传
  // ==========================================================================
  // 为什么错误应答必须打 1 拍寄存 (err_ack_r) 且带 `&& !err_ack_r`？
  //   - 防止组合环路: 上游 Cache 在收到 ack 后才撤销 req，若 ack 由 req 组合生成会形成震荡；
  //   - 单拍脉冲保障: `&& !err_ack_r` 确保即便主设备在响应拍尚未撤销 req，err_ack_r
  //     也严格只拉高 1 拍，与所有同步从设备 (bootrom/clint/plic/uart...) 的 1 拍脉冲协议完全一致。
  reg err_ack_r;
  always @(posedge clk or posedge rst) begin
    if (rst) err_ack_r <= 1'b0;
    else     err_ack_r <= (rom_wr_err || unmapped) && !err_ack_r;
  end

  // 由于地址译码互斥且同一时刻仅一笔事务在途，全部从设备 ack 最多只有一位为 1:
  //   - bus_ack   : 任意从设备应答或内部错误应答脉冲的按位或；
  //   - bus_rdata : 根据实际拉高 ack 的从设备选择读回字 (非法访问返回 32'd0)；
  //   - bus_err   : 内部非法地址/只读 ROM 写错，或主存从设备返回的物理错误。
  wire        bus_ack   = rom_ack | clint_ack | plic_ack | uart_ack |
                          spi_ack | vga_ack | cam_ack | gpio_ack | ps2_ack | uart1_ack | ram_ack | err_ack_r;
  wire [31:0] bus_rdata = rom_ack   ? rom_rdata   :
                          clint_ack ? clint_rdata :
                          plic_ack  ? plic_rdata  :
                          uart_ack  ? uart_rdata  :
                          spi_ack   ? spi_rdata   :
                          vga_ack   ? vga_rdata   :
                          cam_ack   ? cam_rdata   :
                          gpio_ack  ? gpio_rdata  :
                          ps2_ack   ? ps2_rdata   :
                          uart1_ack ? uart1_rdata :
                          ram_ack   ? ram_rdata   : 32'd0;
  wire        bus_err   = err_ack_r || (ram_ack && ram_err);

  // 仅向当前获权主机 (grant_m0 / grant_m1) 回送 ack 与 err，避免误触发未获权主机的状态机
  assign m0_ack   = grant_m0 && bus_ack;
  assign m0_rdata = bus_rdata;
  assign m0_err   = grant_m0 && bus_err;

  assign m1_ack   = grant_m1 && bus_ack;
  assign m1_rdata = bus_rdata;
  assign m1_err   = grant_m1 && bus_err;

  // ==========================================================================
  // 5. 事务锁定状态机 (busy / owner 维护)
  // ==========================================================================
  //   - 空闲态 (!busy): 若任一主设备发起请求且本拍未完成 (!bus_ack)，则进入锁定态
  //     (busy<=1) 并锁存当前获权主机 (m0 优先 -> owner<=0，否则 owner<=1)；
  //   - 锁定态 (busy) : 死守 owner 直至从设备返回 bus_ack，随后释放总线 (busy<=0)，
  //     下一拍即可立即零延迟仲裁新的主设备请求。
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      busy  <= 1'b0;
      owner <= 1'b0;
    end
    else begin
      if (!busy) begin
        if ((m0_req || m1_req) && !bus_ack) begin
          busy  <= 1'b1;
          owner <= m0_req ? 1'b0 : 1'b1;
        end
      end
      else begin
        if (bus_ack) begin
          busy <= 1'b0;
        end
      end
    end
  end

endmodule
