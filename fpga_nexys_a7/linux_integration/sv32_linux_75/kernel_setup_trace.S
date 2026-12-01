.macro emit byte
1: lw t6, 20(t5)
 andi t6, t6, 32
 beqz t6, 1b
 sw \byte, 0(t5)
.endm
 .section .text
 .globl enter_setup, after_align, after_probe
enter_setup:
 addi sp, sp, -48
 li t5, 0x10000000
 li t3, 68
 emit t3
 emit sp
 srli t3, sp, 8
 emit t3
 srli t3, sp, 16
 emit t3
 srli t3, sp, 24
 emit t3
 emit ra
 srli t3, ra, 8
 emit t3
 srli t3, ra, 16
 emit t3
 srli t3, ra, 24
 emit t3
 li t5, 0x807d3238
 jr t5
after_align:
 mv s2, a0
 li t5, 0x10000000
 li t6, 69
 sw t6, 0(t5)
 li t5, 0x807d32b0
 jr t5
after_probe:
 li a5, 0x807d32b4
 li t5, 0x10000000
 li t6, 71
 sw t6, 0(t5)
 li t5, 0x807d32b8
 jr t5
 .globl enter_map, map_return, after_map1, after_map2
enter_map:
 addi sp, sp, -32
 li t5, 0x10000000
 li t3, 72
 emit t3
 emit sp
 srli t3, sp, 8
 emit t3
 srli t3, sp, 16
 emit t3
 srli t3, sp, 24
 emit t3
 emit ra
 srli t3, ra, 8
 emit t3
 srli t3, ra, 16
 emit t3
 srli t3, ra, 24
 emit t3
 li t5, 0x807d311c
 jr t5
map_return:
 lw ra, 28(sp)
 li t5, 0x10000000
 li t6, 73
 sw t6, 0(t5)
 li t5, 0x807d3170
 jr t5
after_map1:
 lw a1, 0(s1)
 li t5, 0x10000000
 li t6, 74
 sw t6, 0(t5)
 li t5, 0x807d32f8
 jr t5
after_map2:
 lw a1, 0(s1)
 li t5, 0x10000000
 li t6, 75
 sw t6, 0(t5)
 li t5, 0x807d3314
 jr t5
 .globl trace_map_ret, trace_setup_ret
trace_map_ret:
 li t5, 0x10000000
 li t3, 82
 emit t3
 emit ra
 srli t3, ra, 8
 emit t3
 srli t3, ra, 16
 emit t3
 srli t3, ra, 24
 emit t3
 li t4, 0x8129bf6c
 lw t4, 0(t4)
 emit t4
 emit sp
 srli t3, sp, 8
 emit t3
 srli t3, sp, 16
 emit t3
 srli t3, sp, 24
 emit t3
 srli t3, t4, 8
 emit t3
 srli t3, t4, 16
 emit t3
 srli t3, t4, 24
 emit t3
 ret
trace_setup_ret:
 li t5, 0x10000000
 li t3, 88
 emit t3
 emit ra
 srli t3, ra, 8
 emit t3
 srli t3, ra, 16
 emit t3
 srli t3, ra, 24
 emit t3
 lw t4, -4(sp)
 emit t4
 emit sp
 srli t3, sp, 8
 emit t3
 srli t3, sp, 16
 emit t3
 srli t3, sp, 24
 emit t3
 srli t3, t4, 8
 emit t3
 srli t3, t4, 16
 emit t3
 srli t3, t4, 24
 emit t3
 ret
 .globl trace_storeptr, trace_alloc1, trace_alloc2
trace_storeptr:
 addi a4, zero, 1
 li t5, 0x10000000
 li t6, 80
 sw t6, 0(t5)
 li t4, 0x807f6000
 lw t3, 0(t4)
 lw t4, 4(t4)
 sw t3, 0(t5)
 srli t6, t3, 8
 sw t6, 0(t5)
 srli t6, t3, 16
 sw t6, 0(t5)
 srli t6, t3, 24
 sw t6, 0(t5)
 sw t4, 0(t5)
 srli t6, t4, 8
 sw t6, 0(t5)
 srli t6, t4, 16
 sw t6, 0(t5)
 srli t6, t4, 24
 sw t6, 0(t5)
 li t5, 0x807d32d8
 jr t5
trace_alloc1:
 li t5, 0x10000000
 li t6, 78
 sw t6, 0(t5)
 sw a5, 0(t5)
 srli t6, a5, 8
 sw t6, 0(t5)
 srli t6, a5, 16
 sw t6, 0(t5)
 srli t6, a5, 24
 sw t6, 0(t5)
 jalr ra, a5
 li t5, 0x807d31bc
 jr t5
trace_alloc2:
 li t5, 0x10000000
 li t6, 79
 sw t6, 0(t5)
 sw a5, 0(t5)
 srli t6, a5, 8
 sw t6, 0(t5)
 srli t6, a5, 16
 sw t6, 0(t5)
 srli t6, a5, 24
 sw t6, 0(t5)
 jalr ra, a5
 li t5, 0x807d31d4
 jr t5

.globl after_save
 after_save:
 sw ra, 44(sp)
 li t5, 0x10000000
 li t3, 86
 emit t3
 emit ra
 srli t3, ra, 8
 emit t3
 srli t3, ra, 16
 emit t3
 srli t3, ra, 24
 emit t3
 li t5, 0x807d3244
 jr t5
 .globl start_kernel_trace, early_step_trace, after_fdt_trace, later_start_trace
start_kernel_trace:
 addi sp, sp, -64
 li t5, 0x10000000
 li t3, 107
 emit t3
 li t5, 0xc03ce454
 jr t5
early_step_trace:
 csrci sstatus, 2
 li t5, 0x10000000
 li t3, 108
 emit t3
 li t5, 0xc03ce4a0
 jr t5
after_fdt_trace:
 addi a0, s0, -52
 li t5, 0x10000000
 li t3, 110
 emit t3
 li t5, 0xc03ce4cc
 jr t5
later_start_trace:
 li s4, 0xc0f1a550
 li t5, 0x10000000
 li t3, 111
 emit t3
 li t5, 0xc03ce554
 jr t5
 .globl arch_entry_trace, arch_check_trace, arch_mid_trace, arch_next_trace
arch_entry_trace:
 addi sp, sp, -64
 li t5, 0x10000000
 li t3, 97
 emit t3
 li t5, 0xc03d218c
 jr t5
arch_check_trace:
 li t5, 0x10000000
 li t3, 98
 emit t3
 beqz a0, 1f
 li t5, 0xc03d21dc
 jr t5
1: li t5, 0xc03d2584
 jr t5
arch_mid_trace:
 li a5, 0xc03f5234
 li t5, 0x10000000
 li t3, 99
 emit t3
 li t5, 0xc03d2238
 jr t5
arch_next_trace:
 li s2, 0xc03f8264
 li t5, 0x10000000
 li t3, 100
 emit t3
 li t5, 0xc03d2268
 jr t5
 .globl dt_scan_entry, dt_verify_entry, dt_verify_after
 dt_scan_entry:
 addi sp, sp, -32
 li t5, 0x10000000
 li t3, 101
 emit t3
 li t5, 0xc03ebd6c
 jr t5
 dt_verify_entry:
 li t5, 0x10000000
 li t3, 102
 emit t3
 emit a0
 srli t3, a0, 8
 emit t3
 srli t3, a0, 16
 emit t3
 srli t3, a0, 24
 emit t3
 bnez a0, 1f
 li t5, 0xc03ebca8
 jr t5
1: li t5, 0xc03ebcc8
 jr t5
 dt_verify_after:
 lw a1, -20(s0)
 li t5, 0x10000000
 li t3, 103
 emit t3
 li t5, 0xc03ebcec
 jr t5
 .globl dt_header_ok, dt_crc_done, dt_property_done, dt_verify_done, dt_scan_done
 dt_header_ok:
 addi a0, s1, 4
 li t5, 0x10000000
 li t3, 104
 emit t3
 li t5, 0xc03ebcf4
 jr t5
 dt_crc_done:
 mv a2, a0
 li t5, 0x10000000
 li t3, 105
 emit t3
 li t5, 0xc03ebd10
 jr t5
 dt_property_done:
 li a5, 0xc0f1ad20
 li t5, 0x10000000
 li t3, 106
 emit t3
 li t5, 0xc03ebd24
 jr t5
 dt_verify_done:
 li a0, 1
 li t5, 0x10000000
 li t3, 113
 emit t3
 li t5, 0xc03ebd30
 jr t5
 dt_scan_done:
 li t5, 0x10000000
 li t3, 114
 emit t3
 beqz a0, 1f
 li t5, 0xc03ebd80
 jr t5
1: li t5, 0xc03ebd8c
 jr t5
 .globl chosen_entry, chosen_call1, chosen_call2, chosen_call3, chosen_done, dt_return
 chosen_entry:
 addi sp, sp, -16
 li t5, 0x10000000
 li t3, 117
 emit t3
 li t5, 0xc03ebd38
 jr t5
 chosen_call1:
 li t5, 0x10000000
 li t3, 118
 emit t3
 li ra, 0xc03ebd50
 li t5, 0xc03eb71c
 jr t5
 chosen_call2:
 li t5, 0x10000000
 li t3, 119
 emit t3
 li ra, 0xc03ebd54
 li t5, 0xc03ebab4
 jr t5
 chosen_call3:
 li t5, 0x10000000
 li t3, 120
 emit t3
 li ra, 0xc03ebd58
 li t5, 0xc03eb62c
 jr t5
 chosen_done:
 lw ra, 12(sp)
 li t5, 0x10000000
 li t3, 121
 emit t3
 li t5, 0xc03ebd5c
 jr t5
 dt_return:
 lw a0, -20(s0)
 li t5, 0x10000000
 li t3, 122
 emit t3
 li t5, 0xc03ebd8c
 jr t5
 .globl memory_scan_entry, memory_first_node, memory_next_node
 memory_scan_entry:
 addi sp, sp, -80
 li t5, 0x10000000
 li t3, 49
 emit t3
 li t5, 0xc03ebab8
 jr t5
 memory_first_node:
 mv s1, a0
 li t5, 0x10000000
 li t3, 50
 emit t3
 emit a0
 srli t3, a0, 8
 emit t3
 srli t3, a0, 16
 emit t3
 srli t3, a0, 24
 emit t3
 li t5, 0xc03ebb10
 jr t5
 memory_next_node:
 mv s1, a0
 li t5, 0x10000000
 li t3, 51
 emit t3
 emit a0
 srli t3, a0, 8
 emit t3
 srli t3, a0, 16
 emit t3
 srli t3, a0, 24
 emit t3
 li t5, 0xc03ebbd8
 jr t5
 .macro emit_word reg
 emit \reg
 srli t3, \reg, 8
 emit t3
 srli t3, \reg, 16
 emit t3
 srli t3, \reg, 24
 emit t3
 .endm
 .globl memory_reg_parse
 memory_reg_parse:
 addi sp, sp, -32
 li t5, 0x10000000
 li t3, 66
 emit t3
 emit_word a0
 emit_word a1
 emit_word a2
 emit_word a3
 emit_word s1
 emit_word s2
 emit_word s3
 emit_word s10
 li t4, 0xc03f9254
 lw t2, 0(t4)
 lw t4, 4(t4)
 emit_word t2
 emit_word t4
 li t5, 0xc03eb51c
 jr t5

.globl memory_prop_branch
memory_prop_branch:
 li t5, 0x10000000
 li t3, 67
 emit t3
 emit_word a0
 beqz a0, 1f
 li t5, 0xc03ebb48
 jr t5
1: li t5, 0xc03ebbc8
 jr t5
