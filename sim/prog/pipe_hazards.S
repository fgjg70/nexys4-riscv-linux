# ============================================================================
# pipe_hazards.S — 流水线/缓存/CSR/Sv32 精确异常与重定向极限冒险回归测试
# ----------------------------------------------------------------------------
# 运行环境: tb_linux_soc (rv32_soc @ 0x8000_0000, ram_lat=4)
# 永久锁定以下 5 类曾影响实板 OpenSBI -> Linux 引导的真实硬件冒险:
#   Test 1 (Bug #1): 冷 L1D 缺失 sw / lw + MMIO 写 紧邻失误预测 jal/jalr，
#                    验证 EX/MEM 中的 jal/jalr 绝不被 br_redir_r 误冲刷，
#                    ra 精确写回并正确前递给被调函数首指令!
#   Test 2 (4cff6a5): BTB 已预测跳出的 jal ra, callee 遭遇 I-Cache 缺失回填
#                    (predicted_call_refill)，验证空泡绝不触发虚假重定向!
#   Test 3 (Bug #2): 在途 WB 访存缺失 (dbus_stall=1) 紧邻年轻非法指令:
#                    3A: 更老缺错 lw (Access Fault=5) 必须压倒年轻非法指令且无双陷;
#                    3B: 更老成功冷缺失 lw 必须在年轻非法指令陷入前提交写回 rd;
#                    3C: Sv32 U-mode 冷 DTLB 缺失读内核页 (U=0) 紧邻年轻非法指令，
#                        验证 priv 绝不提前升权篡改 PTW walk_priv (必报 Load PF=13)!
#   Test 4 (Bug #3): RISC-V Priv Spec §3.1.9 — PLIC irq_sext=1 活跃期间执行
#                    csrs/csrc mip, STIP，绝不可将外部电平永久锁存进 mip_seip_sw!
#   Test 5 (Bug #4): 访存总线错取消 EX 级在途 div 后，陷阱入口首条指令立即执行
#                    新 div，验证 muldiv 取消干净不吐旧商 (覆盖 radix-2 与 DIV_RADIX4)!
#   Test 6 (Bug #5): MMIO FIFO 写/读 (SPI TXDATA/RXDATA) 紧邻多拍 div，验证
#                    LSU ex_hold 严格阻止重复发射 (TX 仅推 1 字节、RX 仅弹 1 字节)!
# 结束协议: 写 tohost (0x8003_F000) = 1 (PASS) / 非 1 错误码 (FAIL) + fence.i
# ============================================================================

.text
.org 0x80000000

_start:
    li   sp, 0x8003E000
    li   s11, 0x8003F000         # tohost 地址
    li   s10, 0x8003E800         # 共享状态区:
                                 #   [0]=trap_cnt, [4]=last_mcause, [8]=last_mepc,
                                 #   [12]=last_mtval, [16]=saved_t3, [20]=trap_skip_bytes
    sw   zero, 0(s10)
    sw   zero, 4(s10)
    sw   zero, 8(s10)
    sw   zero, 12(s10)
    sw   zero, 16(s10)
    sw   zero, 20(s10)

    li   t0, m_trap_handler
    csrw mtvec, t0
    csrw medeleg, zero
    csrw mideleg, zero

    # ========================================================================
    # [Test 1A] 冷 L1D 缺失 sw 紧邻首次失误预测 jal ra, callee_1a
    # ========================================================================
    li   a0, 0x80020000          # 从未访问过的冷地址 -> 必触发 L1D miss (dbus_stall=1)
    li   s0, 0x1A2B3C4D
    li   s1, ret_1a
    li   ra, 0xDEAD0001          # 哨兵值: 若 jal 被冲刷则 callee 读到旧值或跑飞!
    li   t2, 0
    sw   s0, 0(a0)               # Cycle T in MEM -> dbus_stall_r <= 1
    jal  ra, callee_1a           # Cycle T in EX  -> br_redir_r <= 1
ret_1a:
    bne  t2, s1, fail_1          # 校验 callee_1a 首拍前递读到的 ra == ret_1a
    bne  ra, s1, fail_2          # 校验寄存器堆写回的 ra == ret_1a
    lw   t0, 0(a0)
    bne  t0, s0, fail_3          # 校验冷缺失 sw 数据完整落盘

    # ========================================================================
    # [Test 1B] 冷 L1D 缺失 lw 紧邻首次失误预测 jalr ra, t0, 0
    # ========================================================================
    # 先写入 0x8002_1000，再用同组两路冲突 (+0x1000/+0x2000) 驱逐出 L1D，
    # 并执行 fence.i 清空 L0D (256 B)，确保随后 lw 100% 触发 L1D 冷缺失!
    li   a1, 0x80021000
    li   s2, 0xCAFE1234
    sw   s2, 0(a1)
    li   t0, 0x80022000          # 同 set 0, way 冲突 #1
    lw   zero, 0(t0)
    li   t0, 0x80023000          # 同 set 0, way 冲突 #2 -> 驱逐 0x8002_1000
    lw   zero, 0(t0)
    fence.i                      # 清空 L0D 并清洗脏行
    li   t0, callee_1b
    li   s1, ret_1b
    li   ra, 0xDEAD0002
    li   t1, 0
    li   t2, 0
    lw   t1, 0(a1)               # 冷缺失 lw (rd=t1 与 jalr ra, t0 无数据相关)
    jalr ra, t0, 0               # 首次失误预测 jalr!
ret_1b:
    bne  t2, s1, fail_4          # 校验 callee_1b 首拍前递 ra == ret_1b
    bne  ra, s1, fail_5          # 校验 ra 写回
    bne  t1, s2, fail_6          # 校验冷缺失 lw 写回 t1 == 0xCAFE1234

    # ========================================================================
    # [Test 1C] 非缓存 MMIO 写 (UART SCR) 紧邻首次失误预测 jal ra, callee_1c
    # ========================================================================
    li   a2, 0x1000001C          # NS16550A SCR (恒走 S_UNCACHED -> dbus_stall=1)
    li   s3, 0x0000005A
    li   s1, ret_1c
    li   ra, 0xDEAD0003
    li   t2, 0
    sw   s3, 0(a2)               # MMIO 写必拉高 dbus_stall_r
    jal  ra, callee_1c           # 首次失误预测 jal!
ret_1c:
    bne  t2, s1, fail_7
    bne  ra, s1, fail_8
    lw   t0, 0(a2)
    andi t0, t0, 0xFF
    bne  t0, s3, fail_9

    # ========================================================================
    # [Test 2] 协作者 4cff6a5 复现: BTB 命中预测跳出的 jal 遭遇 I-Cache 缺失回填
    #   callsite_2 (0x8000_1000) 首指令即 jal ra, callee_2，确保预测跳转指令本身缺失回填!
    # ========================================================================
    li   s4, 0                   # callee_2 执行计数
    li   s9, after_2a
    j    callsite_2              # 第 1 次: 训练 BTB (0x8000_1000 -> callee_2)
after_2a:
    li   t0, 1
    bne  s4, t0, fail_10

    # 驱逐 I-Cache Set 0 两路 (0x8000_1000 / 0x8000_3000 / 0x8000_5000 同落 set 0)
    jal  ra, evict_ic_a
    jal  ra, evict_ic_b

    # 第 2 次直跳 callsite_2: 0x8000_1000 处 jal ra, callee_2 既命中 BTB 又缺失 I-Cache!
    li   s9, after_2b
    j    callsite_2
after_2b:
    li   t0, 2
    bne  s4, t0, fail_11

    # ========================================================================
    # [Test 3A] Bug #2A: 更老访问错 lw 紧邻年轻非法指令 -> 必须报 Load Access(5) 且仅 1 次陷阱
    # ========================================================================
    sw   zero, 0(s10)
    li   t0, 8                   # 陷阱处理后跳过 lw + illegal 共 8 字节
    sw   t0, 20(s10)
    li   a0, 0x70000000          # 未映射物理地址 -> soc_bus err -> Load Access Fault (5)
    li   t1, 0x11223344
lw_fault_3a:
    lw   t1, 0(a0)               # 更老指令: dbus_stall=1 后返回 dbus_fault=1
    .word 0xFFFFFFFF             # 年轻非法指令: 绝不可抢先触发 CAUSE_ILLEGAL(2)!
after_3a:
    lw   t0, 0(s10)              # trap_cnt 必须严格等于 1 (严禁双陷!)
    li   t2, 1
    bne  t0, t2, fail_12
    lw   t0, 4(s10)              # mcause == 5 (CAUSE_LOAD_ACCESS)
    li   t2, 5
    bne  t0, t2, fail_13
    lw   t0, 8(s10)              # mepc == lw_fault_3a
    li   t2, lw_fault_3a
    bne  t0, t2, fail_14
    lw   t0, 12(s10)             # mtval == 0x70000000
    bne  t0, a0, fail_15
    li   t2, 0x11223344          # 故障 lw 绝不可改写 t1
    bne  t1, t2, fail_16

    # ========================================================================
    # [Test 3B] Bug #2B: 更老成功冷缺失 lw 紧邻年轻非法指令 -> lw 必须在陷阱前写回 t3!
    # ========================================================================
    li   a1, 0x80024000
    li   s5, 0x55AA7788
    sw   s5, 0(a1)
    # 驱逐 0x8002_4000 出 L1D + 清空 L0D
    li   t0, 0x80025000
    lw   zero, 0(t0)
    li   t0, 0x80026000
    lw   zero, 0(t0)
    fence.i

    sw   zero, 0(s10)
    sw   zero, 16(s10)
    li   t0, 4                   # 陷阱跳过非法指令 4 字节
    sw   t0, 20(s10)
    li   t3, 0xBAD0BEEF          # 哨兵值
    lw   t3, 0(a1)               # 更老冷缺失 lw -> 成功读出 0x55AA7788
ill_after_lw_3b:
    .word 0xFFFFFFFF             # 年轻非法指令 -> 必须等 lw 退休后再陷入!
after_3b:
    lw   t0, 0(s10)              # trap_cnt == 1
    li   t2, 1
    bne  t0, t2, fail_17
    lw   t0, 4(s10)              # mcause == 2 (CAUSE_ILLEGAL)
    li   t2, 2
    bne  t0, t2, fail_18
    lw   t0, 8(s10)              # mepc == ill_after_lw_3b
    li   t2, ill_after_lw_3b
    bne  t0, t2, fail_19
    lw   t0, 16(s10)             # 陷阱入口首拍读到的 t3 必须已是 0x55AA7788!
    bne  t0, s5, fail_20

    # ========================================================================
    # [Test 3C] Bug #2C: Sv32 U-mode 冷 DTLB 缺失读内核页 (U=0) 紧邻年轻非法指令
    #   若 Bug #2 存在: 陷入提前将 priv 从 U 切到 M，导致 PTW 按 M 权限绕过 U=0!
    # ========================================================================
    # 清零 L1 页表 (0x8002_8000) 与 L0 页表 (0x8002_9000)
    li   t0, 0x80028000
    li   t1, 0x8002A000
zero_pt_3c:
    sw   zero, 0(t0)
    addi t0, t0, 4
    blt  t0, t1, zero_pt_3c

    # L1[0x200] (VA 0x8000_0000 .. 0x803F_FFFF) -> 非叶指针指向 L0 (PA 0x8002_9000)
    # PTE = (0x80029 << 10) | V(1) = 0x2000A401
    li   t0, 0x80028800
    li   t1, 0x2000A401
    sw   t1, 0(t0)

    # L0[0x00 .. 0x3F] 恒等映射 VA 0x8000_0000..0x8003_FFFF: U=1,R=1,W=1,X=1,A=1,D=1 (0xDF)
    li   t0, 0x80029000          # &L0[0]
    li   t1, 0x80000             # PPN 起始 = 0x80000
    li   t2, 64                  # 64 页 = 256 KB
fill_l0_3c:
    slli t4, t1, 10
    ori  t4, t4, 0xDF
    sw   t4, 0(t0)
    addi t0, t0, 4
    addi t1, t1, 1
    addi t2, t2, -1
    bnez t2, fill_l0_3c

    # 将 L0[0x25] (VA 0x8002_5000) 改为 Supervisor 专属页 (U=0, R=1,W=1,X=1,A=1,D=1 = 0xCF)
    li   t0, 0x80029094          # 0x8002_9000 + 0x25 * 4
    li   t1, 0x80025
    slli t1, t1, 10
    ori  t1, t1, 0xCF
    sw   t1, 0(t0)

    # 写入数据到 0x8002_5000 (M-mode 物理写)
    li   a2, 0x80025000
    li   t0, 0x5EC0CAFE
    sw   t0, 0(a2)

    # 启用 Sv32 (satp = 0x8008_0028) 并全清 TLB
    li   t0, 0x80080028
    csrw satp, t0
    sfence.vma

    # 设置专用返回目标: 陷入 M-mode 后切回 M-mode 并跳至 after_3c
    sw   zero, 0(s10)
    li   t0, m_trap_3c
    csrw mtvec, t0

    # MRET 进入 U-mode (MPP=00, MPIE=0, MIE=0) 执行 u_test_3c (0x8000_6000)
    csrw mstatus, zero
    li   t0, u_test_3c
    csrw mepc, t0
    li   t4, 0x33334444          # 哨兵
    mret

after_3c:
    # 关闭 Sv32 恢复 Bare M-mode
    csrw satp, zero
    sfence.vma
    li   t0, m_trap_handler
    csrw mtvec, t0

    lw   t0, 0(s10)              # trap_cnt == 1 (严禁双陷)
    li   t2, 1
    bne  t0, t2, fail_21
    lw   t0, 4(s10)              # mcause 必须为 13 (CAUSE_LOAD_PAGE)!
    li   t2, 13
    bne  t0, t2, fail_22
    lw   t0, 8(s10)              # mepc == u_test_3c
    li   t2, u_test_3c
    bne  t0, t2, fail_23
    lw   t0, 12(s10)             # mtval == 0x8002_5000
    li   t2, 0x80025000
    bne  t0, t2, fail_24
    li   t2, 0x33334444          # 缺页 load 绝不可泄露内核页数据到 t4
    bne  t4, t2, fail_25

    # ========================================================================
    # [Test 4] Bug #3: Priv Spec §3.1.9 — irq_sext=1 时 csrs/csrc mip 绝不锁存 mip_seip_sw
    # ========================================================================
    # 使能 UART THRE 中断 (IER=0x02) + PLIC Source 1 Context 1 -> 硬件 irq_sext=1
    li   t0, 0x10000004          # UART IER
    li   t1, 0x02                # ETBEI (THRE irq enable)
    sw   t1, 0(t0)
    li   t0, 0x0C000004          # PLIC Source 1 priority = 1
    li   t1, 1
    sw   t1, 0(t0)
    li   t0, 0x0C201000          # PLIC Context 1 threshold = 0
    sw   zero, 0(t0)
    li   t0, 0x0C002080          # PLIC Context 1 enable = bit 1 (UART)
    li   t1, 2
    sw   t1, 0(t0)
    nop
    nop
    nop

    # 确认硬件 irq_sext 已通过 mip.SEIP(bit 9 = 0x200) 读出为 1
    csrr t0, mip
    andi t0, t0, 0x200
    beqz t0, fail_26

    # 模拟 OpenSBI sbi_timer_process(): 在 irq_sext=1 期间置位并清除 STIP (bit 5 = 0x20)
    li   t1, 0x20
    csrs mip, t1
    csrc mip, t1

    # 关闭 UART THRE 与 PLIC Context 1，使硬件 irq_sext 降为 0
    li   t0, 0x10000004
    sw   zero, 0(t0)
    li   t0, 0x0C002080
    sw   zero, 0(t0)
    nop
    nop
    nop

    # 关键检验: 此时 mip.SEIP (bit 9) 必须立即回到 0! (Bug #3 会使其永久卡死在 1!)
    csrr t0, mip
    andi t0, t0, 0x200
    bnez t0, fail_27

    # 进一步验证显式软件写 csrs/csrc mip, SEIP 依然正常工作
    li   t1, 0x200
    csrs mip, t1
    csrr t0, mip
    andi t0, t0, 0x200
    beqz t0, fail_28
    csrc mip, t1
    csrr t0, mip
    andi t0, t0, 0x200
    bnez t0, fail_29

    # ========================================================================
    # [Test 5] Bug #4: 访存总线错取消 EX 级在途 div -> 陷阱首指令新 div 必算对!
    # ========================================================================
    # 先预热 m_trap_div 所在的 64B I-Cache 行，确保陷阱入口 1 拍命中并立即撞上在途除法器!
    jal  ra, m_trap_div_warm
    li   t0, m_trap_div
    csrw mtvec, t0
    li   a0, 0x70000000          # 未映射地址 -> 快速触发 Load Access Fault (5)
    li   s2, 999999              # 被取消的旧除法: 999999 / 7 = 142857
    li   s3, 7
    li   s4, 1000                # 陷阱入口新除法: 1000 / 25 = 40
    li   s5, 25
    li   s6, 0
    li   s7, 0
    li   t1, 0xAABBCCDD
lw_div_5:
    lw   t0, 0(a0)               # 更老指令: T 拍进 MEM，T+1 拍驻 WB (dbus_stall=1)
    nop                          # 间隔 1 拍让 lw 先进入 WB，使 div 在 T+1 拍进入 EX 启动!
    div  t1, s2, s3              # 年轻指令: T+1 拍启动除法器，T+3 拍被 wb_fault (any_bus_fault) 取消!
after_5:
    li   t0, 5
    bne  s7, t0, fail_30         # 确认捕获到 Load Access Fault (5)
    li   t0, 40
    bne  s6, t0, fail_31         # 关键校验: 陷阱首指令 div 必须返回 40 (绝非 142857!)
    li   t0, 0xAABBCCDD
    bne  t1, t0, fail_32         # 被取消的旧 div 绝不可写回 t1!

    # ========================================================================
    # [Test 6] Bug #5: MMIO FIFO 写/读紧邻多拍 div -> LSU ex_hold 杜绝重复发射!
    # ========================================================================
    li   a3, 0x10001148          # SPI TXDATA (tb_linux_soc 环回 spi_miso=spi_mosi)
    li   a4, 0x1000114C          # SPI RXDATA (bit31=empty, [7:0]=byte)
    li   a5, 0x10001004          # SPI STAT   (bit0=busy)
    li   t0, 0x10001100          # SPI SCKDIV = 1 (快速移位)
    li   t1, 1
    sw   t1, 0(t0)
    li   t0, 0x10001140          # SPI FMT = 8-bit 全双工 MSB
    li   t1, 0x00080000
    sw   t1, 0(t0)
    # 排空旧 RX FIFO
drain_spi_6:
    lw   t0, 0(a4)
    bge  t0, zero, drain_spi_6

    # 6A: MMIO 写 SPI TXDATA (0xA5) 紧邻 18/32 拍 div -> 必须只推入 1 字节!
    li   t1, 0xA5
    li   s6, 0
    sw   t1, 0(a3)               # MEM 级 MMIO 写: 若无 ex_hold 会被重复写 5~6 次!
    div  s6, s4, s5              # EX 级 18/32 拍除法 (1000 / 25 = 40)
    li   t0, 40
    bne  s6, t0, fail_33
wait_spi_6a:
    lw   t0, 0(a5)
    andi t0, t0, 1
    bnez t0, wait_spi_6a

    lw   t0, 0(a4)               # 第 1 次弹出必为 0x0000_00A5
    li   t1, 0xA5
    bne  t0, t1, fail_34
    lw   t0, 0(a4)               # 第 2 次弹出必为空 (bit31=1 -> 有符号 < 0)!
    bge  t0, zero, fail_35

    # 6B: 预推 2 字节 (0x5A, 0xC3)，随后 MMIO 读 RXDATA 紧邻 div -> 必须只弹出 0x5A!
    li   t1, 0x5A
    sw   t1, 0(a3)
    li   t1, 0xC3
    sw   t1, 0(a3)
wait_spi_6b:
    lw   t0, 0(a5)
    andi t0, t0, 1
    bnez t0, wait_spi_6b

    li   t2, 0
    li   s6, 0
    lw   t2, 0(a4)               # MEM 级 MMIO 读: 仅弹出 0x5A!
    div  s6, s4, s5              # EX 级多拍除法
    li   t0, 0x5A
    bne  t2, t0, fail_36
    li   t0, 40
    bne  s6, t0, fail_37
    lw   t0, 0(a4)               # 第 2 字节 0xC3 必须完好留在 RX FIFO 中!
    li   t1, 0xC3
    bne  t0, t1, fail_38
    lw   t0, 0(a4)               # 第 3 次弹出必为空
    bge  t0, zero, fail_39

    # ========================================================================
    # 全部 6 组极限冒险测试 100% 通过!
    # ========================================================================
    li   t0, 1
    sw   t0, 0(s11)
    fence.i
pass_loop:
    j    pass_loop

# ----------------------------------------------------------------------------
# 被调子程序 (Test 1A / 1B / 1C): 首指令直接读取 ra 检验写回与前递!
# ----------------------------------------------------------------------------
callee_1a:
    mv   t2, ra
    ret

callee_1b:
    mv   t2, ra
    ret

callee_1c:
    mv   t2, ra
    ret

callee_2:
    addi s4, s4, 1
    ret

# ----------------------------------------------------------------------------
# 陷阱处理程序
# ----------------------------------------------------------------------------
m_trap_handler:
    # 首拍即保存 t3 (供 Test 3B 检验更老冷缺失 lw 是否已在陷入前提交!)
    sw   t3, 16(s10)
    lw   t0, 0(s10)
    addi t0, t0, 1
    sw   t0, 0(s10)
    csrr t0, mcause
    sw   t0, 4(s10)
    csrr t0, mepc
    sw   t0, 8(s10)
    csrr t2, mtval
    sw   t2, 12(s10)
    lw   t2, 20(s10)
    add  t0, t0, t2
    csrw mepc, t0
    mret

m_trap_3c:
    lw   t0, 0(s10)
    addi t0, t0, 1
    sw   t0, 0(s10)
    csrr t0, mcause
    sw   t0, 4(s10)
    csrr t0, mepc
    sw   t0, 8(s10)
    csrr t0, mtval
    sw   t0, 12(s10)
    # 恢复 MPP=M (2'b11 = 0x1800) 并返回 after_3c
    li   t0, 0x00001800
    csrw mstatus, t0
    li   t0, after_3c
    csrw mepc, t0
    mret

# ----------------------------------------------------------------------------
# 失败出口 (写入错误码 0x100 + code 至 tohost)
# ----------------------------------------------------------------------------
fail_1:  li a0, 0x101
         j  do_fail
fail_2:  li a0, 0x102
         j  do_fail
fail_3:  li a0, 0x103
         j  do_fail
fail_4:  li a0, 0x104
         j  do_fail
fail_5:  li a0, 0x105
         j  do_fail
fail_6:  li a0, 0x106
         j  do_fail
fail_7:  li a0, 0x107
         j  do_fail
fail_8:  li a0, 0x108
         j  do_fail
fail_9:  li a0, 0x109
         j  do_fail
fail_10: li a0, 0x10A
         j  do_fail
fail_11: li a0, 0x10B
         j  do_fail
fail_12: li a0, 0x10C
         j  do_fail
fail_13: li a0, 0x10D
         j  do_fail
fail_14: li a0, 0x10E
         j  do_fail
fail_15: li a0, 0x10F
         j  do_fail
fail_16: li a0, 0x110
         j  do_fail
fail_17: li a0, 0x111
         j  do_fail
fail_18: li a0, 0x112
         j  do_fail
fail_19: li a0, 0x113
         j  do_fail
fail_20: li a0, 0x114
         j  do_fail
fail_21: li a0, 0x115
         j  do_fail
fail_22: li a0, 0x116
         j  do_fail
fail_23: li a0, 0x117
         j  do_fail
fail_24: li a0, 0x118
         j  do_fail
fail_25: li a0, 0x119
         j  do_fail
fail_26: li a0, 0x11A
         j  do_fail
fail_27: li a0, 0x11B
         j  do_fail
fail_28: li a0, 0x11C
         j  do_fail
fail_29: li a0, 0x11D
         j  do_fail
fail_30: li a0, 0x11E
         j  do_fail
fail_31: li a0, 0x11F
         j  do_fail
fail_32: li a0, 0x120
         j  do_fail
fail_33: li a0, 0x121
         j  do_fail
fail_34: li a0, 0x122
         j  do_fail
fail_35: li a0, 0x123
         j  do_fail
fail_36: li a0, 0x124
         j  do_fail
fail_37: li a0, 0x125
         j  do_fail
fail_38: li a0, 0x126
         j  do_fail
fail_39: li a0, 0x127
do_fail:
    sw   a0, 0(s11)
    fence.i
fail_loop:
    j    fail_loop

# ============================================================================
# 64B 对齐的 m_trap_div 热行 (m_trap_div 与 m_trap_div_warm 共占同一条 64B I$ 行)
# ============================================================================
.org 0x80000C00
m_trap_div:
    # 零延迟: 首条指令直接发起新除法 (若 muldiv 未被 cancel 则撞车吐旧商 142857!)
    div  s6, s4, s5
    csrr s7, mcause
    li   t0, after_5
    csrw mepc, t0
    mret
m_trap_div_warm:
    ret

# ============================================================================
# 固定 I-Cache Set 0 对齐区 (8 KB 2-way I-Cache: 4 KB/way -> 0x1000 步长同组!)
# ============================================================================
.org 0x80001000
callsite_2:
    jal  ra, callee_2
    jr   s9

.org 0x80003000
evict_ic_a:
    nop
    ret

.org 0x80005000
evict_ic_b:
    nop
    ret

# ============================================================================
# Test 3C U-mode 执行页 (VA=PA=0x8000_6000, U=1, R=1, X=1)
# ============================================================================
.org 0x80006000
u_test_3c:
    lw   t4, 0(a2)               # a2=0x8002_5000 (U=0 页) -> 必报 Load Page Fault (13)!
    .word 0xFFFFFFFF             # 年轻非法指令
    j    u_test_3c
