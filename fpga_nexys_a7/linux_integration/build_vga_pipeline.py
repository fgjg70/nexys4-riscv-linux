import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess


root = Path(__file__).resolve().parent
repository = root / 'nexys4-riscv-linux'
evidence = root / 'hardware_4cff6a5'
parser = argparse.ArgumentParser()
parser.add_argument('--output-dir', type=Path, default=Path('C:/tmp/nx4_4cff6a5_vgapipeline_80mhz'))
parser.add_argument('--routed-checkpoint', type=Path)
parser.add_argument('--checkpoint-sha256')
args = parser.parse_args()
output = args.output_dir.resolve()
commit = '4cff6a5e13ed2d106511d278b72fd8576a6e2527'
expected_sources = {
    'rtl/common/async_fifo.v': 'c7765e68092157cffbb576dab5980249867ecb85bbefdb8632f89913857be5b3',
    'rtl/video/vga_dma.v': '44b1f9bce6a697f08800e1c0edce06d4fab444c53ce55c85338cf3568c1383c7',
    'rtl/soc/mig_ddr2_bridge.v': '4e303980bd221031ceefda141bfd033c4ca254ba3d9c900fce81e7de7d4b1f8e',
    'rtl/cpu/rv32_cpu.v': '35b65ef73a2ce37f86978ce3cdbc0177c0fc46740679afc76e2424811d1ff791',
}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def validate_sources():
    actual_commit = subprocess.check_output(['git', '-C', str(repository), 'rev-parse', 'HEAD'], text=True).strip()
    if actual_commit != commit:
        raise RuntimeError('Unexpected upstream revision')
    changed = subprocess.check_output(['git', '-C', str(repository), 'diff', '--name-only', commit,
                                       '--', 'rtl', 'fpga', 'sw', 'sim', 'tools'], text=True).splitlines()
    if sorted(changed) != sorted(expected_sources):
        raise RuntimeError('Unexpected hardware source changes')
    for name, expected in expected_sources.items():
        if digest(repository / name) != expected:
            raise RuntimeError(f'Hardware fix changed: {name}')


validate_sources()
regression = evidence / 'vga_pipeline_regression.log'
regression_text = regression.read_text(encoding='utf-8-sig', errors='replace')
if regression_text.count('RESULT : PASS (15/15)') != 2 or '[FAIL]' in regression_text:
    raise RuntimeError('Complete CPU/peripheral regression must pass before building')
for latency in [40, 64]:
    log = evidence / f'vga_pipeline_latency{latency}/bandwidth.log'
    text = log.read_text(encoding='utf-8', errors='replace')
    if 'VGA_BANDWIDTH_PASS' not in text or 'PIXEL mismatch' in text or 'VGA_BANDWIDTH_FAIL' in text:
        raise RuntimeError(f'Full resolution display test has not passed at latency {latency}')
tracked = subprocess.check_output(['git', '-C', str(repository), 'ls-files', 'rtl', 'fpga', 'sw/bootrom_linux'], text=True).splitlines()
input_hashes = {name: digest(repository / name) for name in tracked}
output.mkdir(parents=True, exist_ok=True)
shutil.copy2(regression, output / 'regression.log')
patch = subprocess.check_output(['git', '-C', str(repository), 'diff', commit, '--', *sorted(expected_sources)])
(output / 'validated_vga_pipeline_fix.diff').write_bytes(patch)
source_script = repository / 'fpga/nexys4_ddr/build_project.tcl'
build_script = source_script.read_text(encoding='utf-8')
old_clock = 'CONFIG.CLKOUT4_REQUESTED_OUT_FREQ {100.000}'
if build_script.count(old_clock) != 1:
    raise RuntimeError('Clock configuration differs from reviewed build script')
build_script = build_script.replace(old_clock, 'CONFIG.CLKOUT4_REQUESTED_OUT_FREQ {80.000}')
build_script = build_script.replace('set script_dir [file dirname [file normalize [info script]]]',
                                    f'set script_dir {{{source_script.parent.as_posix()}}}')
generated_script = output / 'build_vga_pipeline_80mhz.tcl'
generated_script.write_text(build_script, encoding='utf-8')
vivado = r'E:\Vivado\2018.3\bin\vivado.bat'
if args.routed_checkpoint:
    checkpoint = args.routed_checkpoint.resolve()
    if not args.checkpoint_sha256 or digest(checkpoint) != args.checkpoint_sha256.lower():
        raise RuntimeError('Routed checkpoint checksum must match before resuming')
else:
    if args.checkpoint_sha256:
        parser.error('--checkpoint-sha256 requires --routed-checkpoint')
    with (output / 'build_console.log').open('wb') as log:
        subprocess.run([vivado, '-mode', 'batch', '-nojournal', '-log', str(output / 'vivado.log'),
                        '-source', str(generated_script), '-tclargs', str(output), 'bitstream', 'linux'],
                       stdout=log, stderr=subprocess.STDOUT, check=True)
    checkpoint = output / 'nexys4_riscv_soc.runs/impl_1/top_nexys4_ddr_routed.dcp'
checkpoint_hash = digest(checkpoint)
with (output / 'signoff_console.log').open('wb') as log:
    subprocess.run([vivado, '-mode', 'batch', '-nojournal', '-log', str(output / 'signoff.log'),
                    '-source', str(root / 'finalize_vga80.tcl'), '-tclargs', str(checkpoint), str(output)],
                   stdout=log, stderr=subprocess.STDOUT, check=True)
validate_sources()
if any(digest(repository / name) != expected for name, expected in input_hashes.items()):
    raise RuntimeError('Source inputs changed during build')
signoff = json.loads((output / 'signoff.json').read_text())
if not signoff['passed']:
    raise RuntimeError('Timing or DRC failed')
record = {
    'source_repository': 'https://github.com/fgjg70/nexys4-riscv-linux',
    'source_commit': commit, 'source_tree_clean': False,
    'boot_redirect_fix': True, 'local_boot_redirect_fix': False, 'call_retire_fix': True,
    'vga_pipeline_fix': True, 'artifact_variant': 'vgapipeline_80mhz',
    'clock_override': True, 'clock_override_script_sha256': digest(root / 'finalize_vga80.tcl').upper(),
    'source_checkpoint_sha256': checkpoint_hash.upper(),
    'cpu_source_sha256': expected_sources['rtl/cpu/rv32_cpu.v'].upper(),
    'source_file_sha256': {name: value.upper() for name, value in input_hashes.items()},
    'boot_rom': 'linux', 'cpu_clock_hz': 80000000, 'clint_timebase_hz': 800000,
    'bootrom_uart_baud': 92593, 'fast_uart_baud': 500000,
    'div_radix4': True, 'regression_passed': True, 'vga_bandwidth_tests_passed': [40, 64],
    'signoff': signoff, 'bitstream': str(output / 'top_nexys4_ddr.bit'),
    'bitstream_sha256': digest(output / 'top_nexys4_ddr.bit').upper(),
    'flash_image_sha256': digest(output / 'top_nexys4_ddr.bin').upper(),
    'hardware_validated': False,
}
(output / 'build_record.json').write_text(json.dumps(record, indent=2), encoding='utf-8')
print(json.dumps(record, indent=2), flush=True)
