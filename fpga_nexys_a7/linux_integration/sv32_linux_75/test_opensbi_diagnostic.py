import serial,time,struct,subprocess
from pathlib import Path
base=Path(r'C:\Users\chenq\Desktop\RISCV\FPGA-main\fpga_nexys_a7\linux_integration')
work=base/'sv32_linux_75'
with serial.Serial('COM20',115200,timeout=.5,write_timeout=60) as port:
 subprocess.Popen([r'E:\Vivado\2018.3\bin\vivado.bat','-mode','batch','-source',str(work/'load_jtag.tcl')],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
 data=b''; end=time.monotonic()+45
 while b'Waiting NX4U' not in data and time.monotonic()<end:data+=port.read(256)
 print('BOOTROM',repr(data),flush=True)
 if b'Waiting NX4U' not in data:raise RuntimeError('No loader')
 time.sleep(.4)
 for path,addr,entry,dtb in [(work/'nexys4_75mhz_test.dtb',0x82200000,0,0),(base/'opensbi-1.5.1/build/platform/generic/firmware/fw_jump.bin',0x80000000,0x80000000,0x82200000)]:
  b=path.read_bytes();print('Sending',path.name,len(b),flush=True)
  port.write(b'NX4U'+struct.pack('<IIII',addr,len(b),entry,dtb))
  for i in range(0,len(b),32):
   port.write(b[i:i+32]);time.sleep(.004)
  port.flush();port.timeout=12;result=port.read(4);port.timeout=.5
  if len(result)!=4 or struct.unpack('<I',result)[0] != sum(b)&0xffffffff:raise RuntimeError(f'Checksum {result.hex()} expected {sum(b)&0xffffffff:08x}')
  print('Verified',path.name,flush=True)
 data=b'';end=time.monotonic()+20
 while time.monotonic()<end:data+=port.read(256)
 (work/'opensbi_instrumented.log').write_bytes(data)
 print('RESULT',repr(data),flush=True)
