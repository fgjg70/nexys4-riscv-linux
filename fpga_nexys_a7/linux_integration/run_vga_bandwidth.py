import argparse
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parent
parser = argparse.ArgumentParser()
parser.add_argument('--output-dir', type=Path, required=True)
parser.add_argument('--latency', type=int, default=40)
args = parser.parse_args()
output = args.output_dir.resolve()
output.mkdir(parents=True, exist_ok=True)
repository = root / 'nexys4-riscv-linux'
vivado = Path('E:/Vivado/2018.3/bin')
testbench = output / 'tb_vga_bandwidth.v'
testbench.write_text((root / 'hardware_4cff6a5/tb_vga_bandwidth.v').read_text().replace(
    'parameter READ_LATENCY = 40;', f'parameter READ_LATENCY = {args.latency};'))
sources = [repository / 'rtl/common/async_fifo.v', repository / 'rtl/soc/mig_ddr2_bridge.v',
           repository / 'rtl/video/vga_dma.v', testbench]
commands = [
    [str(vivado / 'xvlog.bat'), '--sv', '-i', str(repository / 'rtl/cpu'), *map(str, sources)],
    [str(vivado / 'xelab.bat'), 'tb_vga_bandwidth', '-s', 'vga_bandwidth'],
    [str(vivado / 'xsim.bat'), 'vga_bandwidth', '-runall'],
]
with (output / 'bandwidth.log').open('w', encoding='utf-8') as log:
    for command in commands:
        result = subprocess.run(command, cwd=output, stdout=log, stderr=subprocess.STDOUT)
        if result.returncode:
            raise RuntimeError(f'VGA simulation command failed: {command[0]}; inspect {log.name}')
text = (output / 'bandwidth.log').read_text(encoding='utf-8')
print(text[-2500:])
if 'VGA_BANDWIDTH_PASS' not in text or 'VGA_BANDWIDTH_FAIL' in text:
    raise RuntimeError('VGA bandwidth simulation failed')
