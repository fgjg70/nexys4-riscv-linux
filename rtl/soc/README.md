# rtl/soc

100 MHz 纯 Verilog-2001 Linux-Ready SoC 互联、存储与 MMU 子系统：

- `rv32_soc.v`：SoC 顶层（集成 `rv32_cpu`、`sv32_mmu`、`icache`、`dcache`、`soc_bus`、`bootrom` 与全部板级外设）。
- `sv32_mmu.v`：RISC-V Sv32 MMU（双侧 1 项微 TLB + 8 项全相联主 TLB，4 KB/4 MB 巨页 + D-Cache 脏行一致性硬件 PTW + 非叶 PTE 保留位校验）。
- `icache.v` / `dcache.v`：8 KB 2 路物理标签 VIPT 缓存（`dcache` 含 256 B 0 拍直写 L0D 与顶端 2 MiB DMA 非缓存窗口）。
- `soc_bus.v`：统一地址译码与主存/MMIO 仲裁总线。
- `bootrom.v`：16 KB 片上同步 BRAM 引导 ROM（默认映射 `0x0000_1000`）。
- `mig_ddr2_bridge.v`：100 MHz SoC ↔ 75 MHz MIG 128-bit 双异步 FIFO 桥（支持 Posted Write、128-bit 读行缓冲与 CPU/VGA/Camera 3 路仲裁）。
