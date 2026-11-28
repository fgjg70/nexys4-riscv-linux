#!/usr/bin/env python3
"""
sw/linux/mk_sd_image.py — Nexys 4 DDR microSD (含 32 GB SDHC) 镜像打包工具
--------------------------------------------------------------------------------
默认采用 MBR + LBA 1 布局（保留标准分区表供 Linux /dev/mmcblk0p1..p3 直接挂载）：
  - LBA 0            : 标准 512 B MBR 分区表 (0x55AA)
                         * 分区 1 (0xDA, LBA 2048 起): OpenSBI fw_payload.bin (+ 可选 DTB)
                         * 分区 2 (0x83, 可选): Linux ext4 持久化根文件系统 (/dev/mmcblk0p2)
                         * 分区 3 (0x82, 可选): Linux swap 交换分区 (/dev/mmcblk0p3)
  - LBA 1            : 32 B NX4L 引导头（BootROM 读 LBA 0 发现非 NX4L 后自动回退 LBA 1）
  - LBA 2048+        : fw_payload.bin (+ 可选独立 DTB)

同时兼容 --raw 模式（旧版 LBA 0 直写 NX4L 头，适用于极简仿真镜像）。

用法示例:
  # 1) 标准 MBR + LBA 1 引导镜像 (仅 Partition 1)
  python sw/linux/mk_sd_image.py fw_payload.bin -o sd_linux.img

  # 2) 带持久化 ext4 根文件系统与 256 MB Swap 的完整镜像 (适合 32 GB microSD)
  python sw/linux/mk_sd_image.py fw_payload.bin --rootfs rootfs.ext4 --swap-mb 256 -o sd_linux.img

  # 3) 兼容旧版 LBA 0 Raw 镜像
  python sw/linux/mk_sd_image.py fw_payload.bin --raw -o sd_raw.img
"""
from __future__ import annotations

import argparse
import shutil
import struct
from pathlib import Path

MAGIC_NX4L = 0x4E58344C  # 'NX4L'
SECTOR = 512
MBR_BOOT_START_LBA = 2048  # 1 MiB 对齐，避开 MBR(0) 与 NX4L(1)
ALIGN_SECTORS = 2048       # 1 MiB 分区对齐


def ceil_div(a: int, b: int) -> int:
    return (a + b - 1) // b


def align_up(v: int, a: int) -> int:
    return ((v + a - 1) // a) * a


def pad_sector(b: bytes) -> bytes:
    rem = len(b) % SECTOR
    return b if rem == 0 else (b + b"\x00" * (SECTOR - rem))


def make_mbr_entry(part_type: int, start_lba: int, num_sectors: int, bootable: bool = False) -> bytes:
    status = 0x80 if bootable else 0x00
    # LBA 模式标准占位 CHS (0xFE, 0xFF, 0xFF)
    chs_start = bytes([0xFE, 0xFF, 0xFF])
    chs_end = bytes([0xFE, 0xFF, 0xFF])
    return struct.pack(
        "<B3sB3sII",
        status,
        chs_start,
        part_type,
        chs_end,
        start_lba & 0xFFFFFFFF,
        num_sectors & 0xFFFFFFFF,
    )


def build_nx4l_sector(
    load_addr: int,
    payload_len: int,
    payload_lba: int,
    dtb_addr: int,
    dtb_len: int,
    dtb_lba: int,
    entry_pc: int,
) -> bytes:
    hdr = struct.pack(
        "<IIIIIIII",
        MAGIC_NX4L,
        load_addr,
        payload_len,
        payload_lba,
        dtb_addr,
        dtb_len,
        dtb_lba,
        entry_pc,
    )
    return hdr + b"\x00" * (SECTOR - len(hdr))


def copy_file_at(dst_f, src_path: Path, offset_bytes: int) -> int:
    dst_f.seek(offset_bytes)
    with src_path.open("rb") as sf:
        shutil.copyfileobj(sf, dst_f, length=1024 * 1024)
    return src_path.stat().st_size


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Pack OpenSBI/Linux binary (+ optional ext4 rootfs & swap) into Nexys 4 DDR microSD image."
    )
    ap.add_argument("payload", type=Path, help="OpenSBI fw_payload.bin or raw payload binary")
    ap.add_argument("-o", "--output", type=Path, default=Path("sd_linux.img"))
    ap.add_argument("--load-addr", type=lambda s: int(s, 0), default=0x80000000)
    ap.add_argument("--entry-pc", type=lambda s: int(s, 0), default=0x80000000)
    ap.add_argument("--dtb", type=Path, default=None, help="Optional standalone .dtb file")
    ap.add_argument("--dtb-addr", type=lambda s: int(s, 0), default=0x87000000)
    ap.add_argument("--raw", action="store_true", help="Legacy raw layout (NX4L at LBA 0, no MBR)")
    ap.add_argument("--boot-mb", type=int, default=32, help="Partition 1 boot size in MiB (MBR mode, default: 32)")
    ap.add_argument("--rootfs", type=Path, default=None, help="Optional ext4 rootfs image for Partition 2 (/dev/mmcblk0p2)")
    ap.add_argument("--rootfs-mb", type=int, default=0, help="Override/blank Partition 2 size in MiB (if > rootfs file)")
    ap.add_argument("--swap-mb", type=int, default=0, help="Optional Linux swap Partition 3 size in MiB (/dev/mmcblk0p3)")
    args = ap.parse_args()

    payload = args.payload.read_bytes()
    payload_padded = pad_sector(payload)
    payload_secs = len(payload_padded) // SECTOR

    dtb_bytes = args.dtb.read_bytes() if args.dtb is not None else b""
    dtb_padded = pad_sector(dtb_bytes)
    dtb_secs = len(dtb_padded) // SECTOR
    dtb_addr = args.dtb_addr if dtb_bytes else 0

    if args.raw:
        payload_lba = 2
        dtb_lba = (payload_lba + payload_secs) if dtb_bytes else 0
        hdr_sec = build_nx4l_sector(
            args.load_addr, len(payload), payload_lba, dtb_addr, len(dtb_bytes), dtb_lba, args.entry_pc
        )
        img = hdr_sec + (b"\x00" * SECTOR) + payload_padded + dtb_padded
        args.output.write_bytes(img)
        print(f"[mk_sd_image] Wrote RAW {args.output} ({len(img)} bytes, {len(img)//SECTOR} sectors)")
        print(f"  NX4L    : LBA 0")
        print(f"  Payload : LBA {payload_lba}, {len(payload)} bytes -> 0x{args.load_addr:08x}, entry=0x{args.entry_pc:08x}")
        if dtb_bytes:
            print(f"  DTB     : LBA {dtb_lba}, {len(dtb_bytes)} bytes -> 0x{dtb_addr:08x}")
        return 0

    # ---- 标准 MBR (LBA 0) + NX4L (LBA 1) + Partitions 1..3 ----
    payload_lba = MBR_BOOT_START_LBA
    dtb_lba = (payload_lba + payload_secs) if dtb_bytes else 0
    boot_used_secs = payload_secs + dtb_secs
    boot_part_secs = max(align_up(boot_used_secs, ALIGN_SECTORS), args.boot_mb * 2048)

    entries: list[bytes] = [make_mbr_entry(0xDA, payload_lba, boot_part_secs, bootable=False)]
    next_lba = payload_lba + boot_part_secs

    rootfs_lba = 0
    rootfs_part_secs = 0
    rootfs_file_bytes = args.rootfs.stat().st_size if args.rootfs is not None else 0
    if args.rootfs is not None or args.rootfs_mb > 0:
        rootfs_lba = next_lba
        need_secs = ceil_div(rootfs_file_bytes, SECTOR) if rootfs_file_bytes else 0
        req_secs = args.rootfs_mb * 2048
        rootfs_part_secs = max(align_up(max(need_secs, 2048), ALIGN_SECTORS), req_secs)
        entries.append(make_mbr_entry(0x83, rootfs_lba, rootfs_part_secs, bootable=True))
        next_lba = rootfs_lba + rootfs_part_secs

    swap_lba = 0
    swap_part_secs = 0
    if args.swap_mb > 0:
        swap_lba = next_lba
        swap_part_secs = args.swap_mb * 2048
        entries.append(make_mbr_entry(0x82, swap_lba, swap_part_secs, bootable=False))
        next_lba = swap_lba + swap_part_secs

    while len(entries) < 4:
        entries.append(b"\x00" * 16)

    mbr = bytearray(SECTOR)
    # 磁盘签名 (4 字节 @ 0x1B8)
    struct.pack_into("<I", mbr, 0x1B8, 0x34584E4C)
    for idx, ent in enumerate(entries):
        mbr[446 + idx * 16 : 446 + (idx + 1) * 16] = ent
    mbr[510] = 0x55
    mbr[511] = 0xAA

    nx4l_sec = build_nx4l_sector(
        args.load_addr, len(payload), payload_lba, dtb_addr, len(dtb_bytes), dtb_lba, args.entry_pc
    )

    total_bytes = next_lba * SECTOR
    with args.output.open("wb") as f:
        f.truncate(total_bytes)
        f.seek(0)
        f.write(mbr)
        f.seek(SECTOR)
        f.write(nx4l_sec)
        f.seek(payload_lba * SECTOR)
        f.write(payload_padded)
        if dtb_padded:
            f.seek(dtb_lba * SECTOR)
            f.write(dtb_padded)
        if args.rootfs is not None:
            copy_file_at(f, args.rootfs, rootfs_lba * SECTOR)

    print(
        f"[mk_sd_image] Wrote MBR+NX4L {args.output} "
        f"({total_bytes / (1024 * 1024):.2f} MiB, {next_lba} sectors)"
    )
    print(f"  LBA 0   : Standard MBR partition table (0x55AA)")
    print(f"  LBA 1   : NX4L boot header -> entry=0x{args.entry_pc:08x}")
    print(
        f"  Part 1  : 0xDA Boot   LBA {payload_lba}..{payload_lba + boot_part_secs - 1} "
        f"({boot_part_secs // 2048} MiB), payload={len(payload)} B -> 0x{args.load_addr:08x}"
    )
    if dtb_bytes:
        print(f"            DTB @ LBA {dtb_lba}, {len(dtb_bytes)} B -> 0x{dtb_addr:08x}")
    if rootfs_part_secs:
        src_desc = str(args.rootfs) if args.rootfs else "empty ext4 slot"
        print(
            f"  Part 2  : 0x83 Linux  LBA {rootfs_lba}..{rootfs_lba + rootfs_part_secs - 1} "
            f"({rootfs_part_secs // 2048} MiB, {src_desc}) -> /dev/mmcblk0p2"
        )
    if swap_part_secs:
        print(
            f"  Part 3  : 0x82 Swap   LBA {swap_lba}..{swap_lba + swap_part_secs - 1} "
            f"({swap_part_secs // 2048} MiB) -> /dev/mmcblk0p3"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
