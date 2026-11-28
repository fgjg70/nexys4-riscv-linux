.org 0x80000000
_start:
  li   s0, 0x10000000
  # 初始化 NS16550A (快分频 DLL=1 加速仿真输出)
  li   t0, 0x83
  sw   t0, 12(s0)
  li   t0, 1
  sw   t0, 0(s0)
  sw   zero, 4(s0)
  li   t0, 0x03
  sw   t0, 12(s0)
  li   t0, 0x07
  sw   t0, 8(s0)

  li   a0, s_hdr
  jal  ra, uart_puts
  li   s8, 0                # 累计 total cycles
  li   s9, 0                # 累计 total instret
  li   s11, 0               # 失败计数

# ======================================================================
# Kernel 1: MATMUL_12x12 (1,728 MACs, RV32M MUL + L0D/L1D 密集访存)
# ======================================================================
  # 准备输入矩阵 A, B (不计入核心计时)
  li   a0, 0x80010000
  li   a1, 0x80010400
  li   t0, 0                # i = 0..11
mm_init_i:
  li   t1, 0                # j = 0..11
mm_init_j:
  li   t2, 7
  mul  t3, t0, t2
  li   t2, 3
  mul  t4, t1, t2
  add  t3, t3, t4
  addi t3, t3, 1
  andi t3, t3, 0xFF
  sw   t3, 0(a0)
  addi a0, a0, 4
  li   t2, 5
  mul  t3, t0, t2
  li   t2, 11
  mul  t4, t1, t2
  add  t3, t3, t4
  addi t3, t3, 2
  andi t3, t3, 0xFF
  sw   t3, 0(a1)
  addi a1, a1, 4
  addi t1, t1, 1
  li   t2, 12
  blt  t1, t2, mm_init_j
  addi t0, t0, 1
  blt  t0, t2, mm_init_i

  csrr s2, mcycle
  csrr s3, minstret
  li   s4, 0x80010000
  li   s5, 0x80010400
  li   s6, 0x80010800
  li   t0, 0                # i = 0..11
  li   a7, 12
mm_loop_i:
  li   t1, 0                # j = 0..11
mm_loop_j:
  li   a2, 0                # acc
  li   t2, 0                # k = 0..11
  li   t6, 48               # row stride = 12 * 4
  mul  t3, t0, t6
  add  t3, s4, t3           # &A[i][0]
  slli t4, t1, 2
  add  t4, s5, t4           # &B[0][j]
mm_loop_k:
  lw   a3, 0(t3)
  lw   a4, 0(t4)
  mul  a5, a3, a4
  add  a2, a2, a5
  addi t3, t3, 4
  add  t4, t4, t6
  addi t2, t2, 1
  blt  t2, a7, mm_loop_k
  sw   a2, 0(s6)
  addi s6, s6, 4
  addi t1, t1, 1
  blt  t1, a7, mm_loop_j
  addi t0, t0, 1
  blt  t0, a7, mm_loop_i
  csrr s4, mcycle
  csrr s5, minstret
  sub  s4, s4, s2
  sub  s5, s5, s3
  add  s8, s8, s4
  add  s9, s9, s5

  # 校验矩阵 C 校验和
  li   t0, 0x80010800
  li   t1, 144
  li   t2, 0
mm_chk:
  lw   t3, 0(t0)
  xor  t2, t2, t3
  add  t2, t2, t3
  addi t0, t0, 4
  addi t1, t1, -1
  bnez t1, mm_chk
  li   a0, s_k1
  mv   a1, s4
  mv   a2, s5
  li   a3, 0x007c1190
  mv   a4, t2
  jal  ra, report_kernel

# ======================================================================
# Kernel 2: SHELLSORT_64 (64 字希尔排序: BTB/BHT/分支与数组搬移压测)
# ======================================================================
  li   t0, 0x80011000
  li   t1, 64
  li   t2, 0x13579BDF
  li   t3, 1664525
  li   t4, 1013904223
  li   t5, 0x7FFFFFFF
sort_init:
  mul  t2, t2, t3
  add  t2, t2, t4
  and  t6, t2, t5
  sw   t6, 0(t0)
  addi t0, t0, 4
  addi t1, t1, -1
  bnez t1, sort_init

  csrr s2, mcycle
  csrr s3, minstret
  li   s6, 0x80011000
  li   a7, 64
  li   t0, 32               # gap = 32, 16, 8, 4, 2, 1
sort_gap:
  mv   t1, t0               # i = gap
sort_i:
  slli t2, t1, 2
  add  t2, s6, t2
  lw   t3, 0(t2)            # tmp = arr[i]
  mv   t4, t1               # j = i
sort_j:
  blt  t4, t0, sort_j_end
  sub  t5, t4, t0           # j - gap
  slli t6, t5, 2
  add  t6, s6, t6
  lw   a2, 0(t6)            # arr[j - gap]
  bge  t3, a2, sort_j_end   # if tmp >= arr[j - gap], break
  slli a3, t4, 2
  add  a3, s6, a3
  sw   a2, 0(a3)            # arr[j] = arr[j - gap]
  mv   t4, t5               # j -= gap
  j    sort_j
sort_j_end:
  slli a3, t4, 2
  add  a3, s6, a3
  sw   t3, 0(a3)            # arr[j] = tmp
  addi t1, t1, 1
  blt  t1, a7, sort_i
  srli t0, t0, 1
  bnez t0, sort_gap
  csrr s4, mcycle
  csrr s5, minstret
  sub  s4, s4, s2
  sub  s5, s5, s3
  add  s8, s8, s4
  add  s9, s9, s5

  # 校验排序后单调递增与精确校验和
  li   t0, 0x80011000
  li   t1, 0
  li   t2, 0                # csum
  li   t5, 0x01010101
  li   t6, 64
sort_chk:
  lw   t3, 0(t0)
  mul  t4, t1, t5
  xor  t4, t3, t4
  add  t2, t2, t4
  addi t0, t0, 4
  addi t1, t1, 1
  blt  t1, t6, sort_chk
  li   a0, s_k2
  mv   a1, s4
  mv   a2, s5
  li   a3, 0xf36bd9d4
  mv   a4, t2
  jal  ra, report_kernel

# ======================================================================
# Kernel 3: CRC32_MEMCPY (256B memcpy + IEEE-802.3 CRC-32)
# ======================================================================
  li   t0, 0x80011400
  li   t1, 0
  li   t2, 256
  li   t3, 37
crc_init:
  mul  t4, t1, t3
  addi t4, t4, 19
  sb   t4, 0(t0)
  addi t0, t0, 1
  addi t1, t1, 1
  blt  t1, t2, crc_init

  csrr s2, mcycle
  csrr s3, minstret
  li   t0, 0x80011400
  li   t1, 0x80011800
  li   t2, 64               # 64 words = 256 bytes memcpy
mcpy_loop:
  lw   t3, 0(t0)
  sw   t3, 0(t1)
  addi t0, t0, 4
  addi t1, t1, 4
  addi t2, t2, -1
  bnez t2, mcpy_loop

  li   t0, 0x80011800
  li   t1, 256
  li   t2, 0xFFFFFFFF       # crc
  li   t5, 0xEDB88320       # poly
crc_byte:
  lbu  t3, 0(t0)
  xor  t2, t2, t3
  li   t4, 8
crc_bit:
  andi t6, t2, 1
  srli t2, t2, 1
  beqz t6, crc_nobit
  xor  t2, t2, t5
crc_nobit:
  addi t4, t4, -1
  bnez t4, crc_bit
  addi t0, t0, 1
  addi t1, t1, -1
  bnez t1, crc_byte
  xori t2, t2, -1
  csrr s4, mcycle
  csrr s5, minstret
  sub  s4, s4, s2
  sub  s5, s5, s3
  add  s8, s8, s4
  add  s9, s9, s5

  li   a0, s_k3
  mv   a1, s4
  mv   a2, s5
  li   a3, 0x48797726
  mv   a4, t2
  jal  ra, report_kernel

# ======================================================================
# Kernel 4: DIV_REM_128 (128 轮有符号/无符号 32-bit 除法/取余)
# ======================================================================
  csrr s2, mcycle
  csrr s3, minstret
  li   t0, 1                # i = 1..128
  li   t1, 129
  li   t2, 0                # csum
  li   s6, 0x0013579B
  li   s7, 0x01000000
  li   a6, 0x7FFFFFFF
  li   a7, 13
div_loop:
  mul  t3, t0, s6
  add  t3, t3, s7           # num
  mul  t4, t0, a7
  addi t4, t4, 7            # den
  divu t5, t3, t4
  remu t6, t3, t4
  add  t5, t5, t6
  xor  t2, t2, t5
  and  t3, t3, a6
  sub  t3, zero, t3         # snum = -(num & 0x7FFFFFFF)
  div  t5, t3, t4
  rem  t6, t3, t4
  xor  t2, t2, t5
  xor  t2, t2, t6
  addi t0, t0, 1
  blt  t0, t1, div_loop
  csrr s4, mcycle
  csrr s5, minstret
  sub  s4, s4, s2
  sub  s5, s5, s3
  add  s8, s8, s4
  add  s9, s9, s5

  li   a0, s_k4
  mv   a1, s4
  mv   a2, s5
  li   a3, 0x00006560
  mv   a4, t2
  jal  ra, report_kernel

  # 打印总计并写 tohost 结束仿真
  li   a0, s_tot
  mv   a1, s8
  mv   a2, s9
  mv   a3, zero
  mv   a4, s11
  jal  ra, report_kernel

  li   t0, 0x8003f000
  bnez s11, bench_fail
  li   t1, 1
  sw   t1, 0(t0)
  fence.i
done_spin:
  j    done_spin
bench_fail:
  li   t1, 2
  sw   t1, 0(t0)
  fence.i
  j    done_spin

# ======================================================================
# 工具函数: report_kernel(a0=name, a1=cyc, a2=ins, a3=exp, a4=got)
# ======================================================================
report_kernel:
  mv   s10, ra
  mv   a5, a1
  mv   a6, a2
  mv   s1, a3
  mv   s7, a4
  jal  ra, uart_puts
  li   a0, s_cyc
  jal  ra, uart_puts
  mv   a0, a5
  jal  ra, uart_puthex
  li   a0, s_ins
  jal  ra, uart_puts
  mv   a0, a6
  jal  ra, uart_puthex
  bne  s1, s7, rk_bad
  li   a0, s_ok
  jal  ra, uart_puts
  jr   s10
rk_bad:
  addi s11, s11, 1
  li   a0, s_bad
  jal  ra, uart_puts
  jr   s10

uart_putc:
  lw   t0, 20(s0)
  andi t0, t0, 0x20
  beqz t0, uart_putc
  sw   a0, 0(s0)
  ret

uart_puts:
  mv   t4, ra
  mv   t1, a0
puts_loop:
  lbu  a0, 0(t1)
  beqz a0, puts_done
  jal  ra, uart_putc
  addi t1, t1, 1
  j    puts_loop
puts_done:
  jr   t4

uart_puthex:
  mv   t4, ra
  mv   t1, a0
  li   t2, 28
hex_loop:
  srl  t3, t1, t2
  andi t3, t3, 0xF
  li   a0, 10
  blt  t3, a0, hex_dig
  addi a0, t3, 55
  j    hex_emit
hex_dig:
  addi a0, t3, 48
hex_emit:
  jal  ra, uart_putc
  addi t2, t2, -4
  bge  t2, zero, hex_loop
  jr   t4

.align 2
s_hdr:
  .word 0x3d3d0a0d
  .word 0x454e203d
  .word 0x34535958
  .word 0x33565220
  .word 0x414d4932
  .word 0x3376532d
  .word 0x41482032
  .word 0x41574452
  .word 0x42204552
  .word 0x48434e45
  .word 0x4b52414d
  .word 0x3d3d3d20
  .word 0x00000a0d
s_k1:
  .word 0x434e4542
  .word 0x414d2048
  .word 0x4c554d54
  .word 0x7832315f
  .word 0x00203231
s_k2:
  .word 0x434e4542
  .word 0x48532048
  .word 0x534c4c45
  .word 0x5f54524f
  .word 0x00203436
s_k3:
  .word 0x434e4542
  .word 0x52432048
  .word 0x5f323343
  .word 0x434d454d
  .word 0x00205950
s_k4:
  .word 0x434e4542
  .word 0x49442048
  .word 0x45525f56
  .word 0x32315f4d
  .word 0x00202038
s_tot:
  .word 0x434e4542
  .word 0x4f542048
  .word 0x204c4154
  .word 0x20202020
  .word 0x00202020
s_cyc:
  .word 0x3d637963
  .word 0x00007830
s_ins:
  .word 0x736e6920
  .word 0x0078303d
s_ok:
  .word 0x53415020
  .word 0x000a0d53
s_bad:
  .word 0x53494d20
  .word 0x4354414d
  .word 0x000a0d48
