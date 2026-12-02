from pathlib import Path
import json
import os
import subprocess

root = Path(__file__).resolve().parent
output = root / 'hardware_90f62b5'
tools = Path(os.environ['LOCALAPPDATA']) / 'CodexFPGA/tools/xpack-riscv-none-elf-gcc-15.2.0-1/bin'
common = ['-march=rv32ima_zicsr_zifencei', '-mabi=ilp32', '-nostdlib', '-fno-use-linker-plugin']
elf = output / 'opensbi_hang_probe.elf'
subprocess.run([str(tools / 'riscv-none-elf-gcc.exe'), *common,
                '-Wl,--no-relax,-Ttext=0x80380000', str(root / 'opensbi_hang_probe.S'), '-o', str(elf)], check=True)
subprocess.run([str(tools / 'riscv-none-elf-objcopy.exe'), '-O', 'binary', str(elf),
                str(output / 'opensbi_hang_probe.bin')], check=True)
symbols = subprocess.check_output([str(tools / 'riscv-none-elf-objdump.exe'), '-t', str(elf)], text=True)
entries = {}
for line in symbols.splitlines():
    fields = line.split()
    if fields and fields[-1] in ['_start', 'uart_entry', 'reg_entry', 'fdt_entry', 'uart_parse_entry']:
        entries[fields[-1]] = int(fields[0], 16)
(output / 'opensbi_probe_symbols.json').write_text(json.dumps(entries, indent=2), encoding='utf-8')
print(json.dumps(entries, indent=2))
fault = output / 'kernel_fault_probe.elf'
subprocess.run([str(tools / 'riscv-none-elf-gcc.exe'), *common,
                '-Wl,--no-relax,-Ttext=0xc089d000', str(root / 'kernel_fault_probe.S'), '-o', str(fault)], check=True)
subprocess.run([str(tools / 'riscv-none-elf-objcopy.exe'), '-O', 'binary', str(fault),
                str(output / 'kernel_fault_probe.bin')], check=True)
loader = output / 'fast_uart.elf'
for mode in ['bare', 'sv32']:
    register_elf = output / f'sbi_register_probe_{mode}.elf'
    define = ['-DPROBE_SV32'] if mode == 'sv32' else []
    subprocess.run([str(tools / 'riscv-none-elf-gcc.exe'), *common, *define,
                    '-Wl,--no-relax,-Ttext=0x80400000', str(root / 'sbi_register_probe.S'), '-o', str(register_elf)], check=True)
    subprocess.run([str(tools / 'riscv-none-elf-objcopy.exe'), '-O', 'binary', str(register_elf),
                    str(output / f'sbi_register_probe_{mode}.bin')], check=True)
subprocess.run([str(tools / 'riscv-none-elf-gcc.exe'), *common, '-O2', '-ffreestanding',
                '-fno-builtin', '-fno-stack-protector', '-fno-pic', '-fno-lto',
                '-msmall-data-limit=0', '-static', '-Wl,--no-relax', '-T', str(root / 'fast_uart.ld'),
                str(root / 'fast_uart_start.S'), str(root / 'fast_uart_loader.c'), '-o', str(loader)], check=True)
subprocess.run([str(tools / 'riscv-none-elf-objcopy.exe'), '-O', 'binary', str(loader),
                str(output / 'fast_uart.bin')], check=True)
