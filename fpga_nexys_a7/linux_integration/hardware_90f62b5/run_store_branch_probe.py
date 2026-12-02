from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1] / 'nexys4-riscv-linux'
WORK = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT / 'tools'))
import asm
import verify

name = 'predicted_call_refill' if '--predicted-call' in sys.argv else 'store_branch_probe'
if '--call-retire' in sys.argv:
    name = 'call_retire_probe'
baseline_current = '--baseline-4cff6a5' in sys.argv
original = '--original' in sys.argv or baseline_current
hold_redirect = '--hold-redirect' in sys.argv
sys.argv = ['asm.py', str(WORK / f'{name}.S'), '-o', str(WORK / f'{name}.hex')]
if asm.main():
    raise SystemExit(1)
files = list(verify.LINUX_SOC_RTL)
if original:
    import subprocess
    revision = '4cff6a5' if baseline_current else '90f62b5'
    source = subprocess.check_output(['git', '-C', str(ROOT), 'show', f'{revision}:rtl/cpu/rv32_cpu.v'])
    (WORK / 'rv32_cpu_original_probe.v').write_bytes(source)
    files = [str(WORK / 'rv32_cpu_original_probe.v') if path == 'rtl/cpu/rv32_cpu.v' else path for path in files]
if hold_redirect:
    cpu = (ROOT / 'rtl/cpu/rv32_cpu.v').read_text(encoding='utf-8')
    cpu = cpu.replace('.flush          (trap_enter || br_redir_r)', '.flush          (trap_enter || (br_redir_r && !hold_mem))')
    cpu = cpu.replace('br_redir_r2     <= br_redir_r;', 'br_redir_r2     <= br_redir_r && !hold_mem;')
    cpu_path = WORK / 'rv32_cpu_call_retire_fix.v'
    cpu_path.write_text(cpu, encoding='utf-8')
    files = [str(cpu_path) if path == 'rtl/cpu/rv32_cpu.v' else path for path in files]
verify.TESTS = [{'name': name, 'top': 'tb_linux_soc',
                 'files': files + ['sim/tb_linux_soc.v'],
                 'plusargs': [f'ram={WORK / f"{name}.hex"}', 'ram_lat=15', 'max_cycles=500000'],
                 'pass_marker': 'RESULT : PASS'}]
passed = verify.run_suite_xsim(Path('E:/Vivado/2018.3/bin'), ['DIV_RADIX4'], name)
raise SystemExit(0 if passed else 1)
