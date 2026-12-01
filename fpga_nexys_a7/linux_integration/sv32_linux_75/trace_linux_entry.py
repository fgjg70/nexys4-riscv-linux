import serial,time,struct,subprocess
from pathlib import Path
base=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration');work=base/'sv32_linux_75'
def jump(src,dst):
 d=dst-src
 assert d%2==0 and -1048576<=d<=1048574
 v=d&0x1fffff
 return struct.pack('<I',((v>>20)&1)<<31 | ((v>>1)&1023)<<21 | ((v>>11)&1)<<20 | ((v>>12)&255)<<12 | 0x6f)
def send(s,data,addr,entry=0,dtb=0):
 s.write(b'NX4U'+struct.pack('<IIII',addr,len(data),entry,dtb))
 for i in range(0,len(data),64):s.write(data[i:i+64]);time.sleep(.006)
 s.flush();s.timeout=12;b=s.read(4);s.timeout=.5
 if len(b)!=4 or struct.unpack('<I',b)[0]!=sum(data)&0xffffffff:raise RuntimeError(f'Checksum {addr:08x}: {b.hex()}')
 print(f'verified {addr:08x} {len(data)}',flush=True)
with serial.Serial('COM20',115200,timeout=.5,write_timeout=60) as s:
 subprocess.Popen([r'E:\Vivado\2018.3\bin\vivado.bat','-mode','batch','-source',str(work/'load_jtag.tcl')],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
 received=b'';end=time.monotonic()+50
 while b'Waiting NX4U' not in received and time.monotonic()<end:received+=s.read(256)
 if b'Waiting NX4U' not in received:raise RuntimeError('No bootloader')
 time.sleep(.5);s.reset_input_buffer()
 send(s,(work/'nexys4_75mhz_test.dtb').read_bytes(),0x82200000)
 send(s,(work/'kernel_trace.bin').read_bytes(),0x803ff000)
 send(s,(work/'kernel_setup_trace.bin').read_bytes(),0x80800000)
 send(s,(work/'post_mmu_trace.bin').read_bytes(),0x804fe000)
 symbols = {}
 nm = subprocess.check_output([r'E:\Android\Sdk\ndk\27.2.12479018\toolchains\llvm\prebuilt\windows-x86_64\bin\llvm-nm.exe','-n',str(work/'kernel_setup_trace.elf')],text=True)
 for line in nm.splitlines():
  fields=line.split()
  if len(fields)==3: symbols[fields[2]]=int(fields[0],16)
 nm2 = subprocess.check_output([r'E:/Android/Sdk/ndk/27.2.12479018/toolchains/llvm/prebuilt/windows-x86_64/bin/llvm-nm.exe','-n',str(work/'kernel_trace.elf')],text=True)
 for line in nm2.splitlines():
  fields=line.split()
  if len(fields)==3: symbols[fields[2]]=int(fields[0],16)
 nm3 = subprocess.check_output([r'E:/Android/Sdk/ndk/27.2.12479018/toolchains/llvm/prebuilt/windows-x86_64/bin/llvm-nm.exe','-n',str(work/'post_mmu_trace.elf')],text=True)
 for line in nm3.splitlines():
  fields=line.split()
  if len(fields)==3: symbols[fields[2]]=int(fields[0],16)
 patches=[(0x8040015c,symbols['after_reloc_call']),(0x8040017c,symbols['before_start_kernel']),(0x80400098,symbols['after_first_satp']),(0x804000b0,symbols['after_second_satp']),(0x804000b4,symbols['after_reloc_ret']),
  (0x80400000,symbols['trace_entry']),(0x80400118,symbols['trace_after_bss']),(0x80400144,symbols['trace_before_vm']),
  (0x80400150,symbols['after_vm_setup']),(0x80400158,symbols['before_relocation']),(0x80400090,symbols['before_satp']),
  (0x807ebb44,symbols['memory_prop_branch']),(0x807eb518,symbols['memory_reg_parse']),(0x807ebab4,symbols['memory_scan_entry']),(0x807ebb0c,symbols['memory_first_node']),(0x807ebbd4,symbols['memory_next_node']),
  (0x807ebd34,symbols['chosen_entry']),(0x807ebd4c,symbols['chosen_call1']),(0x807ebd50,symbols['chosen_call2']),
  (0x807ebd54,symbols['chosen_call3']),(0x807ebd58,symbols['chosen_done']),(0x807ebd88,symbols['dt_return']),
  (0x807ebcf0,symbols['dt_header_ok']),(0x807ebd0c,symbols['dt_crc_done']),
  (0x807ebd20,symbols['dt_property_done']),(0x807ebd2c,symbols['dt_verify_done']),(0x807ebd7c,symbols['dt_scan_done']),
  (0x807ebd68,symbols['dt_scan_entry']),(0x807ebca4,symbols['dt_verify_entry']),(0x807ebce8,symbols['dt_verify_after']),
  (0x807d2188,symbols['arch_entry_trace']),(0x807d21d8,symbols['arch_check_trace']),
  (0x807d2234,symbols['arch_mid_trace']),(0x807d2264,symbols['arch_next_trace']),
  (0x807ce450,symbols['start_kernel_trace']),(0x807ce49c,symbols['early_step_trace']),
  (0x807ce4c8,symbols['after_fdt_trace']),(0x807ce550,symbols['later_start_trace']),
  (0x807d3234,symbols['enter_setup']),(0x807d3240,symbols['after_save']),(0x807d32ac,symbols['after_align']),
  (0x807d32b4,symbols['after_probe']),(0x807d3118,symbols['enter_map']),
  (0x807d316c,symbols['map_return']),(0x807d32f4,symbols['after_map1']),
  (0x807d3310,symbols['after_map2']),(0x807d3190,symbols['trace_map_ret']),
  (0x807d33a4,symbols['trace_setup_ret']),(0x807d32d4,symbols['trace_storeptr']),
  (0x807d31b8,symbols['trace_alloc1']),(0x807d31d0,symbols['trace_alloc2'])]
 for src,dst in patches:send(s,jump(src,dst),src)
 fw=(base/'opensbi-1.5.1/build/platform/generic/firmware/fw_jump.bin').read_bytes()
 send(s,fw,0x80000000,0x80000000,0x82200000)
 print('BOOTING',flush=True);out=b'';end=time.monotonic()+40
 while time.monotonic()<end:
  b=s.read(512)
  if b:out+=b;print(b.decode('ascii',errors='backslashreplace'),end='',flush=True)
 (work/'kernel_trace.log').write_bytes(out)
