import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess


ROOT = Path(__file__).resolve().parent
parser = argparse.ArgumentParser()
parser.add_argument('--source-dir', type=Path, default=Path('C:/tmp/nx4_4cff6a5_linux'))
parser.add_argument('--output-dir', type=Path, default=Path('C:/tmp/nx4_4cff6a5_linux_80mhz'))
parser.add_argument('--checkpoint', type=Path)
parser.add_argument('--allow-call-retire-fix', action='store_true')
args = parser.parse_args()
source, output = args.source_dir.resolve(), args.output_dir.resolve()
repository = ROOT / 'nexys4-riscv-linux'
commit = subprocess.check_output(['git', '-C', str(repository), 'rev-parse', 'HEAD'], text=True).strip()
if commit != '4cff6a5e13ed2d106511d278b72fd8576a6e2527':
    raise RuntimeError('Unexpected source revision')
if args.allow_call_retire_fix:
    original = subprocess.check_output(['git', '-C', str(repository), 'show', f'{commit}:rtl/cpu/rv32_cpu.v'], text=True, encoding='utf-8')
    expected = original.replace('br_redir_r2     <= br_redir_r;', 'br_redir_r2     <= br_redir_r && !hold_mem;')
    expected = expected.replace('.flush          (trap_enter || br_redir_r)', '.flush          (trap_enter || (br_redir_r && !hold_mem))')
    changed = subprocess.check_output(['git', '-C', str(repository), 'diff', '--name-only', commit, '--', 'rtl', 'fpga', 'sw', 'sim', 'tools'], text=True).splitlines()
    if changed != ['rtl/cpu/rv32_cpu.v'] or (repository / 'rtl/cpu/rv32_cpu.v').read_text(encoding='utf-8') != expected:
        raise RuntimeError('Source differs from the validated call retirement fix')
else:
    subprocess.run(['git', '-C', str(repository), 'diff', '--exit-code', commit, '--', 'rtl', 'fpga', 'sw', 'sim', 'tools'], check=True)
regression = (source / 'regression.log').read_text(encoding='utf-8', errors='replace')
if regression.count('RESULT : PASS (15/15)') != 2 or '[FAIL]' in regression:
    raise RuntimeError('Source regression did not pass')
output.mkdir(parents=True, exist_ok=True)
script = ROOT / 'clock_variant_80mhz.tcl'
checkpoint = args.checkpoint.resolve() if args.checkpoint else source / 'routed.dcp'
with (output / 'clock_variant.log').open('wb') as log:
    subprocess.run([r'E:\Vivado\2018.3\bin\vivado.bat', '-mode', 'batch', '-nojournal',
                    '-log', str(output / 'vivado.log'), '-source', str(script),
                    '-tclargs', str(checkpoint), str(output)], stdout=log, stderr=subprocess.STDOUT, check=True)
def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest().upper()
shutil.copy2(source / 'regression.log', output / 'regression.log')
record = {'source_repository': 'https://github.com/fgjg70/nexys4-riscv-linux',
          'source_commit': commit, 'source_tree_clean': not args.allow_call_retire_fix, 'boot_redirect_fix': True,
          'local_boot_redirect_fix': False, 'cpu_source_sha256': digest(repository / 'rtl/cpu/rv32_cpu.v'),
          'call_retire_fix': args.allow_call_retire_fix,
          'boot_rom': 'linux', 'cpu_clock_hz': 80000000, 'div_radix4': True,
          'clint_timebase_hz': 800000, 'bootrom_uart_baud': 92593, 'fast_uart_baud': 500000,
          'artifact_variant': 'callfix_80mhz' if args.allow_call_retire_fix else 'linux_80mhz', 'clock_override': True,
          'clock_override_script_sha256': digest(script), 'source_checkpoint_sha256': digest(checkpoint),
          'regression_passed': True, 'signoff': json.loads((output / 'signoff.json').read_text()),
          'bitstream': str(output / 'top_nexys4_ddr.bit'), 'bitstream_sha256': digest(output / 'top_nexys4_ddr.bit'),
          'flash_image_sha256': digest(output / 'top_nexys4_ddr.bin'), 'hardware_validated': False}
(output / 'build_record.json').write_text(json.dumps(record, indent=2), encoding='utf-8')
print(json.dumps(record, indent=2))
