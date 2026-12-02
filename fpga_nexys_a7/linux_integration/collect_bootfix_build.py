from pathlib import Path
import argparse
import hashlib
import json
import shutil
import subprocess

root = Path(__file__).resolve().parent
parser = argparse.ArgumentParser()
parser.add_argument('--build-dir', type=Path, default=Path('C:/tmp/nx4_90f62b5_bootfix'))
args = parser.parse_args()
source = args.build_dir.resolve()
record = json.loads((source / 'build_record.json').read_text(encoding='utf-8-sig'))
if not record['signoff']['passed'] or not record['boot_redirect_fix']:
    raise RuntimeError('The corrected build has not passed signoff')
regression_path = source / 'regression.log'
if not regression_path.exists():
    regression_path = root / 'hardware_90f62b5/bootfix_regression.log'
regression = regression_path.read_text(encoding='utf-8', errors='replace')
if regression.count('RESULT : PASS (15/15)') != 2 or '[FAIL]' in regression:
    raise RuntimeError('The complete CPU regression has not passed')
cpu_hash = hashlib.sha256((root / 'nexys4-riscv-linux/rtl/cpu/rv32_cpu.v').read_bytes()).hexdigest().upper()
if cpu_hash != record['cpu_source_sha256']:
    raise RuntimeError('CPU source changed since this build')
for name, expected in record.get('source_file_sha256', {}).items():
    if hashlib.sha256((root / 'nexys4-riscv-linux' / name).read_bytes()).hexdigest().upper() != expected:
        raise RuntimeError(f'Source changed since this build: {name}')
if not record.get('local_boot_redirect_fix', not record['source_tree_clean']):
    current_commit = subprocess.check_output(['git', '-C', str(root / 'nexys4-riscv-linux'), 'rev-parse', 'HEAD'], text=True).strip()
    if current_commit != record['source_commit']:
        raise RuntimeError('Repository revision changed since this build')
version = record['source_commit'][:7]
suffix = record.get('artifact_variant', 'bootfix' if not record['source_tree_clean'] else 'linux')
destination = root.parent / f'build/upstream_{version}_{suffix}'
destination.mkdir(parents=True, exist_ok=True)
for name, key in [('top_nexys4_ddr.bit', 'bitstream_sha256'), ('top_nexys4_ddr.bin', 'flash_image_sha256')]:
    if hashlib.sha256((source / name).read_bytes()).hexdigest().upper() != record[key]:
        raise RuntimeError(f'Checksum mismatch: {name}')
    shutil.copy2(source / name, destination / name)
for name in ['routed.dcp', 'signoff.json']:
    shutil.copy2(source / name, destination / name)
shutil.copytree(source / 'reports', destination / 'reports', dirs_exist_ok=True)
shutil.copy2(regression_path, destination / 'regression.log')
if version == '90f62b5':
    for name in ['validated_boot_fix.diff', 'predicted_call_original_refill.log', 'predicted_call_fixed.log']:
        shutil.copy2(root / 'hardware_90f62b5' / name, destination / name)
if record.get('call_retire_fix'):
    for name in ['validated_call_retire_fix.diff', 'call_retire_original.log', 'call_retire_fixed.log', 'linux_hold_fix_reference.log']:
        shutil.copy2(root / 'hardware_4cff6a5' / name, destination / name)
if record.get('vga_pipeline_fix'):
    shutil.copy2(source / 'validated_vga_pipeline_fix.diff', destination / 'validated_vga_pipeline_fix.diff')
    for latency in record['vga_bandwidth_tests_passed']:
        shutil.copy2(root / f'hardware_4cff6a5/vga_pipeline_latency{latency}/bandwidth.log',
                     destination / f'vga_bandwidth_latency{latency}.log')
record['regression_passed'] = True
record['bitstream'] = str(destination / 'top_nexys4_ddr.bit')
record['hardware_validated'] = False
(destination / 'build_record.json').write_text(json.dumps(record, indent=2), encoding='utf-8')
checksums = ''.join(f'{hashlib.sha256((destination / name).read_bytes()).hexdigest()}  {name}\n'
                    for name in ['top_nexys4_ddr.bit', 'top_nexys4_ddr.bin', 'regression.log'])
(destination / 'SHA256SUMS').write_text(checksums, encoding='ascii')
print(destination)
