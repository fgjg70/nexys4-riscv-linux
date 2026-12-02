CROSS ?= riscv32-unknown-linux-gnu-
CC    ?= $(CROSS)gcc
CFLAGS := -march=rv32ima_zicsr_zifencei -mabi=ilp32 -O2 -ffreestanding -fno-builtin \
          -fno-stack-protector -fno-pic -msmall-data-limit=0 -nostdlib -static \
          -Wl,--no-relax,-z,max-page-size=4096

all: nx4_term.elf

nx4_term.elf: start.S nx4_term.c nx4_kbd.h nx4_ime.h ascii_font8x16.h ui_glyphs8x16.h zh_font16.h zh_pinyin.h linux.ld
	$(CC) $(CFLAGS) -T linux.ld start.S nx4_term.c -o $@
	$(CROSS)size $@

test:
	python3 test_nx4_term.py

clean:
	rm -f nx4_term.elf
