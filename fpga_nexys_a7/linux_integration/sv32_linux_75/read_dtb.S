 .section .text
 .globl _start
_start:
 li s0, 0x10000000
 li s1, 0x82200000
 li s2, 4096
1: lbu a0, 0(s1)
2: lw t0, 20(s0)
 andi t0, t0, 32
 beqz t0, 2b
 sw a0, 0(s0)
 addi s1, s1, 1
 addi s2, s2, -1
 bnez s2, 1b
3: j 3b
