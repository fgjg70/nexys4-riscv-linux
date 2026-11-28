# Nexys 4 DDR RV32IMA-Sv32 Verilator 高速仿真平台

本目录提供面向 `rtl/soc/rv32_soc.v` 的 **Verilator 纯 Verilog-2005** C++17 高速交互式仿真平台，可在烧录 FPGA 前直接在 Linux / WSL2 上数秒内跑通 **BootROM -> OpenSBI -> Sv32 Linux Shell -> `/dev/mmcblk0` ext4 读写** 全链路。

## 核心能力
- **100% 纯 Verilog-2005 编译**：`Makefile` 强制使用 `--language 1364-2005`，无任何 SystemVerilog 标志。
- **128 MB 统一 DDR2 模型**：与 Nexys 4 DDR 实板内存窗口 (`0x8000_0000 .. 0x87FF_FFFF`) 完全一致，并支持 `--ram-bin` / `--dtb` 预加载直启。
- **主机文件直通 SPI Mode 0 SDHC 卡模型**：完整实现 `CMD0/8/9/10/12/13/16/17/18/24/25/55/58/59`、`ACMD41/51`、动态 CSD v2.0 容量计算与标准 CRC7/CRC16-CCITT；直接读写主机上的 `sd_linux.img`，完美兼容主线 Linux `spi-sifive` + `mmc_spi` 驱动。
- **交互式 NS16550A 终端**：`Ctrl-C` 透传给客体 Linux Shell，按 **`Ctrl-A` 再按 `x`** 退出仿真器。

## 快速上手（Linux / WSL2）

```bash
# 1) 安装 Verilator 与 C++17 编译器
sudo apt update && sudo apt install -y verilator g++ make

# 2) 编译纯 Verilog 高速仿真器
make -C sim/verilator

# 3) 挂载 sd_linux.img 交互式启动 BootROM -> OpenSBI -> Linux -> /dev/mmcblk0
make -C sim/verilator run SD=/path/to/sd_linux.img

# 4) 或者免 SD 卡预加载 fw_payload.bin 直接从 DDR2 0x8000_0000 启动 (需按 'j' 或使用默认跳转 ROM)
./sim/verilator/obj_dir/Vrv32_soc \
  --ram-bin /path/to/fw_payload.bin \
  --sd /path/to/sd_linux.img
```

## 常用命令行选项

| 选项 | 说明 | 默认值 |
|---|---|---|
| `--rom <hex>` | 16 KB BootROM 镜像 | `../../sw/bootrom_linux/bootrom_linux.hex` |
| `--sd <img_file>` | 挂载主机 SDHC 镜像（可读写 ext4 / swap） | 未插卡 |
| `--sd-ro` | 以只读方式挂载 SDHC 镜像 | 关闭（读写） |
| `--ram-bin <bin>` | 直接预加载二进制到 DDR2 | 无 |
| `--ram-addr <hex>` | `--ram-bin` 加载物理地址 | `0x80000000` |
| `--dtb <dtb>` | 直接预加载独立设备树到 DDR2 | 无 |
| `--dtb-addr <hex>` | `--dtb` 加载物理地址 | `0x87000000` |
| `--ram-mb <N>` | 仿真 DDR2 大小 (MiB) | `128` |
| `--ram-lat <N>` | DDR2 响应延迟（周期） | `1` |
| `--baud <hz>` | 主机输入串口波特率（匹配 Linux 115200） | `115200` |
| `--max-cycles <N>` | 最大仿真周期（0 为不限） | `0` |
| `--tohost <hex>` | 裸机测试 `tohost` 退出监听地址 | 关闭 |
| `--fb-dump <ppm>` | 退出时导出 640×480 RGB565 VGA 显存 (`vga_fb_base`) 为 PPM 截图 | 关闭 |
| `--no-tty` | 关闭原始终端模式（用于 CI 自动化） | 关闭 |
