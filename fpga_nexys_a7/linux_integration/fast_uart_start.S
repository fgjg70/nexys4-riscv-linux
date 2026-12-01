.section .text.start,"ax",@progbits
.globl _start
_start:
  li sp, 0x803f0000
  call main
1:
  j 1b
