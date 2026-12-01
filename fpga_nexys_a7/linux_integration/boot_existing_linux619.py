import argparse
import hashlib
import json
from pathlib import Path
import struct
import sys
import time
import zlib

import serial

sys.stdout.reconfigure(encoding='utf-8', errors='replace')


ROOT = Path(__file__).resolve().parent
OUTPUT = ROOT / 'hardware_90f62b5'
OUTPUT.mkdir(exist_ok=True)
HELPERS = OUTPUT
sys.path.insert(0, str(ROOT / 'host_python'))
import fdt

parser = argparse.ArgumentParser()
parser.add_argument('--prepare-only', action='store_true')
parser.add_argument('--already-fast', action='store_true')
parser.add_argument('--resume-memory', action='store_true')
parser.add_argument('--diagnose-opensbi', action='store_true')
parser.add_argument('--probe-uart-init', action='store_true')
parser.add_argument('--probe-reg-decode', action='store_true')
parser.add_argument('--probe-fdt-library', action='store_true')
parser.add_argument('--probe-uart-library', action='store_true')
parser.add_argument('--reset-from-probe', action='store_true')
parser.add_argument('--skip-kernel', action='store_true')
parser.add_argument('--observe-seconds', type=float, default=180)
parser.add_argument('--output-dir', type=Path, default=OUTPUT)
args = parser.parse_args()
OUTPUT = args.output_dir.resolve()
OUTPUT.mkdir(parents=True, exist_ok=True)
if args.skip_kernel and not args.diagnose_opensbi:
    parser.error('--skip-kernel is only allowed for an OpenSBI diagnostic run')
probe_flags = [args.probe_uart_init, args.probe_reg_decode, args.probe_fdt_library, args.probe_uart_library]
if sum(probe_flags) > 1 or (any(probe_flags) and not args.diagnose_opensbi):
    parser.error('Select at most one probe and use --diagnose-opensbi')
if args.already_fast and args.reset_from_probe:
    parser.error('--already-fast cannot be combined with --reset-from-probe')
kernel_path = ROOT / 'sv32_linux_75/linux-6.19.5.Image'
firmware_path = ROOT / 'opensbi-1.5.1/build/platform/generic/firmware/fw_jump.bin'
tree = fdt.parse_dts((ROOT / 'nexys4-riscv-linux/sw/linux/nexys4_rv32_sv32.dts').read_text(encoding='utf-8'))
tree.set_property('serial0', '/soc/serial@10000000', '/aliases')
tree.set_property('spi0', '/soc/spi@10001100', '/aliases')
tree.set_property('bootargs', 'console=hvc0 earlycon=sbi keep_bootcon root=/dev/ram0 rdinit=/bin/sh loglevel=8', '/chosen')
dtb_path = OUTPUT / 'linux619_100mhz.dtb'
dtb_path.write_bytes(tree.to_dtb(version=17))
(OUTPUT / 'linux619_100mhz.dts').write_text(tree.to_dts(), encoding='utf-8')
kernel = kernel_path.read_bytes()
firmware = firmware_path.read_bytes()
if args.diagnose_opensbi:
    probe_symbols = json.loads((HELPERS / 'opensbi_probe_symbols.json').read_text(encoding='utf-8'))
    diagnostic = bytearray(firmware)
    if struct.unpack_from('<I', diagnostic, 0x21114)[0] != 0x02c5d5b3:
        raise RuntimeError('Diagnostic firmware does not match expected ELF layout')
    struct.pack_into('<II', diagnostic, 0x764c, 0x803802b7, 0x00028067)
    struct.pack_into('<I', diagnostic, 0x21114, 0x03600593)
    if args.probe_uart_init:
        probe_entry = probe_symbols['uart_entry']
        struct.pack_into('<II', diagnostic, 0x210e8, 0x803802b7,
                         ((probe_entry & 0xfff) << 20) | 0x00028067)
    if args.probe_reg_decode:
        probe_entry = probe_symbols['reg_entry']
        struct.pack_into('<II', diagnostic, 0x1701c, 0x803802b7,
                         ((probe_entry & 0xfff) << 20) | 0x00028067)
    firmware = bytes(diagnostic)
    (OUTPUT / 'fw_jump_hang_probe.bin').write_bytes(firmware)
manifest = {'kernel': str(kernel_path), 'kernel_sha256': hashlib.sha256(kernel).hexdigest(),
            'kernel_bytes': len(kernel), 'kernel_modified': False,
            'firmware': str(firmware_path), 'firmware_sha256': hashlib.sha256(firmware).hexdigest(),
            'dtb': str(dtb_path), 'kernel_address': '0x80400000', 'dtb_address': '0x82200000',
            'diagnostic_firmware': args.diagnose_opensbi,
            'flash_written': False, 'sd_written': False}
if manifest['kernel_sha256'] != 'd5800f5b95c766c811f6bf6f2e5888c79bb92b8cae9f4bdbf9d2feb61c0c18a2':
    raise RuntimeError('Original Linux 6.19 image checksum changed')
(OUTPUT / 'linux619_inputs.json').write_text(json.dumps(manifest, indent=2), encoding='utf-8')
if args.prepare_only:
    print(json.dumps(manifest, indent=2))
    raise SystemExit(0)


def send_frame(port, payload, address, entry=0, dtb=0, slow=False):
    header = b'NX4U' + struct.pack('<IIII', address, len(payload), entry, dtb)
    for byte in header:
        port.write(bytes([byte]))
        time.sleep(0.003 if slow else 0.001)
    packet = 32 if slow else 128
    for offset in range(0, len(payload), packet):
        port.write(payload[offset:offset+packet])
        if slow:
            time.sleep(0.004)
        else:
            time.sleep(0.002)
    port.flush()
    previous_timeout = port.timeout
    port.timeout = 15
    result = port.read(4)
    port.timeout = previous_timeout
    expected = sum(payload) & 0xffffffff
    if len(result) != 4 or struct.unpack('<I', result)[0] != expected:
        raise RuntimeError(f'Upload failed at 0x{address:08x}: checksum {result.hex()}, expected {expected:08x}')


def read_crc(port, address, length):
    for byte in b'NX4R' + struct.pack('<IIII', address, length, 0, 0):
        port.write(bytes([byte]))
        time.sleep(0.001)
    port.flush()
    previous_timeout = port.timeout
    port.timeout = 15
    result = port.read(4)
    port.timeout = previous_timeout
    if len(result) != 4:
        raise RuntimeError(f'Memory CRC timeout at {address:08x}')
    return struct.unpack('<I', result)[0]


with serial.Serial('COM20', 625000 if args.already_fast else 115200, timeout=0.2, write_timeout=30) as port:
    port.reset_input_buffer()
    if args.reset_from_probe:
        port.write(b'R')
        banner = bytearray()
        deadline = time.monotonic() + 15
        while b'Waiting NX4U' not in banner and time.monotonic() < deadline:
            banner.extend(port.read(4096))
        if b'Waiting NX4U' not in banner:
            raise RuntimeError('Diagnostic reset did not reach BootROM UART')
    if not args.already_fast:
        loader = (HELPERS / 'fast_uart.bin').read_bytes()
        send_frame(port, loader, 0x80300000, 0x80300000, slow=True)
        port.baudrate = 625000
        port.write(b'!')
        banner = bytearray()
        deadline = time.monotonic() + 5
        while b'FAST_UART_READY' not in banner and time.monotonic() < deadline:
            banner.extend(port.read(128))
        print(banner.decode('ascii', errors='replace'), flush=True)
        if b'FAST_UART_READY' not in banner:
            raise RuntimeError('Fast UART handshake was not observed')
    probe = bytes(range(256)) * 16
    send_frame(port, probe, 0x82300000)
    print('PASS fast UART 4096-byte checksum probe', flush=True)
    started = time.monotonic()
    with (OUTPUT / 'linux619_transfer.log').open('w', encoding='utf-8') as log:
        reused = 0
        for offset in range(0, 0 if args.skip_kernel else len(kernel), 16384):
            chunk = kernel[offset:offset+16384]
            expected_crc = zlib.crc32(chunk)
            if args.resume_memory and read_crc(port, 0x80400000 + offset, len(chunk)) == expected_crc:
                reused += len(chunk)
            else:
                send_frame(port, chunk, 0x80400000 + offset)
                if read_crc(port, 0x80400000 + offset, len(chunk)) != expected_crc:
                    raise RuntimeError(f'Memory CRC mismatch at kernel offset {offset:08x}')
            complete = offset + len(chunk)
            if complete % 524288 == 0 or complete == len(kernel):
                message = f'Kernel CRC-verified {complete}/{len(kernel)} bytes, reused={reused}, {time.monotonic()-started:.1f}s'
                print(message, flush=True)
                log.write(message + '\n')
                log.flush()
        send_frame(port, dtb_path.read_bytes(), 0x82200000)
        if read_crc(port, 0x82200000, dtb_path.stat().st_size) != zlib.crc32(dtb_path.read_bytes()):
            raise RuntimeError('Device tree memory CRC mismatch')
        if args.diagnose_opensbi:
            send_frame(port, (HELPERS / 'opensbi_hang_probe.bin').read_bytes(), 0x80380000)
        send_frame(port, firmware, 0x80000000)
        if read_crc(port, 0x80000000, len(firmware)) != zlib.crc32(firmware):
            raise RuntimeError('OpenSBI memory CRC mismatch')
        entry = probe_symbols['fdt_entry'] if args.probe_fdt_library else 0x80000000
        if args.probe_uart_library:
            entry = probe_symbols['uart_parse_entry']
        send_frame(port, b'', entry, entry, 0x82200000)
        log.write('Kernel, DTB and OpenSBI transferred and checksum verified\n')
    port.baudrate = 115200
    port.write(b'?')
    captured = bytearray()
    deadline = time.monotonic() + args.observe_seconds
    commands_sent = False
    diagnostic_observed = False
    with (OUTPUT / 'linux619_boot_uart.log').open('wb') as log:
        while time.monotonic() < deadline:
            received = port.read(4096)
            if received:
                captured.extend(received)
                log.write(received)
                log.flush()
                print(received.decode('utf-8', errors='replace'), end='', flush=True)
            if not commands_sent and (b'/ # ' in captured or b'~ # ' in captured):
                command = b"mount -t proc proc /proc; mount -t sysfs sysfs /sys; uname -a; cat /proc/cpuinfo; free -m; echo LINUX619_SHELL_CONFIRMED\n"
                for byte in command:
                    port.write(bytes([byte]))
                    time.sleep(0.003)
                commands_sent = True
            diagnostic_observed = b'TRAP_A0_A7=' in captured and captured.rstrip().endswith(b'00000000')
            if any(line.strip() == b'LINUX619_SHELL_CONFIRMED' for line in captured.splitlines()) and commands_sent:
                time.sleep(1)
                remaining = port.read(port.in_waiting or 1)
                captured.extend(remaining)
                log.write(remaining)
                break
    text = captured.decode('utf-8', errors='replace')
    summary = {**manifest, 'opensbi_observed': 'OpenSBI' in text,
               'linux_banner_observed': 'Linux version 6.19.5' in text,
               'probe_output_observed': diagnostic_observed,
               'shell_confirmed': commands_sent and any(line.strip() == 'LINUX619_SHELL_CONFIRMED' for line in text.splitlines())}
    (OUTPUT / 'linux619_boot_summary.json').write_text(json.dumps(summary, indent=2), encoding='utf-8')
    print(json.dumps(summary, indent=2), flush=True)
    if not summary['shell_confirmed'] and not (args.diagnose_opensbi and diagnostic_observed):
        raise RuntimeError('Linux shell not confirmed; inspect boot UART log')
