.org 0x80000000
_start:
  li s0, 0x80010000
  li s1, 0x12345678
  li ra, 0xdeadbeec
  j callsite
.org 0x80000040
callee:
  li t0, 0x80001010
  bne ra, t0, fail
  ret
.org 0x80001000
callsite:
  nop
  nop
  sb s1, 0(s0)
  jal ra, callee
after_call:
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
