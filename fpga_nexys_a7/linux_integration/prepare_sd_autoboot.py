"""Prepare a removable-media boot image; never opens or writes a physical disk."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys

root = Path(__file__).resolve().parent
sys.path.insert(0, str(root/'host_python'))
import fdt

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--output-dir', type=Path, default=root/'hardware_4cff6a5/flash_20261202/sd_autoboot')
parser.add_argument('--base-dtb', type=Path)
parser.add_argument('--terminal', type=Path, default=None, help='Override terminal ELF (e.g. sw/linux/nx4_term/nx4_term.elf)')
parser.add_argument('--100mhz', dest='mhz100', action='store_true', help='Patch DTB for 100 MHz CPU + 800x600 SVGA framebuffer')
args = parser.parse_args()
out = args.output_dir.resolve()
out.mkdir(parents=True, exist_ok=True)
kernel = (root/'sv32_linux_75/linux-6.19.5.Image').read_bytes()
assert hashlib.sha256(kernel).hexdigest() == 'd5800f5b95c766c811f6bf6f2e5888c79bb92b8cae9f4bdbf9d2feb61c0c18a2'
firmware = (root/'opensbi-v1.5.1-verified/build/platform/generic/firmware/fw_jump.bin').read_bytes()
terminal_path = args.terminal.resolve() if args.terminal else (root/'linux_ui/rvui_upstream.elf')
terminal = terminal_path.read_bytes()
init = b'''#!/bin/sh
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mkdir -p /dev/pts /tmp
[ -c /dev/null ] || mknod /dev/null c 1 3
[ -c /dev/mem ] || mknod /dev/mem c 1 1
[ -c /dev/ptmx ] || mknod /dev/ptmx c 5 2
[ -c /dev/tty ] || mknod /dev/tty c 5 0
mount -t devpts devpts /dev/pts
cp /nx4/rvui_upstream.elf /tmp/rvui_upstream.elf
/tmp/rvui_upstream.elf </dev/null >/tmp/rvui_upstream.log 2>&1 &
nx4_terminal_pid=$!
sleep 2
if kill -0 "$nx4_terminal_pid" 2>/dev/null; then
    echo NX4_AUTOSTART_LINUX_TERMINAL
else
    echo NX4_AUTOSTART_TERMINAL_FAILED
    cat /tmp/rvui_upstream.log
fi
exec /bin/sh -i
'''
archive = bytearray()
for ino, (name, mode, data) in enumerate([
    ('nx4', 0o40755, b''), ('nx4/init', 0o100755, init),
    ('nx4/rvui_upstream.elf', 0o100755, terminal), ('TRAILER!!!', 0, b'')], 1):
    filename = name.encode()+b'\0'
    fields = [ino, mode, 0, 0, 2 if mode == 0o40755 else 1, 0, len(data), 0, 0, 0, 0, len(filename), 0]
    archive.extend(b'070701'+''.join(f'{value:08x}' for value in fields).encode())
    archive.extend(filename)
    archive.extend(b'\0'*(-len(archive)%4))
    archive.extend(data)
    archive.extend(b'\0'*(-len(archive)%4))
(out/'terminal_initramfs.cpio').write_bytes(archive)
initrd_address = 0x81800000
legacy_dtb = root/'hardware_4cff6a5/program_20261202/linux619_80mhz.dtb'
recorded_dtb = root/'hardware_4cff6a5/flash_20261202/linux_runtime/linux619_80mhz.dtb'
base_dtb = args.base_dtb or (legacy_dtb if legacy_dtb.is_file() else recorded_dtb)
tree = fdt.parse_dtb(base_dtb.read_bytes())
if args.mhz100:
    cpu_hz, tb_hz = 100000000, 1000000
    tree.set_property('model', 'Nexys 4 DDR RV32IMA-Sv32 Linux SoC (100 MHz)', '/')
    tree.set_property('clock-frequency', cpu_hz, '/clock-100m')
    tree.set_property('clock-frequency', cpu_hz, '/cpus/cpu@0')
    tree.set_property('timebase-frequency', tb_hz, '/cpus')
    tree.set_property('clock-frequency', cpu_hz, '/soc/serial@10000000')
    tree.set_property('reg', [0x87F00000, 0x000EA600], '/chosen/framebuffer@87f00000')
    tree.set_property('width', 800, '/chosen/framebuffer@87f00000')
    tree.set_property('height', 600, '/chosen/framebuffer@87f00000')
    tree.set_property('stride', 1600, '/chosen/framebuffer@87f00000')
    dtb = out/'linux619_autoboot_100mhz_svga.dtb'
else:
    cpu_hz, tb_hz = 80000000, 800000
    if tree.get_property('clock-frequency', '/cpus/cpu@0').data != [80000000] or tree.get_property('timebase-frequency', '/cpus').data != [800000]:
        raise RuntimeError('Autoboot image requires the validated 80 MHz hardware device tree')
    dtb = out/'linux619_autoboot_80mhz.dtb'
tree.set_property('linux,initrd-start', initrd_address, '/chosen')
tree.set_property('linux,initrd-end', initrd_address+len(archive), '/chosen')
tree.set_property('bootargs', 'console=hvc0 earlycon=sbi keep_bootcon root=/dev/ram0 rdinit=/nx4/init loglevel=5', '/chosen')
dtb.write_bytes(tree.to_dtb(version=17))
dtb.with_suffix('.dts').write_text(tree.to_dts(), encoding='utf-8')
assert len(firmware) < 0x400000 and 0x400000+len(kernel) < initrd_address-0x80000000
payload = bytearray(initrd_address-0x80000000+len(archive))
payload[:len(firmware)] = firmware
payload[0x400000:0x400000+len(kernel)] = kernel
payload[initrd_address-0x80000000:] = archive
payload_file = out/'linux619_boot_payload.bin'
payload_file.write_bytes(payload)
source_repo = root/'nexys4-riscv-linux'
if not (source_repo/'sw/linux/mk_sd_image.py').is_file():
    source_repo = root.parents[1]
subprocess.run([sys.executable, str(source_repo/'sw/linux/mk_sd_image.py'), str(payload_file),
    '--dtb', str(dtb), '--dtb-addr', '0x82200000', '--boot-mb', '0', '-o', str(out/'sd_linux_autoboot.img')], check=True)
image = (out/'sd_linux_autoboot.img').read_bytes()
header = struct.unpack_from('<8I', image, 512)
assert image[510:512] == b'\x55\xaa' and header[0] == 0x4e58344c
assert image[header[3]*512:header[3]*512+header[2]] == payload
assert image[header[6]*512:header[6]*512+header[5]] == dtb.read_bytes()
summary = {
    'physical_disk_written': False, 'sd_boot_hardware_validated': False,
    'external_initramfs_support_verified': False,
    'kernel_original_sha256': hashlib.sha256(kernel).hexdigest(),
    'base_dtb_sha256': hashlib.sha256(base_dtb.read_bytes()).hexdigest(),
    'firmware_sha256': hashlib.sha256(firmware).hexdigest(),
    'terminal_sha256': hashlib.sha256(terminal).hexdigest(),
    'overlay_sha256': hashlib.sha256(archive).hexdigest(),
    'dtb_sha256': hashlib.sha256(dtb.read_bytes()).hexdigest(),
    'cpu_clock_hz': cpu_hz, 'clint_timebase_hz': tb_hz,
    'vga_resolution': '800x600' if args.mhz100 else '640x480',
    'terminal_source': str(terminal_path),
    'initrd_address': hex(initrd_address), 'entry': hex(header[7]),
    'image_bytes': len(image), 'image_sha256': hashlib.sha256(image).hexdigest(),
    'intended_behavior': 'Boot existing Linux and start VGA/keyboard terminal from a separate initramfs overlay',
    'status': 'Prepared and structurally checked; requires boot testing before writing a card',
}
(out/'prepare_summary.json').write_text(json.dumps(summary, indent=2), encoding='utf-8')
print(json.dumps(summary, indent=2))
