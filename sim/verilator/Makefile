# ============================================================================
# sim/verilator/Makefile — Nexys 4 DDR RV32IMA-Sv32 Linux 纯 Verilog 高速仿真
# ----------------------------------------------------------------------------
# 严格遵守 100% 纯 Verilog-2005 (--language 1364-2005, 禁止 -sv/--sv 标志)。
# 适用于 Linux / WSL2 (Ubuntu 22.04/24.04: sudo apt install verilator g++ make)。
# ============================================================================

ROOT       := ../..
OBJ_DIR    := obj_dir
BIN        := $(OBJ_DIR)/Vrv32_soc
VERILATOR  ?= verilator

# 可覆盖参数 (默认 100 MHz 时钟, 1 MHz CLINT 时基, 仿真加速初始 SPI/UART 分频)
CLK_HZ          ?= 100000000
BAUD_HZ         ?= 115200
CLINT_TICK_DIV  ?= 100
SPI_DEFAULT_DIV ?= 2
SCCB_HZ         ?= 1000000
RADIX4          ?= 1
ROM             ?= $(ROOT)/sw/bootrom_linux/bootrom_linux.hex
SD              ?=
EXTRA_ARGS      ?=

RADIX4_FLAG     := $(if $(filter 1,$(RADIX4)),-DDIV_RADIX4,)

RTL_SRCS := \
	$(ROOT)/rtl/cpu/alu.v \
	$(ROOT)/rtl/cpu/branch_unit.v \
	$(ROOT)/rtl/cpu/imm_gen.v \
	$(ROOT)/rtl/cpu/regfile.v \
	$(ROOT)/rtl/cpu/pc.v \
	$(ROOT)/rtl/cpu/imem.v \
	$(ROOT)/rtl/cpu/dmem.v \
	$(ROOT)/rtl/cpu/btb.v \
	$(ROOT)/rtl/cpu/bht.v \
	$(ROOT)/rtl/cpu/ras.v \
	$(ROOT)/rtl/cpu/hazard_unit.v \
	$(ROOT)/rtl/cpu/id_ex_reg.v \
	$(ROOT)/rtl/cpu/ex_mem_reg.v \
	$(ROOT)/rtl/cpu/mem_wb_reg.v \
	$(ROOT)/rtl/cpu/control_unit.v \
	$(ROOT)/rtl/cpu/load_store_unit.v \
	$(ROOT)/rtl/cpu/muldiv.v \
	$(ROOT)/rtl/cpu/csr_file.v \
	$(ROOT)/rtl/cpu/rv32_cpu.v \
	$(ROOT)/rtl/cpu/core.v \
	$(ROOT)/rtl/common/async_fifo.v \
	$(ROOT)/rtl/soc/sv32_mmu.v \
	$(ROOT)/rtl/soc/icache.v \
	$(ROOT)/rtl/soc/dcache.v \
	$(ROOT)/rtl/soc/soc_bus.v \
	$(ROOT)/rtl/soc/bootrom.v \
	$(ROOT)/rtl/periph/clint.v \
	$(ROOT)/rtl/periph/plic.v \
	$(ROOT)/rtl/periph/uart_16550.v \
	$(ROOT)/rtl/periph/spi_master.v \
	$(ROOT)/rtl/periph/gpio_mmio.v \
	$(ROOT)/rtl/periph/ps2_kbd.v \
	$(ROOT)/rtl/periph/seven_seg.v \
	$(ROOT)/rtl/video/vga_ctrl.v \
	$(ROOT)/rtl/camera/ov5640_sccb.v \
	$(ROOT)/rtl/camera/ov5640_capture.v \
	$(ROOT)/rtl/soc/rv32_soc.v

VFLAGS := \
	--cc --exe --build \
	--language 1364-2005 \
	--top-module rv32_soc \
	-Mdir $(OBJ_DIR) \
	-I$(ROOT)/rtl/cpu \
	$(RADIX4_FLAG) \
	-O3 -x-assign fast -x-initial unique --noassert \
	-Wno-WIDTH -Wno-UNUSED -Wno-UNOPTFLAT -Wno-CASEINCOMPLETE -Wno-INITIALDLY \
	-GCLK_HZ=$(CLK_HZ) \
	-GBAUD_HZ=$(BAUD_HZ) \
	-GCLINT_TICK_DIV=$(CLINT_TICK_DIV) \
	-GSPI_DEFAULT_DIV=$(SPI_DEFAULT_DIV) \
	-GSCCB_HZ=$(SCCB_HZ) \
	-CFLAGS "-O3 -std=c++17"

.PHONY: all run clean

all: $(BIN)

$(BIN): tb_verilator_soc.cpp $(RTL_SRCS)
	$(VERILATOR) $(VFLAGS) $(RTL_SRCS) tb_verilator_soc.cpp

run: $(BIN)
	@if [ -n "$(SD)" ]; then \
		$(BIN) --rom "$(ROM)" --sd "$(SD)" $(EXTRA_ARGS); \
	else \
		$(BIN) --rom "$(ROM)" $(EXTRA_ARGS); \
	fi

clean:
	rm -rf $(OBJ_DIR)
