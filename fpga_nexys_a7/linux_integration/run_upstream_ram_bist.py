import contextlib
import importlib.util
import io
import json
from pathlib import Path
import struct
import sys
import time

import serial


ROOT = Path(__file__).resolve().parent
UPSTREAM = ROOT / 'nexys4-riscv-linux'
OUTPUT = ROOT / 'hardware_90f62b5'
OUTPUT.mkdir(exist_ok=True)
sys.path.insert(0, str(UPSTREAM / 'tools'))
import asm

spec = importlib.util.spec_from_file_location('upstream_board_bist', UPSTREAM / 'sw/board_bist/build.py')
bist = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bist)
load_address = 0x80010000
source = bist.build_asm_source().replace('.org 0x00001000', f'.org 0x{load_address:08x}', 1)
source_path = OUTPUT / 'board_bist_ram.S'
source_path.write_text(source, encoding='utf-8')
hex_path = OUTPUT / 'board_bist_ram.hex'
asm.TEXT_BASE = load_address
sys.argv = ['asm.py', str(source_path), '-o', str(hex_path)]
with (OUTPUT / 'ram_bist_assembly.log').open('w', encoding='utf-8') as assembly_log:
    with contextlib.redirect_stdout(assembly_log):
        if asm.main():
            raise RuntimeError('BIST assembly failed')
payload = b''.join(struct.pack('<I', int(word, 16)) for word in hex_path.read_text().splitlines())
(OUTPUT / 'board_bist_ram.bin').write_bytes(payload)
with serial.Serial('COM20', 115200, timeout=0.5, write_timeout=30) as port:
    port.reset_input_buffer()
    header = b'NX4U' + struct.pack('<IIII', load_address, len(payload), load_address, 0)
    for byte in header:
        port.write(bytes([byte]))
        time.sleep(0.005)
    for offset in range(0, len(payload), 32):
        port.write(payload[offset:offset+32])
        time.sleep(0.004)
    port.flush()
    port.timeout = 10
    checksum = port.read(4)
    if len(checksum) != 4 or struct.unpack('<I', checksum)[0] != sum(payload) & 0xffffffff:
        raise RuntimeError(f'BIST upload checksum failed: {checksum.hex()}')
    port.timeout = 0.25
    captured = bytearray()
    deadline = time.monotonic() + 45
    with (OUTPUT / 'ram_bist_uart.log').open('wb') as log:
        while time.monotonic() < deadline:
            received = port.read(4096)
            if received:
                captured.extend(received)
                log.write(received)
                log.flush()
                print(received.decode('ascii', errors='replace'), end='', flush=True)
            if b'READY! Cmd:' in captured:
                break
    text = captured.decode('ascii', errors='replace')
    summary = {'relocated_from': 'upstream sw/board_bist/build.py', 'load_address': hex(load_address),
               'ddr_cache_mask_smc_pass': 'SMC: PASS' in text,
               'vga_resolution_id_pass': 'VGA ID=028001E0' in text,
               'sd_inserted': 'SD_CD=INSERTED' in text,
               'camera_id_pass': 'ID=00005640' in text,
               'interactive_ready': 'READY! Cmd:' in text}
    (OUTPUT / 'ram_bist_summary.json').write_text(json.dumps(summary, indent=2), encoding='utf-8')
    print(json.dumps(summary), flush=True)
    if not summary['ddr_cache_mask_smc_pass'] or not summary['interactive_ready']:
        raise RuntimeError('Board BIST did not pass; inspect UART evidence')
