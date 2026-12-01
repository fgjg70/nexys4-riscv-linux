# CPU 切回与烧录验证说明

## 版本与新增文件

2026-12-01 检查 GitHub 远端：`fgjg70/FPGA` 的 `main` 仍为 `fc7006c`（2026-11-04），新的 Nexys Linux 工作位于 `fgjg70/nexys4-riscv-linux`。
本地 `nexys4-riscv-linux/` 已由 `8557b7a` 快进到远端 `main` 的 `90f62b5efbf08234e642e95a4f8d69dfbe8b3b62`（作者李昊洋，2026-11-29 11:50:36 +08:00）。

| 提交 | 新增内容 |
| --- | --- |
| `33507fc` | microSD SPI FIFO、MBR/ext4 镜像打包、Verilator 仿真入口 |
| `cf0788b` | VGA DDR2 读 DMA、Linux 帧缓冲和 GPIO |
| `4549dcc` | OV5640 双缓冲写 DMA、Linux 摄像头程序 |
| `ec992e0` | CPU/内存/SD/VGA 基准测试与位流构建更新 |
| `d37e503` | CPU/SoC 第六轮时序优化、ibus_hold 解耦、默认 DIV_RADIX4 |
| `820a123` | USB-HID/PS2 键盘、8 位数码管、5 向按键 |
| `90f62b5` | C 硬件 SDK、板载 shecc 编译器和示例 |

本次采用整套上游 CPU/Cache/MMU/SoC/DDR2/外设/BootROM/设备树，保持接口和地址映射一致。
当前入口为 `build_upstream.ps1`，顶层为 `top_nexys4_ddr`，CPU 为 `nexys4-riscv-linux/rtl/cpu/rv32_cpu.v`：单发射 RV32IMA、M/S/U、Sv32、100 MHz，MIG 用户时钟 75 MHz，默认 `DIV_RADIX4`。
原 RVComp 摄像头/手势工程和原裸机视觉工程保留在原目录，其应用需要后续按新 SoC 接口移植。

## 备份与恢复

切换前的本地修改/新增文件已逐个复制到 `backups/before_upstream_90f62b5_20261201/files/`。
`backup.json` 记录文件列表、旧 HEAD 和 stash ID；`local_changes.patch` 保存 tracked 文件补丁。
另有同内容 Git stash，说明为 `Before switching to fgjg70 upstream 90f62b5 on 2026-12-01`。
旧 CPU 中的本地流水线修改也在备份中，没有叠加到新的上游核。

恢复旧实验时，在独立目录检出 `8557b7a`，再应用补丁并复制 `files/` 中的文件。
不要在新核目录直接 `git stash pop`，旧 SoC/CPU 接口修改会与新版本混合。

## 上游完整指导入口

- [工程总览与构建](nexys4-riscv-linux/README.md)
- [Linux 构建、SD/UART 引导与外设验收](nexys4-riscv-linux/sw/linux/README.md)
- [架构与引脚](nexys4-riscv-linux/docs/ARCHITECTURE.md)
- [优化与上游时序记录](nexys4-riscv-linux/docs/AUDIT_OPTIMIZATION.md)
- [CPU、DDR、SD、VGA 基准测试](nexys4-riscv-linux/sw/bench/README.md)
- [板级 SDK、脱机 C 编程与示例](nexys4-riscv-linux/sw/sdk/README.md)
- [Verilator 启动仿真](nexys4-riscv-linux/sim/verilator/README.md)

上游 `fpga/nexys4_ddr/README.md` 仍是旧占位文字，实际步骤以工程根 README 和 `sw/linux/README.md` 为准。
上游文档的“签核”“预装”分别描述上游记录和按脚本构建的预期内容，本机验证另行记录。

## 1. 构建并验证位流

在 `fpga_nexys_a7` 目录执行：

```powershell
powershell -ExecutionPolicy Bypass -File .\linux_integration\build_upstream.ps1 -Verify
```

脚本检查源码版本，运行上游两种除法模式的回归，再调用原版上游 Vivado 构建脚本。
默认 Vivado 为 `E:\Vivado\2018.3`，输出为 `C:\tmp\nx4_90f62b5_linux`；短路径减少 Windows IP 路径长度问题。
可传 `-VivadoHome`、`-OutputDir`，只生成工程可传 `-Mode project`。

默认 Linux BootROM。如需上电裸机自检，使用独立目录：

```powershell
powershell -ExecutionPolicy Bypass -File .\linux_integration\build_upstream.ps1 -BootRom bist -OutputDir C:\tmp\nx4_90f62b5_bist
```

Linux/BIST 使用同一个 CPU 核，仅 BootROM 不同。
`top_nexys4_ddr.bit` 用于 JTAG，`top_nexys4_ddr.bin` 用于 16 MiB QSPI SPIx4。
`check_upstream.tcl` 打开布局布线后的 checkpoint，检查 setup/hold slack 非负、DRC error 为零，并写入 `signoff.json`。
通过后包装脚本生成含版本、哈希与验证状态的 `build_record.json`。原版上游脚本仅打印 slack，不能只凭 `.bit` 已生成认定时序通过。

## 2. JTAG 临时加载

1. 接 USB-JTAG/UART 并供电。Vivado Hardware Manager → Open Target → Auto Connect。
2. 确认器件 `xc7a100t`，Program Device 选择新目录的 `top_nexys4_ddr.bit`。
3. 串口 `115200 8N1`、无流控；设备管理器确认实际 COM 口。
4. 检查 LED0 DDR2 校准、LED1 时钟锁定、LED2 心跳；LED15 为未捕获非法指令告警。
5. Linux ROM 输出 Linux BootROM 横幅并尝试 SD 引导，无可启动卡时进入 `[UART] Waiting NX4U stream`。
   BIST ROM 用于交互自检，查看 DDR/计时器/VGA/SD/摄像头输出。

JTAG 加载写入 FPGA SRAM，断电后失效。
原有 `program_flash.tcl`、`make_flash_image.tcl` 指向 RVComp 手势旧位流，不能用于本次新核。

## 3. QSPI 固化与断电验证

1. 先完成新核 JTAG/串口验收，保存当前 Flash 备份及其哈希。旧备份 `gesture75_build/flash_backup_20261126.bin` 使用前核对版本。
2. Hardware Manager → Add Configuration Memory Device，按实板芯片选择。旧脚本使用 `s25fl128sxxxxxx0-spi-x1_x2_x4`。
3. Program Configuration Memory Device，选本次 `top_nexys4_ddr.bin`，地址 0、SPIx4，启用 Erase/Program/Verify。
4. Verify 成功后，将启动模式设为板卡手册规定的 QSPI 位置，断电重启，重复串口验收。

## 4. 匹配的 OpenSBI/Linux 镜像

当前优先复用用户已在旧核验证成功的 Linux 6.19.5，不重新安装 Linux，不改原 SD 卡和 Flash。
本机已有 `sv32_linux_75/linux-6.19.5.Image`，SHA256 为
`d5800f5b95c766c811f6bf6f2e5888c79bb92b8cae9f4bdbf9d2feb61c0c18a2`。
测试仅将该原始镜像加载到 DDR2 的 `0x80400000`，将匹配 100 MHz SoC 的设备树放在 `0x82200000`，由 OpenSBI 引导。
设备树使用 `console=hvc0 earlycon=sbi`，先验证不依赖旧 UART 驱动的 SBI 控制台；`rdinit=/bin/sh` 避免自动执行旧板卡的 SD 切根脚本。
复用脚本为 `boot_existing_linux619.py`，输入哈希与每段传输校验分别记在 `hardware_90f62b5/linux619_inputs.json` 和 `linux619_transfer.log`。
WSL 安装已取消，没有安装新的 Linux 发行版。

下面的全量重构建命令仅供未来确实需要新增内核驱动时参考，不是本次复用 6.19 镜像的必要步骤。
如需重构建，可在 Linux/WSL 中按 [Linux 指南](nexys4-riscv-linux/sw/linux/README.md) 配置依赖和 RV32IMA soft-float 交叉工具链，再执行：

```bash
cd nexys4-riscv-linux
bash sw/linux/build_linux.sh
make -C sim/verilator run SD=$PWD/build_linux_rv32/sd_linux.img
```

脚本下载/编译内核、OpenSBI、BusyBox、shecc 等组件，默认输出 `build_linux_rv32/fw_payload.bin` 和 `sd_linux.img`。
仿真通过后将镜像写入已确认的目标 microSD，写卡会覆盖卡内容。布局为 MBR LBA0、NX4L LBA1、payload 分区及 ext4 数据分区。
也可免 SD 卡下载，在新 Linux BootROM 等待 UART 时执行（COM5 为示例）：

```powershell
cd .\linux_integration\nexys4-riscv-linux
python sw/bootrom_linux/send_uart.py COM5 build_linux_rv32/fw_payload.bin
```

## 5. Linux 与外设验收

进入 shell 后执行并保留完整串口日志：

```sh
uname -a
cat /proc/cpuinfo
free -m
ls -l /dev/mmcblk0* /dev/fb0 /dev/input/event*
cat /sys/class/graphics/fb0/virtual_size
ov5640_demo pattern
ov5640_demo init
ov5640_demo preview --double-buf
ov5640_demo snap /mnt/sd/photo.ppm
nx4_bench
nx4_board_demo
cc -o hello /root/examples/hello.c && ./hello
```

逐项确认 VGA、USB 键盘、按键/LED/数码管、摄像头 ChipID `0x5640`、SD 文件读写及 C 编译。
摄像头使用新上游 XDC 的 JA/JB 线序。旧分屏、OLED、手势 NPU 应用不在本次标准 Linux 基线内。
软件仿真、位流时序、实板 Linux/外设验收需要分别记录。

## 本机执行结果

- 首次同步时源码与 `90f62b5` 完全对齐，26 个原修改/新增文件的备份均已核对存在。后续实测追加的一行启动修正见下一节。
- Vivado xsim 回归：radix-2 `15/15`，`DIV_RADIX4` `15/15`，共 `30/30 PASS`。日志：`upstream_regression_90f62b5.log`。
- 新包装脚本的 `-Mode project -BootRom bist` 已实际运行成功。日志：`upstream_entrycheck_90f62b5.log`。
- Linux 全芯片完成综合、布局布线和上游 `AggressiveExplore` / `Explore` 优化。
  最终 WNS `+0.006 ns`、TNS `0.000 ns`、setup 违例 0，WHS `+0.031 ns`、hold 违例 0，DRC error 0。
  资源：13,732 LUT、10,130 FF、17.5 BRAM、4 DSP。setup 余量很小，修改后需要重新检查时序。
  DRC 仍有异步 FIFO RAM 控制、相机非专用时钟引脚等警告，零错误不代表所有 CDC/复位风险均已验证。
- 原构建日志：`upstream_build_90f62b5.log`；续跑日志：`upstream_finish_90f62b5.log`；本机输出目录为 `C:\tmp\nx4_90f62b5_linux`。
- 已生成 `top_nexys4_ddr.bit` 和 SPIx4 `top_nexys4_ddr.bin`。交付副本、报告与哈希记录放在 `../build/upstream_90f62b5_linux/`。
- 已通过 JTAG 临时加载新位流，BootROM 正常输出并识别 SDHC 卡；原卡未通过新 BootROM 的 SD 引导检查，随后进入串口下载等待。尚未直接读取卡上引导扇区，不能仅凭该输出确定失败原因。
- 已把原版上游 BIST 重定位到 DDR2 `0x80010000` 执行：128 MB 跨区地址、16 KB 缓存驱逐、字节/半字掩码、自修改代码及 `fence.i` 均 PASS；VGA 分辨率 ID `028001E0`，相机 ID `00005640`。用户确认显示器能看到彩条。
- 未进行 Flash 擦写或 microSD 写卡。正在复用现有 Linux 6.19.5 做 DDR2 临时启动，结果以 `hardware_90f62b5/linux619_boot_summary.json` 和启动串口日志为准。
- 同时修复旧 RVComp 终端 Backspace 留字问题，生成 `linux_ui/rvui.elf`，终端渲染回归通过。
  具体原因、测试及替换说明见 [旧终端修复说明](linux_ui/README.md)。

### 2026-12-01 启动故障定位

数码管 `8000.7660` 对应 OpenSBI 的 `sbi_hart_hang`；`8038.00dc` 属于临时诊断程序。
串口记录的异常为 store access fault：`mepc=80021154`、`mtval=00000101`。
固件把 UART 地址解析成 `00000100`，而原设备树及 DDR2 读回 CRC 均正确。

已用原 OpenSBI 解析函数复现并定位上游核缺陷：I-Cache miss 时 EX 段 `valid=0`，
仍可能携带已缓存的分支预测信息，`redirect_raw` 没有检查有效位，从而触发错误跳转，跳过真实指令。
在 `rtl/cpu/rv32_cpu.v` 为 `redirect_raw` 增加 `id_ex_valid` 判断后，原失败用例通过；
281,303 条退休指令与独立 RV32 指令参考执行逐条一致。
这是 `90f62b5` 基础上的一行启动修正，不应标记为完全未修改的上游版本。
原始上游位流保留在 `build/upstream_90f62b5_linux`，修正版独立构建，仍需时序及实板 Linux 验收。

修正后完整回归：radix-2 `15/15`、radix-4 `15/15`，日志 `hardware_90f62b5/bootfix_regression.log`。
最小复现 `hardware_90f62b5/predicted_call_refill.S` 先训练函数调用预测，再驱逐该指令缓存行：
原版核 FAIL，修正版 PASS。运行 `run_store_branch_probe.py --predicted-call [--original]` 可复查。

修正版构建命令：

```powershell
.\linux_integration\build_upstream.ps1 -AllowBootRedirectFix -OutputDir C:\tmp\nx4_90f62b5_bootfix -Verify
```

此开关只接受 `rv32_cpu.v` 的这一行已验证修正，其他源码修改仍会阻止构建。
