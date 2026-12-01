# fpga/nexys4_ddr

Digilent Nexys 4 DDR（`xc7a100tcsg324-1`，128 MB DDR2 `MT47H64M16HR-25E`）纯 Verilog 实板工程文件：

- `top_nexys4_ddr.v`：100 MHz 全芯片顶层（集成 `clk_wiz_0`、`mig_7series_0`、`mig_ddr2_bridge`、`vga_dma`、`cam_dma`、`rv32_soc`、29-bit GPIO/LED/SW/BTN、USB-HID→PS/2 开漏三态、8 位数码管与 `ODDR` 24 MHz `CAM_XCLK`）。
- `nexys4_ddr.xdc`：135 根固定物理引脚约束（已对齐实板 `AF-OV5640-U1.0` JA+JB 线序）与四时钟域异步约束。
- `mig.prj`：Digilent 官方 DDR2 4:1 PHY MIG 7 Series 配置。
- `build_project.tcl`：一键生成工程并综合布局布线比特流与 QSPI `SPIx4` `.bin`（支持 `-tclargs linux` / `-tclargs bist`，默认启用 `DIV_RADIX4`）。
- `synth_ooc.tcl`：`rv32_soc` 100 MHz Out-of-Context 独立综合与布局布线时序签核脚本。
