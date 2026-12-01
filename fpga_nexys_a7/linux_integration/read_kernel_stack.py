from pathlib import Path
import json
import struct
import time
import zlib

import serial

root = Path(__file__).resolve().parent
output = root / 'hardware_90f62b5/bootfix'
with serial.Serial('COM20', 625000, timeout=15, write_timeout=30) as port:
    header = b'NX4M' + struct.pack('<IIII', 0x81298000, 16384, 0, 0)
    for byte in header:
        port.write(bytes([byte]))
        time.sleep(0.003)
    data = port.read(16384)
    checksum = port.read(4)
    if len(checksum) != 4 or zlib.crc32(data) != struct.unpack('<I', checksum)[0]:
        raise RuntimeError('Stack memory read failed CRC')
    (output / 'kernel_init_stack.bin').write_bytes(data)
symbols = sorted(json.loads((root / 'hardware_90f62b5/linux619_symbols.json').read_text()), key=lambda item: item['address'])
def symbol_at(address):
    lower = [entry for entry in symbols if entry['address'] <= address]
    if not lower:
        return ''
    entry = lower[-1]
    return '{}+{:x}'.format(entry['name'], address - entry['address'])
for offset in range(0, len(data) - 144, 4):
    words = struct.unpack_from('<36I', data, offset)
    if words[34] in [5, 7, 12, 13, 15] and 0xc0000000 <= words[0] <= 0xc0400000:
        print('PT_REGS physical={:08x} epc={:08x} {} cause={:x} badaddr={:08x}'.format(0x81298000 + offset, words[0], symbol_at(words[0]), words[34], words[33]))
        print(' '.join('{:08x}'.format(word) for word in words))
