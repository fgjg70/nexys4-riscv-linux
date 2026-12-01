from pathlib import Path
import os
import struct
import subprocess
import sys

WORK = Path(__file__).resolve().parent
ROOT = WORK.parent / 'nexys4-riscv-linux'
sys.path.insert(0, str(ROOT / 'tools'))
import verify

firmware = (WORK.parent / 'opensbi-1.5.1/build/platform/generic/firmware/fw_jump.bin').read_bytes()
dtb = (WORK / 'linux619_100mhz.dtb').read_bytes()
library_only = '--library-only' in sys.argv
hold_redirect = '--hold-redirect' in sys.argv
no_fast_load = '--no-fast-load' in sys.argv
valid_redirect = '--valid-redirect' in sys.argv
def words(data):
    data += bytes((-len(data)) % 4)
    return ''.join(f'{word[0]:08x}\n' for word in struct.iter_unpack('<I', data))
image = words(firmware)
if library_only:
    tools = Path(os.environ['LOCALAPPDATA']) / 'CodexFPGA/tools/xpack-riscv-none-elf-gcc-15.2.0-1/bin'
    subprocess.run([str(tools / 'riscv-none-elf-gcc.exe'), '-march=rv32ima_zicsr_zifencei',
                    '-mabi=ilp32', '-nostdlib', '-fno-use-linker-plugin',
                    '-Wl,--no-relax,-Ttext=0x80080000', str(WORK / 'fdt_library_probe.S'),
                    '-o', str(WORK / 'fdt_library_probe.elf')], check=True)
    subprocess.run([str(tools / 'riscv-none-elf-objcopy.exe'), '-O', 'binary',
                    str(WORK / 'fdt_library_probe.elf'), str(WORK / 'fdt_library_probe.bin')], check=True)
    image += '@00020000\n' + words((WORK / 'fdt_library_probe.bin').read_bytes())
(WORK / 'opensbi_probe.hex').write_text(image + '@00028000\n' + words(dtb), encoding='ascii')
bench = (ROOT / 'sim/tb_linux_soc.v').read_text(encoding='utf-8')
bench = bench.replace('module tb_linux_soc;', 'module tb_opensbi_probe;')
bench = bench.replace('RAM_WORDS    = 65536', 'RAM_WORDS    = 262144')
bench = bench.replace('[17:2]', '[19:2]')
start = '80080000' if library_only else '80000000'
bench = bench.replace('.RESET_PC        (`SOC_ROM_BASE)', f".RESET_PC        (32'h{start})")
bench = bench.replace("rst = 1'b0;", "u_soc.u_cpu.u_regfile.mem[11] = 32'h800a0000; rst = 1'b0;")
if not library_only:
    bench = bench.replace("mem[11] = 32'h800a0000", "mem[11] = 32'h82200000")
    bench = bench.replace('ram_addr - `SOC_RAM_BASE', "((ram_addr >= 32'h82200000 && ram_addr < 32'h82201000) ? ram_addr - 32'h82160000 : ram_addr - `SOC_RAM_BASE)")
    bench = bench.replace('ram_addr_q - `SOC_RAM_BASE', "((ram_addr_q >= 32'h82200000 && ram_addr_q < 32'h82201000) ? ram_addr_q - 32'h82160000 : ram_addr_q - `SOC_RAM_BASE)")
bench = bench.replace("if (tohost_word == 32'd1) begin", '''if (tohost_word != 0) $display("PARSED_UART base=%h freq=%h baud=%h shift=%h width=%h offset=%h", ram_mem['h38000], ram_mem['h38001], ram_mem['h38002], ram_mem['h38003], ram_mem['h38004], ram_mem['h38005]);
      if (tohost_word == 32'd1) begin''')
bench = bench.replace('endmodule', '''
  always @(posedge clk) begin
    if (!rst && tohost_word != 0) begin
      $display("PARSED_UART base=%h freq=%h baud=%h shift=%h width=%h offset=%h", ram_mem['h38000], ram_mem['h38001], ram_mem['h38002], ram_mem['h38003], ram_mem['h38004], ram_mem['h38005]);
    end
  end
  always @(posedge clk) begin
    if (!rst && u_soc.u_cpu.instret_inc) begin
      if (u_soc.u_cpu.mem_wb_pc == 32'h800210b8) begin
        $display("UART_BASE_LOAD=%h", u_soc.u_cpu.wb_data);
        if (u_soc.u_cpu.wb_data != 32'h10000000) begin
          $display("RESULT : FAIL wrong UART base"); $finish;
        end
      end
      if (u_soc.u_cpu.mem_wb_pc == 32'h800210c4) begin
        $display("UART_SHIFT_LOAD=%h", u_soc.u_cpu.wb_data);
        if (u_soc.u_cpu.wb_data == 2) $display("UART_ARGUMENTS_OK");
        else $display("RESULT : FAIL wrong UART shift");
        $finish;
      end
    end
  end
endmodule''')
if '--retire-trace' in sys.argv:
    trace_path = (WORK / 'uart_retire_trace.txt').as_posix()
    bench = bench.replace('endmodule', f'''
  integer retire_file;
  initial retire_file = $fopen("{trace_path}", "w");
  always @(posedge clk) begin
    if (!rst && u_soc.u_cpu.instret_inc) begin
      $fwrite(retire_file, "%08h %02h %08h %b\\n", u_soc.u_cpu.mem_wb_pc, u_soc.u_cpu.wb_rd, u_soc.u_cpu.wb_data, u_soc.u_cpu.wb_reg_write);
    end
  end
  integer pipeline_file;
  initial pipeline_file = $fopen("{(WORK / 'uart_pipeline_trace.txt').as_posix()}", "w");
  always @(posedge clk) begin
    if (!rst && ((dbg_pc >= 32'h80014980 && dbg_pc < 32'h80014a00) || (u_soc.u_cpu.id_ex_pc >= 32'h80014980 && u_soc.u_cpu.id_ex_pc < 32'h80014a00))) begin
      $fwrite(pipeline_file, "%d pc=%h instr=%h iv=%b ih=%b reqpc=%h src=%b flush=%b ex=%h ev=%b ep=%b er=%b rr=%b hold=%b mem=%h mv=%b wb=%h wv=%b\\n", cycles, dbg_pc, dbg_instr, u_soc.u_cpu.ibus_valid, u_soc.u_cpu.ibus_hold, u_soc.u_icache.req_pc_q, u_soc.u_cpu.pc_src, u_soc.u_cpu.pc_flush, u_soc.u_cpu.id_ex_pc, u_soc.u_cpu.id_ex_valid, u_soc.u_cpu.id_ex_pred_taken, u_soc.u_cpu.br_redir_eff, u_soc.u_cpu.br_redir_r, u_soc.u_cpu.hold_mem, u_soc.u_cpu.ex_mem_pc, u_soc.u_cpu.ex_mem_valid, u_soc.u_cpu.mem_wb_pc, u_soc.u_cpu.mem_wb_valid);
    end
  end
endmodule''')
(WORK / 'tb_opensbi_probe.v').write_text(bench, encoding='utf-8')
if not library_only:
    bench = bench.replace('endmodule', f'''
  integer state_file;
  initial state_file = $fopen("{(WORK / 'opensbi_sim_state.txt').as_posix()}", "w");
  always @(posedge clk) begin
    if (!rst && cycles % 100000 == 0) begin
      $fwrite(state_file, "cycles=%d pc=%h a0=%h a1=%h s6=%h s7=%h\\n", cycles, dbg_pc, u_soc.u_cpu.u_regfile.mem[10], u_soc.u_cpu.u_regfile.mem[11], u_soc.u_cpu.u_regfile.mem[22], u_soc.u_cpu.u_regfile.mem[23]);
      $fflush(state_file);
    end
    if (!rst && u_soc.u_cpu.instret_inc && u_soc.u_cpu.mem_wb_pc == 32'h800004dc) begin
      $display("RESULT : FAIL firmware early hang a0=%h a1=%h s6=%h s7=%h", u_soc.u_cpu.u_regfile.mem[10], u_soc.u_cpu.u_regfile.mem[11], u_soc.u_cpu.u_regfile.mem[22], u_soc.u_cpu.u_regfile.mem[23]);
      $finish;
    end
  end
endmodule''')
    (WORK / 'tb_opensbi_probe.v').write_text(bench, encoding='utf-8')
files = list(verify.LINUX_SOC_RTL)
if hold_redirect or no_fast_load or valid_redirect:
    cpu = (ROOT / 'rtl/cpu/rv32_cpu.v').read_text(encoding='utf-8')
    if no_fast_load:
        cpu = cpu.replace('.dbus_fast_hit   (dbus_fast_hit)', ".dbus_fast_hit   (1'b0)")
    if valid_redirect:
        cpu = cpu.replace('assign redirect_raw = !pred_ok', 'assign redirect_raw = id_ex_valid && !pred_ok')
    if hold_redirect:
        cpu = cpu.replace('.flush          (trap_enter || br_redir_r)', '.flush          (trap_enter || (br_redir_r && !hold_mem))')
    cpu = cpu.replace('reg         br_redir_r2;', 'reg         br_redir_r2;\n  reg br_redirect_held;')
    cpu = cpu.replace("br_redir_r2     <= 1'b0;", "br_redir_r2     <= 1'b0;\n      br_redirect_held <= 1'b0;")
    cpu = cpu.replace('br_redir_r2     <= br_redir_r;', 'br_redir_r2     <= br_redir_r;\n      br_redirect_held <= br_redir_r && hold_mem;')
    cpu = cpu.replace('br_redir_r2 && (ex_mem_ctrl', 'br_redir_r2 && !br_redirect_held && (ex_mem_ctrl')
    (WORK / 'rv32_cpu_hold_probe.v').write_text(cpu, encoding='utf-8')
    files = [str(WORK / 'rv32_cpu_hold_probe.v') if name == 'rtl/cpu/rv32_cpu.v' else name for name in files]
verify.TESTS = [{'name': 'opensbi_probe', 'top': 'tb_opensbi_probe',
                 'files': files + [str(WORK / 'tb_opensbi_probe.v')],
                 'plusargs': [f'ram={WORK / "opensbi_probe.hex"}', 'ram_lat=15', f'max_cycles={500000 if library_only else 6000000}'],
                 'pass_marker': 'RESULT : PASS' if library_only else 'UART_ARGUMENTS_OK'}]
defines = ['DIV_RADIX4'] + (['RAS_DIS'] if '--no-ras' in sys.argv else [])
passed = verify.run_suite_xsim(Path('E:/Vivado/2018.3/bin'), defines, 'opensbi_probe')
raise SystemExit(0 if passed else 1)
