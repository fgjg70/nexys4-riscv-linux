.section .text.start,"ax",@progbits
.globl _start
_start:
  call main
  li a7, 93
  ecall
