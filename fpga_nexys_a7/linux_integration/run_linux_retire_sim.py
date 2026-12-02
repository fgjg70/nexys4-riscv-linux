import argparse
import os
from pathlib import Path
import struct
import subprocess
import sys


ROOT = Path(__file__).resolve().parent
REPOSITORY = ROOT / 'nexys4-riscv-linux'
parser = argparse.ArgumentParser()
parser.add_argument('--output-dir', type=Path, default=ROOT / 'hardware_4cff6a5/linux_sim')
parser.add_argument('--max-cycles', type=int, default=20000000)
parser.add_argument('--direct-kernel', action='store_true')
parser.add_argument('--hold-redirect', action='store_true')
parser.add_argument('--stop-after-first-printk', action='store_true')
args = parser.parse_args()
output = args.output_dir.resolve()
output.mkdir(parents=True, exist_ok=True)
sys.path.insert(0, str(REPOSITORY / 'tools'))
import verify

firmware_path = ROOT / 'opensbi-1.5.1/build/platform/generic/firmware/fw_jump.bin'
if args.direct_kernel:
    tools = Path(os.environ['LOCALAPPDATA']) / 'CodexFPGA/tools/xpack-riscv-none-elf-gcc-15.2.0-1/bin'
    elf_path = output / 'direct_kernel_start.elf'
    subprocess.run([str(tools / 'riscv-none-elf-gcc.exe'), '-march=rv32ima_zicsr_zifencei',
                    '-mabi=ilp32', '-nostdlib', '-fno-use-linker-plugin', '-Wl,--no-relax,-Ttext=0x80000000',
                    str(ROOT / 'direct_kernel_start.S'), '-o', str(elf_path)], check=True)
    firmware_path = output / 'direct_kernel_start.bin'
    subprocess.run([str(tools / 'riscv-none-elf-objcopy.exe'), '-O', 'binary', str(elf_path), str(firmware_path)], check=True)
image_path = output / 'linux_full.hex'
with image_path.open('w', encoding='ascii') as stream:
    for address, path in [
        (0x80000000, firmware_path),
        (0x80400000, ROOT / 'sv32_linux_75/linux-6.19.5.Image'),
        (0x82200000, ROOT / 'hardware_4cff6a5/linux619_80mhz.dtb'),
    ]:
        data = path.read_bytes()
        data += bytes((-len(data)) % 4)
        stream.write(f'@{(address-0x80000000)//4:08x}\n')
        stream.writelines(f'{word[0]:08x}\n' for word in struct.iter_unpack('<I', data))
bench = (REPOSITORY / 'sim/tb_linux_soc.v').read_text(encoding='utf-8')
bench = bench.replace('module tb_linux_soc;', 'module tb_linux_retire;')
bench = bench.replace('RAM_WORDS    = 65536', 'RAM_WORDS    = 33554432')
bench = bench.replace('[17:2]', '[26:2]')
bench = bench.replace('.RESET_PC        (`SOC_ROM_BASE)', ".RESET_PC        (32'h80000000)")
bench = bench.replace("rst = 1'b0;", "u_soc.u_cpu.u_regfile.mem[11] = 32'h82200000; rst = 1'b0;")
bench = bench.replace('wire [31:0] tohost_word = ram_mem[TOHOST_IDX];', "wire [31:0] tohost_word = 32'd0;")
bench = bench.replace('endmodule', f'''
  integer retire_file, registers_file, fdt_file, state_file;
  integer register_index, fdt_index;
  reg kernel_started;
  integer kernel_retired;
  initial begin
    retire_file = $fopen("{(output / 'retire.txt').as_posix()}", "w");
    registers_file = $fopen("{(output / 'initial_registers.txt').as_posix()}", "w");
    fdt_file = $fopen("{(output / 'initial_fdt.hex').as_posix()}", "w");
    state_file = $fopen("{(output / 'state.txt').as_posix()}", "w");
    kernel_started = 0;
    kernel_retired = 0;
    force u_soc.u_uart.dll = 8'd1;
    force u_soc.u_uart.dlm = 8'd0;
  end
  always @(posedge clk) begin
    if (!rst && cycles % 100000 == 0) begin
      $fwrite(state_file, "cycles=%d pc=%h kernel_retired=%d\\n", cycles, dbg_pc, kernel_retired);
      $fflush(state_file);
    end
    if (!rst && u_soc.u_cpu.instret_inc) begin
      if (!kernel_started && u_soc.u_cpu.mem_wb_pc == 32'h80400000) begin
        kernel_started = 1;
        for (register_index = 0; register_index < 32; register_index = register_index + 1)
          $fwrite(registers_file, "%08h\\n", u_soc.u_cpu.u_regfile.mem[register_index]);
        for (fdt_index = 0; fdt_index < 4096; fdt_index = fdt_index + 1)
          $fwrite(fdt_file, "%08h\\n", ram_mem['h880000 + fdt_index]);
        $fflush(registers_file);
        $fflush(fdt_file);
      end
      if (kernel_started) begin
        kernel_retired = kernel_retired + 1;
        $fwrite(retire_file, "%08h %02h %08h %b %08h %h\\n", u_soc.u_cpu.mem_wb_pc,
          u_soc.u_cpu.wb_rd, u_soc.u_cpu.wb_data, u_soc.u_cpu.wb_reg_write,
          u_soc.u_cpu.satp_o, u_soc.u_cpu.priv_o);
        if (kernel_retired % 4096 == 0) $fflush(retire_file);
      end
    end
    if (!rst && kernel_started && u_soc.u_cpu.trap_enter && u_soc.u_cpu.priv_o == 1 &&
        (u_soc.u_cpu.trap_cause == 13 || u_soc.u_cpu.trap_cause == 15)) begin
      $display("KERNEL_FIRST_MEMORY_FAULT cause=%h epc=%h tval=%h retired=%d", u_soc.u_cpu.trap_cause,
        u_soc.u_cpu.trap_pc_sel, u_soc.u_cpu.trap_tval, kernel_retired);
      $fflush(retire_file);
      $finish;
    end
  end
endmodule''')
bench_path = output / 'tb_linux_retire.v'
if args.stop_after_first_printk:
    bench = bench.replace('endmodule', '''
  always @(posedge clk) begin
    if (!rst && u_soc.u_cpu.instret_inc && u_soc.u_cpu.mem_wb_pc == 32'hc03ce4c8) begin
      $display("KERNEL_FIRST_PRINTK_RETURNED");
      $fflush(retire_file);
      $finish;
    end
  end
endmodule''')
files = list(verify.LINUX_SOC_RTL)
if args.hold_redirect:
    cpu = (REPOSITORY / 'rtl/cpu/rv32_cpu.v').read_text(encoding='utf-8')
    cpu = cpu.replace('.flush          (trap_enter || br_redir_r)', '.flush          (trap_enter || (br_redir_r && !hold_mem))')
    cpu = cpu.replace('br_redir_r2     <= br_redir_r;', 'br_redir_r2     <= br_redir_r && !hold_mem;')
    cpu_path = output / 'rv32_cpu_hold_fix.v'
    cpu_path.write_text(cpu, encoding='utf-8')
    files = [str(cpu_path) if path == 'rtl/cpu/rv32_cpu.v' else path for path in files]
bench_path.write_text(bench, encoding='utf-8')
verify.TESTS = [{'name': 'linux_retire_diagnostic', 'top': 'tb_linux_retire',
                 'files': files + [str(bench_path)],
                 'plusargs': [f'ram={image_path}', 'ram_lat=15', f'max_cycles={args.max_cycles}'],
                 'pass_marker': 'KERNEL_FIRST_PRINTK_RETURNED' if args.stop_after_first_printk else 'KERNEL_FIRST_MEMORY_FAULT'}]
captured = verify.run_suite_xsim(Path('E:/Vivado/2018.3/bin'), ['DIV_RADIX4'], 'linux_retire_diagnostic')
raise SystemExit(0 if captured else 1)
