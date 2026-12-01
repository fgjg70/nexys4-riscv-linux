# 2026-12-01 source synchronization

This directory contains the local Nexys integration source updates, including
legacy RVComp camera/GPU/gesture/keyboard experiments, the terminal erase fix,
upstream build and UART boot helpers, and CPU boot diagnostics. Generated Vivado
projects, toolchains, binary images, and machine backups are kept locally.

The scripts preserve the original workspace layout: `nexys4-riscv-linux/` was a
separate checkout beside these integration scripts. For that layout, clone the
required revision there; the historical build wrapper intentionally requires
90f62b5 and accepts only its documented one-line redirect fix. For current
repository builds use the root README and `fpga/nexys4_ddr/build_project.tcl`.
Do not treat historical timing or hardware records as validation of newer RTL.

The CPU fix in the root `rtl/cpu/rv32_cpu.v` gates branch redirects with
`id_ex_valid`. The predicted-call refill reproducer fails on the original
90f62b5 CPU and passes with that fix. Archived regression results are 15/15
for each division mode. Original records and reproduction sources are in
`hardware_90f62b5/`. The latest recorded board result reached OpenSBI but did
not confirm a Linux banner or shell; see `bootfix/linux619_boot_summary.json`.

## Validation after incorporating upstream ac77f6c

- Vivado xsim strict regression: radix-2 15/15 PASS; DIV_RADIX4 15/15 PASS.
- Predicted-call instruction-cache refill reproducer: 1/1 PASS with DIV_RADIX4.
- Terminal erase/redraw production-code regression: PASS.
- Syntax parsing for all 26 synchronized Python files: PASS.
- FPGA implementation and board/Linux shell validation were not rerun for
  this combined revision; historical records above retain their original scope.
