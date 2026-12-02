# `nx4_term` — Nexys 4 DDR 100 MHz · 800×600 SVGA 中文拼音彩色终端

面向 Nexys 4 DDR（`RV32IMA-Sv32 @ 100 MHz` + `800×600@60Hz SVGA`）的零依赖独立 Linux 图形终端，直接驱动 `/dev/mem` 帧缓冲（`0x87F0_0000`, `937.5 KiB`）与 USB-HID → PS/2 键盘（`0x1000_5000`），**无需重新编译 Linux 内核**即可替换/升级现有 `rvui_upstream.elf`。

## 核心特性

1. **800×600@60Hz 原生高清排版**：
   - 顶栏（24 px）：系统标识 + 实时 `[EN 英文]` / `[拼 中文]` 状态胶囊；
   - 终端主体（**100 列 × 33 行**，8×16 ASCII + 16×16 中文宽字符，字形零放大模糊）；
   - 底部拼音候选条（44 px）：实时拼音编辑串、页码与 1~9 高亮候选词；
   - 支持 **ANSI 16 色 SGR**（`30..37`/`40..47`/`90..97`/`1`/`7`/`0`）、宽字符自动折行与半字保护、`u32` 对齐高速滚屏。
2. **完整 16×16 宋体点阵字库（`zh_font16.h`, ~231 KiB）**：
   - 覆盖全部 **GB2312 一/二级 6,763 个简体汉字** + 全角标点与常用符号（共 **6,904 字**），二分查找 ≤ 13 次比较。
3. **内置全拼中文输入法（`nx4_ime.h` + `zh_pinyin.h`, ~44 KiB）**：
   - 覆盖全部 406 个普通话音节（含多音字与 `v → ü` 如 `lv/nv`），按现代汉语真实词频排序；
   - 内置 **~1,900 条高频词组与嵌入式/开发板专用词组**（`你好`、`中文`、`开发板`、`数码管`、`点亮`、`分辨率`、`深度学习` 等）；
   - 支持**连拼自动切分**（如连输 `nihaoshijie` → 空格上屏 `你好`，自动保留 `shijie` → 空格上屏 `世界`）与中文全角标点映射。

## 键盘快捷键

| 按键 | 功能 |
|---|---|
| **`Ctrl + Space`** / **`F9`** / **轻点右 `Shift`** | 切换 `[EN 英文]` / `[拼 中文]` 模式 |
| **`a`–`z`**（中文模式） | 输入拼音（`v` 代替 `ü`） |
| **`Space`** / **`1`–`9`** | 选定第 1 项 / 第 1~9 项候选词上屏 |
| **`-` / `=`**、**`,` / `.`**、**`←` / `→`** | 候选词上一页 / 下一页 |
| **`Backspace`** | 删除拼音字母（候选栏为空时正常退格） |
| **`Enter`**（拼写中） | 直接上屏原始英文拼音（方便输 `ls`/`cd` 等命令） |
| **`Esc`**（拼写中） | 清空当前拼音拼写 |

## 主机回归测试与可视化预览

```powershell
# 编译并运行全套 UTF-8 / 宽字符 / ANSI 16色 / PS/2 / 拼音连拼翻页回归，并导出 800x600 预览图
python sw/linux/nx4_term/test_nx4_term.py --screenshot preview_800x600.png
```

## 交叉编译为 RV32IMA Linux 静态 ELF

- **Windows（复用协作者 `xpack-riscv-none-elf-gcc`）**：
  ```powershell
  powershell -ExecutionPolicy Bypass -File sw\linux\nx4_term\build.ps1
  ```
- **Linux / WSL2（`riscv32-unknown-linux-gnu-gcc`）**：
  ```bash
  make -C sw/linux/nx4_term
  ```
- **打包 100 MHz + 800×600 中文终端 SD 自动启动镜像**：
  ```powershell
  python fpga_nexys_a7\linux_integration\prepare_sd_autoboot.py --100mhz --terminal sw\linux\nx4_term\nx4_term.elf --output-dir build\sd_autoboot_100mhz_zh
  ```

## 重新生成字库与拼音词库

```powershell
python tools/gen_zh_assets.py --out-dir sw/linux/nx4_term
```
