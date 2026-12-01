from pathlib import Path
import argparse
import hashlib
import json
import shutil

root = Path(__file__).resolve().parent
parser = argparse.ArgumentParser()
parser.add_argument('--build-dir', type=Path, default=Path('C:/tmp/nx4_90f62b5_bootfix'))
args = parser.parse_args()
source = args.build_dir.resolve()
record = json.loads((source / 'build_record.json').read_text(encoding='utf-8-sig'))
if not record['signoff']['passed'] or not record['boot_redirect_fix']:
    raise RuntimeError('The corrected build has not passed signoff')
regression = (root / 'hardware_90f62b5/bootfix_regression.log').read_text(encoding='utf-8', errors='replace')
if regression.count('RESULT : PASS (15/15)') != 2 or '[FAIL]' in regression:
    raise RuntimeError('The complete CPU regression has not passed')
cpu_hash = hashlib.sha256((root / 'nexys4-riscv-linux/rtl/cpu/rv32_cpu.v').read_bytes()).hexdigest().upper()
if cpu_hash != record['cpu_source_sha256']:
    raise RuntimeError('CPU source changed since this build')
destination = root.parent / 'build/upstream_90f62b5_bootfix'
destination.mkdir(parents=True, exist_ok=True)
for name, key in [('top_nexys4_ddr.bit', 'bitstream_sha256'), ('top_nexys4_ddr.bin', 'flash_image_sha256')]:
    if hashlib.sha256((source / name).read_bytes()).hexdigest().upper() != record[key]:
        raise RuntimeError(f'Checksum mismatch: {name}')
    shutil.copy2(source / name, destination / name)
for name in ['routed.dcp', 'signoff.json']:
    shutil.copy2(source / name, destination / name)
shutil.copytree(source / 'reports', destination / 'reports', dirs_exist_ok=True)
for name in ['bootfix_regression.log', 'validated_boot_fix.diff', 'predicted_call_original_refill.log', 'predicted_call_fixed.log']:
    shutil.copy2(root / 'hardware_90f62b5' / name, destination / name)
record['regression_passed'] = True
record['bitstream'] = str(destination / 'top_nexys4_ddr.bit')
record['hardware_validated'] = False
(destination / 'build_record.json').write_text(json.dumps(record, indent=2), encoding='utf-8')
checksums = ''.join(f'{hashlib.sha256((destination / name).read_bytes()).hexdigest()}  {name}\n'
                    for name in ['top_nexys4_ddr.bit', 'top_nexys4_ddr.bin', 'validated_boot_fix.diff'])
(destination / 'SHA256SUMS').write_text(checksums, encoding='ascii')
print(destination)
