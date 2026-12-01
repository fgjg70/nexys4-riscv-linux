# 旧 RVComp 终端的 Backspace 修复

键盘模块 `../rtl/ps2_text_input.v` 已把 Backspace 扫描码 `0x66` 转为 `0x7f`。
`ui.c` 的终端解析器原来只支持 `CSI 2 J`（清全屏），漏掉 `CSI J` / `CSI 0 J`（从光标清到屏幕末尾）。
交互 shell 删除字符时先移动光标，再清除并重画剩余文字；漏处理清除指令会留下旧字形，看起来只有左移。

现已补齐 `CSI J`、`CSI 0 J`、`CSI 1 J`，并同时清空字符缓存和帧缓冲对应像素。
普通 Backspace 控制字符和方向键继续遵循终端光标移动语义，由 shell 决定删除和重画。

在 `fpga_nexys_a7` 目录验证和构建：

```powershell
python .\linux_integration\linux_ui\test_terminal.py
powershell -ExecutionPolicy Bypass -File .\linux_integration\linux_ui\build.ps1
```

测试直接编译生产代码中的终端解析/绘制函数，检查末尾删除、连续删除、中间删除、清屏范围、像素擦除，以及普通光标移动不删除文字。
生成的 `rvui.elf` 需替换旧 RVComp Linux 中实际启动的终端可执行文件，再重新启动该终端。
旧二进制备份位于 `../backups/before_upstream_90f62b5_20261201/rvui_before_backspace_fix.elf`。

本终端仍使用旧 RVComp 的 `160×240`、8 位像素、物理地址 `0x20000000` 映射（`mmap2` 页偏移参数为 `0x20000`）。
本次切回的新上游 SoC 使用 Linux `/dev/fb0` 与标准 `fbcon`/`atkbd`；新基线应采用上游键盘和终端路径。
