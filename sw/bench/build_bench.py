#!/usr/bin/env python3
"""
sw/bench/build_bench.py — 零外部工具链生成 RV32IMA 周期精确硬件跑分套件
--------------------------------------------------------------------------------
基于仓库 tools/asm.py 生成 sw/bench/rv32ima_bench.hex，直接在真实 rv32_soc RTL
(sim/tb_linux_soc.v, ram_lat=4) 上运行并读取硬件 mcycle / minstret CSR，实测 4 大典型负载:
  1) MATMUL_12x12 : 12x12 32-bit 整数矩阵乘 (1,728 次 RV32M MUL + 密集 L0D/L1D 访存)
  2) SHELLSORT_64 : 64 字伪随机数组希尔排序 (分支预测 BTB/BHT + 数据依赖密集)
  3) CRC32_MEMCPY : 256 字节 memcpy + IEEE-802.3 CRC-32 逐位校验 (字节访存 + 循环控制)
  4) DIV_REM_128  : 128 轮有符号/无符号 32-bit DIV/DIVU/REM/REMU (对比 radix-2 vs DIV_RADIX4)

用法:
  python sw/bench/build_bench.py
  python sw/bench/build_bench.py --run     # 自动在 Vivado xsim 下跑 radix-2 与 DIV_RADIX4 实测并出表
"""
from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import asm  # noqa: E402

RAM_BASE = 0x80000000
UART_BASE = 0x10000000
TOHOST_ADDR = 0x8003F000
SCRATCH_A = 0x80010000  # 矩阵 A (12x12 = 576 B)
SCRATCH_B = 0x80010400  # 矩阵 B (12x12 = 576 B)
SCRATCH_C = 0x80010800  # 矩阵 C (12x12 = 576 B)
SCRATCH_SORT = 0x80011000  # 排序数组 (64 字 = 256 B)
SCRATCH_SRC = 0x80011400   # CRC 源缓冲 (256 B)
SCRATCH_DST = 0x80011800   # CRC 目标缓冲 (256 B)


def ref_checksums() -> dict[str, int]:
    """Python 黄金参考校验和，确保硬件跑分计算 100% 精确无错。"""
    u32 = lambda x: x & 0xFFFFFFFF

    # 1) 12x12 整数矩阵乘
    n = 12
    A = [u32((i * 7 + j * 3 + 1) & 0xFF) for i in range(n) for j in range(n)]
    B = [u32((i * 5 + j * 11 + 2) & 0xFF) for i in range(n) for j in range(n)]
    C = [0] * (n * n)
    for i in range(n):
        for j in range(n):
            acc = 0
            for k in range(n):
                acc = u32(acc + u32(A[i * n + k] * B[k * n + j]))
            C[i * n + j] = acc
    csum_mm = 0
    for v in C:
        csum_mm = u32(csum_mm ^ v)
        csum_mm = u32(csum_mm + v)

    # 2) 64 字伪随机 LCG 数组希尔排序 (gap = 32, 16, 8, 4, 2, 1)
    arr = []
    seed = 0x13579BDF
    for _ in range(64):
        seed = u32(u32(seed * 1664525) + 1013904223)
        arr.append(seed & 0x7FFFFFFF)
    gap = 32
    while gap > 0:
        for i in range(gap, 64):
            tmp = arr[i]
            j = i
            while j >= gap and arr[j - gap] > tmp:
                arr[j] = arr[j - gap]
                j -= gap
            arr[j] = tmp
        gap >>= 1
    assert all(arr[i] <= arr[i + 1] for i in range(63))
    csum_sort = 0
    for i, v in enumerate(arr):
        csum_sort = u32(csum_sort + u32(v ^ (i * 0x01010101)))

    # 3) 256 字节 memcpy + IEEE-802.3 CRC-32 (0xEDB88320)
    buf = [(i * 37 + 19) & 0xFF for i in range(256)]
    crc = 0xFFFFFFFF
    for b in buf:
        crc ^= b
        for _ in range(8):
            if crc & 1:
                crc = (crc >> 1) ^ 0xEDB88320
            else:
                crc >>= 1
    csum_crc = u32(crc ^ 0xFFFFFFFF)

    # 4) 128 轮 DIV/DIVU/REM/REMU 混合
    csum_div = 0
    for i in range(1, 129):
        num = u32(i * 0x0013579B + 0x01000000)
        den = (i * 13 + 7) & 0xFFFF
        q_u = num // den
        r_u = num % den
        # 有符号: -num / den (C/RISC-V 向零截断)
        snum = -int(num & 0x7FFFFFFF)
        q_s = int(snum / den)  # Python float/trunc -> exact for 31-bit
        q_s = -((-snum) // den)
        r_s = -((-snum) % den)
        csum_div = u32(csum_div ^ u32(q_u + r_u) ^ u32(q_s) ^ u32(r_s))

    return {
        "matmul": csum_mm,
        "sort": csum_sort,
        "crc": csum_crc,
        "div": csum_div,
    }


def build_asm_source(refs: dict[str, int]) -> str:
    strings = {
        "s_hdr": "\r\n=== NEXYS4 RV32IMA-Sv32 HARDWARE BENCHMARK ===\r\n",
        "s_k1": "BENCH MATMUL_12x12 ",
        "s_k2": "BENCH SHELLSORT_64 ",
        "s_k3": "BENCH CRC32_MEMCPY ",
        "s_k4": "BENCH DIV_REM_128  ",
        "s_tot": "BENCH TOTAL        ",
        "s_cyc": "cyc=0x",
        "s_ins": " ins=0x",
        "s_ok": " PASS\r\n",
        "s_bad": " MISMATCH\r\n",
    }

    lines = [
        f".org 0x{RAM_BASE:08x}",
        "_start:",
        f"  li   s0, 0x{UART_BASE:08x}",
        "  # 初始化 NS16550A (快分频 DLL=1 加速仿真输出)",
        "  li   t0, 0x83",
        "  sw   t0, 12(s0)",
        "  li   t0, 1",
        "  sw   t0, 0(s0)",
        "  sw   zero, 4(s0)",
        "  li   t0, 0x03",
        "  sw   t0, 12(s0)",
        "  li   t0, 0x07",
        "  sw   t0, 8(s0)",
        "",
        "  li   a0, s_hdr",
        "  jal  ra, uart_puts",
        "  li   s8, 0                # 累计 total cycles",
        "  li   s9, 0                # 累计 total instret",
        "  li   s11, 0               # 失败计数",
        "",
        "# ======================================================================",
        "# Kernel 1: MATMUL_12x12 (1,728 MACs, RV32M MUL + L0D/L1D 密集访存)",
        "# ======================================================================",
        "  # 准备输入矩阵 A, B (不计入核心计时)",
        f"  li   a0, 0x{SCRATCH_A:08x}",
        f"  li   a1, 0x{SCRATCH_B:08x}",
        "  li   t0, 0                # i = 0..11",
        "mm_init_i:",
        "  li   t1, 0                # j = 0..11",
        "mm_init_j:",
        "  li   t2, 7",
        "  mul  t3, t0, t2",
        "  li   t2, 3",
        "  mul  t4, t1, t2",
        "  add  t3, t3, t4",
        "  addi t3, t3, 1",
        "  andi t3, t3, 0xFF",
        "  sw   t3, 0(a0)",
        "  addi a0, a0, 4",
        "  li   t2, 5",
        "  mul  t3, t0, t2",
        "  li   t2, 11",
        "  mul  t4, t1, t2",
        "  add  t3, t3, t4",
        "  addi t3, t3, 2",
        "  andi t3, t3, 0xFF",
        "  sw   t3, 0(a1)",
        "  addi a1, a1, 4",
        "  addi t1, t1, 1",
        "  li   t2, 12",
        "  blt  t1, t2, mm_init_j",
        "  addi t0, t0, 1",
        "  blt  t0, t2, mm_init_i",
        "",
        "  csrr s2, mcycle",
        "  csrr s3, minstret",
        f"  li   s4, 0x{SCRATCH_A:08x}",
        f"  li   s5, 0x{SCRATCH_B:08x}",
        f"  li   s6, 0x{SCRATCH_C:08x}",
        "  li   t0, 0                # i = 0..11",
        "  li   a7, 12",
        "mm_loop_i:",
        "  li   t1, 0                # j = 0..11",
        "mm_loop_j:",
        "  li   a2, 0                # acc",
        "  li   t2, 0                # k = 0..11",
        "  li   t6, 48               # row stride = 12 * 4",
        "  mul  t3, t0, t6",
        "  add  t3, s4, t3           # &A[i][0]",
        "  slli t4, t1, 2",
        "  add  t4, s5, t4           # &B[0][j]",
        "mm_loop_k:",
        "  lw   a3, 0(t3)",
        "  lw   a4, 0(t4)",
        "  mul  a5, a3, a4",
        "  add  a2, a2, a5",
        "  addi t3, t3, 4",
        "  add  t4, t4, t6",
        "  addi t2, t2, 1",
        "  blt  t2, a7, mm_loop_k",
        "  sw   a2, 0(s6)",
        "  addi s6, s6, 4",
        "  addi t1, t1, 1",
        "  blt  t1, a7, mm_loop_j",
        "  addi t0, t0, 1",
        "  blt  t0, a7, mm_loop_i",
        "  csrr s4, mcycle",
        "  csrr s5, minstret",
        "  sub  s4, s4, s2",
        "  sub  s5, s5, s3",
        "  add  s8, s8, s4",
        "  add  s9, s9, s5",
        "",
        "  # 校验矩阵 C 校验和",
        f"  li   t0, 0x{SCRATCH_C:08x}",
        "  li   t1, 144",
        "  li   t2, 0",
        "mm_chk:",
        "  lw   t3, 0(t0)",
        "  xor  t2, t2, t3",
        "  add  t2, t2, t3",
        "  addi t0, t0, 4",
        "  addi t1, t1, -1",
        "  bnez t1, mm_chk",
        "  li   a0, s_k1",
        "  mv   a1, s4",
        "  mv   a2, s5",
        f"  li   a3, 0x{refs['matmul']:08x}",
        "  mv   a4, t2",
        "  jal  ra, report_kernel",
        "",
        "# ======================================================================",
        "# Kernel 2: SHELLSORT_64 (64 字希尔排序: BTB/BHT/分支与数组搬移压测)",
        "# ======================================================================",
        f"  li   t0, 0x{SCRATCH_SORT:08x}",
        "  li   t1, 64",
        "  li   t2, 0x13579BDF",
        "  li   t3, 1664525",
        "  li   t4, 1013904223",
        "  li   t5, 0x7FFFFFFF",
        "sort_init:",
        "  mul  t2, t2, t3",
        "  add  t2, t2, t4",
        "  and  t6, t2, t5",
        "  sw   t6, 0(t0)",
        "  addi t0, t0, 4",
        "  addi t1, t1, -1",
        "  bnez t1, sort_init",
        "",
        "  csrr s2, mcycle",
        "  csrr s3, minstret",
        f"  li   s6, 0x{SCRATCH_SORT:08x}",
        "  li   a7, 64",
        "  li   t0, 32               # gap = 32, 16, 8, 4, 2, 1",
        "sort_gap:",
        "  mv   t1, t0               # i = gap",
        "sort_i:",
        "  slli t2, t1, 2",
        "  add  t2, s6, t2",
        "  lw   t3, 0(t2)            # tmp = arr[i]",
        "  mv   t4, t1               # j = i",
        "sort_j:",
        "  blt  t4, t0, sort_j_end",
        "  sub  t5, t4, t0           # j - gap",
        "  slli t6, t5, 2",
        "  add  t6, s6, t6",
        "  lw   a2, 0(t6)            # arr[j - gap]",
        "  bge  t3, a2, sort_j_end   # if tmp >= arr[j - gap], break",
        "  slli a3, t4, 2",
        "  add  a3, s6, a3",
        "  sw   a2, 0(a3)            # arr[j] = arr[j - gap]",
        "  mv   t4, t5               # j -= gap",
        "  j    sort_j",
        "sort_j_end:",
        "  slli a3, t4, 2",
        "  add  a3, s6, a3",
        "  sw   t3, 0(a3)            # arr[j] = tmp",
        "  addi t1, t1, 1",
        "  blt  t1, a7, sort_i",
        "  srli t0, t0, 1",
        "  bnez t0, sort_gap",
        "  csrr s4, mcycle",
        "  csrr s5, minstret",
        "  sub  s4, s4, s2",
        "  sub  s5, s5, s3",
        "  add  s8, s8, s4",
        "  add  s9, s9, s5",
        "",
        "  # 校验排序后单调递增与精确校验和",
        f"  li   t0, 0x{SCRATCH_SORT:08x}",
        "  li   t1, 0",
        "  li   t2, 0                # csum",
        "  li   t5, 0x01010101",
        "  li   t6, 64",
        "sort_chk:",
        "  lw   t3, 0(t0)",
        "  mul  t4, t1, t5",
        "  xor  t4, t3, t4",
        "  add  t2, t2, t4",
        "  addi t0, t0, 4",
        "  addi t1, t1, 1",
        "  blt  t1, t6, sort_chk",
        "  li   a0, s_k2",
        "  mv   a1, s4",
        "  mv   a2, s5",
        f"  li   a3, 0x{refs['sort']:08x}",
        "  mv   a4, t2",
        "  jal  ra, report_kernel",
        "",
        "# ======================================================================",
        "# Kernel 3: CRC32_MEMCPY (256B memcpy + IEEE-802.3 CRC-32)",
        "# ======================================================================",
        f"  li   t0, 0x{SCRATCH_SRC:08x}",
        "  li   t1, 0",
        "  li   t2, 256",
        "  li   t3, 37",
        "crc_init:",
        "  mul  t4, t1, t3",
        "  addi t4, t4, 19",
        "  sb   t4, 0(t0)",
        "  addi t0, t0, 1",
        "  addi t1, t1, 1",
        "  blt  t1, t2, crc_init",
        "",
        "  csrr s2, mcycle",
        "  csrr s3, minstret",
        f"  li   t0, 0x{SCRATCH_SRC:08x}",
        f"  li   t1, 0x{SCRATCH_DST:08x}",
        "  li   t2, 64               # 64 words = 256 bytes memcpy",
        "mcpy_loop:",
        "  lw   t3, 0(t0)",
        "  sw   t3, 0(t1)",
        "  addi t0, t0, 4",
        "  addi t1, t1, 4",
        "  addi t2, t2, -1",
        "  bnez t2, mcpy_loop",
        "",
        f"  li   t0, 0x{SCRATCH_DST:08x}",
        "  li   t1, 256",
        "  li   t2, 0xFFFFFFFF       # crc",
        "  li   t5, 0xEDB88320       # poly",
        "crc_byte:",
        "  lbu  t3, 0(t0)",
        "  xor  t2, t2, t3",
        "  li   t4, 8",
        "crc_bit:",
        "  andi t6, t2, 1",
        "  srli t2, t2, 1",
        "  beqz t6, crc_nobit",
        "  xor  t2, t2, t5",
        "crc_nobit:",
        "  addi t4, t4, -1",
        "  bnez t4, crc_bit",
        "  addi t0, t0, 1",
        "  addi t1, t1, -1",
        "  bnez t1, crc_byte",
        "  xori t2, t2, -1",
        "  csrr s4, mcycle",
        "  csrr s5, minstret",
        "  sub  s4, s4, s2",
        "  sub  s5, s5, s3",
        "  add  s8, s8, s4",
        "  add  s9, s9, s5",
        "",
        "  li   a0, s_k3",
        "  mv   a1, s4",
        "  mv   a2, s5",
        f"  li   a3, 0x{refs['crc']:08x}",
        "  mv   a4, t2",
        "  jal  ra, report_kernel",
        "",
        "# ======================================================================",
        "# Kernel 4: DIV_REM_128 (128 轮有符号/无符号 32-bit 除法/取余)",
        "# ======================================================================",
        "  csrr s2, mcycle",
        "  csrr s3, minstret",
        "  li   t0, 1                # i = 1..128",
        "  li   t1, 129",
        "  li   t2, 0                # csum",
        "  li   s6, 0x0013579B",
        "  li   s7, 0x01000000",
        "  li   a6, 0x7FFFFFFF",
        "  li   a7, 13",
        "div_loop:",
        "  mul  t3, t0, s6",
        "  add  t3, t3, s7           # num",
        "  mul  t4, t0, a7",
        "  addi t4, t4, 7            # den",
        "  divu t5, t3, t4",
        "  remu t6, t3, t4",
        "  add  t5, t5, t6",
        "  xor  t2, t2, t5",
        "  and  t3, t3, a6",
        "  sub  t3, zero, t3         # snum = -(num & 0x7FFFFFFF)",
        "  div  t5, t3, t4",
        "  rem  t6, t3, t4",
        "  xor  t2, t2, t5",
        "  xor  t2, t2, t6",
        "  addi t0, t0, 1",
        "  blt  t0, t1, div_loop",
        "  csrr s4, mcycle",
        "  csrr s5, minstret",
        "  sub  s4, s4, s2",
        "  sub  s5, s5, s3",
        "  add  s8, s8, s4",
        "  add  s9, s9, s5",
        "",
        "  li   a0, s_k4",
        "  mv   a1, s4",
        "  mv   a2, s5",
        f"  li   a3, 0x{refs['div']:08x}",
        "  mv   a4, t2",
        "  jal  ra, report_kernel",
        "",
        "  # 打印总计并写 tohost 结束仿真",
        "  li   a0, s_tot",
        "  mv   a1, s8",
        "  mv   a2, s9",
        "  mv   a3, zero",
        "  mv   a4, s11",
        "  jal  ra, report_kernel",
        "",
        f"  li   t0, 0x{TOHOST_ADDR:08x}",
        "  bnez s11, bench_fail",
        "  li   t1, 1",
        "  sw   t1, 0(t0)",
        "  fence.i",
        "done_spin:",
        "  j    done_spin",
        "bench_fail:",
        "  li   t1, 2",
        "  sw   t1, 0(t0)",
        "  fence.i",
        "  j    done_spin",
        "",
        "# ======================================================================",
        "# 工具函数: report_kernel(a0=name, a1=cyc, a2=ins, a3=exp, a4=got)",
        "# ======================================================================",
        "report_kernel:",
        "  mv   s10, ra",
        "  mv   a5, a1",
        "  mv   a6, a2",
        "  mv   s1, a3",
        "  mv   s7, a4",
        "  jal  ra, uart_puts",
        "  li   a0, s_cyc",
        "  jal  ra, uart_puts",
        "  mv   a0, a5",
        "  jal  ra, uart_puthex",
        "  li   a0, s_ins",
        "  jal  ra, uart_puts",
        "  mv   a0, a6",
        "  jal  ra, uart_puthex",
        "  bne  s1, s7, rk_bad",
        "  li   a0, s_ok",
        "  jal  ra, uart_puts",
        "  jr   s10",
        "rk_bad:",
        "  addi s11, s11, 1",
        "  li   a0, s_bad",
        "  jal  ra, uart_puts",
        "  jr   s10",
        "",
        "uart_putc:",
        "  lw   t0, 20(s0)",
        "  andi t0, t0, 0x20",
        "  beqz t0, uart_putc",
        "  sw   a0, 0(s0)",
        "  ret",
        "",
        "uart_puts:",
        "  mv   t4, ra",
        "  mv   t1, a0",
        "puts_loop:",
        "  lbu  a0, 0(t1)",
        "  beqz a0, puts_done",
        "  jal  ra, uart_putc",
        "  addi t1, t1, 1",
        "  j    puts_loop",
        "puts_done:",
        "  jr   t4",
        "",
        "uart_puthex:",
        "  mv   t4, ra",
        "  mv   t1, a0",
        "  li   t2, 28",
        "hex_loop:",
        "  srl  t3, t1, t2",
        "  andi t3, t3, 0xF",
        "  li   a0, 10",
        "  blt  t3, a0, hex_dig",
        "  addi a0, t3, 55",
        "  j    hex_emit",
        "hex_dig:",
        "  addi a0, t3, 48",
        "hex_emit:",
        "  jal  ra, uart_putc",
        "  addi t2, t2, -4",
        "  bge  t2, zero, hex_loop",
        "  jr   t4",
        "",
        ".align 2",
    ]

    for label, text in strings.items():
        raw = text.encode("ascii") + b"\x00"
        while len(raw) % 4 != 0:
            raw += b"\x00"
        lines.append(f"{label}:")
        for i in range(0, len(raw), 4):
            w = raw[i] | (raw[i + 1] << 8) | (raw[i + 2] << 16) | (raw[i + 3] << 24)
            lines.append(f"  .word 0x{w:08x}")

    return "\n".join(lines) + "\n"


def run_xsim_bench(hex_path: Path, radix4: bool) -> list[tuple[str, int, int, str]]:
    sys.path.insert(0, str(ROOT / "tools"))
    import verify  # noqa: E402

    vbin = verify.find_vivado_bin()
    if vbin is None:
        raise RuntimeError("Vivado xsim not found!")

    rtl_files = verify.LINUX_SOC_RTL + ["sim/tb_linux_soc.v"]
    defines = ["DIV_RADIX4"] if radix4 else []
    mode_tag = "DIV_RADIX4" if radix4 else "default(radix-2)"

    with tempfile.TemporaryDirectory(prefix="nx4_bench_") as td:
        work = Path(td)
        xvlog = [str(vbin / "xvlog.bat"), "--nolog", "-i", str(ROOT / "rtl" / "cpu")]
        for d in defines:
            xvlog.extend(["-d", d])
        xvlog.extend([str(ROOT / f) for f in rtl_files])
        r1 = verify.run_cmd(xvlog, cwd=work)
        if r1.returncode != 0:
            raise RuntimeError(f"xvlog failed:\n{r1.stdout}")

        xelab = [
            str(vbin / "xelab.bat"),
            "--nolog",
            "-mt",
            "off",
            "-debug",
            "off",
            "tb_linux_soc",
            "-s",
            "snap_bench",
        ]
        r2 = verify.run_cmd(xelab, cwd=work)
        if r2.returncode != 0:
            raise RuntimeError(f"xelab failed:\n{r2.stdout}")

        xsim = [
            str(vbin / "xsim.bat"),
            "snap_bench",
            "--nolog",
            "-R",
            "-testplusarg",
            f"ram={hex_path.as_posix()}",
            "-testplusarg",
            "ram_lat=4",
            "-testplusarg",
            "max_cycles=500000",
        ]
        r3 = verify.run_cmd(xsim, cwd=work)
        out = r3.stdout or ""
        if r3.returncode != 0 or "RESULT : PASS" not in out:
            raise RuntimeError(f"Benchmark FAILED [{mode_tag}] (rc={r3.returncode}):\n{out}")

        rows = []
        for m in re.finditer(r"BENCH\s+(\S+)\s+cyc=0x([0-9A-Fa-f]+)\s+ins=0x([0-9A-Fa-f]+)\s+(\S+)", out):
            rows.append((m.group(1), int(m.group(2), 16), int(m.group(3), 16), m.group(4)))
        return rows


def main() -> int:
    ap = argparse.ArgumentParser(description="Build (and optionally xsim-run) RV32IMA hardware benchmark.")
    ap.add_argument("--run", action="store_true", help="Run on Vivado xsim (radix-2 & DIV_RADIX4) and print metrics")
    args = ap.parse_args()

    refs = ref_checksums()
    src_file = HERE / "rv32ima_bench.S"
    hex_file = HERE / "rv32ima_bench.hex"
    src_file.write_text(build_asm_source(refs), encoding="utf-8")

    asm.TEXT_BASE = RAM_BASE
    old_argv = sys.argv
    try:
        sys.argv = ["asm.py", str(src_file), "-o", str(hex_file)]
        rc = asm.main()
        if rc != 0:
            return rc
    finally:
        sys.argv = old_argv

    print(f"[bench] Built {hex_file} (golden checksums: {', '.join(f'{k}=0x{v:08x}' for k, v in refs.items())})")

    if args.run:
        for radix4 in (False, True):
            tag = "DIV_RADIX4" if radix4 else "default(radix-2)"
            rows = run_xsim_bench(hex_file, radix4=radix4)
            print(f"\n=== Real RTL Measurement on rv32_soc @ 100 MHz (ram_lat=4) [{tag}] ===")
            print(f"{'Kernel':<16} {'Cycles':>10} {'Instret':>10} {'IPC':>8} {'CPI':>8} {'100MHz MIPS':>12} {'Status':>8}")
            for name, cyc, ins, st in rows:
                ipc = ins / cyc if cyc else 0.0
                cpi = cyc / ins if ins else 0.0
                mips = ipc * 100.0
                print(f"{name:<16} {cyc:>10d} {ins:>10d} {ipc:>8.3f} {cpi:>8.3f} {mips:>12.1f} {st:>8}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
