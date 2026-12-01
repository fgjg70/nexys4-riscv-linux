.section .text
.globl _start
_start:
 li s0, 0x10000000
 li s1, 0x80000000
 li s2, 266176
 jal ra, checksum
 li a0, 77
 jal ra, putc
 jal ra, send_sum
 li s1, 0x82200000
 li s2, 1691
 jal ra, checksum
 li a0, 68
 jal ra, putc
 jal ra, send_sum
 li a0, 0
 li a1, 0x82200000
 fence.i
 li t0, 0x80000000
 jr t0
checksum:
 li s3, 0
1: lbu t1, 0(s1)
 add s3, s3, t1
 addi s1, s1, 1
 addi s2, s2, -1
 bnez s2, 1b
 ret
send_sum:
 mv s4, ra
 li s5, 4
2: andi a0, s3, 255
 jal ra, putc
 srli s3, s3, 8
 addi s5, s5, -1
 bnez s5, 2b
 jr s4
putc:
 lw t0, 20(s0)
 andi t0, t0, 32
 beqz t0, putc
 sw a0, 0(s0)
 ret
