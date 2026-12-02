import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import time
import serial

root = Path(__file__).resolve().parent
local_release = root.parent/'build/upstream_4cff6a5_vgapipeline_80mhz'
archived_release = root.parents[1]/'releases/2026-12-02-vgapipeline-80mhz'
parser = argparse.ArgumentParser()
parser.add_argument('action', choices=['backup', 'program', 'boot'])
parser.add_argument('--release', type=Path, default=local_release if local_release.is_dir() else archived_release)
parser.add_argument('--evidence', type=Path, default=root/'hardware_4cff6a5/flash_20261202')
parser.add_argument('--port', default='COM20')
parser.add_argument('--vivado', default=r'E:\Vivado\2018.3\bin\vivado.bat')
args = parser.parse_args()
release, evidence = args.release.resolve(), args.evidence.resolve()
evidence.mkdir(parents=True, exist_ok=True)
record = json.loads((release/'build_record.json').read_text(encoding='utf-8-sig'))
def digest(data):
    return hashlib.sha256(data).hexdigest()
bit = release/'top_nexys4_ddr.bit'
image = release/'top_nexys4_ddr.bin'
if digest(bit.read_bytes()).upper() != record['bitstream_sha256'].upper():
    raise RuntimeError('Release bitstream checksum mismatch')
if not record['signoff']['passed']:
    raise RuntimeError('Release did not pass signoff')
if args.action == 'program':
    expected = image.read_bytes()
    if digest(expected).upper() != record['flash_image_sha256'].upper():
        raise RuntimeError('Published flash image checksum mismatch')
    backup = (evidence/'flash_before.bin').read_bytes()
    metadata = json.loads((evidence/'backup_summary.json').read_text())
    if len(backup) != 16777216 or digest(backup) != metadata['flash_backup_sha256']:
        raise RuntimeError('Backup checksum mismatch')
command = [args.vivado, '-mode', 'batch', '-nojournal',
           '-log', str(evidence/f'vivado_{args.action}.log'), '-source', str(root/'persist_release_flash.tcl'),
           '-tclargs', args.action, str(bit), str(evidence), 's25fl128sxxxxxx0-spi-x1_x2_x4']
port = serial.Serial(args.port, record.get('bootrom_uart_baud', 115200), timeout=0.2) if args.action == 'boot' else None
try:
    with (evidence/f'{args.action}_host.log').open('wb') as log:
        process = subprocess.Popen(command, cwd=evidence, stdout=log, stderr=subprocess.STDOUT)
        captured = bytearray()
        started = time.monotonic()
        while process.poll() is None or (port and time.monotonic()-started < 45):
            if port:
                incoming = port.read(4096)
                if incoming:
                    captured.extend(incoming)
                    print(incoming.decode('utf-8', errors='replace'), end='', flush=True)
                if process.poll() is not None and b'Waiting NX4U' in captured:
                    break
            else:
                time.sleep(0.5)
            if time.monotonic()-started > 900:
                raise RuntimeError('Vivado still running; inspect logs before retrying')
        if process.returncode != 0:
            raise RuntimeError(f'Vivado failed: {evidence / (args.action+"_host.log")}')
finally:
    if port:
        port.close()
summary = {'action': args.action, 'bitstream_sha256': digest(bit.read_bytes()), 'release': str(release)}
if args.action == 'backup':
    backup = (evidence/'flash_before.bin').read_bytes()
    if len(backup) != 16777216:
        raise RuntimeError('Unexpected backup size')
    summary.update(flash_backup_bytes=len(backup), flash_backup_sha256=digest(backup))
elif args.action == 'program':
    actual = (evidence/'flash_after.bin').read_bytes()
    untouched_start = ((len(expected)+65535)//65536)*65536
    summary.update(flash_readback_bytes=len(actual), flash_readback_sha256=digest(actual),
                   programmed_image_bytes=len(expected), published_image_matches_readback=actual[:len(expected)] == expected,
                   unchanged_after_config_sector=actual[untouched_start:] == backup[untouched_start:])
    if len(actual) != 16777216 or not summary['published_image_matches_readback'] or not summary['unchanged_after_config_sector']:
        raise RuntimeError('Flash readback differs from release image')
else:
    (evidence/'flash_boot_uart.log').write_bytes(captured)
    summary.update(bootrom_observed=b'LINUX BOOTROM' in captured, uart_loader_observed=b'Waiting NX4U' in captured,
                   cold_power_cycle_confirmed=False)
(evidence/f'{args.action}_summary.json').write_text(json.dumps(summary, indent=2), encoding='utf-8')
print(json.dumps(summary, indent=2), flush=True)
if args.action == 'boot' and not (summary['bootrom_observed'] and summary['uart_loader_observed']):
    raise RuntimeError('Flash boot did not reach the expected UART loader')
