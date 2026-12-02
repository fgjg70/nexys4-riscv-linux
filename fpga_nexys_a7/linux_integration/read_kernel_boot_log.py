from pathlib import Path
import argparse
import json
import re
import struct
import time
import zlib

import serial

ROOT = Path(__file__).resolve().parent
OUTPUT = ROOT / 'hardware_90f62b5/bootfix'
parser = argparse.ArgumentParser()
parser.add_argument('--build-record', type=Path)
parser.add_argument('--output-dir', type=Path, default=OUTPUT)
args = parser.parse_args()
OUTPUT = args.output_dir.resolve()
OUTPUT.mkdir(parents=True, exist_ok=True)
board = json.loads(args.build_record.read_text(encoding='utf-8-sig')) if args.build_record else {}
def header(port, command, address, length, entry=0):
    for byte in b'NX4' + command + struct.pack('<IIII', address, length, entry, 0):
        port.write(bytes([byte]))
        time.sleep(0.003)
    port.flush()

def read_memory(port, address, length):
    header(port, b'M', address, length)
    data = port.read(length)
    checksum = port.read(4)
    if len(data) != length or len(checksum) != 4 or zlib.crc32(data) != struct.unpack('<I', checksum)[0]:
        raise RuntimeError(f'Memory read CRC mismatch at {address:08x}')
    return data

with serial.Serial('COM20', board.get('bootrom_uart_baud', 115200), timeout=15, write_timeout=30) as port:
    port.reset_input_buffer()
    loader = (ROOT / 'hardware_90f62b5/fast_uart.bin').read_bytes()
    header(port, b'U', 0x80300000, len(loader), 0x80300000)
    for offset in range(0, len(loader), 32):
        port.write(loader[offset:offset+32])
        time.sleep(0.004)
    port.flush()
    checksum = port.read(4)
    if len(checksum) != 4 or struct.unpack('<I', checksum)[0] != sum(loader) & 0xffffffff:
        raise RuntimeError('Loader upload failed')
    port.baudrate = board.get('fast_uart_baud', 625000)
    port.write(b'!')
    banner = port.read_until(b'FAST_UART_READY 625000\r\n')
    if b'FAST_UART_READY' not in banner:
        raise RuntimeError('Loader handshake failed')
    globals_data = read_memory(port, 0x81318c10, 8)
    length, pointer = struct.unpack('<II', globals_data)
    address = pointer - 0xc0000000 + 0x80400000
    if not 0 < length <= 1024 * 1024 or not 0x80000000 <= address < 0x88000000 - length:
        raise RuntimeError(f'Invalid kernel log pointer {pointer:08x} or length {length:08x}')
    print(f'Kernel printk buffer: virtual={pointer:08x} physical={address:08x} length={length}', flush=True)
    data = read_memory(port, address, length)
    (OUTPUT / 'kernel_printk_raw.bin').write_bytes(data)
    messages = [match.group().decode('utf-8', errors='replace') for match in re.finditer(rb'[\x09\x0a\x0d\x20-\x7e]{5,}', data)]
    text = '\n'.join(messages)
    (OUTPUT / 'kernel_printk.txt').write_text(text, encoding='utf-8')
    print(text, flush=True)
