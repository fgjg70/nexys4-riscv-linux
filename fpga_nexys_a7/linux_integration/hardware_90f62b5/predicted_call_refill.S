.org 0x80000000
_start:
  li s0, 0
  li s1, 0
  j callsite
.org 0x80000040
callee:
  addi s0, s0, 1
  ret
.org 0x80001000
callsite:
  jal ra, callee
after_call:
  bnez s1, check
  li s1, 1
  j evict_first
check:
  li t0, 2
  bne s0, t0, fail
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
.org 0x80003000
evict_first:
  nop
  nop
  nop
  nop
  j evict_second
.org 0x80005000
evict_second:
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  j callsite
