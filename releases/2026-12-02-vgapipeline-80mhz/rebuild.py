"""Verify the archived inputs and rebuild the historical 80 MHz hardware."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--output-dir', type=Path, required=True)
parser.add_argument('--vivado', default='E:/Vivado/2018.3/bin/vivado.bat')
parser.add_argument('--prepare-only', action='store_true')
args = parser.parse_args()
manifest = json.loads((root / 'manifest.json').read_text())
for name, expected in manifest.items():
    if hashlib.sha256((root / name).read_bytes()).hexdigest() != expected:
        raise RuntimeError('Archive checksum mismatch: ' + name)
output = args.output_dir.resolve()
if output == root or root in output.parents:
    raise RuntimeError('Use a separate output directory outside this archive')
output.mkdir(parents=True, exist_ok=True)
source = root / 'sources/fpga/nexys4_ddr/build_project.tcl'
text = source.read_text(encoding='utf-8')
clock = 'CONFIG.CLKOUT4_REQUESTED_OUT_FREQ {100.000}'
if text.count(clock) != 1:
    raise RuntimeError('Unexpected clock declaration')
text = text.replace(clock, 'CONFIG.CLKOUT4_REQUESTED_OUT_FREQ {80.000}')
text = text.replace('set script_dir [file dirname [file normalize [info script]]]',
                    'set script_dir {' + source.parent.as_posix() + '}')
script = output / 'build_vga_pipeline_80mhz.tcl'
script.write_text(text, encoding='utf-8')
print('Archive verified; generated', script)
if not args.prepare_only:
    with (output / 'build_console.log').open('wb') as log:
        subprocess.run([args.vivado, '-mode', 'batch', '-nojournal',
                        '-log', str(output / 'vivado.log'), '-source', str(script),
                        '-tclargs', str(output), 'bitstream', 'linux'],
                       stdout=log, stderr=subprocess.STDOUT, check=True)
    checkpoint = output / 'nexys4_riscv_soc.runs/impl_1/top_nexys4_ddr_routed.dcp'
    with (output / 'signoff_console.log').open('wb') as log:
        subprocess.run([args.vivado, '-mode', 'batch', '-nojournal',
                        '-log', str(output / 'signoff.log'),
                        '-source', str(root / 'finalize_vga80.tcl'),
                        '-tclargs', str(checkpoint), str(output)],
                       stdout=log, stderr=subprocess.STDOUT, check=True)
    if not json.loads((output / 'signoff.json').read_text())['passed']:
        raise RuntimeError('Timing/DRC signoff failed')
    print('80 MHz build and timing/DRC signoff passed:', output)
