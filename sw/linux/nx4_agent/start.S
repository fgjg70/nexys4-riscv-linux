.section .text.start,"ax",@progbits
.globl _start
_start:
  lw   a0, 0(sp)
  addi a1, sp, 4
  slli t0, a0, 2
  add  a2, a1, t0
  addi a2, a2, 4
  andi sp, sp, -16
  call _nx4_rt_start
  li   a7, 93
  ecall
