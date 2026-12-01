.section .text.start
.globl _start
_start:
 li t0,0x80020c40
 li t1,0x200000ef
 sw t1,0(t0)
 li t0,0x800209e0
 sw t1,0(t0)
 li t0,0x80020c00
 li t1,0x201000ef
 sw t1,0(t0)
 li t1,0x202000ef
 sw t1,4(t0)
 li t1,0x203000ef
 sw t1,8(t0)
 li t1,0x204000ef
 sw t1,12(t0)
 li t1,0x205000ef
 sw t1,16(t0)
 li t0,0x1000
 csrw medeleg,t0
 la t0,virtual_handler
 li t1,0x44000000
 add t0,t0,t1
 csrw stvec,t0
 la t0,supervisor_entry
 csrw mepc,t0
 li t0,0x800
 csrw mstatus,t0
 mret
supervisor_entry:
 li t0,0x80080020
 sfence.vma
 csrw satp,t0
1: j 1b
virtual_handler:
 li sp,0xc403e000
 li tp,0xc403d000
 call test_fdt
 li t0,0xc403f000
 sw a0,0(t0)
 fence.i
2: j 2b
