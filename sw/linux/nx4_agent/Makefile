CROSS ?= riscv32-unknown-linux-gnu-
CC    ?= $(CROSS)gcc
CFLAGS := -march=rv32ima_zicsr_zifencei -mabi=ilp32 -O2 -Wall -Wextra -static

all: nx4-agent

nx4-agent: nx4_agent.c nx4_ui.h nx4_hw.h nx4_proto.h
	$(CC) $(CFLAGS) nx4_agent.c -o $@
	$(CROSS)size $@

host: nx4_agent.c nx4_ui.h nx4_hw.h nx4_proto.h
	gcc -O2 -Wall -Wextra nx4_agent.c -o nx4-agent-host

clean:
	rm -f nx4-agent nx4-agent-host nx4-agent-host.exe
