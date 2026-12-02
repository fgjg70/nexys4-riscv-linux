import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import time

import serial


ROOT = Path(__file__).resolve().parent
parser = argparse.ArgumentParser()
parser.add_argument('--port', default='COM20')
parser.add_argument('--output-dir', type=Path, default=ROOT / 'hardware_4cff6a5')
parser.add_argument('--character-delay', type=float, default=0.01)
parser.add_argument('--reuse-upload', action='store_true')
args = parser.parse_args()
output = args.output_dir.resolve()
output.mkdir(parents=True, exist_ok=True)
payload = (ROOT / 'linux_ui/rvui_upstream.elf').read_bytes()
expected = hashlib.sha256(payload).hexdigest()
captured = bytearray()

with serial.Serial(args.port, 115200, timeout=0.2, write_timeout=10) as port:
    port.reset_input_buffer()

    def record(received):
        if received:
            captured.extend(received)
            (output / 'terminal_deploy_uart.log').write_bytes(captured)
            print(received.decode('utf-8', errors='replace'), end='', flush=True)

    def send(text):
        for offset, byte in enumerate(text.encode('ascii')):
            port.write(bytes([byte]))
            time.sleep(args.character_delay)
            if offset % 32 == 31 and port.in_waiting:
                record(port.read(port.in_waiting))
        port.flush()

    def wait_for(marker, seconds=30):
        deadline = time.monotonic()+seconds
        while time.monotonic() < deadline:
            if marker_observed(marker):
                return bytes(captured)
            received = port.read(4096)
            record(received)
        raise RuntimeError(f'Terminal setup did not confirm {marker!r}')

    def marker_observed(marker):
        return any(re.sub(rb'^(?:[~/] # )+', b'', line.strip()) == marker
                   for line in captured.splitlines())

    send('\x03\x15\n')
    time.sleep(2.5)
    send("stty -echo; echo NX4_TERMINAL_UPLOAD_READY\n")
    wait_for(b'NX4_TERMINAL_UPLOAD_READY')
    if not args.reuse_upload:
        send("base64 -d > /tmp/rvui_upstream.elf <<'NX4_TERMINAL_BASE64_END'\n")
        encoded = base64.b64encode(payload).decode('ascii')
        for offset in range(0, len(encoded), 96):
            send(encoded[offset:offset+96]+'\n')
        send('NX4_TERMINAL_BASE64_END\n')
    send('sha256sum /tmp/rvui_upstream.elf; echo NX4_TERMINAL_UPLOAD_END\n')
    result = wait_for(b'NX4_TERMINAL_UPLOAD_END')
    if not re.search(rb'(?:^|\s)' + expected.encode('ascii') + rb'\s+/tmp/rvui_upstream[.]elf(?:\r|\n|$)', result):
        raise RuntimeError('Uploaded terminal checksum does not match')
    send('test -c /dev/null || mknod /dev/null c 1 3; '
         'mkdir -p /dev/pts; mount -t devpts devpts /dev/pts 2>/dev/null; '
         'test -c /dev/ptmx || mknod /dev/ptmx c 5 2; '
         'test -c /dev/mem || mknod /dev/mem c 1 1; '
         'test -c /dev/tty || mknod /dev/tty c 5 0; '
         'chmod 700 /tmp/rvui_upstream.elf; '
         '/tmp/rvui_upstream.elf </dev/null >/tmp/rvui_upstream.log 2>&1 &\n')
    send('nx4_terminal_pid=$!; sleep 2; '
         'if kill -0 "$nx4_terminal_pid" 2>/dev/null; then echo NX4_TERMINAL_RUNNING; '
         'else wait "$nx4_terminal_pid"; echo NX4_TERMINAL_EXIT:$?; cat /tmp/rvui_upstream.log; fi; '
         'stty echo; echo NX4_TERMINAL_SETUP_END\n')
    result = wait_for(b'NX4_TERMINAL_SETUP_END')
    running = marker_observed(b'NX4_TERMINAL_RUNNING')
    summary = {'terminal_sha256': expected, 'terminal_running': running,
               'linux_image_rebuilt': False, 'flash_written': False, 'sd_written': False,
               'physical_keyboard_and_display_confirmed': False}
    (output / 'terminal_deploy_summary.json').write_text(json.dumps(summary, indent=2), encoding='utf-8')
    if not running:
        raise RuntimeError('Terminal did not remain running; inspect the setup log')
    print(json.dumps(summary, indent=2), flush=True)
