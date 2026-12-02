# 2026-12-02：80 MHz 实板验证版已固化到 Flash

板卡 USB-JTAG 编号为 `210292BD0087A`，器件 `xc7a100t_0`。本次固化的是已启动原 Linux 6.19.5 并修正 VGA 欠载的 80 MHz 位流。

- 位流 SHA256：`0155edc08ad7739c47b5e0569d29bf4dc7ed931d798992d45dd16c990bbfb642`。
- SPIx4 配置镜像长度：1,581,936 字节；SHA256：`6c0fc66b08aca3679886a0b0f478cb6e4240dd28d031328361b6d92a532b2f2d`。
- 写入前备份完整 16 MiB Flash；Vivado 的擦除、编程和校验均成功。
- 写入后再次读取完整 Flash，配置镜像逐字节一致；配置所占最后一个 64 KiB 扇区之后的数据与备份一致。
- 已执行 `boot_hw_device` 从 Flash 重新加载，DONE 为高，串口看到 Linux BootROM 和 `Waiting NX4U`。尚未人工断电再上电测试。

原 Flash 备份保存在本机 `hardware_4cff6a5/flash_20261202/flash_before.bin`，SHA256：`4cc818943499aa5e8610edd1c9f8ecbea563dc6fd6637ca4cbf80777f8139c4d`。请保留该文件；完整 Flash 备份和回读不上传 Git。
摘要和日志保存在同目录的 `backup_summary.json`、`program_summary.json`、`boot_summary.json`、`program_host.log`、`boot_host.log` 和 `flash_boot_uart.log`。

## 固化范围

后续自动启动修复见 [SD 开机自动终端说明](SD开机自动终端说明.md)：已保留原 Linux，加入 SD 引导头和终端自动启动附加包，内存试启动、SD 写后回读及真实断电启动全部通过。用户确认终端自动出现、画面稳定、删除正常。下面“SD 未写入”和“需串口加载”的描述仅指此前 Flash 固化当时的状态；现在保持 SD 插卡即可自动进入终端。

FPGA 配置已经持久化。Linux 6.19.5 Image 保持原始 SHA256 `d5800f5b95c766c811f6bf6f2e5888c79bb92b8cae9f4bdbf9d2feb61c0c18a2`，SD 卡未写入。
当前卡可初始化，但不包含新 BootROM 需要的 NX4L 启动头，因此从 Flash 加载 FPGA 后会等待串口传输 Linux；本次固化不代表 Linux 和终端已实现断电自动启动。
Linux、OpenSBI 和终端的运行副本通过串口恢复到 DDR。准备过的 `sd_autoboot` 文件只是本机候选镜像，尚未经实板 SD 启动验证，也没有写入物理卡。

## 重复固化

以下操作会中断板上程序。先连接开发板电源与 USB-JTAG，确认串口未被其他程序占用。
在 `fpga_nexys_a7` 目录执行；每次备份使用新的证据目录，脚本拒绝覆盖已有备份。可用 `--port`、`--vivado` 调整串口和工具位置。

```powershell
python linux_integration/persist_release_flash.py backup --evidence linux_integration/hardware_4cff6a5/flash_new
python linux_integration/persist_release_flash.py program --evidence linux_integration/hardware_4cff6a5/flash_new
python linux_integration/persist_release_flash.py boot --evidence linux_integration/hardware_4cff6a5/flash_new
```

脚本校验发布位流和镜像哈希、签核结果、完整备份哈希及唯一板卡编号；写入范围使用配置文件范围，并进行写后回读比较。
仓库中的默认发布目录为 `releases/2026-12-02-vgapipeline-80mhz/`；独立工作区优先使用 `build/upstream_4cff6a5_vgapipeline_80mhz/`。

## 恢复原 Linux 和终端

从 Flash 重载并进入 BootROM 后，在独立工作区执行以下命令。请等待每一步成功完成；串口传输和校验需要数分钟。

```powershell
python linux_integration/boot_existing_linux619.py --resume-memory --build-record build/upstream_4cff6a5_vgapipeline_80mhz/build_record.json --output-dir linux_integration/hardware_4cff6a5/flash_20261202/linux_runtime --observe-seconds 180
python linux_integration/deploy_upstream_terminal.py --output-dir linux_integration/hardware_4cff6a5/flash_20261202/linux_runtime
python linux_integration/verify_running_linux.py --output-dir linux_integration/hardware_4cff6a5/flash_20261202/linux_runtime
```

这些 Linux 辅助脚本保留独立 checkout 布局，启动设备树位于 `linux_integration/nexys4-riscv-linux/sw/linux/`。仓库单独克隆后的布局说明见 `SYNC_NOTES.md`。
运行检查确认 shell、终端进程和 VGA 帧计数，清除状态后检查五次无新增显示欠载；画面和实体键盘仍由使用者观察确认。

本次 Flash 重载后已恢复原 Linux 6.19.5 和终端。`linux_runtime/runtime_vga_summary.json` 检查通过：终端与 `sh -i` 存活，VGA 控制值为 `3`，显存基址为 `0x87f00000`；五次状态采样为 `831B0001`、`83920001`、`84090001`、`847E0001`、`84F50001`，无新增欠载且帧计数持续增加。总验收摘要为 `acceptance_status.json`。
