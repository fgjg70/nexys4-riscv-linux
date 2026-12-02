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

默认 `rvui.elf` 使用旧 RVComp 的 `160×240`、8 位像素、物理地址 `0x20000000` 映射（`mmap2` 页偏移参数为 `0x20000`）。
新上游 SoC 配套内核可使用 `/dev/fb0` 与标准 `fbcon`/`atkbd`。

复用现有 Linux 6.19 镜像时，可构建独立的兼容终端，避免为显示和键盘重新构建内核：

```powershell
.\linux_integration\linux_ui\build.ps1 -Profile upstream
```

生成 `rvui_upstream.elf`，通过 `/dev/mem` 映射 `0x87f00000` 的 640×480 RGB565 显存，
启用 `0x10002000` VGA DMA，并轮询 `0x10005000` PS/2 FIFO。
它支持字母数字、Shift/CapsLock/Ctrl、Backspace、方向键和 Delete，显示 52 列、26 行双倍字号终端。
此兼容路径需要 root 和 `/dev/mem`；应只在内核没有占用该键盘/帧缓冲时运行。
程序编译及两种显示格式的渲染/按键测试已通过。2026-12-02，实板 Linux shell 与兼容终端已启动，用户确认终端、键盘及 Backspace 正常。
已读回 VGA 控制值 `3`、显存基址 `0x87f00000`，终端与其 `sh -i` 子进程均存活。照片中的横线、错位对应 VGA DMA 持续欠载；显示读取通路修正已加载到实板，重新启动终端后连续五次采样无新欠载，实际画面稳定性待用户确认。
