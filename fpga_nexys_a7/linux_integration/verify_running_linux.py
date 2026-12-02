import argparse
import json
from pathlib import Path
import re
import time

import serial


parser = argparse.ArgumentParser()
parser.add_argument('--port', default='COM20')
parser.add_argument('--output-dir', type=Path, required=True)
args = parser.parse_args()
output = args.output_dir.resolve()
output.mkdir(parents=True, exist_ok=True)
captured = bytearray()
command = (
    'echo NX4_RUNTIME_BEGIN; uname -r; ps; '
    'echo NX4_VGA_CTRL; devmem 0x10002000 32; '
    'echo NX4_VGA_BASE; devmem 0x10002008 32; '
    'devmem 0x10002004 32 3; echo NX4_VGA_SAMPLES; '
    'for nx4_sample in 1 2 3 4 5; do sleep 1; devmem 0x10002004 32; done; '
    'echo NX4_VGA_SAMPLES_END; cat /tmp/rvui_upstream.log; '
    'cat /proc/uptime; echo NX4_RUNTIME_END\n'
)
with serial.Serial(args.port, 115200, timeout=0.2, write_timeout=10) as port:
    port.reset_input_buffer()
    port.write(b'\x15\n')
    time.sleep(2.5)
    for index, value in enumerate(command.encode('ascii')):
        port.write(bytes([value]))
        time.sleep(0.02)
        if index % 16 == 15 and port.in_waiting:
            captured.extend(port.read(port.in_waiting))
    port.flush()
    deadline = time.monotonic() + 40
    while time.monotonic() < deadline:
        captured.extend(port.read(4096))
        if any(line.strip() == b'NX4_RUNTIME_END' for line in captured.splitlines()):
            break
(output / 'runtime_vga_uart.log').write_bytes(captured)
text = captured.decode('utf-8', errors='replace').replace('\r', '')
print(text, flush=True)


def register_after(label):
    match = re.search(r'(?:^|\n)' + re.escape(label) + r'\n(0x[0-9A-Fa-f]+)(?:\n|$)', text)
    return int(match.group(1), 16) if match else None


samples_match = re.search(r'\nNX4_VGA_SAMPLES\n(.*?)\nNX4_VGA_SAMPLES_END(?:\n|$)', text, re.S)
samples = [int(value, 16) for value in re.findall(r'^0x[0-9A-Fa-f]+$', samples_match.group(1), re.M)] if samples_match else []
summary = {
    'runtime_completed': '\nNX4_RUNTIME_END\n' in text,
    'linux619_running': '\n6.19.5\n' in text,
    'terminal_process_running': bool(re.search(r'^\s*\d+\s+root\s+/tmp/rvui_upstream[.]elf\s*$', text, re.M)),
    'vga_control': register_after('NX4_VGA_CTRL'),
    'vga_framebuffer': register_after('NX4_VGA_BASE'),
    'vga_status_samples': [f'0x{value:08x}' for value in samples],
    'vga_underrun_after_clear': any(value & 2 for value in samples),
    'vga_frame_counter_advanced': len(samples) == 5 and len({value >> 16 for value in samples}) == 5,
    'physical_display_confirmation_pending': True,
}
summary['passed'] = (summary['runtime_completed'] and summary['linux619_running'] and
                     summary['terminal_process_running'] and summary['vga_control'] == 3 and
                     summary['vga_framebuffer'] == 0x87f00000 and len(samples) == 5 and
                     not summary['vga_underrun_after_clear'] and summary['vga_frame_counter_advanced'])
(output / 'runtime_vga_summary.json').write_text(json.dumps(summary, indent=2), encoding='utf-8')
print(json.dumps(summary, indent=2), flush=True)
if not summary['passed']:
    raise RuntimeError('Linux or VGA runtime validation failed; inspect captured output')
