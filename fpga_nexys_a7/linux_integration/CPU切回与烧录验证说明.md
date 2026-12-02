# CPU 切回与烧录验证说明

当前实测版本（2026-12-02）：上游 `4cff6a5` 加调用退休与 VGA DMA 修正，实际 CPU 80 MHz，发布目录为 `../build/upstream_4cff6a5_vgapipeline_80mhz`。原 Linux、终端和无欠载检查已通过，实际画面稳定性待用户确认。
此前仅加 CPU 调用修正的 100 MHz 构建 setup 裕量为 -0.297 ns，未通过签核；本机验证使用已通过签核的 80 MHz 位流。
下面的 100 MHz 构建和通用外设步骤用于复现与参考，最新验收状态见文末；复用旧 Linux 时按构建记录选择串口及设备树频率。

## 版本与新增文件

2026-12-01 检查 GitHub 远端：`fgjg70/FPGA` 的 `main` 仍为 `fc7006c`（2026-11-04），新的 Nexys Linux 工作位于 `fgjg70/nexys4-riscv-linux`。
本地 `nexys4-riscv-linux/` 已由 `8557b7a` 快进到远端 `main` 的 `90f62b5efbf08234e642e95a4f8d69dfbe8b3b62`（作者李昊洋，2026-11-29 11:50:36 +08:00）。

22:22 复核时，本地及已保存的 `origin/main` 已推进到 `4cff6a5e13ed2d106511d278b72fd8576a6e2527`，当时工作树干净。
其中焚膏继晷的 `ac77f6c`（2026-12-01 19:44:51）补充 WB 精确提交、AMO/MMU、相机 DMA、PS/2 及设备树修复；
`4cff6a5`（21:50:42）包含已提交的无效指令分支跳转修复及本机集成文件。
本次默认构建已切到此固定版本，完整 xsim 回归 30/30 通过，新的实板验证尚在进行。
23:47 重新获取 GitHub 远端成功，`origin/main` 仍为 `4cff6a5`；后续追加的本地调用退休修正见末节。

| 提交 | 新增内容 |
| --- | --- |
| `33507fc` | microSD SPI FIFO、MBR/ext4 镜像打包、Verilator 仿真入口 |
| `cf0788b` | VGA DDR2 读 DMA、Linux 帧缓冲和 GPIO |
| `4549dcc` | OV5640 双缓冲写 DMA、Linux 摄像头程序 |
| `ec992e0` | CPU/内存/SD/VGA 基准测试与位流构建更新 |
| `d37e503` | CPU/SoC 第六轮时序优化、ibus_hold 解耦、默认 DIV_RADIX4 |
| `820a123` | USB-HID/PS2 键盘、8 位数码管、5 向按键 |
| `90f62b5` | C 硬件 SDK、板载 shecc 编译器和示例 |
| `ac77f6c` | WB 精确提交、AMO/MMU、相机 DMA、PS/2 时序、帧缓冲设备树与回归更新 |
| `4cff6a5` | 无效指令分支跳转修正、本机 Nexys 集成文件同步 |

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

板级工程文件概览见 `fpga/nexys4_ddr/README.md`，启动步骤见工程根 README 和 `sw/linux/README.md`。
上游文档的“签核”“预装”分别描述上游记录和按脚本构建的预期内容，本机验证另行记录。

## 1. 构建并验证位流

在 `fpga_nexys_a7` 目录执行：

```powershell
powershell -ExecutionPolicy Bypass -File .\linux_integration\build_upstream.ps1 -AllowCallRetireFix -OutputDir C:\tmp\nx4_4cff6a5_callfix -Verify
```

脚本检查源码版本，运行上游两种除法模式的回归，再调用原版上游 Vivado 构建脚本。
默认 Vivado 为 `E:\Vivado\2018.3`，输出为 `C:\tmp\nx4_4cff6a5_linux`；短路径减少 Windows IP 路径长度问题。
可传 `-VivadoHome`、`-OutputDir`，只生成工程可传 `-Mode project`。

默认 Linux BootROM。如需上电裸机自检，使用独立目录：

```powershell
powershell -ExecutionPolicy Bypass -File .\linux_integration\build_upstream.ps1 -AllowCallRetireFix -BootRom bist -OutputDir C:\tmp\nx4_4cff6a5_callfix_bist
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
.\linux_integration\build_upstream.ps1 -ExpectedCommit 90f62b5efbf08234e642e95a4f8d69dfbe8b3b62 -AllowBootRedirectFix -OutputDir C:\tmp\nx4_90f62b5_bootfix -Verify
```

此为旧版本重现命令，需在对应检出目录运行。该开关只接受固定版本 `rv32_cpu.v` 的这一行修正；当前版本直接使用默认构建命令。

### 修正版实板进展

- 修正版 100 MHz 位流已完成独立时序/DRC 检查：setup `+0.037 ns`，hold `+0.038 ns`，DRC error 0。
- 修正版交付文件位于 `../build/upstream_90f62b5_bootfix/`；已通过临时 JTAG 加载，未写 Flash。
- `bootfix_validation_host.log` 记录第一次复用原 DDR2 中全部 `16,035,120` 字节 Linux 6.19.5，逐段 CRC 正确，无需再次传输内核。
- 原固件已完整打印平台信息并跳入 S-mode Linux。用户数码管读数为 `C030.5888`，已进入 Linux 虚拟地址阶段。更正：目录名虽为 `opensbi-1.5.1`，其中实际固件横幅与源码版本是 OpenSBI 1.3.1 / SBI 1.0。
- Linux shell 尚未验收成功。保留的内核日志包含早期 NULL pointer Oops，内存中的临时异常记录首次捕获 `scause=13`、`sepc=C03C5FE8`、`stval=8`，对应 `memcpy` 读取错误源地址。
- 当前继续定位这个第二阶段异常。原始 Linux Image SHA256 保持不变；临时诊断只修改 DDR2 测试副本，不能将该副本当作正式启动镜像。
- 实板证据存放于 `hardware_90f62b5/bootfix/`。`hardware_validated=false` 保留，直到完成 Linux 与外设验收。

### 4cff6a5 新提交复测

`ac77f6c` 的 WB/AMO/MMU 等更新和 `4cff6a5` 的分支修复已完整编译；此轮未修正版本在构建时保持源码工作树干净。
两种除法模式共 30/30 回归通过，原先的预测调用缓存缺失最小用例也通过。
本机 100 MHz 构建最终 setup 为 `-0.525 ns`、hold 为 `+0.030 ns`，DRC error 0，未通过时序检查，因此没有装入开发板。

为单独验证功能，另生成实际运行于 **80 MHz** 的临时版本：
MMCM VCO 改为 1200 MHz，SoC 输出 80 MHz，其余输出仍为 200/25/24 MHz；CPU 逻辑保持该提交版本。
该版本 setup `+1.273 ns`、hold `+0.030 ns`，DRC error 0。
输出和构建记录位于 `../build/upstream_4cff6a5_linux_80mhz/`。
此版本的 CLINT 仍为硬件 100 分频，实际 timebase 为 800 kHz；设备树和加载器按构建记录匹配。
BootROM 实际串口约 92593 baud，临时快速加载为 500000 baud；OpenSBI 根据 80 MHz 设备树恢复 115200 控制台。
BootROM 中打印的 `115200` 字符串不会随此临时硬件时钟调整。

在干净的 `4cff6a5` 检出下复现此未追加调用退休修正的临时版本及验证流程：

```powershell
python .\linux_integration\build_clock_variant.py --checkpoint C:\tmp\nx4_4cff6a5_linux\nexys4_riscv_soc.runs\impl_1\top_nexys4_ddr_routed.dcp
.\linux_integration\validate_bootfix.ps1 -BuildDir C:\tmp\nx4_4cff6a5_linux_80mhz -DeployTerminal
```

`boot_existing_linux619.py` 配合此版本运行时必须传入其 `--build-record`，以采用匹配的串口速率和设备树。
实板已确认新 BootROM 和 OpenSBI 正常运行，并逐段 CRC 核验复用了原 Linux 6.19.5 Image。
一次传输的单字节错误被校验拦下；现已增加仅针对完整失败帧的有限重试及较小发送包，仍逐段进行 CRC 核验。
80 MHz 新核仍在 `C03C5FE8` 触发 load page fault，错误源地址为 `8`，与旧修正版一致；尚未进入 shell。
现场记录在 `hardware_4cff6a5/kernel_fault/`，正常启动失败日志在 `hardware_4cff6a5/linux619_boot_uart.log`。
当前继续进行原 Linux 镜像的逐指令仿真，定位日志函数参数如何变为错误地址。
兼容新 VGA/PS2 的 `linux_ui/rvui_upstream.elf` 已构建并通过主机测试，尚未部署到开发板运行。
未写入 Flash 或 SD 卡，原始 Linux Image 哈希保持不变。

### 第二处 CPU 缺陷：调用指令在访存停顿期间被冲掉

原始 OpenSBI + 原 Linux Image 的仿真复现了实板同一处 NULL 访问。
退休轨迹的首个分歧出现在 `C03CE4AC`：前一条 `sb` 触发数据缓存等待，紧随的 `jal` 已纠正 PC 跳到 `C03D4390`，
但延迟一拍的 `br_redir_r` 在 `hold_mem=1` 时仍冲刷 EX/MEM，导致该调用无法退休、`ra` 未写回。
后续函数使用错误返回地址，最终在日志函数中将源地址 `8` 传入 `memcpy`。
直接进入同一 Linux Image 的缩短用例与完整 OpenSBI 用例在同一轨迹位置出现相同分歧。

当前仅在 `rtl/cpu/rv32_cpu.v` 追加两行变化：EX/MEM 的分支冲刷由 `!hold_mem` 门控；
仿真用的 `br_redir_r2` 检查标志也只在可推进时置位。原有 trap 冲刷仍保持优先。
补丁保存在 `hardware_4cff6a5/validated_call_retire_fix.diff`，未创建提交或修改分支。

- 最小用例 `hardware_90f62b5/call_retire_probe.S`：`4cff6a5` 原版 FAIL（返回地址错误），修正后 PASS。
- 复现原版：`python hardware_90f62b5/run_store_branch_probe.py --call-retire --baseline-4cff6a5`；修正版不加该版本开关。
- 同一原始 Linux Image 的首次日志调用在修正后正常返回到 `C03CE4C8`，原先异常不再出现。
- 155,928 条内核指令的 PC 和普通算术/访存写回与独立参考执行一致；CSR/MMIO 的读值来自轨迹，此检查不独立验证这些读值。
- 修正后完整 xsim：radix-2 15/15、radix-4 15/15。日志：`C:\tmp\nx4_4cff6a5_callfix\regression.log`。

2026-12-02 继续构建并实测修正后的新核。构建开关 `-AllowCallRetireFix` 只接受这两行精确修改，拒绝其他硬件源码变化。
实板验证完成前仍保持 `hardware_validated=false`。原始 Linux Image 不作修改，测试只恢复并执行 DDR2 副本。

### 修正后的实板进展与控制台固件

`upstream_4cff6a5_callfix_80mhz` 已加载到实板；setup/hold 裕量为 +1.460/+0.027 ns，DRC 错误为 0。
实板内存日志 `hardware_4cff6a5/callfix/kernel_printk.txt` 已运行至 `Run /bin/sh as init process`，原有首次 printk 的 NULL 访问不再出现。
此前剩余问题是 `Warning: unable to open an initial console`：原 OpenSBI 1.3.1 只报告 SBI 1.0，Linux 未启用所需的调试控制台。官方 1.5.1 的实板验证结果见下节。

官方 OpenSBI v1.5.1 源码单独保存在 `opensbi-v1.5.1-verified`，提交为 `43cace6c3671e5172d0df0a8963e552bb04b7b20`，源码未改动。
使用本机 LLVM 与 MSYS2 编译 RV32IMA 固件，报告 SBI 2.0 并启用 DBCN；复现构建执行 `powershell -ExecutionPolicy Bypass -File build_opensbi151.ps1`。
`boot_existing_linux619.py` 默认使用此新固件，旧固件只在诊断模式下作为默认值保留。可通过 `--firmware` 显式指定其他固件。
本轮仅替换 DDR 中的 OpenSBI 和设备树，继续使用 SHA256 为 `d5800f5b95c766c811f6bf6f2e5888c79bb92b8cae9f4bdbf9d2feb61c0c18a2` 的原 Linux 6.19.5 Image。

### Linux shell 已通过实板验证

使用官方 OpenSBI 1.5.1 后，实板打印 `SBI specification v2.0 detected`、`SBI DBCN extension detected` 和 `legacy console [hvc0] enabled`。
原 Linux 6.19.5 已进入 `~ #`，执行 `uname -a`、`cat /proc/cpuinfo`、`free -m` 成功，收到独立输出行 `LINUX619_SHELL_CONFIRMED`。
日志与校验记录保存在 `hardware_4cff6a5/callfix_sbi151/`，其中 `linux619_boot_summary.json` 的 `shell_confirmed=true`、`kernel_modified=false`。
当前物理串口为 COM20、115200 8N1；仅 BootROM 和快速加载阶段分别使用构建记录中的 92593/500000 baud。

从已签核的 80 MHz checkpoint 重新进行 JTAG 临时加载并验证（工作目录为 `fpga_nexys_a7`）：

```powershell
powershell -ExecutionPolicy Bypass -File .\linux_integration\build_opensbi151.ps1
powershell -ExecutionPolicy Bypass -File .\linux_integration\validate_bootfix.ps1 -BuildDir C:\tmp\nx4_4cff6a5_callfix_80mhz -EvidenceDir .\linux_integration\hardware_4cff6a5\callfix_sbi151 -DeployTerminal
```

如 shell 已经启动，只重新部署屏幕终端：

```powershell
python .\linux_integration\deploy_upstream_terminal.py --output-dir .\linux_integration\hardware_4cff6a5\callfix_sbi151
```

部署使用 10 ms 字符间隔，并先唤醒空闲的 SBI 控制台；过快发送首条命令可能丢字。
程序仅上传到 RAM 中的 `/tmp`，哈希核对后启动，不写 Flash 或 SD。

### 屏幕键盘已运行，继续修正显示欠载

实板上传的 `rvui_upstream.elf` SHA256 为 `069f22b4c8d45097846084083959c82d19ef2d9def036e23b7f0aa5ef66678e5`，与本地文件一致。
串口检查确认终端和 `sh -i` 子进程运行、`VGA_CTRL=3`、`VGA_BASE=0x87f00000`；用户确认终端、键盘与 Backspace 正常，但照片仍有横线、错位及文字跳动。
清除并间隔读取 VGA STAT 后，低两位持续为 `3`，表明有新的 DMA 欠载。

原显示 DMA 和 MIG 桥每次只允许一笔读取，DDR 返回延迟与 CPU 访存会耗尽显示 FIFO。
新增 `hardware_4cff6a5/tb_vga_bandwidth.v`，使用真实 640×480/800×525 扫描比例、80/75/25 MHz 时钟、带反压的 DDR 延迟模型和并发 CPU 读取。
原版在 40 拍 DDR 返回延迟时于第三行开始丢像素，三帧出现 76,839 次欠载、919,765 个错误像素（此为仿真条件，不是实板测得的 DDR 延迟）。

修正涉及 `async_fifo.v`、`vga_dma.v`、`mig_ddr2_bridge.v`：提供 FIFO 水位、预留在途响应空间，允许最多八笔显示读取并行；桥每批最多八笔后继续轮询 CPU 和摄像头，保留响应归属。
40 与 64 拍延迟测试各检查三帧共 921,600 像素，均零错误、零欠载；并发 CPU 数据验证通过。完整 xsim 回归仍为 30/30 PASS。
构建入口 `python linux_integration/build_vga_pipeline.py` 固定源码哈希，使用生成的构建脚本请求 80 MHz；布局布线后由 `finalize_vga80.tcl` 固定 MMCM 为 VCO=1200 MHz、输出 200/25/24/80 MHz，重新检查实际频率、时序及 DRC 后才发布。上游构建脚本不改动，输出 `C:\tmp\nx4_4cff6a5_vgapipeline_80mhz`。
新配置通过时序/DRC 并完成实板复验前，不将显示标记为验收通过。

显示修正版已通过精确时钟签核：setup +0.913 ns、hold +0.016 ns、DRC error=0。
发布目录 `../build/upstream_4cff6a5_vgapipeline_80mhz`，位流 SHA256 为 `0155edc08ad7739c47b5e0569d29bf4dc7ed931d798992d45dd16c990bbfb642`。
复验命令（工作目录为 `fpga_nexys_a7`）：

```powershell
python .\linux_integration\build_vga_pipeline.py
powershell -ExecutionPolicy Bypass -File .\linux_integration\validate_bootfix.ps1 -BuildDir C:\tmp\nx4_4cff6a5_vgapipeline_80mhz -EvidenceDir .\linux_integration\hardware_4cff6a5\vgapipeline_sbi151 -DeployTerminal
python .\linux_integration\verify_running_linux.py --output-dir .\linux_integration\hardware_4cff6a5\vgapipeline_sbi151
```

原 `build_upstream.ps1 -AllowCallRetireFix` 只接受 CPU 两行修改；当前源码另有显示通路三文件修改，必须使用上述显示修正版构建入口，不能绕过旧入口的源码检查。
2026-12-02 下午再次只读复核 GitHub 时连接失败；此前成功核对的远端提交仍为本说明使用的 `4cff6a5`，本轮没有将未核实的新版本混入构建。

显示修正版已完成 JTAG 加载、同一原始 Linux Image 启动及终端部署。
`hardware_4cff6a5/vgapipeline_sbi151/runtime_vga_summary.json` 的运行检查通过：Linux 6.19.5、终端和交互 shell 存活，VGA 控制值 `3`、显存基址 `0x87f00000`；清除状态后五次间隔采样均无新欠载，帧计数持续增加。
采样值为 `CD4F0001`、`CDC60001`、`CE3C0001`、`CEB30001`、`CF2A0001`；相较修正前的低位 `3`，当前低位 `1` 只有帧到达标志，欠载位为零。
`validate_bootfix.ps1 -DeployTerminal` 现会对显示修正版自动追加这项运行检查，实际画面稳定性及键盘仍需用户观察确认。

### 2026-12-02：Flash 固化

同一位流已备份后写入 Flash，Vivado 编程和校验成功，完整回读中配置镜像逐字节一致；配置区域之后的数据保持原样。
已从 Flash 重载并观察到 Linux BootROM，详情和恢复步骤见 [Flash 固化与恢复说明](Flash固化与恢复说明.md)。
Flash 固化当时 Linux Image 和 SD 卡未改动，旧 SD 启动格式与新 BootROM 不匹配，Linux 需串口加载到 DDR。
后续已备份并修正 SD 引导布局、加入终端自启动，原 Linux Image 不变；真实断电启动和用户的显示/键盘确认均通过，见 [SD 开机自动终端说明](SD开机自动终端说明.md)。
