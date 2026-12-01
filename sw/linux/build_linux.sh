#!/usr/bin/env bash
# ============================================================================
# sw/linux/build_linux.sh — 在 Linux / WSL2 一键编译 OpenSBI + Sv32 Linux + BusyBox
# ----------------------------------------------------------------------------
# 依赖工具 (Ubuntu 22.04/24.04):
#   sudo apt install -y gcc-riscv64-linux-gnu device-tree-compiler \
#       bc bison flex libssl-dev libelf-dev cpio make git python3 curl
# 注意:
#   Ubuntu 的 gcc-riscv64-linux-gnu 支持 multilib 或需 riscv32 工具链;
#   若发行版未带 32 位 multilib glibc，建议用 Buildroot (configs/qemu_riscv32_virt_defconfig)
#   或 Bootlin 预编译 riscv32-ilp32-glibc 工具链:
#     https://toolchains.bootlin.com/ (arch=riscv32-ilp32d / riscv32-ilp32, NO FPU!)
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${WORK_DIR:-$PWD/build_linux_rv32}"
CROSS_COMPILE="${CROSS_COMPILE:-riscv32-buildroot-linux-gnu-}"
JOBS="${JOBS:-$(nproc)}"

OPENSBI_VER="${OPENSBI_VER:-v1.5.1}"
LINUX_VER="${LINUX_VER:-v6.6.60}"
BUSYBOX_VER="${BUSYBOX_VER:-1_36_1}"
ENABLE_SHECC="${ENABLE_SHECC:-1}"
ROOTFS_MB="${ROOTFS_MB:-64}"
SWAP_MB="${SWAP_MB:-256}"

mkdir -p "$WORK_DIR"
cd "$WORK_DIR"

echo "=== [1/6] Compile Device Tree (nexys4_rv32_sv32.dtb) ==="
dtc -I dts -O dtb -o "$WORK_DIR/nexys4_rv32_sv32.dtb" "$SCRIPT_DIR/nexys4_rv32_sv32.dts"

echo "=== [2/6] Build Minimal Static BusyBox initramfs (RV32IMA, soft-float) ==="
if [ ! -d busybox ]; then
  git clone --depth 1 --branch "$BUSYBOX_VER" https://git.busybox.net/busybox
fi
make -C busybox ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" defconfig
sed -i 's/# CONFIG_STATIC is not set/CONFIG_STATIC=y/' busybox/.config
sed -i 's/CONFIG_TC=y/# CONFIG_TC is not set/' busybox/.config
make -C busybox ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" \
  EXTRA_CFLAGS="-march=rv32ima_zicsr_zifencei -mabi=ilp32" -j"$JOBS"
make -C busybox ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" CONFIG_PREFIX="$WORK_DIR/rootfs" install

mkdir -p "$WORK_DIR/rootfs"/{dev,proc,sys,tmp,etc,mnt,root,root/examples,usr/bin}
"${CROSS_COMPILE}gcc" -O2 -static -march=rv32ima_zicsr_zifencei -mabi=ilp32 \
  -o "$WORK_DIR/rootfs/usr/bin/ov5640_demo" "$SCRIPT_DIR/ov5640_demo.c"
"${CROSS_COMPILE}gcc" -O2 -static -march=rv32ima_zicsr_zifencei -mabi=ilp32 \
  -o "$WORK_DIR/rootfs/usr/bin/nx4_bench" "$SCRIPT_DIR/../bench/nx4_bench.c"
"${CROSS_COMPILE}gcc" -O2 -static -march=rv32ima_zicsr_zifencei -mabi=ilp32 \
  -I "$SCRIPT_DIR/../sdk" \
  -o "$WORK_DIR/rootfs/usr/bin/nx4_board_demo" "$SCRIPT_DIR/../sdk/nx4_board_demo.c"
cp "$SCRIPT_DIR/../sdk/examples/"*.c "$WORK_DIR/rootfs/root/examples/"

if [ "$ENABLE_SHECC" = "1" ]; then
  echo "=== [2b/6] Build On-Board Self-Hosted RV32IM C Compiler (shecc -> /usr/bin/cc) ==="
  if [ ! -d shecc ]; then
    git clone --depth 1 https://github.com/sysprog21/shecc.git
  fi
  make -C shecc config ARCH=riscv DYNLINK=0 USE_QEMU=0
  # Nexys 4 DDR 硬件为纯 RV32IMA 软浮点 (ILP32, EF_RISCV_FLOAT_ABI_SOFT = 0x0)
  sed -i 's/#define ELF_FLAGS 0x4/#define ELF_FLAGS 0x0/' shecc/config
  make -C shecc out/libc.inc ARCH=riscv DYNLINK=0 USE_QEMU=0
  (
    cd shecc
    "${CROSS_COMPILE}gcc" -O2 -static -std=c99 -fwrapv \
      -march=rv32ima_zicsr_zifencei -mabi=ilp32 \
      -o "$WORK_DIR/rootfs/usr/bin/shecc" src/main.c
  )
  ln -sf shecc "$WORK_DIR/rootfs/usr/bin/cc"
fi

cat > "$WORK_DIR/rootfs/init" <<'EOF'
#!/bin/sh
mount -t proc none /proc
mount -t sysfs none /sys
mount -t devtmpfs none /dev 2>/dev/null || true
# 放行 U-mode 只读硬件周期/退休计数器 (供 nx4_bench 读取 IPC/MIPS)
echo 1 > /proc/sys/kernel/perf_user_access 2>/dev/null || true
echo ""
echo "=============================================="
echo "  Welcome to Nexys 4 DDR RV32IMA-Sv32 Linux!"
echo "=============================================="
uname -a
cat /proc/cpuinfo
if [ -b /dev/mmcblk0p2 ]; then
  mkdir -p /mnt/sd
  if mount -t ext4 /dev/mmcblk0p2 /mnt/sd 2>/dev/null; then
    echo "[SD] Mounted /dev/mmcblk0p2 (ext4) -> /mnt/sd"
  fi
fi
if [ -b /dev/mmcblk0p3 ]; then
  echo "[SD] Swap partition detected: /dev/mmcblk0p3 (run: mkswap /dev/mmcblk0p3 && swapon /dev/mmcblk0p3)"
fi
if [ -x /usr/bin/cc ]; then
  echo "[C]  Self-hosted RV32IM C compiler ready: cc -o hello /root/examples/hello.c && ./hello"
fi
echo "[UI] Board demos ready: nx4_board_demo | ov5640_demo | nx4_bench"
# 独立桌面模式: 在 VGA+USB 键盘 (/dev/tty1) 后台拉起独立交互 Shell (cttyhack 确保 Ctrl-C/作业控制可用)，同时保留 UART 控制台
if [ -c /dev/tty1 ]; then
  if command -v cttyhack >/dev/null 2>&1; then
    setsid cttyhack /bin/sh </dev/tty1 >/dev/tty1 2>&1 &
  else
    setsid /bin/sh </dev/tty1 >/dev/tty1 2>&1 &
  fi
fi
exec /bin/sh
EOF
chmod +x "$WORK_DIR/rootfs/init"
(cd "$WORK_DIR/rootfs" && find . | cpio -H newc -o | gzip -9 > "$WORK_DIR/initramfs.cpio.gz")

echo "=== [3/6] Build Optional Persistent ext4 Rootfs Image (rootfs.ext4, ${ROOTFS_MB} MiB) ==="
ROOTFS_ARGS=()
if command -v mke2fs >/dev/null 2>&1; then
  rm -f "$WORK_DIR/rootfs.ext4"
  truncate -s "${ROOTFS_MB}M" "$WORK_DIR/rootfs.ext4"
  mke2fs -t ext4 -d "$WORK_DIR/rootfs" -L "NX4_ROOTFS" -F "$WORK_DIR/rootfs.ext4"
  ROOTFS_ARGS=(--rootfs "$WORK_DIR/rootfs.ext4")
else
  echo "[WARN] mke2fs (e2fsprogs) not found; creating empty ${ROOTFS_MB} MiB Part 2 slot"
  ROOTFS_ARGS=(--rootfs-mb "$ROOTFS_MB")
fi

echo "=== [4/6] Build Linux $LINUX_VER (RV32IMA + Sv32 + sifive,spi0/mmc_spi + ext4) ==="
if [ ! -d linux ]; then
  git clone --depth 1 --branch "$LINUX_VER" https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git
fi
make -C linux ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" rv32_defconfig
linux/scripts/kconfig/merge_config.sh -m -O linux linux/.config "$SCRIPT_DIR/linux_sv32_defconfig"
echo "CONFIG_INITRAMFS_SOURCE=\"$WORK_DIR/initramfs.cpio.gz\"" >> linux/.config
make -C linux ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" olddefconfig
make -C linux ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS" Image

echo "=== [5/6] Build OpenSBI $OPENSBI_VER (fw_payload.bin @ 0x8000_0000, S-mode Linux @ 0x8040_0000) ==="
if [ ! -d opensbi ]; then
  git clone --depth 1 --branch "$OPENSBI_VER" https://github.com/riscv-software-src/opensbi.git
fi
make -C opensbi \
  CROSS_COMPILE="$CROSS_COMPILE" \
  PLATFORM=generic \
  PLATFORM_RISCV_XLEN=32 \
  PLATFORM_RISCV_ISA=rv32ima_zicsr_zifencei \
  PLATFORM_RISCV_ABI=ilp32 \
  FW_TEXT_START=0x80000000 \
  FW_PAYLOAD_OFFSET=0x400000 \
  FW_FDT_PATH="$WORK_DIR/nexys4_rv32_sv32.dtb" \
  FW_PAYLOAD_PATH="$WORK_DIR/linux/arch/riscv/boot/Image" \
  -j"$JOBS"

FW_BIN="$WORK_DIR/opensbi/build/platform/generic/firmware/fw_payload.bin"
cp "$FW_BIN" "$WORK_DIR/fw_payload.bin"

echo "=== [6/6] Pack Nexys 4 DDR MBR+NX4L microSD Image (sd_linux.img) ==="
python3 "$SCRIPT_DIR/mk_sd_image.py" "$WORK_DIR/fw_payload.bin" \
  "${ROOTFS_ARGS[@]}" \
  --swap-mb "$SWAP_MB" \
  -o "$WORK_DIR/sd_linux.img"
echo "=== DONE! Artifacts in $WORK_DIR ==="
echo "  1) Verilator : make -C sim/verilator run SD=$WORK_DIR/sd_linux.img"
echo "  2) microSD   : sudo dd if=$WORK_DIR/sd_linux.img of=/dev/sdX bs=1M status=progress conv=fsync"
echo "  3) UART      : python3 sw/bootrom_linux/send_uart.py COMx $WORK_DIR/fw_payload.bin"
