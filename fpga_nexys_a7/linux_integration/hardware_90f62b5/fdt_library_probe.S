.section .text,"ax",@progbits
.globl _start
_start:
  li sp, 0x800f0000
  li a0, 0x800a0000
  li a1, 0x6d0
  li a2, 0x800e0000
  li t0, 0x800179b0
  jalr ra, t0, 0
  bnez a0, fail
  li t1, 0x800e0000
  lw a0, 0(t1)
  li t0, 0x10000000
  bne a0, t0, fail
  lw a0, 12(t1)
  li t0, 2
  bne a0, t0, fail
  li a0, 1
  j finish
fail:
  li a0, 2
finish:
  li t0, 0x8003f000
  sw a0, 0(t0)
  fence.i
stop:
  j stop
