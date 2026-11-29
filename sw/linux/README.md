# Nexys 4 DDR RV32IMA + Sv32 Linux 启动指南

本目录提供面向 `rv32_soc`（100 MHz RV32IMA + Zicsr + Zicntr + Zifencei + M/S/U + Sv32 MMU + 128 MB DDR2 + CLINT + PLIC Context 0/1 + NS16550A）的标准 **OpenSBI + Sv32 Linux** 启动套件。

## 1. 硬件内存与中断映射（已对齐 `nexys4_rv32_sv32.dts`）

| 区域 / 外设 | 物理基址 | 大小 | Linux 驱动 / 规格 |
|---|---|---|---|
| BootROM | `0x0000_1000` | 16 KB | `sw/bootrom_linux/bootrom_linux.hex` (microSD + UART NX4U) |
| CLINT | `0x0200_0000` | 64 KB | `sifive,clint0`, 1 MHz `timebase-frequency` (`CLINT_TICK_DIV=100`) |
| PLIC | `0x0C00_0000` | 4 MB | `sifive,plic-1.0.0`, 7 源, Context 0 (`M-mode`) + Context 1 (`S-mode`) |
| UART0 | `0x1000_0000` | 256 B | `ns16550a`, `reg-shift=2`, `reg-io-width=4`, 100 MHz, 115200 8N1, PLIC IRQ 1 |
| SPI microSD (Legacy) | `0x1000_1000` | 16 B | 板级 `SD_CD_N`/`SD_RESET` 与 `soc_test.hex`/`board_bist.hex` 兼容视图 |
| SPI microSD (Linux) | `0x1000_1100` | 256 B | 标准 **`sifive,spi0`** (8B TX/RX FIFO, Mode 0..3, PLIC IRQ 2) -> 主线 `spi-sifive` + `mmc_spi` -> **`/dev/mmcblk0`** |
| VGA 640×480 控制器 | `0x1000_2000` | 16 B | 75 MHz MIG Read DMA + 128×128-bit 行异步 FIFO，PLIC IRQ 3；BootROM 自动置 `FB_BASE=0x87F0_0000` -> Linux **`/dev/fb0`** (`simple-framebuffer` `r5g6b5` + `fbcon`) |
| OV5640 摄像头 + DMA | `0x1000_3000` | 32 B | 16-bit SCCB (`0x3C`) + `cam_pclk` → 75 MHz MIG 128-bit 双缓冲 Write DMA（`0x87E0_0000` / `0x87F0_0000`，支持单帧 `ONESHOT` 拍照与零 CPU 实时预览），PLIC IRQ 4 |
| Board GPIO + 7-Seg | `0x1000_4000` | 20 B | 标准 **`brcm,bcm6345-gpio`** (`native-endian`, 29-bit：`0..15`=`LED[15:0]`，`16..23`=`SW[7:0]`，`24..28`=`{BTND,BTNR,BTNL,BTNU,BTNC}`) -> **`/dev/gpiochip0`**；`+0x0C SEG_VAL`/`+0x10 SEG_CTRL` 控制 8 位数码管（默认实时显示 `PC`） |
| USB-HID PS/2 键盘 | `0x1000_5000` | 16 B | 主线零补丁 **`altr,ps2-1.0`**（`drivers/input/serio/altera_ps2.c` + `atkbd` + `vt`/`fbcon`，PLIC IRQ 5，走板载 PIC24F USB-HID 桥接口 `PS2_CLK/DATA`）；插 VGA 显示器 + USB 键盘即变独立桌面 Linux 主机 |
| DDR2 主存 | `0x8000_0000` | 128 MB | `0x8000_0000` OpenSBI, `0x8040_0000` Linux `Image`, 顶端 `0x87E0_0000..0x87FF_FFFF`（2 MiB）为硬件非缓存 DMA/VGA 帧缓冲 |

## 2. 32 GB microSD 卡标准 MBR 分区布局

`mk_sd_image.py` 默认生成兼容标准 Linux 的 **MBR (LBA 0) + NX4L (LBA 1)** 镜像，保护分区表不被引导头覆盖：

| LBA 区间 | 用途 | Linux 设备节点 |
|---|---|---|
| `LBA 0` | 标准 512 B MBR 分区表 (`0x55AA`) | `/dev/mmcblk0` |
| `LBA 1` | 32 B `NX4L` 引导头（BootROM 自动回退读取） | — |
| `LBA 2048+` (默认 32 MiB) | Partition 1 (`0xDA`)：OpenSBI `fw_payload.bin` (+ 可选 DTB) | `/dev/mmcblk0p1` |
| 紧随其后 (默认 64 MiB，可扩容至 31 GB+) | Partition 2 (`0x83`)：持久化 `ext4` 根文件系统 / 数据盘 | `/dev/mmcblk0p2` |
| 可选 (`--swap-mb 256`) | Partition 3 (`0x82`)：Linux Swap 虚拟内存扩展 | `/dev/mmcblk0p3` |

## 3. 第一步：生成带 Linux BootROM 的 Nexys 4 DDR 比特流

```powershell
# 1) 重新汇编 16 KB Linux BootROM (零外部 GCC 依赖)
python sw/bootrom_linux/build.py

# 2) 用 Vivado 一键生成带 Linux BootROM 的比特流与 QSPI .bin
vivado -mode batch -source fpga/nexys4_ddr/build_project.tcl -tclargs C:/tmp/nx4_linux bitstream linux
```

## 4. 第二步：在 Linux / WSL2 编译 OpenSBI + Sv32 Linux + BusyBox + ext4

推荐使用支持无 FPU (`-march=rv32ima_zicsr_zifencei -mabi=ilp32`) 的工具链（如 Buildroot 或 Bootlin `riscv32-ilp32` 工具链），可选安装 `e2fsprogs` (`mke2fs`) 自动生成 `rootfs.ext4`：

```bash
export CROSS_COMPILE=riscv32-buildroot-linux-gnu-
bash sw/linux/build_linux.sh
```

脚本将生成：
- `build_linux_rv32/fw_payload.bin`：OpenSBI v1.5+（内置 `nexys4_rv32_sv32.dtb` + Linux v6.6 `Image` + `spi-sifive`/`mmc_spi`/`ext4` 驱动 + BusyBox `initramfs`）。
- `build_linux_rv32/sd_linux.img`：带标准 MBR 分区表、LBA 1 `NX4L` 引导头、Partition 2 `ext4` 与 Partition 3 `swap` 的完整 microSD 镜像。

## 5. 第三步：Verilator 高速仿真预演（推荐在烧录前跑通）

在 Linux / WSL2 上，先用 [`sim/verilator/`](../../sim/verilator/README.md) 直接挂载真实 `sd_linux.img` 交互式引导 OpenSBI + Linux Shell：

```bash
make -C sim/verilator run SD=$PWD/build_linux_rv32/sd_linux.img
```

## 6. 第四步：上板启动（32 GB microSD 或 USB-UART 二选一）

### 方式 A：32 GB microSD 卡上电自动启动（推荐）
```bash
sudo dd if=build_linux_rv32/sd_linux.img of=/dev/sdX bs=1M status=progress conv=fsync
```
插卡上电，串口工具打开 `115200 8N1`，即可看到 BootROM 经 `sifive,spi0` 8 字节 FIFO 突发加载并启动 Linux。进入 Shell 后可直接使用 32 GB 存储与 Swap：
```sh
# 1) 查看块设备与分区 (/dev/mmcblk0p1, p2, p3)
ls -l /dev/mmcblk0*
df -h /mnt/sd

# 2) 启用 microSD Swap 分区扩展 128 MB DDR2 内存
mkswap /dev/mmcblk0p3 && swapon /dev/mmcblk0p3
free -m

# 3) 测试 VGA 帧缓冲 (/dev/fb0)、USB 键盘 (/dev/tty1)、8 位数码管与 29-bit GPIO (LED/SW/5-BTN)
cat /sys/class/graphics/fb0/virtual_size        # 640,480
dd if=/dev/urandom of=/dev/fb0 bs=1280 count=480 # 满屏像素写测试
# USB 键盘接入板载 USB-HOST 口即可直接在 VGA 屏幕 (/dev/tty1) 交互输入命令，无需连接 PC/串口！
# 通过 sysfs 控制板载 LED0 或读取 5 向按键 BTNC (Pin 24, gpio0 基准号见 /sys/class/gpio/gpiochip*/base)
BASE=$(cat /sys/class/gpio/gpiochip*/base | head -n1)
echo $((BASE+0)) > /sys/class/gpio/export
echo out > /sys/class/gpio/gpio$((BASE+0))/direction
echo 1   > /sys/class/gpio/gpio$((BASE+0))/value
echo $((BASE+24)) > /sys/class/gpio/export && cat /sys/class/gpio/gpio$((BASE+24))/value  # 读取 BTNC
# 通过 devmem 接管 8 位数码管显示 0xCAFEBABE (默认硬件自动实时显示 CPU PC):
devmem 0x1000400C 32 0xCAFEBABE && devmem 0x10004010 32 0x00001001

# 4) OV5640 摄像头初始化、VGA 实时预览与拍照存 32 GB SD 卡 (已预装 /usr/bin/ov5640_demo)
ov5640_demo init                      # SCCB 探测 ChipID=0x5640 并配置 640x480 RGB565
ov5640_demo preview --double-buf      # 乒乓双缓冲 (0x87E0_0000 <-> 0x87F0_0000) VGA 实时预览
ov5640_demo snap /mnt/sd/photo.ppm    # 单帧 ONESHOT 抓拍并保存至 32 GB SD 卡 ext4 分区
ov5640_demo pattern                   # 免摄像头绘制 640x480 彩条渐变测试图

# 5) 一键运行板载 Linux 综合基准跑分与硬件交互仪表盘 (已预装 /usr/bin/nx4_bench 与 /usr/bin/nx4_board_demo)
nx4_bench                             # 实测 CPU MIPS/IPC、4 MiB DDR2 带宽、32 GB SD ext4 读写、/dev/fb0 FPS
nx4_board_demo                        # 640x480 VGA 实时仪表盘 (SW/5向按键/LED跑马灯/8位数码管帧计数, BTND 退出)

# 6) 板载自托管 C 语言本地编程与秒级编译 (已预装 shecc -> /usr/bin/cc + BusyBox vi + /root/examples/)
cc -o hello /root/examples/hello.c && ./hello               # 脱机编译运行 C 入门与素数测算
cc -o mandel /root/examples/vga_mandelbrot.c && ./mandel    # 脱机编译并在 VGA 屏幕绘制彩色分形图!
cc -o gpio_probe /root/examples/gpio_probe.c && ./gpio_probe

# 7) 如需将 32 GB 卡剩余空间全部扩容给 ext4 分区 (在主机 Linux 执行):
# sudo growpart /dev/sdX 2 && sudo e2fsck -f /dev/sdX2 && sudo resize2fs /dev/sdX2
```
若希望 Linux 直接以 `/dev/mmcblk0p2` 作为持久化根目录（不走 ram0 initramfs），只需将 `sw/linux/nexys4_rv32_sv32.dts` 中 `chosen.bootargs` 改为：
```dts
bootargs = "console=ttyS0,115200n8 earlycon=sbi root=/dev/mmcblk0p2 rw rootwait";
```

### 方式 B：免 SD 卡 USB-UART 直接下载启动
```powershell
python sw/bootrom_linux/send_uart.py COM5 build_linux_rv32/fw_payload.bin
```
