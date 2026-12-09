OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS {
  . = 0x00010080;
  .text : { *(.text.vec) *(.text*) }
  .rodata : { *(.rodata*) }
  .data : { *(.data*) *(.sdata*) }
  .bss : { *(.bss*) *(.sbss*) *(COMMON) }
}
