import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import time

import serial


ROOT = Path(__file__).resolve().parent
parser = argparse.ArgumentParser()
parser.add_argument('--port', default='COM20')
parser.add_argument('--seconds', type=float, default=75)
parser.add_argument('--release-dir', type=Path, default=ROOT.parent / 'build/upstream_90f62b5_linux')
parser.add_argument('--evidence-dir', type=Path, default=ROOT / 'hardware_90f62b5')
args = parser.parse_args()
release = args.release_dir.resolve()
record = json.loads((release / 'build_record.json').read_text(encoding='utf-8-sig'))
bitstream = release / 'top_nexys4_ddr.bit'
if hashlib.sha256(bitstream.read_bytes()).hexdigest().upper() != record['bitstream_sha256']:
    raise RuntimeError('Bitstream checksum mismatch')
evidence = args.evidence_dir.resolve()
evidence.mkdir(exist_ok=True)
with serial.Serial(args.port, record.get('bootrom_uart_baud', 115200), timeout=0.2, write_timeout=10) as port:
    previous = port.read(max(1, port.in_waiting))
    (evidence / 'previous_uart.bin').write_bytes(previous)
    with (evidence / 'jtag.log').open('wb') as jtag_log:
        command = [r'E:\Vivado\2018.3\bin\vivado.bat', '-mode', 'batch', '-nojournal',
                   '-log', str(evidence / 'vivado_jtag.log'), '-source',
                   str(ROOT / 'program_upstream_jtag.tcl'), '-tclargs', str(bitstream)]
        process = subprocess.Popen(command, cwd=evidence, stdout=jtag_log, stderr=subprocess.STDOUT)
        captured = bytearray()
        deadline = time.monotonic() + args.seconds
        with (evidence / 'boot_uart.log').open('wb') as boot_log:
            while time.monotonic() < deadline:
                incoming = port.read(4096)
                if incoming:
                    captured.extend(incoming)
                    boot_log.write(incoming)
                    boot_log.flush()
                    print(incoming.decode('utf-8', errors='replace'), end='', flush=True)
                if process.poll() is not None:
                    if process.returncode:
                        raise RuntimeError(f'JTAG failed; inspect {evidence / "jtag.log"}')
                    if b'Waiting NX4U' in captured:
                        break
        if process.poll() is None:
            raise RuntimeError('JTAG still running; inspect its log before retrying')
        summary = {'port': args.port, 'jtag_exit_code': process.returncode,
                   'bootrom_uart_ready': b'Waiting NX4U' in captured,
                   'captured_bytes': len(captured), 'bitstream_sha256': record['bitstream_sha256']}
        (evidence / 'boot_summary.json').write_text(json.dumps(summary, indent=2), encoding='utf-8')
        print(json.dumps(summary), flush=True)
        if not summary['bootrom_uart_ready']:
            raise RuntimeError('BootROM UART ready message was not observed')
