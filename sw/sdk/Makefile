# ============================================================================
# sw/sdk/Makefile — Nexys 4 DDR RV32IMA C SDK 交叉编译与例程构建脚本
# ----------------------------------------------------------------------------
# 用法 (Linux / WSL2):
#   make CROSS_COMPILE=riscv32-buildroot-linux-gnu-          # 编译 Linux 用户态程序
#   make host-check                                          # 用宿主机 gcc 检查全部 C 源码语法
# ============================================================================

CROSS_COMPILE ?= riscv32-buildroot-linux-gnu-
CC            := $(CROSS_COMPILE)gcc
CFLAGS        := -O2 -Wall -Wextra -static -march=rv32ima_zicsr_zifencei -mabi=ilp32 -I.

TARGETS := nx4_board_demo examples/hello examples/vga_mandelbrot examples/gpio_probe

.PHONY: all host-check clean

all: $(TARGETS)

nx4_board_demo: nx4_board_demo.c nx4_soc.h
	$(CC) $(CFLAGS) -o $@ $<

examples/%: examples/%.c
	$(CC) $(CFLAGS) -o $@ $<

host-check:
	gcc -O2 -Wall -Wextra -I. -fsyntax-only nx4_board_demo.c
	gcc -O2 -Wall -Wextra -fsyntax-only examples/hello.c
	gcc -O2 -Wall -Wextra -fsyntax-only examples/vga_mandelbrot.c
	gcc -O2 -Wall -Wextra -fsyntax-only examples/gpio_probe.c

clean:
	rm -f $(TARGETS)
