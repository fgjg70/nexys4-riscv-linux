 .section .text
 .globl after_first_satp, after_second_satp, after_reloc_ret
 .macro mark c
 li t0, 0x10000000
1: lw t1, 20(t0)
 andi t1, t1, 32
 beqz t1, 1b
 li t1, \c
 sw t1, 0(t0)
 .endm
after_first_satp:
 auipc a0, 0
 li t0, -0xfdf68
 add a0, a0, t0
 mark 85
 addi t0, a0, 4
 jr t0
after_second_satp:
 sfence.vma
 mark 81
 addi t0, a0, -4
 jr t0
after_reloc_ret:
 mark 82
 ret
 .globl after_reloc_call, before_start_kernel
after_reloc_call:
 mark 86
 addi ra, a0, 168
 addi t0, a0, 8
 jr t0
before_start_kernel:
 lla t0, vm_trap
 csrw stvec, t0
 mark 90
 li t1, 0xc03ce17c
 li t0, 0xc0000180
 jr t0

.macro emit_word reg
 li t0, 0x10000000
1: lw t1, 20(t0)
 andi t1, t1, 32
 beqz t1, 1b
 sw \reg, 0(t0)
 srli t3, \reg, 8
2: lw t1, 20(t0)
 andi t1, t1, 32
 beqz t1, 2b
 sw t3, 0(t0)
 srli t3, \reg, 16
3: lw t1, 20(t0)
 andi t1, t1, 32
 beqz t1, 3b
 sw t3, 0(t0)
 srli t3, \reg, 24
4: lw t1, 20(t0)
 andi t1, t1, 32
 beqz t1, 4b
 sw t3, 0(t0)
.endm
vm_trap:
 mv s8, s0
 csrr s0, scause
 csrr s1, sepc
 csrr s2, stval
 csrr s3, satp
 mv s4, ra
 mv s5, a0
 mv s6, a1
 mv s7, a2
 mark 84
 emit_word s0
 emit_word s1
 emit_word s2
 emit_word s3
 emit_word s4
 emit_word s5
 emit_word s6
 emit_word s7
 li s9, 6
5: lw s10, -4(s8)
 lw s8, -8(s8)
 emit_word s10
 addi s9, s9, -1
 bnez s9, 5b
1: j 1b
