// ============================================================================
// rv32_defs.vh — RV32IMA 核心指令编码、57 位控制束与 SoC 地址映射定义（纯 Verilog-2001）
// ============================================================================
// 【模块定位】
//   全工程 CPU 核与 SoC 共享的唯一架构级宏定义头文件。所有流水线模块通过
//   `include "rv32_defs.vh"` 引入，杜绝跨模块硬编码魔数与位片不一致风险。
//
// 【核心内容总览】
//   1. 指令解码常量：RV32I/M/A/Zicsr/Zifencei 主操作码 (opcode)、funct7、
//      RV32A funct5、立即数格式、分支比较编码、访存宽度、写回来源等；
//   2. 57 位打包控制束 (CTRL_W = 57)：将 22 个控制字段打包为单一总线，
//      使纯 Verilog-2001 流水寄存器简洁易维护，且全零即安全 NOP；
//   3. 双模式物理地址映射：
//      - 裸机基线兼容模式（core.v + mmio_subsys.v）：IMEM/DMEM/轻量 MMIO；
//      - Nexys 4 DDR Linux SoC 模式（rv32_soc.v）：BootROM/CLINT/PLIC/
//        NS16550A/SPI/VGA/OV5640/GPIO/PS2/128MB DDR2；
//   4. RISC-V Privileged Spec v1.12 特权级 (U/S/M) 与同步异常/异步中断原因码。
//
// 【57 位控制束位段布局图 (CTRL_W = 57, CTRL_NOP = 57'd0)】
//   位段:  [56] [55] [54:50] [49] [48:44] [43] [42:41] [40:29] [28:25] [24]
//   字段:   RL   AQ  AMO_OP  AMO  CSR_UI  IMM  CSR_CMD CSR_ADR SYS_OP  ILL
//   位宽:   1    1     5      1     5      1      2      12       4     1
//
//   位段:  [23:21] [20:19] [18] [17] [16:15] [14] [13] [12:11] [10:8] [7] [6:5] [4:0]
//   字段:  IMM_FMT WB_SRC  REGW UNSG MEM_SZ  MEMW MEMR PC_SEL  BR_TYP  B    A    ALU_OP
//   位宽:     3       2      1    1     2      1    1     2       3    1    2      5
//
//   【为什么在 Verilog-2001 中采用打包控制束？】
//   1) 纯 Verilog-2001 不支持 SystemVerilog 的 `typedef struct packed`。若将
//      22 个控制信号拆成独立端口，control_unit -> id_ex -> ex_mem -> mem_wb
//      四级模块端口列表会极度膨胀，每增删一个控制位都需同步修改 4 个模块；
//   2) 通过命名位片宏（如 ctrl[`CTRL_MEM_READ]），读写语义与结构体同样清晰；
//   3) 所有“写使能/访存/跳转/异常/系统指令/原子使能”均设计为高有效，因而
//      `CTRL_NOP = 57'd0` 天然代表无副作用气泡，流水寄存器复位/冲刷只需一条赋值！
// ============================================================================

`ifndef RV32_DEFS_VH
`define RV32_DEFS_VH

// ----------------------------------------------------------------------------
// 1. 全局体系结构数据位宽 (RV32 -> 32-bit 整数寄存器与虚拟/物理地址宽度)
// ----------------------------------------------------------------------------
`define RV32_XLEN       32

// ----------------------------------------------------------------------------
// 2. RISC-V 主操作码 Opcode (instr[6:0])
//    所有标准 32-bit RISC-V 指令低两位 instr[1:0] 恒为 2'b11。
// ----------------------------------------------------------------------------
`define OPC_LUI         7'b0110111  // U-type: 高 20 位立即数加载 (rd = imm_u)
`define OPC_AUIPC       7'b0010111  // U-type: PC 相对高 20 位加法 (rd = pc + imm_u)
`define OPC_JAL         7'b1101111  // J-type: 无条件直接跳转并链接
`define OPC_JALR        7'b1100111  // I-type: 寄存器间接跳转并链接
`define OPC_BRANCH      7'b1100011  // B-type: 条件分支 (BEQ/BNE/BLT/BGE/BLTU/BGEU)
`define OPC_LOAD        7'b0000011  // I-type: 加载访存 (LB/LH/LW/LBU/LHU)
`define OPC_STORE       7'b0100011  // S-type: 存储访存 (SB/SH/SW)
`define OPC_OPIMM       7'b0010011  // I-type: 寄存器-立即数算术逻辑移位
`define OPC_OP          7'b0110011  // R-type: 寄存器-寄存器运算 (含 RV32M 乘除)
`define OPC_FENCE       7'b0001111  // MISC-MEM: FENCE / FENCE.I 存储器与指令流屏障
`define OPC_SYSTEM      7'b1110011  // SYSTEM: CSR 读写、ECALL/EBREAK、MRET/SRET、WFI、SFENCE.VMA
`define OPC_AMO         7'b0101111  // RV32A: 原子内存操作 (LR.W/SC.W/AMO*.W)

// ----------------------------------------------------------------------------
// 3. funct7 区分常量 (instr[31:25])
//    在 OPC_OP / OPC_OPIMM 移位指令中区分基础运算、减法/算术右移以及 RV32M 扩展。
// ----------------------------------------------------------------------------
`define F7_ZERO         7'b0000000  // 基础 R-type (ADD/SLL/SLT/SLTU/XOR/SRL/OR/AND) 及 SRLI/SLLI
`define F7_ALT          7'b0100000  // 变体运算: SUB / SRA / SRAI (仅 bit[30]=1)
`define F7_MULDIV       7'b0000001  // RV32M 乘除法扩展 (MUL/MULH/MULHSU/MULHU/DIV/DIVU/REM/REMU)

// ----------------------------------------------------------------------------
// 4. ALU 内部统一操作码 (5-bit, 共 27 种有效编码: 0..26)
//    - 0..9   : RV32I 基础算术/逻辑/移位/比较，由 alu.v 单拍组合完成；
//    - 10..17 : RV32M 乘除法，由独立多拍 muldiv.v 执行，alu.v 对此段输出 0；
//    - 18..26 : RV32A 原子更新值运算，由 MEM 段独立例化的 u_amo_alu 执行。
// ----------------------------------------------------------------------------
`define ALU_ADD         5'd0   // 加法 (亦用于访存有效地址计算与 AUIPC/LUI)
`define ALU_SUB         5'd1   // 减法 (a - b)
`define ALU_AND         5'd2   // 按位与
`define ALU_OR          5'd3   // 按位或
`define ALU_XOR         5'd4   // 按位异或
`define ALU_SLL         5'd5   // 逻辑左移 (移位量取 b[4:0])
`define ALU_SRL         5'd6   // 逻辑右移 (高位补 0)
`define ALU_SRA         5'd7   // 算术右移 (高位补符号位 a[31])
`define ALU_SLT         5'd8   // 有符号小于置 1 (Signed Less Than)
`define ALU_SLTU        5'd9   // 无符号小于置 1 (Unsigned Less Than)
// RV32M 乘除法操作码（路由至 muldiv.v）
`define ALU_MUL         5'd10  // 有符号×有符号取低 32 位
`define ALU_MULH        5'd11  // 有符号×有符号取高 32 位
`define ALU_MULHSU      5'd12  // 有符号×无符号取高 32 位
`define ALU_MULHU       5'd13  // 无符号×无符号取高 32 位
`define ALU_DIV         5'd14  // 有符号除法 (除 0 得 -1，INT_MIN/-1 溢出得 INT_MIN)
`define ALU_DIVU        5'd15  // 无符号除法 (除 0 得 32'hFFFF_FFFF)
`define ALU_REM         5'd16  // 有符号求余 (余数与被除数同号)
`define ALU_REMU        5'd17  // 无符号求余
// RV32A 原子读改写操作码（a = 内存旧值 amo_old，b = 源寄存器 rs2，输出待写回内存的新值）
`define ALU_AMO_SWAP    5'd18  // AMOSWAP.W: 新值 = rs2
`define ALU_AMO_ADD     5'd19  // AMOADD.W : 新值 = old + rs2
`define ALU_AMO_XOR     5'd20  // AMOXOR.W : 新值 = old ^ rs2
`define ALU_AMO_AND     5'd21  // AMOAND.W : 新值 = old & rs2
`define ALU_AMO_OR      5'd22  // AMOOR.W  : 新值 = old | rs2
`define ALU_AMO_MIN     5'd23  // AMOMIN.W : 新值 = min_signed(old, rs2)
`define ALU_AMO_MAX     5'd24  // AMOMAX.W : 新值 = max_signed(old, rs2)
`define ALU_AMO_MINU    5'd25  // AMOMINU.W: 新值 = min_unsigned(old, rs2)
`define ALU_AMO_MAXU    5'd26  // AMOMAXU.W: 新值 = max_unsigned(old, rs2)

// ----------------------------------------------------------------------------
// 5. RV32A 原子指令 funct5 编码 (位于指令字 instr[31:27])
//    与 RISC-V Unprivileged Spec A 扩展标准编码完全一致；instr[26]=aq，
//    instr[25]=rl，instr[14:12]=3'b010（仅支持 32-bit 字宽 .W）。
//    - LR.W/SC.W 构成 Load-Reserved / Store-Conditional 保留集锁原语，
//      由 load_store_unit 内部保留地址寄存器维护原子性；
//    - 其余 9 条 AMO*.W 在 MEM 段执行“读旧值 -> u_amo_alu 算新值 -> 写新值”，
//      同时把旧值写回 rd。
// ----------------------------------------------------------------------------
`define AMO_LR          5'b00010  // LR.W: 保留加载 (Load-Reserved, 要求 rs2==0)
`define AMO_SC          5'b00011  // SC.W: 条件存储 (成功写回 rd=0，失败写回 rd=1)
`define AMO_SWAP        5'b00001  // AMOSWAP.W: 原子交换
`define AMO_ADD         5'b00000  // AMOADD.W : 原子加
`define AMO_XOR         5'b00100  // AMOXOR.W : 原子异或
`define AMO_AND         5'b01100  // AMOAND.W : 原子与
`define AMO_OR          5'b01000  // AMOOR.W  : 原子或
`define AMO_MIN         5'b10000  // AMOMIN.W : 原子有符号最小值
`define AMO_MAX         5'b10100  // AMOMAX.W : 原子有符号最大值
`define AMO_MINU        5'b11000  // AMOMINU.W: 原子无符号最小值
`define AMO_MAXU        5'b11100  // AMOMAXU.W: 原子无符号最大值

// ----------------------------------------------------------------------------
// 6. EX 段 ALU 操作数 A / B 多路选择编码
//    注意：默认全零编码分别对应 RS1 与 RS2，与 CTRL_NOP 保持一致。
// ----------------------------------------------------------------------------
`define ALU_A_RS1       2'd0   // A 口取前递后的 ex_rs1 (绝大多数算术/访存指令)
`define ALU_A_PC        2'd1   // A 口取 id_ex_pc (用于 AUIPC)
`define ALU_A_ZERO      2'd2   // A 口取常数 0 (用于 LUI: 0 + imm_u)

`define ALU_B_RS2       1'b0   // B 口取前递后的 ex_rs2 (R-type 指令)
`define ALU_B_IMM       1'b1   // B 口取符号/零扩展立即数 id_ex_imm (I/S/U 指令)

// ----------------------------------------------------------------------------
// 7. 立即数格式编码 (3-bit，驱动 imm_gen.v 的 5 路选择)
// ----------------------------------------------------------------------------
`define IMM_I           3'd0   // 12-bit 符号扩展 (OPIMM / LOAD / JALR)
`define IMM_S           3'd1   // 12-bit 拆分符号扩展 (STORE)
`define IMM_B           3'd2   // 13-bit 偶数符号扩展 (BRANCH, ±4 KB)
`define IMM_U           3'd3   // 高 20 位左移 12 位低位补零 (LUI / AUIPC)
`define IMM_J           3'd4   // 21-bit 偶数符号扩展 (JAL, ±1 MB)

// ----------------------------------------------------------------------------
// 8. 条件分支比较类型 (3-bit，直接沿用 RISC-V B-type 的 funct3 编码!)
//    编码规律：
//      - bit[2] = 0 表示判等 (EQ/NE)，bit[2] = 1 表示大小比较 (LT/GE/LTU/GEU)；
//      - bit[1] = 0 表示有符号比较，bit[1] = 1 表示无符号比较；
//      - bit[0] = 0 为原命题，bit[0] = 1 为逻辑取反。
//    直接透传 funct3 使 control_unit 无需额外转换逻辑。
// ----------------------------------------------------------------------------
`define BR_EQ           3'b000  // BEQ : rs1 == rs2
`define BR_NE           3'b001  // BNE : rs1 != rs2
`define BR_LT           3'b100  // BLT : $signed(rs1) <  $signed(rs2)
`define BR_GE           3'b101  // BGE : $signed(rs1) >= $signed(rs2)
`define BR_LTU          3'b110  // BLTU: rs1 <  rs2 (无符号)
`define BR_GEU          3'b111  // BGEU: rs1 >= rs2 (无符号)

// ----------------------------------------------------------------------------
// 9. 访存数据宽度 (2-bit，与 Load/Store funct3[1:0] 完全对应)
// ----------------------------------------------------------------------------
`define MEM_BYTE        2'd0   // 1 字节 (LB/LBU/SB)
`define MEM_HALF        2'd1   // 2 字节 (LH/LHU/SH, 地址低 2 位为 3 时触发跨字拆分)
`define MEM_WORD        2'd2   // 4 字节 (LW/SW, 地址低 2 位非 0 时触发跨字拆分)

// ----------------------------------------------------------------------------
// 10. 写回数据来源选择 (2-bit)
//     注：在 rv32_cpu 中，WB_PC4 与 WB_CSR 已在 EX 段提前并入 ex_result 沿
//     ex_mem_alu_out/mem_wb_alu_out 传递，因此 WB 段仅需在 WB_MEM 与
//     mem_wb_alu_out 间二选一，有效压缩 WB 写回路径与前递多路器。
// ----------------------------------------------------------------------------
`define WB_ALU          2'd0   // 来自 ALU / MulDiv 运算结果
`define WB_MEM          2'd1   // 来自 LSU 加载数据 (含 L0D 快读与 AMO 旧值/SC 状态)
`define WB_PC4          2'd2   // 来自 pc+4 (JAL / JALR 链接返回地址)
`define WB_CSR          2'd3   // 来自 CSR 读出的旧值 (Zicsr 指令)

// ----------------------------------------------------------------------------
// 11. 特权级编码 (RISC-V Privileged Spec v1.12, 2-bit: U < S < M)
//     规范有意保留 2'b10 不用，使得无符号数值满足 PRIV_U(0) < PRIV_S(1) < PRIV_M(3)，
//     从而 CSR 访问权限校验可直接用 2-bit 无符号比较 `priv_o >= csr_addr[9:8]` 完成！
// ----------------------------------------------------------------------------
`define PRIV_U          2'b00  // User Mode (用户态，运行 Linux 用户进程)
`define PRIV_S          2'b01  // Supervisor Mode (监管态，运行 Linux 内核 + Sv32 MMU)
`define PRIV_M          2'b11  // Machine Mode (机器态，运行 OpenSBI / 裸机固件)

// ----------------------------------------------------------------------------
// 12. SYSTEM / FENCE.I / SFENCE.VMA 特殊控制子类型 (4-bit)
//     默认 0 (SYS_NONE) 表示普通指令；非零值将在 EX 段触发特权/同步语义，
//     并在 ID 段配合 id_sys_stall 实现相对在途访存的精确串行化。
// ----------------------------------------------------------------------------
`define SYS_NONE        4'd0   // 非系统指令
`define SYS_CSR         4'd1   // Zicsr 读写指令 (CSRRW/CSRRS/CSRRC 及立即数变体)
`define SYS_ECALL       4'd2   // 环境调用异常 (依据当前特权级触发 CAUSE_ECALL_U/S/M)
`define SYS_EBREAK      4'd3   // 断点异常 (CAUSE_BREAKPOINT)
`define SYS_MRET        4'd4   // M-mode 异常返回 (恢复 mepc 与 mstatus.MPIE/MPP)
`define SYS_FENCEI      4'd5   // 指令流同步 (回写 D-Cache、失效 I-Cache、清空 BTB/RAS)
`define SYS_WFI         4'd6   // 等待中断低功耗停顿 (直到任一使能中断挂起)
`define SYS_SRET        4'd7   // S-mode 异常返回 (恢复 sepc 与 sstatus.SPIE/SPP)
`define SYS_SFENCE      4'd8   // Sv32 TLB 刷新屏障 (失效 ITLB/DTLB 并清空 BTB/RAS)

// ----------------------------------------------------------------------------
// 13. 下一 PC 来源类型 (2-bit，用于 EX 段实际跳转判定与分支预测校正)
// ----------------------------------------------------------------------------
`define PC_NEXT         2'd0   // 顺序执行 pc + 4
`define PC_BR           2'd1   // 条件分支 (目标 = pc + imm_b，是否跳转看 branch_unit)
`define PC_J            2'd2   // 无条件 JAL (目标 = pc + imm_j)
`define PC_JR           2'd3   // 间接跳转 JALR (目标 = (rs1 + imm_i) & ~1)

// ----------------------------------------------------------------------------
// 14. EX 段源操作数前递选择编码 (2-bit，由 hazard_unit 在 ID 段预选并寄存)
// ----------------------------------------------------------------------------
`define FWD_REG         2'd0   // 不前递，直接使用寄存器堆读出值 id_ex_rs*_data
`define FWD_EX_MEM      2'd1   // 从 EX/MEM 流水寄存器前递 (距离 1 RAW)
`define FWD_MEM_WB      2'd2   // 从 MEM/WB 流水寄存器前递 (距离 2 RAW 或 L0D 快读命中)

// ----------------------------------------------------------------------------
// 15. 57 位打包控制束定义 (CTRL_W = 57, 全零即安全 NOP)
//     所有字段按低位到高位连续无空洞紧密排布 (总宽 57 bit)：
//       [4:0]   ALU_OP       (5b)  -> 0 = ALU_ADD
//       [6:5]   ALU_A_SRC    (2b)  -> 0 = ALU_A_RS1
//       [7]     ALU_B_SRC    (1b)  -> 0 = ALU_B_RS2
//       [10:8]  BRANCH_TYPE  (3b)  -> 0 = BR_EQ
//       [12:11] PC_SEL       (2b)  -> 0 = PC_NEXT (不跳转)
//       [13]    MEM_READ     (1b)  -> 0 = 不读内存
//       [14]    MEM_WRITE    (1b)  -> 0 = 不写内存
//       [16:15] MEM_SIZE     (2b)  -> 0 = MEM_BYTE
//       [17]    MEM_UNSIGNED (1b)  -> 0 = 有符号扩展
//       [18]    REG_WRITE    (1b)  -> 0 = 不写寄存器堆
//       [20:19] WB_SRC       (2b)  -> 0 = WB_ALU
//       [23:21] IMM_FMT      (3b)  -> 0 = IMM_I
//       [24]    ILLEGAL      (1b)  -> 0 = 合法指令
//       [28:25] SYS_OP       (4b)  -> 0 = SYS_NONE
//       [40:29] CSR_ADDR     (12b) -> 0
//       [42:41] CSR_CMD      (2b)  -> 0 = 无 CSR 写命令 (01=W, 10=S, 11=C)
//       [43]    CSR_SRC_IMM  (1b)  -> 0 = 取 rs1
//       [48:44] CSR_UIMM     (5b)  -> 0
//       [49]    AMO_EN       (1b)  -> 0 = 非原子指令
//       [54:50] AMO_OP       (5b)  -> 0
//       [55]    AMO_AQ       (1b)  -> 0
//       [56]    AMO_RL       (1b)  -> 0
// ----------------------------------------------------------------------------
`define CTRL_W            57
`define CTRL_NOP          57'd0

`define CTRL_ALU_OP       4:0     // 5-bit: ALU / MulDiv 操作码
`define CTRL_ALU_A_SRC    6:5     // 2-bit: ALU A 口来源 (RS1/PC/ZERO)
`define CTRL_ALU_B_SRC    7       // 1-bit: ALU B 口来源 (RS2/IMM)
`define CTRL_BRANCH_TYPE  10:8    // 3-bit: 条件分支类型 (直接对应 funct3)
`define CTRL_PC_SEL       12:11   // 2-bit: 下一 PC 来源 (NEXT/BR/J/JR)
`define CTRL_MEM_READ     13      // 1-bit: Load 读使能
`define CTRL_MEM_WRITE    14      // 1-bit: Store 写使能
`define CTRL_MEM_SIZE     16:15   // 2-bit: 访存宽度 (BYTE/HALF/WORD)
`define CTRL_MEM_UNSIGNED 17      // 1-bit: Load 零扩展使能 (LBU/LHU 为 1)
`define CTRL_REG_WRITE    18      // 1-bit: 通用寄存器堆写使能
`define CTRL_WB_SRC       20:19   // 2-bit: 写回数据来源 (ALU/MEM/PC4/CSR)
`define CTRL_IMM_FMT      23:21   // 3-bit: 立即数格式 (I/S/B/U/J)
`define CTRL_ILLEGAL      24      // 1-bit: 静态译码非法指令标志 (交 EX 段统一陷入)
`define CTRL_SYS_OP       28:25   // 4-bit: SYSTEM / FENCE.I / SFENCE.VMA 子类型
`define CTRL_CSR_ADDR     40:29   // 12-bit: CSR 寄存器地址 (来自 instr[31:20])
`define CTRL_CSR_CMD      42:41   // 2-bit: CSR 写操作类型 (01=RW 写入, 10=RS 置位, 11=RC 清位)
`define CTRL_CSR_SRC_IMM  43      // 1-bit: 1=使用 5-bit 零扩展 uimm, 0=使用 rs1
`define CTRL_CSR_UIMM     48:44   // 5-bit: CSR 立即数 (来自 instr[19:15])
`define CTRL_AMO_EN       49      // 1-bit: RV32A 原子访存序列使能
`define CTRL_AMO_OP       54:50   // 5-bit: RV32A funct5 原子操作码 (来自 instr[31:27])
`define CTRL_AMO_AQ       55      // 1-bit: Acquire 内存序标记 (单核顺序执行天然满足)
`define CTRL_AMO_RL       56      // 1-bit: Release 内存序标记 (单核顺序执行天然满足)

// ----------------------------------------------------------------------------
// 16. 裸机兼容基线地址映射 (专供 core.v + mmio_subsys.v 单元测试使用)
//     - 0x8000_0000 .. 0x8000_3FFF : 16 KB 片上指令 BRAM (imem.v)
//     - 0x9000_0000 .. 0x9000_3FFF : 16 KB 片上数据 BRAM (dmem.v)
//     - 0xA000_0000 .. 0xA000_0037 : 简易外设与仿真测试签名寄存器 (mmio_subsys.v)
// ----------------------------------------------------------------------------
`define PC_RESET          32'h8000_0000  // 默认复位向量 (裸机指向 IMEM 起始；Linux SoC 由顶层覆写为 SOC_ROM_BASE)
`define IMEM_BASE         32'h8000_0000  // 独立指令存储基址
`define IMEM_BYTES        16384          // 独立指令存储容量 (16 KB = 4096 × 32-bit 字)
`define DMEM_BASE         32'h9000_0000  // 独立数据存储基址 (哈佛分离，便于裸机测试)
`define DMEM_BYTES        16384          // 独立数据存储容量 (16 KB = 4096 × 32-bit 字)
`define INSTR_NOP         32'h0000_0013  // 标准 RISC-V NOP 指令编码: addi x0, x0, 0

`define MMIO_BASE         32'hA000_0000  // 裸机轻量 MMIO 空间基址
`define MMIO_GPIO_OUT     32'hA000_0000  // LED/GPIO 输出寄存器
`define MMIO_GPIO_IN      32'hA000_0004  // 开关/按键输入寄存器
`define MMIO_CYCLE_LO     32'hA000_0008  // 周期计数器低 32 位
`define MMIO_CYCLE_HI     32'hA000_000C  // 周期计数器高 32 位
`define MMIO_UART_TX      32'hA000_0010  // 简易串口发送数据寄存器
`define MMIO_UART_STAT    32'hA000_0014  // 简易串口发送状态寄存器
`define MMIO_UART_RX      32'hA000_0018  // 简易串口接收数据寄存器
`define MMIO_UART_RSTAT   32'hA000_001C  // 简易串口接收状态寄存器
`define MMIO_MARK         32'hA000_0020  // 仿真检查点标记寄存器 (供测试平台监控)
`define MMIO_RESULT       32'hA000_0024  // 仿真测试结果回传寄存器 (PASS/FAIL 签名)
`define MMIO_MTIMECMP_LO  32'hA000_0028  // 裸机定时器比较值低 32 位
`define MMIO_MTIMECMP_HI  32'hA000_002C  // 裸机定时器比较值高 32 位
`define MMIO_MTIME_LO     32'hA000_0030  // 裸机定时器当前值低 32 位
`define MMIO_MTIME_HI     32'hA000_0034  // 裸机定时器当前值高 32 位

// ----------------------------------------------------------------------------
// 17. 路线 A / B 统一地址映射 (Nexys 4 DDR Linux SoC: rv32_soc.v)
//     所有外设地址对齐 QEMU virt / SiFive 生态惯例，便于直接复用 OpenSBI 与
//     Linux 主线设备树驱动：
//       0x0000_1000 .. 0x0000_4FFF : 片上 BootROM (16 KB, 内嵌 DTB 与一级引导)
//       0x0200_0000 .. 0x0200_FFFF : 标准 SiFive CLINT (msip / mtimecmp / mtime)
//       0x0C00_0000 .. 0x0C3F_FFFF : 标准最小 RISC-V PLIC (外部中断仲裁)
//       0x1000_0000 .. 0x1000_0FFF : NS16550A 兼容串口 (Linux 8250 驱动免改)
//       0x1000_1000 .. 0x1000_1FFF : SPI microSD 控制器 (高速读取内核与根文件系统)
//       0x1000_2000 .. 0x1000_2FFF : VGA 640x480 控制寄存器 + DDR2 Read DMA 基址
//       0x1000_3000 .. 0x1000_3FFF : JA+JB Pmod OV5640 摄像头控制与 DMA 寄存器
//       0x1000_4000 .. 0x1000_4FFF : 板载 GPIO (LED[15:0]+SW[7:0]+BTN[4:0]) + 7 段数码管
//       0x1000_5000 .. 0x1000_5FFF : USB-HID -> PS/2 键盘控制器 (altr,ps2-1.0, PLIC 源 5)
//       0x8000_0000 .. 0x87FF_FFFF : 128 MB DDR2 统一主存 (顶端 2 MB 为非缓存 DMA/VGA 帧缓冲)
// ----------------------------------------------------------------------------
`define SOC_ROM_BASE      32'h0000_1000
`define SOC_CLINT_BASE    32'h0200_0000
`define SOC_PLIC_BASE     32'h0C00_0000
`define SOC_UART_BASE     32'h1000_0000
`define SOC_SPI_BASE      32'h1000_1000
`define SOC_VGA_BASE      32'h1000_2000
`define SOC_CAM_BASE      32'h1000_3000
`define SOC_GPIO_BASE     32'h1000_4000
`define SOC_PS2_BASE      32'h1000_5000
`define SOC_UART1_BASE    32'h1000_6000
`define SOC_RAM_BASE      32'h8000_0000
`define SOC_RAM_MASK      32'hF800_0000  // 高 5 位掩码匹配 0x8000_0000 .. 0x87FF_FFFF (128 MB)

// ----------------------------------------------------------------------------
// 18. 陷阱原因码 (RISC-V Privileged Spec v1.12 Table 3.6)
//     写入 mcause/scause 时：
//       - 同步异常: {1'b0, 27'd0, CAUSE_*}，其中 [31]=0；
//       - 异步中断: {1'b1, 27'd0, IRQ_*}，  其中 [31]=1。
//     注：缺失的编号 (10/14) 为 RISC-V 规范保留未分配编码。
// ----------------------------------------------------------------------------
// 同步异常码 (mcause/scause[31] = 0，对应 medeleg[15:0] 委托位索引)
`define CAUSE_INSN_MISALIGN  4'd0   // 指令地址非 4 字节对齐 (IALIGN=32)
`define CAUSE_INSN_ACCESS    4'd1   // 取指总线访问错误 (如非法物理地址)
`define CAUSE_ILLEGAL        4'd2   // 非法指令 / 越权 CSR / 越权特权指令
`define CAUSE_BREAKPOINT     4'd3   // EBREAK 断点异常
`define CAUSE_LOAD_MISALIGN  4'd4   // Load / LR.W 地址未对齐 (本核普通 Load 硬件拆分，仅 LR.W 触发)
`define CAUSE_LOAD_ACCESS    4'd5   // Load / LR.W 总线访问错误
`define CAUSE_STORE_MISALIGN 4'd6   // Store / SC.W / AMO 地址未对齐 (本核普通 Store 硬件拆分，仅 SC/AMO 触发)
`define CAUSE_STORE_ACCESS   4'd7   // Store / SC.W / AMO 总线访问错误
`define CAUSE_ECALL_U        4'd8   // U-mode 环境调用 (Linux 系统调用入口)
`define CAUSE_ECALL_S        4'd9   // S-mode 环境调用 (Linux 内核调用 OpenSBI SBI 服务)
`define CAUSE_ECALL_M        4'd11  // M-mode 环境调用
`define CAUSE_INSN_PAGE      4'd12  // Sv32 取指缺页异常 (ITLB/PTW 权限或有效位失败)
`define CAUSE_LOAD_PAGE      4'd13  // Sv32 加载缺页异常 (DTLB/PTW 读权限或有效位失败)
`define CAUSE_STORE_PAGE     4'd15  // Sv32 存储/AMO 缺页异常 (DTLB/PTW 写权限或脏位/有效位失败)

// 异步中断码 (mcause/scause[31] = 1，对应 mie/mip/mideleg 位索引)
`define IRQ_SSIP             4'd1   // Supervisor 软件中断 (S-mode Software Interrupt)
`define IRQ_SW               4'd3   // Machine 软件中断 (CLINT msip)
`define IRQ_STIP             4'd5   // Supervisor 定时器中断 (OpenSBI 代理注入)
`define IRQ_TIMER            4'd7   // Machine 定时器中断 (CLINT mtime >= mtimecmp)
`define IRQ_SEIP             4'd9   // Supervisor 外部中断 (PLIC S-context)
`define IRQ_EXT              4'd11  // Machine 外部中断 (PLIC M-context)

`endif
