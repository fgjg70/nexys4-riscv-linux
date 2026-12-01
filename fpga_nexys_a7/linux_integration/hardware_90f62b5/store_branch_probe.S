.org 0x80000000
_start:
  li s0, 0x80010000
  li s1, 64
  li s2, 0x13570000
next_store:
  sw s2, 0(s0)
  j after_branch
  addi s2, s2, 1
after_branch:
  lw t0, 0(s0)
  bne t0, s2, fail
  addi s0, s0, 64
  addi s2, s2, 0x101
  addi s1, s1, -1
  bnez s1, next_store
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
