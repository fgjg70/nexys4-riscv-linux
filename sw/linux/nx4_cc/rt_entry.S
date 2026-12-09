.section .text.vec,"ax",@progbits
.globl _start
_start:
  /* 0x00010080: Linux entry -> calls user main(argc, argv) via fixed word at +0x1C */
  lw    a0, 0(sp)
  addi  a1, sp, 4
  andi  sp, sp, -16
  auipc t0, 0
  lw    t0, 20(t0)       /* loads _user_main_addr at 0x000100A0 */
  jalr  ra, t0, 0
  li    a7, 93           /* SYS_exit */
  ecall
  .word 0                /* 0x000100A0 (+0x20): patched with user main() VA */

  /* 0x000100A4 (+0x24): 20 fixed-offset built-in runtime trampolines (4B each) */
  j rt_putchar           /* 0x000100A0 */
  j rt_puts              /* 0x000100A4 */
  j rt_printf            /* 0x000100A8 */
  j rt_msleep            /* 0x000100AC */
  j rt_usleep            /* 0x000100B0 */
  j rt_sleep             /* 0x000100B4 */
  j rt_led_write         /* 0x000100B8 */
  j rt_led_auto          /* 0x000100BC */
  j rt_seg_write         /* 0x000100C0 */
  j rt_seg_pc            /* 0x000100C4 */
  j rt_hw_sw             /* 0x000100C8 */
  j rt_hw_btn            /* 0x000100CC */
  j rt_fb_pixel          /* 0x000100D0 */
  j rt_fb_fill           /* 0x000100D4 */
  j rt_rdcycle           /* 0x000100D8 */
  j rt_syscall           /* 0x000100DC */
  j rt_strlen            /* 0x000100E0 */
  j rt_memcpy            /* 0x000100E4 */
  j rt_memset            /* 0x000100EC */
  j rt_exit              /* 0x000100F0 */
  j rt_fflush            /* 0x000100F4 */
  j rt_atoi              /* 0x000100F8 */
  j rt_abs               /* 0x000100FC */
