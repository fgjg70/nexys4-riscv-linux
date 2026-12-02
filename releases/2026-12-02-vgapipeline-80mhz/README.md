# 2026-12-02 实板验证版：VGA pipeline / 80 MHz

本目录保存已实板启动 Linux 6.19.5 的 80 MHz 版本。它对应 `4cff6a5` 加 CPU 调用退休和 VGA DMA 修复，**不等同于合入 `c3fba82` 后的主线源码**。主线额外保留了协作者的新 CPU 修复及差分测试，需要单独构建、签核和实板验证。

- `top_nexys4_ddr.bit`：已验证的 JTAG 位流；`.bin`：同版 SPIx4 配置镜像；`routed.dcp`：布局布线快照。
- `sources/`：构建记录中全部 RTL、FPGA 和 Linux BootROM 输入的原始字节快照。
- `build_record.json`、`signoff.json`、`reports/`：原始构建、时序、DRC/CDC 记录；`manifest.json`：本目录文件 SHA256。
- `regression.log`：当时两种除法模式各 15/15 通过。
- `vga_bandwidth_latency40.log` / `vga_bandwidth_latency64.log`：各三帧 640×480 逐像素测试，无错位、无欠载。
- setup +0.913 ns，hold +0.016 ns，DRC errors 0；CPU 80 MHz，CLINT timebase 800 kHz。历史记录中的本机绝对路径用于溯源。

实板记录位于 `../../fpga_nexys_a7/linux_integration/hardware_4cff6a5/vgapipeline_sbi151/`：官方 OpenSBI 1.5.1 启动原 Linux 6.19.5，串口 shell、屏幕终端进程及连续五次 VGA 无新增欠载检查通过。实际屏幕画面稳定性仍待用户确认。此次验收通过 JTAG SRAM 和 DDR 完成，未写 SD 或 Flash。

## 重建历史版本

从仓库根目录运行（Python 3 + Vivado 2018.3，Windows）：

```powershell
python releases/2026-12-02-vgapipeline-80mhz/rebuild.py --output-dir C:/tmp/nx4_release80 --prepare-only
python releases/2026-12-02-vgapipeline-80mhz/rebuild.py --output-dir C:/tmp/nx4_release80
```

可用 `--vivado` 指定 Vivado。脚本先验证归档哈希，再从 `sources/` 生成 80 MHz 工程，完成精确时钟修正和时序/DRC 签核。`--prepare-only` 只检查归档和生成构建脚本。本次同步仅验证了此准备步骤，未重新进行完整布局布线；重新构建的位流不保证字节相同。

主线源码构建按根 README 执行。`fpga_nexys_a7/linux_integration/` 中原有脚本保留历史独立 checkout 布局及固定版本检查；重建本归档优先使用上述入口。

原始 Linux 镜像、官方 OpenSBI 固件和高速串口辅助程序已同步到 `../../fpga_nexys_a7/linux_integration/` 中与原脚本一致的位置。串口工具 Python 依赖见该目录的 `requirements.txt`。原串口脚本默认 COM20，使用前按本机端口调整；传输到 DDR 的原始镜像哈希见实板输入记录。
