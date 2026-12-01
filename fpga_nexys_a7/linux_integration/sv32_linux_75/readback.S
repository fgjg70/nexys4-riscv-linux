    .section .text
    .globl _start
_start:
    li s0, 0x10000000
    li s1, 0x807d3230
    li s2, 16
    li s3, 3
1:
    lbu a0, 0(s1)
2:
    lw t0, 20(s0)
    andi t0, t0, 32
    beqz t0, 2b
    sw a0, 0(s0)
    addi s1, s1, 1
    addi s2, s2, -1
    bnez s2, 1b
    addi s3, s3, -1
    beqz s3, 3f
    li s2, 16
    li t0, 0x00500000
    add s1, s1, t0
    addi s1, s1, -16
    j 1b
3:  j 3b
