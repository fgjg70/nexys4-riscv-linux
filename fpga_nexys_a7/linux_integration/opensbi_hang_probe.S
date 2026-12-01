.section .text,"ax",@progbits
.globl _start
_start:
  mv s8, ra
  mv s9, s2
  li sp, 0x803e0000
  li s0, 0x10000000
wait_tx:
  lw t0, 20(s0)
  andi t0, t0, 0x40
  beqz t0, wait_tx
  li t0, 0x83
  sw t0, 12(s0)
  sw zero, 0(s0)
  sw zero, 4(s0)
  li t0, 3
  sw t0, 12(s0)
  la a0, message_ra
  jal ra, puts
  mv a0, s8
  jal ra, puthex
  la a0, message_cause
  jal ra, puts
  csrr a0, mcause
  jal ra, puthex
  la a0, message_epc
  jal ra, puts
  csrr a0, mepc
  jal ra, puthex
  la a0, message_tval
  jal ra, puts
  csrr a0, mtval
  jal ra, puthex
  la a0, message_base
  jal ra, puts
  li t0, 0x800410dc
  lw a0, 0(t0)
  jal ra, puthex
  la a0, message_regs
  jal ra, puts
  li s10, 40
dump_next:
  add t0, s9, s10
  lw a0, 0(t0)
  jal ra, puthex
  li a0, 32
  jal ra, putc
  addi s10, s10, 4
  li t0, 72
  blt s10, t0, dump_next
  la a0, message_end
  jal ra, puts
hang:
  lw t0, 20(s0)
  andi t0, t0, 1
  beqz t0, hang
  lw t0, 0(s0)
  li t1, 82
  bne t0, t1, hang
  csrw mie, zero
  li t0, 0x1000
  jr t0
.globl uart_entry
uart_entry:
  li t0, 0x80390000
  sw a0, 40(t0)
  sw a1, 44(t0)
  sw a2, 48(t0)
  sw a3, 52(t0)
  sw a4, 56(t0)
  sw a5, 60(t0)
  sw a6, 64(t0)
  sw a7, 68(t0)
  mv s2, t0
  j _start
.globl reg_entry
reg_entry:
  mv a0, s5
  mv a2, s9
  mv a3, s4
  mv a4, s6
  mv a5, s2
  lw a6, 0(a1)
  lw a7, 4(a1)
  j uart_entry
.globl fdt_entry
fdt_entry:
  li sp, 0x803e0000
  li s7, 0x80390000
  li a0, 0x82200000
  li a1, 0x534
  la a2, address_cells
  mv a3, s7
  li t0, 0x80014ecc
  jalr ra, t0, 0
  sw a0, 40(s7)
  lw t0, 0(s7)
  sw t0, 44(s7)
  li t0, 0
  beqz a0, no_property
  lw t0, 0(a0)
no_property:
  sw t0, 48(s7)
  li a0, 0x82200000
  li a1, 0x534
  li t0, 0x80019080
  jalr ra, t0, 0
  sw a0, 52(s7)
  li a0, 0x82200000
  li a1, 0x534
  li t0, 0x80019118
  jalr ra, t0, 0
  sw a0, 56(s7)
  sw zero, 60(s7)
  sw zero, 64(s7)
  sw zero, 68(s7)
  mv s2, s7
  j _start
.globl uart_parse_entry
uart_parse_entry:
  li sp, 0x803e0000
  li s7, 0x80390000
  li a0, 0x82200000
  li a1, 0x6d0
  addi a2, s7, 40
  li t0, 0x800179b0
  jalr ra, t0, 0
  sw a0, 64(s7)
  sw zero, 68(s7)
  mv s2, s7
  j _start
putc:
  lw t0, 20(s0)
  andi t0, t0, 0x20
  beqz t0, putc
  sw a0, 0(s0)
  ret
puts:
  mv s1, ra
  mv s2, a0
puts_next:
  lbu a0, 0(s2)
  beqz a0, puts_done
  jal ra, putc
  addi s2, s2, 1
  j puts_next
puts_done:
  jr s1
puthex:
  mv s3, ra
  mv s4, a0
  li s5, 28
hex_next:
  srl a0, s4, s5
  andi a0, a0, 15
  li t0, 10
  blt a0, t0, hex_digit
  addi a0, a0, 55
  j hex_emit
hex_digit:
  addi a0, a0, 48
hex_emit:
  jal ra, putc
  addi s5, s5, -4
  bgez s5, hex_next
  jr s3
.section .rodata
message_ra: .asciz "\r\nOPEN_SBI_HANG RA="
message_cause: .asciz " MCAUSE="
message_epc: .asciz " MEPC="
message_tval: .asciz " MTVAL="
message_base: .asciz " UART_BASE="
message_regs: .asciz "\r\nTRAP_A0_A7="
message_end: .asciz "\r\n"
address_cells: .asciz "#address-cells"
