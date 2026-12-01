  .section .text
  .globl trace_entry, trace_after_bss, trace_before_vm
  .equ kernel_start, 0x804000d4
  .equ kernel_after_bss, 0x8040011c
  .equ kernel_before_vm, 0x80400148
trace_entry:
  li t5, 0x10000000
  li t6, 83
  sw t6, 0(t5)
  li t5, 0x804000d4
  jr t5
trace_after_bss:
  li t5, 0x10000000
  li t6, 66
  sw t6, 0(t5)
  li a2, 0x8131a118
  li t5, 0x8040011c
  jr t5
trace_before_vm:
  li t5, 0x803ff100
  csrw stvec, t5
  li t5, 0x10000000
  li t6, 67
  sw t6, 0(t5)
  li t5, 0x80400148
  jr t5
  .org 0x100
trap_entry:
  csrr s0, scause
  csrr s1, sepc
  csrr s2, stval
  mv s6, ra
  mv s7, a5
  li t0, 0x807f6000
  lw s8, 0(t0)
  lw s9, 4(t0)
  li t5, 0x10000000
  li a0, 84
  call putc
  mv a0, s0
  call print_hex
  mv a0, s1
  call print_hex
  mv a0, s2
  call print_hex
  mv a0, s6
  call print_hex
  mv a0, s7
  call print_hex
  mv a0, s8
  call print_hex
  mv a0, s9
  call print_hex
1: j 1b
print_hex:
  mv s3, ra
  mv s4, a0
  li s5, 28
2:
  srl a0, s4, s5
  andi a0, a0, 15
  li t0, 10
  bltu a0, t0, 3f
  addi a0, a0, 55
  j 4f
3: addi a0, a0, 48
4: call putc
  addi s5, s5, -4
  bgez s5, 2b
  jr s3
putc:
  lw t0, 20(t5)
  andi t0, t0, 32
  beqz t0, putc
  sw a0, 0(t5)
  ret
 .org 0x300
 .globl after_vm_setup, before_relocation, before_satp
 after_vm_setup:
 li a0, 0x807f7150
 li t5, 0x10000000
 li t6, 76
 sw t6, 0(t5)
 li t5, 0x80400154
 jr t5
 before_relocation:
 li ra, 0x8040015c
 li t5, 0x10000000
 li t6, 77
 sw t6, 0(t5)
 li t5, 0x80400040
 jr t5
 .macro dbg_byte reg
1: lw t6, 20(t0)
 andi t6, t6, 32
 beqz t6, 1b
 sw \reg, 0(t0)
 .endm
 .macro dbg_word reg
 dbg_byte \reg
 srli t5, \reg, 8
 dbg_byte t5
 srli t5, \reg, 16
 dbg_byte t5
 srli t5, \reg, 24
 dbg_byte t5
 .endm
 before_satp:
 sfence.vma
 slli t1, a0, 12
 li t2, 2052
 add t2, t2, t1
 lw t2, 0(t2)
 li t3, 3072
 add t3, t3, t1
 lw t3, 0(t3)
 csrr t4, stvec
 li t0, 0x10000000
 li t5, 78
 dbg_byte t5
 dbg_word a0
 dbg_word a2
 dbg_word t4
 dbg_word t2
 dbg_word t3
 # Temporarily map UART in both page tables for post-switch diagnostics.
 slli t1, a0, 12
 addi t1, t1, 256
 li t2, 0x040000c7
 sw t2, 0(t1)
 slli t1, a2, 12
 addi t1, t1, 256
 sw t2, 0(t1)
 sfence.vma
 li t5, 0x80400094
 jr t5
