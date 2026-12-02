# rtl/video

Nexys 4 DDR 12-bit RGB444 VGA（640×480@60 Hz，25 MHz）显示子系统（纯 Verilog-2001）：

- `vga_ctrl.v`：VESA 640×480@60 Hz 时序发生器、内置 8 色彩条测试模式、RGB565→RGB444 截位通路、VSYNC 跨时钟域中断（PLIC Source 3）及 MMIO 控制寄存器（`0x1000_2000`）。
- `vga_dma.v`：75 MHz MIG → 25 MHz VGA 128×128-bit BRAM 异步 FIFO 帧缓冲 Read DMA，直读 DDR2 顶端非缓存显存（默认 `0x87F0_0000`，兼容 Linux `simple-framebuffer` `r5g6b5`）并支持 VBLANK 无撕裂翻页。
