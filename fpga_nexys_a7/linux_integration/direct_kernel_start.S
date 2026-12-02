.section .text,"ax",@progbits
.globl _start
_start:
  la t0, machine_trap
  csrw mtvec, t0
  li t0, 0xb109
  csrw medeleg, t0
  li t0, 0x222
  csrw mideleg, t0
  li t0, 7
  csrw mcounteren, t0
  li t0, 0x800
  csrw mstatus, t0
  li a0, 0
  li a1, 0x82200000
  li t0, 0x80400000
  csrw mepc, t0
  mret
machine_trap:
  csrrw t0, mscratch, t0
  csrr t0, mepc
  addi t0, t0, 4
  csrw mepc, t0
  csrrw t0, mscratch, t0
  li a0, -2
  li a1, 0
  mret
