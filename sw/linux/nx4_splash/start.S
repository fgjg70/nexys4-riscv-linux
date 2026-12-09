.section .text.entry,"ax",@progbits
.globl _start
_start:
    /* Blank VGA immediately on cycle 1 to avoid showing uninitialized DDR2 snow */
    li   t0, 0x10002000
    sw   zero, 0(t0)

    li   sp, 0x84100000
    la   t0, __bss_start
    la   t1, __bss_end
1:
    bgeu t0, t1, 2f
    sw   zero, 0(t0)
    addi t0, t0, 4
    j    1b
2:
    call splash_boot_main
3:
    j    3b
