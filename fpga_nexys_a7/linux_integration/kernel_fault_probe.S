.section .text,"ax",@progbits
.globl _start
_start:
  mv s8, a0
  la s9, saved_regs
  .set register_offset, 0
  .rept 36
  lw t0, register_offset(s8)
  sw t0, register_offset(s9)
  .set register_offset, register_offset+4
  .endr
  csrr t0, scause
  sw t0, 144(s9)
  csrr t0, sepc
  sw t0, 148(s9)
  csrr t0, stval
  sw t0, 152(s9)
  csrr t0, satp
  sw t0, 156(s9)
  fence.i
  la t0, raw_entry
  li t1, 0x3fc00000
  sub t0, t0, t1
  csrw stvec, t0
  csrw satp, zero
  sfence.vma
  jr t0
raw_entry:
  li sp, 0x803e0000
  li s0, 0x10000000
  la s8, saved_regs
  la a0, message
  jal ra, puts
  lw a0, 144(s8)
  jal ra, puthex
  lw a0, 148(s8)
  jal ra, puthex
  lw a0, 152(s8)
  jal ra, puthex
  lw a0, 156(s8)
  jal ra, puthex
  mv a0, s8
  jal ra, puthex
  la a0, regs_message
  jal ra, puts
  li s9, 0
next_reg:
  add t0, s8, s9
  lw a0, 0(t0)
  jal ra, puthex
  addi s9, s9, 4
  li t0, 144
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
message: .asciz "\r\nKERNEL_FAULT CAUSE EPC TVAL SATP REGS= "
regs_message: .asciz "\r\nPT_REGS= "
end_message: .asciz "\r\nKERNEL_FAULT_END\r\n"
.balign 4
saved_regs: .zero 160
