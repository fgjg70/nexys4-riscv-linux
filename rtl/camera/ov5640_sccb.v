`timescale 1ns/1ps
`include "rv32_defs.vh"

// ============================================================================
// ov5640_sccb.v — OV5640 专属 16-bit 寄存器地址 SCCB 主控制器 (纯 Verilog-2001)
// ============================================================================
// 【模块定位】
//   被 ov5640_capture.v 例化于系统时钟域 (sys_clk = 100 MHz)，负责通过双线串行控制总线
//   SCCB (Serial Camera Control Bus，兼容标准 I2C 物理层) 配置 OV5640 内部数以百计的
//   16-bit 地址寄存器 (如 PLL 分频、640×480 RGB565 输出格式、自动白平衡/曝光等)。
//
// 【OV5640 16-bit 地址 SCCB 事务波形与协议规范】
//   区别于旧型号 OV7670 的 8-bit 寄存器地址，OV5640 采用 16-bit 寄存器地址 (如 0x300A 芯片 ID):
//
//   1) 写事务 (3-Phase 概念扩展为 4 字节传输: 设备写 ID + 高地址 + 低地址 + 写数据):
//      S_START1 -> [0x78 (DEV_WR)] + ACK -> [reg_addr[15:8]] + ACK
//               -> [reg_addr[7:0]] + ACK -> [wdata] + ACK -> S_STOP1 -> S_IDLE
//
//   2) 读事务 (SCCB 规范强制要求两阶段之间插入完整 STOP + 总线空闲 GAP，而非 Repeated-START!):
//      Phase 1 (写目标寄存器地址, phase2=0):
//        S_START1 -> [0x78 (DEV_WR)] + ACK -> [reg_addr[15:8]] + ACK
//                 -> [reg_addr[7:0]] + ACK -> S_STOP1 -> S_GAP
//      Phase 2 (发起读字节并回 NACK 终止, phase2=1):
//        S_START2 -> [0x79 (DEV_RD)] + ACK -> [RX_BYTE: rdata[7:0]]
//                 -> [S_RX_NACK (主机释放 SDA=高)] -> S_STOP2 -> S_IDLE
//
// 【四分之一位周期 (Quarter-Period) SCL/SDA 无保持违例时序图】
//   每个串行 bit 均分为 Q0 / Q1 / Q2 / Q3 四个等长节拍 (100 MHz 主频、100 kHz SCCB 下
//   每拍 250 个 sys_clk = 2.5 us，整 bit = 10 us):
//
//                |<-- Q0 -->|<-- Q1 -->|<-- Q2 -->|<-- Q3 -->|
//      sio_c   __|__________|~~~~~~~~~~|~~~~~~~~~~|__________|__
//                :          ^          :          ^          :
//      SDA(TX) ==X==========|==========|==========|==========X==
//                ^ 改写 SDA  SCL 上升沿  SCL 高中点  SCL 下降沿  (保持 2.5us!)
//                  提前2.5us 锁存数据   采样ACK/RX  SDA仍稳定
//
//   为什么采用 4 拍细分？
//     - Q0 (SCL=0): 提前 1/4 周期更新 SDA，为从机提供高达 2.5 us 的建立时间 (t_SU;DAT)；
//     - Q1 (SCL=1): 拉高 SCL，SDA 纹丝不动；
//     - Q2 (SCL=1): 在 SCL 高电平正中采样同步后的 siod_s2 (ACK 或读数据位)，抗毛刺裕量最大；
//     - Q3 (SCL=0): 先拉低 SCL，保持 SDA 不变长达 1/4 周期 (2.5 us 保持时间 t_HD;DAT)，
//                   彻底杜绝 SDA 与 SCL 同步跳变引发的保持时间违例或误识别 START/STOP！
//
// 【状态机流转图】
//
//   [S_IDLE] --(start_wr / start_rd)--> [S_START1] --> [S_TX_BYTE (8b)] --> [S_TX_ACK]
//      ^                                                    ^                    |
//      |                                                    +--(继续发下一字节)--+
//      |                                                                         |
//      +---------(写完成 / Phase2读完成)--- [S_STOP1 / S_STOP2] <----------------+
//                                               |          ^
//                             (读事务 Phase1完)  |          |
//                                               v          |
//                                            [S_GAP]    [S_RX_NACK]
//                                               |          ^
//                                               v          |
//                                           [S_START2] -> [S_TX_BYTE(0x79)] -> [S_TX_ACK]
//                                                                                  |
//                                                                                  v
//                                                                             [S_RX_BYTE(8b)]
//
// 【开漏输出与输入同步约定】
//   - sio_d_oe: 1 = FPGA 将 SIOD 强拉低 (0)，0 = 释放为高阻态 (1'bz，由外部/XDC 上拉电阻拉高)；
//   - sio_c:    顶层同样按开漏映射 (sio_c ? 1'bz : 1'b0) 以兼容 AF-OV5640-U1.0 模组；
//   - sio_d_in: 经 2-FF ASYNC_REG 同步器 (siod_s1/siod_s2) 进入系统时钟域后再采样，防亚稳态。
// ============================================================================

module ov5640_sccb #(
  parameter CLK_HZ  = 50_000_000,        // 系统时钟频率 (Hz；顶层 rv32_soc 覆写为 100_000_000)
  parameter SCCB_HZ = 100_000,           // 目标 SCCB 时钟频率 (Hz；标准 100 kHz，仿真可加速)
  parameter [6:0] DEV_ADDR = 7'h3C       // OV5640 7-bit I2C 从机地址 (左移拼 R/W: 写 0x78 / 读 0x79)
)(
  // ---- 系统时钟与复位 ----
  input  wire        clk,                // 系统主时钟 (sys_clk)
  input  wire        rst,                // 高有效异步复位

  // ---- 上层事务触发与结果接口 (对接 ov5640_capture MMIO) ----
  input  wire        start_wr,           // 单拍启动写事务脉冲 (仅 S_IDLE 有效，优先级高于 start_rd)
  input  wire        start_rd,           // 单拍启动读事务脉冲 (仅 S_IDLE 有效)
  input  wire [15:0] reg_addr,           // 目标 16-bit OV5640 寄存器地址 (启动拍锁存)
  input  wire [7:0]  wdata,              // 写事务的 8-bit 写入数据 (启动拍锁存)

  output reg         busy,               // 事务进行中标志 (1=忙碌，0=空闲且结果已就绪)
  output reg         nack_err,           // 应答异常粘滞标志 (本次事务任一写字节未收到低电平 ACK 则置 1)
  output reg  [7:0]  rdata,              // 读事务完成后锁存的 8-bit 寄存器读回值

  // ---- SCCB 物理开漏控制接口 (顶层接入三态 IOB) ----
  output reg         sio_c,              // SCCB 串行时钟 (1=释放高电平, 0=拉低)
  output reg         sio_d_oe,           // SCCB 数据开漏输出使能 (1=拉低 SIOD, 0=高阻释放)
  input  wire        sio_d_in            // 来自 SIOD 物理引脚的外部电平回读
);

  // ==========================================================================
  // 1. 四分之一周期分频常量与 FSM 状态编码
  // ==========================================================================
  // 每位 4 个四分之一拍 (Q0:SCL=0改数据, Q1:SCL=1稳定, Q2:SCL=1采样, Q3:SCL=0保持)
  // 下限钳位为 16'd1 防止高速仿真参数下出现下溢或零分频异常
  localparam integer Q_CYCLES = (CLK_HZ / (SCCB_HZ * 4));
  localparam [15:0]  Q_DIV    = (Q_CYCLES > 2) ? (Q_CYCLES - 1) : 16'd1;

  localparam [3:0]
    S_IDLE       = 4'd0,  // 空闲态: SCL=1, SDA=Hi-Z，等待 start_wr / start_rd
    S_START1     = 4'd1,  // 第 1 阶段 START 条件: SCL 高期间拉低 SDA
    S_TX_BYTE    = 4'd2,  // 发送 8-bit 数据字节 (MSB 先行)
    S_TX_ACK     = 4'd3,  // 第 9 位: 主机释放 SDA，在 Q2 采样从机 ACK (0=ACK, 1=NACK)
    S_STOP1      = 4'd4,  // 第 1 阶段 STOP 条件: SCL 高期间释放 SDA 由低变高
    S_GAP        = 4'd5,  // 读事务 Phase1->Phase2 之间的总线空闲间隔 (满足 t_BUF)
    S_START2     = 4'd6,  // 读事务第 2 阶段 START 条件
    S_RX_BYTE    = 4'd7,  // 接收从机返回的 8-bit 数据字节 (MSB 先行)
    S_RX_NACK    = 4'd8,  // 读事务第 9 位: 主机主动输出 NACK (释放 SDA=1) 通知从机停止发送
    S_STOP2      = 4'd9;  // 读事务第 2 阶段 STOP 条件并结束事务

  // ==========================================================================
  // 2. 内部工作寄存器与外部 SIOD 2-FF 同步器
  // ==========================================================================
  reg [3:0]  state;       // 当前 FSM 状态
  reg [15:0] div_cnt;     // 四分之一位周期倒计数器
  reg [1:0]  q_step;      // 当前 bit 内四分拍序号 (0..3)
  reg [2:0]  bit_idx;     // 当前字节内剩余位索引 (7 递减至 0，MSB 先行)
  reg [1:0]  byte_idx;    // Phase1 字节序号: 0=DEV_WR(0x78), 1=ADDR_HI, 2=ADDR_LO, 3=WDATA
  reg        is_read;     // 1=当前为读事务, 0=当前为写事务
  reg        phase2;      // 读事务阶段标志: 0=Phase1(写16位地址), 1=Phase2(读8位数据)
  reg [15:0] addr_r;      // 锁存的 16-bit 寄存器地址
  reg [7:0]  wdata_r;     // 锁存的 8-bit 写数据
  reg [7:0]  sh_tx;       // 发送移位寄存器 (每次发送最高位 sh_tx[7])
  reg [7:0]  sh_rx;       // 接收移位寄存器 (每 bit 左移拼入 siod_s2)

  // 外部异步开漏总线 SIOD 经 2-FF ASYNC_REG 同步入 sys_clk 域，消除采样亚稳态
  (* ASYNC_REG = "TRUE" *) reg siod_s1;
  (* ASYNC_REG = "TRUE" *) reg siod_s2;

  // 四分之一位节拍脉冲: 仅在 div_cnt 倒数至 0 时推进 FSM 一步
  wire tick = (div_cnt == 16'd0);

  // ==========================================================================
  // 3. SCCB 主状态机 (单时钟全同步逻辑)
  // ==========================================================================
  always @(posedge clk or posedge rst) begin
    if (rst) begin
      state    <= S_IDLE;
      busy     <= 1'b0;
      nack_err <= 1'b0;
      rdata    <= 8'd0;
      sio_c    <= 1'b1;
      sio_d_oe <= 1'b0;
      div_cnt  <= 16'd0;
      q_step   <= 2'd0;
      bit_idx  <= 3'd0;
      byte_idx <= 2'd0;
      is_read  <= 1'b0;
      phase2   <= 1'b0;
      addr_r   <= 16'd0;
      wdata_r  <= 8'd0;
      sh_tx    <= 8'd0;
      sh_rx    <= 8'd0;
      siod_s1  <= 1'b1;
      siod_s2  <= 1'b1;
    end
    else begin
      // 持续对外部 SIOD 引脚做 2 拍同步 (即使在 IDLE 态也保持最新电平)
      siod_s1 <= sio_d_in;
      siod_s2 <= siod_s1;

      if (state == S_IDLE) begin
        // 空闲态释放双线 (由外部上拉保持高电平)
        sio_c    <= 1'b1;
        sio_d_oe <= 1'b0;
        if (start_wr || start_rd) begin
          // 锁存本次事务参数并装入首字节 DEV_WR = {7'h3C, 1'b0} = 8'h78
          // (读事务的 Phase 1 同样必须先以写地址 0x78 写入 16-bit 寄存器指针)
          busy     <= 1'b1;
          nack_err <= 1'b0;
          is_read  <= start_rd && !start_wr;
          phase2   <= 1'b0;
          addr_r   <= reg_addr;
          wdata_r  <= wdata;
          byte_idx <= 2'd0;
          sh_tx    <= {DEV_ADDR, 1'b0}; // 0x78
          q_step   <= 2'd0;
          div_cnt  <= Q_DIV;
          state    <= S_START1;
        end
      end
      else if (!tick) begin
        // 未到四分之一位节拍，保持当前总线电平与状态不动
        div_cnt <= div_cnt - 16'd1;
      end
      else begin
        // 重装四分之一位分频器并推进 FSM
        div_cnt <= Q_DIV;

        case (state)
          // [S_START1 / S_START2] 生成标准 START 条件:
          //   Q0: 确保 SCL=1, SDA=1 (释放) -> Q1: SCL=1 期间拉低 SDA (产生下降沿 START)
          //   -> Q2: 拉低 SCL 准备发送第 7 位 (MSB)，切入 S_TX_BYTE
          S_START1, S_START2: begin
            case (q_step)
              2'd0: begin sio_c <= 1'b1; sio_d_oe <= 1'b0; q_step <= 2'd1; end
              2'd1: begin sio_c <= 1'b1; sio_d_oe <= 1'b1; q_step <= 2'd2; end
              2'd2: begin sio_c <= 1'b0; sio_d_oe <= 1'b1; q_step <= 2'd0;
                          bit_idx <= 3'd7; state <= S_TX_BYTE; end
              default: q_step <= 2'd0;
            endcase
          end

          // [S_TX_BYTE] 逐位发送 sh_tx[7:0] (MSB 先行):
          //   开漏映射: 发送 0 -> sio_d_oe=1(拉低); 发送 1 -> sio_d_oe=0(高阻由上拉拉高)
          S_TX_BYTE: begin
            case (q_step)
              2'd0: begin sio_c <= 1'b0; sio_d_oe <= ~sh_tx[7]; q_step <= 2'd1; end
              2'd1: begin sio_c <= 1'b1; q_step <= 2'd2; end
              2'd2: begin sio_c <= 1'b1; q_step <= 2'd3; end
              2'd3: begin
                // Q3 先拉低 SCL 而暂不改动 SDA (等下一位 Q0 才改)，保证足额 t_HD;DAT 保持时间
                sio_c  <= 1'b0;
                q_step <= 2'd0;
                if (bit_idx == 3'd0) begin
                  state <= S_TX_ACK;
                end
                else begin
                  bit_idx <= bit_idx - 3'd1;
                  sh_tx   <= {sh_tx[6:0], 1'b0};
                end
              end
            endcase
          end

          // [S_TX_ACK] 释放 SDA 让 OV5640 驱动第 9 位应答，并在 Q2 (SCL 高中点) 采样:
          //   若 siod_s2 == 1 表示从机未拉低应答 (NACK)，锁存 nack_err 告警但仍完整走完 STOP 释放总线
          S_TX_ACK: begin
            case (q_step)
              2'd0: begin sio_c <= 1'b0; sio_d_oe <= 1'b0; q_step <= 2'd1; end
              2'd1: begin sio_c <= 1'b1; q_step <= 2'd2; end
              2'd2: begin
                if (siod_s2) nack_err <= 1'b1;
                q_step <= 2'd3;
              end
              2'd3: begin
                sio_c  <= 1'b0;
                q_step <= 2'd0;
                // 依据当前阶段与已发字节序号决定下一字节或进入 STOP
                if (phase2) begin
                  // 读事务 Phase 2 刚发完 0x79 (DEV_RD)，紧接着接收 1 字节寄存器值
                  bit_idx <= 3'd7;
                  state   <= S_RX_BYTE;
                end
                else if (byte_idx == 2'd0) begin
                  // 刚发完 DEV_WR (0x78) -> 发送 16-bit 地址高字节 addr_r[15:8]
                  byte_idx <= 2'd1;
                  sh_tx    <= addr_r[15:8];
                  bit_idx  <= 3'd7;
                  state    <= S_TX_BYTE;
                end
                else if (byte_idx == 2'd1) begin
                  // 刚发完地址高字节 -> 发送 16-bit 地址低字节 addr_r[7:0]
                  byte_idx <= 2'd2;
                  sh_tx    <= addr_r[7:0];
                  bit_idx  <= 3'd7;
                  state    <= S_TX_BYTE;
                end
                else if ((byte_idx == 2'd2) && !is_read) begin
                  // 写事务发完低地址 -> 发送第 4 字节 wdata_r
                  byte_idx <= 2'd3;
                  sh_tx    <= wdata_r;
                  bit_idx  <= 3'd7;
                  state    <= S_TX_BYTE;
                end
                else begin
                  // 写事务全部 4 字节完毕，或读事务 Phase 1 (3 字节地址) 完毕 -> 发 STOP1
                  state <= S_STOP1;
                end
              end
            endcase
          end

          // [S_RX_BYTE] 读事务 Phase 2 接收从机输出的 8-bit 数据 (主机全程释放 SDA):
          //   在 Q2 (SCL 高电平中点) 采样同步后的 siod_s2 并左移装入 sh_rx
          S_RX_BYTE: begin
            case (q_step)
              2'd0: begin sio_c <= 1'b0; sio_d_oe <= 1'b0; q_step <= 2'd1; end
              2'd1: begin sio_c <= 1'b1; q_step <= 2'd2; end
              2'd2: begin
                sh_rx  <= {sh_rx[6:0], siod_s2};
                q_step <= 2'd3;
              end
              2'd3: begin
                sio_c  <= 1'b0;
                q_step <= 2'd0;
                if (bit_idx == 3'd0) begin
                  // 8 位收齐，更新对外读出寄存器 rdata，转入主发 NACK
                  rdata <= sh_rx;
                  state <= S_RX_NACK;
                end
                else begin
                  bit_idx <= bit_idx - 3'd1;
                end
              end
            endcase
          end

          // [S_RX_NACK] 单字节读结束前主机必须回 NACK (释放 SDA=高电平)，告知 OV5640 停止输出
          S_RX_NACK: begin
            case (q_step)
              2'd0: begin sio_c <= 1'b0; sio_d_oe <= 1'b0; q_step <= 2'd1; end // NACK=高
              2'd1: begin sio_c <= 1'b1; q_step <= 2'd2; end
              2'd2: begin sio_c <= 1'b1; q_step <= 2'd3; end
              2'd3: begin sio_c <= 1'b0; q_step <= 2'd0; state <= S_STOP2; end
            endcase
          end

          // [S_STOP1 / S_STOP2] 生成标准 STOP 条件:
          //   Q0: SCL=0 先将 SDA 拉低 -> Q1: 拉高 SCL (SDA 保持低) -> Q2: SCL=1 期间释放 SDA 上升 (STOP!)
          S_STOP1, S_STOP2: begin
            case (q_step)
              2'd0: begin sio_c <= 1'b0; sio_d_oe <= 1'b1; q_step <= 2'd1; end
              2'd1: begin sio_c <= 1'b1; sio_d_oe <= 1'b1; q_step <= 2'd2; end
              2'd2: begin sio_c <= 1'b1; sio_d_oe <= 1'b0; q_step <= 2'd3; end
              2'd3: begin
                q_step <= 2'd0;
                if ((state == S_STOP1) && is_read && !phase2) begin
                  // 读事务 Phase 1 结束: 置位 phase2，装载 DEV_RD (0x79)，经 S_GAP 后重启 Phase 2
                  phase2 <= 1'b1;
                  sh_tx  <= {DEV_ADDR, 1'b1}; // 0x79
                  state  <= S_GAP;
                end
                else begin
                  // 整个写事务或读事务 Phase 2 结束: 撤销 busy 并回到空闲态
                  busy  <= 1'b0;
                  state <= S_IDLE;
                end
              end
            endcase
          end

          // [S_GAP] 在读事务 STOP1 与 START2 之间保持 1 个四分之一周期的总线空闲高电平 (满足 t_BUF)
          S_GAP: begin
            sio_c    <= 1'b1;
            sio_d_oe <= 1'b0;
            state    <= S_START2;
          end

          default: state <= S_IDLE;
        endcase
      end
    end
  end

endmodule
