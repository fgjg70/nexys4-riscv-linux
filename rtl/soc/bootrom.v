`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// bootrom.v — 16 KB 片上只读 BootROM (0x0000_1000 .. 0x0000_4FFF, 纯 Verilog-2001)
// ============================================================================
// 【模块定位】
//   - 挂接于 soc_bus Slave 0，承担 CPU 上电复位后的首段引导代码 (Reset Vector) 存储。
//   - 典型启动链路: CPU 复位 PC=`SOC_ROM_BASE (0x0000_1000) -> I-Cache/D-Cache
//     -> soc_bus 地址译码 (sel_rom) -> bootrom 同步读出引导指令 -> 跳转 DDR2 主存。
//
// 【核心机制与 FPGA 资源推断】
//   1. 16 KB 同步 Block ROM 推断:
//      - 容量 BYTES = 16384 B = 4096 × 32-bit 字 (128 Kbit)，在 Xilinx Artix-7 上
//        恰好推断为 4 块原生 RAMB36E1 (每块 36 Kb 按 1024×32b 配置)，零 LUTRAM 开销。
//      - 将 BRAM 同步读操作拆入“无异步复位”的独立 always @(posedge clk) 块，是跨
//        Vivado / Yosys / Quartus 100% 稳定推断为硬核 Block ROM 的关键设计规范。
//   2. 灵活的 $readmemh 镜像初始化机制:
//      - 预填充全表 `INSTR_NOP (addi x0, x0, 0)` 防未初始化 X 态，随后写入 2 条最小
//        引导桩指令 (`lui t0, 0x80000; jalr x0, 0(t0)`), 无外部镜像时也能直跳 DDR2。
//      - 综合流 (`SYNTHESIS` + `ROM_INIT_FILE`): 由 Vivado 在综合期将 HEX 固件直接烧入
//        BRAM INIT_xx 配置位，上电零加载延时。
//      - 仿真流 (非 `SYNTHESIS`): 支持运行期 `+rom=<file.hex>` 动态覆盖，免重编译仿真器。
//   3. 只读保护与写拒绝分工 (与 soc_bus 协同):
//      - 本模块接口天然不含 we/wdata 写端口，物理存储阵列只读不可改写；
//      - 若软件误向 0x0000_1000..0x0000_4FFF 发起写操作，soc_bus 会通过
//        `rom_req = bus_req && sel_rom && !bus_we` 阻止请求下发至本模块，同时由
//        soc_bus 内部 `err_ack_r` 单拍返回 ack=1 & err=1，触发 CPU 精确异常
//        (Store/AMO Access Fault, Cause=7)。这样既保证只读安全，又让 bootrom 保持极简。
//
// 【时序与握手契约】
//   - 标准单拍同步 req/ack 握手:
//       周期 T   : 上游拉高 req=1 并给出稳定 addr；若 ack==0，则 do_req=1 触发 BRAM 读。
//       周期 T+1 : ack 拉高 1 拍 (脉冲)，同时 rdata 输出对应 32-bit 指令/常量。
//   - 背靠背防护: `do_req = req && !ack` 确保在 ack=1 响应拍即使上游尚未撤掉 req，
//     也不会在同一事务内重复发起读操作。
//
// 【数据通路与握手示意图】
//   soc_bus (sel_rom && !bus_we)
//     |-- req ------------------>[ do_req = req && !ack ]---+---> (posedge clk) ---> ack (1-cycle)
//     |-- addr[31:0] --> (addr - BASE) --> rel_addr[13:2] --+---> BRAM 4096×32b ---> rdata[31:0]
// ============================================================================

module bootrom #(
  // ---- 参数配置 ----
  parameter [31:0] BASE  = `SOC_ROM_BASE, // BootROM 基地址，默认 32'h0000_1000 (与 rv32_defs.vh 对齐)
  parameter        BYTES = 16384          // ROM 总字节容量，默认 16 KB (2^14 B = 4096 字，须为 2 的幂)
)(
  // ---- 系统时钟与复位 (SoC 主时钟域, 实板 100 MHz) ----
  input  wire        clk,                 // 系统同步时钟
  input  wire        rst,                 // 异步高有效复位 (仅复位控制逻辑 ack，不接 BRAM 数据阵)

  // ---- 只读从设备总线接口 (接 soc_bus Slave 0, 仅接受读事务) ----
  input  wire        req,                 // 读请求有效 (高有效，由 soc_bus 保证 bus_we==0)
  input  wire [31:0] addr,                // 32-bit 物理字节地址 (按字对齐，低 2 位忽略)
  output reg         ack,                 // 读完成单拍应答脉冲 (高有效，相对 do_req 延迟 1 拍)
  output reg  [31:0] rdata                // 读出的 32-bit 指令或只读常量数据 (与 ack 同拍有效)
);

  // ==========================================================================
  // 1. 内部尺寸推导、BRAM 阵列与地址偏移计算
  // ==========================================================================
  localparam WORDS = BYTES / 4;           // 32-bit 字深度: 16384 / 4 = 4096
  localparam AW    = $clog2(WORDS);       // 字地址位宽: $clog2(4096) = 12 bit (对应字节地址 [13:2])

  // 显式提示综合工具使用硬核 Block RAM，避免被综合成分布式 LUT 或海量寄存器
  (* ram_style = "block" *) reg [31:0] mem [0:WORDS-1];

  // 计算相对于 BootROM 基址 BASE 的字节偏移；利用 rel_addr[AW+1:2] (即 [13:2]) 实现按字寻址
  wire [31:0] rel_addr = addr - BASE;

  // 单拍读使能门控: 仅当总线请求有效且上一拍尚未返回 ack 时才发起新一轮 BRAM 读，
  // 防止总线主机在看到 ack 的同一拍尚未撤销 req 时误触发二次读与双拍 ack。
  wire        do_req   = req && !ack;

  integer i;
`ifndef SYNTHESIS
  // 仿真专用字符串缓冲区: 存放 +rom=<path> 传入的 HEX 引导镜像路径 (最长 256 字符)
  reg [8*256-1:0] rom_file;
`endif

  // ==========================================================================
  // 2. ROM 存储阵列初始化 (默认跳 DDR2 桩代码 + 综合/仿真双路径 $readmemh)
  // ==========================================================================
  // 说明:
  //   - 先将全部 4096 字填为 `INSTR_NOP (0x0000_0013)`，确保即便超前预取或 I-Cache
  //     整行 64 B (16 字) 回填越过有效代码末尾，也不会读到不定态 X 或非法指令。
  //   - mem[0..1] 构成极简 8 字节启动桩:
  //       0x0000_1000: 0x8000_02B7 -> lui  x5(t0), 0x80000  (t0 = 0x8000_0000)
  //       0x0000_1004: 0x0002_8067 -> jalr x0, 0(x5)        (PC = 0x8000_0000)
  //     若未提供外部固件镜像，CPU 复位后 2 条指令即可无缝跳转至 DDR2 主存入口。
  initial begin
    rdata = `INSTR_NOP;
    for (i = 0; i < WORDS; i = i + 1) begin
      mem[i] = `INSTR_NOP;
    end
    // 默认引导跳转桩: 0x0000_1000 -> 0x8000_0000 (DDR2 主存入口)
    mem[0] = 32'h8000_02B7; // lui  t0, 0x80000
    mem[1] = 32'h0002_8067; // jalr x0, 0(t0)

`ifdef SYNTHESIS
`ifdef ROM_INIT_FILE
    // 实板综合路径: 编译期通过 -DROM_INIT_FILE="\"path/bootrom.hex\"" 固化镜像至 BRAM
    $readmemh(`ROM_INIT_FILE, mem);
`endif
`else
    // 行为仿真路径: 通过仿真命令行 +rom=bootrom.hex 动态覆盖默认跳转桩
    if ($value$plusargs("rom=%s", rom_file)) begin
      $readmemh(rom_file, mem);
      $display("[bootrom] loaded image: %0s", rom_file);
    end
`endif
  end

  // ==========================================================================
  // 3. 同步只读 BRAM 访问块 (严禁加入异步复位!)
  // ==========================================================================
  // 为什么要单独拆出无异步复位的 always @(posedge clk)？
  //   - Xilinx 7-Series RAMB36E1 硬核的输出锁存器仅支持同步复位/清零，不支持异步复位，
  //     更不支持在 rst 时将 32-bit 输出设为非零常量 (如 `INSTR_NOP)。
  //   - 保持纯 `always @(posedge clk) if (do_req) rdata <= mem[...];` 模板，可确保
  //     Vivado 稳定映射为 RAMB36E1 (零 LUT 浪费)，且 do_req 作为 BRAM ENARDEN 使能信号，
  //     空闲时关闭读阵列降低动态功耗。
  always @(posedge clk) begin
    if (do_req) begin
      rdata <= mem[rel_addr[AW+1:2]];
    end
  end

  // ==========================================================================
  // 4. 应答脉冲生成块 (独立带异步复位)
  // ==========================================================================
  // 与 BRAM 读出同拍打拍输出 ack: 复位时强制清 0 保证总线空闲，工作时严格滞后
  // do_req 1 个时钟周期，与 rdata 数据有效拍精确对齐。
  always @(posedge clk or posedge rst) begin
    if (rst) ack <= 1'b0;
    else     ack <= do_req;
  end

endmodule
