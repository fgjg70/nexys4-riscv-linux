# 原 Linux 6.19.5 的 SD 自动启动

## 原因和改动

板载 Flash 已保存 80 MHz FPGA 配置。此前 Linux 和屏幕终端通过电脑串口加载到 DDR，断电后这些运行副本消失。原 SD 卡直接存放旧固件和 Linux，新 BootROM 需要的 NX4L 引导头不存在，因此停留在彩条并等待串口数据。

本次为同一个原 Linux Image 增加匹配新 BootROM 的 SD 布局，并通过外部 initramfs 加载终端及启动脚本。Linux 内置 BusyBox 和根文件系统继续使用，内核不重新编译。

- Linux Image：16,035,120 字节，SHA256 `d5800f5b95c766c811f6bf6f2e5888c79bb92b8cae9f4bdbf9d2feb61c0c18a2`；已逐字节核对 SD 卡原偏移 `0x400000` 处的完整镜像。
- FPGA 位流：沿用已固化的 80 MHz 验证版，SHA256 `0155edc08ad7739c47b5e0569d29bf4dc7ed931d798992d45dd16c990bbfb642`。
- OpenSBI：官方 1.5.1；终端仍为已修正 Backspace 的 `rvui_upstream.elf`。
- SD 镜像：26 MiB，SHA256 `ef38786be4f4503969fb6621a6c998fa8b761cdfcfbf09a27e41b0c5d0b13c0e`。

上电流程：Flash 加载 FPGA → BootROM 读取 SD 的 NX4L 头 → 加载 OpenSBI、原 Linux、终端附加包和设备树 → 自动启动 VGA/键盘终端。

## 备份和写入范围

本机已只读备份 SD 前 64 MiB：`hardware_4cff6a5/sd_autoboot_20261202/sd_first_64mib.bin`，SHA256 `a89118ff9fd3f4c5147c19313114dc7ea95282ae7f4898be57f05cc62c87dd0e`。
此备份覆盖全部计划写入范围；完整原始启动内容保留在本机，不上传 Git。新镜像仅覆盖前 26 MiB，后续卡数据保留。

`write_autoboot_sd.ps1` 是针对本次已识别卡的受限写入脚本，检查磁盘类型、容量、读卡器编号、原启动区哈希、镜像哈希，以及内存试启动的终端和 VGA 验收结果。默认只检查；显式 `-Write` 才会锁定对应卷、写入和回读，并核对 26～64 MiB 保持不变。它会拒绝其他卡或已被修改的卡。

## 生成镜像

在 `fpga_nexys_a7` 目录执行：

```powershell
python -m pip install -r linux_integration/requirements.txt
python linux_integration/prepare_sd_autoboot.py --output-dir build/sd_autoboot
```

使用原 Linux、官方 OpenSBI、终端 ELF，以及已归档的 80 MHz 设备树。默认生成 `sd_linux_autoboot.img`、外部 `terminal_initramfs.cpio`、设备树和校验摘要。输出到普通文件，不打开物理磁盘。
本次从仓库设备树重新生成的镜像与试启动镜像逐字节一致。

## 实板验证

先在内存中验证附加包能自动启动终端：

```powershell
python linux_integration/boot_existing_linux619.py --resume-memory --build-record build/upstream_4cff6a5_vgapipeline_80mhz/build_record.json --autostart-dir build/sd_autoboot --output-dir linux_integration/hardware_4cff6a5/sd_autoboot_20261202/uart_trial
python linux_integration/verify_running_linux.py --output-dir linux_integration/hardware_4cff6a5/sd_autoboot_20261202/uart_trial
```

该步骤保留原独立 checkout 布局要求。确认试启动通过后，写入并核对 SD，插回板卡，再记录真实断电启动：

```powershell
python linux_integration/capture_sd_autoboot.py --output-dir linux_integration/hardware_4cff6a5/sd_autoboot_20261202/cold_boot
```

此记录工具仅监听 BootROM、OpenSBI、Linux 和终端启动消息，并执行一条 shell 检查命令；不会通过 JTAG 重新编程 FPGA，也不会通过串口上传 Linux 或终端。实际断电启动和画面确认完成前，不能将 SD 自动启动标记为验收通过。

## 本次进展

内存试启动已通过：原 Linux 从外部 initramfs 执行启动脚本，自动打印 `NX4_AUTOSTART_LINUX_TERMINAL`，串口 shell 正常。VGA 状态采样 `56700001`、`56E50001`、`575C0001`、`57D20001`、`584A0001` 均无新增欠载，终端及其交互 shell 存活。
SD 前 26 MiB 已写入并完成回读哈希核对，26～64 MiB 与备份一致；没有修改 FPGA Flash 或重新编译 Linux。
用户将卡插回开发板并关闭、打开电源后，日志依次出现 `Header NX4L OK`、跳转 OpenSBI、Linux 6.19.5、`NX4_AUTOSTART_LINUX_TERMINAL` 和独立输出行 `NX4_COLD_BOOT_SHELL_CONFIRMED`。本次没有 JTAG 编程或串口上传系统。
冷启动后的五次 VGA 状态采样为 `1B8F0001`、`1C060001`、`1C7C0001`、`1CF30001`、`1D690001`，无新增欠载；Linux、终端及交互 shell 正常。用户确认“终端自动出现，画面稳定，删除正常”。自动启动、显示和键盘验收通过。
本次证据保存在 `hardware_4cff6a5/sd_autoboot_20261202/`：`backup_summary.json`、`write_summary.json`、`uart_trial/` 和 `cold_boot/`。

现在保持 SD 卡插在开发板上即可断电后自动启动，不再需要电脑上传 Linux 或终端。刚上电时仍会短暂显示自检彩条，SD 加载和 Linux 启动完成后切换到终端。Windows 不识别该启动分区，提示格式化时请取消。
