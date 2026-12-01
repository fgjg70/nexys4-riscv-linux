# rtl/camera

双 Pmod（`JA + JB`，对齐 `AF-OV5640-U1.0`）OV5640 摄像头驱动与 DDR2 Write DMA 子系统（纯 Verilog-2001）：

- `ov5640_sccb.v`：标准 16-bit 寄存器地址双线开漏 SCCB 主控制器（支持读写与 ACK 校验）。
- `ov5640_capture.v`：MMIO 控制器（`0x1000_3000`，PLIC Source 4）、异步 `cam_pclk` RGB565 像素 FIFO 采集与 DMA 控制/状态边带（含 `ONESHOT` 自动清零）。
- `cam_dma.v`：`cam_pclk` → 75 MHz MIG 128-bit 双缓冲乒乓 Write DMA（128×130-bit `{is_sof, is_eof, 8×RGB565}` 格雷码异步 FIFO、SOF 帧首强锚定、上界护栏与停用自动复位，写入 `0x87E0_0000` / `0x87F0_0000`）。
