import argparse
import json
from pathlib import Path
import time

import serial


parser = argparse.ArgumentParser()
parser.add_argument('--port', default='COM20')
parser.add_argument('--output-dir', type=Path, required=True)
parser.add_argument('--seconds', type=float, default=600)
args = parser.parse_args()
output = args.output_dir.resolve()
output.mkdir(parents=True, exist_ok=True)
captured = bytearray()
switched = False
command_sent = False
reported_progress = 0
with serial.Serial(args.port, 92593, timeout=0.05, write_timeout=10) as port:
    port.reset_input_buffer()
    print('READY_FOR_COLD_POWER_ON: no JTAG programming or payload upload will be performed', flush=True)
    deadline = time.monotonic()+args.seconds
    with (output/'cold_boot_uart.log').open('wb') as log:
        while time.monotonic() < deadline:
            incoming = port.read(max(1, port.in_waiting))
            if incoming:
                captured.extend(incoming)
                log.write(incoming)
                log.flush()
                if switched:
                    print(incoming.decode('utf-8', errors='replace'), end='', flush=True)
                else:
                    progress = captured.count(b'.')
                    if progress >= reported_progress+32:
                        reported_progress = progress
                        print(f'SD boot progress dots: {progress}', flush=True)
            if not switched and b'[BOOT] Jump 0x80000000' in captured:
                port.baudrate = 115200
                switched = True
                print('SD payload loaded; observing OpenSBI and Linux at 115200 baud', flush=True)
            if not switched and b'Waiting NX4U' in captured:
                break
            if switched and not command_sent and (captured.endswith(b'~ # ') or captured.endswith(b'/ # ')):
                for value in b'uname -r; echo NX4_COLD_BOOT_SHELL_CONFIRMED\n':
                    port.write(bytes([value]))
                    time.sleep(0.02)
                port.flush()
                command_sent = True
            if any(line.strip() == b'NX4_COLD_BOOT_SHELL_CONFIRMED' for line in captured.splitlines()):
                break
summary = {
    'bootrom_observed': b'LINUX BOOTROM' in captured,
    'sd_payload_jump_observed': switched,
    'uart_loader_fallback': b'Waiting NX4U' in captured,
    'linux619_observed': b'Linux version 6.19.5' in captured,
    'terminal_autostart_observed': any(line.strip() == b'NX4_AUTOSTART_LINUX_TERMINAL' for line in captured.splitlines()),
    'shell_confirmed': any(line.strip() == b'NX4_COLD_BOOT_SHELL_CONFIRMED' for line in captured.splitlines()),
    'jtag_programmed': False,
    'host_payload_uploaded': False,
    'physical_power_cycle_requires_user_confirmation': True,
}
summary['passed'] = (summary['bootrom_observed'] and summary['sd_payload_jump_observed'] and
                     not summary['uart_loader_fallback'] and summary['linux619_observed'] and
                     summary['terminal_autostart_observed'] and summary['shell_confirmed'])
(output/'cold_boot_summary.json').write_text(json.dumps(summary, indent=2)+'\n', encoding='utf-8')
print(json.dumps(summary, indent=2), flush=True)
if not summary['passed']:
    raise RuntimeError('SD automatic boot did not pass; inspect the UART log')
