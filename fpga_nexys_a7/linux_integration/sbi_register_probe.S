.section .text,"ax",@progbits
.globl _start
_start:
#ifdef PROBE_SV32
  li t0, 0x82300000
  li t1, 1024
clear_root:
  sw zero, 0(t0)
  addi t0, t0, 4
  addi t1, t1, -1
  bnez t1, clear_root
  li t0, 0x82300800
  li t1, 0x200000cf
  li t2, 32
map_ram:
  sw t1, 0(t0)
  addi t0, t0, 4
  li t3, 0x100000
  add t1, t1, t3
  addi t2, t2, -1
  bnez t2, map_ram
  li t0, 0x82300100
  li t1, 0x040000cf
  sw t1, 0(t0)
  fence.i
  li t0, 0x80082300
  csrw satp, t0
  sfence.vma
#endif
  li sp, 0x82100000
  li ra, 0x50000001
  li gp, 0x50000003
  li tp, 0x50000004
  li t1, 0x50000006
  li t2, 0x50000007
  li s0, 0x50000008
  li s1, 0x50000009
  li a2, 0x5000000c
  li a3, 0x5000000d
  li a4, 0x5000000e
  li a5, 0x5000000f
  li a6, 0x50000010
  li s2, 0x50000012
  li s3, 0x50000013
  li s4, 0x50000014
  li s5, 0x50000015
  li s6, 0x50000016
  li s7, 0x50000017
  li s8, 0x50000018
  li s9, 0x50000019
  li s10, 0x5000001a
  li s11, 0x5000001b
  li t3, 0x5000001c
  li t4, 0x5000001d
  li t5, 0x5000001e
  li t6, 0x5000001f
  li a0, 46
  li a7, 1
  ecall
  li t0, 0x82310000
  sw ra, 4(t0)
  sw sp, 8(t0)
  sw gp, 12(t0)
  sw tp, 16(t0)
  sw t1, 24(t0)
  sw t2, 28(t0)
  sw s0, 32(t0)
  sw s1, 36(t0)
  sw a0, 40(t0)
  sw a1, 44(t0)
  sw a2, 48(t0)
  sw a3, 52(t0)
  sw a4, 56(t0)
  sw a5, 60(t0)
  sw a6, 64(t0)
  sw a7, 68(t0)
  sw s2, 72(t0)
  sw s3, 76(t0)
  sw s4, 80(t0)
  sw s5, 84(t0)
  sw s6, 88(t0)
  sw s7, 92(t0)
  sw s8, 96(t0)
  sw s9, 100(t0)
  sw s10, 104(t0)
  sw s11, 108(t0)
  sw t3, 112(t0)
  sw t4, 116(t0)
  sw t5, 120(t0)
  sw t6, 124(t0)
  fence.i
  li s0, 0x10000000
  la a0, message
  jal ra, puts
  li s8, 0x82310000
  li s9, 4
next_reg:
  add t0, s8, s9
  lw a0, 0(t0)
  jal ra, puthex
  addi s9, s9, 4
  li t0, 128
  blt s9, t0, next_reg
  la a0, end_message
  jal ra, puts
hang:
  j hang
putc:
  lw t0, 20(s0)
  andi t0, t0, 32
  beqz t0, putc
  sw a0, 0(s0)
  ret
puts:
  mv s1, ra
  mv s2, a0
next_char:
  lbu a0, 0(s2)
  beqz a0, puts_done
  jal ra, putc
  addi s2, s2, 1
  j next_char
puts_done:
  jr s1
puthex:
  mv s3, ra
  mv s4, a0
  li s5, 28
next_digit:
  srl a0, s4, s5
  andi a0, a0, 15
  li t0, 10
  blt a0, t0, digit
  addi a0, a0, 55
  j emit
digit:
  addi a0, a0, 48
emit:
  jal ra, putc
  addi s5, s5, -4
  bgez s5, next_digit
  li a0, 32
  jal ra, putc
  jr s3
.section .rodata
message: .asciz "\r\nSBI_REGS_X1_X31= "
end_message: .asciz "\r\nSBI_REGS_END\r\n"
