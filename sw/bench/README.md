# Nexys 4 DDR RV32IMA-Sv32 量化基准与展示套件

本目录提供两层实测跑分工具，分别覆盖 **RTL 周期精确硬件基准**（零外部 GCC 依赖，直接在 Vivado `xsim` 上实测 IPC/CPI）与 **板载 Linux 综合跑分**（实测 CPU MIPS、DDR2 带宽、32 GB microSD ext4 读写速率与 VGA `/dev/fb0` 帧率）。

## 1. RTL 周期精确硬件基准（`build_bench.py`）

一键汇编并在真实 `rv32_soc`（`tb_linux_soc.v`, `ram_lat=4`, 100 MHz）上同时实测 `default(radix-2)` 与 `DIV_RADIX4`：

```powershell
python sw/bench/build_bench.py --run
```

包含 4 个带黄金校验和自证的典型内核：
- **`MATMUL_12x12`**：12×12 整数矩阵乘（1,728 次 2 拍 `MUL` + 密集 L0D/L1D 访存）
- **`SHELLSORT_64`**：64 字伪随机数组希尔排序（BTB/BHT 分支预测 + 内存重排）
- **`CRC32_MEMCPY`**：256 字节 `memcpy` + IEEE-802.3 CRC-32 逐位计算
- **`DIV_REM_128`**：128 轮有符号/无符号 32-bit `DIV`/`DIVU`/`REM`/`REMU`（直观对比基-2 vs 基-4 除法加速）

### 实测结果（Vivado 2023.2 `xsim`，真实 `rv32_soc` @ 100 MHz，`ram_lat=4`）

| 基准内核 | `default(radix-2)` 周期 | `DIV_RADIX4` 周期 | 退休指令 (`minstret`) | IPC (`radix-2` / `DIV_RADIX4`) | 100 MHz 实测吞吐 (MIPS) | 黄金校验和自证 |
|---|---:|---:|---:|---:|---:|---|
| **`MATMUL_12x12`** | 24,303 | 24,303 | 15,900 | **0.654** / **0.654** | **65.4 MIPS** | `0x007c1190` PASS |
| **`SHELLSORT_64`** | 8,643 | 8,643 | 7,312 | **0.846** / **0.846** | **84.6 MIPS** | `0xf36bd9d4` PASS |
| **`CRC32_MEMCPY`** | 16,906 | 16,906 | 13,482 | **0.797** / **0.797** | **79.7 MIPS** | `0x48797726` PASS |
| **`DIV_REM_128`** | 20,149 | **12,981** (**-35.6% / 1.55×**，流水化 140+ MHz 基-4) | 2,063 | 0.102 / **0.159** | 10.2 / **15.9 MIPS** | `0x00006560` PASS |
| **综合（不含除法 K1–K3）** | 49,852 | 49,852 | 36,694 | **0.736** (`CPI=1.359`) | **73.6 MIPS** | **3/3 PASS** |
| **全部 4 项总计 (`TOTAL`)** | 70,001 | **62,833** (**-10.2% / 1.11×**) | 38,757 | 0.554 / **0.617** | 55.4 / **61.7 MIPS** | **4/4 PASS** |

## 2. 板载 Linux 综合跑分（`nx4_bench.c`）

`sw/linux/build_linux.sh` 已自动静态编译并安装至 `/usr/bin/nx4_bench`；板载启动 Linux Shell 后直接运行：

```sh
nx4_bench            # 默认 50 轮 CPU 复合基准 + 4 MiB DDR2 + 1 MiB /mnt/sd + 10 帧 /dev/fb0
nx4_bench 200 /mnt/sd
```

也可直接克隆标准 [CoreMark](https://github.com/eembc/coremark) 在板载 Linux（或交叉编译）运行：

```bash
riscv32-buildroot-linux-gnu-gcc -O2 -static -march=rv32ima_zicsr_zifencei -mabi=ilp32 \
  -DPERFORMANCE_RUN=1 -DITERATIONS=1000 -Icoremark/posix -Icoremark \
  coremark/*.c coremark/posix/core_portme.c -o coremark_rv32
```
